"""subscriptions -- wake-up registrations for the global on_status hook (I35).

An agent registers `subscribe <id>|--all --until <statuses> --url-file <f>`;
the authority stores an opaque registration. When a committed event matches,
`claim_locked` (called by ingest inside the authority lock, right after the
commit) deletes it and returns it, and ingest hands it to the one global
on_status hook as `subscriptions` in the payload. The core never parses,
opens, prints or logs the target string or the secret; delivery (HTTP, ntfy,
anything) is the hook's job, with no retry. A registration fires once or
expires.

The url file may hold more than the URL: optional `auth=bearer|hmac`,
`header=<name>` and `secret=<value>` lines travel the same stdin/file
channel (never argv, env or a log). The core stores them opaquely beside
the target and hands them to the hook; only the hook interprets them.

Not a script: rwthreads.py injects `rt`.

Storage: authority/subscriptions/<subscription_id>.json (0600).

Peer topology (B15, D29): the same records live in peer/subscriptions/ with
`after_cursor` (an opaque cursor) in place of the integer `after`, and every
way a record ends writes a tombstone to peer/subscription-tombstones/
instead of only deleting: a claim (`<sid>--claimed--<event_id>`), an
unsubscribe (`<sid>--unsubscribed`) or an expiry (`<sid>--expired`). Records
and tombstones replicate to peers only (peer_store kinds) and a tombstone
beats its record everywhere. Only the winning owner claims, in the lock of
the commit that matched; imported events never claim.
"""

from __future__ import annotations

import contextlib
import os
import re
import sys
import uuid
from typing import Any

rt: Any = None  # rwthreads
ps: Any = None  # peer_store

SCHEMA = "thread-mirror-v2/subscription"
VERSION = 1
DEFAULT_TTL = 86400
MAX_TTL = 2592000  # 30 days
MAX_LIVE = 1000
MAX_TARGET_BYTES = 4096
MAX_TAG_BYTES = 1024
MAX_CONFIG_BYTES = 16384  # the whole url file: url plus optional auth lines
MAX_SECRET_BYTES = 4096
MAX_HEADER_BYTES = 512
AUTH_SCHEMES = ("bearer", "hmac")
HEADER_TOKEN = re.compile(r"^[!#$%&'*+\-.^_`|~0-9A-Za-z]+$")  # RFC 7230 token

SUBSCRIBE_USAGE = ("subscribe <id>|--all --until <status>[,<status>...] --url-file <file>|-\n"
                   "       [--tag <opaque>] [--ttl <seconds>] [--after <sequence|cursor>]")
UNSUBSCRIBE_USAGE = "unsubscribe <subscription-id>"


def sub_dir(env):
    return os.path.join(env.authority_dir(), "subscriptions")


def sub_path(env, sid):
    return os.path.join(sub_dir(env), sid + ".json")


def tomb_dir(env):
    return os.path.join(env.authority_dir(), "subscription-tombstones")


def _valid(rec):
    return (isinstance(rec, dict) and rec.get("schema") == SCHEMA
            and isinstance(rec.get("subscription_id"), str)
            and isinstance(rec.get("statuses"), list)
            and ((isinstance(rec.get("after"), int) and not isinstance(rec.get("after"), bool))
                 or (rec.get("after") is None and isinstance(rec.get("after_cursor"), str)))
            and isinstance(rec.get("target"), str) and rec.get("target")
            and (rec.get("thread_id") is None or isinstance(rec.get("thread_id"), str))
            and (rec.get("tag") is None or isinstance(rec.get("tag"), str))
            and isinstance(rec.get("expires_at"), str)
            and rec.get("auth") in (None,) + AUTH_SCHEMES
            and (rec.get("header") is None or isinstance(rec.get("header"), str))
            and (rec.get("secret") is None or isinstance(rec.get("secret"), str)))


def _names(env):
    try:
        return sorted(n for n in os.listdir(sub_dir(env))
                      if n.endswith(".json") and not n.startswith("."))
    except OSError:
        return []


def _expired(rec, now):
    exp = rt.parse_iso(rec.get("expires_at"))
    return exp is None or exp <= now


def _prune_expired(env, now):
    """Delete expired registrations (the caller holds the authority lock);
    return how many live ones remain."""
    live = 0
    for n in _names(env):
        path = os.path.join(sub_dir(env), n)
        rec = rt.read_json(path)
        if not _valid(rec):
            continue  # not ours to judge; also not counted
        if _expired(rec, now):
            if env.topology == "peer":
                write_tombstone(env, rec, "expired")
            with contextlib.suppress(OSError):
                os.unlink(path)
        else:
            live += 1
    if env.topology == "peer":
        prune_tombstones(env, now)
    return live


# ---------------------------------------------------------------------------
# peer topology: tombstones and replication helpers (B15, D29)
# ---------------------------------------------------------------------------

_TOMB_RE = re.compile(
    r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"
    r"--(?:claimed--[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}|unsubscribed|expired)$")
TOMBSTONE_KEEP_SECONDS = 86400  # beyond the record's own expiry


def tombstone_id(sid, reason, event_id=None):
    return "%s--claimed--%s" % (sid, event_id) if reason == "claimed" else "%s--%s" % (sid, reason)


def write_tombstone(env, rec, reason, event_id=None):
    """Record that subscription `rec` ended (the caller holds the lock).
    Never carries the target or the secret."""
    tid = tombstone_id(rec["subscription_id"], reason, event_id)
    path = os.path.join(tomb_dir(env), tid + ".json")
    if os.path.exists(path):
        return tid
    exp = rt.parse_iso(rec.get("expires_at")) or rt.now_ts()
    rt.write_private_json(path, {
        "tombstone_id": tid, "subscription_id": rec["subscription_id"], "reason": reason,
        "event_id": event_id, "at": rt.iso(rt.now_ts()), "owner_host_id": ps.self_id(env),
        "prune_after": rt.iso(max(exp, rt.now_ts()) + TOMBSTONE_KEEP_SECONDS)})
    return tid


def _tomb_names(env):
    try:
        return sorted(n[:-5] for n in os.listdir(tomb_dir(env))
                      if n.endswith(".json") and not n.startswith(".") and _TOMB_RE.match(n[:-5]))
    except OSError:
        return []


def dead_sids(env):
    return {t[:36] for t in _tomb_names(env)}


def prune_tombstones(env, now):
    for tid in _tomb_names(env):
        path = os.path.join(tomb_dir(env), tid + ".json")
        rec = rt.read_json(path)
        t = rt.parse_iso(rec.get("prune_after")) if isinstance(rec, dict) else None
        if t is not None and t < now:
            with contextlib.suppress(OSError):
                os.unlink(path)


def peer_tombstone_ids(env):
    return _tomb_names(env)


def peer_tombstones(env):
    out = []
    for tid in _tomb_names(env):
        rec = rt.read_json(os.path.join(tomb_dir(env), tid + ".json"))
        if isinstance(rec, dict) and rec.get("tombstone_id") == tid:
            out.append(rec)
    return out


def peer_import_tombstones(env, records):
    n = 0
    for rec in records:
        if not (isinstance(rec, dict) and isinstance(rec.get("tombstone_id"), str)
                and _TOMB_RE.match(rec["tombstone_id"])
                and rec.get("subscription_id") == rec["tombstone_id"][:36]):
            continue
        path = os.path.join(tomb_dir(env), rec["tombstone_id"] + ".json")
        if not os.path.exists(path):
            clean = {k: rec.get(k) for k in ("tombstone_id", "subscription_id", "reason", "event_id",
                                             "at", "owner_host_id", "prune_after")}
            rt.write_private_json(path, clean)
            n += 1
        with contextlib.suppress(OSError):
            os.unlink(sub_path(env, rec["subscription_id"]))  # a tombstone beats its record
    return n


def peer_sub_ids(env):
    dead = dead_sids(env)
    out = []
    for n in _names(env):
        if n[:-5] not in dead and _valid(rt.read_json(os.path.join(sub_dir(env), n))):
            out.append(n[:-5])
    return out


def peer_sub_export(env, skip):
    """Registrations (with target and secret) the remote lacks. Peers only."""
    dead = dead_sids(env)
    out = []
    for n in _names(env):
        sid = n[:-5]
        if sid in skip or sid in dead:
            continue
        rec = rt.read_json(os.path.join(sub_dir(env), n))
        if _valid(rec):
            out.append(rec)
    return out


def peer_import_subs(env, records):
    dead = dead_sids(env)
    now = rt.now_ts()
    n = 0
    for rec in records:
        if not _valid(rec) or rt.norm_uuid(rec["subscription_id"]) != rec["subscription_id"]:
            continue
        sid = rec["subscription_id"]
        if sid in dead or _expired(rec, now) or os.path.exists(sub_path(env, sid)):
            continue
        rt.write_private_json(sub_path(env, sid), rec)
        n += 1
    return n


def claim_locked(env, st, event):
    """Under the authority lock, right after `event` was committed: remove
    and return the matching registrations as hook payload entries
    `{"subscription_id", "target", "tag", "auth"?, "header"?, "secret"?}`
    (the auth fields only when the subscriber supplied a secret). Never
    raises."""
    out = []
    try:
        names = _names(env)
        if not names:
            return []
        now = rt.now_ts()
        tid, status, seq = event.get("thread_id"), event.get("status"), event.get("sequence")
        if not isinstance(seq, int) or isinstance(seq, bool):
            return []
        peer = env.topology == "peer"
        dead = dead_sids(env) if peer else set()
        origin = event.get("origin_host_id")
        claimed = []
        for n in names:
            try:
                path = os.path.join(sub_dir(env), n)
                rec = rt.read_json(path)
                if not _valid(rec):
                    continue
                if peer and rec["subscription_id"] in dead:
                    os.unlink(path)  # a tombstone beats its record
                    continue
                if _expired(rec, now):
                    if peer:
                        write_tombstone(env, rec, "expired")
                    os.unlink(path)
                    continue
                if rec["thread_id"] is not None and rec["thread_id"] != tid:
                    continue
                if peer:
                    # B15: only the origin of the event (the winning owner,
                    # committing it) claims; later than the record's cursor.
                    after = ps.decode_cursor(rec.get("after_cursor")) or {}
                    if origin != ps.self_id(env) or seq <= after.get(origin, 0):
                        continue
                    if status not in rec["statuses"]:
                        continue
                    write_tombstone(env, rec, "claimed", event.get("event_id"))
                elif status not in rec["statuses"] or seq <= rec["after"]:
                    continue
                os.unlink(path)  # fires once; if this fails, do not deliver
                claimed.append((rec.get("created_at") or "", rec["subscription_id"], rec))
            except Exception:  # noqa: BLE001
                continue
        if peer and claimed:
            ps.kick(env, "subscription")
        claimed.sort(key=lambda c: (c[0], c[1]))
        for _c, _i, rec in claimed:
            entry = {"subscription_id": rec["subscription_id"], "target": rec["target"],
                     "tag": rec.get("tag")}
            if isinstance(rec.get("secret"), str):
                entry["auth"] = rec.get("auth")
                if isinstance(rec.get("header"), str):
                    entry["header"] = rec.get("header")
                entry["secret"] = rec["secret"]
            out.append(entry)
    except Exception:  # noqa: BLE001
        pass
    return out


# ---------------------------------------------------------------------------
# command line
# ---------------------------------------------------------------------------


def parse_target(raw):
    """The opaque target from raw bytes -> str, or None when it is not one
    line of at most 4096 bytes without control characters. Never echoed."""
    if raw.endswith(b"\r\n"):
        raw = raw[:-2]
    elif raw.endswith(b"\n"):
        raw = raw[:-1]
    if not raw or len(raw) > MAX_TARGET_BYTES:
        return None
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError:
        return None
    for ch in text:
        o = ord(ch)
        if o < 0x20 or 0x7F <= o <= 0x9F or o in (0x2028, 0x2029):
            return None
    return text


def parse_subscribe(args, peer=False):
    """-> dict or None (usage). In the peer topology --after is an opaque
    cursor (a decimal is refused, B10); otherwise a decimal sequence."""
    p = {"tid": None, "all": False, "until": None, "url_file": None, "tag": None,
         "ttl": DEFAULT_TTL, "after": None}
    seen = set()
    i = 0
    try:
        while i < len(args):
            a = args[i]
            if a == "--all":
                if p["all"]:
                    return None
                p["all"] = True
                i += 1
            elif a in ("--until", "--url-file", "--tag", "--ttl", "--after"):
                if a in seen:
                    return None
                seen.add(a)
                v = args[i + 1]
                i += 2
                if a == "--until":
                    lst = v.split(",")
                    if any(s not in rt.STATUSES for s in lst):
                        return None
                    p["until"] = list(dict.fromkeys(lst))
                elif a == "--url-file":
                    if not v:
                        return None
                    p["url_file"] = v
                elif a == "--tag":
                    try:
                        raw = v.encode("utf-8")
                    except UnicodeEncodeError:
                        return None
                    if len(raw) > MAX_TAG_BYTES:
                        return None
                    p["tag"] = v or None
                elif a == "--ttl":
                    if not v.isdigit() or not v.isascii():
                        return None
                    p["ttl"] = int(v)
                    if p["ttl"] < 1 or p["ttl"] > MAX_TTL:
                        return None
                elif peer:
                    p["after"] = ps.decode_cursor(v)
                    if p["after"] is None:
                        return None
                else:
                    if not v.isdigit() or not v.isascii():
                        return None
                    p["after"] = int(v)
            elif a.startswith("-") or p["tid"] is not None:
                return None
            else:
                p["tid"] = rt.norm_uuid(a)
                if p["tid"] is None:
                    return None
                i += 1
    except IndexError:
        return None
    if p["until"] is None or p["url_file"] is None:
        return None
    if p["all"] == (p["tid"] is not None):  # exactly one of <id> and --all
        return None
    if p["all"] and p["after"] is not None:
        return None
    return p


def _parse_value(raw, max_bytes):
    """One config value as printable text, or None. No control characters,
    no line breaks (a line-based file can only carry one value per line)."""
    if not raw or len(raw) > max_bytes:
        return None
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError:
        return None
    for ch in text:
        o = ord(ch)
        if o < 0x20 or 0x7F <= o <= 0x9F or o in (0x2028, 0x2029):
            return None
    return text


def _read_url_file(url_file):
    """-> (cfg, None) or (None, error message). cfg is
    {target, auth, header, secret}. The message never holds the target, the
    secret or any other line of the file."""
    try:
        if url_file == "-":
            raw = sys.stdin.buffer.read(MAX_CONFIG_BYTES + 3)
        else:
            with open(url_file, "rb") as f:
                raw = f.read(MAX_CONFIG_BYTES + 3)
    except OSError as e:
        return None, "cannot read the url file: %s" % (e.strerror or "error")
    lines = raw.split(b"\n")
    if lines and lines[-1] == b"":
        lines.pop()  # a trailing newline, not an empty config line
    if not lines:
        return None, "the url file is empty"
    if sum(len(l.rstrip(b"\r")) for l in lines) > MAX_CONFIG_BYTES:
        return None, "the url file must be at most %d bytes" % MAX_CONFIG_BYTES
    target = parse_target(lines[0].rstrip(b"\r") + b"\n")
    if target is None:
        return None, ("the url must be one non-empty line of at most %d bytes "
                      "without control characters" % MAX_TARGET_BYTES)
    cfg = {"target": target, "auth": None, "header": None, "secret": None}
    for ln in lines[1:]:
        ln = ln.rstrip(b"\r")
        key, sep, value = ln.partition(b"=")
        if not sep or not key:
            return None, "unexpected line in the url file (expected key=value)"
        k = key.decode("ascii", "replace").strip()
        if k not in ("auth", "header", "secret") or cfg.get(k) is not None:
            return None, "unexpected line in the url file"
        if k == "auth":
            v = value.decode("ascii", "replace").strip().lower()
            if v not in AUTH_SCHEMES:
                return None, "auth must be bearer or hmac"
            cfg["auth"] = v
        elif k == "header":
            v = value.decode("ascii", "replace").strip()
            if len(v.encode("utf-8")) > MAX_HEADER_BYTES or not HEADER_TOKEN.match(v):
                return None, "header must be a single header name without spaces"
            cfg["header"] = v
        else:
            v = _parse_value(value, MAX_SECRET_BYTES)
            if v is None:
                return None, ("the secret must be one line of at most %d bytes "
                              "without control characters" % MAX_SECRET_BYTES)
            cfg["secret"] = v
    if (cfg["secret"] is None) != (cfg["auth"] is None):
        return None, "auth and secret must be given together"
    if cfg["header"] is not None and cfg["secret"] is None:
        return None, "header requires a secret (and auth)"
    return cfg, None


def _cfg_text(cfg):
    """The normalized file content relayed to the authority on stdin."""
    lines = [cfg["target"]]
    if cfg["auth"] is not None:
        lines.append("auth=%s" % cfg["auth"])
    if cfg["header"] is not None:
        lines.append("header=%s" % cfg["header"])
    if cfg["secret"] is not None:
        lines.append("secret=%s" % cfg["secret"])
    return "\n".join(lines) + "\n"


def _relay_remote_args(args):
    """The args for the authority: every option as given, with --url-file
    always `-` so the target travels on stdin, never in an ssh argv."""
    out = []
    i = 0
    while i < len(args):
        if args[i] == "--url-file":
            out += ["--url-file", "-"]
            i += 2
        else:
            out.append(args[i])
            i += 1
    return out


def _subscribe_peer(env, args, p, cfg):
    """B12/B15: route to the winning owner, then register under the local
    peer lock (the same atomic check as a one-shot `watch --until`)."""
    if p["tid"] is not None:
        routed = rt.peer_sync.route_thread_mutation(
            env, p["tid"], ["subscribe"] + _relay_remote_args(args), stdin_text=_cfg_text(cfg))
        if routed is not None:
            return routed
    if env.hook_argv is None:
        rt.err("subscriptions need thread_mirroring.on_status")
        return rt.EX_MODE
    st = rt.Store(env)
    now = rt.now_ts()
    tid, until, after = p["tid"], p["until"], p["after"]
    result = None
    with st.lock():
        t = None
        if tid is not None:
            t = st.load_thread(tid)
            if t is None:
                rt.err("unknown thread %s" % tid)
                return rt.EX_UNKNOWN_THREAD
        meta = st.meta()
        head = ps.read_origins(st)
        if t is not None:
            if after is not None:
                if ps.cursor_expired(meta, after):
                    sys.stdout.write(rt.jdump({"record": "cursor_expired", "after": ps.encode_cursor(after),
                                               "first_by_origin": meta.get("first_by_origin") or {},
                                               "cursor": ps.encode_cursor(head)}) + "\n")
                    return rt.EX_EXPIRED
                for ev, cur in rt.peer_watch.events_after(st, after):
                    if ev.get("thread_id") == tid and ev.get("status") in until:
                        result = {"result": "matched", "event": ev, "cursor": cur}
                        break
            elif t.get("status") in until:
                ev = st.find_event(t.get("status_event_sequence"), t.get("status_event_origin")) \
                    or rt.snapshot_of(t)
                result = {"result": "matched", "event": ev, "cursor": ps.encode_cursor(head)}
        if result is None:
            live = _prune_expired(env, now)
            if live >= MAX_LIVE:
                rt.err("too many live subscriptions (%d)" % MAX_LIVE)
                return rt.EX_FAIL
            sid = str(uuid.uuid4())
            # Wait beyond the journal head, or beyond a cursor that is ahead of it.
            baseline = ps.encode_cursor(ps.merge_max(head, after or {}))
            expires = rt.iso(now + p["ttl"])
            rec = {"schema": SCHEMA, "version": VERSION, "subscription_id": sid,
                   "thread_id": tid, "statuses": until, "after": None, "after_cursor": baseline,
                   "target": cfg["target"], "tag": p["tag"], "created_at": rt.iso(now),
                   "expires_at": expires, "owner_host_id": t.get("owner_host_id") if t else None}
            if cfg["secret"] is not None:
                rec["auth"] = cfg["auth"]
                if cfg["header"] is not None:
                    rec["header"] = cfg["header"]
                rec["secret"] = cfg["secret"]
            rt.write_private_json(sub_path(env, sid), rec)
            ps.kick(env, "subscription")
            result = {"result": "armed", "subscription_id": sid, "thread_id": tid,
                      "statuses": until, "cursor": baseline, "expires_at": expires}
    sys.stdout.write(rt.jdump(result) + "\n")
    return 0


def cmd_subscribe(env, args):
    peer = env.topology == "peer"
    p = parse_subscribe(args, peer)
    if p is None:
        return rt.usage_error(SUBSCRIBE_USAGE)
    cfg, problem = _read_url_file(p["url_file"])
    if cfg is None:
        rt.err(problem)
        return rt.EX_USAGE
    target = cfg["target"]
    if peer:
        return _subscribe_peer(env, args, p, cfg)
    if not env.is_authority():
        rc, out, errtext = rt.capture_remote(
            env, ["subscribe"] + _relay_remote_args(args), stdin_text=_cfg_text(cfg))
        if rc is None or rc == 255:
            rt.err("authority %s unreachable" % env.authority)
            return rt.EX_UNREACHABLE
        sys.stdout.write(out)
        sys.stderr.write(errtext)
        return rc
    if env.hook_argv is None:
        rt.err("subscriptions need thread_mirroring.on_status")
        return rt.EX_MODE

    st = rt.Store(env)
    now = rt.now_ts()
    result = None
    with st.lock():
        tid = p["tid"]
        t = None
        if tid is not None:
            t = st.load_thread(tid)
            if t is None:
                rt.err("unknown thread %s" % tid)
                return rt.EX_UNKNOWN_THREAD
        meta = st.meta()
        end = meta["next_sequence"] - 1
        until, after = p["until"], p["after"]
        # The same atomic check as a one-shot `watch <id> --until`.
        if t is not None:
            if after is not None:
                if after + 1 < meta["first_sequence"]:
                    sys.stdout.write(rt.jdump({"record": "cursor_expired", "after": after,
                                               "first_sequence": meta["first_sequence"]}) + "\n")
                    return rt.EX_EXPIRED
                for ev in rt.JournalReader(st.journal).read_new(after):
                    if ev.get("thread_id") == tid and ev.get("status") in until:
                        result = {"result": "matched", "event": ev}
                        break
            elif t.get("status") in until:
                ev = st.find_event(t.get("status_event_sequence")) or rt.snapshot_of(t)
                result = {"result": "matched", "event": ev}
        if result is None:
            live = _prune_expired(env, now)
            if live >= MAX_LIVE:
                rt.err("too many live subscriptions (%d)" % MAX_LIVE)
                return rt.EX_FAIL
            sid = str(uuid.uuid4())
            # Wait beyond the journal end, or beyond a cursor that is ahead of it.
            end = max(end, after or 0)
            expires = rt.iso(now + p["ttl"])
            rec = {"schema": SCHEMA, "version": VERSION, "subscription_id": sid,
                   "thread_id": tid, "statuses": until, "after": end, "target": target,
                   "tag": p["tag"], "created_at": rt.iso(now), "expires_at": expires}
            if cfg["secret"] is not None:
                rec["auth"] = cfg["auth"]
                if cfg["header"] is not None:
                    rec["header"] = cfg["header"]
                rec["secret"] = cfg["secret"]
            rt.write_private_json(sub_path(env, sid), rec)
            result = {"result": "armed", "subscription_id": sid, "thread_id": tid,
                      "statuses": until, "after": end, "expires_at": expires}
    sys.stdout.write(rt.jdump(result) + "\n")
    return 0


def _unsubscribe_peer(env, sid):
    """B12/B15: the registration's owner withdraws it; if that owner cannot
    be reached the tombstone is written here (it replicates on contact)."""
    st = rt.Store(env)
    with st.lock():
        rec = rt.read_json(sub_path(env, sid))
        if not _valid(rec):
            if sid in dead_sids(env):
                return 0, False, False  # already withdrawn: idempotent
            return rt.EX_UNKNOWN_THREAD, True, False
        owner = rec.get("owner_host_id")
    if owner is not None and owner != ps.self_id(env) and not env.peer_call:
        alias = env.peer().alias_of(owner)
        if alias is not None:
            rc = rt.peer_sync.relay_mutation(env, alias, ["unsubscribe", sid])
            if rc is not None:
                return rc, False, True  # the owner printed the answer
    with st.lock():
        rec = rt.read_json(sub_path(env, sid))
        if _valid(rec):
            write_tombstone(env, rec, "unsubscribed")
            with contextlib.suppress(OSError):
                os.unlink(sub_path(env, sid))
            ps.kick(env, "subscription")
    return 0, False, False


def cmd_unsubscribe(env, args):
    if len(args) != 1 or rt.norm_uuid(args[0]) is None:
        return rt.usage_error(UNSUBSCRIBE_USAGE)
    if env.topology == "peer":
        rc, unknown, printed = _unsubscribe_peer(env, rt.norm_uuid(args[0]))
        if unknown:
            rt.err("unknown subscription %s" % rt.norm_uuid(args[0]))
        elif rc == 0 and not printed:
            sys.stdout.write("unsubscribed %s\n" % rt.norm_uuid(args[0]))
        return rc
    if not env.is_authority():
        return rt.relay_remote(env, ["unsubscribe"] + args)
    sid = rt.norm_uuid(args[0])
    st = rt.Store(env)
    with st.lock():
        path = sub_path(env, sid)
        try:
            os.unlink(path)
        except FileNotFoundError:
            rt.err("unknown subscription %s" % sid)
            return rt.EX_UNKNOWN_THREAD
    sys.stdout.write("unsubscribed %s\n" % sid)
    return 0
