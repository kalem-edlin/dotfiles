"""peer_light -- light-state replication: file maps, transcripts, observer feed
(B16, B17, B18; D25, D28; I42).

Light state is what a reader needs to see an owner's work without a heavy
generation: a file map per root (path, type, mode, size, mtime, hash) and the
raw provider transcript of every open owned thread. It replicates to peers
through the ordinary digest/exchange (a registered record kind) and to
observers through one blocking `observer-feed` stream per peer.

Layout under `peer/light/` (0700 dirs, 0600 files):

  maps/<root_id>.json        the latest map of a root (own, or replicated)
  maps/<root_id>.head.json   {root_epoch, owner_host_id, rev}: what a digest reads
  cache/<root_id>.json       local stat cache {rel: [size, mtime_ns, ino, sha256]}
  transcripts/<tid>.json     index {owner_host_id, size, sha256, anchors, source, ...}
  transcripts/<tid>.jsonl    the replica bytes (receivers only; the owner's own
                             transcript is read in place from the provider path)
  state.json                 local pass timing (light_due)
  pass.lock, lock            the pass lock (long) and the write lock (short)

Public seams (W4's peer loop calls these):

  run_pass(env, reasons, roots=None) -> summary dict
  light_due(env) -> seconds until the next debounced scan, or None

Delta protocol (B17). A transcript delta is one JSON record
`{thread_id, owner_host_id, provider, session_id, offset, end, size, sha256,
dsha256, bytes, reset, observed_at}`: `bytes` (base64) are the file bytes
[offset, end); `size`/`sha256` describe the whole file the delta belongs to,
`dsha256` the delta bytes. The receiver appends only at its own size,
recomputes the whole replica hash and, at `end == size`, rejects a mismatch by
dropping the replica (the next exchange resends from zero). A sender resends
from zero (`reset`) only when it is the thread's owner and the receiver's
bytes are not a prefix of its file (shrink or rewrite).

Not a script: rwthreads.py injects `rt`, `ps`, `pc`, `psy`, `pw`, `pcli`,
`mr` (mirror_rules) and `mc` (mirror_conv).
"""

from __future__ import annotations

import base64
import contextlib
import fcntl
import hashlib
import json
import os
import re
import select
import signal
import stat
import subprocess
import sys
import threading
import time
from typing import Any

rt: Any = None
ps: Any = None
pc: Any = None
psy: Any = None
pw: Any = None
pcli: Any = None
mr: Any = None
mc: Any = None

MAP_SCHEMA = "thread-mirror-v2/light-map"
DEFAULT_SCAN_SECONDS = 5
RACY_SECONDS = 2.0  # a file this fresh is rehashed again (git's racy-timestamp rule)
MAX_ENTRIES = 200000
ANCHORS = 32
CHUNK = 4 << 20  # per transcript delta in a peer exchange
EXPORT_BYTES = 8 << 20  # transcript bytes per exchange direction
FEED_CHUNK = 1 << 20
MAX_REPLICA_BYTES = 1 << 30
EMPTY_SHA = hashlib.sha256(b"").hexdigest()
HEX64 = re.compile(r"^[0-9a-f]{64}$")
BACKOFF = (15.0, 30.0, 60.0)  # observer-follow reconnect delays (B18)
STABLE_SECONDS = 60.0  # a feed this old resets the backoff


# ---------------------------------------------------------------------------
# paths and locks
# ---------------------------------------------------------------------------


def light_dir(env):
    return os.path.join(env.authority_dir(), "light")


def maps_dir(env):
    return os.path.join(light_dir(env), "maps")


def tx_dir(env):
    return os.path.join(light_dir(env), "transcripts")


def cache_dir(env):
    return os.path.join(light_dir(env), "cache")


def waiters_dir(env):
    return os.path.join(env.authority_dir(), "light-waiters")


def wake(env):
    """Wake every open observer feed (and anything else waiting on light state)."""
    rt.notify_waiters(None, waiters_dir(env))


@contextlib.contextmanager
def _flock(env, name):
    rt.ensure_dir(light_dir(env))
    fd = os.open(os.path.join(light_dir(env), name), os.O_RDWR | os.O_CREAT, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        yield
    finally:
        os.close(fd)


def write_lock(env):
    """The short lock around writes to maps/ and transcripts/ (passes and imports)."""
    return _flock(env, "lock")


def trace(env, kind, **fields):
    """Test seam: RW_THREADS_LIGHT_TRACE=<file> appends one JSON line per event."""
    path = os.environ.get("RW_THREADS_LIGHT_TRACE")
    if path:
        with contextlib.suppress(OSError):
            rt.append_line(path, dict(fields, kind=kind, host=env.host()))


def scan_seconds(env):
    v = env.tm.get("light_scan_seconds")
    return float(v) if isinstance(v, (int, float)) and not isinstance(v, bool) and v > 0 else DEFAULT_SCAN_SECONDS


def _sha_bytes(b):
    return hashlib.sha256(b).hexdigest()


def _hash_file(path):
    """-> (sha256 hex, bytes read). The size is what was read, not the stat."""
    h = hashlib.sha256()
    n = 0
    with open(path, "rb") as f:
        while True:
            b = f.read(1 << 20)
            if not b:
                break
            h.update(b)
            n += len(b)
    return h.hexdigest(), n


def _hash_file_mark(path, mark):
    """-> (sha256, bytes read, sha256 of the first `mark` bytes or None when
    the file is shorter): one read tells whether a file only grew."""
    h = hashlib.sha256()
    n = 0
    at = EMPTY_SHA if mark == 0 else None
    with open(path, "rb") as f:
        while True:
            want = 1 << 20
            if at is None:
                want = min(want, mark - n)
            b = f.read(want)
            if not b:
                break
            h.update(b)
            n += len(b)
            if at is None and n == mark:
                at = h.hexdigest()
    return h.hexdigest(), n, at


def _hash_prefix(path, n):
    """A sha256 object over the first n bytes, or None when the file is shorter."""
    h = hashlib.sha256()
    left = n
    try:
        with open(path, "rb") as f:
            while left > 0:
                b = f.read(min(left, 1 << 20))
                if not b:
                    return None
                h.update(b)
                left -= len(b)
    except OSError:
        return None
    return h


def _is_hex64(v):
    return isinstance(v, str) and HEX64.match(v) is not None


def _int(v):
    return isinstance(v, int) and not isinstance(v, bool)


# ---------------------------------------------------------------------------
# file maps (B16)
# ---------------------------------------------------------------------------


def map_path(env, rid):
    return os.path.join(maps_dir(env), rt._safe_root_id(rid) + ".json")


def head_path(env, rid):
    return os.path.join(maps_dir(env), rt._safe_root_id(rid) + ".head.json")


def map_order(m):
    return (m.get("root_epoch") if _int(m.get("root_epoch")) else 0,
            m.get("owner_host_id") or "", m.get("rev") if _int(m.get("rev")) else 0)


def read_map(env, rid):
    m = rt.read_json(map_path(env, rid))
    return m if isinstance(m, dict) and m.get("root_id") == rid else None


def read_heads(env):
    """{root_id: [root_epoch, owner_host_id, rev]} of every held map."""
    out = {}
    try:
        names = sorted(os.listdir(maps_dir(env)))
    except OSError:
        return out
    for n in names:
        if not n.endswith(".head.json") or n.startswith("."):
            continue
        rid = n[:-len(".head.json")]
        h = rt.read_json(os.path.join(maps_dir(env), n))
        if isinstance(h, dict) and _int(h.get("root_epoch")) and _int(h.get("rev")) \
                and isinstance(h.get("owner_host_id"), str) and rt.ROOT_ID_RE.match(rid):
            out[rid] = [h["root_epoch"], h["owner_host_id"], h["rev"]]
    return out


def write_map(env, m):
    rt.private_dir(light_dir(env))
    rt.private_dir(maps_dir(env))
    rt.write_json_atomic(map_path(env, m["root_id"]), m)
    rt.write_json_atomic(head_path(env, m["root_id"]), {
        "root_epoch": m["root_epoch"], "owner_host_id": m["owner_host_id"], "rev": m["rev"]})


def _depth(d):
    return d.count("/") + 1 if d else 0


def tree_hash(entries):
    """Roll the entries up through directory hashes into one root hash. A
    directory hashes its sorted children (name, type, mode, hash); mtime and
    size are left out (the content hash covers size), so touching a file
    does not change the tree."""
    dirs = {"": []}
    for rel, typ, mode, _size, _mt, h in entries:
        parent, _sep, name = rel.rpartition("/")
        d = parent
        while d not in dirs:
            dirs[d] = []
            d = d.rpartition("/")[0]
        dirs[parent].append((name, typ, mode, h))

    def digest(children):
        h = hashlib.sha256()
        for name, typ, mode, hh in sorted(children, key=lambda c: (os.fsencode(c[0]), c[1])):
            h.update(os.fsencode(name) + b"\0" + typ.encode("ascii") + b"\0" + (b"%o" % mode) + b"\0"
                     + hh.encode("utf-8", "surrogateescape") + b"\n")
        return h.hexdigest()

    for d in sorted((x for x in dirs if x), key=_depth, reverse=True):
        parent, _sep, name = d.rpartition("/")
        dirs[parent].append((name, "d", 0, digest(dirs[d])))
    return digest(dirs[""])


def scan_root(env, root_abs, cache):
    """-> (entries, new cache, files rehashed). Only the files the mirror rules
    let travel (D9): tracked and untracked files of a git root, the included
    ignored set, or every non-excluded file of a plain root."""
    rules = mr.resolve_rules(env, root_abs)
    sc = mr.scan(env, root_abs, rules)
    rels = sorted(set(sc.tracked) | set(sc.untracked) | set(sc.included_ignored), key=os.fsencode)
    now = time.time()
    entries, new_cache, hashed = [], {}, 0
    for rel in rels:
        full = os.path.join(sc.root_abs, rel)
        try:
            s = os.lstat(full)
        except OSError:
            continue
        mode = stat.S_IMODE(s.st_mode)
        if stat.S_ISLNK(s.st_mode):
            try:
                target = os.readlink(full)
            except OSError:
                continue
            entries.append([rel, "l", mode, s.st_size, s.st_mtime_ns, target])
            continue
        if not stat.S_ISREG(s.st_mode):
            continue
        c = cache.get(rel) if isinstance(cache, dict) else None
        digest = None
        racy = abs(now - s.st_mtime_ns / 1e9) < RACY_SECONDS
        if (isinstance(c, list) and len(c) == 4 and c[0] == s.st_size and c[1] == s.st_mtime_ns
                and c[2] == s.st_ino and _is_hex64(c[3]) and not racy):
            digest = c[3]
        if digest is None:
            try:
                digest, _n = _hash_file(full)
            except OSError:
                continue
            hashed += 1
        new_cache[rel] = [s.st_size, s.st_mtime_ns, s.st_ino, digest]
        entries.append([rel, "f", mode, s.st_size, s.st_mtime_ns, digest])
    return entries, new_cache, hashed


def _read_state(env):
    s = rt.read_json(os.path.join(light_dir(env), "state.json"))
    return s if isinstance(s, dict) else {}


def _write_state(env, state):
    rt.private_dir(light_dir(env))
    rt.write_json_atomic(os.path.join(light_dir(env), "state.json"), state)


def scan_one(env, claim, state):
    """Scan one owned root; write the map when its tree changed. -> report."""
    rid, rel = claim["root_id"], claim.get("root")
    rep = {"root_id": rid, "root": rel, "scanned": False, "changed": False}
    if not isinstance(rel, str) or not rel:
        rep["reason"] = "no_root"
        return rep
    root_abs = os.path.join(os.path.realpath(env.home), rel)
    if not os.path.isdir(root_abs):
        rep["reason"] = "missing"
        return rep
    if mr.eligibility(env, rel)["status_only"]:
        rep["reason"] = "status_only"
        return rep
    t0 = time.time()
    cpath = os.path.join(cache_dir(env), rt._safe_root_id(rid) + ".json")
    cache = rt.read_json(cpath)
    entries, new_cache, hashed = scan_root(env, root_abs, cache if isinstance(cache, dict) else {})
    th = tree_hash(entries)
    if hashed or not isinstance(cache, dict) or len(cache) != len(new_cache):
        rt.private_dir(light_dir(env))
        rt.private_dir(cache_dir(env))
        rt.write_json_atomic(cpath, new_cache)
    me = ps.self_id(env)
    epoch = claim["root_epoch"]
    with write_lock(env):
        prev = read_map(env, rid)
        stale = prev is not None and map_order(prev)[:2] > (epoch, me)
        same = prev is not None and prev.get("owner_host_id") == me and prev.get("root_epoch") == epoch
        changed = (not stale) and (prev is None or not same or prev.get("tree_hash") != th)
        rev = (prev or {}).get("rev")
        if changed:
            rev = ((prev.get("rev") if same else 0) or 0) + 1
            write_map(env, {
                "schema": MAP_SCHEMA, "version": 1, "root_id": rid, "root": rel, "owner_host_id": me,
                "root_epoch": epoch, "rev": rev, "scanned_at": rt.iso(rt.now_ts()), "tree_hash": th,
                "entry_count": len(entries), "truncated": len(entries) > MAX_ENTRIES,
                "entries": entries[:MAX_ENTRIES]})
    state.setdefault("roots", {})[rid] = rt.now_ts()
    rep.update(scanned=True, changed=changed, stale=stale, files=len(entries), hashed=hashed, rev=rev,
               tree_hash=th, ms=int((time.time() - t0) * 1000))
    trace(env, "scan", root_id=rid, hashed=hashed, files=len(entries), changed=changed)
    return rep


# ---------------------------------------------------------------------------
# transcripts (B17)
# ---------------------------------------------------------------------------


def index_path(env, tid):
    return os.path.join(tx_dir(env), rt._safe_thread_id(tid) + ".json")


def replica_path(env, tid):
    return os.path.join(tx_dir(env), rt._safe_thread_id(tid) + ".jsonl")


def read_index(env, tid):
    idx = rt.read_json(index_path(env, tid))
    ok = (isinstance(idx, dict) and idx.get("thread_id") == tid and _int(idx.get("size"))
          and _is_hex64(idx.get("sha256")) and isinstance(idx.get("owner_host_id"), str))
    return idx if ok else None


def write_index(env, idx):
    rt.private_dir(light_dir(env))
    rt.private_dir(tx_dir(env))
    rt.write_json_atomic(index_path(env, idx["thread_id"]), idx)


def list_indexes(env):
    out = {}
    try:
        names = sorted(os.listdir(tx_dir(env)))
    except OSError:
        return out
    for n in names:
        if n.endswith(".json") and not n.startswith("."):
            tid = n[:-5]
            if rt.norm_uuid(tid) == tid:
                idx = read_index(env, tid)
                if idx:
                    out[tid] = idx
    return out


def _gen(idx):
    g = idx.get("gen") if isinstance(idx, dict) else None
    return g if _int(g) and g >= 0 else 0


def _anchors(idx):
    a = idx.get("anchors") if isinstance(idx, dict) else None
    return [x for x in (a or []) if isinstance(x, list) and len(x) == 2]


def pass_transcript(env, thread):
    """Index the owner's provider transcript of an open thread. -> report or None."""
    binding, path = mc.pick_binding(env, thread)
    if not path:
        return None
    tid = thread["thread_id"]
    me = ps.self_id(env)
    try:
        s = os.stat(path)
    except OSError:
        return None
    stat_key = [s.st_size, s.st_mtime_ns, s.st_ino]
    idx = read_index(env, tid)
    mine = (idx is not None and idx.get("source") == "provider" and idx.get("owner_host_id") == me
            and idx.get("session_id") == binding.get("session_id"))
    racy = abs(time.time() - s.st_mtime) < RACY_SECONDS
    if mine and idx.get("local_path") == path and idx.get("stat") == stat_key and not racy:
        return {"thread_id": tid, "size": idx["size"], "changed": False}
    try:
        digest, n, prefix = _hash_file_mark(path, idx["size"] if mine else 0)
    except OSError:
        return None
    with write_lock(env):
        if mine and (idx["size"], idx["sha256"]) == (n, digest):
            if idx.get("stat") != stat_key or idx.get("local_path") != path:
                write_index(env, dict(idx, stat=stat_key, local_path=path))
            return {"thread_id": tid, "size": n, "changed": False}
        anchors = (_anchors(idx) if mine else []) + [[n, digest]]
        # gen counts rewrites: it stays while the file only grew, and rises when
        # it shrank or changed below its old size, or another owner took over.
        gen = _gen(idx) if mine and prefix == idx["sha256"] else (_gen(idx) + 1 if idx is not None else 0)
        write_index(env, {
            "thread_id": tid, "owner_host_id": me, "provider": thread.get("provider"), "gen": gen,
            "session_id": binding.get("session_id"), "size": n, "sha256": digest, "anchors": anchors[-ANCHORS:],
            "observed_at": rt.iso(rt.now_ts()), "source": "provider", "local_path": path, "stat": stat_key})
    trace(env, "transcript_indexed", thread_id=tid, size=n)
    return {"thread_id": tid, "size": n, "changed": True}


def _source_path(env, t, idx):
    """Where this host reads the bytes of an indexed transcript, or None."""
    if idx.get("source") == "provider":
        return idx.get("local_path") if ps.owns(env, t) else None
    if ps.owns(env, t):
        return None
    p = replica_path(env, t["thread_id"])
    return p if os.path.isfile(p) else None


def transcript_delta(env, st, tid, rem, limit, tracker=None):
    """The next delta to bring a remote that holds `rem` = [owner, size, sha256]
    (None: nothing) up to this host's copy. -> (record or None, sha256 of the
    remote's first `end` bytes after it, known when `tracker` is given or the
    delta reaches the end). `tracker` (a dict a long-lived feed keeps per
    thread) carries a running hash so a large transcript streams in chunks
    without rereading its prefix each time."""
    idx = read_index(env, tid)
    t = st.load_thread(tid)
    if idx is None or t is None or t.get("owner_host_id") != idx.get("owner_host_id"):
        return None, None
    path = _source_path(env, t, idx)
    if path is None:
        return None, None
    n, h = idx["size"], idx["sha256"]
    nr, hr, rowner, rgen = 0, EMPTY_SHA, None, 0
    if isinstance(rem, list) and len(rem) in (3, 4) and _int(rem[1]) and rem[1] >= 0 and _is_hex64(rem[2]):
        nr, hr, rowner = rem[1], rem[2], rem[0]
        rgen = rem[3] if len(rem) == 4 and _int(rem[3]) else 0
    if (nr, hr) == (n, h):
        return None, None
    is_owner = ps.owns(env, t)
    reset = False
    if nr == 0:
        offset = 0
    elif nr < n and (
            [nr, hr] in _anchors(idx)
            or (tracker is not None and tracker.get("n") == nr and tracker["obj"].hexdigest() == hr)
            or (lambda ho: ho is not None and ho.hexdigest() == hr)(_hash_prefix(path, nr))):
        offset = nr
    elif is_owner or rowner != idx["owner_host_id"] or rgen < _gen(idx):
        # shrink or rewrite: the owner resends everything; so does any holder
        # whose copy descends from a later rewrite (a higher gen) than the receiver's
        offset, reset = 0, True
    else:
        return None, None
    if limit <= 0:
        return None, None
    end = min(n, offset + limit)
    try:
        with open(path, "rb") as f:
            f.seek(offset)
            data = f.read(end - offset)
    except OSError:
        return None, None
    if len(data) != end - offset:
        return None, None  # the live file is shorter than its index: the next pass reindexes
    h_end = h if end == n else None
    if tracker is not None:
        if end == n:
            tracker.clear()
        else:
            obj = tracker.get("obj") if tracker.get("n") == offset else None
            if obj is None:
                obj = _hash_prefix(path, offset) if offset else hashlib.sha256()
            if obj is not None:
                obj.update(data)
                tracker["obj"], tracker["n"] = obj, end
                h_end = obj.hexdigest()
    rec = {"thread_id": tid, "owner_host_id": idx["owner_host_id"], "provider": idx.get("provider"),
           "gen": _gen(idx), "session_id": idx.get("session_id"), "offset": offset, "end": end, "size": n, "sha256": h,
           "dsha256": _sha_bytes(data), "bytes": base64.b64encode(data).decode("ascii"), "reset": reset,
           "observed_at": idx.get("observed_at")}
    trace(env, "transcript_delta", thread_id=tid, offset=offset, end=end, size=n, reset=reset, nbytes=len(data))
    return rec, h_end


DELTA_KEYS = {"thread_id", "owner_host_id", "provider", "gen", "session_id", "offset", "end", "size", "sha256",
              "dsha256", "bytes", "reset", "observed_at"}


def _valid_delta(d):
    if not isinstance(d, dict) or set(d) - DELTA_KEYS or (DELTA_KEYS - {"observed_at"}) - set(d):
        return False
    return (rt.norm_uuid(d["thread_id"]) == d["thread_id"] and rt.norm_uuid(d["owner_host_id"]) == d["owner_host_id"]
            and d["provider"] in rt.PROVIDERS and isinstance(d["session_id"], str)
            and rt.SESSION_RE.match(d["session_id"]) is not None
            and all(_int(d[k]) and d[k] >= 0 for k in ("offset", "end", "size", "gen"))
            and d["offset"] <= d["end"] <= d["size"] <= MAX_REPLICA_BYTES
            and _is_hex64(d["sha256"]) and _is_hex64(d["dsha256"]) and isinstance(d["bytes"], str)
            and isinstance(d["reset"], bool) and (d.get("observed_at") is None or isinstance(d["observed_at"], str)))


def apply_delta(env, st, d):
    """Apply one transcript delta to the local replica. -> True when it changed."""
    if not _valid_delta(d):
        return False
    if env.peer().by_id(d["owner_host_id"]) is None:
        return False
    tid = d["thread_id"]
    t = st.load_thread(tid)
    if t is None or t.get("owner_host_id") != d["owner_host_id"] or ps.owns(env, t):
        return False  # unknown thread, a stale owner, or ours (our file is the source)
    try:
        data = base64.b64decode(d["bytes"].encode("ascii"), validate=True)
    except (ValueError, UnicodeError):
        return False
    if len(data) != d["end"] - d["offset"] or _sha_bytes(data) != d["dsha256"]:
        return False
    rpath = replica_path(env, tid)
    with write_lock(env):
        idx = read_index(env, tid)
        have = idx is not None and idx.get("source") == "replica" and os.path.isfile(rpath)
        n = os.path.getsize(rpath) if have else 0
        rt.private_dir(light_dir(env))
        rt.private_dir(tx_dir(env))
        if d["offset"] == 0 and (d["reset"] or n == 0):
            rt.write_atomic(rpath, data)
            anchors = []
        elif have and d["offset"] == n and not d["reset"] and d["gen"] == _gen(idx):
            with open(rpath, "ab") as f:
                f.write(data)
            anchors = _anchors(idx)
        else:
            return False  # a gap, an overlap or a rewrite we cannot judge: wait for a plan from the digest
        h, size = _hash_file(rpath)
        if d["end"] == d["size"] and (h != d["sha256"] or size != d["size"]):
            for p in (rpath, index_path(env, tid)):
                with contextlib.suppress(OSError):
                    os.unlink(p)
            trace(env, "transcript_rejected", thread_id=tid)
            return False
        if size == d["size"]:
            anchors = (anchors + [[size, h]])[-ANCHORS:]
        write_index(env, {
            "thread_id": tid, "owner_host_id": d["owner_host_id"], "provider": d["provider"], "gen": d["gen"],
            "session_id": d["session_id"], "size": size, "sha256": h, "anchors": anchors,
            "observed_at": d.get("observed_at"), "received_at": rt.iso(rt.now_ts()), "source": "replica"})
    trace(env, "transcript_applied", thread_id=tid, size=size, reset=d["reset"])
    return True


def replica_turn_text(env, thread):
    """(text, timestamp) of the latest assistant message in the replicated
    transcript of a thread owned elsewhere, or None (B17, B18)."""
    tid = thread.get("thread_id")
    if rt.norm_uuid(tid) != tid or thread.get("provider") not in rt.PROVIDERS:
        return None
    idx = read_index(env, tid)
    if idx is None or idx.get("source") != "replica" or idx.get("owner_host_id") != thread.get("owner_host_id"):
        return None
    path = replica_path(env, tid)
    if not os.path.isfile(path):
        return None
    return rt.turn_text(thread["provider"], path)


def decorate_show(env, shown, thread, event):
    """Peer topology: the age of what `show` returned, and where a replicated
    transcript came from (B18)."""
    now = rt.now_ts()
    t = rt.parse_iso(shown.get("message_at")) if shown.get("message_at") else None
    if t is None and shown.get("source") == "journal" and event:
        t = rt.parse_iso(event.get("committed_at"))
    if t is None:
        t = rt.parse_iso(thread.get("last_activity_at"))
    shown["age_seconds"] = max(0, int(now - t)) if t is not None else None
    tid = thread.get("thread_id")
    if shown.get("source") == "transcript" and thread.get("owner_host_id") != ps.self_id(env) \
            and rt.norm_uuid(tid) == tid:
        idx = read_index(env, tid)
        if idx is not None:
            shown["transcript_replicated_at"] = idx.get("received_at")
            shown["transcript_bytes"] = idx.get("size")


# ---------------------------------------------------------------------------
# the pass (B16, B17)
# ---------------------------------------------------------------------------


def owned_roots(env, st):
    me = ps.self_id(env)
    return {c["root_id"]: c for c in ps.list_claims(st) if c.get("owner_host_id") == me}


def _open_owned(env, st):
    return [t for t in st.list_threads()
            if isinstance(t.get("thread_id"), str) and ps.owns(env, t) and mc.eligibility(env, t)]


def _norm_roots(env, roots):
    out = set()
    for r in roots or []:
        rel = r
        if isinstance(r, str) and r.startswith("/"):
            home = os.path.realpath(env.home).rstrip("/")
            p = os.path.realpath(r)
            rel = p[len(home) + 1:] if p.startswith(home + "/") else r
        if isinstance(rel, str) and rel.startswith("~/"):
            rel = rel[2:]
        if isinstance(rel, str) and rt.ROOT_ID_RE.match(rel):
            out.add(rel)
        elif isinstance(rel, str) and rel:
            out.add(rt.root_id_of(rel.rstrip("/")))
    return out


def run_pass(env, reasons, roots=None):
    """One light pass. `reasons` is a list of strings; "safety" or "full"
    scans every owned root, any other reason only the hot roots (a working
    thread, new thread activity since the last scan, or no map yet). `roots`
    (home-relative paths or root ids) restricts the scan to those roots.
    Transcripts of open owned threads are always re-checked (a stat each).
    -> {"roots": [...], "transcripts": [...], "changed": bool, "ms": int, ...}"""
    t0 = time.time()
    reasons = [r for r in (reasons or ["manual"]) if isinstance(r, str)] or ["manual"]
    summary = {"ok": True, "reasons": reasons, "roots": [], "transcripts": [], "changed": False}
    st = rt.Store(env)
    rt.ensure_dir(light_dir(env))
    with _flock(env, "pass.lock"):
        owned = owned_roots(env, st)
        threads = _open_owned(env, st)
        state = _read_state(env)
        scanned_at = state.get("roots") if isinstance(state.get("roots"), dict) else {}
        full = bool({"safety", "full"} & set(reasons))
        want = _norm_roots(env, roots) if roots is not None else None
        hot = set()
        for t in st.list_threads():
            rid = t.get("root_id")
            if rid not in owned or not ps.owns(env, t):
                continue
            if t.get("status") == "working" or (rt.parse_iso(t.get("last_activity_at")) or 0) > scanned_at.get(rid, 0):
                hot.add(rid)
        for rid, claim in sorted(owned.items()):
            if want is not None:
                pick = rid in want
            else:
                pick = full or rid in hot or rid not in scanned_at or read_map(env, rid) is None
            if not pick:
                continue
            try:
                rep = scan_one(env, claim, state)
            except Exception as e:  # noqa: BLE001 -- one bad root must not stop the pass
                rep = {"root_id": rid, "scanned": False, "changed": False, "reason": "error", "detail": str(e)[:200]}
            summary["roots"].append(rep)
            summary["changed"] = summary["changed"] or bool(rep.get("changed"))
        for t in threads:
            try:
                rep = pass_transcript(env, t)
            except Exception as e:  # noqa: BLE001
                rep = {"thread_id": t["thread_id"], "changed": False, "error": str(e)[:200]}
            if rep is not None:
                summary["transcripts"].append(rep)
                summary["changed"] = summary["changed"] or bool(rep.get("changed"))
        state["last_pass_at"] = rt.now_ts()
        _write_state(env, state)
    if summary["changed"]:
        ps.kick(env, "light")  # replicate to the peers
        wake(env)  # and stream to the open observer feeds
    summary["ms"] = int((time.time() - t0) * 1000)
    return summary


def light_due(env):
    """Seconds until the next debounced light scan (0 when one is due), or
    None when no owned thread is working (only kicks and the safety pass run
    scans then). B16: `light_scan_seconds`, default 5."""
    st = rt.Store(env)
    if not any(t.get("status") == "working" and ps.owns(env, t) for t in st.list_threads()):
        return None
    last = _read_state(env).get("last_pass_at")
    last = last if isinstance(last, (int, float)) and not isinstance(last, bool) else 0
    return max(0.0, last + scan_seconds(env) - rt.now_ts())


# ---------------------------------------------------------------------------
# replication through peer-sync: one registered record kind (B11)
# ---------------------------------------------------------------------------


def _tuple(v):
    try:
        return tuple(v)
    except TypeError:
        return None


MAP_KEYS = {"schema", "version", "root_id", "root", "owner_host_id", "root_epoch", "rev", "scanned_at",
            "tree_hash", "entry_count", "truncated", "entries"}


def _valid_entry(e):
    if not (isinstance(e, list) and len(e) == 6):
        return False
    rel, typ, mode, size, mt, h = e
    if not (isinstance(rel, str) and 0 < len(rel) <= 4096 and not rel.startswith("/")
            and ".." not in rel.split("/") and typ in ("f", "l")):
        return False
    if not all(_int(x) and x >= 0 for x in (mode, size, mt)):
        return False
    if typ == "f":
        return _is_hex64(h)  # a file's field is its hash, never its bytes
    return isinstance(h, str) and len(h) <= 4096


def _valid_map(m):
    if not isinstance(m, dict) or set(m) - MAP_KEYS or not {
            "root_id", "owner_host_id", "root_epoch", "rev", "tree_hash", "entries"} <= set(m):
        return False
    return (isinstance(m["root_id"], str) and rt.ROOT_ID_RE.match(m["root_id"]) is not None
            and rt.norm_uuid(m["owner_host_id"]) == m["owner_host_id"]
            and _int(m["root_epoch"]) and _int(m["rev"]) and m["rev"] >= 1
            and _is_hex64(m["tree_hash"]) and isinstance(m["entries"], list) and len(m["entries"]) <= MAX_ENTRIES
            and all(_valid_entry(e) for e in m["entries"])
            and (m.get("root") is None or isinstance(m.get("root"), str))
            and (m.get("scanned_at") is None or isinstance(m.get("scanned_at"), str)))


def apply_map(env, st, m):
    """Store a replicated map when it outranks the one held. -> True when stored."""
    if not _valid_map(m) or env.peer().by_id(m["owner_host_id"]) is None:
        return False
    rid = m["root_id"]
    claim = ps.read_claim(st, rid)
    if claim is not None and ps._valid_claim(claim):
        if (claim["root_epoch"], claim["owner_host_id"]) > (m["root_epoch"], m["owner_host_id"]):
            return False  # a map of a claim that already lost
        if claim["owner_host_id"] == ps.self_id(env) and m["owner_host_id"] != claim["owner_host_id"]:
            return False  # this host owns the root: its own scan is the truth
    with write_lock(env):
        cur = read_heads(env).get(rid)
        if cur is not None and _tuple(cur) >= map_order(m):
            return False
        write_map(env, m)
    trace(env, "map_applied", root_id=rid, rev=m["rev"])
    return True


class LightKind:
    """B11: maps and transcript deltas ride the digest/exchange as one kind."""

    name = "light"
    empty = {}

    def digest(self, env, st):
        return {"maps": read_heads(env),
                "transcripts": {tid: [i["owner_host_id"], i["size"], i["sha256"], _gen(i)]
                                for tid, i in list_indexes(env).items()}}

    def export(self, env, st, remote, budget, full=None):
        remote = remote if isinstance(remote, dict) else {}
        rmaps = remote.get("maps") if isinstance(remote.get("maps"), dict) else {}
        rtx = remote.get("transcripts") if isinstance(remote.get("transcripts"), dict) else {}
        recs = []
        for rid, head in read_heads(env).items():
            r = _tuple(rmaps.get(rid))
            if r is None or r < tuple(head):
                m = read_map(env, rid)
                if m is not None:
                    recs.append({"k": "map", "map": m})
        left, more = EXPORT_BYTES, False
        for tid in sorted(list_indexes(env)):
            if left <= 0:
                more = True
                break
            rec, _h = transcript_delta(env, st, tid, rtx.get(tid), min(CHUNK, left))
            if rec is not None:
                recs.append({"k": "transcript", "delta": rec})
                left -= rec["end"] - rec["offset"] + 1
                more = more or rec["end"] < rec["size"]
        return recs, more

    def apply(self, env, st, records):
        n = 0
        for r in records:
            if not isinstance(r, dict):
                continue
            if r.get("k") == "map":
                n += 1 if apply_map(env, st, r.get("map")) else 0
            elif r.get("k") == "transcript":
                n += 1 if apply_delta(env, st, r.get("delta")) else 0
        if n:
            wake(env)
        return n


# ---------------------------------------------------------------------------
# the observer projection (I42): sender allowlists and the strict receiver
# ---------------------------------------------------------------------------


def _is_str(v):
    return isinstance(v, str)


def _str_or_none(v):
    return v is None or isinstance(v, str)


def _int_or_none(v):
    return v is None or _int(v)


def _safe_json(v, depth=0):
    """JSON of strings, numbers, bools, None, lists and dicts, no deeper than 4."""
    if v is None or isinstance(v, (str, bool, float)) or _int(v):
        return True
    if depth >= 4:
        return False
    if isinstance(v, list):
        return len(v) <= 200 and all(_safe_json(x, depth + 1) for x in v)
    if isinstance(v, dict):
        return len(v) <= 100 and all(isinstance(k, str) and _safe_json(x, depth + 1) for k, x in v.items())
    return False


BINDING_KEYS = ("host", "provider", "session_id", "transcript_path", "pane")
GEN_KEYS = ("generation_id", "created_at", "content_fingerprint", "source_host", "control_epoch", "complete_hosts")


def _binding_ok(b):
    return (isinstance(b, dict) and not set(b) - set(BINDING_KEYS)
            and all(_str_or_none(b.get(k)) for k in ("host", "provider", "session_id", "transcript_path"))
            and (b.get("pane") is None or (isinstance(b["pane"], dict) and _safe_json(b["pane"]))))


def _gen_ok(g):
    return g is None or (isinstance(g, dict) and not set(g) - set(GEN_KEYS) and _safe_json(g))


def _dict_or_none(v):
    return v is None or (isinstance(v, dict) and _safe_json(v))


THREAD_SPEC = {
    "schema": _str_or_none, "version": _int, "thread_id": _is_str,
    "caller_tag": _str_or_none, "provider": _str_or_none,
    "bindings": lambda v: isinstance(v, list) and len(v) <= 100 and all(_binding_ok(b) for b in v),
    "root": _str_or_none, "root_id": _str_or_none, "controller": _str_or_none, "control_epoch": _int,
    "worktree_lock": _str_or_none, "latest_source_generation": _gen_ok, "latest_conversation_generation": _gen_ok,
    "status": _str_or_none, "status_sequence": _int, "status_event_sequence": _int_or_none,
    "status_event_origin": _str_or_none, "last_activity_at": _str_or_none,
    "pinned": lambda v: isinstance(v, bool), "pending": _dict_or_none, "error": _dict_or_none,
    "created_at": _str_or_none, "updated_at": _str_or_none, "owner_host_id": _is_str, "rev": _int,
}

EVENT_SPEC = {
    "event_id": _is_str, "sequence": _int, "thread_id": _is_str, "thread_status_sequence": _int,
    "occurred_at": _is_str, "committed_at": _is_str, "host": _is_str, "control_epoch": _int,
    "provider": _is_str, "root": _str_or_none, "caller_tag": _str_or_none, "status": _is_str,
    "message": _str_or_none, "message_truncated": lambda v: isinstance(v, bool),
    "origin_host_id": _is_str, "origin_sequence": _int,
}

CLAIM_SPEC = {
    "root_id": _is_str, "root": _str_or_none, "kind": _is_str, "root_epoch": _int, "owner_host_id": _is_str,
    "owner": _str_or_none, "thread_id": _str_or_none, "updated_at": _str_or_none,
}

ENVELOPES = {"thread": {"record", "thread"}, "root_claim": {"record", "claim"},
             "event": {"record", "event", "cursor"}, "map": {"record", "map"}, "transcript": {"record", "delta"},
             "hello": {"record", "alias", "host_id", "membership", "role", "cursor"},
             "caught_up": {"record", "cursor"}}

# A key matching this is named as forbidden in a rejection (the allowlist
# already refuses it; this only picks the label).
FORBIDDEN_RE = re.compile(r"subscri|secret|token|hmac|bearer|url|auth|password|payload|object|content(?!_fingerprint)"
                          r"|patch|bundle|tombstone|checkpoint|archive|blob", re.I)


def sanitize_thread(t):
    """The thread record an observer may hold: allowlisted keys only, so
    `local` (and any field a later unit adds) never leaves the peer."""
    out = {}
    for k, check in THREAD_SPEC.items():
        if k not in t:
            continue
        v = t[k]
        if k == "bindings" and isinstance(v, list):
            v = [{bk: bv for bk, bv in b.items() if bk in BINDING_KEYS} for b in v if isinstance(b, dict)]
        elif k in ("latest_source_generation", "latest_conversation_generation") and isinstance(v, dict):
            v = {gk: gv for gk, gv in v.items() if gk in GEN_KEYS}
        if check(v):
            out[k] = v
    return out


def _sanitize_flat(rec, spec):
    return {k: v for k, v in rec.items() if k in spec and spec[k](v)}


def _key_reason(k):
    return ("forbidden_field:%s" if FORBIDDEN_RE.search(str(k)) else "unknown_field:%s") % str(k)[:40]


def _strict(rec, spec, required):
    """None when `rec` conforms, else the reason it is rejected."""
    if not isinstance(rec, dict):
        return "not_an_object"
    for k in rec:
        if k not in spec:
            return _key_reason(k)
    for k in required:
        if k not in rec:
            return "missing_field:%s" % k
    for k, v in rec.items():
        if not spec[k](v):
            return "bad_field:%s" % k
    return None


def reject_reason(rec):
    """The reason a feed record is outside the observer allowlist, or None."""
    if not isinstance(rec, dict) or not isinstance(rec.get("record"), str):
        return "no_record_type"
    kind = rec["record"]
    if kind not in ENVELOPES:
        return "unknown_record:%s" % kind[:40]
    for k in rec:
        if k not in ENVELOPES[kind]:
            return _key_reason(k)
    if kind == "thread":
        r = _strict(rec.get("thread"), THREAD_SPEC, ("thread_id", "owner_host_id", "control_epoch", "bindings"))
        if r is None and rt.norm_uuid(rec["thread"]["thread_id"]) != rec["thread"]["thread_id"]:
            r = "bad_field:thread_id"
        return r
    if kind == "root_claim":
        return _strict(rec.get("claim"), CLAIM_SPEC, ("root_id", "root_epoch", "owner_host_id", "kind"))
    if kind == "event":
        return _strict(rec.get("event"), EVENT_SPEC,
                       ("event_id", "sequence", "thread_id", "status", "origin_host_id", "origin_sequence"))
    if kind == "map":
        m = rec.get("map")
        for k in (m if isinstance(m, dict) else ()):
            if k not in MAP_KEYS:
                return _key_reason(k)
        return None if _valid_map(m) else "bad_map"
    if kind == "transcript":
        d = rec.get("delta")
        for k in (d if isinstance(d, dict) else ()):
            if k not in DELTA_KEYS:
                return _key_reason(k)
        return None if _valid_delta(d) else "bad_delta"
    return None


def receive_record(env, st, rec):
    """The observer's strict receiver: applies one feed record to the local
    peer/ store. -> (outcome, detail): outcome is "applied", "duplicate",
    "info" or "rejected"; a rejected record changes nothing. The receiver
    has no path to a hook, a take, a start or a subscription."""
    why = reject_reason(rec)
    if why:
        return "rejected", why
    kind = rec["record"]
    if kind in ("hello", "caught_up"):
        return "info", kind
    with st.lock():
        if kind == "thread":
            ok = ps.import_thread(env, st, rec["thread"])
        elif kind == "root_claim":
            ok = ps.import_claim(env, st, rec["claim"])
        elif kind == "event":
            ok = bool(ps.EventsKind().apply(env, st, [rec["event"]]))
            if ok:
                rt.notify_waiters(st)
        elif kind == "map":
            ok = apply_map(env, st, rec["map"])
        else:
            ok = apply_delta(env, st, rec["delta"])
    if ok and kind in ("map", "transcript"):
        wake(env)
    return ("applied" if ok else "duplicate"), kind


# ---------------------------------------------------------------------------
# the feed, served by a peer (B18)
# ---------------------------------------------------------------------------


class MultiWaiter:
    """Wake FIFOs in every directory a change can announce itself in: journal
    commits and imports, thread-record saves, claim kicks and light changes."""

    def __init__(self, st, env):
        self.waiters = []
        try:
            for d in (st.waiters, st.control_waiters, st.kick_waiters, waiters_dir(env)):
                self.waiters.append(rt.Waiter(st, d))
        except BaseException:
            self.close()
            raise

    def fds(self):
        return [w.rfd for w in self.waiters]

    def drain(self):
        for w in self.waiters:
            w.drain()

    def close(self):
        for w in self.waiters:
            w.close()


class FeedState:
    """What this feed has already written (or what the observer says it has)."""

    def __init__(self, st, after, have):
        self.pos = dict(after)
        self.reader = pw.Reader(st.journal)
        self.threads, self.claims, self.maps, self.tx, self.trk = {}, {}, {}, {}, {}
        have = have if isinstance(have, dict) else {}
        for rid, h in (have.get("maps") if isinstance(have.get("maps"), dict) else {}).items():
            if isinstance(h, list):
                self.maps[rid] = tuple(h)
        for tid, v in (have.get("transcripts") if isinstance(have.get("transcripts"), dict) else {}).items():
            if isinstance(v, list) and len(v) in (3, 4):
                self.tx[tid] = v


def feed_round(env, st, fs, emit):
    """Emit everything that changed since the last round, in an order a
    receiver can apply it: claims, threads, events, maps, transcripts."""
    n = 0
    for c in ps.list_claims(st):
        key = ps.claim_order(c)
        if fs.claims.get(c["root_id"]) != key:
            emit({"record": "root_claim", "claim": _sanitize_flat(c, CLAIM_SPEC)})
            fs.claims[c["root_id"]] = key
            n += 1
    for t in sorted(st.list_threads(), key=lambda x: str(x.get("thread_id"))):
        tid = t.get("thread_id")
        if not isinstance(tid, str) or not ps._valid_thread(env, t):
            continue
        key = ps.thread_order(t)
        if fs.threads.get(tid) != key:
            emit({"record": "thread", "thread": sanitize_thread(t)})
            fs.threads[tid] = key
            n += 1
    for ev, cur in fs.reader.read_new(fs.pos):
        emit({"record": "event", "event": _sanitize_flat(ev, EVENT_SPEC), "cursor": cur})
        n += 1
    for rid, head in sorted(read_heads(env).items()):
        if fs.maps.get(rid) != tuple(head):
            m = read_map(env, rid)
            if m is not None and _valid_map(m):
                emit({"record": "map", "map": {k: v for k, v in m.items() if k in MAP_KEYS}})
                n += 1
            fs.maps[rid] = tuple(head)
    for tid in sorted(list_indexes(env)):
        rem = fs.tx.get(tid)
        tracker = fs.trk.setdefault(tid, {})
        while True:
            rec, h_end = transcript_delta(env, st, tid, rem, FEED_CHUNK, tracker=tracker)
            if rec is None:
                break
            emit({"record": "transcript", "delta": rec})
            n += 1
            if not h_end:
                break  # no running hash: leave `rem` alone, the next round replans from a read
            rem = fs.tx[tid] = [rec["owner_host_id"], rec["end"], h_end, rec["gen"]]
    return n


def _read_stdin_line(timeout):
    """One line of stdin with a deadline (the observer's `have` document)."""
    buf = b""
    end = time.time() + timeout
    while b"\n" not in buf:
        left = end - time.time()
        if left <= 0:
            return None
        r, _w, _x = select.select([0], [], [], left)
        if not r:
            return None
        chunk = os.read(0, 65536)
        if not chunk:
            return None
        buf += chunk
    return buf.split(b"\n", 1)[0]


FEED_USAGE = "observer-feed [--cursor <c>] [--have-stdin] [--once]"


def cmd_observer_feed(env, args):
    """B18, served by a peer. Writes one JSON line per allowlisted record,
    `caught_up` after the backlog, then blocks on the waiter FIFOs and writes
    each later change. With `--have-stdin` the observer's first stdin line says
    which maps and transcript bytes it already holds, and the feed ends when
    stdin reaches EOF (the observer or its ssh connection is gone)."""
    after, have_stdin, once = {}, False, False
    i = 0
    while i < len(args):
        a = args[i]
        if a == "--cursor" and i + 1 < len(args):
            after = ps.decode_cursor(args[i + 1])
            if after is None:
                return rt.usage_error("observer-feed: bad --cursor")
            i += 2
        elif a == "--have-stdin":
            have_stdin = True
            i += 1
        elif a == "--once":
            once = True
            i += 1
        else:
            return rt.usage_error(FEED_USAGE)
    pcfg = env.peer()
    if pcfg.role != "peer":
        rt.err("observer-feed is served by peers (this host is %s)" % pcfg.role)
        return rt.EX_MODE
    have = {}
    if have_stdin:
        line = _read_stdin_line(30)
        if line is not None:
            try:
                have = json.loads(line.decode("ascii"))
            except (ValueError, UnicodeError):
                return rt.usage_error("observer-feed: unreadable have document on stdin")
    st = rt.Store(env)

    def emit(obj):
        sys.stdout.write(rt.jdump(obj) + "\n")
        sys.stdout.flush()

    waiter = None
    try:
        with st.lock():
            waiter = MultiWaiter(st, env)  # registered inside the lock that reads the state
            head = ps.head_cursor(st)
        fs = FeedState(st, after, have)
        emit({"record": "hello", "alias": env.host(), "host_id": pcfg.self_id, "membership": pcfg.fingerprint,
              "role": "peer", "cursor": head})
        while True:
            waiter.drain()  # before the reads: a byte after this is not lost
            feed_round(env, st, fs, emit)
            emit({"record": "caught_up", "cursor": ps.encode_cursor(fs.pos)})
            if once:
                return 0
            r, _w, _x = select.select(waiter.fds() + ([0] if have_stdin else []), [], [])
            if 0 in r:
                try:
                    data = os.read(0, 65536)
                except OSError:
                    data = b""
                if not data:
                    return 0  # the observer is gone
    except (BrokenPipeError, ConnectionResetError):
        return 0
    finally:
        if waiter is not None:
            waiter.close()


# ---------------------------------------------------------------------------
# observer-follow, run by the observer (B18)
# ---------------------------------------------------------------------------


def _backoff():
    raw = os.environ.get("RW_THREADS_FEED_BACKOFF")  # test seam: "0.3,0.6,1"
    if raw:
        try:
            vals = tuple(float(x) for x in raw.split(",") if x.strip())
            if vals:
                return vals
        except ValueError:
            pass
    return BACKOFF


def _stable_seconds():
    try:
        return float(os.environ.get("RW_THREADS_FEED_STABLE", ""))
    except ValueError:
        return STABLE_SECONDS


def feeds_path(env):
    return os.path.join(env.authority_dir(), "observer-feeds.json")


class Feeds:
    """Per-peer feed status, persisted to peer/observer-feeds.json."""

    def __init__(self, env):
        self.env = env
        self.mu = threading.Lock()
        self.doc = {}
        self.last_write = 0.0

    def note(self, alias, force=False, **kw):
        with self.mu:
            cur = self.doc.setdefault(alias, {"alias": alias, "state": "starting", "applied": 0, "rejected": 0,
                                              "records": 0, "reconnects": 0})
            for k, v in kw.items():
                if k.startswith("add_"):
                    cur[k[4:]] = cur.get(k[4:], 0) + v
                else:
                    cur[k] = v
            now = time.time()
            if force or now - self.last_write > 2:
                self.last_write = now
                rt.private_dir(self.env.authority_dir())
                rt.write_json_atomic(feeds_path(self.env), {"at": rt.iso(rt.now_ts()), "feeds": self.doc})


class FeedWorker(threading.Thread):
    """One blocking feed to one peer: connect, apply every line, reconnect
    with the observer's cursor after 15, 30, then 60 seconds. It blocks in
    readline() (a blocking stream, not a polling loop)."""

    def __init__(self, env, alias, feeds, stop, once):
        super().__init__(daemon=True, name="feed-" + alias)
        self.env, self.alias, self.feeds, self.stop_ev, self.once = env, alias, feeds, stop, once
        self.proc = None
        self.caught_up = threading.Event()
        self.result = "starting"

    def close(self):
        p = self.proc
        if p is None:
            return
        with contextlib.suppress(Exception):
            p.stdin.close()
        with contextlib.suppress(OSError):
            p.terminate()

    def connect_once(self):
        """One feed connection. -> (hello received, ssh exit code)."""
        env, alias = self.env, self.alias
        st = rt.Store(env)
        with st.lock():
            cursor = ps.head_cursor(st)
        have = {"maps": read_heads(env), "transcripts": {tid: [i["owner_host_id"], i["size"], i["sha256"], _gen(i)]
                                                           for tid, i in list_indexes(env).items()}}
        argv = rt.ssh_argv(env, rt.remote_command(psy.peer_args(
            env, ["observer-feed", "--cursor", cursor, "--have-stdin"])), True, dest=alias)
        rt.private_dir(env.authority_dir())
        with open(os.path.join(env.authority_dir(), "observer-feed-%s.err" % alias), "ab") as ef:
            try:
                self.proc = subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=ef,
                                             close_fds=True)
            except OSError as e:
                self.feeds.note(alias, state="error", error="spawn: %s" % e, force=True)
                return False, None
        proc = self.proc
        with contextlib.suppress(OSError):
            proc.stdin.write(rt.jdump(have).encode("ascii") + b"\n")
            proc.stdin.flush()
        delivered = False
        entry = env.peer().by_alias(alias)
        for raw in iter(proc.stdout.readline, b""):
            if self.stop_ev.is_set():
                break
            try:
                rec = json.loads(raw.decode("utf-8", "replace"))
            except ValueError:
                self.feeds.note(alias, add_rejected=1, last_rejected="unreadable_line")
                continue
            kind = rec.get("record") if isinstance(rec, dict) else None
            if kind == "hello":
                if rec.get("host_id") != entry["host_id"] or rec.get("membership") != env.peer().fingerprint:
                    self.feeds.note(alias, state="error", error="hello does not match the roster", force=True)
                    break
                delivered = True
                self.feeds.note(alias, state="connected", connected_at=rt.iso(rt.now_ts()), error=None, force=True)
            elif not delivered:
                break  # nothing is accepted before the hello
            outcome, detail = receive_record(env, st, rec)
            if outcome == "rejected":
                self.feeds.note(alias, add_rejected=1, last_rejected=detail)
            else:
                self.feeds.note(alias, add_records=1, add_applied=1 if outcome == "applied" else 0,
                                last_record_at=rt.iso(rt.now_ts()))
            if kind == "caught_up":
                self.caught_up.set()
                self.feeds.note(alias, caught_up_at=rt.iso(rt.now_ts()), force=True)
                if self.once:
                    break
        self.close()
        try:
            rc = proc.wait(timeout=10)
        except subprocess.TimeoutExpired:
            proc.kill()
            rc = proc.wait()
        return delivered, rc

    def run(self):
        delays = _backoff()
        fails = 0
        while not self.stop_ev.is_set():
            started = time.time()
            self.feeds.note(self.alias, state="connecting", force=True)
            try:
                delivered, rc = self.connect_once()
            except Exception as e:  # noqa: BLE001 -- the follower outlives any one feed
                delivered, rc = False, None
                self.feeds.note(self.alias, error="feed: %s" % str(e)[:200])
            if self.once:
                self.result = "done" if self.caught_up.is_set() else ("unreachable" if rc in (None, 255) else "failed")
                self.feeds.note(self.alias, state=self.result, force=True)
                return
            fails = 0 if (delivered and time.time() - started >= _stable_seconds()) else fails + 1
            delay = delays[min(fails - 1, len(delays) - 1)]
            self.feeds.note(self.alias, state="down" if rc in (None, 255) else "reconnecting", last_exit=rc,
                            retry_in=delay, add_reconnects=1, force=True)
            if self.stop_ev.wait(delay):
                return


def cmd_observer_follow(env, args):
    """B18, run by an observer: one feed per peer in roster order, applied
    through the strict receiver into this host's own peer/ store."""
    once = status = as_json = False
    for a in args:
        if a == "--once":
            once = True
        elif a == "--status":
            status = True
        elif a == "--json":
            as_json = True
        else:
            return rt.usage_error("observer-follow [--once] [--status [--json]]")
    pcfg = env.peer()
    if pcfg.role != "observer":
        rt.err("observer-follow runs on an observer (this host is %s)" % pcfg.role)
        return rt.EX_MODE
    if status:
        doc = rt.read_json(feeds_path(env)) or {"feeds": {}}
        if as_json:
            sys.stdout.write(rt.jdump(doc) + "\n")
        else:
            for alias, f in sorted((doc.get("feeds") or {}).items()):
                sys.stdout.write("%s: %s, %d records (%d applied, %d rejected), last record %s\n" % (
                    alias, f.get("state"), f.get("records", 0), f.get("applied", 0), f.get("rejected", 0),
                    f.get("last_record_at") or "never"))
        return 0
    reason = pcfg.block_reason()
    if reason:
        rt.err("blocked in the peer topology (%s)" % reason)
        return rt.EX_MODE
    peers = pcfg.peers()
    if not peers:
        rt.err("no peers in the roster")
        return rt.EX_FAIL
    if not once:
        # One follower per namespace: a tmux reload launches another, which
        # exits 0 while the first still holds this lock (held until exit).
        rt.ensure_dir(light_dir(env))
        lock_fd = os.open(os.path.join(light_dir(env), "follow.lock"), os.O_RDWR | os.O_CREAT, 0o600)
        try:
            fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            os.close(lock_fd)
            return 0
    stop = threading.Event()
    feeds = Feeds(env)
    workers = [FeedWorker(env, e["alias"], feeds, stop, once) for e in peers]

    def finish(_sig=None, _frm=None):
        stop.set()
        for w in workers:
            w.close()
        raise SystemExit(143)

    signal.signal(signal.SIGTERM, finish)
    signal.signal(signal.SIGHUP, finish)
    for w in workers:
        w.start()
    try:
        if once:
            for w in workers:
                w.join()
            summary = {w.alias: w.result for w in workers}
            sys.stdout.write(rt.jdump({"result": "once", "feeds": summary}) + "\n")
            return 0 if any(v == "done" for v in summary.values()) else rt.EX_UNREACHABLE
        stop.wait()  # blocks until a signal ends it
        return 0
    except KeyboardInterrupt:
        return 130
    finally:
        stop.set()
        for w in workers:
            w.close()


def cmd_observer_ingest(env, args):
    """Internal: apply feed records read from stdin through the strict
    receiver (what observer-follow does per line); prints the outcome counts."""
    if args:
        return rt.usage_error("observer-ingest")
    if env.peer().role != "observer":
        rt.err("observer-ingest runs on an observer")
        return rt.EX_MODE
    st = rt.Store(env)
    counts, reasons = {}, []
    for raw in sys.stdin.buffer:
        try:
            rec = json.loads(raw.decode("utf-8", "replace"))
        except ValueError:
            counts["rejected"] = counts.get("rejected", 0) + 1
            reasons.append("unreadable_line")
            continue
        outcome, detail = receive_record(env, st, rec)
        counts[outcome] = counts.get(outcome, 0) + 1
        if outcome == "rejected":
            reasons.append(detail)
    sys.stdout.write(rt.jdump({"result": "ingested", "counts": counts, "rejected": reasons}) + "\n")
    return 0


# ---------------------------------------------------------------------------
# light-pass command and registration
# ---------------------------------------------------------------------------


def cmd_light_pass(env, args):
    as_json = False
    roots = []
    reasons = ["manual"]
    i = 0
    while i < len(args):
        a = args[i]
        if a == "--json":
            as_json = True
            i += 1
        elif a == "--root" and i + 1 < len(args):
            roots.append(args[i + 1])
            i += 2
        elif a == "--full":
            reasons.append("full")
            i += 1
        elif a == "--due":
            sys.stdout.write(rt.jdump({"due_seconds": light_due(env)}) + "\n")
            return 0
        else:
            return rt.usage_error("light-pass [--root <dir>]... [--full] [--due] [--json]")
    if roots:
        owned = owned_roots(env, rt.Store(env))
        for rid in _norm_roots(env, roots):
            if rid not in owned:
                rt.err("this host holds no root claim for %s" % rid)
                return rt.EX_FAIL
    summary = run_pass(env, reasons, roots or None)
    if as_json:
        sys.stdout.write(rt.jdump(summary) + "\n")
    else:
        for r in summary["roots"]:
            sys.stdout.write("root %s: %s\n" % (r.get("root") or r["root_id"], (
                "rev %s, %d files, %d hashed%s" % (r.get("rev"), r.get("files", 0), r.get("hashed", 0),
                                                   ", changed" if r.get("changed") else "")
                if r.get("scanned") else "not scanned (%s)" % r.get("reason"))))
        for t in summary["transcripts"]:
            sys.stdout.write("transcript %s: %d bytes%s\n" % (t["thread_id"], t.get("size", 0),
                                                              ", changed" if t.get("changed") else ""))
        sys.stdout.write("%d ms\n" % summary["ms"])
    return 0


def register():
    ps.register_kind(LightKind())
    pcli.register("light-pass", cmd_light_pass)
    pcli.register("observer-feed", cmd_observer_feed, mutating=False)
    pcli.register("observer-follow", cmd_observer_follow, mutating=False)
    pcli.register("observer-ingest", cmd_observer_ingest, mutating=False)
