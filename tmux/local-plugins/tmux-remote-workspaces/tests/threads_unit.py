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


    # --- P2: config defaults and validation -----------------------------------------------
    def env_cfg(tm, workers=()):
        cfg = os.path.join(sandbox, "c3.json")
        with open(cfg, "w") as f:
            json.dump({"workers": [{"alias": w} for w in workers], "thread_mirroring": tm}, f)
        os.environ["TMUX_REMOTE_WORKSPACES_CONFIG"] = cfg
        return m.Env()

    e = env_cfg({"mode": "shadow"})
    eq("P2 config defaults", (e.first_generation_cap_bytes, e.never_mirror, e.client_heartbeat_seconds, e.absent_after_seconds),
       (1073741824, ["Developer/tools", "Developer/ghidra_proj"], 60, 120))
    e = env_cfg({"first_generation_cap_bytes": 5, "never_mirror": ["a/b", "c"], "client_heartbeat_seconds": 0.5,
                 "absent_after_seconds": 7})
    eq("P2 config explicit values", (e.first_generation_cap_bytes, e.never_mirror, e.client_heartbeat_seconds, e.absent_after_seconds),
       (5, ["a/b", "c"], 0.5, 7))
    for badv in (0, -1, 1.5, "10", True, None, [1]):
        eq("first_generation_cap_bytes %r falls back" % (badv,), env_cfg({"first_generation_cap_bytes": badv}).first_generation_cap_bytes, 1073741824)
    for badv in (0, -3, "5", True, None):
        e = env_cfg({"client_heartbeat_seconds": badv, "absent_after_seconds": badv})
        eq("heartbeat/absent %r fall back" % (badv,), (e.client_heartbeat_seconds, e.absent_after_seconds), (60, 120))
    e = env_cfg({"never_mirror": ["ok", "/abs", "a/../b", "..", "", 3, None, "x/y", "ok"]})
    eq("never_mirror drops invalid entries and duplicates", e.never_mirror, ["ok", "x/y"])
    eq("never_mirror: an explicit empty list stays empty", env_cfg({"never_mirror": []}).never_mirror, [])
    for badv in ("Developer/tools", {"a": 1}, 7, None):
        eq("never_mirror %r gives the default list" % (badv,), env_cfg({"never_mirror": badv}).never_mirror,
           ["Developer/tools", "Developer/ghidra_proj"])

    # --- P2: host identity (amended I3) -----------------------------------------------------
    real_host = os.environ.pop("RW_THREADS_HOST", None)
    state = os.path.join(sandbox, "host-state")
    os.environ["THREAD_MIRROR_STATE_DIR"] = state
    alias_file = os.path.join(state, "host-alias")

    def host_for(fake, authority="auth", workers=("w1",)):
        os.environ["RW_THREADS_FAKE_HOSTNAME"] = fake
        e = env_cfg({"authority": authority}, workers)
        return e.host()

    eq("host: unknown hostname is the laptop constant", (host_for("Some-Box.local"), m.LAPTOP), ("laptop", "laptop"))
    eq("host: nothing written for the laptop", os.path.exists(state), False)
    eq("host: worker hostname gives its alias", host_for("W1.example.net"), "w1")
    eq("host: alias persisted", open(alias_file).read(), "w1\n")
    eq("host: authority hostname gives the authority", host_for("AUTH"), "auth")
    eq("host: alias updated", open(alias_file).read(), "auth\n")
    eq("host: host-alias naming a worker wins for an unknown hostname", host_for("whatever"), "auth")
    with open(alias_file, "w") as f:
        f.write("stale\n")
    eq("host: stale host-alias ignored", host_for("whatever"), "laptop")
    eq("host: stale host-alias untouched", open(alias_file).read(), "stale\n")
    os.environ["RW_THREADS_HOST"] = "forced"
    eq("host: RW_THREADS_HOST wins", host_for("w1"), "forced")
    del os.environ["RW_THREADS_HOST"]
    del os.environ["RW_THREADS_FAKE_HOSTNAME"]
    os.environ["RW_THREADS_HOST"] = real_host or "authhost"
    os.environ["THREAD_MIRROR_STATE_DIR"] = os.path.join(sandbox, "state")

    # --- P2: fake clock and fault injection -------------------------------------------------
    clock = os.path.join(sandbox, "clock")
    with open(clock, "w") as f:
        f.write("1700000000.5\n")
    os.environ["RW_THREADS_FAKE_CLOCK"] = clock
    eq("now_ts reads the fake clock file", m.now_ts(), 1700000000.5)
    with open(clock, "w") as f:
        f.write("not a number")
    eq("now_ts falls back to real time on a bad clock file", abs(m.now_ts() - time.time()) < 5, True)
    os.environ["RW_THREADS_FAKE_CLOCK"] = os.path.join(sandbox, "no-such-clock")
    eq("now_ts falls back to real time on a missing clock file", abs(m.now_ts() - time.time()) < 5, True)
    del os.environ["RW_THREADS_FAKE_CLOCK"]
    eq("now_ts is real time when unset", abs(m.now_ts() - time.time()) < 5, True)
    m.fault_point("source.capture")
    ok("fault_point is a no-op when RW_THREADS_FAULT is unset")
    for fault, hit in (("source.capture", True), ("source.rename", False)):
        r = subprocess.run(
            [sys.executable, "-c",
             "import importlib.util,sys; sp=importlib.util.spec_from_file_location('r', sys.argv[1]);"
             "m=importlib.util.module_from_spec(sp); sp.loader.exec_module(m);"
             "m.fault_point('source.capture'); print('survived')", SRC],
            env=dict(os.environ, RW_THREADS_FAULT=fault), stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        eq("fault_point %s %s" % (fault, "SIGKILLs the process" if hit else "ignores other names"),
           (r.returncode, r.stdout.strip()), (-9, b"") if hit else (0, b"survived"))

    # --- P2: generation records -------------------------------------------------------------
    g1, g2 = m.new_generation_id(1700000000.0), m.new_generation_id(1700000001.5)
    eq("generation id format", bool(m.GID_RE.match(g1)), True)
    eq("generation id embeds nanoseconds", g1[:20], "%020d" % 1700000000000000000)
    eq("generation ids sort by time", g1 < g2, True)
    eq("generation ids differ at the same instant", m.new_generation_id(5.0) != m.new_generation_id(5.0), True)

    tid = "0f8fad5b-d9cb-469f-a165-70867728950e"
    h = "a" * 64
    src = m.source_generation_record(
        generation_id=g1, root="Developer/proj", root_id="123456", root_kind="git", source_host="laptop",
        thread_id=tid, control_epoch=2, worktree_lock="123456", created_at=1700000000.0,
        content_fingerprint=h, manifest_fingerprint="b" * 64, byte_count=10,
        excluded_present=["node_modules", ".next", "node_modules"], complete_hosts=["mini", "laptop", "mini"],
        payload={"tracked.patch": h}, submodules=[{"path": "lib/x", "state": "initialized", "gitlink": "c" * 40, "fingerprint": h}])
    eq("source record: schema and version", (src["schema"], src["version"]), ("thread-mirror-v2/source-generation", 1))
    eq("source record: sorted unique lists", (src["excluded_present"], src["complete_hosts"]), ([".next", "node_modules"], ["laptop", "mini"]))
    eq("source record: defaults", (src["base_generation"], src["lfs"]), (None, {"pointer_files": 0, "unsmudged": False}))
    eq("source record: created_at from epoch seconds", src["created_at"], "2023-11-14T22:13:20.000Z")
    eq("source record keys", sorted(src), sorted([
        "schema", "version", "generation_id", "root", "root_id", "root_kind", "source_host", "thread_id", "control_epoch",
        "worktree_lock", "created_at", "content_fingerprint", "manifest_fingerprint", "byte_count", "base_generation",
        "submodules", "excluded_present", "lfs", "payload", "complete_hosts"]))
    eq("source record validates", m.validate_generation_record(src), [])
    try:
        m.source_generation_record(bogus=1)
        bad("source record rejects an unknown field")
    except TypeError:
        ok("source record rejects an unknown field")

    def mutated(rec, **kv):
        r = json.loads(json.dumps(rec))
        for k, v in kv.items():
            if v is KeyError:
                del r[k]
            else:
                r[k] = v
        return r

    for desc, kv in (
        ("bad schema", {"schema": "x"}), ("bad version", {"version": 2}), ("bool version", {"version": True}),
        ("missing key", {"root": KeyError}), ("bad generation id", {"generation_id": "../x"}),
        ("short generation id", {"generation_id": "1-aaaaaaaa"}), ("bad thread id", {"thread_id": "../../etc"}),
        ("non-digit root id", {"root_id": "12a"}), ("short hash", {"content_fingerprint": "abc"}),
        ("uppercase hash", {"content_fingerprint": "A" * 64}), ("bad manifest hash", {"manifest_fingerprint": None}),
        ("bad kind", {"root_kind": "svn"}), ("negative bytes", {"byte_count": -1}), ("float epoch", {"control_epoch": 1.5}),
        ("absolute root", {"root": "/etc"}), ("dotdot root", {"root": "a/../../b"}),
        ("bad base", {"base_generation": "x"}), ("bad host", {"source_host": "a b"}),
        ("unsorted excluded", {"excluded_present": ["b", "a"]}), ("unsorted hosts", {"complete_hosts": ["z", "a"]}),
        ("bad payload hash", {"payload": {"x": "zz"}}), ("payload path", {"payload": {"a/../b": h}}), ("payload absolute", {"payload": {"/a": h}}),
        ("bad lfs", {"lfs": {"pointer_files": "1", "unsmudged": False}}),
        ("bad submodule state", {"submodules": [{"path": "a", "state": "x", "gitlink": "c" * 40, "fingerprint": h}]}),
        ("bad gitlink", {"submodules": [{"path": "a", "state": "initialized", "gitlink": "zz", "fingerprint": h}]}),
        ("bad created_at", {"created_at": "yesterday"}),
    ):
        eq("source record invalid: %s" % desc, bool(m.validate_generation_record(mutated(src, **kv))), True)
    eq("not an object", bool(m.validate_generation_record([])), True)
    eq("uninitialized submodule may have a null fingerprint",
       m.validate_generation_record(mutated(src, submodules=[{"path": "a", "state": "uninitialized", "gitlink": "c" * 40, "fingerprint": None}])), [])

    conv = m.conversation_generation_record(
        generation_id=g2, thread_id=tid, provider="claude",
        binding={"host": "laptop", "provider": "claude", "session_id": "sess-1", "transcript_path": "/x/y.jsonl"},
        source_host="laptop", control_epoch=1, created_at="2023-11-14T22:13:20.000Z", content_fingerprint=h,
        payload={"session.jsonl": h}, complete_hosts=["laptop"])
    eq("conversation record: schema", conv["schema"], "thread-mirror-v2/conversation-generation")
    eq("conversation record validates", m.validate_generation_record(conv), [])
    for desc, kv in (
        ("unknown provider", {"provider": "gpt"}),
        ("binding provider mismatch", {"binding": {"host": "laptop", "provider": "pi", "session_id": "s", "transcript_path": None}}),
        ("binding session path", {"binding": {"host": "laptop", "provider": "claude", "session_id": "../x", "transcript_path": None}}),
        ("binding dots session", {"binding": {"host": "laptop", "provider": "claude", "session_id": "..", "transcript_path": None}}),
        ("binding not object", {"binding": "x"}), ("bad payload", {"payload": []}),
    ):
        eq("conversation record invalid: %s" % desc, bool(m.validate_generation_record(mutated(conv, **kv))), True)
    eq("conversation null transcript path is valid",
       m.validate_generation_record(mutated(conv, binding={"host": "laptop", "provider": "claude", "session_id": "s", "transcript_path": None})), [])

    ptr = m.generation_pointer(src)
    eq("generation_pointer fields", ptr, {
        "generation_id": g1, "created_at": src["created_at"], "content_fingerprint": h, "source_host": "laptop",
        "control_epoch": 2, "complete_hosts": ["laptop", "mini"]})
    ptr["complete_hosts"].append("x")
    eq("generation_pointer copies complete_hosts", src["complete_hosts"], ["laptop", "mini"])
    eq("current_pointer", m.current_pointer(src, 1700000002.0),
       {"generation_id": g1, "promoted_at": "2023-11-14T22:13:22.000Z", "control_epoch": 2, "content_fingerprint": h})

    ix = m.mirror_index_record("root", "123456")
    eq("mirror index: empty record", ix, {
        "schema": "thread-mirror-v2/mirror-index", "version": 1, "kind": "root", "key": "123456", "current": None,
        "generations": {}, "rejected": [], "updated_at": None})
    eq("mirror index: empty record validates", m.validate_mirror_index(ix), [])
    ix["generations"][g1] = m.mirror_index_entry(src)
    ix["current"] = g1
    ix["rejected"].append({"generation_id": g2, "reason": "old_epoch", "at": "2023-11-14T22:13:20.000Z"})
    eq("mirror index: filled record validates", m.validate_mirror_index(ix), [])
    eq("mirror index entry", ix["generations"][g1], {
        "created_at": src["created_at"], "complete_hosts": ["laptop", "mini"], "base_generation": None, "control_epoch": 2})
    eq("mirror index: current must be known", bool(m.validate_mirror_index(mutated(ix, current=g2))), True)
    eq("mirror index: conversation key is a uuid", m.validate_mirror_index(m.mirror_index_record("conversation", tid, 1.0)), [])
    eq("mirror index: bad conversation key", bool(m.validate_mirror_index(m.mirror_index_record("conversation", "x"))), True)
    eq("mirror index: bad kind", bool(m.validate_mirror_index(m.mirror_index_record("thing", "1"))), True)

    # --- P2: paths (pure; nothing is created) ---------------------------------------------
    os.environ["THREAD_MIRROR_STATE_DIR"] = os.path.join(sandbox, "fresh-state")
    e = env_cfg({"mode": "shadow"})
    st = e.state
    eq("paths: feed, client, loop", (e.feed_path(), e.client_dir(), e.mirror_loop_dir()),
       (st + "/feed.json", st + "/client", st + "/mirror-loop"))
    eq("paths: root mirror", (e.mirror_root_dir("42"), e.mirror_root_object_store("42"), e.mirror_root_current_path("42"),
                              e.mirror_root_rejected_dir("42"), e.mirror_root_generation_dir("42", g1)),
       (st + "/mirrors/roots/42", st + "/mirrors/roots/42/object-store", st + "/mirrors/roots/42/current.json",
        st + "/mirrors/roots/42/rejected", st + "/mirrors/roots/42/generations/" + g1))
    eq("paths: conversation mirror", (e.mirror_conv_dir(tid), e.mirror_conv_current_path(tid), e.mirror_conv_rejected_dir(tid),
                                      e.mirror_conv_generation_dir(tid, g1)),
       (st + "/mirrors/conversations/" + tid, st + "/mirrors/conversations/" + tid + "/current.json",
        st + "/mirrors/conversations/" + tid + "/rejected", st + "/mirrors/conversations/" + tid + "/generations/" + g1))
    eq("paths: staging, archive", (e.staging_dir(), e.archive_dir(), e.archive_payload_dir("claude", "s1", h)),
       (st + "/mirrors/staging", st + "/conversation-archive", st + "/conversation-archive/payloads/claude/s1/" + h))
    eq("paths: authority records", (e.archive_seed_path("laptop"), e.laptop_host_path(), e.mirror_index_dir(),
                                    e.mirror_index_path("root", "42"), e.mirror_index_path("conversation", tid)),
       (st + "/authority/archive-seeds/laptop.json", st + "/authority/hosts/laptop.json", st + "/authority/mirror-index",
        st + "/authority/mirror-index/roots/42.json", st + "/authority/mirror-index/conversations/" + tid + ".json"))
    for desc, fn in (
        ("root id", lambda: e.mirror_root_dir("../x")), ("thread id", lambda: e.mirror_conv_dir("../x")),
        ("generation id", lambda: e.mirror_root_generation_dir("42", "../x")),
        ("provider", lambda: e.archive_payload_dir("evil", "s", h)), ("session", lambda: e.archive_payload_dir("claude", "..", h)),
        ("host", lambda: e.archive_seed_path("../x")), ("index kind", lambda: e.mirror_index_path("x", "1")),
    ):
        try:
            fn()
            bad("paths reject a bad %s" % desc)
        except ValueError:
            ok("paths reject a bad %s" % desc)
    eq("paths do not create the state dir", os.path.exists(st), False)
    os.environ["THREAD_MIRROR_STATE_DIR"] = os.path.join(sandbox, "state")

    # --- P2: write_private_json ---------------------------------------------------------------
    os.umask(0o022)
    target = os.path.join(sandbox, "priv", "a", "b", "x.json")
    m.write_private_json(target, {"k": 1})
    os.umask(0o077)
    eq("write_private_json content", json.load(open(target)), {"k": 1})
    eq("write_private_json: file 0600", oct(os.stat(target).st_mode & 0o777), "0o600")
    eq("write_private_json: created dirs 0700 under a lax umask",
       [oct(os.stat(os.path.join(sandbox, "priv", *p)).st_mode & 0o777) for p in ([], ["a"], ["a", "b"])], ["0o700"] * 3)
    m.write_private_json(target, {"k": 2})
    eq("write_private_json replaces atomically", (json.load(open(target)), sorted(os.listdir(os.path.dirname(target)))), ({"k": 2}, ["x.json"]))

    print("unit: %d failed" % FAILED)
    return 1 if FAILED else 0


if __name__ == "__main__":
    sys.exit(main())
