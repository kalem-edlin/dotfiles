"""peer_store -- the replicated peer store: claims, origins, cursors, merge (B8-B11).

The peer store is `$STATE/peer/` (B3, I36). It reuses the authority Store
(rwthreads.Store roots at `peer/` in the peer topology), so threads/,
bindings/, journal.jsonl, seen/, waiters/ and hooks/ look as they do there.
This module adds:

  cursors      `c1.` + unpadded base64url of canonical JSON {origin: seq}
  origins      peer/origins.json: highest sequence held per origin host ID
  thread claim (control_epoch, owner_host_id), then rev; `controller` (alias)
               follows the claim; `local` is never replicated
  root claims  peer/root-claims/<root_id>.json, (root_epoch, owner_host_id)
  kicks        peer/kicks/*.kick + FIFOs in peer/kick-waiters/ (B11)
  replication  digest / export_for / import_records over registered record
               kinds. Later units add kinds with register_kind() (checkpoints,
               light state); nothing else changes.

Imports are idempotent and never run hooks or claim subscriptions: imported
events only wake watchers. An origin's events are imported in sequence order
and only above the highest sequence already held, so every peer's journal is
in origin_sequence order per origin and a cursor is valid on any peer.

Not a script: rwthreads.py injects `rt` and `pc` (peer_config).
"""

from __future__ import annotations

import base64
import contextlib
import json
import os
import re
import time
from typing import Any

rt: Any = None  # rwthreads
pc: Any = None  # peer_config

CURSOR_PREFIX = "c1."
MAX_CURSOR_CHARS = 32768
EXPORT_EVENT_LIMIT = 2000
KICK_CAP = 256
_CLAIM_ID_RE = re.compile(r"^[0-9]{1,20}$")


# ---------------------------------------------------------------------------
# cursors (B10)
# ---------------------------------------------------------------------------


def encode_cursor(pos):
    """Opaque cursor of a {origin_host_id: last_sequence} map."""
    clean = {o: n for o, n in (pos or {}).items() if rt._is_int(n) and n > 0}
    raw = json.dumps(clean, sort_keys=True, separators=(",", ":")).encode("ascii")
    return CURSOR_PREFIX + base64.urlsafe_b64encode(raw).decode("ascii").rstrip("=")


def decode_cursor(text):
    """-> {origin: sequence} or None when `text` is not a cursor."""
    if not isinstance(text, str) or not text.startswith(CURSOR_PREFIX) or len(text) > MAX_CURSOR_CHARS:
        return None
    body = text[len(CURSOR_PREFIX):]
    try:
        doc = json.loads(base64.urlsafe_b64decode(body + "=" * (-len(body) % 4)).decode("ascii"))
    except (ValueError, UnicodeError):
        return None
    if not isinstance(doc, dict):
        return None
    out = {}
    for o, n in doc.items():
        if rt.norm_uuid(o) is None or not rt._is_int(n) or n < 0:
            return None
        out[o] = n
    return out


def merge_max(a, b):
    out = dict(a)
    for o, n in b.items():
        if n > out.get(o, 0):
            out[o] = n
    return out


# ---------------------------------------------------------------------------
# origins (B10)
# ---------------------------------------------------------------------------


def read_origins(st):
    doc = rt.read_json(st.origins_path)
    if not isinstance(doc, dict):
        return {}
    return {o: n for o, n in doc.items() if rt.norm_uuid(o) and rt._is_int(n) and n > 0}


def note_origin(st, origin, seq):
    """Raise the held position of `origin` (the caller holds st.lock())."""
    pos = read_origins(st)
    if seq > pos.get(origin, 0):
        pos[origin] = seq
        rt.ensure_dir(st.root)
        rt.write_json_atomic(st.origins_path, pos)


def head_cursor(st):
    return encode_cursor(read_origins(st))


def cursor_expired(meta, pos):
    """True when a cursor names an origin position older than the first event
    that origin still has in the journal (pruned: events may be missing)."""
    fb = meta.get("first_by_origin")
    if not isinstance(fb, dict):
        return False
    for o, n in pos.items():
        first = fb.get(o)
        if rt._is_int(first) and n + 1 < first:
            return True
    return False


# ---------------------------------------------------------------------------
# thread claims (B8)
# ---------------------------------------------------------------------------


def self_id(env):
    return env.peer().self_id


def owns(env, thread):
    sid = self_id(env)
    return sid is not None and thread.get("owner_host_id") == sid


def stamp_new_thread(env, thread):
    thread["controller"] = env.host()
    thread["owner_host_id"] = self_id(env)
    thread["rev"] = 0
    thread["local"] = {}  # local-only fields (never replicated)


def stamp_save(env, thread):
    """Every save by the winning owner increments rev (B8). A copy this host
    does not own is never advanced: it must not outrank the owner's record."""
    if "local" not in thread or not isinstance(thread.get("local"), dict):
        thread["local"] = {}
    if owns(env, thread):
        thread["rev"] = (thread.get("rev") if rt._is_int(thread.get("rev")) else 0) + 1


def thread_order(t):
    ep = t.get("control_epoch")
    rev = t.get("rev")
    return (ep if rt._is_int(ep) else 0, t.get("owner_host_id") or "", rev if rt._is_int(rev) else 0)


def claim_of(t):
    return {"control_epoch": t.get("control_epoch"), "owner_host_id": t.get("owner_host_id"),
            "controller": t.get("controller"), "rev": t.get("rev")}


def log_lost(st, kind, key, lost, winner):
    """B8: a claim this host held and lost, appended to claim-history.jsonl."""
    rt.ensure_dir(st.root)
    rt.append_line(st.claim_history, {"at": rt.iso(rt.now_ts()), "kind": kind, "id": key,
                                      "lost": lost, "winner": winner})
    if lost.get("owner_host_id") == self_id(st.env):
        # B23: this host lost a claim it held. peer_take.recover_lost (the loop's
        # next pass, or peer-sync) stops the stale provider and preserves any
        # unique content; here only a marker is left, since the lock is held.
        with contextlib.suppress(OSError):
            d = os.path.join(st.root, "recovery", "pending")
            os.makedirs(d, mode=0o700, exist_ok=True)
            rt.write_json_atomic(os.path.join(d, "%s-%s-%s.json" % (
                kind, key, lost.get("control_epoch", lost.get("root_epoch")))),
                {"kind": kind, "id": key, "lost": lost, "winner": winner, "at": rt.iso(rt.now_ts())})


def write_thread_raw(st, t):
    """Store a replicated record verbatim (no rev bump, no updated_at)."""
    rt.write_json_atomic(st.thread_path(t["thread_id"]), t)
    st.bump_control_revision()


def _valid_thread(env, rec):
    return (isinstance(rec, dict) and rt.norm_uuid(rec.get("thread_id")) == rec.get("thread_id")
            and rt.norm_uuid(rec.get("owner_host_id")) == rec.get("owner_host_id")
            and rt._is_int(rec.get("control_epoch")) and isinstance(rec.get("bindings"), list))


def import_thread(env, st, rec):
    """-> True when the record replaced or created the local one."""
    if not _valid_thread(env, rec):
        return False
    rec = {k: v for k, v in rec.items() if k != "local"}
    alias = env.peer().alias_of(rec["owner_host_id"])
    if alias:
        rec["controller"] = alias  # keep the alias in step with the claim
    cur = st.load_thread(rec["thread_id"])
    if cur is None:
        rec["local"] = {}
        write_thread_raw(st, rec)
        return True
    if thread_order(rec) <= thread_order(cur):
        return False
    if (rec["control_epoch"], rec["owner_host_id"]) != (cur.get("control_epoch"), cur.get("owner_host_id")):
        log_lost(st, "thread", cur["thread_id"], claim_of(cur), claim_of(rec))
    rec["local"] = cur.get("local") if isinstance(cur.get("local"), dict) else {}
    write_thread_raw(st, rec)
    return True


# ---------------------------------------------------------------------------
# root claims (B9)
# ---------------------------------------------------------------------------


def claim_path(st, rid):
    return os.path.join(st.root_claims, rt._safe_root_id(rid) + ".json")


def read_claim(st, rid):
    c = rt.read_json(claim_path(st, rid))
    return c if isinstance(c, dict) else None


def list_claims(st):
    out = []
    try:
        names = sorted(os.listdir(st.root_claims))
    except OSError:
        return out
    for n in names:
        if n.endswith(".json") and not n.startswith("."):
            c = rt.read_json(os.path.join(st.root_claims, n))
            if _valid_claim(c):
                out.append(c)
    return out


def claim_order(c):
    return (c.get("root_epoch") if rt._is_int(c.get("root_epoch")) else 0,
            c.get("owner_host_id") or "", c.get("updated_at") or "", c.get("thread_id") or "")


def _valid_claim(c):
    return (isinstance(c, dict) and isinstance(c.get("root_id"), str)
            and _CLAIM_ID_RE.match(c["root_id"]) and rt._is_int(c.get("root_epoch"))
            and rt.norm_uuid(c.get("owner_host_id")) == c.get("owner_host_id")
            and (c.get("thread_id") is None or rt.norm_uuid(c.get("thread_id")) == c.get("thread_id"))
            and c.get("kind") in rt.ROOT_KINDS)


def write_claim(env, st, claim):
    rt.ensure_dir(st.root_claims)
    claim["updated_at"] = rt.iso(rt.now_ts())
    rt.write_json_atomic(claim_path(st, claim["root_id"]), claim)
    kick(env, "claim")


def root_kind(env, root):
    return "git" if os.path.exists(os.path.join(env.home, root, ".git")) else "plain"


def sync_root_claim(env, st, thread):
    """Take or refresh this thread's claim on its root (replaces the worktree
    lock file). A root claimed by another thread or host is never taken over:
    the thread keeps `worktree_lock: null`. A thread-less claim of this host
    is adopted by the thread."""
    rid = thread.get("root_id")
    if not rid:
        thread["worktree_lock"] = None
        return
    me = self_id(env)
    held = read_claim(st, rid)
    if held is not None and _valid_claim(held):
        if held["owner_host_id"] == me and held.get("thread_id") in (thread["thread_id"], None):
            if held.get("thread_id") is None:
                write_claim(env, st, dict(held, thread_id=thread["thread_id"], root=thread.get("root") or held.get("root")))
            thread["worktree_lock"] = rid
        else:
            thread["worktree_lock"] = None
        return
    write_claim(env, st, {
        "root_id": rid, "root": thread.get("root"), "kind": root_kind(env, thread["root"]),
        "root_epoch": 1, "owner_host_id": me, "owner": env.host(),
        "thread_id": thread["thread_id"], "updated_at": None})
    thread["worktree_lock"] = rid


def release_root_claim(env, st, thread, rid):
    """The thread leaves `rid`: the claim keeps its epoch and becomes
    thread-less (a claim is never deleted, so it cannot be re-won blindly)."""
    held = read_claim(st, rid)
    if held and _valid_claim(held) and held["owner_host_id"] == self_id(env) \
            and held.get("thread_id") == thread["thread_id"]:
        write_claim(env, st, dict(held, thread_id=None))


def authorize_claims(st, thread, record):
    """None when the winning thread claim and the winning root claim both
    name this host (and this thread, or no thread) -- B9."""
    env = st.env
    if not owns(env, thread):
        return "not_owner"
    rid = record.get("root_id")
    held = read_claim(st, rid) if rid else None
    if held is None or not _valid_claim(held):
        return "no_root_claim"
    if held["owner_host_id"] != self_id(env):
        return "root_claim_lost"
    if held.get("thread_id") not in (thread["thread_id"], None):
        return "no_worktree_lock"
    return None


def import_claim(env, st, rec):
    """-> True when the claim replaced or created the local one."""
    if not _valid_claim(rec):
        return False
    rid = rec["root_id"]
    cur = read_claim(st, rid)
    if cur is not None and _valid_claim(cur):
        if claim_order(rec) <= claim_order(cur):
            return False
        if (rec["root_epoch"], rec["owner_host_id"]) != (cur["root_epoch"], cur["owner_host_id"]):
            log_lost(st, "root", rid, {k: cur.get(k) for k in ("root_epoch", "owner_host_id", "thread_id")},
                     {k: rec.get(k) for k in ("root_epoch", "owner_host_id", "thread_id")})
    rt.ensure_dir(st.root_claims)
    rt.write_json_atomic(claim_path(st, rid), rec)
    # A local thread that held this root and no longer does loses its lock.
    me = self_id(env)
    for t in st.list_threads():
        if t.get("root_id") == rid and t.get("worktree_lock") == rid and owns(env, t):
            if rec["owner_host_id"] != me or rec.get("thread_id") not in (t["thread_id"], None):
                t["worktree_lock"] = None
                st.save_thread(t)
    return True


# ---------------------------------------------------------------------------
# replication kicks (B11)
# ---------------------------------------------------------------------------


def kick(env, reason):
    """Tell a replication loop that local state changed: one request file in
    peer/kicks/, then a byte to every FIFO in peer/kick-waiters/. Never
    raises, never starts a process, never blocks. The directory collapses
    into one `overflow` request at KICK_CAP files."""
    try:
        base = env.authority_dir()
        directory = os.path.join(base, "kicks")
        rt.private_dir(directory)
        reason = reason if isinstance(reason, str) and re.match(r"^[a-z0-9-]{1,32}$", reason) else "change"
        now_ns = time.time_ns()
        count = sum(1 for n in os.listdir(directory) if n.endswith(".kick"))
        if count >= KICK_CAP:
            path = os.path.join(directory, "overflow-all.kick")
        else:
            path = os.path.join(directory, "%020d-%s.kick" % (now_ns, reason))
        rt.write_atomic(path, (json.dumps({"reason": reason, "at_ns": now_ns}, sort_keys=True) + "\n").encode("ascii"))
        rt.notify_waiters(None, os.path.join(base, "kick-waiters"))
    except Exception:  # noqa: BLE001 -- a kick must never disturb its caller
        return None
    return None


def pending_kicks(env):
    """The kick files waiting for a replication loop (oldest first)."""
    try:
        return sorted(n for n in os.listdir(os.path.join(env.authority_dir(), "kicks")) if n.endswith(".kick"))
    except OSError:
        return []


def clear_kicks(env, names):
    """A replication loop consumed these kick files."""
    for n in names:
        with contextlib.suppress(OSError):
            os.unlink(os.path.join(env.authority_dir(), "kicks", n))


# ---------------------------------------------------------------------------
# replication: record kinds (B11)
# ---------------------------------------------------------------------------


class Kind:
    """One replicated record kind. `digest` -> JSON-able summary;
    `export(remote_part, budget, full_remote_digest)` -> (records, more) for what the remote lacks
    or holds older; `apply(records)` -> number of records applied. All run
    under st.lock() and must be idempotent."""

    name = ""
    empty = {}

    def digest(self, env, st):
        return self.empty

    def export(self, env, st, remote, budget, full=None):
        return [], False

    def apply(self, env, st, records):
        return 0


class ThreadsKind(Kind):
    name = "threads"

    def digest(self, env, st):
        return {t["thread_id"]: list(thread_order(t)) for t in st.list_threads()
                if isinstance(t.get("thread_id"), str)}

    def export(self, env, st, remote, budget, full=None):
        out = []
        for t in st.list_threads():
            tid = t.get("thread_id")
            if not isinstance(tid, str) or rt.norm_uuid(t.get("owner_host_id")) is None:
                continue
            r = remote.get(tid) if isinstance(remote, dict) else None
            if r is None or tuple(r) < thread_order(t):
                out.append({k: v for k, v in t.items() if k != "local"})
        return out, False

    def apply(self, env, st, records):
        return sum(1 for r in records if import_thread(env, st, r))


class RootClaimsKind(Kind):
    name = "root_claims"

    def digest(self, env, st):
        return {c["root_id"]: list(claim_order(c)) for c in list_claims(st)}

    def export(self, env, st, remote, budget, full=None):
        out = []
        for c in list_claims(st):
            r = remote.get(c["root_id"]) if isinstance(remote, dict) else None
            if r is None or tuple(r) < claim_order(c):
                out.append(c)
        return out, False

    def apply(self, env, st, records):
        return sum(1 for r in records if import_claim(env, st, r))


class BindingsKind(Kind):
    name = "bindings"

    def _all(self, st):
        out = {}
        try:
            names = sorted(os.listdir(st.bindings))
        except OSError:
            return out
        for n in names:
            tid = st.read_binding(n)
            if tid:
                out[n] = tid
        return out

    def digest(self, env, st):
        return self._all(st)

    def export(self, env, st, remote, budget, full=None):
        out = []
        for key, tid in self._all(st).items():
            r = remote.get(key) if isinstance(remote, dict) else None
            if r is None or (isinstance(r, str) and tid < r):
                out.append({"key": key, "thread_id": tid})
        return out, False

    def apply(self, env, st, records):
        n = 0
        for r in records:
            if not isinstance(r, dict):
                continue
            key, tid = r.get("key"), rt.norm_uuid(r.get("thread_id"))
            if not (isinstance(key, str) and re.match(r"^(claude|pi)--[A-Za-z0-9._-]{1,200}$", key) and tid):
                continue
            cur = st.read_binding(key)
            if cur is None or tid < cur:  # the smaller thread ID wins, everywhere
                st.write_binding(key, tid)
                n += 1
        return n


class EventsKind(Kind):
    name = "origins"
    empty = {}

    def digest(self, env, st):
        return read_origins(st)

    def export(self, env, st, remote, budget, full=None):
        remote = remote if isinstance(remote, dict) else {}
        mine = read_origins(st)
        if not any(n > remote.get(o, 0) for o, n in mine.items()):
            return [], False
        rows = []
        try:
            with open(st.journal, "rb") as f:
                for line in f:
                    try:
                        ev = json.loads(line.decode("utf-8", "replace"))
                    except ValueError:
                        continue
                    o, seq = (ev.get("origin_host_id"), ev.get("origin_sequence")) if isinstance(ev, dict) else (None, None)
                    if isinstance(o, str) and rt._is_int(seq) and seq > remote.get(o, 0):
                        rows.append((o, seq, ev))
        except OSError:
            return [], False
        rows.sort(key=lambda r: (r[0], r[1]))
        more = len(rows) > budget
        return [r[2] for r in rows[:budget]], more

    def apply(self, env, st, records):
        groups = {}
        for ev in records:
            if not isinstance(ev, dict):
                continue
            o, seq = ev.get("origin_host_id"), ev.get("origin_sequence")
            if (rt.norm_uuid(o) != o or not rt._is_int(seq) or seq < 1 or ev.get("sequence") != seq
                    or rt.norm_uuid(ev.get("event_id")) != ev.get("event_id")
                    or rt.norm_uuid(ev.get("thread_id")) != ev.get("thread_id")
                    or ev.get("status") not in rt.STATUSES):
                continue
            groups.setdefault(o, []).append(ev)
        pos = read_origins(st)
        lines, imported, changed = [], 0, False
        for o in sorted(groups):
            top = pos.get(o, 0)
            for ev in sorted(groups[o], key=lambda e: e["origin_sequence"]):
                if ev["origin_sequence"] <= top:
                    continue  # already held (or an older gap): idempotent
                top = ev["origin_sequence"]
                changed = True
                if st.read_seen(ev["event_id"]) is not None:
                    continue  # B11: events dedupe by event_id; the position still advances
                lines.append((rt.jdump(ev) + "\n").encode("ascii"))
                st.write_seen(ev["event_id"], {"event_id": ev["event_id"], "thread_id": ev["thread_id"],
                                               "result": "committed", "sequence": ev["origin_sequence"],
                                               "imported": True})
                imported += 1
            pos[o] = top
        if lines:
            fd = os.open(st.journal, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
            try:
                os.write(fd, b"".join(lines))
                os.fsync(fd)
            finally:
                os.close(fd)
        if changed:
            rt.write_json_atomic(st.origins_path, pos)
        return imported


class TombstonesKind(Kind):
    name = "tombstones"
    empty = []

    def digest(self, env, st):
        return rt.subscriptions.peer_tombstone_ids(env)

    def export(self, env, st, remote, budget, full=None):
        have = set(remote) if isinstance(remote, list) else set()
        return [r for r in rt.subscriptions.peer_tombstones(env) if r["tombstone_id"] not in have], False

    def apply(self, env, st, records):
        return rt.subscriptions.peer_import_tombstones(env, records)


class SubscriptionsKind(Kind):
    name = "subscriptions"
    empty = []

    def digest(self, env, st):
        return rt.subscriptions.peer_sub_ids(env)

    def export(self, env, st, remote, budget, full=None):
        have = set(remote) if isinstance(remote, list) else set()
        dead = {t[:36] for t in (full or {}).get("tombstones", []) if isinstance(t, str)}
        return rt.subscriptions.peer_sub_export(env, have | dead), False

    def apply(self, env, st, records):
        return rt.subscriptions.peer_import_subs(env, records)


class _Placeholder(Kind):
    """Reserved digest slots later units fill with register_kind()."""

    def __init__(self, name, empty):
        self.name, self.empty = name, empty


KINDS = [ThreadsKind(), RootClaimsKind(), BindingsKind(), EventsKind(), TombstonesKind(),
         SubscriptionsKind(), _Placeholder("checkpoints", []), _Placeholder("light", {})]


def register_kind(kind):
    """Add (or replace by name) a replicated record kind. The digest, export
    and import loops pick it up with no other change."""
    for i, k in enumerate(KINDS):
        if k.name == kind.name:
            KINDS[i] = kind
            return
    KINDS.append(kind)


def digest(env, st):
    """B11: this peer's digest. The caller holds st.lock()."""
    pcfg = env.peer()
    doc = {"v": 1, "alias": env.host(), "host_id": pcfg.self_id, "membership": pcfg.fingerprint}
    for k in KINDS:
        doc[k.name] = k.digest(env, st)
    return doc


def export_for(env, st, remote_digest, limit=EXPORT_EVENT_LIMIT):
    """-> (records, more): per kind, what the remote digest lacks or holds
    older. The caller holds st.lock()."""
    records, more = {}, False
    for k in KINDS:
        recs, m = k.export(env, st, remote_digest.get(k.name, k.empty), limit, remote_digest)
        if recs:
            records[k.name] = recs
        more = more or m
    return records, more


def import_records(env, st, records):
    """Merge exported records (the caller holds st.lock()); tombstones first
    so a record they kill is never stored. -> {kind: count applied}. Wakes
    local watchers when events arrived; never runs a hook or claims a
    subscription."""
    counts = {}
    order = ["tombstones"] + [k.name for k in KINDS if k.name != "tombstones"]
    by_name = {k.name: k for k in KINDS}
    for name in order:
        recs = records.get(name) if isinstance(records, dict) else None
        if not isinstance(recs, list) or name not in by_name:
            continue
        n = by_name[name].apply(env, st, recs)
        if n:
            counts[name] = n
    if counts.get("origins"):
        rt.notify_waiters(st)
    if counts:  # B18: open observer feeds stream what a peer learned too
        rt.notify_waiters(None, os.path.join(st.root, "light-waiters"))
    return counts
