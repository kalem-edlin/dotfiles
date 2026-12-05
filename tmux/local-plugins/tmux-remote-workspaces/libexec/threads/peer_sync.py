"""peer_sync -- anti-entropy over ssh and thread-mutation routing (B11, B12).

Every peer-to-peer call is `<remote rw> threads --peer-call <membership
fingerprint> <command> ...` with an explicit destination alias (B6, B7); the
callee refuses a different fingerprint with `membership_mismatch` (exit 7).
A call that carries `--peer-call` runs locally on the callee and never
relays again, so routing cannot loop.

Public seams for later units:

  sync_all(env, only=None)           digest + exchange with every reachable
                                     peer (or the aliases in `only`) -> {alias: result}
  run_peer(env, alias, args, stdin_text=None)   one peer call -> (rc, out, err)
  relay_mutation(env, alias, args, stdin_text=None)   run on a peer and echo
                                     its output; None when it is unreachable
  route_thread_mutation(env, thread_id, args, stdin_text=None)
                                     None = run it here (this host owns the
                                     thread); otherwise the exit code of the
                                     relay to the winning owner (6 when unreachable)
  resolve_owner(env, thread)         the winning owner's roster entry

Not a script: rwthreads.py injects `rt`, `ps` (peer_store), `pc`
(peer_config) and `pw` (peer_watch).
"""

from __future__ import annotations

import contextlib
import json
import os
import signal
import subprocess
import sys
from typing import Any

rt: Any = None
ps: Any = None
pc: Any = None
pw: Any = None

DEFAULT_FRESH_SECONDS = 120
MAX_ROUNDS = 20


# ---------------------------------------------------------------------------
# calls
# ---------------------------------------------------------------------------


def peer_args(env, args):
    return ["--peer-call", env.peer().fingerprint] + list(args)


def run_peer(env, alias, args, stdin_text=None, timeout=None):
    """-> (rc, stdout, stderr). rc is None (timeout, spawn failure) or 255
    when the peer cannot be reached."""
    return rt.capture_remote(env, peer_args(env, args), stdin_text, timeout, dest=alias)


def unreachable(rc):
    return rc is None or rc == 255


def relay_mutation(env, alias, args, stdin_text=None):
    """Run `args` on the peer `alias` and echo its output. -> its exit code,
    or None when the peer is unreachable (nothing was printed)."""
    rc, out, errtext = run_peer(env, alias, args, stdin_text)
    if unreachable(rc):
        return None
    sys.stdout.write(out)
    sys.stderr.write(errtext)
    return rc


def stream_remote(env, alias, args, keepalive=True):
    """A client's streaming relay (watch) to one peer with this process's
    stdio. -> exit code; None when ssh could not reach the peer."""
    try:
        proc = subprocess.Popen(rt.ssh_argv(env, rt.remote_command(args), keepalive, dest=alias))
    except OSError:
        return None

    def stop(_sig, _frm):
        with contextlib.suppress(OSError):
            proc.terminate()
        raise SystemExit(143)

    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGHUP, stop)
    try:
        rc = proc.wait()
    except KeyboardInterrupt:
        with contextlib.suppress(OSError):
            proc.terminate()
        return 130
    return None if rc == 255 else rc


# ---------------------------------------------------------------------------
# anti-entropy (B11)
# ---------------------------------------------------------------------------


def _json(text):
    try:
        v = json.loads(text)
    except ValueError:
        return None
    return v if isinstance(v, dict) else None


def sync_one(env, alias):
    """One peer: digest, then exchange, repeated while either side has more.
    -> {"result": ok|unreachable|membership_mismatch|error, "imported": {kind: n}}"""
    st = rt.Store(env)
    imported = {}
    pcfg = env.peer()
    for _round in range(MAX_ROUNDS):
        rc, out, errtext = run_peer(env, alias, ["peer-digest"])
        if unreachable(rc):
            return {"result": "unreachable", "imported": imported}
        if rc != 0:
            return _failed(rc, errtext, imported)
        remote = _json(out)
        if remote is None:
            return {"result": "error", "detail": "unreadable digest", "imported": imported}
        if remote.get("membership") != pcfg.fingerprint:
            return {"result": "membership_mismatch", "imported": imported}
        with st.lock():
            mine = ps.digest(env, st)
            records, more = ps.export_for(env, st, remote)
        rc, out, errtext = run_peer(env, alias, ["peer-exchange"],
                                    stdin_text=rt.jdump({"digest": mine, "records": records}) + "\n",
                                    timeout=env.connect_timeout + 120)
        if unreachable(rc):
            return {"result": "unreachable", "imported": imported}
        if rc != 0:
            return _failed(rc, errtext, imported)
        resp = _json(out)
        if resp is None or not isinstance(resp.get("records"), dict):
            return {"result": "error", "detail": "unreadable exchange", "imported": imported}
        with st.lock():
            counts = ps.import_records(env, st, resp["records"])
        for k, n in counts.items():
            imported[k] = imported.get(k, 0) + n
        if not (more or resp.get("more")):
            break
    return {"result": "ok", "imported": imported}


def _failed(rc, errtext, imported):
    if "membership_mismatch" in errtext:
        return {"result": "membership_mismatch", "imported": imported}
    return {"result": "error", "rc": rc, "imported": imported}


def sync_all(env, only=None):
    """B11: exchange with every other peer (never an observer), in roster
    order, tolerating unreachable ones. Records the outcome in
    peer/sync-state.json (the `fresh` flag of reads). -> {alias: result}."""
    pcfg = env.peer()
    results = {}
    if pcfg.role != "peer" or pcfg.block_reason():
        return results
    for e in pcfg.peers():
        if only is not None and e["alias"] not in only:
            continue
        results[e["alias"]] = sync_one(env, e["alias"])
    record_sync(env, results)
    return results


def record_sync(env, results):
    path = os.path.join(env.authority_dir(), "sync-state.json")
    state = rt.read_json(path)
    state = state if isinstance(state, dict) else {}
    now = rt.iso(rt.now_ts())
    for alias, r in results.items():
        cur = state.get(alias) if isinstance(state.get(alias), dict) else {}
        cur.update(last_attempt_at=now, result=r.get("result"))
        if r.get("result") == "ok":
            cur["last_ok_at"] = now
        state[alias] = cur
    rt.write_private_json(path, state)


def fresh_seconds(env):
    v = env.tm.get("peer_fresh_seconds")
    return v if isinstance(v, (int, float)) and not isinstance(v, bool) and v > 0 else DEFAULT_FRESH_SECONDS


def peer_is_fresh(env, alias):
    state = rt.read_json(os.path.join(env.authority_dir(), "sync-state.json"))
    cur = state.get(alias) if isinstance(state, dict) else None
    t = rt.parse_iso(cur.get("last_ok_at")) if isinstance(cur, dict) else None
    return t is not None and rt.now_ts() - t <= fresh_seconds(env)


def decorate_read(env, obj, thread):
    """B12: a read from the local merged store names its server and whether
    it can be called fresh: the thread's owner is this host, or this peer
    synced with that owner recently (a list needs every other peer fresh)."""
    pcfg = env.peer()
    obj["served_by"] = env.host()
    if pcfg.role == "observer":
        obj["observer"] = True
        obj["fresh"] = False
        return
    if thread is not None:
        owner = thread.get("owner_host_id")
        if owner == pcfg.self_id:
            obj["fresh"] = bool(obj.get("fresh", True))
        else:
            alias = pcfg.alias_of(owner)
            obj["fresh"] = bool(obj.get("fresh")) or (alias is not None and peer_is_fresh(env, alias))
        return
    obj["fresh"] = all(peer_is_fresh(env, e["alias"]) for e in pcfg.peers())


# ---------------------------------------------------------------------------
# routing (B12)
# ---------------------------------------------------------------------------


def resolve_owner(env, thread):
    """The roster entry of the winning owner of `thread`, or None."""
    return env.peer().by_id(thread.get("owner_host_id"))


def _load_thread(env, tid):
    st = rt.Store(env)
    with st.lock():
        return st.load_thread(tid)


def route_thread_mutation(env, tid, args, stdin_text=None):
    """A mutation of thread `tid` runs on the winning owner. Returns None when
    it should run here (this host owns the thread, or the thread is unknown
    and the local code reports that); otherwise the exit code of the relay,
    6 when the owner cannot be reached. A relayed call (`--peer-call`) never
    relays again: at a host that is not the owner it refuses `not_owner`."""
    t = _load_thread(env, tid)
    if t is None and not env.peer_call:
        sync_all(env)  # B12: reconcile before deciding the thread is unknown
        t = _load_thread(env, tid)
    if t is None or ps.owns(env, t):
        return None
    if env.peer_call:
        sys.stdout.write(rt.jdump({"result": "refused", "reason": "not_owner",
                                   "owner": env.peer().alias_of(t.get("owner_host_id"))}) + "\n")
        return rt.EX_FAIL
    for attempt in (0, 1):
        owner = resolve_owner(env, t)
        if owner is None:
            rt.err("the owner of thread %s is not in the roster" % tid)
            return rt.EX_UNREACHABLE
        rc, out, errtext = run_peer(env, owner["alias"], args, stdin_text)
        if unreachable(rc):
            rt.err("owner %s unreachable" % owner["alias"])
            return rt.EX_UNREACHABLE
        refused = rc == rt.EX_FAIL and (_json(out.strip().splitlines()[-1] if out.strip() else "") or {}).get(
            "reason") == "not_owner"
        if refused and attempt == 0:
            sync_all(env)  # the owner changed: learn the new claim, then retry once
            t = _load_thread(env, tid)
            if t is None or ps.owns(env, t):
                return None
            continue
        sys.stdout.write(out)
        sys.stderr.write(errtext)
        return rc
    return rt.EX_FAIL


# ---------------------------------------------------------------------------
# clients (D21): no replica, every public command relays to a peer
# ---------------------------------------------------------------------------


def _route_cache_path(env):
    return env.p("peer-route-cache.json")


def _cached_peer(env, key):
    doc = rt.read_json(_route_cache_path(env))
    v = doc.get(key) if isinstance(doc, dict) else None
    return v if isinstance(v, str) else None


def _remember_peer(env, key, alias):
    doc = rt.read_json(_route_cache_path(env))
    doc = doc if isinstance(doc, dict) else {}
    if doc.get(key) != alias:
        doc[key] = alias
        if len(doc) > 500:
            doc = {key: alias}
        rt.private_dir(env.state)
        rt.write_json_atomic(_route_cache_path(env), doc)


def client_relay(env, cmd, args, stdin_text=None, stream=False):
    """Relay a public command to the cached peer for its thread, then to the
    configured peers in roster order; the first reachable peer answers."""
    pcfg = env.peer()
    key = next((rt.norm_uuid(a) for a in args if rt.norm_uuid(a)), "_")
    order = [e["alias"] for e in pcfg.peers(include_self=True)]
    cached = _cached_peer(env, key)
    if cached in order:
        order.remove(cached)
        order.insert(0, cached)
    for alias in order:
        if stream:
            rc = stream_remote(env, alias, [cmd] + args)
            if rc is None:
                continue
        else:
            rc, out, errtext = rt.capture_remote(env, [cmd] + args, stdin_text, dest=alias)
            if unreachable(rc):
                continue
            sys.stdout.write(out)
            sys.stderr.write(errtext)
        with contextlib.suppress(OSError):
            _remember_peer(env, key, alias)
        return rc
    rt.err("no peer is reachable")
    return rt.EX_UNREACHABLE
