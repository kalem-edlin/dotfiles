"""mirror_loop -- the per-host mirror scheduler and retention (P2, W6).

Plan: docs/tasks/remote-thread-mirroring-p2-plan.md, "Scheduling and client
protocol", "Eligibility, cap, notices, and retention", work unit W6.

`rw threads mirror-loop [--tmux-server-pid <pid>] [--once]` is the one
long-lived process per host state namespace (shadow mode only, any host,
including the authority). It never blocks provider hooks or status ingest: it
is a separate process that only calls the generation code of W3 (sources) and
W5 (conversations) and the transport of W1 (push to / pull from the
authority). Per pass:

  1. reconcile      mirror_store.reconcile (staging of dead processes, orphan
                    generations on the authority, stale current.json)
  2. threads        the authority reads its own store; any other host reads
                    its local feed.json (the W7 client keeps it), falling back
                    to ONE relayed `rw threads list --json`; with neither the
                    pass is skipped quietly.
  3. conversations  every locally controlled hot thread (mirror_conv
                    .eligibility) at least every RW_THREADS_MIRROR_CONV_SECONDS
                    (8, so promotion lands inside the 10 s bound); a thread whose transcript did not change since its
                    last successful snapshot costs one stat(2), not a copy.
  4. sources        one capture per root (the thread holding the worktree
                    lock) at least every RW_THREADS_MIRROR_SOURCE_SECONDS (25, for
                    the 30 s bound),
                    earlier when Watchman reports a settled idle burst.
  5. pulls          non-authority host only: hot threads controlled elsewhere
                    are pulled from the authority at the same cadences (the
                    authority never connects to the laptop).
  6. archive        mirror_conv.archive_seed in small chunks until complete.
  7. retention      prune_mirrors, throttled in the daemon.

Failure handling: an unreachable authority, a retry or a rejected promotion
only schedules the next attempt; nothing is deleted and previous current
pointers never move. A pass never raises.

Watchman is optional. When a binary is found, one persistent `watchman -j`
process per locally controlled root holds a `subscribe` with `settle`
(RW_THREADS_MIRROR_SETTLE_MS, default 2000). A settled notification schedules
that root's source pass early (no more than every 2 s). Watchman errors, exit,
`is_fresh_instance` or absence change nothing: the periodic pass always stays.
The main loop blocks in select(2) on the Watchman pipes with a timeout equal
to the next deadline (a scheduler, not a status watch).

Retention (D1): see prune_mirrors.

Not a script: rwthreads.py injects `rt`, `ms`, `mt`, `mc`, `msrc` and `mr`
(never import rwthreads from here).
"""

from __future__ import annotations

import contextlib
import errno
import fcntl
import json
import os
import re
import select
import shutil
import signal
import subprocess
import sys
import time
from typing import Any

rt: Any = None  # rwthreads
ms: Any = None  # mirror_store
mt: Any = None  # mirror_transport
mc: Any = None  # mirror_conv
msrc: Any = None  # mirror_source
mr: Any = None  # mirror_rules

USAGE = "mirror-loop [--tmux-server-pid <pid>] [--once]"
PRUNE_USAGE = "prune-mirrors [--now <epoch>] [--json]"

HEX64_RE = re.compile(r"^[0-9a-f]{64}$")
DEFAULT_CONV_SECONDS = 8.0  # D3 bound 10 s minus capture and push time
DEFAULT_SOURCE_SECONDS = 25.0  # D3 bound 30 s minus capture and push time
DEFAULT_SETTLE_MS = 2000
WATCH_MIN_GAP = 2.0
WATCH_EXCLUDED_DIRS = (".git", "node_modules", "DerivedData", ".venv")
LOG_CAP_BYTES = 256 * 1024


# ---------------------------------------------------------------------------
# settings (every interval injectable)
# ---------------------------------------------------------------------------


def _fenv(name, default, minimum=0.0):
    try:
        v = float(os.environ.get(name, ""))
    except ValueError:
        return default
    return v if v > minimum else default


class Settings:
    def __init__(self, env):
        self.conv = _fenv("RW_THREADS_MIRROR_CONV_SECONDS", DEFAULT_CONV_SECONDS)
        self.source = _fenv("RW_THREADS_MIRROR_SOURCE_SECONDS", DEFAULT_SOURCE_SECONDS)
        self.settle_ms = int(_fenv("RW_THREADS_MIRROR_SETTLE_MS", DEFAULT_SETTLE_MS))
        self.watch_gap = _fenv("RW_THREADS_MIRROR_WATCH_GAP_SECONDS", WATCH_MIN_GAP)
        self.watch_retry = _fenv("RW_THREADS_MIRROR_WATCH_RETRY_SECONDS", 60.0)
        self.archive_budget = _fenv("RW_THREADS_MIRROR_ARCHIVE_BUDGET_SECONDS", 1.0)
        self.archive_retry = _fenv("RW_THREADS_MIRROR_ARCHIVE_RETRY_SECONDS", 60.0)
        self.prune_every = _fenv("RW_THREADS_MIRROR_PRUNE_SECONDS", 300.0)
        self.reconcile_every = _fenv("RW_THREADS_MIRROR_RECONCILE_SECONDS", 300.0)
        self.force_conv = _fenv("RW_THREADS_MIRROR_FORCE_SECONDS", 300.0)
        hb = float(env.client_heartbeat_seconds)
        self.feed_stale = _fenv("RW_THREADS_MIRROR_FEED_STALE_SECONDS", max(3.0 * hb, 120.0))


def watchman_binary():
    """RW_THREADS_WATCHMAN_BIN (a path, or `none` to disable), else PATH."""
    v = os.environ.get("RW_THREADS_WATCHMAN_BIN")
    if v is not None:
        return None if v in ("", "none", "off") else v
    return shutil.which("watchman")


# ---------------------------------------------------------------------------
# thread data
# ---------------------------------------------------------------------------


def _norm_thread(t):
    if not isinstance(t, dict) or not isinstance(t.get("thread_id"), str):
        return None
    out = dict(t)
    out["bindings"] = [b for b in (t.get("bindings") or []) if isinstance(b, dict)]
    out["pinned"] = bool(t.get("pinned"))
    out["root_pinned"] = bool(t.get("root_pinned")) or out["pinned"]
    return out


def _with_root_pins(threads):
    pinned = {t.get("root_id") for t in threads if t.get("pinned") and t.get("root_id")}
    for t in threads:
        t["root_pinned"] = bool(t.get("pinned")) or (t.get("root_id") in pinned)
    return threads


def _feed_threads(env, cfg):
    feed = rt.read_json(env.feed_path())
    if not isinstance(feed, dict) or not isinstance(feed.get("threads"), list):
        return None
    seen = rt.parse_iso(feed.get("confirmed_at")) or rt.parse_iso(feed.get("received_at"))
    if seen is None or rt.now_ts() - seen > cfg.feed_stale:
        return None
    return feed["threads"]


def load_threads(env, cfg):
    """-> (threads, source) with source "store", "feed" or "relay"; or
    (None, None) when this host has no thread data (no error spam)."""
    if env.is_authority():
        threads = [t for t in map(_norm_thread, rt.Store(env).list_threads()) if t]
        return _with_root_pins(threads), "store"
    rows = _feed_threads(env, cfg)
    source = "feed"
    if rows is None:
        rc, out, _e = rt.capture_remote(env, ["list", "--json"])
        if rc != 0:
            return None, None
        try:
            snap = json.loads(out)
        except ValueError:
            return None, None
        rows = snap.get("threads") if isinstance(snap, dict) else None
        if not isinstance(rows, list):
            return None, None
        source = "relay"
    threads = [t for t in map(_norm_thread, rows) if t]
    return _with_root_pins(threads), source


def _last_json_line(text, key=None):
    for line in text.splitlines()[::-1]:
        try:
            v = json.loads(line)
        except ValueError:
            continue
        if isinstance(v, dict) and (key is None or key in v):
            return v
    return None


def fetch_conversation_view(env, tid):
    """The authority's thread view for a conversation snapshot, relayed.
    -> (view, None) or (None, "unreachable" | "error")."""
    rc, out, _e = rt.capture_remote(env, ["conversation-meta", tid])
    if rc is None or rc == 255:
        return None, "unreachable"
    if rc != 0:
        return None, "error"
    v = _last_json_line(out)
    return (v, None) if v is not None else (None, "error")


def fetch_source_facts(env, tid):
    """The authority's source-status for a thread (its record and the
    current generation), relayed. -> (facts, None) or (None, reason)."""
    rc, out, _e = rt.capture_remote(env, ["source-status", "--thread", tid])
    if rc is None or rc == 255:
        return None, "unreachable"
    if rc != 0:
        return None, "error"
    v = _last_json_line(out, "current")
    return (v, None) if v is not None else (None, "error")


# ---------------------------------------------------------------------------
# watchman
# ---------------------------------------------------------------------------


class Watchers:
    """One persistent `watchman -j` per watched root (the documented CLI takes
    a single JSON command on stdin, so a process per root keeps every
    subscription independent). Any trouble marks that root failed for a
    while; the periodic pass never depends on it."""

    def __init__(self, binary, cfg):
        self.binary = binary
        self.cfg = cfg
        self.procs = {}   # root_abs -> {"proc", "fd", "buf"}
        self.retry_at = {}
        self.events = 0
        self.failures = 0

    def fds(self):
        return [w["fd"] for w in self.procs.values()]

    def sync(self, wanted):
        for root in list(self.procs):
            if root not in wanted:
                self._stop(root)
        now = time.monotonic()
        started = 0
        for root in sorted(wanted):
            if root not in self.procs and now >= self.retry_at.get(root, 0):
                if started >= 2:  # watch-project can take seconds: never stall the deadlines for long
                    break
                started += 1
                self._start(root)

    def _start(self, root):
        try:
            p = subprocess.run([self.binary, "watch-project", root], stdin=subprocess.DEVNULL,
                               stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=5)
            info = json.loads(p.stdout.decode("utf-8", "replace") or "{}") if p.returncode == 0 else {}
        except (OSError, subprocess.TimeoutExpired, ValueError):
            info = None
        if not isinstance(info, dict) or "error" in info:
            self._fail(root)
            return
        watch = info.get("watch") if isinstance(info.get("watch"), str) else root
        sub = {
            "expression": ["not", ["anyof"] + [["dirname", d] for d in WATCH_EXCLUDED_DIRS]],
            "fields": ["name"], "settle": self.cfg.settle_ms, "empty_on_fresh_instance": True,
        }
        if isinstance(info.get("relative_path"), str) and info["relative_path"]:
            sub["relative_root"] = info["relative_path"]
        try:
            proc = subprocess.Popen(
                [self.binary, "--no-pretty", "--persistent", "--server-encoding=json", "--output-encoding=json", "-j"],
                stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
            proc.stdin.write((json.dumps(["subscribe", watch, "rw-mirror", sub]) + "\n").encode("utf-8"))
            proc.stdin.flush()
        except (OSError, ValueError):
            self._fail(root)
            return
        self.procs[root] = {"proc": proc, "fd": proc.stdout.fileno(), "buf": b""}

    def _stop(self, root):
        w = self.procs.pop(root, None)
        if w is None:
            return
        proc = w["proc"]
        with contextlib.suppress(OSError):
            proc.stdin.close()
        with contextlib.suppress(OSError):
            proc.terminate()
        try:
            proc.wait(timeout=2)
        except subprocess.TimeoutExpired:
            with contextlib.suppress(OSError):
                proc.kill()
            proc.wait()
        with contextlib.suppress(OSError):
            proc.stdout.close()

    def _fail(self, root):
        self.failures += 1
        self._stop(root)
        self.retry_at[root] = time.monotonic() + self.cfg.watch_retry

    def read(self, ready):
        """Consume readable pipes. -> set of root_abs with a settled change."""
        settled = set()
        for root, w in list(self.procs.items()):
            if w["fd"] not in ready:
                continue
            try:
                chunk = os.read(w["fd"], 65536)
            except OSError as e:
                if e.errno in (errno.EAGAIN, errno.EINTR):
                    continue
                chunk = b""
            if not chunk:
                self._fail(root)
                continue
            objs, bad = self._parse(w, chunk)
            if bad:
                self._fail(root)
                continue
            for obj in objs:
                if not isinstance(obj, dict):
                    continue
                if "error" in obj:
                    self._fail(root)
                    break
                if not obj.get("subscription") or obj.get("is_fresh_instance"):
                    continue  # acks, logs, the baseline and recrawls: the periodic pass covers them
                if obj.get("files"):
                    self.events += 1
                    settled.add(root)
        return settled

    @staticmethod
    def _parse(w, chunk):
        """Every complete JSON document in the pipe so far (one per line or
        pretty-printed), keeping a partial tail for the next read.
        -> (documents, protocol_error)."""
        text = (w["buf"] + chunk).decode("utf-8", "replace")
        dec = json.JSONDecoder()
        objs = []
        while True:
            text = text.lstrip()
            if not text:
                break
            if text[0] not in "{[":
                return objs, True  # not the JSON protocol at all
            try:
                obj, end = dec.raw_decode(text)
            except ValueError:
                break  # incomplete: wait for more
            objs.append(obj)
            text = text[end:]
        w["buf"] = text.encode("utf-8", "replace")
        return objs, len(w["buf"]) > (4 << 20)

    def close(self):
        for root in list(self.procs):
            self._stop(root)


# ---------------------------------------------------------------------------
# one loop's state and the passes
# ---------------------------------------------------------------------------


class Loop:
    def __init__(self, env, cfg):
        self.env = env
        self.cfg = cfg
        self.host = env.host()
        self.authority = env.is_authority()
        self.conv_seen = {}      # thread_id -> (epoch, (size, mtime_ns), monotonic)
        self.lock_holder = {}    # root_id -> thread_id that last held the lock for us
        self.last_src = {}       # root_id -> monotonic of the last capture attempt
        self.early = {}          # root_id -> monotonic when an early pass may run
        self.root_abs = {}       # root_id -> absolute path of a locally watched root
        self.passes = 0
        self.last = {}           # last results, for status.json
        self.archive_done = False
        self.archive_next = 0.0
        self.last_prune = 0.0
        self.last_reconcile = 0.0
        self.unreachable = False  # set by the first unreachable result of a pass
        self.started = rt.iso(rt.now_ts())

    # --- logging / status -------------------------------------------------
    def log(self, msg):
        path = os.path.join(self.env.mirror_loop_dir(), "log")
        try:
            if os.path.getsize(path) > LOG_CAP_BYTES:
                os.replace(path, path + ".1")
        except OSError:
            pass
        with contextlib.suppress(OSError):
            fd = os.open(path, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
            try:
                os.write(fd, ("%s %s\n" % (rt.iso(rt.now_ts()), msg)).encode("utf-8", "replace"))
            finally:
                os.close(fd)

    def write_status(self, watch):
        with contextlib.suppress(OSError):
            rt.write_private_json(os.path.join(self.env.mirror_loop_dir(), "status.json"), {
                "pid": os.getpid(), "host": self.host, "started_at": self.started,
                "updated_at": rt.iso(rt.now_ts()), "passes": self.passes,
                "watch": {"mode": "watchman" if watch is not None else "periodic",
                          "roots": len(watch.procs) if watch is not None else 0,
                          "events": watch.events if watch is not None else 0,
                          "failures": watch.failures if watch is not None else 0},
                "archive_done": self.archive_done, "last": self.last})

    # --- reconcile ----------------------------------------------------------
    def reconcile(self):
        try:
            res = ms.reconcile(self.env, self.authority)
        except Exception as e:  # noqa: BLE001 -- the loop must outlive one bad directory
            self.log("reconcile failed: %s" % e)
            return {"error": str(e)}
        self.last_reconcile = time.monotonic()
        return res

    # --- conversations ------------------------------------------------------
    def conv_pass(self, threads):
        """-> {thread_id: result} for threads this host controls, plus
        "pull:<thread_id>" entries."""
        out = {}
        now = rt.now_ts()
        for t in threads:
            tid = t["thread_id"]
            if mc.eligibility(self.env, t, now) is None:
                continue
            if t.get("controller") == self.host:
                out[tid] = self._conv_one(t)
            elif not self.authority:
                res = self._pull(t, "conversation", tid, "conversation")
                if res is not None:
                    out["pull:" + tid] = res
        return out

    def _conv_one(self, t):
        tid = t["thread_id"]
        if self.unreachable and not self.authority:
            return "skipped: authority unreachable"
        binding, path = mc.pick_binding(self.env, t)
        if binding is None:
            return "no_transcript"
        try:
            st = os.stat(path)
        except OSError:
            return "no_transcript"
        sig = (st.st_size, st.st_mtime_ns)
        epoch = t.get("control_epoch")
        seen = self.conv_seen.get(tid)
        mono = time.monotonic()
        if seen is not None and seen[0] == epoch and seen[1] == sig and mono - seen[2] < self.cfg.force_conv:
            return "idle"
        thread = t
        if not self.authority:
            view, why = fetch_conversation_view(self.env, tid)
            if view is None:
                if why == "unreachable":
                    self.unreachable = True
                return why
            thread = view
        try:
            res, detail = mc.snapshot_conversation(self.env, thread)
        except Exception as e:  # noqa: BLE001
            self.log("conversation %s: %s" % (tid, e))
            return "error"
        if res == "unreachable":
            self.unreachable = True
        if res in ("promoted", "unchanged"):
            self.conv_seen[tid] = (epoch, sig, mono)
        else:
            self.conv_seen.pop(tid, None)
        return res

    # --- sources ------------------------------------------------------------
    def src_pass(self, threads, only=None):
        """One capture per root (the thread holding the worktree lock), then
        pulls for roots held elsewhere. `only` limits captures to those
        root ids (an early, Watchman-triggered pass) and skips pulls."""
        out = {}
        now = rt.now_ts()
        by_root = {}
        for t in threads:
            rid = t.get("root_id")
            if not rid or not t.get("root") or mc.eligibility(self.env, t, now) is None:
                continue
            by_root.setdefault(rid, []).append(t)
        elig_cache = {}
        self.root_abs = {}
        for rid in sorted(by_root):
            rows = sorted(by_root[rid], key=lambda r: r.get("last_activity_at") or "", reverse=True)
            rows.sort(key=lambda r: r.get("status") != "working")
            root = rows[0]["root"]
            local = [r for r in rows if r.get("controller") == self.host]
            if local:
                if root not in elig_cache:
                    try:
                        elig_cache[root] = bool(mr.eligibility(self.env, root).get("status_only"))
                    except Exception:  # noqa: BLE001
                        elig_cache[root] = False
                if elig_cache[root]:
                    out[rid] = "status_only"
                    continue
                self.root_abs[rid] = os.path.join(os.path.realpath(self.env.home), root)
            if only is not None and rid not in only:
                continue
            done = False
            if local:
                res = self._capture_root(rid, local)
                if res is not None:
                    out[rid] = res
                    done = True
            if not done and not self.authority and only is None:
                foreign = [r for r in rows if r.get("controller") != self.host]
                if foreign:
                    res = self._pull(foreign[0], "root", rid, "source")
                    if res is not None:
                        out["pull:" + rid] = res
        return out

    def _capture_root(self, rid, local):
        """Capture through the local thread that holds the worktree lock.
        -> the result string, or None when no local thread holds it."""
        if self.unreachable and not self.authority:
            return "skipped: authority unreachable"
        ordered = sorted(local, key=lambda r: r["thread_id"] != self.lock_holder.get(rid))
        for t in ordered:
            tid = t["thread_id"]
            facts = None
            thread = t
            if not self.authority:
                facts, why = fetch_source_facts(self.env, tid)
                if facts is None:
                    if why == "unreachable":
                        self.unreachable = True
                    return why
                thread = facts.get("thread") or {}
                if thread.get("controller") != self.host:
                    return "not_controller"
            if thread.get("worktree_lock") != rid:
                continue
            self.lock_holder[rid] = tid
            self.last_src[rid] = time.monotonic()
            try:
                status, detail = msrc.capture_source(self.env, thread, facts=facts)
            except Exception as e:  # noqa: BLE001
                self.log("source %s: %s" % (rid, e))
                return "error"
            if status == "unreachable":
                self.unreachable = True
            return status
        return None

    # --- pulls (non-authority) ---------------------------------------------
    def _pull(self, t, kind, key, field):
        """Pull the authority's current generation of `kind` when the row says
        it is newer than ours. -> a result string, or None for nothing to do."""
        if self.unreachable:
            return "skipped: authority unreachable"
        g = (t.get("generations") or {}).get(field)
        if not isinstance(g, dict) or not g.get("generation_id"):
            return None
        gid = g["generation_id"]
        mine = ms.read_current(self.env, kind, key)
        mine_gid = mine["generation_id"] if mine else None
        if mine_gid is not None and mine_gid > gid:
            return None
        try:
            if mine_gid == gid:
                if self.host in (g.get("complete_hosts") or []):
                    return None
                rc, _o, _e = rt.capture_remote(self.env, [
                    "mark-complete", "--kind", kind, "--key", key, "--gid", gid, "--host", self.host])
                if rc is None or rc == 255:
                    self.unreachable = True
                return "marked" if rc == 0 else "mark-complete pending"
            res, detail = mt.pull_generation(self.env, kind, key, have=mine_gid)
        except Exception as e:  # noqa: BLE001
            self.log("pull %s %s: %s" % (kind, key, e))
            return "error"
        if res == "unreachable":
            self.unreachable = True
        return res

    # --- archive ------------------------------------------------------------
    def archive_chunk(self, budget=None):
        if self.archive_done:
            return None
        try:
            res = mc.archive_seed(self.env, max_seconds=self.cfg.archive_budget if budget is None else budget)
        except Exception as e:  # noqa: BLE001
            self.log("archive: %s" % e)
            self.archive_next = time.monotonic() + self.cfg.archive_retry
            return {"result": "error"}
        r = res.get("result")
        if r == "complete":
            self.archive_done = True
        elif r == "partial" and not res.get("failed"):
            self.archive_next = time.monotonic()
        else:
            self.archive_next = time.monotonic() + self.cfg.archive_retry
        return res

    # --- one full pass -------------------------------------------------------
    def full_pass(self, kinds=("conv", "src"), only=None):
        self.unreachable = False
        summary = {}
        threads, source = load_threads(self.env, self.cfg)
        if threads is None:
            summary["skipped"] = "no thread data"
        else:
            summary["threads_from"] = source
            if "conv" in kinds:
                summary["conversations"] = self.conv_pass(threads)
            if "src" in kinds:
                summary["sources"] = self.src_pass(threads, only)
        self.passes += 1
        self.last = summary
        return summary, threads

    def maybe_prune(self, threads, force=False):
        now = time.monotonic()
        if threads is None:
            return None
        if not force and now - self.last_prune < self.cfg.prune_every:
            return None
        self.last_prune = now
        try:
            return prune_mirrors(self.env, rt.now_ts(), threads=threads)
        except Exception as e:  # noqa: BLE001
            self.log("prune: %s" % e)
            return None


# ---------------------------------------------------------------------------
# the process
# ---------------------------------------------------------------------------


def _pid_alive(pid):
    if not isinstance(pid, int) or pid <= 0:
        return False
    try:
        os.kill(pid, 0)
    except OSError as e:
        return e.errno == errno.EPERM
    return True


def _read_int(path):
    try:
        with open(path) as f:
            return int(f.read().strip())
    except (OSError, ValueError):
        return None


def _try_lock(path):
    fd = os.open(path, os.O_RDWR | os.O_CREAT, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        os.close(fd)
        return None
    return fd


def _acquire(env, tmux_pid):
    """The single-instance flock. A second instance exits 0, except when the
    holder belongs to a tmux server that is gone and this one belongs to a
    different server: then wait for it to exit."""
    lock = os.path.join(env.mirror_loop_dir(), "lock")
    fd = _try_lock(lock)
    if fd is not None:
        return fd
    held = _read_int(os.path.join(env.mirror_loop_dir(), "tmux-server-pid"))
    if tmux_pid is None or held is None or held == tmux_pid or _pid_alive(held):
        return None
    deadline = time.monotonic() + 5
    while time.monotonic() < deadline:
        time.sleep(0.2)
        fd = _try_lock(lock)
        if fd is not None:
            return fd
    return None


def parse_args(args):
    tmux_pid, once = None, False
    i = 0
    while i < len(args):
        if args[i] == "--tmux-server-pid" and i + 1 < len(args):
            try:
                tmux_pid = int(args[i + 1])
            except ValueError:
                return None
            if tmux_pid <= 0:
                return None
            i += 2
        elif args[i] == "--once":
            once = True
            i += 1
        else:
            return None
    return tmux_pid, once


def cmd_mirror_loop(env, args):
    p = parse_args(args)
    if p is None:
        return rt.usage_error(USAGE)
    tmux_pid, once = p
    if tmux_pid is not None and not _pid_alive(tmux_pid):
        return 0
    rt.private_dir(env.state)
    rt.private_dir(env.mirror_loop_dir())
    lock_fd = _acquire(env, tmux_pid)
    if lock_fd is None:
        return 0
    pid_path = os.path.join(env.mirror_loop_dir(), "pid")
    tpath = os.path.join(env.mirror_loop_dir(), "tmux-server-pid")
    try:
        if not once:
            with contextlib.suppress(OSError):
                os.setsid()  # detached from the launching terminal
        rt.write_atomic(pid_path, ("%d\n" % os.getpid()).encode("ascii"))
        if tmux_pid is not None:
            rt.write_atomic(tpath, ("%d\n" % tmux_pid).encode("ascii"))
        else:
            with contextlib.suppress(OSError):
                os.unlink(tpath)
        cfg = Settings(env)
        loop = Loop(env, cfg)
        if once:
            return run_once(loop)
        return run_daemon(loop, tmux_pid)
    finally:
        if _read_int(pid_path) == os.getpid():
            with contextlib.suppress(OSError):
                os.unlink(pid_path)
        os.close(lock_fd)


def run_once(loop):
    summary = {"reconcile": loop.reconcile()}
    res, threads = loop.full_pass()
    summary.update(res)
    summary["archive"] = loop.archive_chunk()
    summary["prune"] = loop.maybe_prune(threads, force=True)
    loop.write_status(None)
    sys.stdout.write(rt.jdump(summary) + "\n")
    return 0


def run_daemon(loop, tmux_pid):
    env, cfg = loop.env, loop.cfg
    binary = watchman_binary()
    watch = Watchers(binary, cfg) if binary else None
    loop.reconcile()
    next_conv = next_src = time.monotonic()
    threads = None
    try:
        while True:
            if tmux_pid is not None and not _pid_alive(tmux_pid):
                return 0
            now = time.monotonic()
            due_early = {rid for rid, at in loop.early.items() if at <= now}
            do_conv, do_src = now >= next_conv, now >= next_src
            if do_conv or do_src or due_early:
                loop.unreachable = False
                threads, source = load_threads(env, cfg)
                summary = {"threads_from": source}
                if threads is None:
                    summary["skipped"] = "no thread data"
                else:
                    if do_conv:
                        summary["conversations"] = loop.conv_pass(threads)
                    if do_src:
                        summary["sources"] = loop.src_pass(threads)
                    elif due_early:
                        summary["early"] = loop.src_pass(threads, only=due_early)
                    if watch is not None:
                        watch.sync({p for p in loop.root_abs.values() if os.path.isdir(p)})
                for rid in due_early:
                    loop.early.pop(rid, None)
                loop.passes += 1
                loop.last = summary
                done = time.monotonic()
                if do_conv:
                    next_conv = done + cfg.conv
                if do_src:
                    next_src = done + cfg.source
                    for rid in list(loop.early):
                        loop.early.pop(rid, None)
                loop.maybe_prune(threads)
                loop.write_status(watch)
            now = time.monotonic()
            if not loop.archive_done and now >= loop.archive_next:
                slack = min(next_conv, next_src) - now
                loop.archive_chunk(max(0.2, min(cfg.archive_budget, slack)))
                loop.write_status(watch)
            if now - loop.last_reconcile >= cfg.reconcile_every:
                loop.reconcile()
            now = time.monotonic()
            deadlines = [next_conv, next_src, now + 1.0]
            deadlines += list(loop.early.values())
            if not loop.archive_done:
                deadlines.append(loop.archive_next)
            timeout = max(0.0, min(deadlines) - now)
            fds = watch.fds() if watch is not None else []
            if fds:
                try:
                    ready, _w, _x = select.select(fds, [], [], timeout)
                except (OSError, ValueError):
                    ready = []
                    time.sleep(min(timeout, 0.2))
                if ready:
                    settled = watch.read(set(ready))
                    for root in settled:
                        for rid, path in loop.root_abs.items():
                            if path == root:
                                at = max(time.monotonic(), loop.last_src.get(rid, 0.0) + cfg.watch_gap)
                                loop.early[rid] = min(at, loop.early.get(rid, at))
            else:
                time.sleep(min(timeout, 1.0))
    finally:
        if watch is not None:
            watch.close()


def kick(env, thread_ids, reason):
    """STUB from the scaffold (I34): ask this host's mirror loop for a pass
    over `thread_ids` (None or [] for every thread). Must never block, never
    spawn a process and never raise. The event-driven unit implements it."""
    return None


def cmd_mirror_kick(env, args):
    """STUB: `rw threads mirror-kick [--thread <id>]... [--reason <r>]`."""
    return 0


# ---------------------------------------------------------------------------
# retention (D1)
# ---------------------------------------------------------------------------


def _inode_key(st):
    return (st.st_dev, st.st_ino)


def _scan_files(path):
    """[(lstat result, full path)] of every non-directory under `path`
    (a file itself counts), not following symlinks."""
    out = []
    try:
        top = os.lstat(path)
    except OSError:
        return out
    if not os.path.isdir(path) or os.path.islink(path):
        return [(top, path)]
    for dirpath, _dirs, files in os.walk(path):
        for n in files:
            full = os.path.join(dirpath, n)
            with contextlib.suppress(OSError):
                out.append((os.lstat(full), full))
    return out


def disk_use(path):
    """Bytes of the distinct inodes under `path` (hard links counted once)."""
    seen, total = set(), 0
    for st, _p in _scan_files(path):
        k = _inode_key(st)
        if k not in seen:
            seen.add(k)
            total += st.st_size
    return total


def _freed_bytes(entries):
    """Bytes released by unlinking `entries` [(lstat, path)]: an inode counts
    only when every one of its links is among them."""
    links, sizes = {}, {}
    for st, _p in entries:
        k = _inode_key(st)
        links[k] = links.get(k, 0) + 1
        sizes[k] = (st.st_size, st.st_nlink)
    return sum(size for k, (size, nlink) in sizes.items() if links[k] >= nlink)


def retention_view(env, threads, now):
    """-> (threads_retained {tid: reason}, roots_retained {rid: reason},
    roots_pinned set). A thread is retained while working, within
    recent_days of last_activity_at, or pinned; a root while any associated
    thread is retained, pinned while any associated thread is pinned."""
    keep, roots, pinned_roots = {}, {}, set()
    for t in threads:
        why = None
        if t.get("pinned"):
            why = "pinned"
        elif t.get("status") == "working":
            why = "working"
        else:
            la = rt.parse_iso(t.get("last_activity_at"))
            if la is not None and now - la <= env.recent_days * 86400:
                why = "recent"
        if why:
            keep[t["thread_id"]] = why
        rid = t.get("root_id")
        if rid:
            if t.get("pinned"):
                pinned_roots.add(rid)
            if why and (rid not in roots or why == "pinned"):
                roots[rid] = why
    for rid in pinned_roots:
        roots[rid] = "pinned"
    return keep, roots, pinned_roots


def _gen_names(base):
    try:
        names = sorted(os.listdir(os.path.join(base, "generations")))
    except OSError:
        return []
    return [n for n in names if rt.GID_RE.match(n) and os.path.isdir(os.path.join(base, "generations", n))
            and not os.path.islink(os.path.join(base, "generations", n))]


def _keep_set(env, kind, key, names, idx, retained):
    """Generations that must stay. -> (set, problem or None).

    Always the current one (the only complete resumable generation of this
    host) and the index's current. A retained conversation or root also
    keeps the newest superseded generation, so a pull or materialization
    that read the previous pointer finishes; older superseded generations
    go, which bounds a hot thread's disk use. A base generation is not a
    dependency: every generation's tree.json is complete, its content
    objects stay in object-store/files while a kept tree lists them, and its
    commits stay reachable from its own refs/gen/<gid> in a store with
    gc.auto=0."""
    keep = set()
    cur = ms.read_current(env, kind, key)
    if cur is None:
        return keep, "no complete current generation"
    keep.add(cur["generation_id"])
    if idx is not None and idx.get("current"):
        keep.add(idx["current"])
    if retained:
        older = [n for n in names if n not in keep and n < max(keep)]
        if older:
            keep.add(older[-1])
    return keep, None


def _tree_files(gdir):
    """Every tree.json of a generation: the superproject's and each
    submodule unit's (submodules/<path>/.git/tree.json, recursively)."""
    out = []
    for dirpath, dirnames, filenames in os.walk(gdir):
        dirnames[:] = sorted(d for d in dirnames if not (dirpath == gdir and d in ("objects", "git")))
        if "tree.json" in filenames:
            out.append(os.path.join(dirpath, "tree.json"))
    return out


def _referenced_objects(base, keep):
    """sha256 names kept generations need from object-store/files: the
    entries of every tree.json they hold (submodule units included) and
    their own objects/. None when a tree is unreadable."""
    refs = set()
    for gid in keep:
        gdir = os.path.join(base, "generations", gid)
        for tpath in _tree_files(gdir):
            tree = rt.read_json(tpath)
            if not (isinstance(tree, dict) and isinstance(tree.get("entries"), list)):
                return None
            for e in tree["entries"]:
                if isinstance(e, dict) and e.get("type") == "file" and isinstance(e.get("sha256"), str):
                    refs.add(e["sha256"])
        with contextlib.suppress(OSError):
            refs.update(n for n in os.listdir(os.path.join(gdir, "objects")) if HEX64_RE.match(n))
    return refs


def _delete_gen_refs(store_git, gids):
    """Remove refs/gen/<gid>/... of removed generations from the bare store."""
    n = 0
    if not gids or not os.path.isdir(os.path.join(store_git, "objects")):
        return n
    env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
    env.update(GIT_CONFIG_GLOBAL="/dev/null", GIT_CONFIG_NOSYSTEM="1", GIT_OPTIONAL_LOCKS="0")
    for gid in gids:
        try:
            p = subprocess.run(["git", "--git-dir", store_git, "for-each-ref", "--format=%(refname)",
                                "refs/gen/%s/" % gid], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, env=env)
            refs = [r for r in p.stdout.decode("utf-8", "surrogateescape").splitlines() if r]
            if not refs:
                continue
            subprocess.run(["git", "--git-dir", store_git, "update-ref", "--stdin"],
                           input="".join("delete %s\n" % r for r in refs).encode("utf-8", "surrogateescape"),
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env=env, check=True)
            n += len(refs)
        except (OSError, subprocess.CalledProcessError):
            continue
    return n


def _prune_one(env, kind, key, grace, dry, retained=False):
    """Prune one conversation or root (thinning only, when retained).
    -> {"removed": [paths], "bytes_freed": n, "refs": n, "note": ...}."""
    base = ms.base_dir(env, kind, key)
    names = _gen_names(base)
    res = {"kind": kind, "key": key, "removed": [], "bytes_freed": 0, "refs": 0, "note": None}
    st = rt.Store(env) if env.is_authority() else None
    lock = st.lock() if st is not None else _null_ctx()
    with lock:
        idx = ms.load_index(env, kind, key) if st is not None else None
        keep, problem = _keep_set(env, kind, key, names, idx, retained)
        if problem:
            res["note"] = problem
            return res
        doomed = [n for n in names if n not in keep]
        entries, removed = [], []
        gens = os.path.join(base, "generations")
        for gid in doomed:
            entries += _scan_files(os.path.join(gens, gid))
            removed.append(os.path.join(gens, gid))
        obj_files = []
        if kind == "root":
            refs = _referenced_objects(base, keep)
            files_dir = os.path.join(env.mirror_root_object_store(key), "files")
            if refs is None:
                res["note"] = "unreadable tree.json in a kept generation: objects kept"
            else:
                wall = time.time()
                try:
                    listing = sorted(os.listdir(files_dir))
                except OSError:
                    listing = []
                for n in listing:
                    full = os.path.join(files_dir, n)
                    if not HEX64_RE.match(n) or n in refs or os.path.islink(full):
                        continue
                    try:
                        s = os.lstat(full)
                    except OSError:
                        continue
                    if wall - s.st_ctime < grace:  # a promotion may be about to reference it
                        continue
                    obj_files.append((s, full))
                    removed.append(full)
        entries += obj_files
        res["bytes_freed"] = _freed_bytes(entries)
        res["removed"] = sorted(removed)
        if dry:
            return res
        for gid in doomed:
            shutil.rmtree(os.path.join(gens, gid), ignore_errors=True)
        for _s, full in obj_files:
            with contextlib.suppress(OSError):
                os.unlink(full)
        if kind == "root" and doomed:
            res["refs"] = _delete_gen_refs(os.path.join(env.mirror_root_object_store(key), "git"), doomed)
        if st is not None and doomed:
            idx = ms.load_index(env, kind, key)
            for gid in doomed:
                idx["generations"].pop(gid, None)
            ms.save_index(env, kind, key, idx)
    return res


@contextlib.contextmanager
def _null_ctx():
    yield


def prune_mirrors(env, now=None, threads=None, dry=False):
    """Remove only what retention allows (D1, plan "Eligibility, cap, notices,
    and retention"). A thread is retained while working, within recent_days of
    last_activity_at, or pinned; a root while any associated thread is
    retained. For a conversation or root outside retention every non-current
    generation goes; a retained one keeps its current generation and the one
    before it (see _keep_set); unreferenced
    content objects in object-store/files that no kept generation references
    (younger than RW_THREADS_MIRROR_PRUNE_GRACE_SECONDS, default 600, are
    left: a promotion may be about to reference them). The current
    generation, the bare git object store (only refs/gen/<gid> of removed
    generations are deleted), rejected/, conversation-archive/, provider
    stores, live workspaces and everything outside mirrors/ are never
    touched. On the authority the mirror-index loses the removed entries
    under the authority lock. Needs thread data (the authority's store, the
    feed or one relayed list); without it nothing is pruned.

    -> {"now", "skipped" or ..., "removed": [paths], "bytes_freed",
    "bytes_before", "bytes_after", "refs_removed", "kept": {...}}"""
    now = rt.now_ts() if now is None else now
    out = {"now": now, "host": env.host(), "dry_run": bool(dry), "removed": [], "bytes_freed": 0,
           "refs_removed": 0, "notes": {}}
    if threads is None:
        threads, _src = load_threads(env, Settings(env))
    if threads is None:
        out["skipped"] = "no thread data"
        return out
    keep_threads, keep_roots, pinned_roots = retention_view(env, threads, now)
    out["kept"] = {"threads": dict(sorted(keep_threads.items())), "roots": dict(sorted(keep_roots.items())),
                   "pinned_roots": sorted(pinned_roots)}
    try:
        grace = float(os.environ.get("RW_THREADS_MIRROR_PRUNE_GRACE_SECONDS", "600"))
    except ValueError:
        grace = 600.0
    mirrors = env.p("mirrors")
    out["bytes_before"] = disk_use(mirrors)
    for kind, sub, retained in (("conversation", "conversations", keep_threads), ("root", "roots", keep_roots)):
        top = env.p("mirrors", sub)
        try:
            keys = sorted(os.listdir(top))
        except OSError:
            continue
        for key in keys:
            if not os.path.isdir(os.path.join(top, key)) or os.path.islink(os.path.join(top, key)):
                continue
            try:
                r = _prune_one(env, kind, key, grace, dry, retained=key in retained)
            except (OSError, ValueError) as e:
                out["notes"]["%s/%s" % (sub, key)] = str(e)
                continue
            out["removed"] += r["removed"]
            out["bytes_freed"] += r["bytes_freed"]
            out["refs_removed"] += r["refs"]
            if r["note"]:
                out["notes"]["%s/%s" % (sub, key)] = r["note"]
    out["removed"].sort()
    out["bytes_after"] = disk_use(mirrors)
    return out


def cmd_prune_mirrors(env, args):
    now, as_json = None, False
    i = 0
    while i < len(args):
        if args[i] == "--json":
            as_json = True
            i += 1
        elif args[i] == "--now" and i + 1 < len(args):
            try:
                now = float(args[i + 1])
            except ValueError:
                return rt.usage_error(PRUNE_USAGE)
            i += 2
        else:
            return rt.usage_error(PRUNE_USAGE)
    res = prune_mirrors(env, now)
    if as_json:
        sys.stdout.write(rt.jdump(res) + "\n")
    else:
        if res.get("skipped"):
            sys.stdout.write("skipped: %s\n" % res["skipped"])
        for p in res["removed"]:
            sys.stdout.write("removed %s\n" % p)
        sys.stdout.write("freed %d bytes (mirrors %d -> %d bytes)\n" % (
            res["bytes_freed"], res.get("bytes_before", 0), res.get("bytes_after", 0)))
    return rt.EX_UNREACHABLE if res.get("skipped") and not env.is_authority() else 0
