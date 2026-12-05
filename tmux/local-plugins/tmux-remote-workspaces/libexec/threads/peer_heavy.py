"""peer_heavy -- heavy mirroring, checkpoints, uniform roots and the peer loop (B19-B21).

In the peer topology every peer is its own authority for what it owns
(B7): the existing capture code (mirror_conv.snapshot_conversation,
mirror_source.capture_source) promotes locally, and this module fans each
generation out to every other peer.

  authorize(st, kind, record)        mirror_store.authorize_locked in the peer
                                     topology: the receiver's own winning claims
  checkpoints (B20)                  peer/checkpoints/<key>/<checkpoint_id>.json,
                                     replicated by register_kind(); `holders`
                                     (host IDs) is a grow-only set a peer adds
                                     itself to only after both payloads verify
  Heavy passes                       capture owned threads and thread-less roots,
                                     checkpoint, fan out (push_generation with an
                                     explicit destination), pull what is missing
  roots add / roots (B21)            thread-less roots: a root claim with no thread
  peer-loop / peer-up (B19)          the per-peer daemon

Thread-less roots (B21). The generation records of P2 name a thread, so a root
without a thread uses `rootless_id(root_id)`, a fixed uuid5 of the root ID, as
the generation's `thread_id`; no thread record exists under it and the root
claim (thread_id null) is the authority. Checkpoint key `root-<root_id>`.

Light state (W3) is optional: `peer_light.run_pass(env, reasons)` and
`peer_light.light_due(env)` are called when that module exists.

Not a script: rwthreads.py injects `rt`, `ps`, `pc`, `psy`, `pcli`, `ms`, `mt`,
`mc`, `msrc`, `mr`, `ml`.
"""

from __future__ import annotations

import contextlib
import fcntl
import hashlib
import json
import os
import re
import select
import shutil
import subprocess
import sys
import tarfile
import time
import uuid
from typing import Any

import peer_store as _pstore  # the Kind base class (the module itself is injected as `ps`)

rt: Any = None   # rwthreads
ps: Any = None   # peer_store
pc: Any = None   # peer_config
psy: Any = None  # peer_sync
pcli: Any = None  # peer_cli
ms: Any = None   # mirror_store
mt: Any = None   # mirror_transport
mc: Any = None   # mirror_conv
msrc: Any = None  # mirror_source
mr: Any = None   # mirror_rules
ml: Any = None   # mirror_loop

ROOTLESS_NS = uuid.UUID("5d0f6a1e-6f0b-4f7e-9d2c-7b1d3a4c8e21")
KEY_RE = re.compile(r"^(?:[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}|root-[0-9]{1,20})$")
RETRY_CAP_SECONDS = 60.0
# Receiver-side reasons that mean "I have not seen the claims yet": sync, retry once.
STALE_VIEW = ("unknown_thread", "no_root_claim", "root_claim_lost", "not_owner", "stale_epoch",
              "no_worktree_lock", "root_mismatch", "unknown_binding", "not_controller")


# ---------------------------------------------------------------------------
# ids, paths, logging
# ---------------------------------------------------------------------------


def rootless_id(root_id):
    """The generation `thread_id` of a thread-less root (B21)."""
    return str(uuid.uuid5(ROOTLESS_NS, "rw-root:%s" % root_id))


def key_of(thread_id, root_id):
    return thread_id if thread_id else "root-%s" % root_id


def loop_dir(env):
    return env.p("peer-loop")


def _jprint(obj):
    sys.stdout.write(rt.jdump(obj) + "\n")
    sys.stdout.flush()


def _log(env, msg):
    path = os.path.join(loop_dir(env), "log")
    try:
        if os.path.getsize(path) > 256 * 1024:
            os.replace(path, path + ".1")
    except OSError:
        pass
    with contextlib.suppress(OSError):
        rt.private_dir(loop_dir(env))
        fd = os.open(path, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
        try:
            os.write(fd, ("%s %s\n" % (rt.iso(rt.now_ts()), msg)).encode("utf-8", "replace"))
        finally:
            os.close(fd)


@contextlib.contextmanager
def heavy_lock(env):
    """One heavy operation (loop pass or take release) per host at a time."""
    rt.private_dir(env.state)
    rt.private_dir(loop_dir(env))
    fd = os.open(os.path.join(loop_dir(env), "heavy.lock"), os.O_RDWR | os.O_CREAT, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        yield
    finally:
        os.close(fd)


# ---------------------------------------------------------------------------
# authorization of received generations (B19)
# ---------------------------------------------------------------------------


def authorize(st, kind, record):
    """None when this peer's own winning claims agree with the record: the
    sending host owns the thread (or, for a thread-less root, the root) at the
    record's epoch and holds the root claim. Used for received and local
    promotions alike (mirror_store.authorize_locked, peer topology)."""
    env = st.env
    src = env.peer().by_alias(record.get("source_host"))
    if src is None or src["role"] != "peer":
        return "unknown_source_host"
    tid, rid = record.get("thread_id"), record.get("root_id")
    if kind == "root":
        claim = ps.read_claim(st, rid) if rid else None
        if claim is None or not ps._valid_claim(claim):
            return "no_root_claim"
        if tid == rootless_id(rid):
            if claim.get("thread_id") is not None:
                return "no_worktree_lock"
            if claim["owner_host_id"] != src["host_id"]:
                return "root_claim_lost"
            if claim["root_epoch"] != record.get("control_epoch"):
                return "stale_epoch"
            return None
    thread = st.load_thread(tid)
    if thread is None:
        return "unknown_thread"
    if thread.get("owner_host_id") != src["host_id"]:
        return "not_owner"
    if thread.get("control_epoch") != record.get("control_epoch"):
        return "stale_epoch"
    if kind == "root":
        if thread.get("root_id") != rid:
            return "root_mismatch"
        if claim["owner_host_id"] != src["host_id"]:
            return "root_claim_lost"
        if claim.get("thread_id") not in (tid, None):
            return "no_worktree_lock"
        return None
    b = record.get("binding") or {}
    if not any(x.get("host") == b.get("host") and x.get("provider") == b.get("provider")
               and x.get("session_id") == b.get("session_id") for x in thread.get("bindings", [])):
        return "unknown_binding"
    return None


# ---------------------------------------------------------------------------
# checkpoints (B20)
# ---------------------------------------------------------------------------


def cp_root(st):
    return os.path.join(st.root, "checkpoints")


def cp_path(st, key, cid):
    return os.path.join(cp_root(st), key, cid + ".json")


def valid_checkpoint(rec):
    if not isinstance(rec, dict):
        return False
    key, tid = rec.get("key"), rec.get("thread_id")
    ok = (isinstance(rec.get("checkpoint_id"), str) and rt.GID_RE.match(rec["checkpoint_id"])
          and isinstance(key, str) and KEY_RE.match(key)
          and (tid is None or rt.norm_uuid(tid) == tid)
          and key == key_of(tid, rec.get("root_id"))
          and isinstance(rec.get("root_id"), str) and rt.ROOT_ID_RE.match(rec["root_id"])
          and isinstance(rec.get("source_generation_id"), str) and rt.GID_RE.match(rec["source_generation_id"])
          and (rec.get("conversation_generation_id") is None
               or (isinstance(rec["conversation_generation_id"], str)
                   and rt.GID_RE.match(rec["conversation_generation_id"])))
          and (tid is not None) == (rec.get("conversation_generation_id") is not None)
          and isinstance(rec.get("tree_hash"), str) and rt.HEX64_RE.match(rec["tree_hash"])
          and isinstance(rec.get("source_fingerprint"), str) and rt.HEX64_RE.match(rec["source_fingerprint"])
          and (rec.get("transcript_fingerprint") is None
               or (isinstance(rec["transcript_fingerprint"], str) and rt.HEX64_RE.match(rec["transcript_fingerprint"])))
          and isinstance(rec.get("root_claim"), dict)
          and (rec.get("thread_claim") is None or isinstance(rec["thread_claim"], dict))
          and isinstance(rec.get("created_at"), str) and rt.parse_iso(rec["created_at"]) is not None
          and isinstance(rec.get("holders"), list)
          and all(rt.norm_uuid(h) == h for h in rec["holders"]))
    return bool(ok)


def read_checkpoint(st, key, cid):
    rec = rt.read_json(cp_path(st, key, cid))
    return rec if valid_checkpoint(rec) else None


def list_checkpoints(st, key=None):
    """Valid checkpoint records, oldest first (checkpoint IDs sort by time)."""
    out = []
    keys = [key] if key else []
    if not key:
        with contextlib.suppress(OSError):
            keys = sorted(os.listdir(cp_root(st)))
    for k in keys:
        if not KEY_RE.match(k):
            continue
        try:
            names = sorted(os.listdir(os.path.join(cp_root(st), k)))
        except OSError:
            continue
        for n in names:
            if n.endswith(".json") and not n.startswith("."):
                rec = rt.read_json(os.path.join(cp_root(st), k, n))
                if valid_checkpoint(rec) and rec["key"] == k:
                    out.append(rec)
    out.sort(key=lambda r: (r["key"], r["checkpoint_id"]))
    return out


def latest_checkpoint(st, key):
    rows = list_checkpoints(st, key)
    return rows[-1] if rows else None


def write_checkpoint(env, st, rec, kick=True):
    rt.private_dir(os.path.join(cp_root(st), rec["key"]))
    rt.write_json_atomic(cp_path(st, rec["key"], rec["checkpoint_id"]), rec)
    if kick:
        ps.kick(env, "checkpoint")


def add_holder(env, st, key, cid, host_id):
    """Add `host_id` to the checkpoint's holders (the caller holds st.lock()).
    -> the record, or None when it is unknown."""
    rec = read_checkpoint(st, key, cid)
    if rec is None:
        return None
    if host_id not in rec["holders"]:
        rec["holders"] = sorted(set(rec["holders"]) | {host_id})
        write_checkpoint(env, st, rec)
    return rec


class CheckpointsKind(_pstore.Kind):
    """Checkpoint records replicate whole; `holders` is a grow-only set, so a
    merge is a union and nothing is ever lost to an older copy."""

    name = "checkpoints"
    empty = {}

    def digest(self, env, st):
        return {r["checkpoint_id"]: sorted(r["holders"]) for r in list_checkpoints(st)}

    def export(self, env, st, remote, budget, full=None):
        remote = remote if isinstance(remote, dict) else {}
        out = []
        for r in list_checkpoints(st):
            have = remote.get(r["checkpoint_id"])
            if not isinstance(have, list) or set(r["holders"]) - set(h for h in have if isinstance(h, str)):
                out.append(r)
        return out, False

    def apply(self, env, st, records):
        n = 0
        known = {e["host_id"] for e in env.peer().roster}
        for r in records:
            if not valid_checkpoint(r):
                continue
            holders = sorted(set(h for h in r["holders"] if h in known))
            cur = read_checkpoint(st, r["key"], r["checkpoint_id"])
            if cur is None:
                write_checkpoint(env, st, dict(r, holders=holders), kick=False)
                n += 1
            else:
                merged = sorted(set(cur["holders"]) | set(holders))
                if merged != cur["holders"]:
                    write_checkpoint(env, st, dict(cur, holders=merged), kick=False)
                    n += 1
        return n


def verify_payloads(env, cp):
    """Problems (a list of strings, empty = ok) with this host's copy of both
    payloads a checkpoint names: present, hash-complete and matching the
    fingerprints the checkpoint records."""
    problems = []
    pairs = [("root", cp["root_id"], cp["source_generation_id"], cp["source_fingerprint"])]
    if cp.get("conversation_generation_id"):
        pairs.append(("conversation", cp["thread_id"], cp["conversation_generation_id"],
                      cp.get("transcript_fingerprint")))
    for kind, key, gid, want in pairs:
        gk = key if kind == "conversation" else cp["root_id"]
        rec = ms.read_generation(env, kind, gk, gid)
        if rec is None:
            problems.append("%s generation %s is not held" % (kind, gid))
            continue
        gdir = ms.generation_dir(env, kind, gk, gid)
        problems += ["%s %s: %s" % (kind, gid, p) for p in ms.check_payload(rec, gdir)]
        if rec.get("content_fingerprint") != want:
            problems.append("%s %s: fingerprint differs from the checkpoint" % (kind, gid))
    return problems


def self_hold(env, st, cp):
    """B20: add this host to the holders after both payloads verify locally.
    -> (record, problems)."""
    me = ps.self_id(env)
    problems = verify_payloads(env, cp)
    if problems:
        return cp, problems
    with st.lock():
        rec = add_holder(env, st, cp["key"], cp["checkpoint_id"], me)
    return (rec or cp), []


def cmd_checkpoint_hold(env, args):
    """Peer call: stdin is a checkpoint record. Merge it, verify this host's
    payloads and, only if they verify, add this host to the holders."""
    if args or not env.peer_call:
        return rt.usage_error("checkpoint-hold   (peer call; checkpoint record on stdin)")
    try:
        cp = json.loads(sys.stdin.buffer.read().decode("utf-8", "replace"))
    except ValueError:
        cp = None
    if not valid_checkpoint(cp):
        rt.err("checkpoint-hold needs a checkpoint record on stdin")
        return rt.EX_USAGE
    st = rt.Store(env)
    with st.lock():
        CheckpointsKind().apply(env, st, [cp])
        cur = read_checkpoint(st, cp["key"], cp["checkpoint_id"]) or cp
    rec, problems = self_hold(env, st, cur)
    _jprint({"result": "held" if not problems else "refused", "problems": problems, "checkpoint": rec})
    return 0 if not problems else rt.EX_FAIL


def holder_aliases(env, cp):
    pcfg = env.peer()
    return [pcfg.alias_of(h) or h for h in cp["holders"]]


# ---------------------------------------------------------------------------
# live tree hash, light-state reads (W3 is optional)
# ---------------------------------------------------------------------------


def live_tree_hash(env, root_rel, expect_fp):
    """sha256 of the working tree's files (path, type, mode, hash or link
    target), or None when the tree no longer fingerprints as `expect_fp`
    (it changed since the generation was captured)."""
    root_abs = os.path.join(os.path.realpath(env.home), root_rel)
    try:
        rules = mr.resolve_rules(env, root_abs)
        ut = msrc.scan_tree(env, root_abs, rules)
        msrc.hash_tree(ut, rules.manifest_fingerprint)
    except (msrc.Mutated, msrc.BuildError, OSError):
        return None
    if expect_fp and ut.fp != expect_fp:
        return None
    files = [[e["path"], e["type"], e["mode"], e.get("sha256", e.get("target"))]
             for e in sorted(ut.view.entries, key=lambda e: os.fsencode(e["path"]))]
    return hashlib.sha256(json.dumps(files, sort_keys=True, separators=(",", ":"),
                                     ensure_ascii=True).encode("ascii")).hexdigest()


def light_map(env, root_id):
    """W3's replicated file map of a root (B16), or None when none exists."""
    m = rt.read_json(os.path.join(env.authority_dir(), "light", "maps", "%s.json" % root_id))
    return m if isinstance(m, dict) else None


def light_transcript_path(env, thread_id):
    p = os.path.join(env.authority_dir(), "light", "transcripts", "%s.jsonl" % thread_id)
    return p if os.path.isfile(p) else None


def light_module():
    m = sys.modules.get("peer_light")
    if m is None:
        try:
            import importlib
            m = importlib.import_module("peer_light")
        except Exception:  # noqa: BLE001 -- W3 may not exist in this checkout
            return None
    return m if callable(getattr(m, "run_pass", None)) else None


def light_wait(env):
    """Seconds until the next light pass is due; 0 when due now; None when
    there is no light state or no deadline."""
    m = light_module()
    fn = getattr(m, "light_due", None) if m is not None else None
    if not callable(fn):
        return None
    try:
        v = fn(env)
    except Exception:  # noqa: BLE001
        return None
    if v is True:
        return 0.0
    if isinstance(v, (int, float)) and not isinstance(v, bool):
        return max(0.0, float(v))
    return None


def run_light(env, reasons):
    m = light_module()
    if m is None:
        return None
    try:
        return m.run_pass(env, sorted(reasons))
    except Exception as e:  # noqa: BLE001 -- the light pass never stops heavy work
        _log(env, "light pass: %s" % e)
        return {"error": str(e)}


# ---------------------------------------------------------------------------
# capture and checkpoint creation
# ---------------------------------------------------------------------------


def rootless_view(env, claim):
    """The thread-shaped dict capture_source needs for a thread-less root."""
    return {"thread_id": rootless_id(claim["root_id"]), "root": claim["root"], "root_id": claim["root_id"],
            "controller": env.host(), "control_epoch": claim["root_epoch"],
            "worktree_lock": claim["root_id"], "error": None, "status": None}


def make_checkpoint(env, key, thread, claim):
    """B20: pair this host's current source generation (and conversation
    generation, for a thread) when both were promoted under the current
    claims; write a new record unless the newest one already names the pair.
    -> (record or None, "created" | "existing" | reason)."""
    st = rt.Store(env)
    me = env.host()
    rid = claim["root_id"]
    tid = thread["thread_id"] if thread else rootless_id(rid)
    epoch = thread["control_epoch"] if thread else claim["root_epoch"]
    src = ms.read_current(env, "root", rid)
    if src is None or src.get("source_host") != me or src.get("thread_id") != tid \
            or src.get("control_epoch") != epoch:
        return None, "no_source"
    conv = None
    if thread:
        conv = ms.read_current(env, "conversation", tid)
        if conv is None or conv.get("source_host") != me or conv.get("control_epoch") != epoch:
            return None, "no_conversation"
    tclaim = ({"control_epoch": thread["control_epoch"], "owner_host_id": thread["owner_host_id"]}
              if thread else None)
    rclaim = {"root_epoch": claim["root_epoch"], "owner_host_id": claim["owner_host_id"],
              "thread_id": claim.get("thread_id")}
    with st.lock():
        latest = latest_checkpoint(st, key)
    if latest and latest["source_generation_id"] == src["generation_id"] \
            and latest["conversation_generation_id"] == (conv["generation_id"] if conv else None) \
            and latest["thread_claim"] == tclaim and latest["root_claim"] == rclaim:
        return latest, "existing"
    tree_hash = live_tree_hash(env, claim["root"], src["content_fingerprint"])
    if tree_hash is None:
        return None, "changed"
    rec = {"checkpoint_id": rt.new_generation_id(rt.now_ts()), "key": key,
           "thread_id": thread["thread_id"] if thread else None, "root_id": rid,
           "root": claim["root"], "root_kind": src.get("root_kind"),
           "source_generation_id": src["generation_id"],
           "conversation_generation_id": conv["generation_id"] if conv else None,
           "tree_hash": tree_hash, "source_fingerprint": src["content_fingerprint"],
           "transcript_fingerprint": conv["content_fingerprint"] if conv else None,
           "thread_claim": tclaim, "root_claim": rclaim, "created_at": rt.iso(rt.now_ts()),
           "holders": [ps.self_id(env)]}
    with st.lock():
        write_checkpoint(env, st, rec)
    return rec, "created"


def capture_thread(env, thread, force=False):
    """Capture one owned thread: conversation, source, checkpoint.
    -> ({"conversation", "source", "checkpoint", "checkpoint_result"}, checkpoint
    or None). `force` ignores the hot/recent eligibility (a take mirrors any
    thread)."""
    st = rt.Store(env)
    tid, rid = thread["thread_id"], thread.get("root_id")
    if not thread.get("root") or not rid:
        return {"result": "no_root"}, None
    with st.lock():
        thread = st.load_thread(tid) or thread
        why = ps.authorize_claims(st, thread, {"root_id": rid})
        claim = ps.read_claim(st, rid)
        view = dict(thread)
        view["root_pinned"] = True if force else mc.thread_view(env, st, thread)["root_pinned"]
    if force:
        view["pinned"] = True
    if mc.eligibility(env, view) is None:
        return {"result": "ineligible"}, None
    if why is not None or claim is None:
        return {"result": why or "no_root_claim"}, None
    out = {}
    try:
        out["conversation"], _d = mc.snapshot_conversation(env, view)
    except Exception as e:  # noqa: BLE001
        _log(env, "conversation %s: %s" % (tid, e))
        out["conversation"] = "error"
    try:
        out["source"], _d = msrc.capture_source(env, thread)
    except Exception as e:  # noqa: BLE001
        _log(env, "source %s: %s" % (rid, e))
        out["source"] = "error"
    cp, how = make_checkpoint(env, tid, thread, claim)
    out["checkpoint"] = cp["checkpoint_id"] if cp else None
    out["checkpoint_result"] = how
    return out, cp


def capture_rootless(env, claim, force=False):
    rid, rel = claim["root_id"], claim["root"]
    if mr.eligibility(env, rel)["status_only"]:
        return {"result": "status_only"}, None
    if not os.path.isdir(os.path.join(os.path.realpath(env.home), rel)):
        return {"result": "no_root"}, None
    out = {}
    try:
        out["source"], _d = msrc.capture_source(env, rootless_view(env, claim))
    except Exception as e:  # noqa: BLE001
        _log(env, "source %s: %s" % (rid, e))
        out["source"] = "error"
    cp, how = make_checkpoint(env, key_of(None, rid), None, claim)
    out["checkpoint"] = cp["checkpoint_id"] if cp else None
    out["checkpoint_result"] = how
    return out, cp


# ---------------------------------------------------------------------------
# fan out and pull
# ---------------------------------------------------------------------------


def _push_state_path(env):
    return os.path.join(env.authority_dir(), "push-state.json")


def _push_state(env):
    doc = rt.read_json(_push_state_path(env))
    return doc if isinstance(doc, dict) else {}


def _note_pushed(env, alias, kind, key, gid):
    doc = _push_state(env)
    row = doc.get(alias) if isinstance(doc.get(alias), dict) else {}
    row["%s:%s" % (kind, key)] = gid
    doc[alias] = row
    rt.write_private_json(_push_state_path(env), doc)


def _build_payload(env, kind, key, gdir, have):
    """-> (staging dir, its record): a self-contained payload of one held
    generation for a peer that holds `have` (or nothing)."""
    if kind == "root":
        out = mt.PACKERS["root"](env, key, gdir, have)
    else:
        out = ms.new_staging(env, kind, key)
        try:
            for name in os.listdir(gdir):
                shutil.copyfile(os.path.join(gdir, name), os.path.join(out, name))
        except BaseException:
            ms.discard(out)
            raise
    rec = rt.read_json(os.path.join(out, ms.RECORD_NAME))
    if not isinstance(rec, dict):
        ms.discard(out)
        raise ms.PromotionError("pack_failed", "no record")
    return out, rec


def push_payload(env, dest, kind, key, gid):
    """Send one held generation to the peer `dest`. -> "pushed" | "held" |
    "unreachable" | "rejected: <why>"."""
    rec = ms.read_generation(env, kind, key, gid)
    if rec is None:
        return "rejected: generation %s not held here" % gid
    gdir = ms.generation_dir(env, kind, key, gid)
    have = _push_state(env).get(dest, {}).get("root:%s" % key) if kind == "root" else None
    synced = False
    for _attempt in range(4):
        try:
            staging, srec = _build_payload(env, kind, key, gdir, have)
        except (ms.PromotionError, OSError) as e:
            return "rejected: %s" % e
        try:
            res, detail = mt.push_generation(env, kind, srec, staging, dest=dest)
        finally:
            ms.discard(staging)
        d = str(detail)
        if res == "promoted" or "generation_exists" in d:
            _note_pushed(env, dest, kind, key, gid)
            return "pushed" if res == "promoted" else "held"
        if res == "unreachable":
            return "unreachable"
        if "missing_base" in d and have:
            have = None
            continue
        if not synced and any(s in d for s in STALE_VIEW):
            synced = True
            psy.sync_all(env, only=[dest])
            continue
        return "rejected: %s" % d
    return "rejected: gave up"


def push_checkpoint(env, st, cp, dest):
    """Send both payloads of `cp` to `dest`, then ask it to verify and hold.
    -> (result string, updated record)."""
    r = push_payload(env, dest, "root", cp["root_id"], cp["source_generation_id"])
    if r in ("pushed", "held") and cp.get("conversation_generation_id"):
        r = push_payload(env, dest, "conversation", cp["thread_id"], cp["conversation_generation_id"])
    if r not in ("pushed", "held"):
        return r, cp
    rc, out, errtext = psy.run_peer(env, dest, ["checkpoint-hold"], stdin_text=rt.jdump(cp) + "\n",
                                    timeout=env.connect_timeout + 900)
    if psy.unreachable(rc):
        return "unreachable", cp
    reply = None
    for line in out.splitlines()[::-1]:
        try:
            v = json.loads(line)
        except ValueError:
            continue
        if isinstance(v, dict) and "result" in v:
            reply = v
            break
    if reply is None:
        return "rejected: %s" % (errtext.strip()[:200] or "no answer to checkpoint-hold"), cp
    new = reply.get("checkpoint")
    if valid_checkpoint(new):
        with st.lock():
            CheckpointsKind().apply(env, st, [new])
            cp = read_checkpoint(st, cp["key"], cp["checkpoint_id"]) or cp
    if reply.get("result") != "held":
        return "refused: %s" % "; ".join(reply.get("problems") or [])[:300], cp
    return "held", cp


def fan_out(env, st, cp, only=None):
    """Bring every other peer (or those in `only`) to hold `cp`. A peer that is
    already a holder is skipped. -> {alias: result}."""
    out = {}
    pcfg = env.peer()
    for e in pcfg.peers():
        if only is not None and e["alias"] not in only:
            continue
        with st.lock():
            cur = read_checkpoint(st, cp["key"], cp["checkpoint_id"]) or cp
        if e["host_id"] in cur["holders"]:
            continue
        res, cp = push_checkpoint(env, st, cur, e["alias"])
        out[e["alias"]] = res
    return out


def _fetch_into_staging(env, alias, kind, key, gid, have):
    args = ["fetch-generation", "--kind", kind, "--key", key, "--gid", gid]
    if have:
        args += ["--have", have]
    argv = rt.ssh_argv(env, rt.remote_command(psy.peer_args(env, args)), keepalive=True, dest=alias)
    staging = ms.new_staging(env, kind, key)
    try:
        proc = subprocess.Popen(argv, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    except OSError as e:
        ms.discard(staging)
        return None, "unreachable", str(e)
    try:
        mt.read_tar(proc.stdout, staging)
    except (mt.TransportError, tarfile.TarError, OSError, EOFError) as e:
        with contextlib.suppress(OSError):
            proc.kill()
        proc.wait()
        ms.discard(staging)
        return None, ("none" if proc.returncode == mt.EX_NONE else "unreachable"), str(e)
    proc.stderr.read()
    rc = proc.wait()
    if rc == mt.EX_NONE:
        ms.discard(staging)
        return None, "none", ""
    if rc != 0:
        ms.discard(staging)
        return None, "unreachable", "exit %s" % rc
    return staging, "ok", ""


def promote_historic(env, kind, key, record, staging):
    """Promote a generation pulled for a checkpoint. Its claims may be
    older than the current ones (a checkpoint is immutable history), so no
    claim check is made here: the checkpoint record names it. The pointer
    only moves forward. -> ("promoted" | "held" | "rejected", detail)."""
    problems = ms.check_payload(record, staging)
    if problems:
        ms.discard(staging)
        return "rejected", "invalid_payload: " + "; ".join(problems[:3])
    validator = mt.VALIDATORS.get(kind)
    if validator is not None:
        try:
            validator(env, staging)
        except ms.PromotionError as e:
            ms.discard(staging)
            return "rejected", str(e)
    st = rt.Store(env)
    with st.lock():
        try:
            ms._rename_into_place(env, kind, record, staging)
        except ms.PromotionError as e:
            ms.discard(staging)
            return ("held", str(e)) if "generation_exists" in str(e) else ("rejected", str(e))
        idx = ms.load_index(env, kind, key)
        gid = record["generation_id"]
        g = idx["generations"].get(gid)
        if g is None:
            g = {"created_at": record["created_at"], "complete_hosts": [],
                 "base_generation": record.get("base_generation"),
                 "control_epoch": record["control_epoch"], "thread_id": record["thread_id"]}
            idx["generations"][gid] = g
        g["complete_hosts"] = sorted(set(g["complete_hosts"]) | {env.host()})
        if idx.get("current") is None or gid > idx["current"]:
            idx["current"] = gid
            ms._write_current(env, kind, record)
        ms.save_index(env, kind, key, idx)
        ms._bump(st)
    return "promoted", gid


def pull_payload(env, alias, kind, key, gid):
    """Fetch one named generation from the peer `alias` and promote it.
    -> "pulled" | "held" | "unreachable" | "none" | "rejected: <why>"."""
    if ms.read_generation(env, kind, key, gid) is not None:
        return "held"
    cur = ms.read_current(env, kind, key) if kind == "root" else None
    have = cur["generation_id"] if cur else None
    for _attempt in range(2):
        staging, status, detail = _fetch_into_staging(env, alias, kind, key, gid, have)
        if staging is None:
            return status
        record = rt.read_json(os.path.join(staging, ms.RECORD_NAME))
        if not isinstance(record, dict) or rt.validate_generation_record(record) \
                or ms.key_of(kind, record) != key or record.get("generation_id") != gid:
            ms.discard(staging)
            return "rejected: bad record"
        res, detail = promote_historic(env, kind, key, record, staging)
        if res == "rejected" and "missing_base" in detail and have:
            have = None
            continue
        return "pulled" if res == "promoted" else ("held" if res == "held" else "rejected: %s" % detail)
    return "rejected: gave up"


def pull_checkpoint(env, st, cp, aliases):
    """Pull both payloads of `cp` from the first reachable holder in
    `aliases`, then add this host to the holders. -> result string."""
    last = "no_holder"
    for alias in aliases:
        parts = [("root", cp["root_id"], cp["source_generation_id"])]
        if cp.get("conversation_generation_id"):
            parts.append(("conversation", cp["thread_id"], cp["conversation_generation_id"]))
        ok = True
        for kind, key, gid in parts:
            r = pull_payload(env, alias, kind, key, gid)
            if r not in ("pulled", "held"):
                ok = False
                last = "%s: %s" % (alias, r)
                break
        if ok:
            rec, problems = self_hold(env, st, cp)
            return "held" if not problems else "refused: %s" % "; ".join(problems)[:200]
    return last


def sync_holding(env, st, summary):
    """Pull and self-hold for the newest checkpoint of every key this host
    does not own: a lagging or new peer catches up here."""
    me = ps.self_id(env)
    pcfg = env.peer()
    newest = {}
    with st.lock():
        for cp in list_checkpoints(st):
            newest[cp["key"]] = cp
    for key, cp in sorted(newest.items()):
        if me in cp["holders"]:
            continue
        have_local = not verify_payloads_cheap(env, cp)
        if have_local:
            rec, problems = self_hold(env, st, cp)
            summary[key] = "held" if not problems else "refused: %s" % "; ".join(problems)[:160]
            continue
        order = [e["alias"] for e in pcfg.peers() if e["host_id"] in cp["holders"]]
        summary[key] = pull_checkpoint(env, st, cp, order)
    return summary


def verify_payloads_cheap(env, cp):
    """Problems of the quick kind: a payload generation is not held at all."""
    probs = []
    if ms.read_generation(env, "root", cp["root_id"], cp["source_generation_id"]) is None:
        probs.append("source")
    if cp.get("conversation_generation_id") and \
            ms.read_generation(env, "conversation", cp["thread_id"], cp["conversation_generation_id"]) is None:
        probs.append("conversation")
    return probs


# ---------------------------------------------------------------------------
# the heavy pass (B19)
# ---------------------------------------------------------------------------


def owned_threads(env, st):
    with st.lock():
        rows = [t for t in st.list_threads() if ps.owns(env, t) and isinstance(t.get("thread_id"), str)]
    rows.sort(key=lambda t: t["thread_id"])
    return rows


def owned_rootless(env, st):
    me = ps.self_id(env)
    with st.lock():
        return [c for c in ps.list_claims(st) if c["owner_host_id"] == me and c.get("thread_id") is None]


def heavy_pass(env, only=None, pull=True):
    """Capture what this host owns, fan the newest checkpoints out, pull what
    it lacks. `only` (a set of thread IDs) limits capture to those threads and
    skips thread-less roots and pulls. -> a summary dict with "unreachable"
    set when some peer could not be reached."""
    st = rt.Store(env)
    summary = {"threads": {}, "roots": {}, "fanout": {}, "pull": {}, "unreachable": False}
    with heavy_lock(env):
        recover_lost(env, locked=True)  # B23: before anything is captured or pushed
        owned = {}
        for t in owned_threads(env, st):
            if only is not None and t["thread_id"] not in only:
                continue
            try:
                res, cp = capture_thread(env, t)
            except Exception as e:  # noqa: BLE001 -- a pass never raises
                _log(env, "thread %s: %s" % (t["thread_id"], e))
                res, cp = {"result": "error"}, None
            summary["threads"][t["thread_id"]] = res
            owned[t["thread_id"]] = t
        if only is None:
            for claim in owned_rootless(env, st):
                try:
                    res, _cp = capture_rootless(env, claim)
                except Exception as e:  # noqa: BLE001
                    _log(env, "root %s: %s" % (claim["root_id"], e))
                    res = {"result": "error"}
                summary["roots"][claim["root_id"]] = res
        # fan out the newest checkpoint of every key this host owns
        me = ps.self_id(env)
        newest = {}
        with st.lock():
            for cp in list_checkpoints(st):
                newest[cp["key"]] = cp
        for key, cp in sorted(newest.items()):
            if only is not None and key not in only:
                continue
            if cp["root_claim"].get("owner_host_id") != me:
                continue
            with st.lock():
                tr = st.load_thread(cp["thread_id"]) if cp["thread_id"] else None
                rc = ps.read_claim(st, cp["root_id"])
            mine = (ps.owns(env, tr) if tr else (rc is not None and rc.get("owner_host_id") == me
                                                 and rc.get("thread_id") is None))
            if not mine:
                continue
            res = fan_out(env, st, cp)
            if res:
                summary["fanout"][key] = res
                if any(v in ("unreachable",) for v in res.values()):
                    summary["unreachable"] = True
        if only is None and pull:
            sync_holding(env, st, summary["pull"])
            if any("unreachable" in str(v) for v in summary["pull"].values()):
                summary["unreachable"] = True
    return summary


def changed(summary):
    """True when a heavy pass wrote something other peers should learn."""
    return bool(summary.get("fanout") or summary.get("pull")
                or any(isinstance(v, dict) and v.get("checkpoint_result") == "created"
                       for v in list(summary.get("threads", {}).values()) + list(summary.get("roots", {}).values())))


# ---------------------------------------------------------------------------
# roots (B21)
# ---------------------------------------------------------------------------

ROOTS_USAGE = "roots [--json]   |   roots add <dir>"


def _resolve_dir(env, arg):
    """-> (home-relative path, None) or (None, reason)."""
    home = os.path.realpath(env.home)
    p = os.path.expanduser(arg)
    if not os.path.isabs(p):
        cand = os.path.abspath(p)
        p = cand if os.path.isdir(cand) else os.path.join(home, p)
    real = os.path.realpath(p)
    if not os.path.isdir(real):
        return None, "not a directory: %s" % arg
    if real == home or not real.startswith(home.rstrip("/") + "/"):
        return None, "%s is outside $HOME (or is $HOME itself)" % arg
    return os.path.relpath(real, home), None


def cmd_roots_add(env, args):
    if len(args) != 1:
        return rt.usage_error("roots add <dir>")
    pcfg = env.peer()
    rel, why = _resolve_dir(env, args[0])
    if rel is None:
        rt.err(why)
        return rt.EX_FAIL
    elig = mr.eligibility(env, rel)
    if elig["status_only"]:
        rt.err("%s is under never_mirror entry %s: it cannot enter the root registry" % (rel, elig["never_mirror_entry"]))
        return rt.EX_MODE
    rid = rt.root_id_of(rel)
    st = rt.Store(env)
    me = ps.self_id(env)
    with st.lock():
        held = ps.read_claim(st, rid)
        if held is not None and ps._valid_claim(held):
            if held["owner_host_id"] != me:
                rt.err("root %s is already owned by %s" % (rel, pcfg.alias_of(held["owner_host_id"]) or held["owner_host_id"]))
                return rt.EX_FAIL
            _jprint({"result": "unchanged", "root": rel, "root_id": rid, "kind": held["kind"],
                     "root_epoch": held["root_epoch"], "owner": env.host(), "thread_id": held.get("thread_id")})
            return 0
        for c in ps.list_claims(st):
            other = c.get("root")
            if isinstance(other, str) and other != rel and (
                    rel.startswith(other.rstrip("/") + "/") or other.startswith(rel.rstrip("/") + "/")):
                rt.err("%s overlaps the registered root %s" % (rel, other))
                return rt.EX_FAIL
        ps.write_claim(env, st, {"root_id": rid, "root": rel, "kind": ps.root_kind(env, rel), "root_epoch": 1,
                                 "owner_host_id": me, "owner": env.host(), "thread_id": None, "updated_at": None})
        claim = ps.read_claim(st, rid)
    _jprint({"result": "added", "root": rel, "root_id": rid, "kind": claim["kind"], "root_epoch": 1,
             "owner": env.host(), "thread_id": None})
    return 0


def recovery_records(env, root_id=None, thread_id=None):
    """B23 records (peer/recovery/<recovery_id>.json) naming this root or thread."""
    base = os.path.join(env.authority_dir(), "recovery")
    out = []
    with contextlib.suppress(OSError):
        for n in sorted(os.listdir(base)):
            rec = rt.read_json(os.path.join(base, n)) if n.endswith(".json") else None
            if isinstance(rec, dict) and ((root_id and rec.get("root_id") == root_id)
                                          or (thread_id and rec.get("thread_id") == thread_id)):
                pres = rec.get("preserved") or {}
                out.append({"recovery_id": rec.get("recovery_id") or n[:-5], "created_at": rec.get("created_at"),
                            "side": rec.get("side"), "ref": pres.get("ref"), "path": pres.get("path"),
                            "differing": (rec.get("fingerprints") or {}).get("differing")})
    return out


def recover_lost(env, locked=False):
    """B23 loser side (peer_take.recover_lost); never raises."""
    m = sys.modules.get("peer_take")
    fn = getattr(m, "recover_lost", None)
    if callable(fn):
        try:
            return fn(env, locked=locked)
        except Exception as e:  # noqa: BLE001
            _log(env, "recover_lost: %s" % e)
    return []


def roots_view(env):
    st = rt.Store(env)
    pcfg = env.peer()
    now = rt.now_ts()
    rows = []
    with st.lock():
        claims = ps.list_claims(st)
        cps = list_checkpoints(st)
    newest = {}
    for cp in cps:
        newest[cp["key"]] = cp
    for c in sorted(claims, key=lambda c: c["root"] or ""):
        rid = c["root_id"]
        cp = newest.get(key_of(c.get("thread_id"), rid))
        if cp is None and c.get("thread_id"):
            cp = newest.get(c["thread_id"])
        m = light_map(env, rid)
        at = rt.parse_iso(m.get("scanned_at")) if m else None
        holders = holder_aliases(env, cp) if cp else []
        peers_ids = {e["host_id"] for e in pcfg.peers(include_self=True)}
        rows.append({
            "root": c["root"], "root_id": rid, "kind": c["kind"],
            "owner": pcfg.alias_of(c["owner_host_id"]) or c["owner_host_id"], "owner_host_id": c["owner_host_id"],
            "root_epoch": c["root_epoch"], "thread_id": c.get("thread_id"),
            "latest_checkpoint": ({"checkpoint_id": cp["checkpoint_id"], "created_at": cp["created_at"]} if cp else None),
            "holders": holders,
            "takeable": [pcfg.alias_of(h) for h in cp["holders"] if h in peers_ids] if cp else [],
            "map_at": m.get("scanned_at") if m else None,
            "map_age_seconds": round(now - at, 1) if at is not None else None,
            "recovery": recovery_records(env, rid)})
    return rows


def cmd_roots(env, args):
    pcfg = env.peer()
    if args[:1] == ["add"]:
        reason = pcfg.block_reason()
        if pcfg.role != "peer" or reason:
            rt.err("observer is read-only" if pcfg.role == "observer" else "blocked in the peer topology (%s)" % reason)
            return rt.EX_MODE
        return cmd_roots_add(env, args[1:])
    as_json = False
    for a in args:
        if a == "--json":
            as_json = True
        else:
            return rt.usage_error(ROOTS_USAGE)
    rows = roots_view(env)
    if as_json:
        _jprint({"host": env.host(), "roots": rows})
        return 0
    if not rows:
        sys.stdout.write("no roots\n")
    for r in rows:
        cp = r["latest_checkpoint"]
        sys.stdout.write("%s  %s  owner %s  epoch %d%s  checkpoint %s  holders %s  map %s%s\n" % (
            r["root"], r["kind"], r["owner"], r["root_epoch"],
            ("  thread " + r["thread_id"]) if r["thread_id"] else "",
            cp["checkpoint_id"] if cp else "none", ",".join(r["holders"]) or "-",
            ("%ss" % r["map_age_seconds"]) if r["map_age_seconds"] is not None else "none",
            ("  recovery %d" % len(r["recovery"])) if r["recovery"] else ""))
    return 0


# ---------------------------------------------------------------------------
# the peer loop (B19)
# ---------------------------------------------------------------------------


class PeerLoop:
    def __init__(self, env):
        self.env = env
        self.cfg = ml.Settings(env)
        self.mloop = ml.Loop(env, self.cfg)  # only for take_kicks() of the mirror kick directory
        self.passes = 0
        self.last = {}
        self.started = rt.iso(rt.now_ts())
        self.triggers = {}
        self.unreachable = False

    def write_status(self):
        with contextlib.suppress(OSError):
            rt.write_private_json(os.path.join(loop_dir(self.env), "status.json"), {
                "pid": os.getpid(), "host": self.env.host(), "started_at": self.started,
                "updated_at": rt.iso(rt.now_ts()), "passes": self.passes,
                "triggers": self.triggers, "last": self.last})

    def run_pass(self, reasons, thread_ids=None, full=True):
        """sync_all, a heavy pass and (when W3 exists) a light pass.
        `thread_ids` limits heavy capture to those threads; `full` is a pass
        over everything this host owns plus pulls. -> the summary."""
        env = self.env
        for r in reasons:
            self.triggers[r] = self.triggers.get(r, 0) + 1
        summary = {"reasons": sorted(reasons)}
        sync = psy.sync_all(env)
        summary["sync"] = {a: r["result"] for a, r in sync.items()}
        unreachable = any(r["result"] == "unreachable" for r in sync.values())
        if full or thread_ids:
            try:
                heavy = heavy_pass(env, only=None if full else set(thread_ids))
            except Exception as e:  # noqa: BLE001 -- the loop outlives one bad pass
                _log(env, "heavy pass: %s" % e)
                heavy = {"error": str(e), "unreachable": False}
            summary["heavy"] = heavy
            unreachable = unreachable or bool(heavy.get("unreachable"))
            if changed(heavy):
                sync2 = psy.sync_all(env)  # holders and checkpoints replicate now
                summary["sync_after"] = {a: r["result"] for a, r in sync2.items()}
        light = run_light(env, reasons)
        if light is not None:
            summary["light"] = light
        self.unreachable = unreachable
        self.passes += 1
        self.last = summary
        _log(env, "pass %s%s" % (",".join(sorted(reasons)), " (peer unreachable)" if unreachable else ""))
        self.write_status()
        return summary


def _take_replication_kicks(env):
    names = ps.pending_kicks(env)
    reasons = set()
    for n in names:
        m = re.match(r"^[0-9]{20}-([a-z0-9-]+)\.kick$", n)
        reasons.add(m.group(1) if m else "safety")
    ps.clear_kicks(env, names)
    return reasons


def cmd_peer_loop(env, args):
    parsed = ml.parse_args(args)
    if parsed is None:
        return rt.usage_error("peer-loop [--tmux-server-pid <pid>] [--once]")
    tmux_pid, once = parsed
    pcfg = env.peer()
    if pcfg.role != "peer":
        rt.err("peer-loop runs on a peer")
        return rt.EX_MODE
    if tmux_pid is not None and not ml._pid_alive(tmux_pid):
        return 0
    rt.private_dir(env.state)
    rt.private_dir(loop_dir(env))
    lock_fd = ml._try_lock(os.path.join(loop_dir(env), "lock"))
    if lock_fd is None:
        if once:
            rt.err("another peer-loop holds this state directory")
            return rt.EX_FAIL
        return 0
    pid_path = os.path.join(loop_dir(env), "pid")
    tpath = os.path.join(loop_dir(env), "tmux-server-pid")
    try:
        if not once:
            with contextlib.suppress(OSError):
                os.setsid()
        rt.write_atomic(pid_path, ("%d\n" % os.getpid()).encode("ascii"))
        if tmux_pid is not None:
            rt.write_atomic(tpath, ("%d\n" % tmux_pid).encode("ascii"))
        else:
            with contextlib.suppress(OSError):
                os.unlink(tpath)
        loop = PeerLoop(env)
        with contextlib.suppress(Exception):
            ms.reconcile(env, True)
        if once:
            _take_replication_kicks(env)
            loop.mloop.take_kicks(wait=False)
            summary = loop.run_pass({"once"})
            _jprint(summary)
            return 0
        return run_daemon(loop, tmux_pid)
    finally:
        if ml._read_int(pid_path) == os.getpid():
            with contextlib.suppress(OSError):
                os.unlink(pid_path)
        os.close(lock_fd)


def run_daemon(loop, tmux_pid):
    """Block on the replication kick FIFO and the mirror kick FIFO. A kick
    runs sync_all (and, for a mirror kick, a heavy pass over the named
    threads); the safety pass runs everything every safety_pass_seconds; a
    pass that found a peer unreachable retries after 15, 30, 60 s."""
    env, cfg = loop.env, loop.cfg
    rep = rt.Waiter(None, os.path.join(env.authority_dir(), "kick-waiters"))
    mir = rt.Waiter(None, ml.waiters_dir(env))
    first = True
    ready = set()
    next_safety = time.monotonic()
    retry_at, retry_n = None, 0
    try:
        while True:
            if tmux_pid is not None and not ml._pid_alive(tmux_pid):
                return 0
            now = time.monotonic()
            reasons, tids, full = set(), set(), False
            if first:
                reasons.add("start")
                full = True
            elif now >= next_safety:
                reasons.add("safety")
                full = True
            if first or rep.rfd in ready:
                rep.drain()
                if not first and cfg.coalesce > 0:
                    time.sleep(cfg.coalesce)
                reasons |= _take_replication_kicks(env)
            if first or mir.rfd in ready:
                mir.drain()
                for reason, ids in loop.mloop.take_kicks(wait=not first):
                    reasons.add(reason)
                    if ids:
                        tids.update(ids)  # a status kick: only those threads
                    else:
                        full = True       # a kick for everything (sleep, wake, manual)
            lw = light_wait(env)
            if lw is not None and lw <= 0:
                reasons.add("light")
            if retry_at is not None and now >= retry_at:
                reasons.add("retry")
                full = True
            first = False
            if reasons:
                summary = loop.run_pass(reasons, thread_ids=sorted(tids) or None, full=full)
                done = time.monotonic()
                if full:
                    next_safety = done + cfg.safety
                if loop.unreachable:
                    retry_n += 1
                    retry_at = done + min(RETRY_CAP_SECONDS, cfg.retry * (2 ** (retry_n - 1)))
                else:
                    retry_at, retry_n = None, 0
                del summary
            now = time.monotonic()
            deadlines = [next_safety]
            if retry_at is not None:
                deadlines.append(retry_at)
            lw = light_wait(env)
            if lw is not None:
                deadlines.append(now + max(0.05, lw))
            timeout = max(0.0, min(deadlines) - now)
            try:
                r, _w, _x = select.select([rep.rfd, mir.rfd], [], [], timeout)
            except (OSError, ValueError):
                r = []
                time.sleep(min(timeout, 0.2))
            ready = set(r)
    finally:
        rep.close()
        mir.close()


def cmd_peer_up(env, args):
    """Start the loop detached (one per state directory; a second start finds
    the first by its flock and exits)."""
    if args:
        return rt.usage_error("peer-up")
    if env.peer().role != "peer":
        rt.err("peer-up runs on a peer")
        return rt.EX_MODE
    rt.private_dir(env.state)
    rt.private_dir(loop_dir(env))
    pid_path = os.path.join(loop_dir(env), "pid")
    held = ml._read_int(pid_path)
    if held and ml._pid_alive(held):
        _jprint({"result": "running", "pid": held})
        return 0
    script = os.path.realpath(rt.__file__) if getattr(rt, "__file__", None) else None
    if script is None:
        script = os.path.join(rt.PLUGIN_DIR, "libexec", "threads", "rwthreads.py")
    try:
        subprocess.Popen([sys.executable, script, "peer-loop"], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                         stderr=subprocess.DEVNULL, start_new_session=True, close_fds=True)
    except OSError as e:
        rt.err("cannot start the peer loop: %s" % e)
        return rt.EX_FAIL
    deadline = time.monotonic() + 10
    while time.monotonic() < deadline:
        pid = ml._read_int(pid_path)
        if pid and ml._pid_alive(pid):
            _jprint({"result": "started", "pid": pid})
            return 0
        time.sleep(0.05)
    rt.err("the peer loop did not start")
    return rt.EX_FAIL


# ---------------------------------------------------------------------------
# registration (called by rwthreads._bind_siblings)
# ---------------------------------------------------------------------------


def register():
    ps.register_kind(CheckpointsKind())
    pcli.register("checkpoint-hold", cmd_checkpoint_hold)
    pcli.register("peer-loop", cmd_peer_loop)
    pcli.register("peer-up", cmd_peer_up)
    pcli.register("roots", cmd_roots, mutating=False)
    pcli.CLIENT_PUBLIC.add("roots")
