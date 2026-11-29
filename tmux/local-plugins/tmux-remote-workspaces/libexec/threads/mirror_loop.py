"""mirror_loop -- the per-host mirror scheduler and retention (P2, W6; event
driven since 2026-11-28).

Plan: docs/tasks/remote-thread-mirroring-p2-plan.md, "Scheduling and client
protocol", "Eligibility, cap, notices, and retention", work unit W6; the
trigger set is Kalem's 2026-11-28 decision in
docs/tasks/remote-thread-mirroring.md.

`rw threads mirror-loop [--tmux-server-pid <pid>] [--once]` is the one
long-lived process per host state namespace (shadow mode only, any host,
including the authority). It never blocks provider hooks or status ingest: it
is a separate process that only calls the generation code of W3 (sources) and
W5 (conversations) and the transport of W1 (push to / pull from the
authority).

Nothing runs on a timer except one slow safety pass. A thread mirrors when

  status     a committed status event (a turn ended or started) calls
             `kick(env, thread_ids, "status")` from `process-spool`: that
             thread's conversation and its root are mirrored (only those this
             host controls)
  feed       the laptop client accepted a new control revision (or a new
             connection): pull what the authority holds that this host does
             not (non-authority hosts only)
  sleep      the laptop is going to sleep (best effort, see PowerListener):
             one pass over every locally controlled thread, at once
  wake       the laptop woke (the same listener, or wall-clock time jumping
             ahead of monotonic time): reconcile, then a full pass with pulls
  handoff    `rw handoff` stopped the local agents (rw-handoff.sh calls
             `mirror-kick --reason handoff`); P3's `take` must do the same
  safety     a full pass every safety_pass_seconds (default 120), and one when
             the loop starts. This is what covers a change made outside any
             turn.
  retry      after a pass found the authority unreachable: 15, 30, 60 s, then
             every 60 s (a reconnect's feed kick retries at once)

`kick` writes one small request file into mirror-loop/kicks/ and writes one
byte to every FIFO in mirror-loop/waiters/ (the loop holds one); it never
raises, spawns or waits. The loop blocks in select(2) on that FIFO and on the
power listener's stdout, with a timeout equal to the next real deadline
(safety pass, archive chunk, reconcile, retry, listener restart). After a
wake-up it waits until the oldest request is RW_THREADS_MIRROR_COALESCE_SECONDS
(1 s) old, so the Stop hook's transcript write settles and back-to-back
events merge, then runs ONE pass over the union. Requests left by an earlier
run are consumed at start.

Pass shapes: a status/handoff/sleep kick is a local pass (conversation and
source capture of the named threads, or of every local thread); a feed kick is
a pull pass; wake and safety are full passes (local and pulls); a conversation
whose transcript did not change since its last snapshot costs one stat(2).

Failure handling: an unreachable authority, a retry or a rejected promotion
only schedules the next attempt; nothing is deleted and previous current
pointers never move. A pass never raises.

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
KICK_USAGE = "mirror-kick [--thread <id>]... [--reason <reason>]"
PRUNE_USAGE = "prune-mirrors [--now <epoch>] [--json]"

HEX64_RE = re.compile(r"^[0-9a-f]{64}$")
REASON_RE = re.compile(r"^[a-z][a-z0-9_-]{0,23}$")
LOG_CAP_BYTES = 256 * 1024
KICK_CAP = 256          # request files kept; more fall back to one "overflow" full pass
KICK_MAX_THREADS = 32   # thread ids in one request; more mean "every thread"
KICK_TMP_GRACE = 60.0   # a leftover .tmp request older than this is removed
DEFAULT_COALESCE_SECONDS = 1.0
DEFAULT_CLOCK_JUMP_SECONDS = 30.0
DEFAULT_RETRY_SECONDS = 15.0
DEFAULT_POWER_RETRY_SECONDS = 60.0
DEFAULT_WAKE_DEDUP_SECONDS = 10.0
RETRY_CAP_SECONDS = 60.0

# What each trigger asks for. Unknown reasons (a manual `mirror-kick`) are
# local passes.
KICK_KINDS = {
    "status": "local", "handoff": "local", "sleep": "local",
    "feed": "pull",
    "start": "full", "safety": "full", "retry": "full",
    "wake": "wake",
}
TRIGGER_KEYS = ("status", "feed", "sleep", "wake", "handoff", "safety", "retry", "start")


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
        self.safety = _fenv("RW_THREADS_MIRROR_SAFETY_SECONDS", float(env.safety_pass_seconds))
        self.coalesce = _fenv("RW_THREADS_MIRROR_COALESCE_SECONDS", DEFAULT_COALESCE_SECONDS, minimum=-1.0)
        self.clock_jump = _fenv("RW_THREADS_MIRROR_CLOCK_JUMP_SECONDS", DEFAULT_CLOCK_JUMP_SECONDS)
        self.wake_dedup = _fenv("RW_THREADS_MIRROR_WAKE_DEDUP_SECONDS", DEFAULT_WAKE_DEDUP_SECONDS, minimum=-1.0)
        self.retry = _fenv("RW_THREADS_MIRROR_RETRY_SECONDS", DEFAULT_RETRY_SECONDS)
        self.power_retry = _fenv("RW_THREADS_MIRROR_POWER_RETRY_SECONDS", DEFAULT_POWER_RETRY_SECONDS)
        self.archive_budget = _fenv("RW_THREADS_MIRROR_ARCHIVE_BUDGET_SECONDS", 1.0)
        self.archive_retry = _fenv("RW_THREADS_MIRROR_ARCHIVE_RETRY_SECONDS", 60.0)
        self.prune_every = _fenv("RW_THREADS_MIRROR_PRUNE_SECONDS", 300.0)
        self.reconcile_every = _fenv("RW_THREADS_MIRROR_RECONCILE_SECONDS", 300.0)
        self.force_conv = _fenv("RW_THREADS_MIRROR_FORCE_SECONDS", 300.0)
        hb = float(env.client_heartbeat_seconds)
        self.feed_stale = _fenv("RW_THREADS_MIRROR_FEED_STALE_SECONDS", max(3.0 * hb, 120.0))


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
# kicks: ask the loop for a pass (no process, no blocking)
# ---------------------------------------------------------------------------


def kicks_dir(env):
    return os.path.join(env.mirror_loop_dir(), "kicks")


def waiters_dir(env):
    return os.path.join(env.mirror_loop_dir(), "waiters")


def _valid_tid(value):
    try:
        rt._safe_thread_id(value)
    except (ValueError, TypeError, AttributeError):
        return False
    return True


def kick(env, thread_ids, reason):
    """Ask this host's mirror loop for a pass over `thread_ids` (None or []
    for every thread controlled here). Writes one request file atomically
    into mirror-loop/kicks/, then one byte to every waiter FIFO of the loop.
    Never raises, never spawns a process, never waits; creates only the kicks
    directory (and the state parents it needs). Shadow mode only. With no loop
    running the request waits for the next one to start (it consumes leftovers).
    A directory at KICK_CAP requests collapses into one `overflow` request for
    a full pass."""
    try:
        if getattr(env, "mode", None) != "shadow":
            return None
        if not isinstance(reason, str) or not REASON_RE.match(reason):
            reason = "manual"
        ids = []
        for t in thread_ids or []:
            if _valid_tid(t) and t not in ids:
                ids.append(t)
        if thread_ids and not ids:
            ids = None  # nothing usable was named: mirror everything
        if ids is not None and len(ids) > KICK_MAX_THREADS:
            ids = None
        directory = kicks_dir(env)
        rt.private_dir(directory)
        count = sum(1 for n in os.listdir(directory) if n.endswith(".kick"))
        now_ns = time.time_ns()
        if count >= KICK_CAP:
            path = os.path.join(directory, "overflow-all.kick")
            body = {"reason": "safety", "threads": None, "at_ns": now_ns}
        else:
            who = "all" if not ids else (ids[0] if len(ids) == 1 else "multi")
            path = os.path.join(directory, "%020d-%s-%s.kick" % (now_ns, reason, who))
            body = {"reason": reason, "threads": ids or None, "at_ns": now_ns}
        rt.write_atomic(path, (json.dumps(body, sort_keys=True) + "\n").encode("ascii"))
        rt.notify_waiters(None, waiters_dir(env))
    except Exception:  # noqa: BLE001 -- a kick must never disturb its caller
        return None
    return None


def cmd_mirror_kick(env, args):
    """`rw threads mirror-kick [--thread <id>]... [--reason <r>]`: kick and
    exit 0 (the loop does the work; with none running the request waits)."""
    ids, reason = [], "manual"
    i = 0
    while i < len(args):
        if args[i] == "--thread" and i + 1 < len(args):
            if not _valid_tid(args[i + 1]):
                return rt.usage_error(KICK_USAGE)
            ids.append(args[i + 1])
            i += 2
        elif args[i] == "--reason" and i + 1 < len(args):
            if not REASON_RE.match(args[i + 1]):
                return rt.usage_error(KICK_USAGE)
            reason = args[i + 1]
            i += 2
        else:
            return rt.usage_error(KICK_USAGE)
    kick(env, ids, reason)
    return 0


def _kick_ns(name):
    head = name.split("-", 1)[0]
    return int(head) if head.isdigit() else None


# ---------------------------------------------------------------------------
# the power listener (laptop sleep and wake, best effort)
# ---------------------------------------------------------------------------


class PowerListener:
    """One child process that prints `sleep` and `wake` lines (and a `tick`
    every so often, so it notices a closed pipe and exits). The default is
    power-events.js (JXA, NSWorkspace sleep/wake notifications, which need no
    acknowledgement and so cannot delay sleep), started on a non-authority
    darwin host. RW_THREADS_POWER_EVENTS_CMD replaces it (a command line run
    with `sh -c`) or, as `none`, turns it off. A listener that exits is
    restarted after RW_THREADS_MIRROR_POWER_RETRY_SECONDS. The loop never
    depends on it: the safety pass and the wall-clock jump check cover its
    absence."""

    def __init__(self, env, cfg):
        self.cfg = cfg
        self.argv = self.command(env)
        self.proc = None
        self.fd = None
        self.buf = b""
        self.retry_at = 0.0
        self.state = "disabled" if self.argv is None else "stopped"
        self.counts = {"sleep": 0, "wake": 0, "tick": 0, "starts": 0}
        self.last = None
        self.last_at = None

    @staticmethod
    def command(env):
        v = os.environ.get("RW_THREADS_POWER_EVENTS_CMD")
        if v is not None:
            return None if v.strip() in ("", "none", "off") else ["/bin/sh", "-c", v]
        if env.is_authority() or sys.platform != "darwin":
            return None
        osa = "/usr/bin/osascript"
        script = os.path.join(os.path.dirname(os.path.realpath(__file__)), "power-events.js")
        if not (os.access(osa, os.X_OK) and os.path.isfile(script)):
            return None
        return [osa, "-l", "JavaScript", script]

    def due(self, now):
        return self.argv is not None and self.proc is None and now >= self.retry_at

    def start(self, now):
        if not self.due(now):
            return
        try:
            self.proc = subprocess.Popen(
                self.argv, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                close_fds=True, start_new_session=True)
            self.fd = self.proc.stdout.fileno()
            os.set_blocking(self.fd, False)
            self.buf = b""
            self.state = "running"
            self.counts["starts"] += 1
        except (OSError, ValueError):
            self.proc = None
            self.fd = None
            self.state = "failed"
            self.retry_at = now + self.cfg.power_retry

    def _closed(self, now):
        proc = self.proc
        self.proc = None
        self.fd = None
        self.state = "exited"
        self.retry_at = now + self.cfg.power_retry
        if proc is not None:
            with contextlib.suppress(OSError):
                proc.stdout.close()
            with contextlib.suppress(OSError, subprocess.TimeoutExpired):
                proc.wait(timeout=1)

    def read(self, now):
        """Consume what is readable. -> ["sleep" | "wake", ...] in order."""
        events = []
        if self.fd is None:
            return events
        try:
            chunk = os.read(self.fd, 4096)
        except (BlockingIOError, InterruptedError):
            return events
        except OSError:
            chunk = b""
        if not chunk:
            self._closed(now)
            return events
        self.buf += chunk
        while b"\n" in self.buf:
            line, self.buf = self.buf.split(b"\n", 1)
            word = line.decode("utf-8", "replace").strip().lower()
            if word in ("sleep", "wake"):
                events.append(word)
                self.counts[word] += 1
                self.last = word
                self.last_at = rt.iso(rt.now_ts())
            elif word == "tick":
                self.counts["tick"] += 1
        if len(self.buf) > 65536:
            self.buf = b""
        return events

    def stop(self):
        proc, self.proc, self.fd = self.proc, None, None
        if proc is None:
            return
        with contextlib.suppress(OSError):
            os.killpg(proc.pid, signal.SIGTERM)
        try:
            proc.wait(timeout=2)
        except subprocess.TimeoutExpired:
            with contextlib.suppress(OSError):
                os.killpg(proc.pid, signal.SIGKILL)
            with contextlib.suppress(OSError, subprocess.TimeoutExpired):
                proc.wait(timeout=2)
        with contextlib.suppress(OSError):
            proc.stdout.close()

    def signature(self):
        return (self.state, self.counts["starts"])

    def status(self):
        return {"state": self.state, "pid": self.proc.pid if self.proc is not None else None,
                "sleeps": self.counts["sleep"], "wakes": self.counts["wake"], "ticks": self.counts["tick"],
                "starts": self.counts["starts"], "last_event": self.last, "last_event_at": self.last_at}


# ---------------------------------------------------------------------------
# what one pass covers
# ---------------------------------------------------------------------------


class Plan:
    """The union of the triggers collected for one pass."""

    def __init__(self):
        self.local_all = False   # every locally controlled thread
        self.threads = set()     # only these (ignored when local_all)
        self.pull = False        # pulls from the authority (non-authority host)
        self.reconcile = False
        self.reasons = set()

    def add(self, reason, threads=None):
        self.reasons.add(reason)
        kind = KICK_KINDS.get(reason, "local")
        if kind in ("local", "full", "wake"):
            if kind == "local" and threads:
                self.threads.update(threads)
            else:
                self.local_all = True
        if kind in ("pull", "full", "wake"):
            self.pull = True
        if kind == "wake":
            self.reconcile = True

    def empty(self):
        return not (self.local_all or self.threads or self.pull or self.reconcile)

    def full(self):
        return self.local_all and self.pull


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
        self.passes = 0
        self.last = {}           # last results, for status.json
        self.last_pass = None    # {"reasons", "seconds", "at"}
        self.archive_done = False
        self.archive_next = 0.0
        self.last_prune = 0.0
        self.last_reconcile = 0.0
        self.unreachable = False  # set by the first unreachable result of a pass
        self.started = rt.iso(rt.now_ts())
        self.triggers = {k: 0 for k in TRIGGER_KEYS}
        self.last_trigger = None
        self.power = None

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

    def count(self, reasons):
        now = rt.iso(rt.now_ts())
        for r in sorted(reasons):
            key = r if r in self.triggers else "other"
            self.triggers[key] = self.triggers.get(key, 0) + 1
            self.last_trigger = {"reason": r, "at": now}

    def write_status(self):
        with contextlib.suppress(OSError):
            rt.write_private_json(os.path.join(self.env.mirror_loop_dir(), "status.json"), {
                "pid": os.getpid(), "host": self.host, "started_at": self.started,
                "updated_at": rt.iso(rt.now_ts()), "passes": self.passes,
                "triggers": self.triggers, "last_trigger": self.last_trigger,
                "power": self.power.status() if self.power is not None else {"state": "disabled"},
                "last_pass": self.last_pass,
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
    def conv_pass(self, threads, local=True, pull=True, only=None):
        """-> {thread_id: result} for threads this host controls (all of them,
        or only `only`), plus "pull:<thread_id>" entries."""
        out = {}
        now = rt.now_ts()
        for t in threads:
            tid = t["thread_id"]
            if mc.eligibility(self.env, t, now) is None:
                continue
            if t.get("controller") == self.host:
                if local and (only is None or tid in only):
                    out[tid] = self._conv_one(t)
            elif pull and not self.authority:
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
    def src_pass(self, threads, local=True, pull=True, only_roots=None):
        """One capture per root (the thread holding the worktree lock), then
        pulls for roots held elsewhere. `only_roots` limits captures to those
        root ids (a status kick). With local=False (a feed kick) a root this
        host captures last time is not pulled."""
        out = {}
        now = rt.now_ts()
        by_root = {}
        for t in threads:
            rid = t.get("root_id")
            if not rid or not t.get("root") or mc.eligibility(self.env, t, now) is None:
                continue
            by_root.setdefault(rid, []).append(t)
        elig_cache = {}
        for rid in sorted(by_root):
            rows = sorted(by_root[rid], key=lambda r: r.get("last_activity_at") or "", reverse=True)
            rows.sort(key=lambda r: r.get("status") != "working")
            root = rows[0]["root"]
            mine = [r for r in rows if r.get("controller") == self.host]
            if mine:
                if root not in elig_cache:
                    try:
                        elig_cache[root] = bool(mr.eligibility(self.env, root).get("status_only"))
                    except Exception:  # noqa: BLE001
                        elig_cache[root] = False
                if elig_cache[root]:
                    out[rid] = "status_only"
                    continue
            if only_roots is not None and rid not in only_roots:
                continue
            done = False
            if mine and local:
                res = self._capture_root(rid, mine)
                if res is not None:
                    out[rid] = res
                    done = True
            held_here = bool(mine) and self.lock_holder.get(rid) in {r["thread_id"] for r in mine}
            if not done and pull and not self.authority and not (not local and held_here):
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

    # --- one pass over a plan -------------------------------------------------
    def run_plan(self, plan):
        """-> (summary, threads). Counts the plan's triggers."""
        started = time.monotonic()
        if plan.reconcile:
            self.reconcile()
        self.unreachable = False
        summary = {"reasons": sorted(plan.reasons)}
        threads, source = load_threads(self.env, self.cfg)
        if threads is None:
            summary["skipped"] = "no thread data"
        else:
            summary["threads_from"] = source
            local = plan.local_all or bool(plan.threads)
            only = set(plan.threads) if (plan.threads and not plan.local_all) else None
            only_roots = None
            if only is not None:
                only_roots = {t["root_id"] for t in threads if t["thread_id"] in only and t.get("root_id")}
            if local or plan.pull:
                summary["conversations"] = self.conv_pass(threads, local, plan.pull, only)
                summary["sources"] = self.src_pass(threads, local, plan.pull, only_roots)
        self.passes += 1
        self.last = summary
        self.count(plan.reasons)
        self.last_pass = {"reasons": sorted(plan.reasons), "seconds": round(time.monotonic() - started, 3),
                          "at": rt.iso(rt.now_ts())}
        return summary, threads

    def full_pass(self):
        plan = Plan()
        plan.add("safety")
        return self.run_plan(plan)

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

    # --- kick requests ---------------------------------------------------------
    def take_kicks(self, wait=True):
        """Read and delete every request in mirror-loop/kicks/, after waiting
        until the oldest is `coalesce` seconds old (so the Stop hook's
        transcript write settles and back-to-back events merge).
        -> [(reason, thread_ids or None)]."""
        directory = kicks_dir(self.env)

        def names():
            try:
                return sorted(n for n in os.listdir(directory) if n.endswith(".kick"))
            except OSError:
                return []

        found = names()
        if found and wait and self.cfg.coalesce > 0:
            stamps = [s for s in (_kick_ns(n) for n in found) if s is not None]
            oldest = min(stamps) / 1e9 if stamps else time.time()
            delay = min(self.cfg.coalesce, oldest + self.cfg.coalesce - time.time())
            if delay > 0:
                time.sleep(delay)
            found = names()
        out = []
        for n in found:
            path = os.path.join(directory, n)
            try:
                with open(path, "rb") as f:
                    raw = f.read(65536)
                os.unlink(path)
            except OSError:
                continue
            try:
                body = json.loads(raw.decode("utf-8", "replace"))
            except ValueError:
                body = None
            if not isinstance(body, dict):
                out.append(("safety", None))  # unreadable request: be safe, mirror everything
                continue
            reason = body.get("reason") if isinstance(body.get("reason"), str) and REASON_RE.match(body["reason"]) else "manual"
            tids = body.get("threads")
            if isinstance(tids, list):
                tids = [t for t in tids if _valid_tid(t)] or None
            else:
                tids = None
            out.append((reason, tids))
        self._sweep_tmp(directory)
        return out

    @staticmethod
    def _sweep_tmp(directory):
        try:
            for n in os.listdir(directory):
                if n.startswith(".tmp-"):
                    p = os.path.join(directory, n)
                    if time.time() - os.stat(p).st_mtime > KICK_TMP_GRACE:
                        os.unlink(p)
        except OSError:
            pass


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


def _clock_skew():
    """Test seam: RW_THREADS_MIRROR_CLOCK_SKEW_FILE names a file holding
    seconds added to the wall clock the wake detector reads."""
    path = os.environ.get("RW_THREADS_MIRROR_CLOCK_SKEW_FILE")
    if not path:
        return 0.0
    try:
        with open(path) as f:
            return float(f.read().strip() or 0)
    except (OSError, ValueError):
        return 0.0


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
        # The holder blocks in select(2): wake it so it sees its tmux server
        # is gone and exits.
        rt.notify_waiters(None, waiters_dir(env))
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
    loop.write_status()
    sys.stdout.write(rt.jdump(summary) + "\n")
    return 0


def run_daemon(loop, tmux_pid):
    """Block in select(2) on the kick FIFO and the power listener; wake for a
    request, a listener line or the next real deadline; run one pass over the
    union of what asked. The tmux server's pid is checked on every wake-up,
    and the safety pass bounds the time between wake-ups."""
    env, cfg = loop.env, loop.cfg
    waiter = rt.Waiter(None, waiters_dir(env))
    power = PowerListener(env, cfg)
    loop.power = power
    first = True
    ready = set()
    next_safety = time.monotonic()
    retry_at, retry_n = None, 0
    last_wall, last_mono = rt.now_ts() + _clock_skew(), time.monotonic()
    last_wake_pass = None
    try:
        loop.reconcile()
        power.start(time.monotonic())
        power_sig = power.signature()
        while True:
            if tmux_pid is not None and not _pid_alive(tmux_pid):
                return 0
            now = time.monotonic()
            wall = rt.now_ts() + _clock_skew()
            plan = Plan()
            events = []
            if power.fd is not None and power.fd in ready:
                events += [(e, "power") for e in power.read(now)]
            # macOS monotonic time stops while the machine sleeps, wall time
            # does not: a jump ahead means we slept (the wake line may be late
            # or the listener absent).
            if (wall - last_wall) - (now - last_mono) > cfg.clock_jump:
                events.append(("wake", "clock"))
            last_wall, last_mono = wall, now
            immediate = False
            for ev, src in events:
                if ev == "sleep":
                    loop.log("power: sleep")
                    plan.add("sleep")
                    immediate = True
                elif ev == "wake":
                    if last_wake_pass is not None and now - last_wake_pass < cfg.wake_dedup:
                        loop.log("power: wake (%s, already handled)" % src)
                        continue
                    loop.log("power: wake (%s)" % src)
                    plan.add("wake")
            if first:
                plan.add("start")
            elif now >= next_safety:
                plan.add("safety")
            if first or waiter.rfd in ready:
                waiter.drain()
                for reason, tids in loop.take_kicks(wait=not (first or immediate)):
                    plan.add(reason, tids)
            if retry_at is not None and (now >= retry_at or "feed" in plan.reasons):
                plan.add("retry")
            first = False
            if "wake" in plan.reasons:
                last_wake_pass = now
            if not plan.empty():
                _summary, threads = loop.run_plan(plan)
                done = time.monotonic()
                loop.log("pass %s: %.2f s%s" % (",".join(sorted(plan.reasons)), loop.last_pass["seconds"],
                                                " (authority unreachable)" if loop.unreachable else ""))
                if plan.full():
                    next_safety = done + cfg.safety
                if loop.unreachable:
                    retry_n += 1
                    retry_at = done + min(RETRY_CAP_SECONDS, cfg.retry * (2 ** (retry_n - 1)))
                else:
                    retry_at, retry_n = None, 0
                loop.maybe_prune(threads)
                loop.write_status()
            elif events:
                loop.write_status()
            now = time.monotonic()
            if not loop.archive_done and now >= loop.archive_next:
                loop.archive_chunk()
                loop.write_status()
            if now - loop.last_reconcile >= cfg.reconcile_every:
                loop.reconcile()
            now = time.monotonic()
            power.start(now)
            if power.signature() != power_sig:
                power_sig = power.signature()
                loop.write_status()
            deadlines = [next_safety, loop.last_reconcile + cfg.reconcile_every]
            if not loop.archive_done:
                deadlines.append(loop.archive_next)
            if retry_at is not None:
                deadlines.append(retry_at)
            if power.argv is not None and power.proc is None:
                deadlines.append(power.retry_at)
            timeout = max(0.0, min(deadlines) - now)
            fds = [waiter.rfd] + ([power.fd] if power.fd is not None else [])
            try:
                r, _w, _x = select.select(fds, [], [], timeout)
            except (OSError, ValueError):
                r = []
                time.sleep(min(timeout, 0.2))
            ready = set(r)
    finally:
        power.stop()
        waiter.close()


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
