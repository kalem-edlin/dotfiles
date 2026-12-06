"""peer_cli -- the peer topology's command layer (B1, B4-B6, B11, B12).

`pre_dispatch(env, argv)` runs before the ordinary subcommand dispatch of
rwthreads.main() when thread_mirroring.topology is "peer":

  1. a leading `--peer-call <fingerprint>` is verified (B6) and marks the
     request as peer-originated (it runs locally and never relays again);
  2. a client (a host in no roster entry) relays every public command to a
     peer (B12) and refuses internal ones;
  3. an observer refuses every mutation and every watch with exit 7
     "observer is read-only" (B12);
  4. an invalid roster or a persisted-ID disagreement refuses every
     mutation with exit 7 while reads still run (B4, B5);
  5. peer-only commands run here: peer-init, peer-doctor, peer-hello,
     peer-digest, peer-exchange, peer-sync, start / send (peer_start) and the
     reserved take (not built yet).

Later units add commands with `register(name, fn, mutating=True)`; a handler
is `fn(env, args) -> exit code`.

Not a script: rwthreads.py injects `rt`, `ps`, `psy` (peer_sync), `pc`.
"""

from __future__ import annotations

import json
import os
import sys
from typing import Any

rt: Any = None
ps: Any = None
psy: Any = None
pc: Any = None

# Commands that write the store or start work: blocked by an invalid roster
# or identity, and refused outright on an observer.
MUTATING = {
    "ingest", "process-spool", "pin", "unpin", "subscribe", "unsubscribe", "prune-journal",
    "receive-generation", "mark-complete", "record-source-error", "snapshot-source",
    "snapshot-conversation", "mirror-loop", "mirror-kick", "mirror-now", "archive-seed",
    "archive-import", "reconcile-mirrors", "prune-mirrors", "client",
    "start", "send", "take", "peer-exchange", "peer-sync",
}
# What an observer may run: reads of its own copy.
OBSERVER_OK = {"whoami", "list", "show", "peer-doctor", "peer-init", "peer-hello", "help"}
OBSERVER_PEER_CALLS = {"peer-digest", "peer-hello"}
# Public commands a client relays to a peer.
CLIENT_PUBLIC = {"list", "show", "watch", "subscribe", "unsubscribe", "pin", "unpin", "send", "start", "take"}
CLIENT_LOCAL = {"whoami", "peer-doctor", "peer-hello", "help"}

HANDLERS: dict = {}


def register(name, fn, mutating=True):
    """Add a peer-topology command (and mark it as a mutation by default)."""
    HANDLERS[name] = fn
    if mutating:
        MUTATING.add(name)


# ---------------------------------------------------------------------------
# dispatch
# ---------------------------------------------------------------------------


def pre_dispatch(env, argv):
    """-> (done, exit code, argv). When `done` is False main() continues with
    the (possibly stripped) argv."""
    pcfg = env.peer()
    if argv[:1] == ["--peer-call"]:
        if len(argv) < 3:
            return True, rt.usage_error("--peer-call <fingerprint> <command> [args...]"), argv
        fp, argv = argv[1], argv[2:]
        if pcfg.role == pc.CLIENT or not pcfg.roster_valid or not pcfg.membership_ok(fp):
            rt.err("membership_mismatch: this host's roster (%s) differs from the caller's (%s)" % (
                (pcfg.fingerprint or "invalid")[:12], str(fp)[:12]))
            return True, rt.EX_MODE, argv
        env.peer_call = True
    cmd, args = argv[0], argv[1:]
    role = pcfg.role

    if role == pc.CLIENT:
        if cmd in CLIENT_LOCAL:
            handler = HANDLERS.get(cmd)
            return (True, handler(env, args), argv) if handler else (False, 0, argv)
        if cmd == "peer-init":
            return True, cmd_peer_init(env, args), argv
        if cmd in CLIENT_PUBLIC:
            return True, client_command(env, cmd, args), argv
        rt.err("this host is a client (no peer store): %s needs a peer" % cmd)
        return True, rt.EX_MODE, argv

    if role == "observer":
        allowed = OBSERVER_OK | (OBSERVER_PEER_CALLS if env.peer_call else set())
        if cmd not in allowed and cmd not in ("-h", "--help") and (cmd in MUTATING or cmd == "watch"):
            rt.err("observer is read-only")
            return True, rt.EX_MODE, argv

    if cmd in MUTATING:
        reason = pcfg.block_reason()
        if reason:
            rt.err("blocked in the peer topology (%s)" % reason)
            return True, rt.EX_MODE, argv
    if cmd == "peer-exchange" and not env.peer_call:
        rt.err("peer-exchange is a peer-to-peer call (it carries the membership fingerprint)")
        return True, rt.EX_MODE, argv

    handler = HANDLERS.get(cmd)
    if handler is not None:
        return True, handler(env, args), argv
    return False, 0, argv


def client_command(env, cmd, args):
    """D21: an unconfigured client stores nothing; it relays to a peer."""
    stdin_text = None
    if cmd == "watch":
        if rt.parse_watch(args, True) is None:
            return rt.usage_error(rt.WATCH_USAGE)
        return psy.client_relay(env, cmd, args, stream=True)
    if cmd == "subscribe":
        subs = rt.subscriptions
        p = subs.parse_subscribe(args, True)
        if p is None:
            return rt.usage_error(subs.SUBSCRIBE_USAGE)
        cfg, problem = subs._read_url_file(p["url_file"])
        if cfg is None:
            rt.err(problem)
            return rt.EX_USAGE
        stdin_text = subs._cfg_text(cfg)
        args = subs._relay_remote_args(args)  # the URL travels on stdin only
    if cmd in ("start", "send"):
        res = rt.peer_start.client_args(cmd, args)
        if res is None:
            return rt.usage_error(rt.peer_start.START_USAGE if cmd == "start" else rt.peer_start.SEND_USAGE)
        args, stdin_text = res  # the prompt travels on stdin: the peer has no such file
    return psy.client_relay(env, cmd, args, stdin_text)


# ---------------------------------------------------------------------------
# peer-init (B5)
# ---------------------------------------------------------------------------


def cmd_peer_init(env, args):
    if len(args) != 1 or not rt.HOST_RE.match(args[0]):
        return rt.usage_error("peer-init <alias>")
    alias = args[0]
    pcfg = env.peer()
    if not pcfg.roster_valid:
        rt.err("peer-init needs a valid roster: %s" % pcfg.block_reason())
        return rt.EX_MODE
    entry = pcfg.by_alias(alias)
    if entry is None:
        rt.err("%s is not in thread_mirroring.peers" % alias)
        return rt.EX_FAIL
    if pcfg.alias_env and pcfg.alias_env != alias:
        rt.err("RW_THREADS_HOST=%s disagrees with %s" % (pcfg.alias_env, alias))
        return rt.EX_FAIL
    path = pc.host_id_path(env)
    existing = pcfg.file_id
    if os.path.exists(path) and existing is None:
        rt.err("%s exists but is not a host ID; refusing to replace it (I37)" % path)
        return rt.EX_FAIL
    if existing is not None and existing != entry["host_id"]:
        rt.err("refusing to change the persisted host ID %s to %s (I37)" % (existing, entry["host_id"]))
        return rt.EX_FAIL
    result = "unchanged"
    if existing is None:
        rt.private_dir(env.p("peer"))
        rt.write_atomic(path, (entry["host_id"] + "\n").encode("ascii"))
        result = "initialized"
    sys.stdout.write(rt.jdump({"result": result, "alias": alias, "host_id": entry["host_id"],
                               "role": entry["role"], "membership": pcfg.fingerprint}) + "\n")
    return 0


# ---------------------------------------------------------------------------
# peer-hello, peer-doctor (B6)
# ---------------------------------------------------------------------------


def cmd_peer_hello(env, args):
    if args:
        return rt.usage_error("peer-hello")
    pcfg = env.peer()
    sys.stdout.write(rt.jdump({"alias": env.host(), "role": pcfg.role, "host_id": pcfg.self_id,
                               "membership": pcfg.fingerprint, "roster_valid": pcfg.roster_valid,
                               "problems": [p["code"] for p in pcfg.problems]}) + "\n")
    return 0


def cmd_peer_doctor(env, args):
    as_json = local = False
    for a in args:
        if a == "--json":
            as_json = True
        elif a == "--local":
            local = True
        else:
            return rt.usage_error("peer-doctor [--json] [--local]")
    pcfg = env.peer()
    errors = [dict(p) for p in pcfg.problems]
    peers = []
    if pcfg.roster_valid and not local:
        for e in pcfg.roster:
            if e["host_id"] == pcfg.self_id or e["alias"] == pcfg.alias_env:
                continue
            row = {"alias": e["alias"], "role": e["role"], "reachable": False, "membership": "unknown"}
            rc, out, _e = rt.capture_remote(env, ["peer-hello"], dest=e["alias"])
            if not psy.unreachable(rc) and rc == 0:
                try:
                    hello = json.loads(out)
                except ValueError:
                    hello = {}
                row["reachable"] = True
                ok = hello.get("membership") == pcfg.fingerprint
                row["membership"] = "ok" if ok else "mismatch"
                row["host_id_matches"] = hello.get("host_id") == e["host_id"]
                if not ok:
                    errors.append({"code": "membership_mismatch", "detail": e["alias"]})
                if hello.get("host_id") not in (None, e["host_id"]):
                    errors.append({"code": "host_id_mismatch", "detail": e["alias"]})
            peers.append(row)
    report = {"ok": not errors, "alias": env.host(), "role": pcfg.role, "host_id": pcfg.self_id,
              "membership": pcfg.fingerprint, "errors": errors, "peers": peers}
    if as_json:
        sys.stdout.write(rt.jdump(report) + "\n")
    else:
        sys.stdout.write("host: %s (%s)\nmembership: %s\n" % (report["alias"], report["role"],
                                                              report["membership"] or "invalid roster"))
        for e in errors:
            sys.stdout.write("error: %s %s\n" % (e["code"], e["detail"]))
        for r in peers:
            sys.stdout.write("peer %s: %s, membership %s\n" % (
                r["alias"], "reachable" if r["reachable"] else "unreachable", r["membership"]))
        sys.stdout.write("ok\n" if report["ok"] else "problems found\n")
    return 0 if report["ok"] else rt.EX_FAIL


# ---------------------------------------------------------------------------
# replication commands (B11)
# ---------------------------------------------------------------------------


def cmd_peer_digest(env, args):
    if args:
        return rt.usage_error("peer-digest")
    st = rt.Store(env)
    with st.lock():
        doc = ps.digest(env, st)
    sys.stdout.write(rt.jdump(doc) + "\n")
    return 0


def cmd_peer_exchange(env, args):
    """stdin: {"digest": <caller's>, "records": <caller's export>}. Imports
    the records, answers {"records", "more", "imported"}: what the caller
    lacks or holds older."""
    if args:
        return rt.usage_error("peer-exchange")
    try:
        doc = json.loads(sys.stdin.buffer.read().decode("utf-8", "replace"))
    except ValueError:
        doc = None
    if not isinstance(doc, dict) or not isinstance(doc.get("digest"), dict) \
            or not isinstance(doc.get("records"), dict):
        rt.err("peer-exchange needs {digest, records} on stdin")
        return rt.EX_USAGE
    st = rt.Store(env)
    with st.lock():
        counts = ps.import_records(env, st, doc["records"])
        records, more = ps.export_for(env, st, doc["digest"])
    sys.stdout.write(rt.jdump({"records": records, "more": more, "imported": counts}) + "\n")
    return 0


def cmd_peer_sync(env, args):
    only = None
    if args:
        if len(args) != 2 or args[0] != "--peer" or not rt.HOST_RE.match(args[1]):
            return rt.usage_error("peer-sync [--peer <alias>]")
        only = [args[1]]
        e = env.peer().by_alias(args[1])
        if e is None or e["role"] != "peer" or e["host_id"] == env.peer().self_id:
            rt.err("%s is not another configured peer" % args[1])
            return rt.EX_FAIL
    results = psy.sync_all(env, only)
    fn = getattr(sys.modules.get("peer_take"), "recover_lost", None)
    if callable(fn):  # B23: a claim lost to what was just imported
        try:
            fn(env)
        except Exception as e:  # noqa: BLE001
            rt.err("recovery: %s" % e)
    worst = 0
    for alias, r in results.items():
        sys.stdout.write(rt.jdump(dict(r, peer=alias)) + "\n")
        if r["result"] == "membership_mismatch":
            worst = rt.EX_MODE
        elif r["result"] != "ok" and worst == 0:
            worst = rt.EX_UNREACHABLE
    return worst if only else 0


def cmd_not_built(name, unit):
    def run(env, args):
        rt.err("rw threads %s is not built yet in this branch (%s)" % (name, unit))
        return rt.EX_MODE
    return run


register("peer-init", cmd_peer_init, mutating=False)
register("peer-hello", cmd_peer_hello, mutating=False)
register("peer-doctor", cmd_peer_doctor, mutating=False)
register("peer-digest", cmd_peer_digest, mutating=False)
register("peer-exchange", cmd_peer_exchange)
register("peer-sync", cmd_peer_sync)
register("start", lambda env, args: rt.peer_start.cmd_start(env, args))  # B13 (peer_start)
register("send", lambda env, args: rt.peer_start.cmd_send(env, args))  # B14 (peer_start)
register("take", cmd_not_built("take", "B22"))
