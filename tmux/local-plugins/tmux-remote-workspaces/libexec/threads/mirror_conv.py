"""mirror_conv -- neutral archive seed and hot conversation generations (P2, W5).

Plan: docs/tasks/remote-thread-mirroring-p2-plan.md, "One-time archive and hot
conversations". Two independent features share the transcript-capture rules:

Archive (D4, P2-P01). One resumable seed per host copies that host's historical
Claude and Pi transcripts, as exact provider bytes plus neutral metadata, into
the authority's archive:

    conversation-archive/payloads/<provider>/<session_id>/<fingerprint>/
        session.jsonl   exact bytes (fingerprint = its sha256)
        meta.json       {provider, session_id, source_host, source_project_path,
                         provider_path, mtime, size, fingerprint, exported_at}

A payload's presence on disk is the record of its import. The archive never
creates thread records, bindings, worktree locks or journal events and never
lives under `mirrors/`. `authority/archive-seeds/<host>.json` is written only
after an enumeration in which nothing was deferred; once it exists the host's
historical transcripts are never enumerated again, even when the archive
directory is removed by hand. Seeding runs on any host for that host; the
laptop streams one tar per entry over the existing ssh alias to `archive-import`.

Hot conversation generations (D4, P2-P05). `snapshot_conversation` runs on the
thread's controller host, captures the binding's transcript with a
stat/hash/copy/stat/hash double check, requires a complete JSONL tail, and
promotes (authority) or pushes (elsewhere) an immutable conversation
generation holding `session.jsonl` and neutral `meta.json`. It never calls an
adapter install and never touches Claude trust. `materialize_conversation` is
the sandbox/test proof seam that converts a generation back into a provider
session through the adapter's install with HOME redirected to a directory that
is not the invoking user's real home.

Credentials (`~/.claude.json`, `~/.claude/.credentials*`, pi auth files) are
never read or copied: only transcript files named by enumeration or by a
thread binding are opened.

`rt` (rwthreads), `ms` (mirror_store) and `mt` (mirror_transport) are injected
by rwthreads.py.
"""

from __future__ import annotations

import contextlib
import fcntl
import hashlib
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import uuid
from typing import Any

rt: Any = None  # injected
ms: Any = None  # injected
mt: Any = None  # injected

PROVIDER_ORDER = ("claude", "pi")
ARCHIVE_FILES = ("session.jsonl", "meta.json")
CONV_FILES = ("session.jsonl", "meta.json")
HEX64_RE = re.compile(r"^[0-9a-f]{64}$")
_INSTALLED_RE = re.compile(r"^installed \S+ transcript: (.+)$", re.M)
# A transcript whose tail is still partial after this long is not being
# appended to: it is corrupt, skipped (never archived) and must not hold the
# completion marker back forever.
STALE_PARTIAL_SECONDS = 3600


class ConvError(Exception):
    def __init__(self, msg, code=1):
        super().__init__(msg)
        self.code = code


# ---------------------------------------------------------------------------
# test seams
# ---------------------------------------------------------------------------

_fault_hits = {}


def fault(name):
    """Like rt.fault_point, but RW_THREADS_FAULT_SKIP=N lets the first N hits
    of the named point pass (kill on hit N+1)."""
    if os.environ.get("RW_THREADS_FAULT") != name:
        return
    _fault_hits[name] = _fault_hits.get(name, 0) + 1
    try:
        skip = int(os.environ.get("RW_THREADS_FAULT_SKIP", "0"))
    except ValueError:
        skip = 0
    if _fault_hits[name] > skip:
        os.kill(os.getpid(), signal.SIGKILL)


def _mutation_seam(path):
    """Test seam: RW_THREADS_TEST_APPEND_DURING_CAPTURE holds text appended to
    the transcript being captured, between the copy and the second stat/hash
    (a provider that is still writing)."""
    text = os.environ.get("RW_THREADS_TEST_APPEND_DURING_CAPTURE")
    if text:
        with open(path, "ab") as f:
            f.write(text.encode("utf-8"))


def _stale_seconds():
    try:
        return float(os.environ.get("RW_ARCHIVE_STALE_SECONDS", STALE_PARTIAL_SECONDS))
    except ValueError:
        return STALE_PARTIAL_SECONDS


# ---------------------------------------------------------------------------
# transcript capture (shared by archive and hot generations)
# ---------------------------------------------------------------------------


def sha256_bytes(data):
    return hashlib.sha256(data).hexdigest()


def last_record(path):
    """The last non-blank line of a file (bytes), reading from the end."""
    size = os.path.getsize(path)
    want = 1 << 16
    with open(path, "rb") as f:
        while True:
            start = max(0, size - want)
            f.seek(start)
            buf = f.read(size - start).rstrip()
            if start == 0 or b"\n" in buf:
                return buf.rsplit(b"\n", 1)[-1]
            want *= 4


def tail_complete(path):
    """True when the file ends in a newline and its last line is one complete
    JSON object (a provider mid-append fails one of the two)."""
    try:
        size = os.path.getsize(path)
        if size == 0:
            return False
        with open(path, "rb") as f:
            f.seek(size - 1)
            if f.read(1) != b"\n":
                return False
        rec = last_record(path)
        obj = json.loads(rec.decode("utf-8"))
    except (OSError, ValueError):
        return False
    return isinstance(obj, dict)


def capture_file(src, dst):
    """Copy a transcript that a provider may be appending to.

    stat and hash it, copy the bytes (hashing the copy), run the test seam,
    then stat and hash it again. -> (status, info):
      ("ok", {fingerprint, size, mtime_ns})
      ("changed", detail)   size/mtime/hash differ around the copy
      ("empty", detail)     zero bytes
      ("partial", detail)   no complete JSON record at the tail
      ("unreadable", detail)
    `dst` is only meaningful for "ok"."""
    try:
        st1 = os.stat(src)
        h1 = ms.sha256_file(src)
        h = hashlib.sha256()
        copied = 0
        fd = os.open(dst, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with open(src, "rb") as fin, os.fdopen(fd, "wb") as out:
            for chunk in iter(lambda: fin.read(1 << 20), b""):
                h.update(chunk)
                out.write(chunk)
                copied += len(chunk)
        _mutation_seam(src)
        st2 = os.stat(src)
        h2 = ms.sha256_file(src)
    except OSError as e:
        return "unreadable", str(e)
    if (st1.st_size, st1.st_mtime_ns) != (st2.st_size, st2.st_mtime_ns) or h1 != h2 \
            or h.hexdigest() != h1 or copied != st1.st_size:
        return "changed", "size/mtime/hash differ around the copy"
    if copied == 0:
        return "empty", "zero bytes"
    if not tail_complete(dst):
        return "partial", "no complete JSON record at the tail"
    return "ok", {"fingerprint": h1, "size": st1.st_size, "mtime_ns": st1.st_mtime_ns}


def write_meta(path, meta):
    rt.write_private_json(path, meta)


# ---------------------------------------------------------------------------
# adapters
# ---------------------------------------------------------------------------


def adapter_path(provider):
    return os.path.join(rt.PLUGIN_DIR, "libexec", "adapters", provider)


def run_adapter(provider, args, home=None, timeout=600):
    """-> (rc, stdout, stderr). `home` replaces HOME for the adapter."""
    envv = dict(os.environ)
    if home is not None:
        envv["HOME"] = home
    try:
        p = subprocess.run([adapter_path(provider)] + list(args), stdin=subprocess.DEVNULL,
                           stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=envv, timeout=timeout)
    except (OSError, subprocess.TimeoutExpired) as e:
        return 127, "", str(e)
    return p.returncode, p.stdout.decode("utf-8", "replace"), p.stderr.decode("utf-8", "replace")


def enumerate_transcripts(env):
    """Every transcript of this host through the adapters' `enumerate`, sorted
    by (provider, provider_path) bytewise. Raises ConvError when an adapter
    fails (a partial listing must never complete a seed)."""
    out = []
    for provider in PROVIDER_ORDER:
        rc, text, errtxt = run_adapter(provider, ["enumerate"])
        if rc != 0:
            raise ConvError("%s enumerate failed (exit %s): %s" % (provider, rc, errtxt.strip()[:200]))
        for line in text.splitlines():
            if not line.strip():
                continue
            try:
                e = json.loads(line)
            except ValueError:
                raise ConvError("%s enumerate printed a non-JSON line" % provider)
            if not (isinstance(e, dict) and e.get("provider") == provider
                    and isinstance(e.get("session_id"), str) and rt.SESSION_RE.match(e["session_id"])
                    and isinstance(e.get("provider_path"), str) and os.path.isabs(e["provider_path"])):
                continue
            out.append(e)
    out.sort(key=lambda e: (PROVIDER_ORDER.index(e["provider"]), e["provider_path"].encode("utf-8", "surrogateescape")))
    return out


# ---------------------------------------------------------------------------
# archive: authority side
# ---------------------------------------------------------------------------


def archive_staging_dir(env):
    return env.p("archive-staging")


def new_archive_staging(env, label):
    base = archive_staging_dir(env)
    rt.private_dir(base)
    path = os.path.join(base, "%s-%d-%s" % (label, os.getpid(), uuid.uuid4().hex[:8]))
    os.mkdir(path, 0o700)
    return path


def clean_archive_staging(env):
    """Remove staging directories whose creating process is gone."""
    base = archive_staging_dir(env)
    with contextlib.suppress(OSError):
        for name in os.listdir(base):
            m = re.match(r"^[a-z]+-(\d+)-[0-9a-f]{8}$", name)
            pid = int(m.group(1)) if m else None
            if pid is not None and pid != os.getpid() and ms._pid_alive(pid):
                continue
            if pid == os.getpid():
                continue
            ms.discard(os.path.join(base, name))


def _seed_marker(env, host):
    m = rt.read_json(env.archive_seed_path(host))
    return m if isinstance(m, dict) and m.get("host") == host else None


def local_marker_path(env):
    return env.p("archive-seed-complete.json")


def archive_have(env):
    """Every complete payload the archive holds: sorted
    "provider/session_id/fingerprint"."""
    out = []
    top = os.path.join(env.archive_dir(), "payloads")
    for provider in sorted(PROVIDER_ORDER):
        pdir = os.path.join(top, provider)
        try:
            sids = sorted(os.listdir(pdir))
        except OSError:
            continue
        for sid in sids:
            try:
                fps = sorted(os.listdir(os.path.join(pdir, sid)))
            except OSError:
                continue
            for fp in fps:
                d = os.path.join(pdir, sid, fp)
                if HEX64_RE.match(fp) and all(os.path.isfile(os.path.join(d, n)) for n in ARCHIVE_FILES):
                    out.append("%s/%s/%s" % (provider, sid, fp))
    return out


def archive_status(env, host):
    """Authority: {complete, have}. `have` is empty once complete (the marker,
    not the archive, is the record)."""
    marker = _seed_marker(env, host)
    if marker is not None:
        return {"complete": True, "have": []}
    return {"complete": False, "have": archive_have(env)}


def validate_archive_staged(staged, host):
    """-> (meta, problem). `staged` holds exactly session.jsonl and meta.json."""
    try:
        names = sorted(os.listdir(staged))
    except OSError as e:
        return None, "unreadable staging: %s" % e
    if names != sorted(ARCHIVE_FILES):
        return None, "unexpected payload files %r" % names
    meta = rt.read_json(os.path.join(staged, "meta.json"))
    if not isinstance(meta, dict):
        return None, "meta.json: not an object"
    prov, sid, fp = meta.get("provider"), meta.get("session_id"), meta.get("fingerprint")
    if prov not in rt.PROVIDERS:
        return None, "meta.provider: unknown"
    if not isinstance(sid, str) or not rt.SESSION_RE.match(sid) or sid.strip(".") == "":
        return None, "meta.session_id: unsafe"
    if not isinstance(fp, str) or not HEX64_RE.match(fp):
        return None, "meta.fingerprint: not a sha256"
    if meta.get("source_host") != host:
        return None, "meta.source_host: %r is not %r" % (meta.get("source_host"), host)
    path = os.path.join(staged, "session.jsonl")
    if os.path.islink(path) or ms.sha256_file(path) != fp:
        return None, "session.jsonl does not match the fingerprint"
    if not tail_complete(path):
        return None, "session.jsonl has no complete JSON record at the tail"
    return meta, None


def import_staged(env, host, staged):
    """Authority: validate a staged payload and rename it into the archive.
    -> ("imported"|"exists"|"rejected", detail). The staged directory is
    consumed either way."""
    meta, problem = validate_archive_staged(staged, host)
    if problem:
        ms.discard(staged)
        return "rejected", problem
    final = env.archive_payload_dir(meta["provider"], meta["session_id"], meta["fingerprint"])
    if os.path.isdir(final) and all(os.path.isfile(os.path.join(final, n)) for n in ARCHIVE_FILES):
        ms.discard(staged)
        return "exists", meta["fingerprint"]
    rt.ensure_dir(os.path.dirname(final))
    fault("archive.import")
    if os.path.lexists(final):  # an interrupted earlier import left debris
        ms.discard(final)
    try:
        os.rename(staged, final)
    except OSError as e:
        ms.discard(staged)
        return "rejected", "rename failed: %s" % e
    return "imported", meta["fingerprint"]


def write_seed_marker(env, host, entries):
    fault("archive.complete")
    rt.write_private_json(env.archive_seed_path(host), {
        "host": host, "completed_at": rt.iso(rt.now_ts()), "entries": int(entries)})


# ---------------------------------------------------------------------------
# archive: seeding (any host, for that host)
# ---------------------------------------------------------------------------


@contextlib.contextmanager
def _seed_lock(env):
    rt.private_dir(env.state)
    fd = os.open(env.p("archive-seed.lock"), os.O_RDWR | os.O_CREAT, 0o600)
    try:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            yield False
            return
        yield True
    finally:
        os.close(fd)


def _upload(env, staged):
    """Send one staged payload to the authority. -> (result, detail) with
    result imported|exists|rejected|unreachable."""
    host = env.host()
    if env.is_authority():
        return import_staged(env, host, staged)
    argv = rt.ssh_argv(env, rt.remote_command(["archive-import", "--host", host]), keepalive=True)
    try:
        proc = subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    except OSError as e:
        return "unreachable", str(e)
    try:
        mt.write_tar(staged, proc.stdin)
        proc.stdin.close()
    except (BrokenPipeError, OSError, mt.TransportError) as e:
        with contextlib.suppress(OSError):
            proc.kill()
        proc.wait()
        return "unreachable", "send failed: %s" % e
    out = proc.stdout.read().decode("utf-8", "replace")
    proc.stderr.read()
    rc = proc.wait()
    if rc == 255:
        return "unreachable", "ssh"
    for line in out.splitlines()[::-1]:
        try:
            res = json.loads(line)
        except ValueError:
            continue
        if isinstance(res, dict) and res.get("result") in ("imported", "exists", "rejected"):
            return res["result"], res.get("detail")
    return "unreachable", "no result (exit %s)" % rc


def _send_complete(env, entries):
    """-> True when the authority holds the completion marker."""
    host = env.host()
    if env.is_authority():
        write_seed_marker(env, host, entries)
        return True
    fault("archive.complete")
    rc, _o, _e = rt.capture_remote(env, ["archive-import", "--host", host, "--complete", str(entries)])
    if rc != 0:
        return False
    rt.write_private_json(local_marker_path(env), {
        "host": host, "completed_at": rt.iso(rt.now_ts()), "entries": int(entries),
        "confirmed_by": env.authority})
    return True


def _export_entry(env, e, work):
    """Capture one enumerated transcript into `work`. -> (status, info)."""
    status, info = capture_file(e["provider_path"], os.path.join(work, "session.jsonl"))
    if status != "ok":
        return status, info
    fp = info["fingerprint"]
    meta = {
        "provider": e["provider"], "session_id": e["session_id"], "source_host": env.host(),
        "source_project_path": e.get("project_path") if isinstance(e.get("project_path"), str) else None,
        "provider_path": e["provider_path"], "mtime": info["mtime_ns"] / 1e9, "size": info["size"],
        "fingerprint": fp, "exported_at": rt.iso(rt.now_ts()),
    }
    write_meta(os.path.join(work, "meta.json"), meta)
    return "ok", info


def archive_seed(env, max_seconds=None):
    """Seed this host's historical transcripts into the authority's archive.

    -> dict {result, entries, imported, present, deferred, skipped, failed}
    with result one of:
      "complete"     the marker exists (new or already); nothing scanned when
                     it already existed
      "partial"      stopped early (max_seconds) or entries failed
      "deferred"     every entry handled but some were mid-append: no marker
      "unreachable"  the authority could not be reached; resumes next run
      "busy"         another seed run holds the lock
      "error"        an adapter enumeration failed
    Resumable: only entries the authority does not already hold are sent."""
    host = env.host()
    authority = env.is_authority()
    result = {"host": host, "result": None, "entries": 0, "imported": 0, "present": 0,
              "deferred": 0, "skipped": 0, "failed": 0}

    # Fast exits: a completed seed never scans again.
    if authority:
        if _seed_marker(env, host) is not None:
            result["result"] = "complete"
            result["already"] = True
            return result
    elif rt.read_json(local_marker_path(env)) is not None and \
            (rt.read_json(local_marker_path(env)) or {}).get("host") == host:
        result["result"] = "complete"
        result["already"] = True
        return result

    with _seed_lock(env) as got:
        if not got:
            result["result"] = "busy"
            return result
        clean_archive_staging(env)
        if authority:
            have = set(archive_have(env))
        else:
            rc, out, _e = rt.capture_remote(env, ["archive-status", "--host", host])
            if rc != 0:
                result["result"] = "unreachable"
                return result
            try:
                status = json.loads(out)
                have = set(status.get("have") or [])
                complete = status.get("complete") is True
            except (ValueError, AttributeError):
                result["result"] = "error"
                result["detail"] = "unreadable archive-status answer"
                return result
            if complete:
                rt.write_private_json(local_marker_path(env), {
                    "host": host, "completed_at": rt.iso(rt.now_ts()), "entries": None,
                    "confirmed_by": env.authority})
                result["result"] = "complete"
                result["already"] = True
                return result

        try:
            entries = enumerate_transcripts(env)
        except ConvError as e:
            result["result"] = "error"
            result["detail"] = str(e)
            return result

        deadline = None if max_seconds is None else rt.now_ts() + float(max_seconds)
        stopped = None
        for e in entries:
            if deadline is not None and rt.now_ts() > deadline:
                stopped = "partial"
                break
            path = e["provider_path"]
            # Cheap check first: a transcript the authority already holds (by
            # fingerprint) is neither copied nor sent.
            try:
                fp0 = ms.sha256_file(path)
            except OSError:
                result["skipped"] += 1  # vanished since enumeration
                continue
            if "%s/%s/%s" % (e["provider"], e["session_id"], fp0) in have:
                result["present"] += 1
                result["entries"] += 1
                continue
            work = new_archive_staging(env, "export")
            try:
                status, info = _export_entry(env, e, work)
                if status in ("changed", "partial"):
                    age = None
                    with contextlib.suppress(OSError):
                        age = rt.now_ts() - os.stat(path).st_mtime
                    if status == "partial" and age is not None and age > _stale_seconds():
                        result["skipped"] += 1  # corrupt tail on a quiet file
                    else:
                        result["deferred"] += 1
                    continue
                if status == "empty":
                    result["skipped"] += 1
                    continue
                if status != "ok":
                    result["skipped"] += 1
                    continue
                res, detail = _upload(env, work)
                if res == "unreachable":
                    stopped = "unreachable"
                    break
                if res == "rejected":
                    result["failed"] += 1
                    continue
                result["imported" if res == "imported" else "present"] += 1
                result["entries"] += 1
                have.add("%s/%s/%s" % (e["provider"], e["session_id"], info["fingerprint"]))
                fault("archive.uploaded")
            finally:
                ms.discard(work)

        if stopped is not None:
            result["result"] = stopped
            return result
        if result["failed"]:
            result["result"] = "partial"
            return result
        if result["deferred"]:
            result["result"] = "deferred"
            return result
        if _send_complete(env, result["entries"]):
            result["result"] = "complete"
        else:
            result["result"] = "unreachable"
        return result


# ---------------------------------------------------------------------------
# hot conversation generations
# ---------------------------------------------------------------------------


def thread_view(env, st, thread):
    """The fields snapshot eligibility needs, with root-level pin aggregation
    resolved (authority only: it reads every thread of the root)."""
    root_pinned = bool(thread.get("pinned"))
    rid = thread.get("root_id")
    if rid and not root_pinned:
        for t in st.list_threads():
            if t.get("root_id") == rid and t.get("pinned"):
                root_pinned = True
                break
    view = {k: thread.get(k) for k in (
        "thread_id", "provider", "bindings", "root", "root_id", "controller", "control_epoch",
        "status", "last_activity_at", "pinned", "latest_conversation_generation")}
    view["root_pinned"] = root_pinned
    return view


def eligibility(env, thread, now=None):
    """Why this thread's conversation is hot: "working", "pinned", "recent",
    or None."""
    now = rt.now_ts() if now is None else now
    if thread.get("status") == "working":
        return "working"
    if thread.get("pinned") or thread.get("root_pinned"):
        return "pinned"
    la = rt.parse_iso(thread.get("last_activity_at"))
    if la is not None and now - la <= env.recent_days * 86400:
        return "recent"
    return None


def _first_cwd(path):
    """The first string `cwd` in the first 200 lines of a transcript."""
    try:
        with open(path, "rb") as f:
            for _i in range(200):
                line = f.readline()
                if not line:
                    break
                try:
                    obj = json.loads(line.decode("utf-8"))
                except ValueError:
                    continue
                if isinstance(obj, dict) and isinstance(obj.get("cwd"), str) and obj["cwd"]:
                    return obj["cwd"]
    except OSError:
        pass
    return None


def resolve_transcript(env, thread, binding):
    """This host's transcript file for a binding: the recorded path when it is
    a file, else a lookup by session id (never by recency)."""
    p = binding.get("transcript_path")
    if isinstance(p, str) and os.path.isfile(p):
        return p
    sid = binding.get("session_id")
    if not isinstance(sid, str) or not rt.SESSION_RE.match(sid):
        return None
    import glob
    if binding.get("provider") == "claude":
        hits = sorted(glob.glob(os.path.join(glob.escape(env.home), ".claude", "projects", "*", glob.escape(sid) + ".jsonl")))
    else:
        base = os.path.join(glob.escape(env.home), ".pi", "agent", "sessions", "*")
        hits = sorted(glob.glob(os.path.join(base, "*_" + glob.escape(sid) + ".jsonl"))
                      + glob.glob(os.path.join(base, glob.escape(sid) + ".jsonl")))
    return hits[0] if hits else None


def pick_binding(env, thread):
    """(binding, transcript path) of this host's most recent binding that has
    a readable transcript, or (None, None)."""
    for b in reversed(thread.get("bindings") or []):
        if b.get("host") != env.host() or b.get("provider") not in rt.PROVIDERS:
            continue
        path = resolve_transcript(env, thread, b)
        if path:
            return b, path
    return None, None


def validate_conversation(env, staging, record=None):
    """Re-check a staged conversation generation: only session.jsonl and
    meta.json (plus the record), a complete JSONL tail, meta consistent with
    the record. Raises mirror_store.PromotionError."""
    if record is None:
        record = rt.read_json(os.path.join(staging, ms.RECORD_NAME))
    try:
        names = sorted(n for n in os.listdir(staging) if n != ms.RECORD_NAME)
    except OSError as e:
        raise ms.PromotionError("conversation_unreadable", str(e))
    if names != sorted(CONV_FILES):
        raise ms.PromotionError("conversation_files", "unexpected payload files %r" % names)
    path = os.path.join(staging, "session.jsonl")
    if os.path.islink(path) or not tail_complete(path):
        raise ms.PromotionError("conversation_incomplete", "session.jsonl has no complete JSON record at the tail")
    meta = rt.read_json(os.path.join(staging, "meta.json"))
    if not isinstance(meta, dict):
        raise ms.PromotionError("conversation_meta", "meta.json is not an object")
    fp = ms.sha256_file(path)
    if isinstance(record, dict):
        b = record.get("binding") or {}
        want = {"provider": record.get("provider"), "session_id": b.get("session_id"),
                "source_host": record.get("source_host")}
        for k, v in want.items():
            if meta.get(k) != v:
                raise ms.PromotionError("conversation_meta", "meta.%s does not match the record" % k)
        if record.get("content_fingerprint") != fp:
            raise ms.PromotionError("conversation_fingerprint", "session.jsonl does not match content_fingerprint")
    for k in ("provider", "session_id", "source_host", "source_home", "source_project_path",
              "provider_path", "captured_at"):
        if not isinstance(meta.get(k), str) or not meta[k]:
            raise ms.PromotionError("conversation_meta", "meta.%s missing" % k)
    if not os.path.isabs(meta["source_project_path"]):
        raise ms.PromotionError("conversation_meta", "meta.source_project_path is not absolute")
    if not (meta.get("root") is None or isinstance(meta.get("root"), str)):
        raise ms.PromotionError("conversation_meta", "meta.root must be a string or null")


def _validator(env, staging):
    validate_conversation(env, staging)


def snapshot_conversation(env, thread):
    """Capture this host's binding transcript of `thread` as a conversation
    generation and promote (authority) or push (elsewhere) it.

    `thread` is the thread record as the authority knows it (the CLI fetches
    it); it may carry `root_pinned` (see thread_view).

    -> (result, detail), result one of: promoted (detail = generation id),
    unchanged, retry, ineligible, no_transcript, not_controller, rejected,
    unreachable. Never calls an adapter install and never touches
    ~/.claude.json."""
    tid = thread.get("thread_id")
    if thread.get("controller") != env.host():
        return "not_controller", "controller is %s" % thread.get("controller")
    if "root_pinned" not in thread and env.is_authority():
        thread = dict(thread, root_pinned=thread_view(env, rt.Store(env), thread)["root_pinned"])
    why = eligibility(env, thread)
    if why is None:
        return "ineligible", "not working, not recent, not pinned"
    binding, src = pick_binding(env, thread)
    if binding is None:
        return "no_transcript", "no readable transcript for this host's binding"

    staging = ms.new_staging(env, "conversation", tid)
    try:
        status, info = capture_file(src, os.path.join(staging, "session.jsonl"))
        if status != "ok":
            ms.discard(staging)
            if status in ("changed", "partial", "empty"):
                return "retry", "%s: %s" % (status, info)
            return "no_transcript", "%s: %s" % (status, info)
        fp = info["fingerprint"]

        ptr = thread.get("latest_conversation_generation")
        if not isinstance(ptr, dict) and env.is_authority():
            ptr = ms.read_current(env, "conversation", tid)
        if isinstance(ptr, dict) and ptr.get("content_fingerprint") == fp \
                and ptr.get("control_epoch") == thread.get("control_epoch") \
                and ptr.get("source_host") == env.host():
            ms.discard(staging)
            return "unchanged", ptr.get("generation_id")

        cwd = _first_cwd(src)
        root = thread.get("root") if isinstance(thread.get("root"), str) else None
        project = cwd if cwd and os.path.isabs(cwd) else os.path.join(env.home, root) if root else env.home
        ts = rt.now_ts()
        meta = {
            "provider": binding["provider"], "session_id": binding["session_id"],
            "source_host": env.host(), "source_home": env.home, "source_project_path": project,
            "root": root, "provider_path": src, "captured_at": rt.iso(ts),
        }
        write_meta(os.path.join(staging, "meta.json"), meta)
        payload = ms.hash_payload(staging)
        if sorted(payload) != sorted(CONV_FILES):  # never anything but these two
            ms.discard(staging)
            return "rejected", "unexpected payload files %r" % sorted(payload)
        record = rt.conversation_generation_record(
            generation_id=rt.new_generation_id(ts), thread_id=tid, provider=binding["provider"],
            binding={"host": env.host(), "provider": binding["provider"],
                     "session_id": binding["session_id"], "transcript_path": src},
            source_host=env.host(), control_epoch=thread.get("control_epoch"), created_at=ts,
            content_fingerprint=fp, payload=payload, complete_hosts=[])
        fault("conversation.capture")
        if env.is_authority():
            res, detail = ms.promote_on_authority(
                env, "conversation", record, staging, validate=lambda s: validate_conversation(env, s, record))
            ms.discard(staging)
        else:
            res, detail = mt.push_generation(env, "conversation", record, staging)
            ms.discard(staging)
        if res == "promoted":
            return "promoted", record["generation_id"]
        return res, detail
    finally:
        ms.discard(staging)


def _safe_dest_home(dest_home):
    if not isinstance(dest_home, str) or not os.path.isabs(dest_home) or not os.path.isdir(dest_home):
        raise ConvError("--dest-home must be an existing absolute directory", rt.EX_USAGE)
    real = os.path.realpath(dest_home)
    forbidden = {os.path.realpath(os.environ.get("HOME") or os.path.expanduser("~")), "/"}
    with contextlib.suppress(Exception):
        import pwd
        forbidden.add(os.path.realpath(pwd.getpwuid(os.getuid()).pw_dir))
    if real in forbidden:
        raise ConvError("refusing to materialize into %s: that is a real home directory" % real, rt.EX_FAIL)
    return real


def materialize_conversation(env, thread_id, dest_home, dest_path, gid=None, real=False):
    """Sandbox/test proof seam: install the current conversation generation
    of a thread into `dest_home` through the adapter's install (HOME redirected),
    rewriting every path to `dest_path`.

    Peer take (B22): `gid` names the checkpoint's generation (never the
    independently newest one) and `real=True` installs into this host's own
    home (the take is the one caller allowed to).

    -> {generation_id, installed, resume_cmd}. Raises ConvError."""
    real_home = os.path.realpath(dest_home) if real and os.path.isdir(dest_home) else _safe_dest_home(dest_home)
    if not isinstance(dest_path, str) or not os.path.isabs(dest_path) or "\0" in dest_path or "\n" in dest_path:
        raise ConvError("--dest-path must be an absolute path", rt.EX_USAGE)
    rec = ms.read_current(env, "conversation", thread_id) if gid is None else \
        ms.read_generation(env, "conversation", thread_id, gid)
    if rec is None and gid is None and not env.is_authority():
        res, detail = mt.pull_generation(env, "conversation", thread_id)
        if res not in ("promoted", "current"):
            raise ConvError("no conversation generation to materialize (%s %s)" % (res, detail), rt.EX_FAIL)
        rec = ms.read_current(env, "conversation", thread_id)
    if rec is None:
        raise ConvError("thread %s has no complete conversation generation" % thread_id, rt.EX_FAIL)
    gdir = ms.generation_dir(env, "conversation", thread_id, rec["generation_id"])
    problems = ms.check_payload(rec, gdir)
    if problems:
        raise ConvError("generation payload does not verify: %s" % "; ".join(problems[:3]), rt.EX_FAIL)
    try:
        validate_conversation(env, gdir, rec)
    except ms.PromotionError as e:
        raise ConvError("generation does not validate: %s" % e, rt.EX_FAIL)
    meta = rt.read_json(os.path.join(gdir, "meta.json")) or {}
    provider, sid = rec["provider"], rec["binding"]["session_id"]

    snap = tempfile.mkdtemp(prefix=".rw-materialize-", dir=real_home)
    try:
        shutil.copyfile(os.path.join(gdir, "session.jsonl"), os.path.join(snap, "session.jsonl"))
        manifest = {"provider": provider, "session_id": sid, "source_project_path": meta.get("source_project_path"),
                    "transcript_file": "session.jsonl", "exported_at": rt.iso(rt.now_ts())}
        if provider == "pi" and isinstance(meta.get("provider_path"), str):
            manifest["provider_file"] = os.path.basename(meta["provider_path"])
        with open(os.path.join(snap, "manifest.json"), "w") as f:
            f.write(json.dumps(manifest))
        rc, out, errtxt = run_adapter(provider, ["install", "--snapshot", snap, "--dest-path", dest_path], home=real_home)
        if rc != 0:
            raise ConvError("%s install failed: %s" % (provider, errtxt.strip()[:300]), rt.EX_FAIL)
        m = _INSTALLED_RE.search(out)
        installed = m.group(1).strip() if m else None
        rc, out, errtxt = run_adapter(provider, ["resume-cmd", "--dest-path", dest_path, "--session-id", sid], home=real_home)
        if rc != 0:
            raise ConvError("%s resume-cmd failed: %s" % (provider, errtxt.strip()[:300]), rt.EX_FAIL)
        return {"generation_id": rec["generation_id"], "installed": installed, "resume_cmd": out.strip()}
    finally:
        shutil.rmtree(snap, ignore_errors=True)


# ---------------------------------------------------------------------------
# command line
# ---------------------------------------------------------------------------


def _opts(args, names):
    """Parse `--name value` pairs. -> dict, or None on any other shape."""
    out = {}
    i = 0
    while i < len(args):
        if args[i] not in names or i + 1 >= len(args):
            return None
        out[args[i]] = args[i + 1]
        i += 2
    return out


def cmd_archive_status(env, args):
    o = _opts(args, ("--host",))
    if o is None or not rt.HOST_RE.match(o.get("--host", "")):
        return rt.usage_error("archive-status --host <host>")
    if not env.is_authority():
        rt.err("archive-status runs on the authority")
        return rt.EX_FAIL
    sys.stdout.write(rt.jdump(archive_status(env, o["--host"])) + "\n")
    return 0


def cmd_archive_import(env, args):
    """Authority: `--host H` reads one payload tar on stdin; `--host H
    --complete N` writes the completion marker."""
    o = _opts(args, ("--host", "--complete"))
    if o is None or not rt.HOST_RE.match(o.get("--host", "")):
        return rt.usage_error("archive-import --host <host> [--complete <count>]")
    host = o["--host"]
    if not env.is_authority():
        rt.err("archive-import runs on the authority")
        return rt.EX_FAIL
    if "--complete" in o:
        try:
            count = int(o["--complete"])
            if count < 0:
                raise ValueError
        except ValueError:
            return rt.usage_error("archive-import --host <host> --complete <count>")
        write_seed_marker(env, host, count)
        sys.stdout.write(rt.jdump({"result": "complete", "host": host, "entries": count}) + "\n")
        return 0
    clean_archive_staging(env)
    staged = new_archive_staging(env, "incoming")
    try:
        mt.read_tar(os.fdopen(os.dup(0), "rb"), staged)
    except Exception as e:  # noqa: BLE001 - any bad stream is a refusal, never a crash
        ms.discard(staged)
        sys.stdout.write(rt.jdump({"result": "rejected", "detail": "bad archive: %s" % e}) + "\n")
        return 0
    res, detail = import_staged(env, host, staged)
    sys.stdout.write(rt.jdump({"result": res, "detail": detail}) + "\n")
    return 0


def cmd_archive_seed(env, args):
    max_seconds = None
    if args:
        o = _opts(args, ("--max-seconds",))
        if o is None:
            return rt.usage_error("archive-seed [--max-seconds N]")
        try:
            max_seconds = float(o["--max-seconds"])
        except ValueError:
            return rt.usage_error("archive-seed [--max-seconds N]")
    res = archive_seed(env, max_seconds)
    sys.stdout.write(rt.jdump(res) + "\n")
    if res["result"] == "unreachable":
        return rt.EX_UNREACHABLE
    return 0 if res["result"] in ("complete", "deferred", "partial", "busy") else rt.EX_FAIL


def cmd_conversation_meta(env, args):
    """Authority: the thread view snapshot-conversation needs."""
    if len(args) != 1 or rt.norm_uuid(args[0]) is None:
        return rt.usage_error("conversation-meta <thread_id>")
    if not env.is_authority():
        rt.err("conversation-meta runs on the authority")
        return rt.EX_FAIL
    st = rt.Store(env)
    with st.lock():
        thread = st.load_thread(rt.norm_uuid(args[0]))
        view = thread_view(env, st, thread) if thread is not None else None
    if view is None:
        rt.err("unknown thread %s" % args[0])
        return rt.EX_UNKNOWN_THREAD
    sys.stdout.write(rt.jdump(view) + "\n")
    return 0


def load_thread_view(env, tid):
    """-> (view dict, None) or (None, exit code)."""
    if env.is_authority():
        st = rt.Store(env)
        with st.lock():
            thread = st.load_thread(tid)
            view = thread_view(env, st, thread) if thread is not None else None
        if view is None:
            rt.err("unknown thread %s" % tid)
            return None, rt.EX_UNKNOWN_THREAD
        return view, None
    rc, out, errtxt = rt.capture_remote(env, ["conversation-meta", tid])
    if rc is None or rc == 255:
        rt.err("authority %s unreachable" % env.authority)
        return None, rt.EX_UNREACHABLE
    if rc != 0:
        sys.stderr.write(errtxt)
        return None, rc
    try:
        return json.loads(out), None
    except ValueError:
        rt.err("unreadable answer from the authority")
        return None, rt.EX_FAIL


def cmd_snapshot_conversation(env, args):
    if len(args) != 1 or rt.norm_uuid(args[0]) is None:
        return rt.usage_error("snapshot-conversation <thread_id>")
    tid = rt.norm_uuid(args[0])
    view, code = load_thread_view(env, tid)
    if view is None:
        return code
    res, detail = snapshot_conversation(env, view)
    sys.stdout.write(rt.jdump({"result": res, "detail": detail, "thread_id": tid}) + "\n")
    if res == "unreachable":
        return rt.EX_UNREACHABLE
    return rt.EX_FAIL if res in ("not_controller", "rejected") else 0


def cmd_materialize_conversation(env, args):
    usage = "materialize-conversation <thread_id> --dest-home <dir> --dest-path <path>"
    if not args or rt.norm_uuid(args[0]) is None:
        return rt.usage_error(usage)
    o = _opts(args[1:], ("--dest-home", "--dest-path"))
    if o is None or "--dest-home" not in o or "--dest-path" not in o:
        return rt.usage_error(usage)
    try:
        res = materialize_conversation(env, rt.norm_uuid(args[0]), o["--dest-home"], o["--dest-path"])
    except ConvError as e:
        rt.err(str(e))
        return e.code
    sys.stdout.write("installed: %s\nresume: %s\n" % (res["installed"], res["resume_cmd"]))
    return 0


def register():
    """Called by rwthreads._bind_siblings: the conversation validator the
    transport runs on received and pulled generations."""
    mt.VALIDATORS["conversation"] = _validator
