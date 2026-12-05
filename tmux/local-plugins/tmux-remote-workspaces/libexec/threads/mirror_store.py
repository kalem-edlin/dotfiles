"""mirror_store -- immutable generation promotion and authority registration (P2).

Shared by source generations (mirror_source.py) and conversation generations.
Plan: docs/tasks/remote-thread-mirroring-p2-plan.md, "State layout and
generation records". The rules this module enforces:

- A generation is received into a unique staging directory under
  `mirrors/staging/`, which is never resumable and never counted complete.
- Every declared payload file is hashed and compared before promotion; a
  caller-supplied `validate(staging)` reconstructs the generation in a
  disposable root before promotion and raises on any mismatch.
- Promotion is: rename staging to `generations/<gid>` (same filesystem),
  then register (authority mirror-index and thread pointer, under the
  authority lock, after the controller/epoch/worktree-lock check), then
  atomically replace `current.json`. A crash before the rename leaves only
  staging; a crash after it leaves an unregistered directory that
  `reconcile()` removes; a crash after registration leaves `current.json`
  one generation behind, which `reconcile()` repairs from the index.
- A payload whose controller, epoch or worktree lock is no longer current is
  moved under `rejected/` with its reason and never becomes current.
- Registration never wakes journal watchers and never runs the on-status
  hook. It bumps the private control revision when the store has one.

`rt` is the rwthreads module, injected by rwthreads.py
(`mirror_store.rt = sys.modules[__name__]`), so this module never imports
the script a second time.
"""

from __future__ import annotations

import contextlib
import hashlib
import os
import re
import shutil
import uuid
from typing import Any

rt: Any = None  # injected by rwthreads.py

KINDS = ("root", "conversation")
RECORD_NAME = "generation.json"
_PREFIX = {"root": "source", "conversation": "conversation"}
_GID_RE = re.compile(r"^[0-9]{20}-[0-9a-f]{8}$")
_STAGING_RE = re.compile(r"^(root|conversation)-([^-]+(?:-[^-]+)*)-(\d+)-([0-9a-f]{8})$")


class PromotionError(Exception):
    """A candidate that must not become current. `reason` is a short slug."""

    def __init__(self, reason, detail=""):
        super().__init__("%s%s" % (reason, (": " + detail) if detail else ""))
        self.reason = reason
        self.detail = detail


# ---------------------------------------------------------------------------
# hashing and paths
# ---------------------------------------------------------------------------


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def safe_relpath(rel):
    """A payload name: relative, no `..`, no empty parts, no NUL."""
    if not isinstance(rel, str) or not rel or "\0" in rel or rel.startswith("/"):
        return False
    parts = rel.split("/")
    return all(p not in ("", ".", "..") for p in parts)


def hash_payload(directory):
    """{relpath: sha256} of every regular file under directory, except the
    record itself. Raises PromotionError on a symlink or special file."""
    out = {}
    for dirpath, dirnames, filenames in os.walk(directory):
        dirnames.sort()
        for name in sorted(filenames) + [d for d in dirnames if os.path.islink(os.path.join(dirpath, d))]:
            full = os.path.join(dirpath, name)
            rel = os.path.relpath(full, directory)
            if rel == RECORD_NAME:
                continue
            if os.path.islink(full) or not os.path.isfile(full):
                raise PromotionError("payload_not_regular", rel)
            out[rel] = sha256_file(full)
    return out


def key_of(kind, record):
    return record["root_id"] if kind == "root" else record["thread_id"]


def base_dir(env, kind, key):
    return env.mirror_root_dir(key) if kind == "root" else env.mirror_conv_dir(key)


def index_path(env, kind, key):
    sub = "roots" if kind == "root" else "conversations"
    return os.path.join(env.authority_dir(), "mirror-index", sub, key + ".json")


def _kind(kind):
    if kind not in KINDS:
        raise ValueError("kind must be root or conversation")
    return kind


# ---------------------------------------------------------------------------
# staging
# ---------------------------------------------------------------------------


def new_staging(env, kind, key):
    """A fresh private staging directory on the mirrors filesystem."""
    _kind(kind)
    rt.private_dir(env.p("mirrors"))
    sdir = env.staging_dir()
    rt.private_dir(sdir)
    path = os.path.join(sdir, "%s-%s-%d-%s" % (kind, key, os.getpid(), uuid.uuid4().hex[:8]))
    os.mkdir(path, 0o700)
    return path


def discard(path):
    with contextlib.suppress(OSError):
        shutil.rmtree(path)


def check_payload(record, staging):
    """Problems that block promotion, as a list of strings (empty = ok)."""
    problems = list(rt.validate_generation_record(record))
    if problems:
        return problems
    declared = record.get("payload") or {}
    for rel in declared:
        if not safe_relpath(rel):
            problems.append("unsafe payload name %r" % rel)
    if problems:
        return problems
    try:
        actual = hash_payload(staging)
    except PromotionError as e:
        return [str(e)]
    except OSError as e:
        return ["unreadable staging: %s" % e]
    for rel in sorted(set(declared) | set(actual)):
        if rel not in actual:
            problems.append("missing payload %s" % rel)
        elif rel not in declared:
            problems.append("undeclared payload %s" % rel)
        elif actual[rel] != declared[rel]:
            problems.append("hash mismatch %s" % rel)
    return problems


def write_record(staging, record):
    rt.write_json_atomic(os.path.join(staging, RECORD_NAME), record)


# ---------------------------------------------------------------------------
# local promotion steps
# ---------------------------------------------------------------------------


def _rename_into_place(env, kind, record, staging):
    key = key_of(kind, record)
    base = base_dir(env, kind, key)
    gens = os.path.join(base, "generations")
    rt.private_dir(base)
    rt.private_dir(gens)
    final = os.path.join(gens, record["generation_id"])
    if os.path.lexists(final):
        raise PromotionError("generation_exists", record["generation_id"])
    write_record(staging, record)
    rt.fault_point(_PREFIX[kind] + ".rename")
    os.rename(staging, final)
    return final


def _write_current(env, kind, record):
    base = base_dir(env, kind, key_of(kind, record))
    rt.fault_point(_PREFIX[kind] + ".pointer")
    rt.write_private_json(os.path.join(base, "current.json"), rt.current_pointer(record, rt.now_ts()))


def read_current(env, kind, key):
    """The current complete generation's record, or None. A pointer whose
    directory or record is missing counts as no generation."""
    base = base_dir(env, kind, key)
    cur = rt.read_json(os.path.join(base, "current.json"))
    if not isinstance(cur, dict) or not _GID_RE.match(str(cur.get("generation_id"))):
        return None
    rec = rt.read_json(os.path.join(base, "generations", cur["generation_id"], RECORD_NAME))
    return rec if isinstance(rec, dict) and rec.get("generation_id") == cur["generation_id"] else None


def generation_dir(env, kind, key, gid):
    return os.path.join(base_dir(env, kind, key), "generations", gid)


def read_generation(env, kind, key, gid):
    """The record of one specific held generation (not the current one), or
    None. B20: a take materializes the generations a checkpoint names."""
    if not isinstance(gid, str) or not _GID_RE.match(gid):
        return None
    rec = rt.read_json(os.path.join(generation_dir(env, kind, key, gid), RECORD_NAME))
    return rec if isinstance(rec, dict) and rec.get("generation_id") == gid else None


def reject_local(env, kind, record, staging, reason):
    """Keep a refused payload for diagnosis under rejected/ (never current)."""
    key = key_of(kind, record)
    rdir = os.path.join(base_dir(env, kind, key), "rejected")
    rt.private_dir(base_dir(env, kind, key))
    rt.private_dir(rdir)
    dest = os.path.join(rdir, "%s-%s" % (record.get("generation_id", "unknown"), re.sub(r"[^a-z0-9_]", "_", reason)))
    if os.path.lexists(dest):
        dest += "-" + uuid.uuid4().hex[:8]
    try:
        write_record(staging, record)
        os.rename(staging, dest)
        rt.write_private_json(os.path.join(dest, "rejected.json"),
                              {"reason": reason, "at": rt.iso(rt.now_ts())})
    except OSError:
        discard(staging)
    return dest


# ---------------------------------------------------------------------------
# authority: authorization and registration (under Store.lock)
# ---------------------------------------------------------------------------


def authorize_locked(st, kind, record):
    """None when the record's host still controls the thread at that epoch
    (and, for a root, holds the worktree lock); otherwise the reason."""
    if st.env.topology == "peer":
        # B19: each peer authorizes against its own replicated winning claims.
        return rt.peer_heavy.authorize(st, kind, record)
    thread = st.load_thread(record.get("thread_id"))
    if thread is None:
        return "unknown_thread"
    if thread.get("controller") != record.get("source_host"):
        return "not_controller"
    if thread.get("control_epoch") != record.get("control_epoch"):
        return "stale_epoch"
    if kind == "root":
        rid = record.get("root_id")
        if thread.get("root_id") != rid:
            return "root_mismatch"
        if st.env.topology == "peer":
            # B8/B9: the winning thread claim and the winning root claim must
            # both name this host (replaces the worktree lock file).
            return rt.peer_store.authorize_claims(st, thread, record)
        if thread.get("worktree_lock") != rid:
            return "no_worktree_lock"
        held = rt.read_json(st.lock_file(rid))
        if not (isinstance(held, dict) and held.get("thread_id") == thread["thread_id"]
                and held.get("control_epoch") == thread["control_epoch"]):
            return "no_worktree_lock"
    else:
        if st.env.topology == "peer" and not rt.peer_store.owns(st.env, thread):
            return "not_owner"
        b = record.get("binding") or {}
        if not any(x.get("host") == b.get("host") and x.get("provider") == b.get("provider")
                   and x.get("session_id") == b.get("session_id") for x in thread.get("bindings", [])):
            return "unknown_binding"
    return None


def load_index(env, kind, key):
    idx = rt.read_json(index_path(env, kind, key))
    if not isinstance(idx, dict) or idx.get("schema") != "thread-mirror-v2/mirror-index":
        idx = rt.mirror_index_record(kind, key)
    return idx


def save_index(env, kind, key, idx):
    idx["updated_at"] = rt.iso(rt.now_ts())
    rt.write_private_json(index_path(env, kind, key), idx)


def _thread_field(kind):
    return "latest_source_generation" if kind == "root" else "latest_conversation_generation"


def _bump(st):
    bump = getattr(st, "bump_control_revision", None)
    if bump is not None:
        bump()


def register_locked(env, st, kind, record, complete_host):
    """Record a promoted generation in the mirror index and on the thread.
    Caller holds st.lock() and has run authorize_locked."""
    key = key_of(kind, record)
    idx = load_index(env, kind, key)
    gid = record["generation_id"]
    g = idx["generations"].get(gid)
    if g is None:
        g = {"created_at": record["created_at"], "complete_hosts": [],
             "base_generation": record.get("base_generation"),
             "control_epoch": record["control_epoch"], "thread_id": record["thread_id"]}
        idx["generations"][gid] = g
    if complete_host and complete_host not in g["complete_hosts"]:
        g["complete_hosts"] = sorted(set(g["complete_hosts"]) | {complete_host})
    if idx.get("current") is None or gid >= idx["current"]:
        idx["current"] = gid
    save_index(env, kind, key, idx)
    thread = st.load_thread(record["thread_id"])
    if thread is not None and idx["current"] == gid:
        ptr_src = dict(record, complete_hosts=g["complete_hosts"])
        thread[_thread_field(kind)] = rt.generation_pointer(ptr_src)
        st.save_thread(thread)
    _bump(st)
    return g


def reject_locked(env, st, kind, record, reason):
    key = key_of(kind, record)
    idx = load_index(env, kind, key)
    idx["rejected"].append({"generation_id": record.get("generation_id"), "reason": reason,
                            "at": rt.iso(rt.now_ts()), "source_host": record.get("source_host"),
                            "control_epoch": record.get("control_epoch")})
    save_index(env, kind, key, idx)
    st.reject_log({"reason": reason, "generation": {
        k: record.get(k) for k in ("generation_id", "thread_id", "source_host", "control_epoch",
                                   "root_id", "content_fingerprint")}, "kind": kind})


def promote_on_authority(env, kind, record, staging, validate=None):
    """The authority-side promotion of a received generation.

    Validates outside the lock (hashes, then `validate(staging)`), then under
    the authority lock re-checks controller/epoch/worktree lock, renames,
    registers and replaces current.json. -> ("promoted", gid) or
    ("rejected", reason). Never raises for a refusable candidate."""
    _kind(kind)
    st = rt.Store(env)
    problems = check_payload(record, staging)
    if problems:
        reason = "invalid_payload"
        with st.lock():
            if rt.norm_uuid(record.get("thread_id")) and _GID_RE.match(str(record.get("generation_id"))):
                reject_locked(env, st, kind, record, reason)
        if rt.norm_uuid(record.get("thread_id")) and _GID_RE.match(str(record.get("generation_id"))):
            reject_local(env, kind, record, staging, reason)
        else:
            discard(staging)
        return "rejected", reason + ": " + "; ".join(problems[:5])
    if validate is not None:
        rt.fault_point(_PREFIX[kind] + ".validate")
        try:
            validate(staging)
        except PromotionError as e:
            with st.lock():
                reject_locked(env, st, kind, record, e.reason)
            reject_local(env, kind, record, staging, e.reason)
            return "rejected", str(e)
    with st.lock():
        reason = authorize_locked(st, kind, record)
        if reason is not None:
            reject_locked(env, st, kind, record, reason)
            reject_local(env, kind, record, staging, reason)
            return "rejected", reason
        try:
            _rename_into_place(env, kind, record, staging)
        except PromotionError as e:
            discard(staging)
            return "rejected", str(e)
        register_locked(env, st, kind, record, env.host())
        _write_current(env, kind, record)
    return "promoted", record["generation_id"]


def promote_local_copy(env, kind, record, staging, validate=None):
    """A non-authority host promoting a generation it pulled (already
    registered on the authority). No epoch decision is made here: the
    authority already accepted the record, and `mark_complete` on the
    authority re-checks it. -> ("promoted", gid) or ("rejected", reason)."""
    _kind(kind)
    problems = check_payload(record, staging)
    if problems:
        discard(staging)
        return "rejected", "invalid_payload: " + "; ".join(problems[:5])
    if validate is not None:
        rt.fault_point(_PREFIX[kind] + ".validate")
        try:
            validate(staging)
        except PromotionError as e:
            discard(staging)
            return "rejected", str(e)
    try:
        _rename_into_place(env, kind, record, staging)
    except PromotionError as e:
        discard(staging)
        return "rejected", str(e)
    _write_current(env, kind, record)
    return "promoted", record["generation_id"]


def mark_complete(env, kind, key, gid, host):
    """Authority: `host` now holds a complete copy of generation gid.
    Refused when the generation is unknown or already rejected.
    -> the generation's complete_hosts, or None."""
    st = rt.Store(env)
    with st.lock():
        idx = load_index(env, kind, key)
        g = idx["generations"].get(gid)
        if g is None:
            return None
        if host not in g["complete_hosts"]:
            g["complete_hosts"] = sorted(set(g["complete_hosts"]) | {host})
            save_index(env, kind, key, idx)
            thread = st.load_thread(g.get("thread_id"))
            field = _thread_field(kind)
            if thread is not None and isinstance(thread.get(field), dict) \
                    and thread[field].get("generation_id") == gid:
                thread[field]["complete_hosts"] = g["complete_hosts"]
                st.save_thread(thread)
            _bump(st)
        return g["complete_hosts"]


# ---------------------------------------------------------------------------
# crash recovery
# ---------------------------------------------------------------------------


def _pid_alive(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except OSError:
        return True
    return True


def reconcile(env, is_authority):
    """Repair after a crash. -> dict of counts.

    - staging directories whose creating process is gone are removed;
    - on the authority, a generation directory the index does not know is
      removed (it was renamed but never registered), and a current.json
      behind the index is moved to the index's current generation."""
    counts = {"staging_removed": 0, "orphans_removed": 0, "pointers_repaired": 0}
    sdir = env.staging_dir()
    with contextlib.suppress(OSError):
        for name in os.listdir(sdir):
            m = _STAGING_RE.match(name)
            pid = int(m.group(3)) if m else None
            if pid is None or pid == os.getpid() or not _pid_alive(pid):
                if pid != os.getpid():
                    discard(os.path.join(sdir, name))
                    counts["staging_removed"] += 1
    if not is_authority:
        return counts
    st = rt.Store(env)
    for kind, sub in (("root", "roots"), ("conversation", "conversations")):
        top = env.p("mirrors", sub)
        try:
            keys = sorted(os.listdir(top))
        except OSError:
            continue
        for key in keys:
            with st.lock():
                idx = load_index(env, kind, key)
                gens = os.path.join(top, key, "generations")
                with contextlib.suppress(OSError):
                    for gid in os.listdir(gens):
                        if gid not in idx["generations"]:
                            discard(os.path.join(gens, gid))
                            counts["orphans_removed"] += 1
                cur = idx.get("current")
                if cur:
                    rec = rt.read_json(os.path.join(gens, cur, RECORD_NAME))
                    pointer = rt.read_json(os.path.join(top, key, "current.json"))
                    if isinstance(rec, dict) and (not isinstance(pointer, dict)
                                                  or pointer.get("generation_id") != cur):
                        rt.write_private_json(os.path.join(top, key, "current.json"),
                                              rt.current_pointer(rec, rt.now_ts()))
                        counts["pointers_repaired"] += 1
    return counts
