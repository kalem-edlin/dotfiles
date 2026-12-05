"""mirror_transport -- moving generations between a host and the authority (P2).

All host-to-host bytes go over the existing OpenSSH alias of the authority
(D18), as tar streams of a generation directory. Only two directions exist:

- push: a non-authority controller sends a staged generation to the
  authority (`receive-generation`), which validates and promotes it under the
  epoch check (mirror_store.promote_on_authority);
- pull: a non-authority host fetches the authority's current generation
  (`fetch-generation`), promotes a local copy and reports it complete
  (`mark-complete`).

No connection from the authority to the laptop is ever needed.

Payload format and validation are per kind and pluggable:

- VALIDATORS[kind](env, staging) raises mirror_store.PromotionError when the
  staged generation does not reconstruct exactly (source generations
  register theirs from mirror_source.py);
- PACKERS[kind](env, key, gen_dir, have) -> directory to send for a pull,
  given the generation id the puller already has (None for none). The
  default sends the generation directory as it is.

Archives are read with tarfile in stream mode and accept only regular files
and directories with safe relative names.

`rt` (rwthreads) and `ms` (mirror_store) are injected by rwthreads.py.
"""

from __future__ import annotations

import contextlib
import json
import os
import subprocess
import tarfile
from typing import Any

rt: Any = None  # injected
ms: Any = None  # injected

VALIDATORS = {"root": None, "conversation": None}
PACKERS = {"root": None, "conversation": None}

EX_NONE = 3  # fetch-generation: no current generation


class TransportError(Exception):
    pass


# ---------------------------------------------------------------------------
# tar streams
# ---------------------------------------------------------------------------


def write_tar(directory, fileobj):
    """Stream every regular file and directory under `directory` (sorted,
    names relative, no owner names) into fileobj."""
    with tarfile.open(fileobj=fileobj, mode="w|", format=tarfile.PAX_FORMAT) as tf:
        for dirpath, dirnames, filenames in os.walk(directory):
            dirnames.sort()
            rel_dir = os.path.relpath(dirpath, directory)
            if rel_dir != ".":
                ti = tf.gettarinfo(dirpath, arcname=rel_dir)
                ti.uname = ti.gname = ""
                tf.addfile(ti)
            for name in sorted(filenames):
                full = os.path.join(dirpath, name)
                if os.path.islink(full) or not os.path.isfile(full):
                    raise TransportError("not a regular file: %s" % os.path.relpath(full, directory))
                arc = os.path.relpath(full, directory)
                ti = tf.gettarinfo(full, arcname=arc)
                ti.uname = ti.gname = ""
                with open(full, "rb") as f:
                    tf.addfile(ti, f)


def read_tar(fileobj, dest):
    """Extract a stream into an existing private directory. Only regular
    files and directories with safe names; files 0600, directories 0700."""
    count = 0
    with tarfile.open(fileobj=fileobj, mode="r|") as tf:
        for m in tf:
            name = m.name
            while name.startswith("./"):
                name = name[2:]
            if name in ("", "."):
                continue
            if not ms.safe_relpath(name):
                raise TransportError("unsafe name in archive: %r" % m.name)
            target = os.path.join(dest, name)
            if m.isdir():
                os.makedirs(target, mode=0o700, exist_ok=True)
                continue
            if not m.isfile():
                raise TransportError("not a regular file in archive: %r" % m.name)
            os.makedirs(os.path.dirname(target), mode=0o700, exist_ok=True)
            src = tf.extractfile(m)
            fd = os.open(target, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            with os.fdopen(fd, "wb") as out:
                while True:
                    chunk = src.read(1 << 20)
                    if not chunk:
                        break
                    out.write(chunk)
            count += 1
    return count


# ---------------------------------------------------------------------------
# push: controller -> authority
# ---------------------------------------------------------------------------


def push_generation(env, kind, record, staging, dest=None):
    """Send a staged generation to the authority, or (peer topology, B19) to
    the peer `dest`. The staging directory is left in place (the caller
    discards it). -> (result, detail) where result is "promoted", "rejected"
    or "unreachable"."""
    ms.write_record(staging, record)
    cmd = ["receive-generation", "--kind", kind]
    if dest:
        cmd = rt.peer_sync.peer_args(env, cmd)  # carries the membership fingerprint (B6)
    argv = rt.ssh_argv(env, rt.remote_command(cmd), keepalive=True, dest=dest)
    try:
        proc = subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE)
    except OSError as e:
        return "unreachable", str(e)
    try:
        rt.fault_point(("source" if kind == "root" else "conversation") + ".transfer")
        write_tar(staging, proc.stdin)
        proc.stdin.close()
    except (BrokenPipeError, OSError, TransportError) as e:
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
        if isinstance(res, dict) and res.get("result") in ("promoted", "rejected"):
            return res["result"], res.get("detail") or res.get("generation_id")
    return "unreachable", "no result (exit %s)" % rc


def cmd_receive_generation(env, args):
    """Authority: read one generation tar on stdin, promote or reject it,
    print one JSON result line."""
    if len(args) != 2 or args[0] != "--kind" or args[1] not in ms.KINDS:
        return rt.usage_error("receive-generation --kind root|conversation")
    kind = args[1]
    if not env.is_authority():
        rt.err("receive-generation runs on the authority")
        return rt.EX_FAIL
    staging = ms.new_staging(env, kind, "incoming")
    try:
        read_tar(os.fdopen(os.dup(0), "rb"), staging)
    except (TransportError, tarfile.TarError, OSError, EOFError) as e:
        ms.discard(staging)
        rt.sys.stdout.write(rt.jdump({"result": "rejected", "detail": "bad archive: %s" % e}) + "\n")
        return 0
    record = rt.read_json(os.path.join(staging, ms.RECORD_NAME))
    if not isinstance(record, dict) or rt.validate_generation_record(record):
        ms.discard(staging)
        rt.sys.stdout.write(rt.jdump({"result": "rejected", "detail": "bad record"}) + "\n")
        return 0
    validator = VALIDATORS.get(kind)
    result, detail = ms.promote_on_authority(
        env, kind, record, staging,
        validate=(lambda s: validator(env, s)) if validator else None)
    rt.sys.stdout.write(rt.jdump({"result": result, "generation_id": record["generation_id"],
                                  "detail": detail}) + "\n")
    return 0


# ---------------------------------------------------------------------------
# pull: authority -> another host
# ---------------------------------------------------------------------------


def cmd_fetch_generation(env, args):
    """Authority: write the current generation of <kind>/<key> as a tar
    stream on stdout. `--have <gid>` names what the caller already holds."""
    kind = key = have = gid = None
    i = 0
    try:
        while i < len(args):
            if args[i] == "--kind":
                kind = args[i + 1]
            elif args[i] == "--key":
                key = args[i + 1]
            elif args[i] == "--have":
                have = args[i + 1]
            elif args[i] == "--gid":  # B19: one named generation (a checkpoint's payload)
                gid = args[i + 1]
            else:
                raise ValueError
            i += 2
    except (IndexError, ValueError):
        kind = None
    if kind not in ms.KINDS or not key or not ms.safe_relpath(key) or "/" in key:
        return rt.usage_error("fetch-generation --kind root|conversation --key <key> [--have <gid>] [--gid <gid>]")
    if not env.is_authority():
        rt.err("fetch-generation runs on the authority")
        return rt.EX_FAIL
    rec = ms.read_current(env, kind, key) if gid is None else ms.read_generation(env, kind, key, gid)
    if rec is None:
        return EX_NONE
    gen_dir = ms.generation_dir(env, kind, key, rec["generation_id"])
    packer = PACKERS.get(kind)
    src = packer(env, key, gen_dir, have) if packer else gen_dir
    out = os.fdopen(os.dup(1), "wb")
    try:
        write_tar(src, out)
        out.flush()
    finally:
        out.close()
        if src != gen_dir:
            ms.discard(src)
    return 0


def pull_generation(env, kind, key, have=None):
    """Fetch the authority's current generation into a local staging
    directory, promote a local copy and report it complete.
    -> (result, detail): "promoted", "current" (already held), "none",
    "rejected" or "unreachable"."""
    args = ["fetch-generation", "--kind", kind, "--key", key]
    if have:
        args += ["--have", have]
    argv = rt.ssh_argv(env, rt.remote_command(args), keepalive=True)
    staging = ms.new_staging(env, kind, key)
    try:
        proc = subprocess.Popen(argv, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE)
    except OSError as e:
        ms.discard(staging)
        return "unreachable", str(e)
    try:
        read_tar(proc.stdout, staging)
    except (TransportError, tarfile.TarError, OSError, EOFError) as e:
        with contextlib.suppress(OSError):
            proc.kill()
        proc.wait()
        ms.discard(staging)
        return ("none", "") if proc.returncode == EX_NONE else ("unreachable", "receive failed: %s" % e)
    proc.stderr.read()
    rc = proc.wait()
    if rc == EX_NONE:
        ms.discard(staging)
        return "none", ""
    if rc != 0:
        ms.discard(staging)
        return "unreachable", "exit %s" % rc
    record = rt.read_json(os.path.join(staging, ms.RECORD_NAME))
    if not isinstance(record, dict) or rt.validate_generation_record(record) \
            or ms.key_of(kind, record) != key:
        ms.discard(staging)
        return "rejected", "bad record"
    gid = record["generation_id"]
    mine = ms.read_current(env, kind, key)
    if mine is not None and mine.get("generation_id") == gid:
        ms.discard(staging)
        result, detail = "current", gid
    else:
        validator = VALIDATORS.get(kind)
        result, detail = ms.promote_local_copy(
            env, kind, record, staging,
            validate=(lambda s: validator(env, s)) if validator else None)
        if result != "promoted":
            return result, detail
    rc, out, _e = rt.capture_remote(env, ["mark-complete", "--kind", kind, "--key", key,
                                          "--gid", gid, "--host", env.host()])
    if rc != 0:
        return ("promoted" if result == "promoted" else result), "%s (mark-complete pending)" % gid
    return result, gid


def cmd_mark_complete(env, args):
    """Authority: record that a host holds a complete copy of a generation."""
    opts = {}
    i = 0
    try:
        while i < len(args):
            if args[i] not in ("--kind", "--key", "--gid", "--host"):
                raise ValueError
            opts[args[i][2:]] = args[i + 1]
            i += 2
    except (IndexError, ValueError):
        opts = {}
    if opts.get("kind") not in ms.KINDS or not opts.get("key") or not opts.get("gid") \
            or not rt.HOST_RE.match(opts.get("host", "")):
        return rt.usage_error("mark-complete --kind K --key KEY --gid GID --host HOST")
    if not env.is_authority():
        rt.err("mark-complete runs on the authority")
        return rt.EX_FAIL
    hosts = ms.mark_complete(env, opts["kind"], opts["key"], opts["gid"], opts["host"])
    if hosts is None:
        rt.err("unknown generation %s" % opts["gid"])
        return rt.EX_FAIL
    rt.sys.stdout.write(rt.jdump({"complete_hosts": hosts}) + "\n")
    return 0
