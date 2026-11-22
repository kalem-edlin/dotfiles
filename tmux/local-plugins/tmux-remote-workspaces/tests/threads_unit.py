#!/usr/bin/python3
"""Unit tests for the pure parts of libexec/threads/rwthreads.py and the
no-polling proof for watch (I9). Driven by test_threads_unit.sh, which turns
the `ok ...` / `FAIL ...` lines into harness results.

The watch proof instruments the process: select.select and time.sleep are
wrapped, a one-shot watch runs in a thread, and the test asserts it parks in
exactly one select() with no timeout, does not call time.sleep, uses no CPU
while parked, wakes within 100 ms of a commit, and is not woken into a
spurious result by a non-matching commit.
"""

import importlib.util
import io
import json
import os
import subprocess
import sys
import tempfile
import threading
import time

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
SRC = os.path.join(HERE, "..", "libexec", "threads", "rwthreads.py")

FAILED = 0


def ok(desc):
    print("ok   " + desc)


def bad(desc, got=None, want=None):
    global FAILED
    FAILED += 1
    print("FAIL " + desc)
    if got is not None or want is not None:
        print("     got:  %r\n     want: %r" % (got, want))


def eq(desc, got, want):
    if got == want:
        ok(desc)
    else:
        bad(desc, got, want)


def load(sandbox):
    os.environ["HOME"] = os.path.join(sandbox, "home")
    os.makedirs(os.environ["HOME"], exist_ok=True)
    os.environ["THREAD_MIRROR_STATE_DIR"] = os.path.join(sandbox, "state")
    os.environ["RW_THREADS_HOST"] = "authhost"
    cfg = os.path.join(sandbox, "config.json")
    with open(cfg, "w") as f:
        json.dump({"workers": [], "thread_mirroring": {"mode": "shadow", "authority": "authhost"}}, f)
    os.environ["TMUX_REMOTE_WORKSPACES_CONFIG"] = cfg
    os.umask(0o077)
    spec = importlib.util.spec_from_file_location("rwthreads", SRC)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def main():
    sandbox = tempfile.mkdtemp(prefix="rw-threads-unit.")
    m = load(sandbox)

    # --- cksum equals the system cksum (root_id) ---------------------------------
    for s in ("Developer/proj-a", "a", "", "Développement/日本語/x", "x" * 300):
        want = subprocess.run(["cksum"], input=s.encode(), stdout=subprocess.PIPE).stdout.split()[0].decode()
        eq("cksum matches `cksum` for %r" % s[:20], str(m.cksum(s.encode())), want)
    eq("root_id_of is the cksum string", m.root_id_of("Developer/proj"), "1573313796")

    # --- message cleaning and cap (D8) -------------------------------------------
    eq("cap: short text unchanged", m.cap_message("hello"), ("hello", False))
    eq("cap: None", m.cap_message(None), (None, False))
    eq("cap: non-string", m.cap_message(12), (None, False))
    eq("cap: ANSI and control characters removed, newline and tab kept",
       m.cap_message("a\x1b[31mb\x1b[0m\r\n\tc\x07d\x00e\x1b]0;title\x07f")[0], "ab\n\tcdef")
    big = "日" * 30000
    t, tr = m.cap_message(big)
    eq("cap: multibyte over 64 KiB is cut on a character boundary", (len(t), tr), (21845, True))
    eq("cap: result is at most 64 KiB and valid UTF-8", len(t.encode("utf-8")) <= 65536, True)
    t, tr = m.cap_message("é" * 32768)
    eq("cap: exactly 64 KiB is not truncated", (len(t), tr), (32768, False))
    t, tr = m.cap_message("é" * 32769)
    eq("cap: one character over is truncated", (len(t), tr), (32768, True))
    t, tr = m.cap_message("a" * 65536 + "b")
    eq("cap: ascii one byte over", (len(t), tr), (65536, True))
    t, tr = m.cap_message("\ud800 lone surrogate")
    eq("cap: a lone surrogate does not crash", tr, False)

    # --- the exact final marker ----------------------------------------------------
    eq("marker: last non-empty line", m.awaiting_marker("Q?\n\nAwaiting your input.\n  \n"), True)
    eq("marker: trimmed", m.awaiting_marker("  Awaiting your input.  "), True)
    eq("marker: not the last line", m.awaiting_marker("Awaiting your input.\nmore"), False)
    eq("marker: inexact", m.awaiting_marker("Awaiting your input"), False)
    eq("marker: non-string", m.awaiting_marker(None), False)

    # --- ids and timestamps ----------------------------------------------------------
    eq("norm_uuid: canonical", m.norm_uuid("0F8FAD5B-D9CB-469F-A165-70867728950E"), "0f8fad5b-d9cb-469f-a165-70867728950e")
    eq("norm_uuid: braces rejected", m.norm_uuid("{0f8fad5b-d9cb-469f-a165-70867728950e}"), None)
    eq("norm_uuid: path rejected", m.norm_uuid("../../etc/passwd"), None)
    eq("norm_uuid: hex without dashes rejected", m.norm_uuid("0f8fad5bd9cb469fa16570867728950e"), None)
    eq("iso/parse_iso round trip", m.parse_iso(m.iso(1700000000.123)), 1700000000.123)
    eq("parse_iso: Z without fraction", m.parse_iso("2000-01-01T00:00:00Z"), 946684800.0)
    eq("parse_iso: garbage", m.parse_iso("yesterday"), None)

    # --- roots -----------------------------------------------------------------------
    home = os.environ["HOME"]
    os.makedirs(os.path.join(home, "Developer", "proj", ".git"))
    os.makedirs(os.path.join(home, "Developer", "proj", "sub", "deep"))
    os.makedirs(os.path.join(home, "Developer", "plain", "x"))
    os.makedirs(os.path.join(home, ".git"))  # a dotfiles repo at $HOME is not a root
    eq("root_of: git worktree from a subdirectory", m.root_of(home, os.path.join(home, "Developer", "proj", "sub", "deep")), "Developer/proj")
    eq("root_of: plain directory is itself", m.root_of(home, os.path.join(home, "Developer", "plain", "x")), "Developer/plain/x")
    eq("root_of: home itself has no root", m.root_of(home, home), None)
    eq("root_of: outside home", m.root_of(home, "/usr/bin"), None)
    eq("root_of: relative path", m.root_of(home, "Developer/proj"), None)
    eq("root_of: None", m.root_of(home, None), None)

    # --- no-polling proof for a one-shot watch (I9) ---------------------------------------
    env = m.Env()
    eq("env: shadow mode, authority authhost", (env.mode, env.is_authority()), ("shadow", True))

    def rec(sid, status, message=None):
        import uuid
        return {"event_id": str(uuid.uuid4()), "kind": "status", "host": "authhost", "provider": "claude",
                "session_id": sid, "status": status, "message": message, "transcript_path": None,
                "root": None, "occurred_at": m.iso(time.time())}

    res = m.ingest_one(env, rec("w1", "working"))
    tid = res["thread_id"]

    selects = []
    sleeps = []
    real_select = m.select.select
    real_sleep = time.sleep

    def spy_select(r, w, x, timeout=None):
        selects.append(timeout)
        return real_select(r, w, x, timeout)

    def spy_sleep(s):
        if threading.current_thread().name == "watcher":
            sleeps.append(s)
        return real_sleep(s)

    m.select.select = spy_select
    time.sleep = spy_sleep
    try:
        out = io.StringIO()
        done = {}
        finished = threading.Event()

        def run():
            done["rc"] = m.watch_run(env, m.Filter(tid, None, ["awaiting", "done"]), None, ["awaiting", "done"], out)
            done["t"] = time.monotonic()
            finished.set()

        th = threading.Thread(target=run, name="watcher")
        th.start()
        deadline = time.monotonic() + 5
        while not selects and time.monotonic() < deadline:
            real_sleep(0.005)
        eq("one-shot parks in select()", len(selects), 1)
        eq("...with no timeout (blocks until woken)", selects[:1], [None])
        cpu0 = time.process_time()
        real_sleep(1.0)
        cpu1 = time.process_time()
        eq("...still one select after a second of waiting (no wake-ups, no polling)", len(selects), 1)
        eq("...and the watcher thread never called time.sleep", sleeps, [])
        eq("...and used (almost) no CPU while parked", (cpu1 - cpu0) < 0.05, True)
        eq("...and has not returned", finished.is_set(), False)

        m.ingest_one(env, rec("w1", "working"))  # a noop: no event, no wake
        real_sleep(0.2)
        eq("a noop commit neither wakes nor releases it", (len(selects), finished.is_set()), (1, False))

        r = m.ingest_one(env, rec("w1", "awaiting", "need you"))
        t_commit = time.monotonic()
        finished.wait(5)
        eq("a matching commit releases it", (finished.is_set(), done.get("rc")), (True, 0))
        eq("...within 100 ms of the commit", (done["t"] - t_commit) < 0.1, True)
        ev = json.loads(out.getvalue())
        eq("...printing exactly that event", (ev["status"], ev["message"], ev["sequence"]), ("awaiting", "need you", r["sequence"]))
        eq("...and removed its FIFO", os.listdir(os.path.join(env.state, "authority", "waiters")), [])
        th.join()

        # A commit between the state check and the wait cannot be missed: the
        # FIFO is registered inside the same lock that reads the state, so a
        # byte is already queued when select() first runs.
        selects.clear()
        done.clear()
        finished.clear()
        out = io.StringIO()
        res = m.ingest_one(env, rec("w2", "working"))
        tid2 = res["thread_id"]
        th = threading.Thread(target=lambda: (done.update(rc=m.watch_run(env, m.Filter(tid2, None, ["done"]), None, ["done"], out)), finished.set()), name="watcher")
        th.start()
        while not selects and not finished.is_set():
            real_sleep(0.002)
        m.ingest_one(env, rec("w2", "done", "fin"))
        finished.wait(5)
        eq("commit right after the watcher parked: seen", (finished.is_set(), json.loads(out.getvalue())["message"]), (True, "fin"))
        th.join()
    finally:
        m.select.select = real_select
        time.sleep = real_sleep

    # --- ENXIO cleanup of a dead waiter ------------------------------------------------------
    st = m.Store(env)
    w = m.Waiter(st)
    path = w.path
    os.close(w.rfd)
    os.close(w.wfd)  # a watcher that died without unlinking
    eq("dead waiter FIFO exists", os.path.exists(path), True)
    m.notify_waiters(st)
    eq("notify removes a FIFO with no reader", os.path.exists(path), False)

    # --- hook argv validation ---------------------------------------------------------------
    def env_with(on_status, mode="shadow"):
        cfg = os.path.join(sandbox, "c2.json")
        with open(cfg, "w") as f:
            json.dump({"thread_mirroring": {"mode": mode, "on_status": on_status}}, f)
        os.environ["TMUX_REMOTE_WORKSPACES_CONFIG"] = cfg
        return m.Env()

    e = env_with(["/bin/true", "x"])
    eq("on_status array of strings is accepted", (e.hook_argv, e.hook_invalid), (["/bin/true", "x"], False))
    for badv in ("echo hi", [], ["a", 1], {"a": 1}, 3):
        e = env_with(badv)
        eq("on_status %r disables the hook" % (badv,), (e.hook_argv, e.hook_invalid), (None, True))
    e = env_with(None)
    eq("on_status null: no hook, not invalid", (e.hook_argv, e.hook_invalid), (None, False))
    e = env_with(None, mode="bogus")
    eq("unknown mode is off", e.mode, "off")
    errbuf = io.StringIO()
    real_stderr, sys.stderr = sys.stderr, errbuf
    try:
        code = m.gate(e)
    finally:
        sys.stderr = real_stderr
    eq("off: gate refuses with 7 and the I1 message", (code, errbuf.getvalue()),
       (7, "rw threads: thread mirroring is off (thread_mirroring.mode)\n"))

    print("unit: %d failed" % FAILED)
    return 1 if FAILED else 0


if __name__ == "__main__":
    sys.exit(main())
