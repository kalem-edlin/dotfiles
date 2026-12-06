"""peer_start -- `start` and `send` (B13, B14) and the live sandbox (B26).

`start` creates a thread on a peer and launches the provider in a detached
tmux session; `send` pastes a follow-up prompt into the thread's recorded
pane on the owner. Both relay to the right peer first (B12). The sandbox
command writes the config and the wrapper a live validation runs through.

  cmd_start(env, args)           rw threads start --root <dir> --provider claude|pi
                                   [--worker <alias>] [--caller-tag <s>] --prompt-file <f>|-
  cmd_send(env, args)            rw threads send <id> --prompt-file <f>|-
  cmd_peer_sandbox(env, args)    rw threads peer-sandbox init --state <dir>
                                   --peers <alias>=<host_id>:<role>,... [--self <alias>]
  client_args(cmd, args)         a client reads the prompt file itself and relays
                                   it on stdin (the owner has no such file)

The tmux binary is `$RW_TMUX_BIN`, else `tmux` from PATH (tests put a fake
first). Nothing here ever reads or writes another namespace than the one
the process was given (THREAD_MIRROR_STATE_DIR / TMUX_REMOTE_WORKSPACES_CONFIG).

Not a script: rwthreads.py injects `rt`, `ps` (peer_store), `psy`
(peer_sync) and `pc` (peer_config).
"""

from __future__ import annotations

import contextlib
import fcntl
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import time
import uuid
from typing import Any

rt: Any = None
ps: Any = None
psy: Any = None
pc: Any = None

START_USAGE = ("start --root <dir> --provider claude|pi [--worker <alias>] [--caller-tag <tag>] "
               "--prompt-file <file>|-")
SEND_USAGE = "send <id> --prompt-file <file>|-"
SANDBOX_USAGE = "peer-sandbox init --state <dir> --peers <alias>=<host_id>:<role>,... [--self <alias>]"

START_PROMPT_MAX = 128 * 1024  # the prompt rides on the provider's command line
SEND_PROMPT_MAX = 1024 * 1024
CALLER_TAG_MAX = 200
TMUX_TIMEOUT = 15
PANE_RE = re.compile(r"^%[0-9]+$")
LAUNCH = {"claude": "claudef", "pi": "pif"}  # zsh functions of the login shell
TMUX_FALLBACK_PATHS = ("/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/usr/bin/tmux")


# ---------------------------------------------------------------------------
# argument parsing and prompts
# ---------------------------------------------------------------------------


def parse_start(args):
    """-> dict or None (usage)."""
    p = {"root": None, "provider": None, "worker": None, "tag": None, "prompt_file": None}
    i = 0
    flags = {"--root": "root", "--provider": "provider", "--worker": "worker",
             "--caller-tag": "tag", "--prompt-file": "prompt_file"}
    while i < len(args):
        key = flags.get(args[i])
        if key is None or i + 1 >= len(args) or p[key] is not None:
            return None
        p[key] = args[i + 1]
        i += 2
    if not p["root"] or p["provider"] not in rt.PROVIDERS or not p["prompt_file"]:
        return None
    if p["worker"] is not None and not rt.HOST_RE.match(p["worker"]):
        return None
    if p["tag"] is not None and (len(p["tag"]) > CALLER_TAG_MAX or rt._CTRL_RE.search(p["tag"])):
        return None
    return p


def parse_send(args):
    tid, pf = None, None
    i = 0
    while i < len(args):
        if args[i] == "--prompt-file" and i + 1 < len(args) and pf is None:
            pf = args[i + 1]
            i += 2
        elif tid is None and rt.norm_uuid(args[i]):
            tid = rt.norm_uuid(args[i])
            i += 1
        else:
            return None
    return {"tid": tid, "prompt_file": pf} if tid and pf else None


def read_prompt(path, cap):
    """-> (text, problem). `-` is stdin. UTF-8 only, non-empty, at most `cap` bytes."""
    try:
        if path == "-":
            data = sys.stdin.buffer.read(cap + 1)
        else:
            with open(path, "rb") as f:
                data = f.read(cap + 1)
    except OSError as e:
        return None, "cannot read the prompt file: %s" % e.strerror
    if len(data) > cap:
        return None, "the prompt is larger than %d bytes" % cap
    try:
        text = data.decode("utf-8")
    except UnicodeDecodeError:
        return None, "the prompt is not UTF-8"
    if not text.strip():
        return None, "the prompt is empty"
    return text, None


def client_args(cmd, args):
    """A client (no peer store) reads the prompt file here and relays
    `--prompt-file -` with the text on stdin. -> (args, stdin_text) or None."""
    p = parse_start(args) if cmd == "start" else parse_send(args)
    if p is None:
        return None
    text, problem = read_prompt(p["prompt_file"], START_PROMPT_MAX if cmd == "start" else SEND_PROMPT_MAX)
    if problem:
        rt.err(problem)
        return None
    out = list(args)
    out[out.index("--prompt-file") + 1] = "-"
    return out, text


def refuse(reason, message, code=None, **extra):
    """A bot-readable refusal on stdout and a human line on stderr."""
    rt.err(message)
    sys.stdout.write(rt.jdump(dict({"result": "refused", "reason": reason}, **extra)) + "\n")
    return rt.EX_FAIL if code is None else code


# ---------------------------------------------------------------------------
# tmux
# ---------------------------------------------------------------------------


def tmux_bin():
    return os.environ.get("RW_TMUX_BIN") or shutil.which("tmux") or next(
        (p for p in TMUX_FALLBACK_PATHS if os.access(p, os.X_OK)), "tmux")


def tmux(args, stdin=None):
    """-> (rc, stdout text, stderr text); rc None when tmux cannot run."""
    try:
        p = subprocess.run([tmux_bin()] + list(args), input=stdin, stdout=subprocess.PIPE,
                           stderr=subprocess.PIPE, timeout=TMUX_TIMEOUT)
    except (OSError, subprocess.SubprocessError):
        return None, "", ""
    return p.returncode, p.stdout.decode("utf-8", "replace"), p.stderr.decode("utf-8", "replace")


def pane_alive(pane):
    rc, out, _e = tmux(["display-message", "-p", "-t", pane, "#{pane_id}"])
    return rc == 0 and bool(out.strip())


# ---------------------------------------------------------------------------
# start (B13)
# ---------------------------------------------------------------------------


def resolve_root(env, given):
    """-> (abs dir, home-relative root, problem). A relative root is relative
    to HOME on the owner; an absolute one must be inside it."""
    home = os.path.realpath(env.home)
    g = given[2:] if given.startswith("~/") else given
    path = g if os.path.isabs(g) else os.path.join(home, g)
    if "\x00" in path:
        return None, None, "bad root"
    path = os.path.realpath(path)
    if not os.path.isdir(path):
        return None, None, "root %s does not exist on %s" % (given, env.host())
    rel = rt.root_of(env.home, path)
    if rel is None:
        return None, None, "root %s is not inside the home directory (or is the home directory itself)" % given
    return path, rel, None


def holder_is_live(env, holder):
    """A thread that holds a root keeps it unless it is done and its recorded
    pane is gone (a thread this host never launched has no pane: live)."""
    if holder is None:
        return False
    if holder.get("status") != "done":
        return True
    pane = (holder.get("local") or {}).get("pane")
    return not pane or pane_alive(pane)


def provider_env(env, tid):
    plugin = os.environ.get("RW_THREADS_PLUGIN_DIR") or rt.PLUGIN_DIR
    out = [("THREAD_MIRROR_STATE_DIR", env.state),
           ("TMUX_REMOTE_WORKSPACES_CONFIG", env.config_path),
           ("RW_THREADS_PLUGIN_DIR", plugin),
           ("RW_THREADS_THREAD_ID", tid)]
    host = os.environ.get("RW_THREADS_HOST")
    if host:
        out.append(("RW_THREADS_HOST", host))
    return out


def cmd_start(env, args):
    p = parse_start(args)
    if p is None:
        return rt.usage_error(START_USAGE)
    text, problem = read_prompt(p["prompt_file"], START_PROMPT_MAX)
    if problem:
        rt.err(problem)
        return rt.EX_USAGE
    pcfg = env.peer()
    worker = p["worker"]
    if worker and not env.peer_call and worker != env.host():
        entry = pcfg.by_alias(worker)
        if entry is None or entry["role"] != "peer":
            rt.err("%s is not a peer in the roster" % worker)
            return rt.EX_USAGE
        fwd = ["start", "--root", p["root"], "--provider", p["provider"]]
        if p["tag"] is not None:
            fwd += ["--caller-tag", p["tag"]]
        rc = psy.relay_mutation(env, worker, fwd + ["--prompt-file", "-"], stdin_text=text)
        if rc is None:
            rt.err("worker %s unreachable" % worker)
            return rt.EX_UNREACHABLE
        return rc
    return start_local(env, p, text)


def start_local(env, p, text):
    abs_dir, rel, problem = resolve_root(env, p["root"])
    if problem:
        return refuse("root_missing" if "does not exist" in problem else "root_outside_home", problem)
    for cand in {rel, os.path.relpath(abs_dir, os.path.realpath(env.home))}:
        e = rt.mirror_rules.eligibility(env, cand)
        if e["status_only"]:
            return refuse("never_mirror", "root %s sits under never_mirror entry %s" % (
                rel, e["never_mirror_entry"]), entry=e["never_mirror_entry"])
    rid = rt.root_id_of(rel)
    provider = p["provider"]
    me = env.peer().self_id
    st = rt.Store(env)
    with st.lock():
        held = ps.read_claim(st, rid)
        if held is not None and ps._valid_claim(held):
            if held["owner_host_id"] != me:
                return refuse("root_held", "root %s is held by %s" % (
                    rel, pcfg_alias(env, held["owner_host_id"])), owner=pcfg_alias(env, held["owner_host_id"]))
            holder = st.load_thread(held["thread_id"]) if held.get("thread_id") else None
            if holder is not None and holder_is_live(env, holder):
                return refuse("root_held", "root %s is held by thread %s" % (rel, holder["thread_id"]),
                              thread_id=holder["thread_id"])
        ts = rt.now_ts()
        thread = rt.new_thread(provider, env.host(), rel, ts)
        ps.stamp_new_thread(env, thread)
        tid = thread["thread_id"]
        thread["caller_tag"] = p["tag"]
        sid = str(uuid.uuid4())
        bkey = "%s--%s" % (provider, sid)
        sess = "rwt-" + tid[:8]

        prompts = os.path.join(env.authority_dir(), "prompts")
        rt.private_dir(prompts)
        pfile = os.path.join(prompts, tid + ".txt")
        rt.write_atomic(pfile, text.encode("utf-8"))

        cmd = ["new-session", "-d", "-s", sess, "-c", abs_dir, "-P", "-F", "#{pane_id}"]
        for k, v in provider_env(env, tid):
            cmd += ["-e", "%s=%s" % (k, v)]
        rc, out, errtext = tmux(cmd)
        if rc != 0:
            with contextlib.suppress(OSError):
                os.unlink(pfile)
            return refuse("tmux_failed", "tmux new-session failed: %s" % (errtext.strip() or "no tmux"))
        pane = out.strip() if PANE_RE.match(out.strip()) else sess + ":"

        # The pre-written binding is how the first SessionStart record finds
        # this thread (ingest_locked step 2).
        rt.upsert_binding(thread, env.host(), provider, sid, None)
        st.write_binding(bkey, tid)
        release_dead_holder(st, thread, rid)
        st.sync_worktree_lock(thread)
        thread["local"] = {"tmux_session": sess, "pane": pane, "prompt_file": pfile,
                           "started_at": rt.iso(ts)}
        st.save_thread(thread)

        line = "%s --session-id %s \"$(cat %s)\"" % (LAUNCH[provider], sid, shlex.quote(pfile))
        rc1, _o, e1 = tmux(["send-keys", "-t", pane, "-l", line])
        rc2, _o, e2 = tmux(["send-keys", "-t", pane, "Enter"]) if rc1 == 0 else (rc1, "", e1)
        if rc1 != 0 or rc2 != 0:
            tmux(["kill-session", "-t", sess])
            undo_start(st, thread, rid, bkey, pfile)
            return refuse("tmux_failed", "could not type the launch line: %s" % (e1 or e2).strip())
        cursor = ps.head_cursor(st)
    sys.stdout.write(rt.jdump({"result": "started", "thread_id": tid, "provider": provider,
                               "session_id": sid, "owner": env.host(), "root": rel,
                               "cursor": cursor, "tmux_session": sess}) + "\n")
    return 0


def pcfg_alias(env, host_id):
    return env.peer().alias_of(host_id) or host_id


def release_dead_holder(st, thread, rid):
    """A dead holder (done, pane gone) leaves its claim to the new thread: its
    lock is released first so sync_worktree_lock can write the new claim."""
    held = ps.read_claim(st, rid)
    if held is None or held.get("thread_id") in (None, thread["thread_id"]):
        return
    old = st.load_thread(held["thread_id"])
    if old is not None:
        old["worktree_lock"] = None
        st.save_thread(old)
    ps.write_claim(st.env, st, dict(held, thread_id=None))


def undo_start(st, thread, rid, bkey, pfile):
    """Take back a start whose provider never launched."""
    with contextlib.suppress(Exception):
        st.release_worktree_lock(thread, rid)
    for path in (st.thread_path(thread["thread_id"]), os.path.join(st.bindings, bkey), pfile):
        with contextlib.suppress(OSError):
            os.unlink(path)


# ---------------------------------------------------------------------------
# send (B14)
# ---------------------------------------------------------------------------


def settle_seconds():
    try:
        return max(0.0, float(os.environ.get("RW_THREADS_SEND_SETTLE", "0.25")))
    except ValueError:
        return 0.25


def cmd_send(env, args):
    p = parse_send(args)
    if p is None:
        return rt.usage_error(SEND_USAGE)
    text, problem = read_prompt(p["prompt_file"], SEND_PROMPT_MAX)
    if problem:
        rt.err(problem)
        return rt.EX_USAGE
    tid = p["tid"]
    routed = psy.route_thread_mutation(env, tid, ["send", tid, "--prompt-file", "-"], stdin_text=text)
    if routed is not None:
        return routed
    return send_local(env, tid, text)


def send_local(env, tid, text):
    st = rt.Store(env)
    with st.lock():
        t = st.load_thread(tid)
        if t is None:
            rt.err("unknown thread %s" % tid)
            return rt.EX_UNKNOWN_THREAD
        if not ps.owns(env, t):  # only reachable through a stale route
            return refuse("not_owner", "thread %s is owned by %s" % (tid, pcfg_alias(env, t.get("owner_host_id"))),
                          owner=pcfg_alias(env, t.get("owner_host_id")))
        pane = (t.get("local") or {}).get("pane")
        cursor = ps.head_cursor(st)  # the position before the paste
    if not pane:
        return refuse("no_pane", "thread %s has no tmux pane on %s (it was not started here)" % (tid, env.host()))
    rt.private_dir(env.authority_dir())
    lockfd = os.open(os.path.join(env.authority_dir(), ".send-%s.lock" % tid), os.O_RDWR | os.O_CREAT, 0o600)
    try:
        fcntl.flock(lockfd, fcntl.LOCK_EX)  # one paste at a time per pane
        if not pane_alive(pane):
            return refuse("pane_gone", "the pane of thread %s is gone" % tid)
        buf = "rwt-send-%d-%s" % (os.getpid(), tid[:8])
        rc, _o, e = tmux(["load-buffer", "-b", buf, "-"], stdin=text.encode("utf-8"))
        if rc != 0:
            return refuse("tmux_failed", "tmux load-buffer failed: %s" % e.strip())
        rc, _o, e = tmux(["paste-buffer", "-p", "-d", "-b", buf, "-t", pane])
        if rc != 0:
            tmux(["delete-buffer", "-b", buf])
            return refuse("tmux_failed", "tmux paste-buffer failed: %s" % e.strip())
        time.sleep(settle_seconds())  # let the provider take the paste before Enter
        rc, _o, e = tmux(["send-keys", "-t", pane, "Enter"])
        if rc != 0:
            return refuse("tmux_failed", "tmux send-keys failed: %s" % e.strip())
    finally:
        os.close(lockfd)
    sys.stdout.write(rt.jdump({"result": "sent", "thread_id": tid, "cursor": cursor}) + "\n")
    return 0


# ---------------------------------------------------------------------------
# peer-sandbox (B26)
# ---------------------------------------------------------------------------

_WRAPPER = """#!/usr/bin/env bash
# rw threads peer sandbox: every command through this wrapper runs in the
# separate namespace {state}
# and never touches ~/.local/state/thread-mirror-v2. Generated by
# `rw threads peer-sandbox init`.
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
export THREAD_MIRROR_STATE_DIR={state_q}
export TMUX_REMOTE_WORKSPACES_CONFIG={config_q}
export RW_THREADS_PLUGIN_DIR={plugin_q}
export RW_THREADS_REMOTE_RW={wrapper_q}
{tmux_line}exec {rw_q} "$@"
"""


def parse_peers(spec):
    """alias=host_id[:role],... -> (roster, problem)."""
    roster = []
    for item in spec.split(","):
        m = re.match(r"^([A-Za-z0-9._-]{1,64})=([0-9a-f-]{36})(?::(peer|observer))?$", item)
        if not m or rt.norm_uuid(m.group(2)) != m.group(2):
            return None, "bad peer %r (want <alias>=<lowercase uuid>:<peer|observer>)" % item
        roster.append({"alias": m.group(1), "host_id": m.group(2), "role": m.group(3) or "peer"})
    if len({e["alias"] for e in roster}) != len(roster) or len({e["host_id"] for e in roster}) != len(roster):
        return None, "duplicate alias or host_id in --peers"
    return roster, None


def tracked_never_mirror():
    cfg = rt.read_json(os.path.join(rt.PLUGIN_DIR, "config.json"))
    tm = cfg.get("thread_mirroring") if isinstance(cfg, dict) else None
    nm = tm.get("never_mirror") if isinstance(tm, dict) else None
    return rt.parse_never_mirror(nm)


def default_state_dirs(env):
    home = env.home
    return {os.path.realpath(os.path.join(os.environ.get("XDG_STATE_HOME") or os.path.join(home, ".local", "state"),
                                          "thread-mirror-v2")),
            os.path.realpath(os.path.join(home, ".local", "state", "thread-mirror-v2"))}


def cmd_peer_sandbox(env, args):
    if not args or args[0] != "init":
        return rt.usage_error(SANDBOX_USAGE)
    opts, i = {}, 1
    while i < len(args):
        if args[i] in ("--state", "--peers", "--self") and i + 1 < len(args) and args[i] not in opts:
            opts[args[i]] = args[i + 1]
            i += 2
        else:
            return rt.usage_error(SANDBOX_USAGE)
    if "--state" not in opts or "--peers" not in opts:
        return rt.usage_error(SANDBOX_USAGE)
    state = os.path.abspath(os.path.expanduser(opts["--state"]))
    if os.path.realpath(state) in default_state_dirs(env):
        rt.err("refusing to use the default thread-mirror-v2 namespace as a sandbox")
        return rt.EX_FAIL
    roster, problem = parse_peers(opts["--peers"])
    if problem:
        rt.err(problem)
        return rt.EX_USAGE
    me = opts.get("--self")
    if me is not None and me not in [e["alias"] for e in roster]:
        rt.err("--self %s is not in --peers" % me)
        return rt.EX_USAGE

    plugin = rt.PLUGIN_DIR
    hook = os.path.join(plugin, "hooks", "on-status-webhook")
    cfg = {
        "workers": [],
        "ssh": {"connect_timeout_seconds": 8, "preflight_timeout_seconds": 10, "status_timeout_seconds": 3},
        # `mode` first: the taps match it with a regex inside this object.
        "thread_mirroring": {
            "mode": "shadow", "topology": "peer", "recent_days": 30,
            "on_status": [hook], "on_status_timeout_seconds": 10,
            "never_mirror": tracked_never_mirror(),
            "peers": roster,
        },
    }
    rt.private_dir(state)
    config_path = os.path.join(state, "config.json")
    wrapper = os.path.join(state, "rw")
    rt.write_atomic(config_path, (json.dumps(cfg, indent=2) + "\n").encode("utf-8"))
    rt.write_atomic(os.path.join(state, "mode"), b"shadow\n")  # the taps read this first (I32)
    tmux_path = shutil.which("tmux")
    script = _WRAPPER.format(
        state=state, state_q=shlex.quote(state), config_q=shlex.quote(config_path),
        plugin_q=shlex.quote(plugin), wrapper_q=shlex.quote(wrapper),
        tmux_line=("export RW_TMUX_BIN=%s\n" % shlex.quote(tmux_path)) if tmux_path else "",
        rw_q=shlex.quote(os.path.join(plugin, "scripts", "rw")))
    rt.write_atomic(wrapper, script.encode("utf-8"))
    os.chmod(wrapper, 0o700)
    result = {"result": "initialized", "state": state, "config": config_path, "wrapper": wrapper,
              "membership": pc.fingerprint_of(roster), "self": me, "on_status": hook}
    if me is not None:
        child = dict(os.environ)
        for k in ("RW_THREADS_HOST", "THREAD_MIRROR_STATE_DIR", "TMUX_REMOTE_WORKSPACES_CONFIG"):
            child.pop(k, None)
        try:
            r = subprocess.run([wrapper, "threads", "peer-init", me], env=child, stdout=subprocess.PIPE,
                               stderr=subprocess.PIPE, timeout=60)
        except (OSError, subprocess.SubprocessError) as e:
            rt.err("peer-init failed: %s" % e)
            return rt.EX_FAIL
        if r.returncode != 0:
            sys.stderr.write(r.stderr.decode("utf-8", "replace"))
            return r.returncode
        with contextlib.suppress(ValueError):
            init = json.loads(r.stdout.decode("utf-8", "replace"))
            result["host_id"] = init.get("host_id")
            result["peer_init"] = init.get("result")
    sys.stdout.write(rt.jdump(result) + "\n")
    return 0
