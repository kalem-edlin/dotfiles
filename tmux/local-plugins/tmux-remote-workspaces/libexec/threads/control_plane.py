"""Control plane for remote thread mirroring P2 (W7): `rw threads list` (D14),
the private control stream `watch --control --host laptop`, and the laptop
client with its heartbeat and local feed (D13).

Not a script: imported by rwthreads.py, which sets the module global `rt` to
itself in `_bind_siblings()` (never import rwthreads from here). Everything
here runs only in `shadow` mode; rwthreads.main() applies the I1 gate first.

Pieces:
  build_list(env, st)    the D14 read model, one dict (caller holds the lock)
  cmd_list               `list [--json] [--host] [--root] [--status]`
  cmd_watch_control      authority end of the control stream (duplex)
  cmd_client             laptop end: spool flush, heartbeat, feed.json

The public `watch` never reads stdin and never blocks on the control FIFOs
(`authority/control-waiters/`); only `watch --control` does.
"""

import contextlib
import errno
import fcntl
import json
import os
import re
import select
import signal
import subprocess
import sys
import time

rt = None  # rwthreads module, injected by rwthreads._bind_siblings()

FEED_SCHEMA = "thread-mirror-v2/feed"
FEED_VERSION = 1

LIST_USAGE = "list [--json] [--host <alias>] [--root <path>] [--status <status>]"
CONTROL_USAGE = "watch --control --host laptop"
CLIENT_USAGE = "client [--tmux-server-pid <pid>]"

_SEQ_RE = re.compile(rb'"sequence":(\d+),')
_COMMIT_RE = re.compile(rb'"committed_at":"([^"]*)"')


# ---------------------------------------------------------------------------
# list (D14)
# ---------------------------------------------------------------------------


def _eligibility(env, root):
    """-> {eligible, status_only, reason, never_mirror_entry}, from
    mirror_rules.eligibility. A root this host cannot inspect still gets the
    home-relative prefix match, so a listing never fails on one row."""
    if root is None:
        return {"eligible": True, "status_only": False, "reason": None, "never_mirror_entry": None}
    try:
        res = rt.mirror_rules.eligibility(env, root)
        if isinstance(res, dict):
            return res
    except Exception:  # noqa: BLE001 -- a listing must not fail on one root
        pass
    for entry in env.never_mirror:
        e = entry.strip("/")
        if e and (root == e or root.startswith(e + "/")):
            return {"eligible": False, "status_only": True,
                    "reason": "never_mirror", "never_mirror_entry": entry}
    return {"eligible": True, "status_only": False, "reason": None, "never_mirror_entry": None}


def _commit_times(st, seqs):
    """{sequence: committed_at ISO string} for the wanted status-event
    sequences, from one pass over the journal (compact JSON, so a regex per
    line is enough; no full parse)."""
    out = {}
    if not seqs:
        return out
    try:
        with open(st.journal, "rb") as f:
            for line in f:
                m = _SEQ_RE.search(line)
                if not m:
                    continue
                seq = int(m.group(1))
                if seq in seqs:
                    c = _COMMIT_RE.search(line)
                    if c:
                        out[seq] = c.group(1).decode("ascii", "replace")
    except OSError:
        pass
    return out


def _age(now, iso_str):
    t = rt.parse_iso(iso_str)
    return None if t is None else int(max(0, now - t))


def _generation_view(now, ptr):
    if not isinstance(ptr, dict) or not ptr.get("generation_id"):
        return {"available": False}
    hosts = ptr.get("complete_hosts")
    hosts = sorted(h for h in hosts if isinstance(h, str)) if isinstance(hosts, list) else []
    return {"available": bool(hosts), "generation_id": ptr.get("generation_id"),
            "age_seconds": _age(now, ptr.get("created_at")), "complete_hosts": hosts}


def _pane_of(thread):
    """The controller's pane binding when a binding carries one (session,
    window, pane); the publisher taps do not record it today, so null."""
    ctl = thread.get("controller")
    best = None
    for b in thread.get("bindings") or []:
        if isinstance(b, dict) and isinstance(b.get("pane"), dict):
            if b.get("host") == ctl:
                return b["pane"]
            best = best or b["pane"]
    return best


def laptop_heartbeat_view(env, now):
    hb = rt.read_json(env.laptop_host_path())
    if not isinstance(hb, dict) or not hb.get("last_seen"):
        return None
    return {"last_seen": hb.get("last_seen"), "age_seconds": _age(now, hb.get("last_seen")),
            "client_pid": hb.get("client_pid"), "tmux_server_pid": hb.get("tmux_server_pid")}


def build_list(env, st):
    """The D14 read model. The caller holds st.lock() so the rows and the
    revision belong together."""
    now = rt.now_ts()
    threads = st.list_threads()
    root_pinned = {t.get("root_id") for t in threads if t.get("pinned") and t.get("root_id")}
    wanted = {t["status_event_sequence"] for t in threads
              if t.get("status") is not None and rt._is_int(t.get("status_event_sequence"))}
    if env.topology == "peer":
        wanted = set()  # sequences are per origin there: age from last_activity_at
    commits = _commit_times(st, wanted)
    elig = {}
    rows = []
    for t in threads:
        tid = t.get("thread_id")
        if not isinstance(tid, str):
            continue
        root = t.get("root")
        if root not in elig:
            elig[root] = _eligibility(env, root)
        e = elig[root]
        status_age = None
        if t.get("status") is not None:
            status_age = _age(now, commits.get(t.get("status_event_sequence")) or t.get("last_activity_at"))
        rows.append({
            "thread_id": tid,
            "provider": t.get("provider"),
            "root": root,
            "root_id": t.get("root_id"),
            "controller": t.get("controller"),
            "control_epoch": t.get("control_epoch"),
            "status": t.get("status"),
            "status_age_seconds": status_age,
            "last_activity_at": t.get("last_activity_at"),
            "pinned": bool(t.get("pinned")),
            "root_pinned": bool(t.get("pinned")) or (t.get("root_id") in root_pinned),
            "pending": t.get("pending"),
            "error": t.get("error"),
            "caller_tag": t.get("caller_tag"),
            "bindings": [{"host": b.get("host"), "provider": b.get("provider"),
                          "session_id": b.get("session_id")}
                         for b in (t.get("bindings") or []) if isinstance(b, dict)],
            "pane": _pane_of(t),
            **({"owner_host_id": t.get("owner_host_id")} if env.topology == "peer" else {}),
            "status_only": bool(e.get("status_only")),
            "never_mirror_entry": e.get("never_mirror_entry"),
            "generations": {
                "source": _generation_view(now, t.get("latest_source_generation")),
                "conversation": _generation_view(now, t.get("latest_conversation_generation")),
            },
        })
    rows.sort(key=lambda r: r["thread_id"])
    rows.sort(key=lambda r: r["last_activity_at"] or "", reverse=True)
    return {"revision": st.control_revision(), "generated_at": rt.iso(now),
            "authority": env.authority, "laptop_heartbeat": laptop_heartbeat_view(env, now),
            "threads": rows}


def _norm_root(env, value):
    v = value.rstrip("/") or value
    if v.startswith("/"):
        home = env.home.rstrip("/")
        if v == home:
            return None
        if v.startswith(home + "/"):
            return v[len(home) + 1:]
    return v


def parse_list(env, args):
    """-> (as_json, host, root, status list or None) or None on bad usage."""
    as_json, host, root, statuses = False, None, None, None
    i = 0
    try:
        while i < len(args):
            a = args[i]
            if a == "--json":
                as_json = True
                i += 1
            elif a == "--host":
                host = args[i + 1]
                if not rt.HOST_RE.match(host):
                    return None
                i += 2
            elif a == "--root":
                root = _norm_root(env, args[i + 1])
                if not root:
                    return None
                i += 2
            elif a == "--status":
                statuses = args[i + 1].split(",")
                if any(s not in rt.STATUSES for s in statuses):
                    return None
                i += 2
            else:
                return None
    except IndexError:
        return None
    return as_json, host, root, statuses


def filter_rows(rows, host, root, statuses):
    return [r for r in rows
            if (host is None or r["controller"] == host)
            and (root is None or r["root"] == root)
            and (statuses is None or r["status"] in statuses)]


def _human_age(seconds):
    if seconds is None:
        return "-"
    for unit, size in (("d", 86400), ("h", 3600), ("m", 60)):
        if seconds >= size:
            return "%d%s" % (seconds // size, unit)
    return "%ds" % seconds


def format_rows(rows):
    """One aligned line per thread: id, status, age, controller, provider,
    flags, root."""
    out = []
    for r in rows:
        flags = []
        if r["pinned"]:
            flags.append("pinned")
        elif r["root_pinned"]:
            flags.append("root-pinned")
        if r["pending"]:
            flags.append("pending")
        if r["error"]:
            flags.append("error")
        if r["status_only"]:
            flags.append("status-only")
        gens = r["generations"]
        out.append("%-36s  %-8s %5s  %-12s %-6s  src:%-3s conv:%-3s  %s%s" % (
            r["thread_id"], r["status"] or "-", _human_age(r["status_age_seconds"]),
            r["controller"] or "-", r["provider"] or "-",
            "yes" if gens["source"]["available"] else "no",
            "yes" if gens["conversation"]["available"] else "no",
            r["root"] or "-", ("  [" + ",".join(flags) + "]") if flags else ""))
    return out


def cmd_list(env, args):
    p = parse_list(env, args)
    if p is None:
        return rt.usage_error(LIST_USAGE)
    as_json, host, root, statuses = p
    if not env.reads_local():
        relay = ["list"]
        if as_json:
            relay.append("--json")
        if host is not None:
            relay += ["--host", host]
        if root is not None:
            relay += ["--root", root]
        if statuses is not None:
            relay += ["--status", ",".join(statuses)]
        return rt.relay_remote(env, relay)
    st = rt.Store(env)
    with st.lock():
        snap = build_list(env, st)
    snap["threads"] = filter_rows(snap["threads"], host, root, statuses)
    if env.topology == "peer":
        rt.peer_sync.decorate_read(env, snap, None)  # B12: served_by, fresh
    if as_json:
        sys.stdout.write(rt.jdump(snap) + "\n")
    else:
        for line in format_rows(snap["threads"]):
            sys.stdout.write(line + "\n")
    return 0


# ---------------------------------------------------------------------------
# private control stream (authority end, D13)
# ---------------------------------------------------------------------------


def control_snapshot_line(env, st):
    """Under the lock: the full list and its revision as one stream record."""
    lst = build_list(env, st)
    return rt.jdump({"record": "control_snapshot", "revision": lst["revision"],
                     "generated_at": lst["generated_at"], "list": lst})


def _record_heartbeat(env, frame):
    hb = frame.get("heartbeat") if isinstance(frame, dict) else None
    if not isinstance(hb, dict):
        return
    ints = {}
    for k in ("client_pid", "tmux_server_pid"):
        v = hb.get(k)
        ints[k] = v if rt._is_int(v) and v > 0 else None
    rt.write_private_json(env.laptop_host_path(), {
        "host": rt.LAPTOP, "last_seen": rt.iso(rt.now_ts()),
        "client_pid": ints["client_pid"], "tmux_server_pid": ints["tmux_server_pid"]})


def control_run(env, out, in_fd):
    """Blocks in select() on the control FIFO and stdin only; no timeout, no
    polling. -> exit code."""
    st = rt.Store(env)
    waiter = None
    buf = b""
    try:
        with st.lock():
            waiter = rt.Waiter(st, st.control_waiters)
            line = control_snapshot_line(env, st)
        sent = json.loads(line)["revision"]
        out.write(line + "\n")
        out.flush()
        while True:
            r, _w, _x = select.select([waiter.rfd, in_fd], [], [])
            if waiter.rfd in r:
                waiter.drain()
                if st.control_revision() != sent:
                    with st.lock():
                        line = control_snapshot_line(env, st)
                    sent = json.loads(line)["revision"]
                    out.write(line + "\n")
                    out.flush()
            if in_fd in r:
                try:
                    data = os.read(in_fd, 65536)
                except OSError:
                    data = b""
                if not data:
                    return 0  # the client is gone
                buf += data
                while b"\n" in buf:
                    raw, buf = buf.split(b"\n", 1)
                    try:
                        _record_heartbeat(env, json.loads(raw.decode("utf-8", "replace")))
                    except ValueError:
                        continue
                if len(buf) > 1 << 20:
                    buf = b""
    except (BrokenPipeError, ConnectionResetError):
        return 0
    finally:
        if waiter is not None:
            waiter.close()


def cmd_watch_control(env, args):
    """`watch --control [--host laptop]`, authority only."""
    host = rt.LAPTOP
    i = 0
    while i < len(args):
        if args[i] == "--control":
            i += 1
        elif args[i] == "--host" and i + 1 < len(args):
            host = args[i + 1]
            i += 2
        else:
            return rt.usage_error(CONTROL_USAGE)
    if host != rt.LAPTOP:
        return rt.usage_error(CONTROL_USAGE)
    if not env.is_authority():
        rt.err("watch --control runs on the authority")
        return rt.EX_FAIL
    return control_run(env, sys.stdout, sys.stdin.fileno())


# ---------------------------------------------------------------------------
# laptop client (D13, P2 scope: spool flush, heartbeat, feed)
# ---------------------------------------------------------------------------


def _pid_alive(pid):
    if not isinstance(pid, int) or pid <= 0:
        return False
    try:
        os.kill(pid, 0)
    except OSError as e:
        return e.errno == errno.EPERM
    return True


def _env_float(name, default):
    try:
        v = float(os.environ.get(name, ""))
        return v if v > 0 else default
    except ValueError:
        return default


def _read_int_file(path):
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


def _acquire_client_lock(env, tmux_pid):
    """The single-instance flock. A second client exits 0, except when the
    holder belongs to a tmux server that is gone (it exits within a
    heartbeat) and this one belongs to a different server: then wait for it."""
    lock = os.path.join(env.client_dir(), "lock")
    fd = _try_lock(lock)
    if fd is not None:
        return fd
    held = _read_int_file(os.path.join(env.client_dir(), "tmux-server-pid"))
    if tmux_pid is None or held is None or held == tmux_pid or _pid_alive(held):
        return None
    deadline = time.monotonic() + env.client_heartbeat_seconds + 5
    while time.monotonic() < deadline:
        time.sleep(0.2)
        fd = _try_lock(lock)
        if fd is not None:
            return fd
    return None


def flush_spool_once(env):
    """The publisher spool's flusher, under the same flush.lock protocol as
    `process-spool` (it normalizes raw records, then sends the .evt files).
    A failed send leaves the spool intact; the next connect retries."""
    try:
        rt.cmd_process_spool(env)
    except Exception as e:  # noqa: BLE001 -- the client must outlive a bad spool
        rt.err("spool flush failed: %s" % e)


class Feed:
    """The client's in-memory view of feed.json, rewritten atomically."""

    def __init__(self, env, heartbeat_seconds):
        self.env = env
        self.heartbeat_seconds = heartbeat_seconds
        self.snapshot = None  # the last control_snapshot's list object
        self.received_at = None
        self.heartbeat = None  # the last heartbeat this client sent, as the authority records it
        self.revision = None   # the last revision accepted
        self.fresh_connection = True  # the next snapshot is the first of a connection

    def new_connection(self):
        self.fresh_connection = True

    def accept(self, rec):
        lst = rec.get("list")
        if not isinstance(lst, dict) or not rt._is_int(rec.get("revision")):
            return False
        self.snapshot = lst
        self.heartbeat = None  # the snapshot's own laptop_heartbeat is newer
        self.received_at = rt.iso(rt.now_ts())
        self.write(self.received_at)
        rt.write_atomic(os.path.join(self.env.client_dir(), "revision"),
                        ("%d\n" % rec["revision"]).encode("ascii"))
        # A new revision (or the first snapshot of a connection, which may
        # carry an unchanged one) is the event that pulls: the mirror loop
        # runs a pull pass. No process, no wait; never raises.
        changed = self.fresh_connection or rec["revision"] != self.revision
        self.revision = rec["revision"]
        self.fresh_connection = False
        if changed:
            with contextlib.suppress(Exception):
                rt.mirror_loop.kick(self.env, None, "feed")
        return True

    def confirm(self, client_pid=None, tmux_pid=None):
        """A heartbeat went out while the stream is alive: refresh
        confirmed_at, and show the laptop heartbeat the authority now holds
        (a heartbeat never bumps the revision, so no snapshot carries it)."""
        if self.snapshot is not None:
            now = rt.iso(rt.now_ts())
            self.heartbeat = {"last_seen": now, "age_seconds": 0,
                              "client_pid": client_pid, "tmux_server_pid": tmux_pid}
            self.write(now)

    def write(self, confirmed_at):
        lst = self.snapshot
        rt.write_private_json(self.env.feed_path(), {
            "schema": FEED_SCHEMA,
            "version": FEED_VERSION,
            "revision": lst.get("revision"),
            "received_at": self.received_at,
            "confirmed_at": confirmed_at,
            "authority": lst.get("authority") or self.env.authority,
            "heartbeat_seconds": self.heartbeat_seconds,
            "laptop_heartbeat": self.heartbeat or lst.get("laptop_heartbeat"),
            "threads": lst.get("threads") if isinstance(lst.get("threads"), list) else [],
        })


def _stop(proc):
    with contextlib.suppress(OSError):
        proc.terminate()
    try:
        proc.wait(timeout=3)
    except subprocess.TimeoutExpired:
        with contextlib.suppress(OSError):
            proc.kill()
        with contextlib.suppress(OSError, subprocess.TimeoutExpired):
            proc.wait(timeout=3)
    for f in (proc.stdin, proc.stdout):
        with contextlib.suppress(OSError):
            f.close()


def run_stream(env, feed, tmux_pid):
    """One connection. -> (connected, tmux_gone): connected means a snapshot
    was accepted; tmux_gone means the owning tmux server is gone."""
    hb = float(env.client_heartbeat_seconds)
    argv = rt.ssh_argv(env, rt.remote_command(["watch", "--control", "--host", rt.LAPTOP]),
                       keepalive=True)
    errp = os.path.join(env.client_dir(), "ssh.err")
    try:
        with open(errp, "wb") as ef:
            proc = subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                    stderr=ef, bufsize=0)
    except OSError:
        return False, False
    fd = proc.stdout.fileno()
    buf = b""
    connected = False
    feed.new_connection()
    next_hb = time.monotonic()
    try:
        while True:
            if tmux_pid is not None and not _pid_alive(tmux_pid):
                return connected, True
            now = time.monotonic()
            if now >= next_hb:
                frame = {"heartbeat": {"client_pid": os.getpid(), "tmux_server_pid": tmux_pid}}
                try:
                    proc.stdin.write((rt.jdump(frame) + "\n").encode("ascii"))
                except (BrokenPipeError, OSError):
                    return connected, False
                next_hb = now + hb
                if connected:
                    feed.confirm(os.getpid(), tmux_pid)
            wait = max(0.0, min(next_hb - time.monotonic(), hb))
            r, _w, _x = select.select([fd], [], [], wait)
            if fd not in r:
                continue
            try:
                data = os.read(fd, 1 << 20)
            except OSError:
                data = b""
            if not data:
                return connected, False
            buf += data
            while b"\n" in buf:
                raw, buf = buf.split(b"\n", 1)
                try:
                    rec = json.loads(raw.decode("utf-8", "replace"))
                except ValueError:
                    continue
                if isinstance(rec, dict) and rec.get("record") == "control_snapshot":
                    if feed.accept(rec):
                        connected = True
    finally:
        _stop(proc)


def client_loop(env, tmux_pid):
    bmin = _env_float("RW_THREADS_CLIENT_BACKOFF_MIN", 1.0)
    bmax = max(bmin, _env_float("RW_THREADS_CLIENT_BACKOFF_MAX", 60.0))
    backoff = bmin
    hb = float(env.client_heartbeat_seconds)
    feed = Feed(env, env.client_heartbeat_seconds)
    while True:
        if tmux_pid is not None and not _pid_alive(tmux_pid):
            return 0
        flush_spool_once(env)  # first, so the new snapshot already shows it (R2)
        connected, gone = run_stream(env, feed, tmux_pid)
        if gone:
            return 0
        if connected:
            backoff = bmin
        end = time.monotonic() + backoff
        while True:
            if tmux_pid is not None and not _pid_alive(tmux_pid):
                return 0
            left = end - time.monotonic()
            if left <= 0:
                break
            time.sleep(min(left, hb))
        if not connected:
            backoff = min(backoff * 2, bmax)


def parse_client(args):
    tmux_pid = None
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
        else:
            return None
    return (tmux_pid,)


def cmd_client(env, args):
    p = parse_client(args)
    if p is None:
        return rt.usage_error(CLIENT_USAGE)
    tmux_pid = p[0]
    if env.is_authority():
        rt.err("client runs on non-authority hosts; the authority serves its own state")
        return 0
    if tmux_pid is not None and not _pid_alive(tmux_pid):
        return 0
    rt.private_dir(env.state)
    rt.private_dir(env.client_dir())
    lock_fd = _acquire_client_lock(env, tmux_pid)
    if lock_fd is None:
        return 0
    with contextlib.suppress(OSError):
        os.setsid()  # detached from the launching terminal
    pid_path = os.path.join(env.client_dir(), "pid")
    rt.write_atomic(pid_path, ("%d\n" % os.getpid()).encode("ascii"))
    tpath = os.path.join(env.client_dir(), "tmux-server-pid")
    if tmux_pid is not None:
        rt.write_atomic(tpath, ("%d\n" % tmux_pid).encode("ascii"))
    else:
        with contextlib.suppress(OSError):
            os.unlink(tpath)
    try:
        return client_loop(env, tmux_pid)
    finally:
        if _read_int_file(pid_path) == os.getpid():
            with contextlib.suppress(OSError):
                os.unlink(pid_path)
        os.close(lock_fd)
