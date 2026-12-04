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
"""

from __future__ import annotations

import contextlib
import os
import re
import sys
import uuid
from typing import Any

rt: Any = None  # rwthreads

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
                   "       [--tag <opaque>] [--ttl <seconds>] [--after <sequence>]")
UNSUBSCRIBE_USAGE = "unsubscribe <subscription-id>"


def sub_dir(env):
    return env.p("authority", "subscriptions")


def sub_path(env, sid):
    return os.path.join(sub_dir(env), sid + ".json")


def _valid(rec):
    return (isinstance(rec, dict) and rec.get("schema") == SCHEMA
            and isinstance(rec.get("subscription_id"), str)
            and isinstance(rec.get("statuses"), list)
            and isinstance(rec.get("after"), int) and not isinstance(rec.get("after"), bool)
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
            with contextlib.suppress(OSError):
                os.unlink(path)
        else:
            live += 1
    return live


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
        claimed = []
        for n in names:
            try:
                path = os.path.join(sub_dir(env), n)
                rec = rt.read_json(path)
                if not _valid(rec):
                    continue
                if _expired(rec, now):
                    os.unlink(path)
                    continue
                if rec["thread_id"] is not None and rec["thread_id"] != tid:
                    continue
                if status not in rec["statuses"] or seq <= rec["after"]:
                    continue
                os.unlink(path)  # fires once; if this fails, do not deliver
                claimed.append((rec.get("created_at") or "", rec["subscription_id"], rec))
            except Exception:  # noqa: BLE001
                continue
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


def parse_subscribe(args):
    """-> dict or None (usage)."""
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


def cmd_subscribe(env, args):
    p = parse_subscribe(args)
    if p is None:
        return rt.usage_error(SUBSCRIBE_USAGE)
    cfg, problem = _read_url_file(p["url_file"])
    if cfg is None:
        rt.err(problem)
        return rt.EX_USAGE
    target = cfg["target"]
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


def cmd_unsubscribe(env, args):
    if len(args) != 1 or rt.norm_uuid(args[0]) is None:
        return rt.usage_error(UNSUBSCRIBE_USAGE)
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
