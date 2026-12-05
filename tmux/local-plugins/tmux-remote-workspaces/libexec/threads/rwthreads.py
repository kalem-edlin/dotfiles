#!/usr/bin/python3
"""rwthreads -- thread mirroring v2 runtime (P0 flag/records/locks, P1 status).

Design: docs/tasks/remote-thread-mirroring.md. The binding decisions are the
"P0 and P1 implementation contract" (I1-I13); comments below cite them.

Reached as `rw threads <subcommand>` (scripts/rw). Public subcommands:
whoami, watch, show, pin, unpin, list. Internal ones: ingest, process-spool,
show --local, run-hook, prune-journal, client, watch --control (the private
control stream), and the generation commands. `list`, the control stream
and the laptop client live in control_plane.py (P2, W7).

Everything here is gated by thread_mirroring.mode (I1): `off` and `control`
(not built yet) exit 7 before any file, directory or process is created.

Python 3.9 stdlib only, the same rule as libexec/rw-paste-shim.

Sections:
  1. constants and small helpers
  2. config, mode, host identity, paths           (I1, I2, I3)
  3. authority store, ingest, journal, prune      (I4, I5, I8, I13)
  4. hook supervisor                              (I11)
  5. transcript readers and `show`                (I12)
  6. publisher spool: normalize and flush         (I6, I7, I8)
  7. ssh to the authority
  8. watch                                        (I9, I10)
   9. (free: P2 command implementations are added here by later units)
 10. P2 mirror records: paths, generation and index builders/validators
 11. command line

P2 test seams (section 1): RW_THREADS_FAKE_CLOCK names a file holding the
current epoch seconds (now_ts), RW_THREADS_FAULT names a fault point at which
fault_point() SIGKILLs the process, RW_THREADS_FAKE_HOSTNAME replaces
socket.gethostname() in the host identity rule (I3, amended).
"""

from __future__ import annotations

import contextlib
import errno
import fcntl
import json
import os
import re
import select
import shlex
import signal
import socket
import stat
import subprocess
import sys
import time
import uuid
from datetime import datetime, timezone

# ---------------------------------------------------------------------------
# 1. constants and small helpers
# ---------------------------------------------------------------------------

EX_FAIL = 1
EX_UNREACHABLE = 6
EX_MODE = 7
EX_EXPIRED = 10
EX_UNKNOWN_THREAD = 44
EX_USAGE = 64

STATUSES = ("working", "awaiting", "done")
PROVIDERS = ("claude", "pi")
MSG_CAP = 64 * 1024  # bytes of UTF-8 (D8)
TAIL_BYTES = 256 * 1024
PRUNE_EVERY_SECONDS = 3600  # I13
AWAITING_MARKER = "Awaiting your input."

SESSION_RE = re.compile(r"^[A-Za-z0-9._-]{1,200}$")
HOST_RE = re.compile(r"^[A-Za-z0-9._-]{1,64}$")
_ANSI_RE = re.compile(
    r"\x1b\[[0-?]*[ -/]*[@-~]|\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)|\x1b[@-Z\\-_]"
)
_CTRL_RE = re.compile(r"[\x00-\x08\x0b-\x1f\x7f-\x9f]")

LAPTOP = "laptop"  # the laptop's host alias, always (I3 amended)

DEFAULT_FIRST_GENERATION_CAP_BYTES = 1073741824
DEFAULT_NEVER_MIRROR = ("Developer/tools", "Developer/ghidra_proj")
DEFAULT_CLIENT_HEARTBEAT_SECONDS = 60
DEFAULT_ABSENT_AFTER_SECONDS = 120
DEFAULT_SAFETY_PASS_SECONDS = 120
MODES = ("off", "shadow", "control")

PLUGIN_DIR = os.path.dirname(
    os.path.dirname(os.path.dirname(os.path.realpath(__file__)))
)


# Sibling P2 modules (libexec/threads/*.py) get this module injected as `rt`
# instead of importing the script a second time.
sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
import mirror_rules  # noqa: E402
import control_plane  # noqa: E402
import mirror_source  # noqa: E402
import mirror_store  # noqa: E402
import mirror_transport  # noqa: E402
import mirror_conv  # noqa: E402
import mirror_loop  # noqa: E402
import subscriptions  # noqa: E402
import peer_config  # noqa: E402
import peer_store  # noqa: E402
import peer_watch  # noqa: E402
import peer_sync  # noqa: E402
import peer_cli  # noqa: E402
import peer_start  # noqa: E402
import peer_light  # noqa: E402
import peer_heavy  # noqa: E402
import peer_take  # noqa: E402


class _Self:
    """This module's globals as attributes, for a loader that did not
    register the module in sys.modules (tests/threads_unit.py)."""

    def __getattr__(self, name):
        try:
            return globals()[name]
        except KeyError:
            raise AttributeError(name) from None


def _bind_siblings():
    me = sys.modules.get(__name__)
    if me is None or getattr(me, "_bind_siblings", None) is not _bind_siblings:
        me = _Self()
    mirror_rules.rt = me
    control_plane.rt = me
    mirror_store.rt = me
    mirror_transport.rt = me
    mirror_transport.ms = mirror_store
    mirror_conv.rt = me
    mirror_conv.ms = mirror_store
    mirror_conv.mt = mirror_transport
    mirror_conv.register()
    mirror_source.rt = me
    mirror_source.ms = mirror_store
    mirror_source.mt = mirror_transport
    mirror_source.mr = mirror_rules
    mirror_source.register()
    mirror_loop.rt = me
    mirror_loop.ms = mirror_store
    mirror_loop.mt = mirror_transport
    mirror_loop.mc = mirror_conv
    mirror_loop.msrc = mirror_source
    mirror_loop.mr = mirror_rules
    subscriptions.rt = me
    peer_config.rt = me
    peer_store.rt = me
    peer_store.pc = peer_config
    peer_watch.rt = me
    peer_watch.ps = peer_store
    peer_sync.rt = me
    peer_sync.ps = peer_store
    peer_sync.pc = peer_config
    peer_sync.pw = peer_watch
    peer_cli.rt = me
    peer_cli.ps = peer_store
    peer_cli.psy = peer_sync
    peer_cli.pc = peer_config
    peer_start.rt = me
    peer_start.ps = peer_store
    peer_start.psy = peer_sync
    peer_start.pc = peer_config
    subscriptions.ps = peer_store
    peer_light.rt = me
    peer_light.ps = peer_store
    peer_light.pc = peer_config
    peer_light.psy = peer_sync
    peer_light.pw = peer_watch
    peer_light.pcli = peer_cli
    peer_light.mr = mirror_rules
    peer_light.mc = mirror_conv
    peer_light.register()  # B16-B18: the light record kind and its commands
    for _m in (peer_heavy, peer_take):  # B19-B22: heavy mirroring, roots, take
        _m.rt = me
        _m.ps = peer_store
        _m.pc = peer_config
        _m.psy = peer_sync
        _m.pcli = peer_cli
        _m.ms = mirror_store
        _m.mt = mirror_transport
        _m.mc = mirror_conv
        _m.msrc = mirror_source
        _m.mr = mirror_rules
        _m.ml = mirror_loop
    peer_take.ph = peer_heavy
    peer_heavy.register()
    peer_take.register()


def jdump(obj):
    """Compact one-line JSON. ASCII-only so a lone surrogate cannot break
    the encode and every consumer sees plain bytes."""
    return json.dumps(obj, separators=(",", ":"), ensure_ascii=True)


def now_ts():
    """Current epoch seconds. Test seam: when RW_THREADS_FAKE_CLOCK names a
    readable file holding a float, that value is the time."""
    path = os.environ.get("RW_THREADS_FAKE_CLOCK")
    if path:
        try:
            with open(path) as f:
                return float(f.read().strip())
        except (OSError, ValueError):
            pass
    return time.time()


def fault_point(name):
    """Test seam: die abruptly (SIGKILL, nothing flushed) when
    RW_THREADS_FAULT equals `name`. Later units call it at named points
    (source.capture, source.transfer, source.validate, source.rename,
    source.pointer, ...). A no-op otherwise."""
    if os.environ.get("RW_THREADS_FAULT") == name:
        os.kill(os.getpid(), signal.SIGKILL)


def iso(ts):
    """RFC 3339 UTC with milliseconds."""
    return datetime.fromtimestamp(ts, timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%f")[:-3] + "Z"


def parse_iso(s):
    """RFC 3339 -> epoch seconds, or None."""
    if not isinstance(s, str):
        return None
    t = s.strip()
    if t.endswith("Z"):
        t = t[:-1] + "+00:00"
    m = re.match(r"^(.*?T[^.+-]*)(\.\d+)?(.*)$", t)
    if m and m.group(2):
        t = m.group(1) + (m.group(2) + "000000")[:7] + m.group(3)
    try:
        d = datetime.fromisoformat(t)
    except ValueError:
        return None
    if d.tzinfo is None:
        d = d.replace(tzinfo=timezone.utc)
    return d.timestamp()


def norm_uuid(value):
    """Canonical lowercase UUID string, or None. Also the path-safety check
    for every id that becomes a file name."""
    if not isinstance(value, str):
        return None
    try:
        u = uuid.UUID(value)
    except ValueError:
        return None
    return str(u) if str(u) == value.lower() else None


def parse_never_mirror(value):
    """thread_mirroring.never_mirror: a list of non-empty home-relative
    paths (no leading `/`, no `..` part). Invalid entries are dropped; a
    missing or non-list value gives the default list."""
    if not isinstance(value, list):
        return list(DEFAULT_NEVER_MIRROR)
    out = []
    for e in value:
        if (
            isinstance(e, str) and e and not e.startswith("/")
            and ".." not in e.split("/") and "\x00" not in e and e not in out
        ):
            out.append(e)
    return out


def clean_text(text):
    """Strip terminal control sequences; keep newline and tab (D8)."""
    text = _ANSI_RE.sub("", text)
    return _CTRL_RE.sub("", text)


def cap_message(text):
    """-> (text or None, truncated). 64 KiB of UTF-8, cut on a character
    boundary. Control characters are removed first."""
    if text is None:
        return None, False
    if not isinstance(text, str):
        return None, False
    text = clean_text(text)
    raw = text.encode("utf-8", "replace")
    if len(raw) <= MSG_CAP:
        return raw.decode("utf-8", "replace"), False
    return raw[:MSG_CAP].decode("utf-8", "ignore"), True


def cap_message_tail(text):
    """-> (text or None, truncated). Like cap_message but keeps the TAIL: when
    over 64 KiB the head is cut and a short marker says how much."""
    if not isinstance(text, str):
        return None, False
    raw = clean_text(text).encode("utf-8", "replace")
    if len(raw) <= MSG_CAP:
        return raw.decode("utf-8", "replace"), False
    tail = raw[-(MSG_CAP - 64):].decode("utf-8", "ignore")
    return "[... %d earlier bytes cut ...]\n%s" % (len(raw) - len(tail.encode("utf-8")), tail), True


_CK_TABLE = []
for _i in range(256):
    _c = _i << 24
    for _ in range(8):
        _c = ((_c << 1) ^ 0x04C11DB7) if _c & 0x80000000 else (_c << 1)
        _c &= 0xFFFFFFFF
    _CK_TABLE.append(_c)


def cksum(data):
    """POSIX cksum CRC of bytes (first field of `cksum`)."""
    crc = 0
    for b in data:
        crc = ((crc << 8) & 0xFFFFFFFF) ^ _CK_TABLE[((crc >> 24) ^ b) & 0xFF]
    n = len(data)
    while n:
        crc = ((crc << 8) & 0xFFFFFFFF) ^ _CK_TABLE[((crc >> 24) ^ (n & 0xFF)) & 0xFF]
        n >>= 8
    return (~crc) & 0xFFFFFFFF


def root_id_of(root_rel):
    """Same value as scripts/common.sh rw_root_id (I4)."""
    return str(cksum(root_rel.encode("utf-8")))


def ensure_dir(path):
    os.makedirs(path, mode=0o700, exist_ok=True)


def private_dir(path):
    """ensure_dir, and tighten a directory a publisher tap created."""
    ensure_dir(path)
    with contextlib.suppress(OSError):
        if stat.S_IMODE(os.stat(path).st_mode) != 0o700:
            os.chmod(path, 0o700)


def read_json(path):
    try:
        with open(path, "rb") as f:
            return json.loads(f.read().decode("utf-8", "replace"))
    except (OSError, ValueError):
        return None


def write_atomic(path, data):
    """Write bytes to path via a same-directory temp file and rename."""
    tmp = os.path.join(
        os.path.dirname(path), ".tmp-%d-%s" % (os.getpid(), uuid.uuid4().hex[:8])
    )
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(data)
        os.replace(tmp, path)
    except BaseException:
        with contextlib.suppress(OSError):
            os.unlink(tmp)
        raise


def write_json_atomic(path, obj):
    write_atomic(path, (jdump(obj) + "\n").encode("ascii"))


def append_line(path, obj):
    fd = os.open(path, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
    try:
        os.write(fd, (jdump(obj) + "\n").encode("ascii"))
    finally:
        os.close(fd)


def err(msg):
    sys.stderr.write("rw threads: %s\n" % msg)
    sys.stderr.flush()


# ---------------------------------------------------------------------------
# 2. config, mode, host identity, paths
# ---------------------------------------------------------------------------


def read_mode_override(path):
    """I32: the mode word in the override file, or None (absent, unreadable
    or not a mode). Never creates anything."""
    try:
        with open(path) as f:
            word = f.read(64).strip()
    except OSError:
        return None
    return word if word in MODES else None


class Env:
    """Configuration and paths of this process (I1, I2, I3)."""

    def __init__(self):
        self.home = os.environ.get("HOME") or os.path.expanduser("~")
        cfg_path = os.environ.get("TMUX_REMOTE_WORKSPACES_CONFIG") or os.path.join(
            PLUGIN_DIR, "config.json"
        )
        self.config_path = cfg_path
        cfg = read_json(cfg_path)
        self.config = cfg if isinstance(cfg, dict) else {}
        tm = self.config.get("thread_mirroring")
        self.tm = tm if isinstance(tm, dict) else {}
        self.state = os.environ.get("THREAD_MIRROR_STATE_DIR") or os.path.join(
            os.environ.get("XDG_STATE_HOME") or os.path.join(self.home, ".local", "state"),
            "thread-mirror-v2",
        )
        mode = self.tm.get("mode")
        # A missing block, a missing key or an unknown value means off.
        self.config_mode = mode if mode in MODES else "off"
        # I32: the host-local override written by `rw threads mode` wins.
        self.mode_override = read_mode_override(self.mode_override_path())
        self.mode = self.mode_override or self.config_mode
        self.mode_source = "override" if self.mode_override else "config"
        a = self.tm.get("authority")
        self.authority = a if isinstance(a, str) and a else "mini"
        # B1: "peer" selects the peer topology; anything else is authority.
        self.topology = "peer" if self.tm.get("topology") == "peer" else "authority"
        self.peer_call = False  # set by main() for a `--peer-call <fp>` request
        self._peer = None
        rd = self.tm.get("recent_days")
        self.recent_days = rd if isinstance(rd, (int, float)) and not isinstance(rd, bool) and rd > 0 else 30
        # I11: a non-empty array of strings, or null; anything else disables.
        on = self.tm.get("on_status")
        self.hook_argv = None
        self.hook_invalid = False
        if on is not None:
            if isinstance(on, list) and on and all(isinstance(x, str) and x for x in on):
                self.hook_argv = list(on)
                # I33: a relative argv[0] with a slash names a file beside
                # config.json (the shipped hooks/on-status-webhook).
                a0 = self.hook_argv[0]
                if "/" in a0 and not os.path.isabs(a0):
                    self.hook_argv[0] = os.path.join(os.path.dirname(os.path.abspath(cfg_path)), a0)
            else:
                self.hook_invalid = True
        to = self.tm.get("on_status_timeout_seconds")
        self.hook_timeout = to if isinstance(to, (int, float)) and not isinstance(to, bool) and to > 0 else 5
        # P2 (D10, D12, D13, D14): invalid values fall back to the default.
        cap = self.tm.get("first_generation_cap_bytes")
        self.first_generation_cap_bytes = (
            cap if isinstance(cap, int) and not isinstance(cap, bool) and cap > 0
            else DEFAULT_FIRST_GENERATION_CAP_BYTES
        )
        self.never_mirror = parse_never_mirror(self.tm.get("never_mirror", None))
        hb = self.tm.get("client_heartbeat_seconds")
        self.client_heartbeat_seconds = (
            hb if isinstance(hb, (int, float)) and not isinstance(hb, bool) and hb > 0
            else DEFAULT_CLIENT_HEARTBEAT_SECONDS
        )
        ab = self.tm.get("absent_after_seconds")
        self.absent_after_seconds = (
            ab if isinstance(ab, (int, float)) and not isinstance(ab, bool) and ab > 0
            else DEFAULT_ABSENT_AFTER_SECONDS
        )
        ssh = self.config.get("ssh")
        ct = ssh.get("connect_timeout_seconds") if isinstance(ssh, dict) else None
        self.connect_timeout = int(ct) if isinstance(ct, (int, float)) and not isinstance(ct, bool) and ct > 0 else 8
        workers = self.config.get("workers")
        self.worker_aliases = [
            w["alias"] for w in (workers if isinstance(workers, list) else [])
            if isinstance(w, dict) and isinstance(w.get("alias"), str)
        ]
        sp = self.tm.get("safety_pass_seconds")
        self.safety_pass_seconds = (
            sp if isinstance(sp, (int, float)) and not isinstance(sp, bool) and sp > 0
            else DEFAULT_SAFETY_PASS_SECONDS
        )
        self._host = None

    # --- I3 host identity (amended 2026-11-25) ----------------------------
    def host(self):
        """(a) RW_THREADS_HOST; (b) the short hostname when it is the
        authority or a configured worker alias (persisted to host-alias);
        (c) an existing host-alias naming the authority or a worker (the
        authority's escape hatch when its hostname differs from its alias);
        (d) otherwise exactly `laptop`, and nothing is read-modified or
        written."""
        if self._host:
            return self._host
        if self.topology == "peer":
            self._host = self.peer().host_alias()  # B7: a peer's host is its alias
            return self._host
        h = os.environ.get("RW_THREADS_HOST", "")
        if HOST_RE.match(h):
            self._host = h
            return h
        known = [self.authority] + self.worker_aliases
        path = os.path.join(self.state, "host-alias")
        fake = os.environ.get("RW_THREADS_FAKE_HOSTNAME")
        short = (fake if fake is not None else socket.gethostname()).split(".")[0].lower()
        if short in known:
            self._persist_alias(path, short)
            self._host = short
            return short
        try:
            with open(path) as f:
                h = f.read().strip()
        except OSError:
            h = ""
        self._host = h if h in known else LAPTOP
        return self._host

    @staticmethod
    def _persist_alias(path, alias):
        try:
            with open(path) as f:
                if f.read().strip() == alias:
                    return
        except OSError:
            pass
        ensure_dir(os.path.dirname(path))
        write_atomic(path, (alias + "\n").encode("ascii"))

    def is_authority(self):
        if self.topology == "peer":
            return self.peer().role == "peer"  # B7: each peer is its own authority
        return self.host() == self.authority

    # --- B4-B7 peer topology ----------------------------------------------
    def peer(self):
        """The roster and identity of this host (peer_config.PeerConfig)."""
        if self._peer is None:
            self._peer = peer_config.PeerConfig(self)
        return self._peer

    def reads_local(self):
        """True when list/show/watch read this host's own store: the
        authority itself, or any configured peer or observer."""
        if self.topology == "peer":
            return self.peer().role in ("peer", "observer")
        return self.is_authority()

    def authority_dir(self):
        """The store directory: `authority/`, or `peer/` (B3, I36)."""
        return self.p("peer" if self.topology == "peer" else "authority")

    # --- I2 paths ---------------------------------------------------------
    def p(self, *parts):
        return os.path.join(self.state, *parts)

    def mode_override_path(self):
        return self.p("mode")

    # --- P2 paths (section 10). Pure path arithmetic: nothing is created
    # here; the code that writes a path creates its directories. Ids are
    # checked because they become file names (ValueError on a bad id).
    def feed_path(self):
        return self.p("feed.json")

    def client_dir(self):
        return self.p("client")

    def mirror_loop_dir(self):
        return self.p("mirror-loop")

    def mirror_root_dir(self, root_id):
        return self.p("mirrors", "roots", _safe_root_id(root_id))

    def mirror_root_object_store(self, root_id):
        return os.path.join(self.mirror_root_dir(root_id), "object-store")

    def mirror_root_generations_dir(self, root_id):
        return os.path.join(self.mirror_root_dir(root_id), "generations")

    def mirror_root_generation_dir(self, root_id, gid):
        return os.path.join(self.mirror_root_generations_dir(root_id), _safe_gid(gid))

    def mirror_root_current_path(self, root_id):
        return os.path.join(self.mirror_root_dir(root_id), "current.json")

    def mirror_root_rejected_dir(self, root_id):
        return os.path.join(self.mirror_root_dir(root_id), "rejected")

    def mirror_conv_dir(self, thread_id):
        return self.p("mirrors", "conversations", _safe_thread_id(thread_id))

    def mirror_conv_generations_dir(self, thread_id):
        return os.path.join(self.mirror_conv_dir(thread_id), "generations")

    def mirror_conv_generation_dir(self, thread_id, gid):
        return os.path.join(self.mirror_conv_generations_dir(thread_id), _safe_gid(gid))

    def mirror_conv_current_path(self, thread_id):
        return os.path.join(self.mirror_conv_dir(thread_id), "current.json")

    def mirror_conv_rejected_dir(self, thread_id):
        return os.path.join(self.mirror_conv_dir(thread_id), "rejected")

    def staging_dir(self):
        return self.p("mirrors", "staging")

    def archive_dir(self):
        return self.p("conversation-archive")

    def archive_payload_dir(self, provider, session_id, fingerprint):
        if provider not in PROVIDERS:
            raise ValueError("bad provider %r" % (provider,))
        return os.path.join(
            self.archive_dir(), "payloads", provider,
            _safe_component(session_id, SESSION_RE), _safe_component(fingerprint, _FPRINT_RE),
        )

    def archive_seed_path(self, host):
        return os.path.join(self.authority_dir(), "archive-seeds", _safe_component(host, HOST_RE) + ".json")

    def laptop_host_path(self):
        return os.path.join(self.authority_dir(), "hosts", "laptop.json")

    def mirror_index_dir(self):
        return os.path.join(self.authority_dir(), "mirror-index")

    def mirror_index_path(self, kind, key):
        if kind == "root":
            return os.path.join(self.mirror_index_dir(), "roots", _safe_root_id(key) + ".json")
        if kind == "conversation":
            return os.path.join(self.mirror_index_dir(), "conversations", _safe_thread_id(key) + ".json")
        raise ValueError("bad mirror-index kind %r" % (kind,))


def gate(env):
    """I1. Returns None when v2 may run, else the exit code (after printing)."""
    if env.mode == "shadow":
        return None
    if env.mode == "control":
        err("control mode is not built yet (P3)")
    else:
        err("thread mirroring is off (thread_mirroring.mode)")
    return EX_MODE


def root_of(home, cwd):
    """Home-relative root for a working directory: the enclosing git
    worktree (a `.git` entry), else the directory itself; None outside
    $HOME or when it is $HOME itself."""
    if not isinstance(cwd, str) or not os.path.isabs(cwd):
        return None
    try:
        h = os.path.realpath(home)
        p = os.path.realpath(cwd)
    except OSError:
        return None
    if not (p == h or p.startswith(h.rstrip("/") + "/")):
        return None
    top = p
    cur = p
    while cur != h and cur.startswith(h.rstrip("/") + "/"):
        if os.path.exists(os.path.join(cur, ".git")):
            top = cur
            break
        cur = os.path.dirname(cur)
    rel = os.path.relpath(top, h)
    return None if rel in (".", "") or rel.startswith("..") else rel


# ---------------------------------------------------------------------------
# 3. authority store, ingest, journal, prune
# ---------------------------------------------------------------------------


class Store:
    """The authority store (I4). Every mutation holds `lock()`."""

    def __init__(self, env):
        self.env = env
        self.root = env.authority_dir()
        self.threads = os.path.join(self.root, "threads")
        self.bindings = os.path.join(self.root, "bindings")
        self.locks = os.path.join(self.root, "worktree-locks")
        self.seen = os.path.join(self.root, "seen")
        self.waiters = os.path.join(self.root, "waiters")
        # P2 (D13): control-stream wake FIFOs and the revision counter. A
        # separate directory, so a public watch is never woken by them.
        self.control_waiters = os.path.join(self.root, "control-waiters")
        self.control_rev_path = os.path.join(self.root, "control-revision")
        self.hooks = os.path.join(self.root, "hooks")
        self.journal = os.path.join(self.root, "journal.jsonl")
        self.meta_path = os.path.join(self.root, "journal-meta.json")
        self.rejected = os.path.join(self.root, "rejected.jsonl")
        self.lock_path = os.path.join(self.root, "lock")
        self.hook_log = os.path.join(self.hooks, "hook.log")
        # B9, B10, B11 (peer topology only): replicated root claims, the
        # per-origin event positions, the claim history and the replication
        # kick files a peer loop reacts to.
        self.root_claims = os.path.join(self.root, "root-claims")
        self.origins_path = os.path.join(self.root, "origins.json")
        self.claim_history = os.path.join(self.root, "claim-history.jsonl")
        self.kicks = os.path.join(self.root, "kicks")
        self.kick_waiters = os.path.join(self.root, "kick-waiters")

    def ensure(self):
        for d in (self.threads, self.bindings, self.locks, self.seen, self.waiters, self.hooks):
            ensure_dir(d)
        if self.env.topology == "peer":
            ensure_dir(self.root_claims)

    @contextlib.contextmanager
    def lock(self):
        self.ensure()
        fd = os.open(self.lock_path, os.O_RDWR | os.O_CREAT, 0o600)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX)
            yield
        finally:
            os.close(fd)  # releases the flock

    # --- thread records (I5) ----------------------------------------------
    def thread_path(self, tid):
        return os.path.join(self.threads, tid + ".json")

    def load_thread(self, tid):
        if not norm_uuid(tid):
            return None
        t = read_json(self.thread_path(tid))
        return t if isinstance(t, dict) else None

    def save_thread(self, t):
        t["updated_at"] = iso(now_ts())
        if self.env.topology == "peer":
            peer_store.stamp_save(self.env, t)  # B8: rev + owner fields
        write_json_atomic(self.thread_path(t["thread_id"]), t)
        self.bump_control_revision()  # every thread-record change (D13)
        if self.env.topology == "peer":
            peer_store.kick(self.env, "thread")  # B11

    # --- control revision (D13) -------------------------------------------
    def control_revision(self):
        try:
            with open(self.control_rev_path) as f:
                return int(f.read().strip())
        except (OSError, ValueError):
            return 0

    def bump_control_revision(self):
        """Increment the control revision (the caller holds the lock) and
        wake the control streams. Never touches the journal waiters or the
        on-status hook."""
        ensure_dir(self.root)
        write_atomic(self.control_rev_path, ("%d\n" % (self.control_revision() + 1)).encode("ascii"))
        notify_waiters(self, self.control_waiters)

    def list_threads(self):
        out = []
        try:
            names = os.listdir(self.threads)
        except OSError:
            return out
        for n in names:
            if n.endswith(".json") and not n.startswith("."):
                t = read_json(os.path.join(self.threads, n))
                if isinstance(t, dict):
                    out.append(t)
        return out

    # --- bindings, seen markers -------------------------------------------
    def read_binding(self, key):
        try:
            with open(os.path.join(self.bindings, key)) as f:
                return norm_uuid(f.read().strip())
        except OSError:
            return None

    def write_binding(self, key, tid):
        write_atomic(os.path.join(self.bindings, key), (tid + "\n").encode("ascii"))

    def read_seen(self, eid):
        return read_json(os.path.join(self.seen, eid))

    def write_seen(self, eid, obj):
        write_json_atomic(os.path.join(self.seen, eid), obj)

    # --- journal meta -----------------------------------------------------
    def meta(self):
        m = read_json(self.meta_path)
        if not isinstance(m, dict) or "next_sequence" not in m:
            m = {"next_sequence": 1, "first_sequence": 1, "last_pruned_at": now_ts()}
        return m

    def save_meta(self, m):
        write_json_atomic(self.meta_path, m)

    def reject_log(self, entry):
        entry["at"] = iso(now_ts())
        append_line(self.rejected, entry)

    def journal_append(self, ev):
        fd = os.open(self.journal, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
        try:
            os.write(fd, (jdump(ev) + "\n").encode("ascii"))
            os.fsync(fd)
        finally:
            os.close(fd)

    def find_event(self, seq, origin=None):
        """The committed event with this sequence, or None (pruned). In the
        peer topology `sequence` is the origin's, so `origin` (an
        origin_host_id) names whose event is meant."""
        if not isinstance(seq, int):
            return None
        try:
            with open(self.journal, "rb") as f:
                data = f.read()
        except OSError:
            return None
        needle = b'"sequence":%d,' % seq
        pos = data.rfind(needle)
        while pos != -1:
            start = data.rfind(b"\n", 0, pos) + 1
            end = data.find(b"\n", pos)
            if end == -1:
                end = len(data)
            try:
                ev = json.loads(data[start:end].decode("utf-8", "replace"))
                if isinstance(ev, dict) and ev.get("sequence") == seq and (
                        origin is None or ev.get("origin_host_id") == origin):
                    return ev
            except ValueError:
                pass
            pos = data.rfind(needle, 0, pos)
        return None

    # --- worktree lock (D2) -----------------------------------------------
    def lock_file(self, rid):
        return os.path.join(self.locks, rid + ".json")

    def sync_worktree_lock(self, thread):
        """Take or refresh this thread's writer lock on its root. A lock
        held by another thread is never taken over; the thread keeps
        `worktree_lock: null` (no expiry into a second writer)."""
        if self.env.topology == "peer":
            return peer_store.sync_root_claim(self.env, self, thread)  # B9
        rid = thread.get("root_id")
        if not rid:
            thread["worktree_lock"] = None
            return
        path = self.lock_file(rid)
        held = read_json(path)
        if isinstance(held, dict) and held.get("thread_id") != thread["thread_id"]:
            thread["worktree_lock"] = None
            return
        if isinstance(held, dict) and held.get("control_epoch") == thread["control_epoch"]:
            thread["worktree_lock"] = rid
            return
        acquired = held.get("acquired_at") if isinstance(held, dict) else None
        write_json_atomic(path, {
            "root": thread["root"],
            "thread_id": thread["thread_id"],
            "control_epoch": thread["control_epoch"],
            "acquired_at": acquired or iso(now_ts()),
        })
        thread["worktree_lock"] = rid

    def release_worktree_lock(self, thread, rid):
        if not rid:
            return
        if self.env.topology == "peer":
            return peer_store.release_root_claim(self.env, self, thread, rid)
        held = read_json(self.lock_file(rid))
        if isinstance(held, dict) and held.get("thread_id") == thread["thread_id"]:
            with contextlib.suppress(OSError):
                os.unlink(self.lock_file(rid))


def new_thread(provider, host, root, ts):
    t = iso(ts)
    return {
        "schema": "thread-mirror-v2/thread",
        "version": 1,
        "thread_id": str(uuid.uuid4()),
        "caller_tag": None,
        "provider": provider,
        "bindings": [],
        "root": root,
        "root_id": root_id_of(root) if root else None,
        "controller": host,
        "control_epoch": 1,
        "worktree_lock": None,
        "latest_source_generation": None,
        "latest_conversation_generation": None,
        "status": None,
        "status_sequence": 0,
        "status_event_sequence": None,
        "last_activity_at": t,
        "pinned": False,
        "pending": None,
        "error": None,
        "created_at": t,
        "updated_at": t,
    }


def upsert_binding(thread, host, provider, sid, tpath):
    for b in thread["bindings"]:
        if b.get("host") == host and b.get("provider") == provider and b.get("session_id") == sid:
            if tpath:
                b["transcript_path"] = tpath
            return
    thread["bindings"].append(
        {"host": host, "provider": provider, "session_id": sid, "transcript_path": tpath}
    )


def _is_int(v):
    return isinstance(v, int) and not isinstance(v, bool)


def ingest_locked(env, st, rec):
    """I8, steps 1-6, for one record, under the authority lock.
    -> (result dict, committed event or None)."""
    eid = norm_uuid(rec.get("event_id")) if isinstance(rec, dict) else None
    if eid is None:
        res = {"event_id": rec.get("event_id") if isinstance(rec, dict) else None,
               "result": "rejected", "reason": "bad_event_id"}
        st.reject_log({"reason": "bad_event_id", "event": rec})
        return res, None

    # 1. dedupe: a seen event id never appends and never runs the hook.
    seen = st.read_seen(eid)
    if isinstance(seen, dict):
        r = seen.get("result")
        out = {"event_id": eid}
        if r == "rejected":
            out.update(result="rejected", reason=seen.get("reason"))
        elif r == "noop":
            out.update(result="noop")
        else:
            out.update(result="duplicate")
        for k in ("thread_id", "control_epoch", "sequence"):
            if k in seen:
                out[k] = seen[k]
        return out, None

    def reject(reason, thread=None):
        entry = {"reason": reason, "event_id": eid, "event": rec}
        out = {"event_id": eid, "result": "rejected", "reason": reason}
        if thread is not None:
            entry["thread_id"] = thread["thread_id"]
            entry["current_epoch"] = thread["control_epoch"]
            out["thread_id"] = thread["thread_id"]
            out["current_epoch"] = thread["control_epoch"]
        st.reject_log(entry)
        st.write_seen(eid, {"result": "rejected", "reason": reason})
        return out, None

    kind = rec.get("kind")
    provider = rec.get("provider")
    sid = rec.get("session_id")
    host = rec.get("host")
    status = rec.get("status")
    if kind not in ("status", "bind"):
        return reject("bad_kind")
    if provider not in PROVIDERS:
        return reject("bad_provider")
    if not isinstance(sid, str) or not SESSION_RE.match(sid):
        return reject("bad_session_id")
    if not isinstance(host, str) or not HOST_RE.match(host):
        return reject("bad_host")
    if env.topology == "peer":
        host = env.host()  # B7: a peer's taps always publish as this host
    if kind == "status" and status not in STATUSES:
        return reject("bad_status")
    cond = rec.get("only_if_status")
    if cond is not None and cond not in STATUSES:
        return reject("bad_condition")
    root = rec.get("root")
    if not (isinstance(root, str) and root and not root.startswith("/") and ".." not in root.split("/")):
        root = None
    tpath = rec.get("transcript_path")
    if not isinstance(tpath, str) or not tpath:
        tpath = None
    ts = now_ts()

    # 2. resolve the thread: by id, else by provider binding, else create.
    bkey = "%s--%s" % (provider, sid)
    thread = st.load_thread(rec.get("thread_id")) if rec.get("thread_id") else None
    if thread is None:
        btid = st.read_binding(bkey)
        thread = st.load_thread(btid) if btid else None
    created = False
    peer = env.topology == "peer"
    if thread is None:
        thread = new_thread(provider, env.host() if peer else host, root, ts)
        if peer:
            peer_store.stamp_new_thread(env, thread)  # B8: owner_host_id, rev
        created = True
    elif peer and not peer_store.owns(env, thread):
        # B7/B8: only the winning owner commits; a bind of a known session
        # from a non-owner never takes over (no shadow takeover on peers).
        return reject("not_owner", thread)

    # 3. epoch check (status events only; a creating event is the controller's).
    if kind == "status" and not created:
        ep = rec.get("control_epoch")
        if ep is not None and (not _is_int(ep) or ep != thread["control_epoch"]):
            return reject("stale_epoch", thread)
        if not peer and host != thread["controller"]:
            return reject("not_controller", thread)

    # 4. shadow observed takeover: a bind from another host means the legacy
    # handoff moved the session (control mode will never do this).
    takeover = False
    if kind == "bind" and not created and not peer and host != thread["controller"]:
        thread["control_epoch"] += 1
        thread["controller"] = host
        takeover = True

    # Root: a bind may move it; a status event only fills a missing one.
    if root and (thread["root"] is None or (kind == "bind" and thread["root"] != root)):
        if thread["root"] != root:
            st.release_worktree_lock(thread, thread.get("root_id"))
            thread["root"] = root
            thread["root_id"] = root_id_of(root)
            thread["worktree_lock"] = None
    upsert_binding(thread, host, provider, sid, tpath)
    st.sync_worktree_lock(thread)
    if st.read_binding(bkey) is None:
        st.write_binding(bkey, thread["thread_id"])

    base = {"event_id": eid, "thread_id": thread["thread_id"],
            "control_epoch": thread["control_epoch"]}

    # 5. bind: no journal entry.
    if kind == "bind":
        thread["last_activity_at"] = iso(ts)
        st.save_thread(thread)
        st.write_seen(eid, dict(base, result="committed", sequence=None, takeover=takeover))
        out = dict(base, result="committed", sequence=None)
        if takeover:
            out["takeover"] = True
        return out, None

    def noop():
        st.save_thread(thread)
        st.write_seen(eid, dict(base, result="noop"))
        return dict(base, result="noop"), None

    if cond is not None and thread["status"] != cond:
        return noop()
    if status == "working" and thread["status"] == "working":
        return noop()

    # 6. append.
    if status == "working":
        message, truncated = None, False
    else:
        message, truncated = cap_message(rec.get("message"))
        truncated = truncated or (message is not None and rec.get("message_truncated") is True)
    occurred = rec.get("occurred_at") if parse_iso(rec.get("occurred_at")) is not None else iso(ts)
    meta = st.meta()
    seq = meta["next_sequence"]
    event = {
        "event_id": eid,
        "sequence": seq,
        "thread_id": thread["thread_id"],
        "thread_status_sequence": thread["status_sequence"] + 1,
        "occurred_at": occurred,
        "committed_at": iso(ts),
        "host": host,
        "control_epoch": thread["control_epoch"],
        "provider": provider,
        "root": thread["root"],
        "caller_tag": thread["caller_tag"],
        "status": status,
        "message": message,
        "message_truncated": bool(truncated),
    }
    if peer:
        # B10: this host is the origin of the events it commits.
        event["origin_host_id"] = env.peer().self_id
        event["origin_sequence"] = seq
        thread["status_event_origin"] = event["origin_host_id"]
    # Meta first: a crash between the two leaves a gap, never a reused sequence.
    meta["next_sequence"] = seq + 1
    st.save_meta(meta)
    st.journal_append(event)
    if peer:
        peer_store.note_origin(st, event["origin_host_id"], seq)
    thread["status"] = status
    thread["status_sequence"] = event["thread_status_sequence"]
    thread["status_event_sequence"] = seq
    thread["last_activity_at"] = event["committed_at"]
    st.save_thread(thread)
    st.write_seen(eid, dict(base, result="committed", sequence=seq))
    if ts - float(meta.get("last_pruned_at") or 0) > PRUNE_EVERY_SECONDS:
        prune_locked(env, st, meta, env.recent_days * 86400)
    st.save_meta(meta)
    return dict(base, result="committed", sequence=seq), event


def ingest_one(env, rec):
    """Ingest one record: lock, commit, release; then wake waiters and start
    the hook, never inside the lock (I8 step 6)."""
    st = Store(env)
    subs = []
    with st.lock():
        res, event = ingest_locked(env, st, rec)
        # I35: wake-up registrations are claimed with the commit, so a
        # subscribe can never fall between a status check and this event.
        if event is not None and env.hook_argv is not None:
            subs = subscriptions.claim_locked(env, st, event)
        if event is not None and env.topology == "peer":
            # B10/B15: the hook payload (and so each webhook body) carries the
            # serving peer's cursor, computed in the commit's own lock.
            event = dict(event, cursor=peer_store.head_cursor(st))
    if event is not None:
        notify_waiters(st)
        start_hook(env, st, event, subs)
    return res


def prune_locked(env, st, meta, keep_seconds):
    """I13: drop journal events and seen markers older than the window."""
    cutoff = now_ts() - keep_seconds
    kept = []
    first = None
    first_by_origin = {}
    try:
        with open(st.journal, "rb") as f:
            for line in f:
                try:
                    ev = json.loads(line.decode("utf-8", "replace"))
                except ValueError:
                    continue
                t = parse_iso(ev.get("committed_at")) if isinstance(ev, dict) else None
                if t is not None and t >= cutoff and keep_seconds > 0:
                    kept.append(line if line.endswith(b"\n") else line + b"\n")
                    if first is None:
                        first = ev["sequence"]
                    o = ev.get("origin_host_id")
                    if isinstance(o, str) and o not in first_by_origin and _is_int(ev.get("sequence")):
                        first_by_origin[o] = ev["sequence"]
    except OSError:
        pass
    if os.path.exists(st.journal) or kept:
        write_atomic(st.journal, b"".join(kept))
    if env.topology == "peer":
        # B10: a cursor older than an origin's first kept event has expired;
        # an origin with nothing kept starts after its last known sequence.
        for o, top in peer_store.read_origins(st).items():
            first_by_origin.setdefault(o, top + 1)
        meta["first_by_origin"] = first_by_origin
    meta["first_sequence"] = first if first is not None else meta["next_sequence"]
    meta["last_pruned_at"] = now_ts()
    try:
        for n in os.listdir(st.seen):
            p = os.path.join(st.seen, n)
            try:
                if os.stat(p).st_mtime < cutoff or keep_seconds <= 0:
                    os.unlink(p)
            except OSError:
                pass
    except OSError:
        pass


# --- I9 wake FIFOs ---------------------------------------------------------


def notify_waiters(st, directory=None):
    """One byte to every waiter FIFO. ENXIO means the watcher is gone."""
    directory = directory or st.waiters
    try:
        names = os.listdir(directory)
    except OSError:
        return
    for n in names:
        path = os.path.join(directory, n)
        try:
            fd = os.open(path, os.O_WRONLY | os.O_NONBLOCK)
        except OSError as e:
            if e.errno == errno.ENXIO:
                with contextlib.suppress(OSError):
                    os.unlink(path)
            continue
        try:
            os.write(fd, b"x")
        except OSError:
            pass  # full FIFO: the watcher is already awake
        finally:
            os.close(fd)


class Waiter:
    """A registered wake FIFO. The read end is non-blocking; the write end is
    held open so the FIFO never reports EOF while this watcher lives."""

    def __init__(self, st, directory=None):
        directory = directory or st.waiters
        ensure_dir(directory)
        self.path = os.path.join(directory, "%d-%s.fifo" % (os.getpid(), uuid.uuid4().hex[:8]))
        os.mkfifo(self.path, 0o600)
        self.rfd = os.open(self.path, os.O_RDONLY | os.O_NONBLOCK)
        self.wfd = os.open(self.path, os.O_WRONLY)

    def drain(self):
        while True:
            try:
                if not os.read(self.rfd, 4096):
                    return
            except BlockingIOError:
                return
            except OSError:
                return

    def close(self):
        for fd in (self.rfd, self.wfd):
            with contextlib.suppress(OSError):
                os.close(fd)
        with contextlib.suppress(OSError):
            os.unlink(self.path)


# ---------------------------------------------------------------------------
# 4. hook supervisor (I11)
# ---------------------------------------------------------------------------


def start_hook(env, st, event, subs=None):
    """Write the payload and start a detached supervisor. Never waits, never
    raises: a hook problem must not touch the journal or the agent. The
    payload is the event; claimed wake-up registrations (I35) ride along as
    `subscriptions`, present only when there are any."""
    try:
        if env.hook_invalid:
            append_line(st.hook_log, {"event_id": event["event_id"], "error": "on_status_invalid"})
            return
        if env.hook_argv is None:
            return
        payload = os.path.join(st.hooks, event["event_id"] + ".json")
        write_json_atomic(payload, dict(event, subscriptions=subs) if subs else event)
        subprocess.Popen(
            [sys.executable, os.path.realpath(__file__), "run-hook", payload],
            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            close_fds=True, start_new_session=True,
        )
    except Exception as e:  # noqa: BLE001
        with contextlib.suppress(Exception):
            append_line(st.hook_log, {"event_id": event.get("event_id"), "error": "spawn:%s" % e})


def cmd_run_hook(env, args):
    st = Store(env)
    if len(args) != 1:
        return EX_USAGE
    payload = os.path.realpath(args[0])
    if os.path.dirname(payload) != os.path.realpath(st.hooks):
        err("run-hook: payload must live in the hooks directory")
        return EX_USAGE
    eid = os.path.basename(payload)[:-5]
    argv = env.hook_argv
    started = time.time()
    entry = {"event_id": eid, "argv0": argv[0] if argv else None}
    try:
        if argv is None:
            entry["error"] = "on_status_invalid"
        else:
            try:
                with open(payload, "rb") as stdin:
                    proc = subprocess.Popen(
                        argv, stdin=stdin, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                        close_fds=True, start_new_session=True,
                    )
                    try:
                        entry["exit"] = proc.wait(timeout=env.hook_timeout)
                    except subprocess.TimeoutExpired:
                        entry["timeout"] = True
                        for sig, grace in ((signal.SIGTERM, 1.0), (signal.SIGKILL, None)):
                            with contextlib.suppress(OSError):
                                os.killpg(proc.pid, sig)
                            try:
                                proc.wait(timeout=grace)
                                break
                            except subprocess.TimeoutExpired:
                                continue
                        # Leftover group members (a hook that trapped TERM):
                        with contextlib.suppress(OSError):
                            os.killpg(proc.pid, signal.SIGKILL)
            except OSError as e:
                entry["error"] = "spawn:%s" % e.strerror
        entry["duration_ms"] = int((time.time() - started) * 1000)
        append_line(st.hook_log, entry)
    finally:
        with contextlib.suppress(OSError):
            os.unlink(payload)
    return 0


# ---------------------------------------------------------------------------
# 5. transcript readers and `show` (I12)
# ---------------------------------------------------------------------------


def _parse_lines(data):
    out = []
    for line in data.split(b"\n"):
        line = line.strip()
        if not line:
            continue
        try:
            obj = json.loads(line.decode("utf-8", "replace"))
        except ValueError:
            continue
        if isinstance(obj, dict):
            out.append(obj)
    return out


def _read_records(path, tail):
    """JSONL records of the last `tail` bytes (the cut first line dropped),
    or of the whole file when tail is None."""
    size = os.path.getsize(path)
    with open(path, "rb") as f:
        if tail is not None and size > tail:
            f.seek(size - tail)
            data = f.read()
            data = data.split(b"\n", 1)[1] if b"\n" in data else b""
        else:
            data = f.read()
    return _parse_lines(data)


def _text_blocks(content, kinds=("text",)):
    """Concatenated visible text of a content value: a string, or the
    `text` blocks of a list (never thinking, tool_use, tool results)."""
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        parts = [b.get("text") for b in content
                 if isinstance(b, dict) and b.get("type") in kinds and isinstance(b.get("text"), str)]
        return "\n".join(parts)
    return ""


_INJECTED_TAGS = ("<task-notification", "<system-reminder", "<local-command", "<command-name>",
                  "<command-message>", "<artifact-cont")


def _claude_is_prompt(r):
    """A real user prompt: not a tool result, an isMeta/compact-summary record,
    or injected text (task notification, system reminder, local-command output)."""
    if r.get("isMeta") is True or r.get("isCompactSummary") is True or r.get("isVisibleInTranscriptOnly") is True:
        return False
    msg = r.get("message")
    content = msg.get("content") if isinstance(msg, dict) else msg
    text = _text_blocks(content)
    if not text.strip():
        return False  # tool results only, or empty
    origin = r.get("origin")
    if isinstance(origin, dict):
        return origin.get("kind") == "human"
    if r.get("promptSource") == "system":
        return False
    return not text.lstrip().startswith(_INJECTED_TAGS)


def _claude_scan(recs):
    """-> (boundary_found, text or None, timestamp or None). Main chain only
    (isSidechain != true). The boundary is the last real prompt; the text is
    ALL assistant text after it, in order, a blank line between records."""
    recs = [r for r in recs if r.get("isSidechain") is not True and r.get("type") in ("user", "assistant")]
    boundary = -1
    for i, r in enumerate(recs):
        if r["type"] == "user" and _claude_is_prompt(r):
            boundary = i
    parts, ts = [], None
    for r in recs[boundary + 1:]:
        if r["type"] != "assistant":
            continue
        msg = r.get("message")
        if isinstance(msg, dict) and msg.get("model") == "<synthetic>":
            continue
        t = _text_blocks(msg.get("content") if isinstance(msg, dict) else None)
        if t.strip():
            parts.append(t.strip())
            ts = parse_iso(r.get("timestamp"))
    return boundary >= 0, ("\n\n".join(parts) if parts else None), ts


def _pi_scan(recs):
    """pi session JSONL. P1 approximation of the active branch: entries in
    file order (pi's tree/branch structure is not resolved). The boundary is
    the last `message` entry with role user; injected notices (custom_message
    delegate/shell/subagent-result entries) are other entry types, so they are
    never prompts. Text is ALL assistant text after the boundary."""
    msgs = [r for r in recs if r.get("type") == "message" and isinstance(r.get("message"), dict)]
    boundary = -1
    for i, r in enumerate(msgs):
        if r["message"].get("role") == "user":
            boundary = i
    parts, ts = [], None
    for r in msgs[boundary + 1:]:
        m = r["message"]
        if m.get("role") != "assistant":
            continue
        t = _text_blocks(m.get("content"))
        if t.strip():
            parts.append(t.strip())
            raw = r.get("timestamp", m.get("timestamp"))
            ts = parse_iso(raw) if isinstance(raw, str) else (
                raw / 1000.0 if isinstance(raw, (int, float)) and not isinstance(raw, bool) else None
            )
    return boundary >= 0, ("\n\n".join(parts) if parts else None), ts


def turn_text(provider, path):
    """All user-visible assistant text since the last real user prompt.
    -> (text or None, timestamp or None), or None when unreadable. Reads a
    256 KiB tail, then the whole file when no prompt boundary is in it."""
    scan = _claude_scan if provider == "claude" else _pi_scan
    try:
        found, text, ts = scan(_read_records(path, TAIL_BYTES))
        if not found and os.path.getsize(path) > TAIL_BYTES:
            found, text, ts = scan(_read_records(path, None))
    except OSError:
        return None
    if text is not None:
        text = clean_text(text)
    # No record timestamp stays None: the file's mtime dates the last write,
    # not this text, so it cannot prove the text is newer than an event.
    return text, ts


def binding_for(thread, host):
    best = None
    for b in thread.get("bindings", []):
        if b.get("host") == host and b.get("transcript_path"):
            best = b
    return best


def compose_show(env, thread, event, observed=None):
    """The `show` object for a thread as seen from this host (I12)."""
    status = thread.get("status")
    ev_msg = event.get("message") if event else None
    ev_trunc = bool(event.get("message_truncated")) if event else False
    tx = None
    replica = False
    if thread.get("controller") == env.host():
        b = binding_for(thread, env.host())
        if b:
            tx = turn_text(thread.get("provider"), b["transcript_path"])
    elif env.topology == "peer":
        tx = peer_light.replica_turn_text(env, thread)  # B17/B18: a thread owned elsewhere
        replica = tx is not None
    message, truncated, source, fresh = None, False, "journal", False
    if tx is not None:
        fresh = not replica  # the controller is this host and its transcript was read
        text, ts = tx
        use_tx = status not in ("awaiting", "done")
        if not use_tx and text:
            ev_t = parse_iso(event.get("occurred_at")) if event else None
            use_tx = event is None or (ts is not None and ev_t is not None and ts > ev_t)
        if use_tx:
            source = "transcript"
            message, truncated = cap_message_tail(text)
        elif status in ("awaiting", "done"):
            message, truncated = ev_msg, ev_trunc
    elif status in ("awaiting", "done"):
        message, truncated = ev_msg, ev_trunc
    shown = {
        "thread_id": thread["thread_id"],
        "status": status,
        "message": message,
        "message_truncated": bool(truncated),
        "source": source,
        "observed_at": iso(observed if observed is not None else now_ts()),
        "fresh": fresh,
    }
    if replica and source == "transcript" and tx[1] is not None:
        shown["message_at"] = iso(tx[1])
    return shown


def print_show(obj, as_json):
    if as_json:
        sys.stdout.write(jdump(obj) + "\n")
        return
    sys.stdout.write("thread: %s\nstatus: %s\nsource: %s (%s)\n" % (
        obj["thread_id"], obj["status"], obj["source"], "fresh" if obj["fresh"] else "stale"))
    if obj.get("served_by"):
        sys.stdout.write("served_by: %s%s\n" % (obj["served_by"], " (observer)" if obj.get("observer") else ""))
    for r in obj.get("recovery") or []:
        sys.stdout.write("recovery: %s (%s) %s\n" % (r["recovery_id"], r.get("side"), r.get("ref") or r.get("path") or "transcript only"))
    if obj["message"] is not None:
        sys.stdout.write("\n" + obj["message"] + ("\n" if not obj["message"].endswith("\n") else ""))
        if obj["message_truncated"]:
            sys.stdout.write("[message truncated]\n")


def cmd_show(env, args):
    tid = None
    as_json = local = False
    for a in args:
        if a == "--json":
            as_json = True
        elif a == "--local":
            local = True
        elif a.startswith("-") or tid is not None:
            return usage_error("show <id> [--json]")
        else:
            tid = a
    if tid is None or norm_uuid(tid) is None:
        return usage_error("show <id> [--json]")
    tid = norm_uuid(tid)

    if env.reads_local():
        st = Store(env)
        with st.lock():
            thread = st.load_thread(tid)
        if thread is None:
            err("unknown thread %s" % tid)
            return EX_UNKNOWN_THREAD
        event = st.find_event(thread.get("status_event_sequence"),
                              thread.get("status_event_origin") if env.topology == "peer" else None)
        shown = compose_show(env, thread, event)
        if env.topology == "peer":
            peer_sync.decorate_read(env, shown, thread)  # B12: served_by, fresh
            peer_light.decorate_show(env, shown, thread, event)  # B18: age_seconds
            rec = peer_heavy.recovery_records(env, root_id=thread.get("root_id"), thread_id=tid)  # B23
            if rec:
                shown["recovery"] = rec
        if local:
            sys.stdout.write(jdump({"show": shown, "thread": thread, "event": event}) + "\n")
        else:
            print_show(shown, as_json)
        return 0

    if local:
        err("show --local runs on the authority")
        return EX_FAIL
    rc, out, errtxt = capture_remote(env, ["show", "--local", tid])
    if rc == 255 or rc is None:
        return show_unreachable(env, tid, as_json)
    if rc != 0:
        sys.stderr.write(errtxt)
        return rc
    try:
        data = json.loads(out)
        thread = data["thread"]
        shown = data["show"]
    except (ValueError, KeyError, TypeError):
        err("unreadable answer from the authority")
        return EX_FAIL
    if thread.get("controller") == env.host():
        # The controller is this host: its transcript is local.
        shown = compose_show(env, thread, data.get("event"))
    print_show(shown, as_json)
    return 0


def show_unreachable(env, tid, as_json):
    """The authority cannot be reached from a non-authority host, so there
    is no journal here. Only a locally cached binding of this thread whose
    transcript this host can read yields text (status unknown); otherwise
    exit 6. This host being the last known controller is not verified."""
    try:
        names = os.listdir(env.p("bindings-cache"))
    except OSError:
        names = []
    for n in names:
        c = read_json(env.p("bindings-cache", n))
        if not (isinstance(c, dict) and c.get("thread_id") == tid and c.get("host") == env.host()):
            continue
        if not c.get("transcript_path") or c.get("provider") not in PROVIDERS:
            continue
        tx = turn_text(c["provider"], c["transcript_path"])
        if tx is None:
            continue
        message, truncated = cap_message_tail(tx[0])
        print_show({
            "thread_id": tid, "status": None, "message": message,
            "message_truncated": truncated, "source": "transcript",
            "observed_at": iso(now_ts()), "fresh": True, "authority_reachable": False,
        }, as_json)
        return 0
    err("authority %s unreachable and no local text for thread %s" % (env.authority, tid))
    return EX_UNREACHABLE


# ---------------------------------------------------------------------------
# 6. publisher spool: normalize and flush (I6, I7, I8)
# ---------------------------------------------------------------------------


def _raw_time(rec, path):
    """Epoch seconds of a raw record: seconds (Claude, EPOCHREALTIME or whole
    seconds) or milliseconds (pi); the file's mtime when unparsable."""
    try:
        v = float(rec.get("at"))
        return v / 1000.0 if v > 1e11 else v
    except (TypeError, ValueError):
        try:
            return os.stat(path).st_mtime
        except OSError:
            return now_ts()


def awaiting_marker(text):
    """The existing exact final marker: the last non-empty line, trimmed."""
    if not isinstance(text, str):
        return False
    lines = [ln.strip() for ln in text.split("\n")]
    lines = [ln for ln in lines if ln]
    return bool(lines) and lines[-1] == AWAITING_MARKER


_TERMINAL_TASK = {"completed", "failed", "killed", "cancelled", "canceled", "stopped", "done"}


def turn_message(provider, path, last):
    """The message of an awaiting/done event: all assistant text since the last
    prompt (turn_text); the single `last` message when the transcript is
    unreadable or empty. `last` is appended when the transcript lags behind it."""
    tx = turn_text(provider, path) if path else None
    text = tx[0] if tx else None
    if not text:
        return last
    last = last.strip() if isinstance(last, str) else ""
    return text + "\n\n" + last if last and last not in text else text


def normalize_claude(env, rec, ts):
    """Raw Claude hook record -> normalized event dict, or None (I7)."""
    hook = rec.get("hook")
    event = rec.get("event")
    if not isinstance(hook, dict):
        return None
    sid = hook.get("session_id")
    if not isinstance(sid, str) or not sid:
        return None
    tpath = hook.get("transcript_path") if isinstance(hook.get("transcript_path"), str) else None
    ev = {
        "kind": "status", "provider": "claude", "session_id": sid, "transcript_path": tpath,
        "root": root_of(env.home, hook.get("cwd")), "host": env.host(),
        "occurred_at": iso(ts), "status": None, "message": None,
    }

    def awaiting_from_transcript():
        ev["status"] = "awaiting"
        ev["message"] = turn_message("claude", tpath, None)
        return ev

    if event == "SessionStart":
        ev["kind"] = "bind"
        del ev["status"], ev["message"]
        return ev
    if event == "UserPromptSubmit":
        ev["status"] = "working"
        return ev
    if event == "PreToolUse":
        return awaiting_from_transcript() if hook.get("tool_name") == "AskUserQuestion" else None
    if event == "PostToolUse":
        if hook.get("tool_name") == "AskUserQuestion":
            ev["status"] = "working"
            return ev
        return None
    if event == "Notification":
        nt = hook.get("notification_type")
        if nt in ("elicitation_dialog", "elicitation_url_dialog"):
            return awaiting_from_transcript()
        if nt == "idle_prompt":
            ev["status"] = "done"
            ev["only_if_status"] = "working"
            return ev
        return None
    if event == "Stop":
        last = hook.get("last_assistant_message")
        last = last if isinstance(last, str) else None
        tasks = hook.get("background_tasks")
        inflight = 0
        if isinstance(tasks, list):
            for t in tasks:
                if isinstance(t, dict) and str(t.get("status") or "").lower() not in _TERMINAL_TASK:
                    inflight += 1
        if awaiting_marker(last):
            ev["status"], ev["message"] = "awaiting", turn_message("claude", tpath, last)
        elif isinstance(tasks, list) and inflight > 0:
            ev["status"] = "working"
        else:
            ev["status"], ev["message"] = "done", turn_message("claude", tpath, last)
        return ev
    return None


def normalize_pi(env, rec, ts):
    sid = rec.get("session_id")
    if not isinstance(sid, str) or not sid:
        return None
    st = rec.get("status")
    sf = rec.get("session_file") if isinstance(rec.get("session_file"), str) else None
    ev = {
        "kind": "status", "provider": "pi", "session_id": sid, "transcript_path": sf,
        "root": root_of(env.home, rec.get("cwd")), "host": env.host(),
        "occurred_at": iso(ts), "status": None, "message": None,
    }
    if st == "bind":
        ev["kind"] = "bind"
        del ev["status"], ev["message"]
        return ev
    if st not in STATUSES:
        return None
    ev["status"] = st
    if st != "working":
        ev["message"] = turn_message("pi", sf, rec["message"] if isinstance(rec.get("message"), str) else None)
    return ev


def finalize_event(ev):
    """Message cap and event id (I7). Working never carries a message."""
    if ev.get("kind") == "status":
        if ev["status"] == "working":
            ev["message"], ev["message_truncated"] = None, False
        else:
            ev["message"], ev["message_truncated"] = cap_message_tail(ev.get("message"))
    ev["event_id"] = str(uuid.uuid4())
    return ev


def spool_names(env, suffix):
    try:
        return sorted(n for n in os.listdir(env.p("spool")) if n.endswith(suffix))
    except OSError:
        return []


def normalize_spool(env):
    """Raw records -> `.evt` files, in hook order (mtime_ns, at, name)."""
    spool = env.p("spool")
    rows = []
    for n in spool_names(env, ".raw"):
        path = os.path.join(spool, n)
        try:
            stt = os.stat(path)
            with open(path, "rb") as f:
                data = f.read()
        except OSError:
            continue
        try:
            rec = json.loads(data.decode("utf-8"))
            if not isinstance(rec, dict):
                raise ValueError("not an object")
        except ValueError:
            if time.time() - stt.st_mtime < 5:
                continue  # possibly mid-write; its own process-spool follows
            append_line(env.p("spool-rejected.jsonl"), {
                "at": iso(now_ts()), "reason": "bad_raw", "name": n, "raw": data[:500].decode("utf-8", "replace")})
            with contextlib.suppress(OSError):
                os.unlink(path)
            continue
        rows.append((stt.st_mtime_ns, _raw_time(rec, path), n, path, rec))
    rows.sort(key=lambda r: (r[0], r[1], r[2]))
    last = 0
    for n in spool_names(env, ".evt"):
        with contextlib.suppress(ValueError):
            last = max(last, int(n.split("-", 1)[0]))
    for _mt, ts, n, path, rec in rows:
        try:
            if rec.get("kind") == "claude-hook":
                ev = normalize_claude(env, rec, ts)
            elif rec.get("kind") == "pi-status":
                ev = normalize_pi(env, rec, ts)
            else:
                ev = None
            if ev is not None:
                ev = finalize_event(ev)
                last = max(last + 1, time.time_ns())
                name = "%020d-%s.evt" % (last, ev["event_id"])
                write_atomic(os.path.join(spool, name), (jdump(ev) + "\n").encode("ascii"))
        except Exception as e:  # noqa: BLE001
            append_line(env.p("spool-rejected.jsonl"), {
                "at": iso(now_ts()), "reason": "normalize_error:%s" % e, "name": n})
        with contextlib.suppress(OSError):
            os.unlink(path)


def cache_path(env, rec):
    return env.p("bindings-cache", "%s--%s" % (rec["provider"], rec["session_id"]))


def flush_spool(env, send, committed=None):
    """I8: send `.evt` files in order through `send(records) -> results or
    None`. A batch ends after each bind so the events after it carry the
    epoch that bind returned. A failed send leaves the spool intact.
    `committed`, a set, collects the thread ids of committed records (the
    mirror kick, I34). -> True when the spool is drained."""
    spool = env.p("spool")
    while True:
        names = spool_names(env, ".evt")
        if not names:
            return True
        batch = []
        for n in names:
            path = os.path.join(spool, n)
            rec = read_json(path)
            if not isinstance(rec, dict):
                append_line(env.p("spool-rejected.jsonl"), {"at": iso(now_ts()), "reason": "bad_evt", "name": n})
                with contextlib.suppress(OSError):
                    os.unlink(path)
                continue
            batch.append((path, rec))
            if rec.get("kind") == "bind":
                break
        if not batch:
            continue
        for _p, rec in batch:
            if rec.get("kind") == "status" and ("thread_id" not in rec or "control_epoch" not in rec):
                c = read_json(cache_path(env, rec))
                if isinstance(c, dict) and c.get("thread_id") and _is_int(c.get("control_epoch")):
                    rec["thread_id"], rec["control_epoch"] = c["thread_id"], c["control_epoch"]
        results = send([r for _p, r in batch])
        if results is None:
            return False
        for (path, rec), res in zip(batch, results):
            if not isinstance(res, dict) or res.get("event_id") != rec.get("event_id"):
                return False
            if res.get("result") == "rejected":
                append_line(env.p("spool-rejected.jsonl"), {
                    "at": iso(now_ts()), "reason": res.get("reason"), "result": res, "event": rec})
            elif res.get("thread_id") and _is_int(res.get("control_epoch")):
                if committed is not None and res.get("result") == "committed":
                    committed.add(res["thread_id"])
                ensure_dir(env.p("bindings-cache"))
                prev = read_json(cache_path(env, rec))
                prev = prev if isinstance(prev, dict) else {}
                write_json_atomic(cache_path(env, rec), {
                    "thread_id": res["thread_id"], "control_epoch": res["control_epoch"],
                    "host": rec["host"], "provider": rec["provider"], "session_id": rec["session_id"],
                    "transcript_path": rec.get("transcript_path") or prev.get("transcript_path"),
                    "updated_at": iso(now_ts()),
                })
            with contextlib.suppress(OSError):
                os.unlink(path)
        if len(results) < len(batch):
            return False


def send_local(env):
    def send(records):
        return [ingest_one(env, r) for r in records]
    return send


def send_ssh(env):
    def send(records):
        payload = "".join(jdump(r) + "\n" for r in records)
        rc, out, _e = capture_remote(env, ["ingest"], payload, timeout=env.connect_timeout + 60)
        if rc != 0:
            return None
        results = []
        for line in out.splitlines():
            try:
                results.append(json.loads(line))
            except ValueError:
                return None
        return results
    return send


def cmd_process_spool(env):
    """Normalize raw spool records, then flush. One flusher at a time: a
    second process-spool leaves a sentinel for the holder and exits, so a
    record written during a flush is picked up without any timer."""
    private_dir(env.state)
    private_dir(env.p("spool"))
    again = env.p("flush.again")
    lockp = env.p("flush.lock")
    send = send_local(env) if env.is_authority() else send_ssh(env)
    while True:
        write_atomic(again, b"")  # announce: someone has new records
        fd = os.open(lockp, os.O_RDWR | os.O_CREAT, 0o600)
        try:
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except OSError:
                return 0  # the holder will see the sentinel
            ok = True
            committed = set()
            while ok:
                with contextlib.suppress(OSError):
                    os.unlink(again)
                normalize_spool(env)
                ok = flush_spool(env, send, committed)
                if ok and not os.path.exists(again):
                    break
            if committed:
                # I34: a status change mirrors that thread now (no process).
                with contextlib.suppress(Exception):
                    mirror_loop.kick(env, sorted(committed), "status")
            if not ok:
                with contextlib.suppress(OSError):
                    os.unlink(again)
                return 0  # spool intact; the next publish retries
        finally:
            os.close(fd)
        if not os.path.exists(again):
            return 0
        # A sentinel appeared after our last check but before unlock: go on.


# ---------------------------------------------------------------------------
# 7. ssh to the authority
# ---------------------------------------------------------------------------


def ssh_argv(env, command, keepalive=False, dest=None):
    """`dest` is the ssh destination alias; B7: peer code always names one,
    the authority topology defaults to the configured authority."""
    argv = [os.environ.get("RW_SSH_BIN") or "ssh", "-o", "BatchMode=yes",
            "-o", "ConnectTimeout=%d" % env.connect_timeout]
    if keepalive:
        argv += ["-o", "ServerAliveInterval=30", "-o", "ServerAliveCountMax=3"]
    return argv + [dest or env.authority, command]


def remote_command(args):
    """I8: the remote rw path, then `threads` and the shell-quoted args."""
    rw = os.environ.get("RW_THREADS_REMOTE_RW")
    base = shlex.quote(rw) if rw else (
        '"$(cd -P ~/.config/tmux && pwd)/local-plugins/tmux-remote-workspaces/scripts/rw"')
    return base + " threads" + "".join(" " + shlex.quote(a) for a in args)


def capture_remote(env, args, stdin_text=None, timeout=None, dest=None):
    """-> (rc, stdout, stderr); rc None on timeout/spawn failure, 255 when ssh
    could not reach the authority (or `dest`, a peer alias)."""
    try:
        p = subprocess.run(
            ssh_argv(env, remote_command(args), dest=dest), input=(stdin_text or "").encode("utf-8"),
            stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            timeout=timeout or env.connect_timeout + 30,
        )
    except (subprocess.TimeoutExpired, OSError):
        return None, "", ""
    return p.returncode, p.stdout.decode("utf-8", "replace"), p.stderr.decode("utf-8", "replace")


def relay_remote(env, args, keepalive=False, dest=None):
    """Run the command on the authority (or the peer `dest`) with this
    process's stdio; its exit code is ours. ssh's own 255 (unreachable)
    becomes exit 6."""
    try:
        proc = subprocess.Popen(ssh_argv(env, remote_command(args), keepalive, dest=dest))
    except OSError as e:
        err("cannot run ssh: %s" % e)
        return EX_UNREACHABLE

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
    if rc == 255:
        err("%s %s unreachable" % ("peer" if dest else "authority", dest or env.authority))
        return EX_UNREACHABLE
    return rc


# ---------------------------------------------------------------------------
# 8. watch (I9, I10)
# ---------------------------------------------------------------------------


class Filter:
    def __init__(self, thread_id=None, caller_tag=None, statuses=None):
        self.thread_id = thread_id
        self.caller_tag = caller_tag
        self.statuses = statuses

    def event(self, ev):
        return ((self.thread_id is None or ev.get("thread_id") == self.thread_id)
                and (self.caller_tag is None or ev.get("caller_tag") == self.caller_tag)
                and (self.statuses is None or ev.get("status") in self.statuses))

    def thread(self, t):
        return (t.get("status") is not None
                and (self.thread_id is None or t.get("thread_id") == self.thread_id)
                and (self.caller_tag is None or t.get("caller_tag") == self.caller_tag)
                and (self.statuses is None or t.get("status") in self.statuses))


def snapshot_of(t):
    return {
        "record": "snapshot", "thread_id": t["thread_id"], "status": t.get("status"),
        "status_event_sequence": t.get("status_event_sequence"), "caller_tag": t.get("caller_tag"),
        "root": t.get("root"), "controller": t.get("controller"), "control_epoch": t.get("control_epoch"),
    }


class JournalReader:
    """Reads committed events newer than a cursor, outside the lock. Only
    whole lines are consumed. A pruned journal is a new inode: rescan it."""

    def __init__(self, path, ino=None, offset=0):
        self.path, self.ino, self.off = path, ino, offset

    def read_new(self, cursor):
        try:
            stt = os.stat(self.path)
        except OSError:
            return []
        if self.ino != stt.st_ino or stt.st_size < self.off:
            self.ino, self.off = stt.st_ino, 0
        if stt.st_size == self.off:
            return []
        try:
            with open(self.path, "rb") as f:
                f.seek(self.off)
                data = f.read()
        except OSError:
            return []
        end = data.rfind(b"\n")
        if end == -1:
            return []
        self.off += end + 1
        out = []
        for line in data[:end].split(b"\n"):
            try:
                ev = json.loads(line.decode("utf-8", "replace"))
            except ValueError:
                continue
            if isinstance(ev, dict) and isinstance(ev.get("sequence"), int) and ev["sequence"] > cursor:
                out.append(ev)
        return out


def watch_run(env, flt, after, until, out):
    """Streaming watch (until is None) or blocking one-shot. -> exit code.
    Blocks only in select() with no timeout; ingest wakes it through a FIFO
    registered inside the same lock that read the state (no missed event)."""
    st = Store(env)
    waiter = None
    immediate = None
    snapshots = []
    expired = False
    try:
        with st.lock():
            if flt.thread_id is not None and st.load_thread(flt.thread_id) is None:
                err("unknown thread %s" % flt.thread_id)
                return EX_UNKNOWN_THREAD
            meta = st.meta()
            end = meta["next_sequence"] - 1
            expired = after is not None and after + 1 < meta["first_sequence"]
            if expired and until is not None:
                out.write(jdump({"record": "cursor_expired", "after": after,
                                 "first_sequence": meta["first_sequence"]}) + "\n")
                out.flush()
                return EX_EXPIRED
            if until is not None and after is None:
                t = st.load_thread(flt.thread_id)
                if t.get("status") in until:
                    immediate = (t.get("status_event_sequence"), t)
            if immediate is None:
                waiter = Waiter(st)
                try:
                    jst = os.stat(st.journal)
                    ino, size = jst.st_ino, jst.st_size
                except OSError:
                    ino, size = None, 0
                if expired:
                    snapshots = sorted((snapshot_of(t) for t in st.list_threads() if flt.thread(t)),
                                       key=lambda s: s["status_event_sequence"] or 0)
        if immediate is not None:
            ev = st.find_event(immediate[0]) or snapshot_of(immediate[1])
            out.write(jdump(ev) + "\n")
            out.flush()
            return 0

        if after is None or expired:
            cursor, reader = end, JournalReader(st.journal, ino, size)
        else:
            cursor, reader = after, JournalReader(st.journal)
        if expired:
            out.write(jdump({"record": "cursor_expired", "after": after,
                             "first_sequence": meta["first_sequence"]}) + "\n")
            for s in snapshots:
                out.write(jdump(s) + "\n")
            out.flush()

        # stdin is never read: `ssh -n` gives the remote side an immediate
        # EOF, which must not end a one-shot wait. A consumer that vanished
        # is noticed when the next write fails (BrokenPipeError below).
        while True:
            waiter.drain()  # before the read: a byte after this is not lost
            for ev in reader.read_new(cursor):
                cursor = ev["sequence"]
                if flt.event(ev):
                    out.write(jdump(ev) + "\n")
                    out.flush()
                    if until is not None:
                        return 0
            select.select([waiter.rfd], [], [])
    except (BrokenPipeError, ConnectionResetError):
        return 0
    finally:
        if waiter is not None:
            waiter.close()


def parse_watch(args, peer=False):
    tid = after = tag = statuses = until = None
    i = 0
    try:
        while i < len(args):
            a = args[i]
            if a in ("--after", "--caller-tag", "--status", "--until"):
                v = args[i + 1]
                i += 2
                if a == "--after":
                    if peer:  # B10: only an opaque cursor; decimals are authority-only
                        after = peer_store.decode_cursor(v)
                        if after is None:
                            raise ValueError
                    else:
                        after = int(v)
                        if after < 0:
                            raise ValueError
                elif a == "--caller-tag":
                    tag = v
                else:
                    lst = v.split(",")
                    if not lst or any(s not in STATUSES for s in lst):
                        raise ValueError
                    if a == "--status":
                        statuses = lst
                    else:
                        until = lst
            elif a.startswith("-") or tid is not None:
                raise ValueError
            else:
                tid = norm_uuid(a)
                if tid is None:
                    raise ValueError
                i += 1
    except (IndexError, ValueError):
        return None
    if until is not None and (tid is None or tag is not None or statuses is not None):
        return None
    return tid, after, tag, statuses, until


WATCH_USAGE = ("watch [<id>] [--after <sequence>] [--caller-tag <tag>] [--status <status>]\n"
               "       watch <id> --until <status>[,<status>...] [--after <sequence>]")


def cmd_watch(env, args):
    if args[:1] == ["--control"]:  # private duplex stream (D13); never public
        return control_plane.cmd_watch_control(env, args)
    peer = env.topology == "peer"
    p = parse_watch(args, peer)
    if p is None:
        return usage_error(WATCH_USAGE)
    tid, after, tag, statuses, until = p
    if peer:  # B10/B12: a peer streams its own merged journal with cursors
        return peer_watch.watch_run(env, Filter(tid, tag, until or statuses), after, until, sys.stdout)
    if not env.is_authority():
        return relay_remote(env, ["watch"] + args, keepalive=True)
    return watch_run(env, Filter(tid, tag, until or statuses), after, until, sys.stdout)


# ---------------------------------------------------------------------------
# 10. P2 mirror records (D9-D14, D18; docs/tasks/remote-thread-mirroring-p2-plan.md)
# ---------------------------------------------------------------------------
#
# Paths are methods on Env (section 2); this section holds the record
# builders and validators. All of it is pure: nothing here touches the disk
# except write_private_json, and nothing runs outside `shadow` (I1).
#
# Thread record: `latest_source_generation` / `latest_conversation_generation`
# stay null until a generation is promoted; then they hold generation_pointer().
# A thread's `error` field, when P2 sets it, is {code, message, at, details},
# for example code `first_generation_over_cap` with details
# {bytes, cap, contributors: [{path, bytes}]} (D10). Other thread fields are
# unchanged by P2.

SOURCE_GEN_SCHEMA = "thread-mirror-v2/source-generation"
CONV_GEN_SCHEMA = "thread-mirror-v2/conversation-generation"
MIRROR_INDEX_SCHEMA = "thread-mirror-v2/mirror-index"
GEN_VERSION = 1

GID_RE = re.compile(r"^[0-9]{20}-[0-9a-f]{8}$")
HEX64_RE = re.compile(r"^[0-9a-f]{64}$")
GITLINK_RE = re.compile(r"^(?:[0-9a-f]{40}|[0-9a-f]{64})$")
ROOT_ID_RE = re.compile(r"^[0-9]{1,20}$")
_FPRINT_RE = re.compile(r"^[A-Za-z0-9._-]{1,128}$")
SUBMODULE_STATES = ("initialized", "uninitialized")
ROOT_KINDS = ("git", "plain")


def _safe_component(value, rx):
    """A single path component that matches `rx` and is not `.`/`..`."""
    if not isinstance(value, str) or not rx.match(value) or value.strip(".") == "":
        raise ValueError("unsafe path component %r" % (value,))
    return value


def _safe_root_id(value):
    return _safe_component(value, ROOT_ID_RE)


def _safe_gid(value):
    return _safe_component(value, GID_RE)


def _safe_thread_id(value):
    if norm_uuid(value) != value:
        raise ValueError("bad thread id %r" % (value,))
    return value


def new_generation_id(ts):
    """Sorts by creation time: 20-digit nanoseconds, then 8 hex of entropy."""
    return "%020d-%s" % (int(ts * 1e9), uuid.uuid4().hex[:8])


def _iso_or_str(v):
    if isinstance(v, (int, float)) and not isinstance(v, bool):
        return iso(v)
    return v


def _sorted_unique(v):
    if v is None:
        return []
    return sorted(set(v))


def _take(fields, allowed, what):
    unknown = sorted(set(fields) - set(allowed))
    if unknown:
        raise TypeError("%s: unknown field(s) %s" % (what, ", ".join(unknown)))


_SOURCE_REQUIRED = (
    "generation_id", "root", "root_id", "root_kind", "source_host", "thread_id",
    "control_epoch", "worktree_lock", "created_at", "content_fingerprint",
    "manifest_fingerprint", "byte_count",
)
_SOURCE_OPTIONAL = (
    "base_generation", "submodules", "excluded_present", "lfs", "payload", "complete_hosts",
)


def source_generation_record(**fields):
    """A source generation record (version 1). Missing required fields are
    left null and reported by validate_generation_record; an unknown field
    raises TypeError. `created_at` may be epoch seconds or an RFC 3339 string.
    excluded_present and complete_hosts are stored sorted and unique."""
    _take(fields, _SOURCE_REQUIRED + _SOURCE_OPTIONAL, "source_generation_record")
    g = fields.get
    lfs = g("lfs")
    return {
        "schema": SOURCE_GEN_SCHEMA,
        "version": GEN_VERSION,
        "generation_id": g("generation_id"),
        "root": g("root"),
        "root_id": g("root_id"),
        "root_kind": g("root_kind"),
        "source_host": g("source_host"),
        "thread_id": g("thread_id"),
        "control_epoch": g("control_epoch"),
        "worktree_lock": g("worktree_lock"),
        "created_at": _iso_or_str(g("created_at")),
        "content_fingerprint": g("content_fingerprint"),
        "manifest_fingerprint": g("manifest_fingerprint"),
        "byte_count": g("byte_count"),
        "base_generation": g("base_generation"),
        "submodules": [dict(x) if isinstance(x, dict) else x for x in (g("submodules") or [])],
        "excluded_present": _sorted_unique(g("excluded_present")),
        "lfs": dict(lfs) if isinstance(lfs, dict) else {"pointer_files": 0, "unsmudged": False},
        "payload": dict(g("payload") or {}),
        "complete_hosts": _sorted_unique(g("complete_hosts")),
    }


_CONV_REQUIRED = (
    "generation_id", "thread_id", "provider", "binding", "source_host",
    "control_epoch", "created_at", "content_fingerprint",
)
_CONV_OPTIONAL = ("payload", "complete_hosts")


def conversation_generation_record(**fields):
    """A conversation generation record (version 1); same conventions as
    source_generation_record. `binding` is {host, provider, session_id,
    transcript_path}."""
    _take(fields, _CONV_REQUIRED + _CONV_OPTIONAL, "conversation_generation_record")
    g = fields.get
    b = g("binding")
    return {
        "schema": CONV_GEN_SCHEMA,
        "version": GEN_VERSION,
        "generation_id": g("generation_id"),
        "thread_id": g("thread_id"),
        "provider": g("provider"),
        "binding": dict(b) if isinstance(b, dict) else b,
        "source_host": g("source_host"),
        "control_epoch": g("control_epoch"),
        "created_at": _iso_or_str(g("created_at")),
        "content_fingerprint": g("content_fingerprint"),
        "payload": dict(g("payload") or {}),
        "complete_hosts": _sorted_unique(g("complete_hosts")),
    }


def _is_int(v):
    return isinstance(v, int) and not isinstance(v, bool)


def _rel_path_ok(v):
    return (
        isinstance(v, str) and v != "" and not v.startswith("/")
        and ".." not in v.split("/") and "\x00" not in v
    )


def _hosts_problems(name, v, out):
    if not isinstance(v, list) or not all(isinstance(h, str) and HOST_RE.match(h) for h in v):
        out.append("%s: must be a list of host aliases" % name)
    elif v != sorted(set(v)):
        out.append("%s: must be sorted and unique" % name)


def _payload_problems(v, out):
    if not isinstance(v, dict):
        out.append("payload: must be an object")
        return
    for k, h in v.items():
        if not isinstance(k, str) or "\x00" in k or k.startswith("/") \
                or any(part in ("", ".", "..") for part in k.split("/")):
            out.append("payload: unsafe name %r" % (k,))
        if not isinstance(h, str) or not HEX64_RE.match(h):
            out.append("payload[%s]: not a sha256 hex" % (k,))


def _common_problems(rec, out):
    gid = rec.get("generation_id")
    if not isinstance(gid, str) or not GID_RE.match(gid):
        out.append("generation_id: bad format")
    tid = rec.get("thread_id")
    if norm_uuid(tid) != tid or tid is None:
        out.append("thread_id: not a canonical uuid")
    sh = rec.get("source_host")
    if not isinstance(sh, str) or not HOST_RE.match(sh) or sh.strip(".") == "":
        out.append("source_host: bad host alias")
    ce = rec.get("control_epoch")
    if not _is_int(ce) or ce < 0:
        out.append("control_epoch: must be a non-negative integer")
    ca = rec.get("created_at")
    if not isinstance(ca, str) or parse_iso(ca) is None:
        out.append("created_at: must be an RFC 3339 string")
    cf = rec.get("content_fingerprint")
    if not isinstance(cf, str) or not HEX64_RE.match(cf):
        out.append("content_fingerprint: not a sha256 hex")
    _payload_problems(rec.get("payload"), out)
    _hosts_problems("complete_hosts", rec.get("complete_hosts"), out)


def validate_generation_record(rec):
    """-> list of problems; empty means valid. Checks the schema and version,
    required keys and types, path-safe ids and 64-hex hashes. Never raises."""
    if not isinstance(rec, dict):
        return ["record: not an object"]
    out = []
    schema = rec.get("schema")
    if rec.get("version") != GEN_VERSION or not _is_int(rec.get("version")):
        out.append("version: must be %d" % GEN_VERSION)
    if schema == SOURCE_GEN_SCHEMA:
        required = _SOURCE_REQUIRED + _SOURCE_OPTIONAL
    elif schema == CONV_GEN_SCHEMA:
        required = _CONV_REQUIRED + _CONV_OPTIONAL
    else:
        return out + ["schema: unknown %r" % (schema,)]
    for k in required:
        if k not in rec:
            out.append("%s: missing" % k)
    if out and any(x.endswith(": missing") for x in out):
        return out
    _common_problems(rec, out)
    if schema == SOURCE_GEN_SCHEMA:
        _source_problems(rec, out)
    else:
        _conversation_problems(rec, out)
    return out


def _source_problems(rec, out):
    if not _rel_path_ok(rec["root"]):
        out.append("root: must be a home-relative path")
    rid = rec["root_id"]
    if not isinstance(rid, str) or not ROOT_ID_RE.match(rid):
        out.append("root_id: must be digits")
    if rec["root_kind"] not in ROOT_KINDS:
        out.append("root_kind: must be git or plain")
    wl = rec["worktree_lock"]
    if not isinstance(wl, str) or not ROOT_ID_RE.match(wl):
        out.append("worktree_lock: must be a lock id (digits)")
    mf = rec["manifest_fingerprint"]
    if not isinstance(mf, str) or not HEX64_RE.match(mf):
        out.append("manifest_fingerprint: not a sha256 hex")
    bc = rec["byte_count"]
    if not _is_int(bc) or bc < 0:
        out.append("byte_count: must be a non-negative integer")
    bg = rec["base_generation"]
    if bg is not None and (not isinstance(bg, str) or not GID_RE.match(bg)):
        out.append("base_generation: must be null or a generation id")
    sm = rec["submodules"]
    if not isinstance(sm, list):
        out.append("submodules: must be a list")
    else:
        for i, x in enumerate(sm):
            if not isinstance(x, dict):
                out.append("submodules[%d]: not an object" % i)
                continue
            if not _rel_path_ok(x.get("path")):
                out.append("submodules[%d].path: bad path" % i)
            if x.get("state") not in SUBMODULE_STATES:
                out.append("submodules[%d].state: bad state" % i)
            gl = x.get("gitlink")
            if not isinstance(gl, str) or not GITLINK_RE.match(gl):
                out.append("submodules[%d].gitlink: not an object id" % i)
            fp = x.get("fingerprint")
            if not (isinstance(fp, str) and HEX64_RE.match(fp)) and not (
                fp is None and x.get("state") == "uninitialized"
            ):
                out.append("submodules[%d].fingerprint: not a sha256 hex" % i)
    ex = rec["excluded_present"]
    if not isinstance(ex, list) or not all(_rel_path_ok(x) for x in ex):
        out.append("excluded_present: must be a list of relative paths")
    elif ex != sorted(set(ex)):
        out.append("excluded_present: must be sorted and unique")
    lfs = rec["lfs"]
    if not (
        isinstance(lfs, dict) and _is_int(lfs.get("pointer_files")) and lfs["pointer_files"] >= 0
        and isinstance(lfs.get("unsmudged"), bool)
    ):
        out.append("lfs: must be {pointer_files:int, unsmudged:bool}")


def _conversation_problems(rec, out):
    prov = rec["provider"]
    if prov not in PROVIDERS:
        out.append("provider: unknown")
    b = rec["binding"]
    if not isinstance(b, dict):
        out.append("binding: must be an object")
        return
    bh = b.get("host")
    if not isinstance(bh, str) or not HOST_RE.match(bh):
        out.append("binding.host: bad host alias")
    if b.get("provider") != prov:
        out.append("binding.provider: must equal provider")
    sid = b.get("session_id")
    if not isinstance(sid, str) or not SESSION_RE.match(sid) or sid.strip(".") == "":
        out.append("binding.session_id: unsafe")
    tp = b.get("transcript_path")
    if tp is not None and not isinstance(tp, str):
        out.append("binding.transcript_path: must be a string or null")


def generation_pointer(rec):
    """The summary kept in a thread's latest_source_generation /
    latest_conversation_generation once a generation is promoted."""
    return {
        "generation_id": rec["generation_id"],
        "created_at": rec["created_at"],
        "content_fingerprint": rec["content_fingerprint"],
        "source_host": rec["source_host"],
        "control_epoch": rec["control_epoch"],
        "complete_hosts": list(rec["complete_hosts"]),
    }


def current_pointer(rec, ts):
    """The body of current.json beside a mirror's generations/."""
    return {
        "generation_id": rec["generation_id"],
        "promoted_at": iso(ts),
        "control_epoch": rec["control_epoch"],
        "content_fingerprint": rec["content_fingerprint"],
    }


def mirror_index_record(kind, key, ts=None):
    """An empty authority/mirror-index record for a root (key = root_id) or a
    conversation (key = thread_id)."""
    return {
        "schema": MIRROR_INDEX_SCHEMA,
        "version": GEN_VERSION,
        "kind": kind,
        "key": key,
        "current": None,
        "generations": {},
        "rejected": [],
        "updated_at": iso(ts) if ts is not None else None,
    }


def mirror_index_entry(rec):
    """The per-generation metadata kept in a mirror-index record."""
    return {
        "created_at": rec["created_at"],
        "complete_hosts": list(rec["complete_hosts"]),
        "base_generation": rec.get("base_generation"),
        "control_epoch": rec["control_epoch"],
    }


def validate_mirror_index(rec):
    """-> list of problems for a mirror-index record; empty means valid."""
    if not isinstance(rec, dict):
        return ["record: not an object"]
    out = []
    if rec.get("schema") != MIRROR_INDEX_SCHEMA:
        out.append("schema: unknown")
    if rec.get("version") != GEN_VERSION or not _is_int(rec.get("version")):
        out.append("version: must be %d" % GEN_VERSION)
    kind, key = rec.get("kind"), rec.get("key")
    if kind == "root":
        if not isinstance(key, str) or not ROOT_ID_RE.match(key):
            out.append("key: root_id must be digits")
    elif kind == "conversation":
        if norm_uuid(key) != key or key is None:
            out.append("key: thread_id must be a canonical uuid")
    else:
        out.append("kind: must be root or conversation")
    cur = rec.get("current")
    if cur is not None and (not isinstance(cur, str) or not GID_RE.match(cur)):
        out.append("current: must be null or a generation id")
    gens = rec.get("generations")
    if not isinstance(gens, dict):
        out.append("generations: must be an object")
    else:
        for gid, e in gens.items():
            if not GID_RE.match(gid) or not isinstance(e, dict):
                out.append("generations[%s]: bad entry" % gid)
                continue
            if not isinstance(e.get("created_at"), str):
                out.append("generations[%s].created_at: must be a string" % gid)
            _hosts_problems("generations[%s].complete_hosts" % gid, e.get("complete_hosts"), out)
            bg = e.get("base_generation")
            if bg is not None and (not isinstance(bg, str) or not GID_RE.match(bg)):
                out.append("generations[%s].base_generation: bad" % gid)
            if not _is_int(e.get("control_epoch")):
                out.append("generations[%s].control_epoch: must be an integer" % gid)
        if isinstance(cur, str) and cur not in gens:
            out.append("current: not among generations")
    rj = rec.get("rejected")
    if not isinstance(rj, list):
        out.append("rejected: must be a list")
    else:
        for i, x in enumerate(rj):
            if not (isinstance(x, dict) and isinstance(x.get("generation_id"), str)
                    and isinstance(x.get("reason"), str) and isinstance(x.get("at"), str)):
                out.append("rejected[%d]: must be {generation_id, reason, at}" % i)
    ua = rec.get("updated_at")
    if ua is not None and not isinstance(ua, str):
        out.append("updated_at: must be a string or null")
    return out


def write_private_json(path, obj):
    """Atomic JSON write: directories this call creates are 0700 whatever the
    umask, the file is 0600."""
    missing = []
    d = os.path.dirname(os.path.abspath(path))
    while d and not os.path.isdir(d):
        missing.append(d)
        parent = os.path.dirname(d)
        if parent == d:
            break
        d = parent
    for m in reversed(missing):
        with contextlib.suppress(FileExistsError):
            os.mkdir(m, 0o700)
        os.chmod(m, 0o700)
    private_dir(os.path.dirname(os.path.abspath(path)))
    write_json_atomic(path, obj)


# ---------------------------------------------------------------------------
# 11. command line
# ---------------------------------------------------------------------------

USAGE = """\
usage: rw threads <command> [args...]

commands:
  whoami [--json]
      This host's alias, the authority, the mode, and whether this host
      is the authority.
  watch [<id>] [--after <seq>] [--caller-tag <tag>] [--status <status>]
      Stream committed status events as JSON lines until killed.
  watch <id> --until <status>[,<status>...] [--after <seq>]
      Block until the thread's status matches; print that one event.
  show <id> [--json]
      Latest user-visible assistant text, its source and freshness.
  pin <id> | unpin <id>
      Retention only; neither takes control nor starts an agent.
  mode [off|shadow|control] [--json]
      Show this host's mode and where it comes from, or set it with a
      host-local override (works in every mode; config.json is untouched).
  subscribe <id>|--all --until <status>[,<status>...] --url-file <file>|-
            [--tag <opaque>] [--ttl <seconds>] [--after <seq>]
      Register a one-shot wake-up for the on_status command; it is consumed
      when it fires or when its TTL ends. Prints armed or matched JSON.
  unsubscribe <subscription-id>
      Withdraw a registration.
  mirror-rules <root> [--json]            (internal, local, read-only)
      The merged mirror-ignore rules for a root and the entries they match.
  eligibility <root> [--json]             (internal)
      Whether a root is mirrored or status-only (never_mirror).
  mirror-now <id> --allow-size            (internal)
      Confirm a first generation over the size cap; never takes control.
  list [--json] [--host <alias>] [--root <path>] [--status <status>]
      One row per thread, from the authority.
  peer-init <alias>                       (peer topology)
      Persist this host's immutable host ID from the roster entry <alias>.
  peer-doctor [--json] [--local]          (peer topology)
      Roster, identity and membership checks, and each peer's fingerprint.
  peer-digest | peer-exchange | peer-sync [--peer <alias>]   (peer topology)
      Anti-entropy: print this peer's digest, answer an exchange, or run
      digest + exchange against every reachable peer.
  start --root <dir> --provider claude|pi [--worker <alias>] [--caller-tag <tag>]
        --prompt-file <file>|-            (peer topology)
      Create a thread and launch the provider in a detached tmux session.
  send <id> --prompt-file <file>|-        (peer topology)
      Paste a follow-up prompt into the thread's pane on its owner.
  peer-sandbox init --state <dir> --peers <alias>=<host_id>:<role>,... [--self <alias>]
      Write a separate namespace (config.json, rw wrapper) for live peer tests.
  light-pass [--root <dir>]... [--full] [--due] [--json]   (peer topology)
      Scan this host's owned roots into file maps and index the transcripts
      of open owned threads (B16, B17).
  observer-feed [--cursor <c>] [--have-stdin] [--once]   (peer topology, peers)
      Stream the observer projection: threads, root claims, events, file
      maps and raw transcripts; never subscriptions or file contents (B18).
  observer-follow [--once] [--status [--json]]   (peer topology, observers)
      Keep one observer-feed open to every peer and store what arrives.
  roots [--json] | roots add <dir>        (peer topology)
      The root registry: owner, latest checkpoint, holders, map age. `add`
      admits a plain or git folder with no thread (it mirrors to every peer).
  take <id>|--root <dir> [--to <alias>] [--when now] [--force]   (peer topology)
      Move a thread (or a thread-less root) to a peer. A reachable owner
      releases it cleanly; an unreachable one prints the exposure report and
      exits 2 until --force (a `working` last status also needs --when now).
  peer-loop [--tmux-server-pid <pid>] [--once] | peer-up   (peer topology)
      The per-peer daemon: replication, heavy mirroring, checkpoints.
  client [--tmux-server-pid <pid>]
      Internal: the laptop's control-stream client (spool flush, heartbeat,
      feed.json). Non-authority hosts only.
  snapshot-source <id> [--allow-size]     (internal, controller host)
      Capture the thread's root as an atomic source generation.
  materialize-source <root_id> --dest <dir>   (internal proof seam)
      Rebuild the local current generation into an explicit sandbox dir.
  source-status --root-id <rid> | --thread <id>   (internal, authority)
      Current generation summary, size confirmation and held objects.
  record-source-error <id>                (internal, authority)
      Set the thread's error from JSON (or null) on stdin.
  mirror-loop [--tmux-server-pid <pid>] [--once]   (internal)
      The per-host mirror scheduler: conversation and source generations,
      pulls on non-authority hosts, archive seed, retention.
  mirror-kick [--thread <id>]... [--reason <reason>]   (internal)
      Ask this host's mirror loop for a pass now; never blocks.
  prune-mirrors [--now <epoch>] [--json]  (internal)
      Retention: remove non-current mirror generations and unreferenced
      objects of threads and roots outside retention.

exit codes: 0 ok, 1 failure, 6 authority unreachable, 7 mode off or not
  built, 10 one-shot cursor expired, 44 unknown thread, 64 usage.
"""


def usage_error(msg):
    err("usage: " + msg)
    return EX_USAGE


def cmd_whoami(env, args):
    as_json = False
    for a in args:
        if a == "--json":
            as_json = True
        else:
            return usage_error("whoami [--json]")
    info = {"host": env.host(), "authority": env.authority, "mode": env.mode,
            "is_authority": env.is_authority()}
    if env.topology == "peer":
        info.update(peer_config.whoami_fields(env))
    if as_json:
        sys.stdout.write(jdump(info) + "\n")
    else:
        sys.stdout.write("host: %s\nauthority: %s\nmode: %s\nis_authority: %s\n" % (
            info["host"], info["authority"], info["mode"], "yes" if info["is_authority"] else "no"))
    return 0


MODE_USAGE = "mode [off|shadow|control] [--json]"


def _v2_pid(path):
    """The pid in a v2 pid file when that process is still an rwthreads
    process (a recycled pid is never signalled), else None."""
    try:
        with open(path) as f:
            pid = int(f.read().strip())
    except (OSError, ValueError):
        return None
    if pid <= 0 or pid == os.getpid():
        return None
    try:
        out = subprocess.run(["ps", "-o", "command=", "-p", str(pid)], stdin=subprocess.DEVNULL,
                             stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=5).stdout
    except (OSError, subprocess.TimeoutExpired):
        return None
    return pid if b"rwthreads.py" in out else None


def stop_v2_processes(env):
    """I32: SIGTERM this host's client and mirror loop (their pid files).
    -> the pids signalled."""
    pids = []
    for path in (os.path.join(env.client_dir(), "pid"), os.path.join(env.mirror_loop_dir(), "pid"),
                 os.path.join(env.p("peer-loop"), "pid")):
        pid = _v2_pid(path)
        if pid is None:
            continue
        with contextlib.suppress(OSError):
            os.kill(pid, signal.SIGTERM)
            pids.append(pid)
    return pids


def run_threads_launch():
    """scripts/threads-launch.sh, which starts the client and mirror loop in
    shadow and removes a stale feed.json otherwise. Best effort, bounded."""
    script = os.environ.get("RW_THREADS_LAUNCH_SCRIPT") or os.path.join(PLUGIN_DIR, "scripts", "threads-launch.sh")
    try:
        subprocess.run(["bash", script], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                       stderr=subprocess.DEVNULL, timeout=30)
    except (OSError, subprocess.TimeoutExpired):
        return False
    return True


def mode_info(env):
    return {"mode": env.mode, "source": env.mode_source, "config_mode": env.config_mode,
            "override_path": env.mode_override_path(), "config_path": env.config_path}


def print_mode(info, as_json):
    if as_json:
        sys.stdout.write(jdump(info) + "\n")
        return
    src = info["source"]
    if src == "override":
        src = "override (%s)" % info["override_path"]
    sys.stdout.write("mode: %s\nsource: %s\nconfig.json: %s\n" % (info["mode"], src, info["config_mode"]))


def cmd_mode(env, args):
    """I32. `rw threads mode` shows the mode; `rw threads mode <m>` sets this
    host's override. Runs in every mode and never edits config.json. Setting
    the mode the config already names removes the override, so the tracked
    default leaves no file behind."""
    as_json = False
    target = None
    for a in args:
        if a == "--json":
            as_json = True
        elif a in MODES and target is None:
            target = a
        else:
            return usage_error(MODE_USAGE)
    if target is None:
        print_mode(mode_info(env), as_json)
        return 0
    if target == "control":
        err("control mode is not built yet (P3)")
        return EX_MODE
    if env.mode == "control":
        err("leaving control needs the safe rollback first (P3, not built): "
            "materialize the latest owner state, then edit %s by hand" % (
                env.mode_override_path() if env.mode_source == "override" else env.config_path))
        return EX_MODE
    path = env.mode_override_path()
    if target == env.config_mode:
        with contextlib.suppress(FileNotFoundError):
            os.unlink(path)
    else:
        private_dir(env.state)
        write_atomic(path, (target + "\n").encode("ascii"))
    before = env.mode
    env.mode, env.mode_override = target, (None if target == env.config_mode else target)
    env.mode_source = "override" if env.mode_override else "config"
    stopped = stop_v2_processes(env) if target == "off" else []
    launched = run_threads_launch()
    info = dict(mode_info(env), previous=before, stopped_pids=stopped, launch_ran=launched)
    print_mode(info, as_json)
    if not as_json and before != target:
        sys.stdout.write("note: every host reads its own mode; set the same on the other host "
                         "(the authority needs it for shadow to collect anything)\n")
    return 0


def cmd_ingest(env, args):
    if args:
        return usage_error("ingest")
    if not env.is_authority():
        err("ingest runs on the authority")
        return EX_FAIL
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            rec = json.loads(line)
        except ValueError:
            res = {"event_id": None, "result": "rejected", "reason": "bad_json"}
        else:
            res = ingest_one(env, rec if isinstance(rec, dict) else {})
        sys.stdout.write(jdump(res) + "\n")
        sys.stdout.flush()
    return 0


def cmd_pin(env, args, pinned):
    name = "pin" if pinned else "unpin"
    if len(args) != 1 or norm_uuid(args[0]) is None:
        return usage_error("%s <id>" % name)
    if env.topology == "peer":
        # B12: a thread mutation runs on the winning owner.
        routed = peer_sync.route_thread_mutation(env, norm_uuid(args[0]), [name] + args)
        if routed is not None:
            return routed
    elif not env.is_authority():
        return relay_remote(env, [name] + args)
    tid = norm_uuid(args[0])
    st = Store(env)
    with st.lock():
        t = st.load_thread(tid)
        if t is None:
            err("unknown thread %s" % tid)
            return EX_UNKNOWN_THREAD
        t["pinned"] = pinned
        st.save_thread(t)
    sys.stdout.write("%s %s\n" % ("pinned" if pinned else "unpinned", tid))
    return 0


def cmd_prune_journal(env, args):
    keep = env.recent_days * 86400
    if args:
        if len(args) != 2 or args[0] != "--older-than-seconds":
            return usage_error("prune-journal [--older-than-seconds N]")
        try:
            keep = float(args[1])
        except ValueError:
            return usage_error("prune-journal [--older-than-seconds N]")
    if not env.is_authority():
        err("prune-journal runs on the authority")
        return EX_FAIL
    st = Store(env)
    with st.lock():
        meta = st.meta()
        prune_locked(env, st, meta, keep)
        st.save_meta(meta)
    return 0


def cmd_reconcile_mirrors(env, args):
    """Internal: crash recovery for staging and generation pointers."""
    if args:
        return usage_error("reconcile-mirrors")
    sys.stdout.write(jdump(mirror_store.reconcile(env, env.is_authority())) + "\n")
    return 0


def main(argv):
    os.umask(0o077)  # every state file 0600, every directory 0700
    env = Env()
    if argv and argv[0] == "mode":
        return cmd_mode(env, argv[1:])  # I32: the one command outside the gate
    if argv and argv[0] == "peer-sandbox":
        return peer_start.cmd_peer_sandbox(env, argv[1:])  # B26: writes a sandbox, reads nothing live
    code = gate(env)
    if code is not None:
        return code
    if not argv:
        sys.stderr.write(USAGE)
        return EX_USAGE
    if argv[0] in ("-h", "--help", "help"):
        sys.stdout.write(USAGE)
        return 0
    # Exit through `finally` blocks (FIFO cleanup); relay_remote replaces these.
    for sig in (signal.SIGTERM, signal.SIGHUP):
        signal.signal(sig, lambda _s, _f: sys.exit(143))
    if env.topology == "peer":
        # B1-B6, B12: roster, identity, role refusals and peer-only commands.
        done, rc, argv = peer_cli.pre_dispatch(env, argv)
        if done:
            return rc
    cmd, args = argv[0], argv[1:]
    if cmd == "whoami":
        return cmd_whoami(env, args)
    if cmd == "watch":
        return cmd_watch(env, args)
    if cmd == "show":
        return cmd_show(env, args)
    if cmd == "list":
        return control_plane.cmd_list(env, args)
    if cmd == "client":
        return control_plane.cmd_client(env, args)
    if cmd == "pin":
        return cmd_pin(env, args, True)
    if cmd == "unpin":
        return cmd_pin(env, args, False)
    if cmd == "ingest":
        return cmd_ingest(env, args)
    if cmd == "process-spool":
        return cmd_process_spool(env)
    if cmd == "run-hook":
        return cmd_run_hook(env, args)
    if cmd == "prune-journal":
        return cmd_prune_journal(env, args)
    if cmd == "receive-generation":
        return mirror_transport.cmd_receive_generation(env, args)
    if cmd == "fetch-generation":
        return mirror_transport.cmd_fetch_generation(env, args)
    if cmd == "mark-complete":
        return mirror_transport.cmd_mark_complete(env, args)
    if cmd == "reconcile-mirrors":
        return cmd_reconcile_mirrors(env, args)
    if cmd == "mirror-loop":
        return mirror_loop.cmd_mirror_loop(env, args)
    if cmd == "mirror-kick":
        return mirror_loop.cmd_mirror_kick(env, args)
    if cmd == "subscribe":
        return subscriptions.cmd_subscribe(env, args)
    if cmd == "unsubscribe":
        return subscriptions.cmd_unsubscribe(env, args)
    if cmd == "prune-mirrors":
        return mirror_loop.cmd_prune_mirrors(env, args)
    if cmd == "mirror-rules":
        return mirror_rules.cmd_mirror_rules(env, args)
    if cmd == "eligibility":
        return mirror_rules.cmd_eligibility(env, args)
    if cmd == "mirror-now":
        return mirror_rules.cmd_mirror_now(env, args)
    if cmd == "archive-seed":
        return mirror_conv.cmd_archive_seed(env, args)
    if cmd == "archive-status":
        return mirror_conv.cmd_archive_status(env, args)
    if cmd == "archive-import":
        return mirror_conv.cmd_archive_import(env, args)
    if cmd == "snapshot-conversation":
        return mirror_conv.cmd_snapshot_conversation(env, args)
    if cmd == "conversation-meta":
        return mirror_conv.cmd_conversation_meta(env, args)
    if cmd == "materialize-conversation":
        return mirror_conv.cmd_materialize_conversation(env, args)
    if cmd == "snapshot-source":
        return mirror_source.cmd_snapshot_source(env, args)
    if cmd == "materialize-source":
        return mirror_source.cmd_materialize_source(env, args)
    if cmd == "source-status":
        return mirror_source.cmd_source_status(env, args)
    if cmd == "record-source-error":
        return mirror_source.cmd_record_source_error(env, args)
    err("unknown command: %s" % cmd)
    sys.stderr.write(USAGE)
    return EX_USAGE


def _finish(code):
    """Flush stdout; a consumer that closed the pipe is not an error."""
    try:
        sys.stdout.flush()
    except (BrokenPipeError, OSError):
        os.dup2(os.open(os.devnull, os.O_WRONLY), 1)
    return code


_bind_siblings()

if __name__ == "__main__":
    try:
        sys.exit(_finish(main(sys.argv[1:])))
    except KeyboardInterrupt:
        sys.exit(130)
    except BrokenPipeError:
        sys.exit(_finish(0))
