"""peer_take -- take a thread or a thread-less root to a peer (B22).

`rw threads take <id>|--root <dir> [--to <alias>] [--when now] [--force]`

Whichever peer receives the command relays it to the destination (`--to`,
default: itself); the destination does the work:

  clean take    the owner is reachable: the destination asks it (`take-release`,
                a peer call) to stop its provider pane, capture and fan out a
                checkpoint to every peer, and bump the thread and root claims
                to the destination. The owner refuses a `working` thread unless
                `--when now` (exit 2, result "pending"). Then the destination
                materializes the checkpoint's source and conversation and
                resumes the provider in a detached tmux session `rwt-<8>`.
  forced take   the owner is unreachable: sync with every reachable peer,
                select the newest complete checkpoint this host holds (or fetches
                from a reachable holder), print the report line, and exit 2
                unless `--force` (a `working` last status also needs
                `--when now`). With `--force` the claims become (greatest epoch
                seen + 1, this host), then the checkpoint is materialized and the
                provider resumed.

Materialization never overwrites differing content: an existing destination
root must fingerprint as a generation or checkpoint this host already knows,
otherwise `preserve_before_materialize` (B23) preserves it first: the
recovery ref of a git root, else a sibling copy. The tree is reconstructed in a sibling staging directory,
verified against the generation's content fingerprint, and only then moved
into place.

The tmux binary is `$RW_THREADS_TMUX_BIN` (default `tmux`), so tests inject a
recorder.

Not a script: rwthreads.py injects `rt`, `ps`, `pc`, `psy`, `pcli`, `ms`, `mt`,
`mc`, `msrc`, `mr`, `ml`, `ph` (peer_heavy).
"""

from __future__ import annotations

import contextlib
import hashlib
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
from typing import Any

rt: Any = None
ps: Any = None
pc: Any = None
psy: Any = None
pcli: Any = None
ms: Any = None
mt: Any = None
mc: Any = None
msrc: Any = None
mr: Any = None
ml: Any = None
ph: Any = None

EX_PENDING = 2  # a report to confirm, or a guard that holds the take back

TAKE_USAGE = "take <id>|--root <dir> [--to <alias>] [--when now] [--force]"


class TakeError(Exception):
    """A take that stops here. `code` is the exit code."""

    def __init__(self, msg, code=1):
        super().__init__(msg)
        self.code = code


class TakeRefused(TakeError):
    pass


def _jprint(obj):
    sys.stdout.write(rt.jdump(obj) + "\n")
    sys.stdout.flush()


# ---------------------------------------------------------------------------
# tmux (injectable) and the provider session
# ---------------------------------------------------------------------------


def run_tmux(args):
    """-> (rc, stdout). Never raises."""
    binary = os.environ.get("RW_THREADS_TMUX_BIN") or "tmux"
    try:
        p = subprocess.run([binary] + list(args), stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                           stderr=subprocess.PIPE, timeout=30)
    except (OSError, subprocess.TimeoutExpired):
        return 127, ""
    return p.returncode, p.stdout.decode("utf-8", "replace")


def session_name(thread_id):
    return "rwt-" + thread_id[:8]


def stop_provider(env, st, tid):
    """The owner stops the provider pane it recorded in the thread's `local`
    object (W2 records `local.pane`; a take records `local.session` too).
    -> True when something was asked to stop."""
    with st.lock():
        t = st.load_thread(tid)
        loc = dict(t.get("local") or {}) if t else {}
    sess, pane = loc.get("session"), loc.get("pane")
    stopped = False
    if isinstance(sess, str) and sess:
        run_tmux(["kill-session", "-t", sess])
        stopped = True
    elif isinstance(pane, str) and pane:
        run_tmux(["kill-pane", "-t", pane])
        stopped = True
    if stopped:
        with st.lock():
            t = st.load_thread(tid)
            if t is not None:
                local = dict(t.get("local") or {})
                for k in ("pane", "session", "resume_cmd"):
                    local.pop(k, None)
                t["local"] = local
                st.save_thread(t)
    return stopped


def spawn_provider(env, thread, root_abs, resume_cmd):
    """Resume the provider in a detached tmux session `rwt-<8>` in the root,
    with the environment W2's start gives it. -> (session, pane)."""
    tid = thread["thread_id"]
    name = session_name(tid)
    rc, _o = run_tmux(["has-session", "-t", "=" + name])
    if rc == 0:
        run_tmux(["kill-session", "-t", "=" + name])
    envs = [("THREAD_MIRROR_STATE_DIR", env.state), ("TMUX_REMOTE_WORKSPACES_CONFIG", env.config_path),
            ("RW_THREADS_PLUGIN_DIR", rt.PLUGIN_DIR), ("RW_THREADS_THREAD_ID", tid)]
    argv = ["new-session", "-d", "-s", name, "-c", root_abs, "-P", "-F", "#{pane_id}"]
    for k, v in envs:
        argv += ["-e", "%s=%s" % (k, v)]
    rc, out = run_tmux(argv)
    if rc != 0:
        raise TakeError("cannot start tmux session %s" % name)
    pane = out.strip() or "%s:0.0" % name
    run_tmux(["send-keys", "-t", name, "-l", resume_cmd])
    run_tmux(["send-keys", "-t", name, "Enter"])
    return name, pane


# ---------------------------------------------------------------------------
# the destination safety rule and the B23 seam
# ---------------------------------------------------------------------------


def recovery_dir(env):
    return os.path.join(env.authority_dir(), "recovery")


_RESTORE_REFS = {}  # root_abs -> [(bundle, ref)], re-created in the new repository after a swap


def _git_recovery_ref(env, root_abs, key, recovery_id, bundle=None):
    """Commit the working tree (tracked, staged and untracked files that git
    does not ignore) from a temporary index and point
    refs/rw-recovery/<key>/<recovery_id> at it. The real index and HEAD are
    untouched. -> {"mode": "git-ref", "ref", "commit"} or None on any git failure."""
    ref = "refs/rw-recovery/%s/%s" % (key, recovery_id)
    tmp = tempfile.mkdtemp(prefix="rw-recovery-idx-", dir=env.state)
    e = msrc._genv(False)
    e.update(GIT_INDEX_FILE=os.path.join(tmp, "index"), GIT_AUTHOR_NAME="rw recovery",
             GIT_AUTHOR_EMAIL="rw-recovery@localhost", GIT_COMMITTER_NAME="rw recovery",
             GIT_COMMITTER_EMAIL="rw-recovery@localhost")

    def g(*args):
        p = subprocess.run(["git", "-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null",
                            "-c", "commit.gpgsign=false"] + list(args), cwd=root_abs, env=e,
                           stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=600)
        if p.returncode != 0:
            raise OSError(p.stderr.decode("utf-8", "replace").strip()[:200])
        return p.stdout.decode("utf-8", "replace").strip()
    try:
        g("add", "-A")
        tree = g("write-tree")
        parents = []
        with contextlib.suppress(OSError):
            parents = ["-p", g("rev-parse", "-q", "--verify", "HEAD")]
        commit = g("commit-tree", tree, *parents, "-m", "rw recovery %s" % recovery_id)
        g("update-ref", ref, commit)
        out = {"mode": "git-ref", "ref": ref, "commit": commit}
        if bundle:
            g("bundle", "create", bundle, ref)
            out["bundle"] = bundle
        return out
    except (OSError, subprocess.SubprocessError):
        return None
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def preserve_content(env, root_abs, key, recovery_id, winner):
    """Preserve what is at `root_abs` without changing it: for a git root the
    recovery ref, otherwise (or when git fails) a copy at the sibling
    `<root>.rw-recovery-<recovery_id>`. -> the "preserved" part of a record."""
    if os.path.isdir(root_abs) and not os.path.islink(root_abs) and os.path.lexists(os.path.join(root_abs, ".git")):
        bundle = None
        if winner:  # the take replaces .git: keep a bundle to re-create the ref afterwards
            os.makedirs(recovery_dir(env), mode=0o700, exist_ok=True)
            bundle = os.path.join(recovery_dir(env), "%s.bundle" % recovery_id)
        got = _git_recovery_ref(env, root_abs, key, recovery_id, bundle)
        if got:
            if bundle:
                _RESTORE_REFS.setdefault(root_abs, []).append((bundle, got["ref"]))
            return got
    sibling = "%s.rw-recovery-%s" % (root_abs, recovery_id)
    errors = 0
    with _user_umask():
        if os.path.islink(root_abs):
            os.symlink(os.readlink(root_abs), sibling)
        elif os.path.isdir(root_abs):
            try:
                shutil.copytree(root_abs, sibling, symlinks=True)
            except shutil.Error as e:  # copied what could be copied (sockets, unreadable files)
                errors = len(e.args[0]) if e.args and isinstance(e.args[0], list) else 1
        else:
            shutil.copy2(root_abs, sibling)
    out = {"mode": "sibling", "path": sibling}
    if errors:
        out["copy_errors"] = errors
    return out


def restore_recovery_refs(env, root_abs):
    """After a take replaced the root's repository: put the recovery refs back
    from their bundles. Best effort; the bundle stays either way."""
    for bundle, ref in _RESTORE_REFS.pop(root_abs, []):
        try:
            subprocess.run(["git", "fetch", "-q", bundle, "%s:%s" % (ref, ref)], cwd=root_abs, env=msrc._genv(False),
                           stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=600)
        except (OSError, subprocess.SubprocessError):
            pass


def write_recovery_record(env, rec):
    os.makedirs(recovery_dir(env), mode=0o700, exist_ok=True)
    rt.write_json_atomic(os.path.join(recovery_dir(env), "%s.json" % rec["recovery_id"]), rec)


def newest_checkpoint_of(st, key):
    with st.lock():
        return ph.latest_checkpoint(st, key) if key else None


def preserve_before_materialize(env, root_rel, reason):
    """B23 (winner side). Called when a take would materialize into an existing
    root whose content matches no checkpoint or generation this host knows:
    preserve it, then RETURN so the take proceeds. A git root gets the ref
    refs/rw-recovery/<thread_id|root-<id>>/<recovery_id> (and a bundle that
    puts the ref back after the take swaps the repository); anything else is
    copied to the sibling <root>.rw-recovery-<recovery_id>. The record
    peer/recovery/<recovery_id>.json names the claims, the base checkpoint and
    the fingerprints. Nothing here deletes the content or any record."""
    st = rt.Store(env)
    root_abs = os.path.join(os.path.realpath(env.home), root_rel)
    with st.lock():
        claim = next((c for c in ps.list_claims(st) if c.get("root") == root_rel), None)
        t = st.load_thread(claim["thread_id"]) if claim and claim.get("thread_id") else None
    rid = claim["root_id"] if claim else None
    key = ph.key_of(t["thread_id"] if t else None, rid) if rid else "root-0"
    cp = newest_checkpoint_of(st, key if rid else None)
    live = live_prints(env, root_rel, None)
    recovery_id = rt.new_generation_id(rt.now_ts())
    try:
        preserved = preserve_content(env, root_abs, key, recovery_id, winner=True)
    except (OSError, subprocess.SubprocessError) as e:
        raise TakeRefused("refusing to materialize %s: %s, and it could not be preserved (%s)" % (root_rel, reason, e), 1)
    write_recovery_record(env, {
        "recovery_id": recovery_id, "side": "winner", "reason": reason, "created_at": rt.iso(rt.now_ts()),
        "thread_id": t["thread_id"] if t else None, "root_id": rid, "root": root_rel,
        "root_kind": ps.root_kind(env, root_rel),
        "claims": {"thread": ({k: t.get(k) for k in ("control_epoch", "owner_host_id")} if t else None),
                   "root": ({k: claim.get(k) for k in ("root_epoch", "owner_host_id", "thread_id")} if claim else None)},
        "base_checkpoint": cp["checkpoint_id"] if cp else None,
        "fingerprints": {"live": live, "base": _prints_of(cp), "differing": sorted(k for k in live if live[k])},
        "preserved": preserved, "transcript_copy": None})
    sys.stderr.write("preserved the differing content of %s as recovery %s (%s)\n" % (
        root_rel, recovery_id, preserved.get("ref") or preserved.get("path")))


def _prints_of(cp):
    if not cp:
        return None
    return {"tree_hash": cp["tree_hash"], "source_fingerprint": cp["source_fingerprint"],
            "transcript_fingerprint": cp.get("transcript_fingerprint")}


def live_prints(env, root_rel, thread):
    """The live root's tree hash and source fingerprint, and the transcript
    file hash of this host's binding. Absent or unreadable parts are None."""
    root_abs = os.path.join(os.path.realpath(env.home), root_rel)
    out = {"tree_hash": None, "source_fingerprint": None, "transcript_fingerprint": None}
    if os.path.isdir(root_abs) and not os.path.islink(root_abs):
        out["tree_hash"] = ph.live_tree_hash(env, root_rel, None)
        with contextlib.suppress(msrc.Mutated, msrc.BuildError, OSError):
            out["source_fingerprint"] = msrc.fingerprint_live(env, root_abs, mr.resolve_rules(env, root_abs))
    if thread:
        _b, path = mc.pick_binding(env, thread)
        if path:
            with contextlib.suppress(OSError):
                out["transcript_fingerprint"] = ms.sha256_file(path)
    return out


def known_fingerprints(env, st, rid):
    """Source fingerprints of every checkpoint and held generation of a root."""
    out = set()
    with st.lock():
        for cp in ph.list_checkpoints(st):
            if cp["root_id"] == rid:
                out.add(cp["source_fingerprint"])
    gens = os.path.join(env.mirror_root_dir(rid), "generations")
    with contextlib.suppress(OSError):
        for gid in os.listdir(gens):
            rec = rt.read_json(os.path.join(gens, gid, ms.RECORD_NAME))
            if isinstance(rec, dict) and isinstance(rec.get("content_fingerprint"), str):
                out.add(rec["content_fingerprint"])
    return out


def check_destination(env, st, rid, rel):
    """None when materializing into the root cannot overwrite unknown content
    (absent, empty, or matching a known fingerprint); the old root's excluded
    paths are returned by `destination_keep`. Raises TakeRefused otherwise
    (through preserve_before_materialize)."""
    root_abs = os.path.join(os.path.realpath(env.home), rel)
    if not os.path.lexists(root_abs):
        return None
    if os.path.islink(root_abs) or not os.path.isdir(root_abs):
        return preserve_before_materialize(env, rel, "it exists and is not a directory")
    if not os.listdir(root_abs):
        return None
    try:
        rules = mr.resolve_rules(env, root_abs)
        sc = mr.scan(env, root_abs, rules)
        if sc.root_kind == "plain" and not sc.sizes and not sc.symlinks:
            return None  # only mirror-ignored entries: nothing a checkpoint would overwrite
        live = msrc.fingerprint_live(env, root_abs, rules)
    except (msrc.Mutated, msrc.BuildError, OSError) as e:
        return preserve_before_materialize(env, rel, "its content cannot be read (%s)" % e)
    if live in known_fingerprints(env, st, rid):
        return None
    return preserve_before_materialize(env, rel, "its content matches no known checkpoint")


def check_destination_once(env, st, p, rid, rel):
    """check_destination, once per take (a clean take that falls back to the
    forced path must not preserve the same content twice)."""
    if not p.get("_dest_checked"):
        check_destination(env, st, rid, rel)
        p["_dest_checked"] = True


def destination_keep(env, rel):
    """Mirror-ignored paths present in an existing destination root: kept."""
    root_abs = os.path.join(os.path.realpath(env.home), rel)
    if not os.path.isdir(root_abs):
        return []
    try:
        sc = mr.scan(env, root_abs, mr.resolve_rules(env, root_abs))
    except (OSError, ValueError):
        return []
    return sorted(set(sc.excluded_present))


# ---------------------------------------------------------------------------
# B23, loser side: a claim this host held was lost
# ---------------------------------------------------------------------------


def pending_dir(env):
    return os.path.join(recovery_dir(env), "pending")


def _pending(env):
    out = []
    with contextlib.suppress(OSError):
        for n in sorted(os.listdir(pending_dir(env))):
            p = os.path.join(pending_dir(env), n)
            doc = rt.read_json(p)
            if n.endswith(".json") and isinstance(doc, dict):
                out.append((p, doc))
    return out


def _base_checkpoint(cps, kind, lost, winner_id):
    """The newest checkpoint made under the lost claim that the winner holds
    (the one it took from); else the newest made under it."""
    field, ck = ("control_epoch", "thread_claim") if kind == "thread" else ("root_epoch", "root_claim")
    hit = [c for c in cps if isinstance(c.get(ck), dict) and c[ck].get("owner_host_id") == lost.get("owner_host_id")
           and c[ck].get(field) == lost.get(field)]
    held = [c for c in hit if winner_id in (c.get("holders") or [])]
    return (held or hit or [None])[-1]


def _already_recorded(env, rid, live):
    with contextlib.suppress(OSError):
        for n in os.listdir(recovery_dir(env)):
            rec = rt.read_json(os.path.join(recovery_dir(env), n)) if n.endswith(".json") else None
            if isinstance(rec, dict) and rec.get("root_id") == rid and rec.get("side") == "loser" \
                    and (rec.get("fingerprints") or {}).get("live") == live:
                return True
    return False


def recover_one(env, st, doc, with_thread_ids):
    """One lost claim. -> a recovery ID, or None when nothing unique remains
    (or the marker is covered by another)."""
    kind, ident, lost, winner = doc.get("kind"), doc.get("id"), doc.get("lost") or {}, doc.get("winner") or {}
    with st.lock():
        if kind == "thread":
            t = st.load_thread(ident)
            rid = t.get("root_id") if t else None
            rel = t.get("root") if t else None
        else:
            t = st.load_thread(lost["thread_id"]) if lost.get("thread_id") else None
            if lost.get("thread_id") in with_thread_ids:
                return None  # the thread's own marker covers it
            claim = ps.read_claim(st, ident)
            rid, rel = ident, (claim or {}).get("root")
    if not rid or not rel:
        return None
    tid = t["thread_id"] if t else None
    key = ph.key_of(tid, rid)
    if tid:
        stop_provider(env, st, tid)  # a provider this host started; the local object is never replicated
    with st.lock():
        cps = ph.list_checkpoints(st, key)
    base = _base_checkpoint(cps, kind, lost, winner.get("owner_host_id"))
    live = live_prints(env, rel, t)
    want = _prints_of(base) or {}
    differing = [k for k in ("tree_hash", "source_fingerprint", "transcript_fingerprint")
                 if live[k] and live[k] != want.get(k)]
    if not differing or _already_recorded(env, rid, live):
        return None
    root_abs = os.path.join(os.path.realpath(env.home), rel)
    recovery_id = rt.new_generation_id(rt.now_ts())
    preserved = preserve_content(env, root_abs, key, recovery_id, winner=False) if os.path.lexists(root_abs) else None
    copy = None
    if tid:
        _b, path = mc.pick_binding(env, t)
        if path:
            d = os.path.join(recovery_dir(env), recovery_id)
            os.makedirs(d, mode=0o700, exist_ok=True)
            copy = os.path.join(d, "session.jsonl")
            shutil.copyfile(path, copy)
    write_recovery_record(env, {
        "recovery_id": recovery_id, "side": "loser", "reason": "claim lost", "created_at": rt.iso(rt.now_ts()),
        "thread_id": tid, "root_id": rid, "root": rel, "root_kind": ps.root_kind(env, rel),
        "claims": {"lost": lost, "winner": winner}, "base_checkpoint": base["checkpoint_id"] if base else None,
        "fingerprints": {"live": live, "base": _prints_of(base), "differing": differing},
        "preserved": preserved, "transcript_copy": copy})
    return recovery_id


def recover_lost(env, locked=False):
    """B23, loser side: handle every lost-claim marker that peer_store.log_lost
    left (peer/recovery/pending/). Stops the stale provider, compares the live
    root and transcript with the base checkpoint, preserves any difference and
    writes the record. A marker is removed once handled (it is bookkeeping, not
    recovery data); a failure leaves it for the next pass. -> [recovery ids]."""
    pend = _pending(env)
    if not pend:
        return []
    st = rt.Store(env)
    tids = {d.get("id") for _p, d in pend if d.get("kind") == "thread"}
    made = []
    with (contextlib.nullcontext() if locked else ph.heavy_lock(env)):
        for path, doc in pend:
            try:
                rid = recover_one(env, st, doc, tids)
            except Exception as e:  # noqa: BLE001 -- retried at the next pass
                ph._log(env, "recovery %s: %s" % (doc.get("id"), e))
                continue
            if rid:
                made.append(rid)
            with contextlib.suppress(OSError):
                os.unlink(path)
    return made


# ---------------------------------------------------------------------------
# materialization
# ---------------------------------------------------------------------------


@contextlib.contextmanager
def _user_umask():
    """A working tree is the user's, not v2 state (materialize-source does the same)."""
    old = os.umask(0o022)
    try:
        yield
    finally:
        os.umask(old)


class Staged:
    def __init__(self, rel, rid, stage_dir, tree_dir, rec, keep):
        self.rel, self.rid, self.stage_dir, self.tree_dir, self.rec, self.keep = rel, rid, stage_dir, tree_dir, rec, keep

    def discard(self):
        shutil.rmtree(self.stage_dir, ignore_errors=True)


def stage_tree(env, rec, rel):
    """Reconstruct the generation into a sibling staging directory and verify
    its fingerprint. Nothing at the destination changes. -> Staged."""
    rid = rec["root_id"]
    home = os.path.realpath(env.home)
    root_abs = os.path.join(home, rel)
    parent = os.path.dirname(root_abs)
    sp = msrc.store_paths(env, rid)
    gdir = ms.generation_dir(env, "root", rid, rec["generation_id"])
    keep = destination_keep(env, rel)
    with _user_umask():
        os.makedirs(parent, exist_ok=True)
        stage_dir = tempfile.mkdtemp(prefix=".rw-take-", dir=parent)
        tree_dir = os.path.join(stage_dir, "tree")
        try:
            msrc.reconstruct(rec, gdir, sp["base"], tree_dir, shared=False)
            fp = msrc.fingerprint_dir(tree_dir, rec["root_kind"], rec["manifest_fingerprint"],
                                      skip=keep, submodules=rec["submodules"])
        except (ms.PromotionError, msrc.BuildError, msrc.Mutated, OSError) as e:
            shutil.rmtree(stage_dir, ignore_errors=True)
            raise TakeError("materialization failed: %s" % e)
    if fp != rec["content_fingerprint"]:
        shutil.rmtree(stage_dir, ignore_errors=True)
        raise TakeError("the materialized tree does not match the generation fingerprint")
    clash = [k for k in keep if os.path.lexists(os.path.join(tree_dir, k))]
    if clash:
        shutil.rmtree(stage_dir, ignore_errors=True)
        raise TakeError("the checkpoint holds %s, which this host keeps as a mirror-ignored path" % clash[0])
    return Staged(rel, rid, stage_dir, tree_dir, rec, keep)


def _clear_except(root_abs, keep):
    """Remove everything under root_abs except the `keep` paths (and the
    directories on the way to them)."""
    def walk(dir_abs, prefix):
        for name in os.listdir(dir_abs):
            rel = prefix + name
            full = os.path.join(dir_abs, name)
            if rel in keep:
                continue
            if any(k.startswith(rel + "/") for k in keep) and os.path.isdir(full) and not os.path.islink(full):
                walk(full, rel + "/")
                continue
            if os.path.isdir(full) and not os.path.islink(full):
                shutil.rmtree(full)
            else:
                os.unlink(full)
    walk(root_abs, "")


def _merge_move(src, dst):
    for name in sorted(os.listdir(src)):
        s, d = os.path.join(src, name), os.path.join(dst, name)
        if os.path.lexists(d):
            if os.path.isdir(s) and os.path.isdir(d) and not os.path.islink(s) and not os.path.islink(d):
                _merge_move(s, d)
                continue
            raise TakeError("cannot merge %s over %s" % (s, d))
        os.rename(s, d)


def commit_tree(env, staged):
    """Move the verified staged tree into place. An existing destination was
    checked (check_destination) to hold only known content; mirror-ignored
    paths stay."""
    root_abs = os.path.join(os.path.realpath(env.home), staged.rel)
    with _user_umask():
        try:
            if os.path.lexists(root_abs) and (os.path.islink(root_abs) or not os.path.isdir(root_abs)):
                os.unlink(root_abs)  # not a directory: B23 preserved a copy before the take got here
            if not os.path.lexists(root_abs):
                os.rename(staged.tree_dir, root_abs)
            else:
                _clear_except(root_abs, set(staged.keep))
                _merge_move(staged.tree_dir, root_abs)
        finally:
            staged.discard()
    restore_recovery_refs(env, root_abs)
    return root_abs


def install_conversation(env, thread, cp, root_abs):
    """Install the checkpoint's conversation generation (never the newest
    independent one) through the adapter. -> {installed, resume_cmd, session_id}."""
    tid = thread["thread_id"]
    gid = cp["conversation_generation_id"]
    rec = ms.read_generation(env, "conversation", tid, gid)
    if rec is None:
        raise TakeError("conversation generation %s is not held" % gid)
    try:
        res = mc.materialize_conversation(env, tid, env.home, os.path.realpath(root_abs), gid=gid, real=True)
    except mc.ConvError as e:
        raise TakeError("conversation install failed: %s" % e)
    res["session_id"] = rec["binding"]["session_id"]
    res["provider"] = rec["provider"]
    return res


# ---------------------------------------------------------------------------
# facts: last status, claims seen, exposure report
# ---------------------------------------------------------------------------


def last_status_info(env, st, t):
    """-> (status, committed_at ISO, age seconds) from the replicated journal."""
    if not t or not t.get("status"):
        return None, None, None
    at = None
    seq, origin = t.get("status_event_sequence"), t.get("status_event_origin")
    if seq:
        with st.lock():
            ev = st.find_event(seq, origin)
        if isinstance(ev, dict):
            at = ev.get("committed_at")
    at = at or t.get("last_activity_at")
    ts = rt.parse_iso(at)
    return t["status"], at, (round(max(0.0, rt.now_ts() - ts), 1) if ts is not None else None)


def max_seen(st, kind, ident, current, cps):
    """The greatest epoch ever seen for a thread or root claim: its current
    value, the claims inside checkpoints, and claim-history entries."""
    field = "control_epoch" if kind == "thread" else "root_epoch"
    top = current if rt._is_int(current) else 0
    for cp in cps:
        c = cp.get("thread_claim") if kind == "thread" else cp.get("root_claim")
        if isinstance(c, dict) and rt._is_int(c.get(field)):
            top = max(top, c[field])
    try:
        with open(st.claim_history, "rb") as f:
            for line in f:
                try:
                    h = json.loads(line.decode("utf-8", "replace"))
                except ValueError:
                    continue
                if isinstance(h, dict) and h.get("kind") == kind and h.get("id") == ident:
                    for side in ("lost", "winner"):
                        c = h.get(side)
                        if isinstance(c, dict) and rt._is_int(c.get(field)):
                            top = max(top, c[field])
    except OSError:
        pass
    return top


def build_report(env, st, t, claim, cp, owner_alias):
    """B22's report: exactly these keys. The map and transcript parts come
    from W3's replicated light state; with none present they are null (and a
    note goes to stderr)."""
    status, at, age = last_status_info(env, st, t)
    cp_at = rt.parse_iso(cp["created_at"])
    m = ph.light_map(env, cp["root_id"])
    map_at = m.get("scanned_at") if m else None
    map_ts = rt.parse_iso(map_at) if map_at else None
    map_newer = None
    if map_ts is not None and cp_at is not None:
        map_newer = bool(map_ts > cp_at and m.get("tree_hash") != cp["tree_hash"])
    else:
        sys.stderr.write("rw threads: no replicated file map for this root: file_map_newer is unknown (null)\n")
    transcript_newer = None
    tp = ph.light_transcript_path(env, t["thread_id"]) if t else None
    if tp is not None and cp.get("transcript_fingerprint"):
        h = hashlib.sha256()
        with open(tp, "rb") as f:
            for chunk in iter(lambda: f.read(1 << 20), b""):
                h.update(chunk)
        transcript_newer = h.hexdigest() != cp["transcript_fingerprint"]
    elif t:
        sys.stderr.write("rw threads: no replicated transcript for this thread: transcript_newer is unknown (null)\n")
    return {"owner": owner_alias, "owner_reachable": False, "last_status": status,
            "last_status_at": at, "last_status_age_seconds": age,
            "checkpoint_id": cp["checkpoint_id"], "checkpoint_at": cp["created_at"],
            "file_map_newer": map_newer, "file_map_at": map_at, "transcript_newer": transcript_newer}


# ---------------------------------------------------------------------------
# selecting a checkpoint (forced take)
# ---------------------------------------------------------------------------


def select_checkpoint(env, st, key, skip_alias=None):
    """The newest checkpoint this host holds, verified, or can fetch from a
    reachable holder. -> record or None."""
    me = ps.self_id(env)
    pcfg = env.peer()
    with st.lock():
        cps = ph.list_checkpoints(st, key)
    for cp in reversed(cps):
        if me in cp["holders"] and not ph.verify_payloads(env, cp):
            return cp
        order = [e["alias"] for e in pcfg.peers() if e["host_id"] in cp["holders"] and e["alias"] != skip_alias]
        if order:
            res = ph.pull_checkpoint(env, st, cp, order)
            if res == "held":
                with st.lock():
                    return ph.read_checkpoint(st, cp["key"], cp["checkpoint_id"]) or cp
    return None


# ---------------------------------------------------------------------------
# the command
# ---------------------------------------------------------------------------


def parse_take(args):
    out = {"tid": None, "root": None, "to": None, "when_now": False, "force": False}
    i = 0
    try:
        while i < len(args):
            a = args[i]
            if a == "--root":
                out["root"] = args[i + 1]
                i += 2
            elif a == "--to":
                out["to"] = args[i + 1]
                if not rt.HOST_RE.match(out["to"]):
                    return None
                i += 2
            elif a == "--when":
                if args[i + 1] != "now":
                    return None
                out["when_now"] = True
                i += 2
            elif a == "--force":
                out["force"] = True
                i += 1
            elif not a.startswith("-") and out["tid"] is None and rt.norm_uuid(a):
                out["tid"] = rt.norm_uuid(a)
                i += 1
            else:
                return None
    except IndexError:
        return None
    if (out["tid"] is None) == (out["root"] is None):
        return None
    return out


def _root_arg_rel(env, arg):
    """Home-relative path of a `--root` argument (the directory may not exist here)."""
    home = os.path.realpath(env.home)
    p = os.path.expanduser(arg)
    if not os.path.isabs(p):
        cand = os.path.abspath(p)
        p = cand if os.path.exists(cand) else os.path.join(home, p)
    real = os.path.realpath(p)
    if real == home or not real.startswith(home.rstrip("/") + "/"):
        raise TakeError("%s is outside $HOME" % arg)
    return os.path.relpath(real, home)


def cmd_take(env, args):
    p = parse_take(args)
    if p is None:
        return rt.usage_error(TAKE_USAGE)
    pcfg = env.peer()
    me = pcfg.host_alias()
    dest = p["to"] or me
    entry = pcfg.by_alias(dest)
    if entry is None or entry["role"] != "peer":
        rt.err("%s is not a configured peer" % dest)
        return rt.EX_FAIL
    if dest != me:
        if env.peer_call:
            rt.err("take was relayed to %s but is meant for %s" % (me, dest))
            return rt.EX_FAIL
        rargs = list(args)
        try:
            if p["root"] is not None:  # the destination resolves its own home, not our path
                rargs[rargs.index("--root") + 1] = "~/" + _root_arg_rel(env, p["root"])
        except TakeError as e:
            rt.err(str(e))
            return e.code
        rc = psy.relay_mutation(env, dest, ["take"] + rargs)
        if rc is None:
            rt.err("destination %s unreachable" % dest)
            return rt.EX_UNREACHABLE
        return rc
    try:
        return take_here(env, p)
    except TakeError as e:
        rt.err(str(e))
        return e.code


def _load_subject(env, st, p):
    """-> (thread or None, claim, rid, rel, key)."""
    pcfg = env.peer()
    if p["tid"]:
        with st.lock():
            t = st.load_thread(p["tid"])
        if t is None:
            psy.sync_all(env)
            with st.lock():
                t = st.load_thread(p["tid"])
        if t is None:
            raise TakeError("unknown thread %s" % p["tid"], rt.EX_UNKNOWN_THREAD)
        rid, rel = t.get("root_id"), t.get("root")
        if not rid or not rel:
            raise TakeError("thread %s has no root to take" % p["tid"])
        key = t["thread_id"]
    else:
        t = None
        rel = _root_arg_rel(env, p["root"])
        rid = rt.root_id_of(rel)
        key = "root-" + rid
    elig = mr.eligibility(env, rel)
    if elig["status_only"]:
        raise TakeError("root %s is under never_mirror entry %s: it cannot be taken" % (rel, elig["never_mirror_entry"]),
                        rt.EX_MODE)
    with st.lock():
        claim = ps.read_claim(st, rid)
    if claim is None and t is None:
        psy.sync_all(env)
        with st.lock():
            claim = ps.read_claim(st, rid)
    if claim is None or not ps._valid_claim(claim):
        raise TakeError("root %s is not in the registry (rw threads roots add)" % rel)
    if t is None and claim.get("thread_id") is not None:
        raise TakeError("root %s is held by thread %s: take the thread" % (rel, claim["thread_id"]))
    del pcfg
    return t, claim, rid, rel, key


def take_here(env, p):
    st = rt.Store(env)
    pcfg = env.peer()
    me_id, me = ps.self_id(env), env.host()
    t, claim, rid, rel, key = _load_subject(env, st, p)
    owner_id = (t or claim).get("owner_host_id")
    if owner_id == me_id and not p["force"]:
        _jprint({"result": "already_owner", "owner": me, "thread_id": t["thread_id"] if t else None, "root": rel})
        return 0
    if owner_id == me_id:  # --force on the owner: re-materialize the newest held checkpoint
        cp = select_checkpoint(env, st, key)
        if cp is None:
            raise TakeError("no complete checkpoint is held here")
        check_destination_once(env, st, p, rid, rel)
        return finish(env, st, t, claim, cp, "rematerialize", claims=False)
    owner = pcfg.by_id(owner_id)
    if owner is not None and owner["role"] == "peer":
        for attempt in (0, 1):
            outcome = clean_take(env, st, p, t, rid, key, owner)
            if outcome == "retry" and attempt == 0:
                psy.sync_all(env)
                with st.lock():
                    t = st.load_thread(t["thread_id"]) if t else None
                    claim = ps.read_claim(st, rid)
                owner = pcfg.by_id((t or claim).get("owner_host_id"))
                if owner is None or (t or claim).get("owner_host_id") == me_id:
                    return take_here(env, p)
                continue
            if outcome == "unreachable":
                break
            return rt.EX_FAIL if outcome == "retry" else outcome
    return forced_take(env, st, p, t, claim, rid, rel, key, owner)


def _last_json(text):
    for line in text.splitlines()[::-1]:
        try:
            v = json.loads(line)
        except ValueError:
            continue
        if isinstance(v, dict):
            return v
    return None


def clean_take(env, st, p, t, rid, key, owner):
    """-> an exit code (done or refused), "retry" (owner changed) or
    "unreachable" (fall back to the forced path)."""
    args = ["take-release"] + ([t["thread_id"]] if t else ["--root-id", rid]) + ["--to", env.host()]
    if p["when_now"]:
        args += ["--when", "now"]
    rc, out, errtext = psy.run_peer(env, owner["alias"], args, timeout=env.connect_timeout + 1800)
    if psy.unreachable(rc):
        return "unreachable"
    reply = _last_json(out)
    if reply is None:
        sys.stderr.write(errtext)
        rt.err("%s gave no answer to take-release (exit %s)" % (owner["alias"], rc))
        return rt.EX_FAIL
    if reply.get("result") == "refused" and reply.get("reason") == "not_owner":
        return "retry"
    if rc != 0 or reply.get("result") != "released":
        _jprint(reply)
        return rc if rc not in (None, 0) else rt.EX_FAIL
    with st.lock():
        if reply.get("thread"):
            ps.import_thread(env, st, reply["thread"])
        if reply.get("root_claim"):
            ps.import_claim(env, st, reply["root_claim"])
        if reply.get("checkpoint"):
            ph.CheckpointsKind().apply(env, st, [reply["checkpoint"]])
        t2 = st.load_thread(t["thread_id"]) if t else None
        claim = ps.read_claim(st, rid)
        cp = ph.read_checkpoint(st, key, (reply.get("checkpoint") or {}).get("checkpoint_id", ""))
    if cp is None or claim is None or ps.self_id(env) not in cp["holders"]:
        raise TakeError("the owner released the claims but this host does not hold the checkpoint")
    problems = ph.verify_payloads(env, cp)
    if problems:
        raise TakeError("the checkpoint does not verify here: %s" % "; ".join(problems[:3]))
    # The owner answered and released: this take will materialize. (Preserving
    # earlier would also preserve for an unreachable owner, whose forced take
    # may only print its report.)
    check_destination_once(env, st, p, rid, cp["root"])
    return finish(env, st, t2, claim, cp, "clean", claims=False)


def forced_take(env, st, p, t, claim, rid, rel, key, owner):
    me_id = ps.self_id(env)
    owner_alias = (owner["alias"] if owner else env.peer().alias_of((t or claim).get("owner_host_id"))) or "unknown"
    psy.sync_all(env)  # B22: exchange with every reachable peer first
    with st.lock():
        t = st.load_thread(t["thread_id"]) if t else None
        claim = ps.read_claim(st, rid) or claim
    if (t or claim).get("owner_host_id") == me_id:
        return take_here(env, p)
    cp = select_checkpoint(env, st, key, skip_alias=owner_alias)
    if cp is None:
        raise TakeError("no complete checkpoint is held here or on a reachable peer: %s cannot be taken" % rel)
    report = build_report(env, st, t, claim, cp, owner_alias)
    _jprint(report)
    if not p["force"]:
        return EX_PENDING
    if report["last_status"] == "working" and not p["when_now"]:
        _jprint({"result": "pending", "reason": "working"})
        return EX_PENDING
    check_destination_once(env, st, p, rid, rel)  # only a take that will materialize preserves anything
    return finish(env, st, t, claim, cp, "forced", claims=True)


def finish(env, st, t, claim, cp, mode, claims):
    """Stage and verify the tree, write the claims (forced), move the tree into
    place, install the conversation, resume the provider, replicate."""
    me, me_id = env.host(), ps.self_id(env)
    rid, rel = cp["root_id"], cp["root"]
    rec = ms.read_generation(env, "root", rid, cp["source_generation_id"])
    if rec is None:
        raise TakeError("source generation %s is not held" % cp["source_generation_id"])
    staged = stage_tree(env, rec, rel)
    if claims:
        with st.lock():
            cps = ph.list_checkpoints(st, cp["key"])
            if t is not None:
                t = st.load_thread(t["thread_id"]) or t
                nxt = max_seen(st, "thread", t["thread_id"], t.get("control_epoch"), cps) + 1
                t["control_epoch"] = nxt
                t["owner_host_id"] = me_id
                t["controller"] = me
            claim = ps.read_claim(st, rid) or claim
            rnxt = max_seen(st, "root", rid, claim.get("root_epoch"), cps) + 1
            newclaim = dict(claim, root_epoch=rnxt, owner_host_id=me_id, owner=me,
                            thread_id=t["thread_id"] if t else None)
            ps.write_claim(env, st, newclaim)
            if t is not None:
                t["worktree_lock"] = rid
                st.save_thread(t)
    elif t is not None:
        with st.lock():
            t = st.load_thread(t["thread_id"]) or t
            t["worktree_lock"] = rid
            st.save_thread(t)
    root_abs = commit_tree(env, staged)
    result = {"result": "taken", "mode": mode, "root": rel, "root_id": rid, "owner": me,
              "thread_id": t["thread_id"] if t else None, "checkpoint_id": cp["checkpoint_id"]}
    if t is not None:
        res = install_conversation(env, t, cp, root_abs)
        session, pane = spawn_provider(env, t, root_abs, res["resume_cmd"])
        with st.lock():
            t = st.load_thread(t["thread_id"])
            rt.upsert_binding(t, me, res["provider"], res["session_id"], res.get("installed"))
            local = dict(t.get("local") or {})
            local.update(pane=pane, session=session, resume_cmd=res["resume_cmd"], resumed_at=rt.iso(rt.now_ts()))
            t["local"] = local
            st.save_thread(t)
        result.update(session=session, pane=pane, resume=res["resume_cmd"], control_epoch=t["control_epoch"])
    with st.lock():
        c = ps.read_claim(st, rid)
    result["root_epoch"] = c["root_epoch"] if c else None
    psy.sync_all(env)
    _jprint(result)
    return 0


# ---------------------------------------------------------------------------
# the owner's half of a clean take (a peer call)
# ---------------------------------------------------------------------------

RELEASE_USAGE = "take-release <id>|--root-id <rid> --to <alias> [--when now]"


def cmd_take_release(env, args):
    if not env.peer_call:
        return rt.usage_error(RELEASE_USAGE + "   (peer call)")
    tid = rid = dest = None
    when_now = False
    i = 0
    try:
        while i < len(args):
            a = args[i]
            if a == "--root-id":
                rid = args[i + 1]
                i += 2
            elif a == "--to":
                dest = args[i + 1]
                i += 2
            elif a == "--when":
                if args[i + 1] != "now":
                    raise ValueError
                when_now = True
                i += 2
            elif tid is None and rt.norm_uuid(a):
                tid = rt.norm_uuid(a)
                i += 1
            else:
                raise ValueError
    except (IndexError, ValueError):
        return rt.usage_error(RELEASE_USAGE)
    pcfg = env.peer()
    dentry = pcfg.by_alias(dest) if dest else None
    if (tid is None) == (rid is None) or dentry is None or dentry["role"] != "peer" or dentry["host_id"] == pcfg.self_id:
        return rt.usage_error(RELEASE_USAGE)
    st = rt.Store(env)
    me_id = ps.self_id(env)
    with ph.heavy_lock(env):
        with st.lock():
            t = st.load_thread(tid) if tid else None
            if tid and t is None:
                rt.err("unknown thread %s" % tid)
                return rt.EX_UNKNOWN_THREAD
            if t is not None:
                rid = t.get("root_id")
            claim = ps.read_claim(st, rid) if rid else None
        owner_now = (t or claim or {}).get("owner_host_id")
        if claim is None or owner_now != me_id or claim.get("owner_host_id") != me_id:
            _jprint({"result": "refused", "reason": "not_owner", "owner": pcfg.alias_of(owner_now)})
            return rt.EX_FAIL
        if t is not None and t.get("status") == "working" and not when_now:
            _jprint({"result": "pending", "reason": "working"})
            return EX_PENDING
        if t is None and claim.get("thread_id") is not None:
            _jprint({"result": "refused", "reason": "held_by_thread", "thread_id": claim["thread_id"]})
            return rt.EX_FAIL
        cp = None
        if t is not None:
            stop_provider(env, st, tid)  # quiesce: the transcript must stop growing
        for attempt in range(6):
            if t is not None:
                with st.lock():
                    t = st.load_thread(tid) or t
                res, cp = ph.capture_thread(env, t, force=True)
            else:
                res, cp = ph.capture_rootless(env, claim)
            if cp is not None:
                break
            time.sleep(0.5)
        if cp is None:
            _jprint({"result": "failed", "reason": "no_checkpoint", "detail": res})
            return rt.EX_FAIL
        # the destination must hold it; every other peer gets it best effort
        ph.fan_out(env, st, cp, only=[dentry["alias"]])
        with st.lock():
            cp = ph.read_checkpoint(st, cp["key"], cp["checkpoint_id"]) or cp
        if dentry["host_id"] not in cp["holders"]:
            _jprint({"result": "failed", "reason": "destination_not_holding", "destination": dentry["alias"]})
            return rt.EX_UNREACHABLE
        others = [e["alias"] for e in pcfg.peers() if e["alias"] != dentry["alias"]]
        if others:
            ph.fan_out(env, st, cp, only=others)
        with st.lock():
            cp = ph.read_checkpoint(st, cp["key"], cp["checkpoint_id"]) or cp
            t2 = st.load_thread(tid) if tid else None
            claim = ps.read_claim(st, rid)
            if (t2 is not None and not ps.owns(env, t2)) or claim.get("owner_host_id") != me_id:
                _jprint({"result": "refused", "reason": "not_owner"})
                return rt.EX_FAIL
            if t2 is not None:
                t2["control_epoch"] = t2["control_epoch"] + 1
                t2["owner_host_id"] = dentry["host_id"]
                t2["controller"] = dentry["alias"]
                t2["worktree_lock"] = None
                local = dict(t2.get("local") or {})
                for k in ("pane", "session", "resume_cmd"):
                    local.pop(k, None)
                t2["local"] = local
                st.save_thread(t2)
            ps.write_claim(env, st, dict(claim, root_epoch=claim["root_epoch"] + 1, owner_host_id=dentry["host_id"],
                                         owner=dentry["alias"], thread_id=tid))
            reply = {"result": "released", "checkpoint": cp, "root_claim": ps.read_claim(st, rid),
                     "thread": ({k: v for k, v in st.load_thread(tid).items() if k != "local"} if tid else None)}
    _jprint(reply)
    return 0


def register():
    pcli.register("take", cmd_take)
    pcli.register("take-release", cmd_take_release)
