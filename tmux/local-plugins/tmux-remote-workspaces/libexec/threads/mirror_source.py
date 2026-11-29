"""mirror_source -- atomic source generations and round-trip materialization (P2, W3).

Design: docs/tasks/remote-thread-mirroring.md D10, D11 and "Source
generations"; plan: docs/tasks/remote-thread-mirroring-p2-plan.md, "State
layout", "Runtime split", "Source representation", work unit W3. Python 3.9
stdlib plus the system `git`. Independent of the legacy live handoff
(libexec/sync/handoff), which it never calls.

`rt` (rwthreads), `ms` (mirror_store), `mt` (mirror_transport) and `mr`
(mirror_rules) are injected by rwthreads.py (`_bind_siblings`).

Payload layout of a root generation (kind "root", key = root_id). Every file
lives in the staging directory and is declared, with its sha256, in
`record.payload`:

  git root                       plain root
    git/bundle   (optional)        tree.json
    git/state.json                 objects/<sha256>   (content not yet at the
    git/staged.patch                                   destination)
    git/unstaged.patch
    git/untracked.list   NUL-delimited paths of untracked (not ignored) files
    tree.json            sorted entries {path, type: file|symlink, mode,
                         sha256 | target} of untracked + included ignored
                         content (plain root: every included file)
    objects/<sha256>     content objects the destination does not hold yet

`git/bundle` is a `git bundle` of HEAD and every head, tag and remote ref;
full history for a first generation, otherwise incremental with the base
generation's tips as prerequisites. It is absent when the base already holds
every commit (nothing new to send). `git/state.json` holds the HEAD symbolic
ref or detached sha, the branch, the ref list with shas, the gitlinks of the
index, intent-to-add paths, the remote.* / branch.* / submodule.* config and the tracked
LFS pointer files. Tracked LFS pointer files travel as tracked files only.
`git/staged.patch` is `git diff --cached --binary`, `git/unstaged.patch` is
`git diff --binary`. `.git`, LFS object storage, excluded (mirror-ignore)
paths and v2 state never travel; `git lfs`, `git submodule update`,
provisioning and builds are never run.

Destination object store, per root, `mirrors/roots/<root_id>/object-store/`:
`git/` (a bare repository; every imported generation keeps its commits
reachable under `refs/gen/<generation_id>/...`) and `files/<sha256>` (content
objects, hard-linked from the generation that brought them). A promoted
generation is reconstructable from its own directory plus this store; it
carries only the content objects that were new when it was sent.

The semantic fingerprint (`content_fingerprint`) is sha256 of the canonical
JSON of: every file of the materialized working tree (path, type, exec-bit
mode, content sha256 or symlink target, never mtimes); for a git root also
HEAD commit and symbolic ref, the index (`git ls-files -s`), the gitlinks and
the ref list (heads, tags, remotes); and the manifest fingerprint. It is
computed identically on the live source and on a reconstruction. A tracked
file filtered through LFS whose working-tree content is not a pointer counts
as its index blob (the pointer), since LFS content never travels. With
gitlinks the fingerprint also holds, per gitlink, [path, module name, state,
gitlink commit, unit fingerprint]; roots without gitlinks fingerprint as before.

Capture runs on the thread's controller host: build a candidate in private
staging, fingerprint the live tree before and after, abandon on a mismatch,
then promote on the authority (`mirror_store.promote_on_authority`) or push
(`mirror_transport.push_generation`). The authority validates by importing
the bundle and objects into the object store and reconstructing the exact
state in a disposable directory under `mirrors/staging/`
(`validate_root`, registered as `mirror_transport.VALIDATORS["root"]`).
`pack_root` (`PACKERS["root"]`) builds the self-contained payload a pulling
host needs.

Python API
----------
capture_source(env, thread, allow_size=False, facts=None) -> (status, detail)
    status: promoted | unchanged | retry | over_cap | status_only |
    not_controller | no_root | no_lock | rejected | unreachable | error.
source_status(env, root_id=None, thread_id=None) -> dict (authority only)
record_source_error(env, thread_id, error_or_None) -> bool (authority only)
validate_root(env, staging), pack_root(env, key, gen_dir, have)
reconstruct(rec, payload_dir, objstore, dest, shared, preserve=())
fingerprint_live(env, root_abs, rules=None), fingerprint_dir(dest, root_kind,
    manifest_fingerprint, skip=())

Nested submodules (D11, W4). Every initialized gitlink checkout, recursively,
is one more portable unit with the same parts as the superproject, stored at
`submodules/<superproject-relative path>/.git/` of the payload (`.git` is the
one path component git can never create, so a unit directory cannot collide
with a nested unit's path):

    submodules/<path>/.git/git/{bundle,state.json,staged.patch,unstaged.patch,
                               untracked.list}
    submodules/<path>/.git/tree.json     (entries refer to the shared objects/)

`record.submodules` lists every gitlink at every depth, parents first:
`{path, name, parent, state, gitlink, head, fingerprint}`. `path` is
superproject-relative, `name` the module name from the parent's `.gitmodules`
(the destination keeps its git directory at `<parent git dir>/modules/<name>`),
`parent` the superproject-relative path of the containing unit (null for the
superproject), `gitlink` the commit recorded in the parent's index, `head` the
unit's own HEAD (it differs from `gitlink` while the submodule has commits the
superproject does not record yet; that drift is carried, not refused) and
`fingerprint` the unit's own semantic fingerprint. An uninitialized checkout is
gitlink-only: state `uninitialized`, `head` and `fingerprint` null. A unit's
fingerprint covers its own files, git state and, recursively, its children's
fingerprints, so the superproject fingerprint covers every unit.

The object store holds each module's git objects in its own bare repository,
`object-store/modules/<quoted superproject-relative path>/`, next to the shared
content-addressed `files/`. Manifest rules are matched with superproject-
relative paths (`mirror_rules.scan(..., prefix=)`), and `excluded_present`
carries superproject-relative paths. Validation reconstructs every unit under
the superproject's `.git/modules/<name>` (nested: `.git/modules/<a>/modules/
<b>`), writes the checkout's `.git` file and `core.worktree`, checks out the
recorded commit and applies patches and files, with no network and without
`git submodule update` or `init`; it then checks that each unit's reconstructed
HEAD and the parent's index gitlink equal the record and that every unit
fingerprint matches (PromotionError otherwise).

CLI (dispatched from rwthreads.py main): snapshot-source, materialize-source,
source-status, record-source-error.
"""

from __future__ import annotations

import contextlib
import hashlib
import json
import os
import re
import shutil
import stat
import subprocess
import sys
import urllib.parse
from typing import Any

rt: Any = None  # injected by rwthreads.py
ms: Any = None
mt: Any = None
mr: Any = None

EMPTY_TREE = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"
EMPTY_BLOB = "e69de29bb2d1d6434b8b29ae775ad8c2e48c5391"
FP_VERSION = 1
HEX64 = re.compile(r"^[0-9a-f]{64}$")
HEXOID = re.compile(r"^(?:[0-9a-f]{40}|[0-9a-f]{64})$")

# Test seam: called after the payload is built and before the second
# fingerprint, so a test can mutate the source mid-capture.
CAPTURE_HOOK = None


class Mutated(Exception):
    """The live source changed while it was being read."""


class BuildError(Exception):
    pass


# ---------------------------------------------------------------------------
# git
# ---------------------------------------------------------------------------

_GIT_DROP = ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_OBJECT_DIRECTORY",
             "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_COMMON_DIR", "GIT_PREFIX",
             "GIT_NAMESPACE", "GIT_CEILING_DIRECTORIES")


def _genv(isolated):
    e = {k: v for k, v in os.environ.items() if k not in _GIT_DROP}
    e["GIT_OPTIONAL_LOCKS"] = "0"
    e["GIT_TERMINAL_PROMPT"] = "0"
    e["GIT_LITERAL_PATHSPECS"] = "1"
    if isolated:
        # No user configuration, filters (LFS) or attributes: reconstruction
        # is byte-exact and never runs `git lfs`.
        e["GIT_CONFIG_GLOBAL"] = "/dev/null"
        e["GIT_CONFIG_NOSYSTEM"] = "1"
        e["GIT_ATTR_NOSYSTEM"] = "1"
        e["XDG_CONFIG_HOME"] = "/nonexistent"
    return e


def git(args, cwd=None, git_dir=None, stdin=None, isolated=False):
    """-> (rc, stdout bytes, stderr bytes)."""
    argv = ["git", "-c", "core.fsmonitor=false"]
    if git_dir:
        argv += ["--git-dir", git_dir]
    argv += list(args)
    try:
        p = subprocess.run(argv, cwd=cwd, input=stdin, stdout=subprocess.PIPE,
                           stderr=subprocess.PIPE, env=_genv(isolated))
    except OSError as e:
        return 127, b"", str(e).encode()
    return p.returncode, p.stdout, p.stderr


def git_ok(args, what, **kw):
    rc, out, err = git(args, **kw)
    if rc != 0:
        raise BuildError("%s: %s" % (what, err.decode("utf-8", "replace").strip()[:300]))
    return out


def _bkey(s):
    return os.fsencode(s)


def _fs(b):
    return os.fsdecode(b)


def _split_nul(data):
    parts = data.split(b"\0")
    if parts and parts[-1] == b"":
        parts.pop()
    return parts


def _make_private(path):
    """chmod a tree 0700/0600 (git writes objects 0444)."""
    for dirpath, dirnames, filenames in os.walk(path):
        with contextlib.suppress(OSError):
            os.chmod(dirpath, 0o700)
        for n in filenames:
            p = os.path.join(dirpath, n)
            with contextlib.suppress(OSError):
                if not os.path.islink(p) and stat.S_IMODE(os.lstat(p).st_mode) != 0o600:
                    os.chmod(p, 0o600)


# ---------------------------------------------------------------------------
# live view and the semantic fingerprint
# ---------------------------------------------------------------------------


def _sha_file(full):
    h = hashlib.sha256()
    n = 0
    try:
        fd = os.open(full, os.O_RDONLY | os.O_NOFOLLOW)
        with os.fdopen(fd, "rb") as f:
            for chunk in iter(lambda: f.read(1 << 20), b""):
                h.update(chunk)
                n += len(chunk)
    except OSError as e:
        raise Mutated(str(e))
    return h.hexdigest(), n


def hash_entries(root_abs, paths, lfs_blobs=None):
    """-> (entries, sizes). Entries are sorted-by-caller dicts {path, type,
    mode, sha256 | target}; sizes {path: bytes} for regular files."""
    lfs_blobs = lfs_blobs or {}
    entries, sizes = [], {}
    for rel in paths:
        full = os.path.join(root_abs, rel)
        try:
            st = os.lstat(full)
        except OSError as e:
            raise Mutated(str(e))
        if stat.S_ISLNK(st.st_mode):
            try:
                target = os.readlink(full)
            except OSError as e:
                raise Mutated(str(e))
            entries.append({"path": rel, "type": "symlink", "mode": "120000", "target": target})
        elif stat.S_ISREG(st.st_mode):
            if rel in lfs_blobs:
                sha, n = lfs_blobs[rel]
            else:
                sha, n = _sha_file(full)
            sizes[rel] = n
            entries.append({"path": rel, "type": "file",
                            "mode": "755" if st.st_mode & 0o111 else "644", "sha256": sha})
        else:
            raise Mutated("not a file: %s" % rel)
    return entries, sizes


def read_git_state(root_abs):
    """The git facts the fingerprint and state.json are built from."""
    rc, out, _e = git(["rev-parse", "-q", "--verify", "HEAD^{commit}"], cwd=root_abs)
    head = out.decode("ascii", "replace").strip() if rc == 0 else None
    rc, out, _e = git(["symbolic-ref", "-q", "HEAD"], cwd=root_abs)
    sym = out.decode("utf-8", "surrogateescape").strip() if rc == 0 else None
    out = git_ok(["ls-files", "-s", "-z", "--full-name"], "ls-files", cwd=root_abs)
    index, gitlinks, unmerged = [], [], False
    for rec in _split_nul(out):
        meta, _t, path = rec.partition(b"\t")
        try:
            mode, sha, stage = meta.decode("ascii").split(" ")
        except ValueError:
            raise BuildError("unparseable index entry")
        path = _fs(path)
        index.append([mode, sha, int(stage), path])
        if int(stage) != 0:
            unmerged = True
        elif mode == "160000":
            gitlinks.append({"path": path, "sha": sha})
    out = git_ok(["for-each-ref", "--format=%(refname)%00%(objectname)%00%(*objectname)",
                  "refs/heads", "refs/tags", "refs/remotes"], "for-each-ref", cwd=root_abs)
    refs = []
    for line in out.split(b"\n"):
        if not line:
            continue
        name, sha, peeled = (line.split(b"\0") + [b"", b""])[:3]
        refs.append({"name": _fs(name), "sha": sha.decode("ascii"),
                     "peeled": peeled.decode("ascii") or None})
    refs.sort(key=lambda r: _bkey(r["name"]))
    return {"head": head, "symbolic": sym, "index": index, "gitlinks": gitlinks,
            "refs": refs, "unmerged": unmerged}


def _lfs_smudged(root_abs, sc, gs):
    """{path: (sha256, size)} of tracked LFS files whose working-tree content
    is not a pointer: the index blob (the pointer) stands in for them."""
    if gs is None or not sc.tracked:
        return {}
    has_attrs = any(os.path.basename(p) == ".gitattributes" for p in sc.tracked)
    if not has_attrs:
        rc, out, _e = git(["rev-parse", "--git-path", "info/attributes"], cwd=root_abs)
        info = out.decode("utf-8", "surrogateescape").strip()
        if rc == 0 and info:
            has_attrs = os.path.exists(info if os.path.isabs(info) else os.path.join(root_abs, info))
    if not has_attrs:
        return {}
    data = b"".join(os.fsencode(p) + b"\0" for p in sc.tracked)
    rc, out, _e = git(["check-attr", "-z", "--stdin", "filter"], cwd=root_abs, stdin=data)
    if rc != 0:
        return {}
    parts = _split_nul(out)
    pointers = set(sc.lfs_pointer_files)
    blob_of = {e[3]: e[1] for e in gs["index"] if e[2] == 0}
    found = {}
    for i in range(0, len(parts) - 2, 3):
        if parts[i + 2] != b"lfs":
            continue
        rel = _fs(parts[i])
        if rel in pointers or rel not in blob_of or rel not in sc.sizes:
            continue
        rc, blob, _e = git(["cat-file", "blob", blob_of[rel]], cwd=root_abs)
        if rc == 0:
            found[rel] = (hashlib.sha256(blob).hexdigest(), len(blob))
    return found


class View:
    def __init__(self, entries, sizes, gs):
        self.entries = entries
        self.sizes = sizes
        self.gs = gs


def live_view(root_abs, sc):
    files = sorted(set(sc.sizes) | set(sc.symlinks), key=_bkey)
    gs = read_git_state(root_abs) if sc.root_kind == "git" else None
    entries, sizes = hash_entries(root_abs, files, _lfs_smudged(root_abs, sc, gs))
    return View(entries, sizes, gs)


def _walk_files(root_abs, skip=()):
    """Every file and symlink under root_abs except `.git` entries and the
    `skip` prefixes (relative str paths); sorted bytewise."""
    root_b = os.fsencode(root_abs)
    skip_b = [os.fsencode(s).rstrip(b"/") for s in skip]
    out = []
    stack = [b""]
    while stack:
        d = stack.pop()
        try:
            it = list(os.scandir(root_b if d == b"" else root_b + b"/" + d))
        except OSError:
            continue
        for e in it:
            if e.name == b".git":
                continue
            rel = e.name if d == b"" else d + b"/" + e.name
            if any(rel == s or rel.startswith(s + b"/") for s in skip_b):
                continue
            try:
                if e.is_symlink():
                    out.append(rel)
                elif e.is_dir(follow_symlinks=False):
                    stack.append(rel)
                elif e.is_file(follow_symlinks=False):
                    out.append(rel)
            except OSError:
                continue
    out.sort()
    return [_fs(p) for p in out]


def semantic_fingerprint(view, manifest_fp, units=None):
    files = [[e["path"], e["type"], e["mode"], e.get("sha256", e.get("target"))]
             for e in sorted(view.entries, key=lambda e: _bkey(e["path"]))]
    git_part = None
    gs = view.gs
    if gs is not None:
        git_part = {
            "head": {"commit": gs["head"], "symbolic": gs["symbolic"]},
            "index": sorted(gs["index"], key=lambda x: (_bkey(x[3]), x[2])),
            "gitlinks": sorted([[g["path"], g["sha"]] for g in gs["gitlinks"]], key=lambda x: _bkey(x[0])),
            "refs": [[r["name"], r["sha"]] for r in gs["refs"]],
        }
    doc = {"version": FP_VERSION, "manifest": manifest_fp, "files": files, "git": git_part,
           "units": units}
    canon = json.dumps(doc, sort_keys=True, separators=(",", ":"), ensure_ascii=True)
    return hashlib.sha256(canon.encode("ascii")).hexdigest()


# ---------------------------------------------------------------------------
# units: the superproject and every initialized submodule checkout
# ---------------------------------------------------------------------------

MAX_UNIT_DEPTH = 8


def unit_base(payload_dir, path):
    """Directory of a unit's payload parts (`git/`, `tree.json`): the payload
    itself for the superproject (path ""), else submodules/<path>/.git."""
    if not path:
        return payload_dir
    return os.path.join(payload_dir, "submodules", path, ".git")


def module_key(path):
    """Directory name of a unit's bare repository in the object store."""
    k = urllib.parse.quote(path, safe="")
    if len(k) > 180:
        k = "h-" + hashlib.sha256(path.encode("utf-8", "surrogateescape")).hexdigest()
    return k


def _join(prefix, rel):
    return prefix + "/" + rel if prefix else rel


def _gitlinks(abs_):
    out = git_ok(["ls-files", "-s", "-z", "--full-name"], "ls-files", cwd=abs_)
    links = []
    for rec in _split_nul(out):
        meta, _t, path = rec.partition(b"\t")
        mode, sha, stage = meta.decode("ascii").split(" ")
        if mode == "160000" and int(stage) == 0:
            links.append({"path": _fs(path), "sha": sha})
    links.sort(key=lambda g: _bkey(g["path"]))
    return links


def _module_names(abs_):
    """{gitlink path: module name} from the unit's own `.gitmodules`."""
    if not os.path.isfile(os.path.join(abs_, ".gitmodules")):
        return {}
    rc, out, _e = git(["config", "-f", ".gitmodules", "-z", "--get-regexp", r"^submodule\..*\.path$"], cwd=abs_)
    names = {}
    if rc == 0:
        for rec in _split_nul(out):
            k, _n, v = rec.partition(b"\n")
            key = k.decode("utf-8", "surrogateescape")
            names[v.decode("utf-8", "surrogateescape")] = key[len("submodule."):-len(".path")]
    return names


def _is_checkout(abs_):
    """True for an initialized submodule checkout (its own repository whose
    top level is this directory); False when the directory has no `.git`."""
    if not os.path.lexists(os.path.join(abs_, ".git")):
        return False
    rc, out, _e = git(["rev-parse", "--show-toplevel"], cwd=abs_)
    top = os.path.realpath(out.decode("utf-8", "surrogateescape").strip()) if rc == 0 else None
    if top != os.path.realpath(abs_):
        raise BuildError("submodule checkout %s is not a usable repository" % abs_)
    return True


class Unit:
    """One git unit of a live source: the superproject (path "") or an
    initialized submodule checkout."""

    def __init__(self, path, abs_, name, parent, sc):
        self.path = path
        self.abs = abs_
        self.name = name
        self.parent = parent
        self.sc = sc
        self.view = None
        self.links = []  # {path (unit-relative), sha, name, child: Unit | None}
        self.fp = None


def scan_tree(env, abs_, rules, path="", name="", parent=None, sc=None, depth=0):
    """Scan a unit and, recursively, every initialized gitlink checkout. The
    mirror rules are matched with superproject-relative paths."""
    if depth > MAX_UNIT_DEPTH:
        raise BuildError("submodules nested deeper than %d" % MAX_UNIT_DEPTH)
    if sc is None:
        sc = mr.scan(env, abs_, rules, prefix=path or None)
    u = Unit(path, abs_, name, parent, sc)
    if sc.root_kind != "git":
        return u
    names = None
    for g in _gitlinks(abs_):
        if names is None:
            names = _module_names(abs_)
        full = _join(path, g["path"])
        nm = names.get(g["path"], g["path"])
        if not _safe_rel(nm):
            raise BuildError("submodule %s: unsafe module name" % full)
        cabs = os.path.join(abs_, g["path"])
        child = None
        if _is_checkout(cabs):
            child = scan_tree(env, cabs, rules, full, nm, path, depth=depth + 1)
        u.links.append({"path": g["path"], "sha": g["sha"], "name": nm, "child": child})
    return u


def walk_units(u):
    """The unit and every descendant, parents first, links in path order."""
    yield u
    for lk in u.links:
        if lk["child"] is not None:
            yield from walk_units(lk["child"])


def _summary(links):
    """[path, name, state, gitlink, fingerprint] per gitlink: the part of a
    unit's fingerprint that covers its submodules."""
    return [[lk["path"], lk["name"], "initialized" if lk["child"] is not None else "uninitialized",
             lk["sha"], lk["child"].fp if lk["child"] is not None else None] for lk in links]


def hash_tree(u, manifest_fp):
    """Read every unit's live files and git state and fingerprint bottom-up.
    Raises Mutated when a unit's gitlinks changed since scan_tree."""
    u.view = live_view(u.abs, u.sc)
    if u.view.gs is not None:
        now = sorted([g["path"], g["sha"]] for g in u.view.gs["gitlinks"])
        if now != sorted([lk["path"], lk["sha"]] for lk in u.links):
            raise Mutated("gitlinks of %s changed" % (u.path or "."))
    for lk in u.links:
        if lk["child"] is not None:
            hash_tree(lk["child"], manifest_fp)
    u.fp = semantic_fingerprint(u.view, manifest_fp, _summary(u.links) or None)


def unit_entries(u):
    """The record's `submodules` list for the tree below `u`."""
    out = []
    for lk in u.links:
        c = lk["child"]
        full = _join(u.path, lk["path"])
        out.append({"path": full, "name": lk["name"], "parent": u.path or None,
                    "state": "initialized" if c is not None else "uninitialized",
                    "gitlink": lk["sha"], "head": c.view.gs["head"] if c is not None else None,
                    "fingerprint": c.fp if c is not None else None})
        if c is not None:
            out.extend(unit_entries(c))
    return out


def fingerprint_live(env, root_abs, rules=None):
    root_abs = os.path.realpath(root_abs)
    rules = rules or mr.resolve_rules(env, root_abs)
    ut = scan_tree(env, root_abs, rules)
    hash_tree(ut, rules.manifest_fingerprint)
    return ut.fp


def _fp_dir(dest, root_kind, manifest_fp, skip, meta, prefix, unit_fps):
    if prefix and not os.path.lexists(os.path.join(dest, ".git")):
        raise Mutated("submodule %s has no .git" % prefix)
    gs = read_git_state(dest) if root_kind == "git" else None
    own = []
    for sk in skip:
        if not prefix:
            own.append(sk)
        elif sk.startswith(prefix + "/"):
            own.append(sk[len(prefix) + 1:])
    links = sorted(gs["gitlinks"], key=lambda g: _bkey(g["path"])) if gs is not None else []
    entries, sizes = hash_entries(dest, _walk_files(dest, own + [g["path"] for g in links]))
    summary = []
    for g in links:
        full = _join(prefix, g["path"])
        m = meta.get(full) or {}
        if m.get("state") == "initialized":
            cfp = _fp_dir(os.path.join(dest, g["path"]), "git", manifest_fp, skip, meta, full, unit_fps)
            summary.append([g["path"], m.get("name"), "initialized", g["sha"], cfp])
        else:
            summary.append([g["path"], m.get("name"), "uninitialized", g["sha"], None])
    fp = semantic_fingerprint(View(entries, sizes, gs), manifest_fp, summary or None)
    if unit_fps is not None:
        unit_fps[prefix] = fp
    return fp


def fingerprint_dir(dest, root_kind, manifest_fp, skip=(), submodules=None, unit_fps=None):
    """The semantic fingerprint of a reconstruction. `submodules` is the
    record's list (needed to descend into initialized units); `unit_fps`, a
    dict, receives {superproject-relative path: unit fingerprint} ("" is the
    superproject)."""
    meta = {e["path"]: e for e in (submodules or [])}
    return _fp_dir(dest, root_kind, manifest_fp, list(skip), meta, "", unit_fps)


# ---------------------------------------------------------------------------
# object store
# ---------------------------------------------------------------------------


def store_paths(env, rid):
    base = env.mirror_root_object_store(rid)
    return {"base": base, "git": os.path.join(base, "git"), "files": os.path.join(base, "files")}


def _init_store_repo(path):
    if os.path.isdir(os.path.join(path, "objects")):
        return
    rt.private_dir(path)
    rc, _o, err = git(["init", "--bare", "-q", path], isolated=True)
    if rc != 0:
        raise ms.PromotionError("store_init_failed", err.decode("utf-8", "replace")[:200])
    git(["config", "gc.auto", "0"], git_dir=path, isolated=True)
    git(["config", "core.logAllRefUpdates", "false"], git_dir=path, isolated=True)
    _make_private(path)


def ensure_store(env, rid, git_repo=True):
    sp = store_paths(env, rid)
    rt.private_dir(env.mirror_root_dir(rid))
    rt.private_dir(sp["base"])
    rt.private_dir(sp["files"])
    if git_repo:
        _init_store_repo(sp["git"])
    return sp


def module_store_dir(objstore_base, path):
    """The bare repository of the submodule at superproject-relative `path`."""
    return os.path.join(objstore_base, "modules", module_key(path))


def ensure_module_store(env, rid, path):
    sp = ensure_store(env, rid, git_repo=False)
    rt.private_dir(os.path.join(sp["base"], "modules"))
    repo = module_store_dir(sp["base"], path)
    _init_store_repo(repo)
    return repo


def _link_or_copy(src, dst):
    if os.path.lexists(dst):
        return
    try:
        os.link(src, dst)
        return
    except OSError:
        pass
    tmp = dst + ".tmp-%d" % os.getpid()
    shutil.copyfile(src, tmp)
    os.chmod(tmp, 0o600)
    os.replace(tmp, dst)


def _read_json(path):
    v = rt.read_json(path)
    return v if isinstance(v, dict) else None


def _read_tree(payload_dir):
    t = _read_json(os.path.join(payload_dir, "tree.json"))
    if t is None or not isinstance(t.get("entries"), list):
        raise ms.PromotionError("bad_payload", "tree.json")
    for e in t["entries"]:
        if not isinstance(e, dict) or not isinstance(e.get("path"), str) \
                or e.get("type") not in ("file", "symlink"):
            raise ms.PromotionError("bad_payload", "tree entry")
        if e["type"] == "file" and not (isinstance(e.get("sha256"), str) and HEX64.match(e["sha256"])
                                        and e.get("mode") in ("644", "755")):
            raise ms.PromotionError("bad_payload", "tree entry file")
        if e["type"] == "symlink" and not isinstance(e.get("target"), str):
            raise ms.PromotionError("bad_payload", "tree entry symlink")
    return t


_REFNAME_RE = re.compile(r"^refs/[^\s\x00-\x1f\x7f~^:?*\[\\]+$")
_CONFIG_KEY_RE = re.compile(r"^(?:remote|branch|submodule)\.[^\s=\x00-\x1f]+$")


def _state_problem(s):
    """A string naming what is wrong with an untrusted state.json, or None.
    Every value later reaches a git argument or stdin line."""
    head = s.get("head")
    if not isinstance(head, dict):
        return "head"
    sym, commit = head.get("symbolic"), head.get("commit")
    if sym is not None and not (isinstance(sym, str) and _REFNAME_RE.match(sym)):
        return "head.symbolic"
    if commit is not None and not (isinstance(commit, str) and HEXOID.match(commit)):
        return "head.commit"
    refs = s.get("refs")
    if not isinstance(refs, list):
        return "refs"
    for r in refs:
        if not (isinstance(r, dict) and isinstance(r.get("name"), str) and _REFNAME_RE.match(r["name"])
                and ".." not in r["name"] and isinstance(r.get("sha"), str) and HEXOID.match(r["sha"])):
            return "refs entry"
    for g in s.get("gitlinks") or []:
        if not (isinstance(g, dict) and _safe_rel(g.get("path")) and isinstance(g.get("sha"), str)
                and HEXOID.match(g["sha"])):
            return "gitlinks entry"
    if not all(_safe_rel(p) for p in s.get("intent_to_add") or []):
        return "intent_to_add"
    for kv in s.get("config") or []:
        if not (isinstance(kv, list) and len(kv) == 2 and isinstance(kv[0], str)
                and _CONFIG_KEY_RE.match(kv[0]) and isinstance(kv[1], str)):
            return "config entry"
    if not all(isinstance(t, str) and HEXOID.match(t) for t in s.get("tips") or []):
        return "tips"
    return None


def _read_state(payload_dir):
    s = _read_json(os.path.join(payload_dir, "git", "state.json"))
    if s is None:
        raise ms.PromotionError("bad_payload", "git/state.json")
    problem = _state_problem(s)
    if problem:
        raise ms.PromotionError("bad_payload", "git/state.json: " + problem)
    return s


def _safe_rel(rel):
    return (isinstance(rel, str) and rel != "" and "\0" not in rel and not rel.startswith("/")
            and all(p not in ("", ".", "..", ".git") for p in rel.split("/")))


# ---------------------------------------------------------------------------
# reconstruction (validation and sandbox materialization)
# ---------------------------------------------------------------------------


def _gref(gid, name):
    return "refs/gen/%s/%s" % (gid, name)


def _git_unit_refs(state):
    out = []
    if state["head"].get("commit"):
        out.append(("HEAD", state["head"]["commit"]))
    for r in state["refs"]:
        out.append((r["name"], r["sha"]))
    return out


def _attach_gitdir(dest, gitdir):
    """A submodule checkout the way `git submodule` leaves it: the git
    directory under the parent's `.git/modules/<name>`, `core.worktree` back to
    the checkout and a `.git` file pointing at the git directory (relative
    paths, so the tree can be moved)."""
    if os.path.lexists(gitdir):
        raise ms.PromotionError("unsafe_tree", "module git directory exists: %s" % gitdir)
    dotgit = os.path.join(dest, ".git")
    if os.path.lexists(dotgit):
        raise ms.PromotionError("unsafe_tree", "%s already has a .git" % dest)
    os.makedirs(os.path.dirname(gitdir), exist_ok=True)
    os.makedirs(dest, exist_ok=True)
    git_ok(["init", "--bare", "-q", gitdir], "init module", cwd=dest, isolated=True)
    git_ok(["config", "core.bare", "false"], "config core.bare", git_dir=gitdir, isolated=True)
    git_ok(["config", "core.worktree", os.path.relpath(dest, gitdir)], "config core.worktree",
           git_dir=gitdir, isolated=True)
    with open(dotgit, "w") as f:
        f.write("gitdir: %s\n" % os.path.relpath(gitdir, dest))


def restore_git_unit(gid, state, unit_dir, dest, store_git, shared, gitdir=None):
    """Rebuild one git unit's repository, index and working tree at `dest`
    from `unit_dir` (git/ of the payload) and the object store. `gitdir`
    places a submodule's git directory (`<parent>/.git/modules/<name>`) and
    links the checkout to it. No network, no LFS, no submodule update."""
    def g(args, **kw):
        return git_ok(args, " ".join(args[:2]), cwd=dest, isolated=True, **kw)

    gd = gitdir or os.path.join(dest, ".git")
    if gitdir:
        _attach_gitdir(dest, gitdir)
    else:
        g(["init", "-q"])
    head = state["head"]
    pairs = _git_unit_refs(state)
    if pairs:
        if shared:
            alt = os.path.join(gd, "objects", "info")
            os.makedirs(alt, exist_ok=True)
            with open(os.path.join(alt, "alternates"), "w") as f:
                f.write(os.path.join(store_git, "objects") + "\n")
        else:
            g(["fetch", "-q", "--no-tags", "--update-head-ok", store_git,
               "+refs/gen/%s/*:refs/mirror-import/*" % gid])
        lines = "".join("update %s %s\n" % (n, s) for n, s in pairs if n != "HEAD")
        if lines:
            g(["update-ref", "--stdin"], stdin=lines.encode("utf-8", "surrogateescape"))
    if head.get("symbolic"):
        g(["symbolic-ref", "HEAD", head["symbolic"]])
    elif head.get("commit"):
        g(["update-ref", "--no-deref", "HEAD", head["commit"]])
    if not shared:
        rc, out, _e = git(["for-each-ref", "--format=delete %(refname)", "refs/mirror-import"],
                          cwd=dest, isolated=True)
        if rc == 0 and out.strip():
            g(["update-ref", "--stdin"], stdin=out)
        with contextlib.suppress(OSError):
            os.unlink(os.path.join(gd, "FETCH_HEAD"))
    if head.get("commit"):
        g(["read-tree", "HEAD"])
        g(["checkout-index", "-a", "-f", "-q", "-u"])
    for name, extra in (("staged.patch", ["--index"]), ("unstaged.patch", [])):
        p = os.path.join(unit_dir, name)
        if os.path.exists(p) and os.path.getsize(p) > 0:
            g(["apply"] + extra + ["--binary", "--whitespace=nowarn", p])
    # Gitlink index entries (every diff ignores submodules).
    want = {x["path"]: x["sha"] for x in state.get("gitlinks", [])}
    out = git_ok(["ls-files", "-s", "-z", "--full-name"], "ls-files", cwd=dest, isolated=True)
    have = {}
    for rec in _split_nul(out):
        meta, _t, path = rec.partition(b"\t")
        m = meta.decode("ascii").split(" ")
        if m[0] == "160000":
            have[_fs(path)] = m[1]
    info = b""
    for path, sha in want.items():
        if have.get(path) != sha:
            info += b"160000 " + sha.encode("ascii") + b"\t" + os.fsencode(path) + b"\0"
    for path in have:
        if path not in want:
            info += b"0 " + b"0" * len(have[path]) + b"\t" + os.fsencode(path) + b"\0"
    if info:
        g(["update-index", "--add", "-z", "--index-info"], stdin=info)
    ita = state.get("intent_to_add") or []
    if ita:
        g(["add", "-N", "--pathspec-from-file=-", "--pathspec-file-nul"],
          stdin=b"".join(os.fsencode(p) + b"\0" for p in ita))
    for k, v in state.get("config") or []:
        g(["config", "--add", k, v])


def _ensure_parent(dest, rel):
    cur = dest
    parts = rel.split("/")[:-1]
    for c in parts:
        cur = os.path.join(cur, c)
        if os.path.islink(cur):
            raise ms.PromotionError("unsafe_tree", "symlinked directory %s" % rel)
        if not os.path.isdir(cur):
            os.mkdir(cur)


def _copy_verified(src, dst, sha):
    h = hashlib.sha256()
    try:
        fi = open(src, "rb")
    except OSError:
        raise ms.PromotionError("missing_base", "object %s" % sha)
    fd = os.open(dst, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with fi, os.fdopen(fd, "wb") as fo:
        for chunk in iter(lambda: fi.read(1 << 20), b""):
            h.update(chunk)
            fo.write(chunk)
    if h.hexdigest() != sha:
        raise ms.PromotionError("object_corrupt", sha)


def write_tree(tree, files_dir, dest):
    for e in tree["entries"]:
        rel = e["path"]
        if not _safe_rel(rel):
            raise ms.PromotionError("unsafe_tree", "bad path %r" % rel)
        _ensure_parent(dest, rel)
        full = os.path.join(dest, rel)
        if os.path.lexists(full):
            raise ms.PromotionError("unsafe_tree", "already exists: %s" % rel)
        if e["type"] == "symlink":
            os.symlink(e["target"], full)
        else:
            _copy_verified(os.path.join(files_dir, e["sha256"]), full, e["sha256"])
            os.chmod(full, int(e["mode"], 8))


def _units_problem(rec):
    """A string naming what is wrong with an untrusted record's `submodules`
    list (the unit tree and every value that later reaches a path or a git
    argument), or None."""
    entries = rec.get("submodules") or []
    if rec.get("root_kind") != "git":
        return "submodules on a plain root" if entries else None
    seen = {}
    for e in entries:
        if not isinstance(e, dict):
            return "entry"
        path, name, parent = e.get("path"), e.get("name"), e.get("parent")
        if not (_safe_rel(path) and _safe_rel(name)):
            return "path or name"
        if path in seen:
            return "duplicate path"
        if parent is not None:
            p = seen.get(parent)
            if p is None or p["state"] != "initialized" or not path.startswith(parent + "/"):
                return "parent of %s" % path
        gl, head, fp = e.get("gitlink"), e.get("head"), e.get("fingerprint")
        if not (isinstance(gl, str) and HEXOID.match(gl)):
            return "gitlink of %s" % path
        if e.get("state") == "initialized":
            if not (head is None or (isinstance(head, str) and HEXOID.match(head))):
                return "head of %s" % path
            if not (isinstance(fp, str) and HEX64.match(fp)):
                return "fingerprint of %s" % path
        elif e.get("state") == "uninitialized":
            if head is not None or fp is not None:
                return "uninitialized %s carries state" % path
        else:
            return "state of %s" % path
        seen[path] = e
    return None


def _check_unit_names(rec, payload_names):
    """Every `submodules/` payload file belongs to an initialized unit."""
    inits = {e["path"] for e in rec.get("submodules") or [] if e["state"] == "initialized"}
    for name in payload_names:
        if not name.startswith("submodules/"):
            continue
        rest = name[len("submodules/"):]
        i = rest.find("/.git/")
        if i < 0 or rest[:i] not in inits:
            raise ms.PromotionError("bad_payload", "payload file outside any unit: %s" % name)


def _ensure_active(parent_dest, name):
    """Make `git submodule status` see the checkout as initialized without
    `git submodule init`: keep the source's `submodule.<name>.url/active`
    (restored with the unit's config) and add `active` only if neither came."""
    key = "submodule.%s." % name
    have = [git(["config", "--get", key + k], cwd=parent_dest, isolated=True)[0] == 0
            for k in ("url", "active")]
    if not any(have):
        git_ok(["config", key + "active", "true"], "config submodule active", cwd=parent_dest, isolated=True)


def _restore_units(rec, payload_dir, objstore, dest, shared, root_state):
    """Reconstruct every initialized unit below `dest`, parents first."""
    entries = rec.get("submodules") or []
    gid = rec["generation_id"]
    files_dir = os.path.join(objstore, "files")

    def recurse(parent, parent_dest, parent_state, parent_gitdir):
        want = {g["path"]: g["sha"] for g in parent_state.get("gitlinks") or []}
        mine = [e for e in entries if (e.get("parent") or "") == parent]
        got = {(e["path"][len(parent) + 1:] if parent else e["path"]): e for e in mine}
        if set(got) != set(want):
            raise ms.PromotionError("bad_payload", "submodule entries differ from the gitlinks of %s"
                                    % (parent or "the superproject"))
        for rel in sorted(got, key=_bkey):
            e = got[rel]
            if want[rel] != e["gitlink"]:
                raise ms.PromotionError("gitlink_mismatch", "%s: index %s, record %s"
                                        % (e["path"], want[rel], e["gitlink"]))
            _ensure_parent(parent_dest, rel)
            wt = os.path.join(parent_dest, rel)
            os.makedirs(wt, exist_ok=True)
            if e["state"] != "initialized":
                continue
            base = unit_base(payload_dir, e["path"])
            ustate = _read_state(base)
            utree = _read_tree(base)
            gitdir = os.path.join(parent_gitdir, "modules", e["name"])
            restore_git_unit(gid, ustate, os.path.join(base, "git"), wt,
                             module_store_dir(objstore, e["path"]), shared, gitdir=gitdir)
            write_tree(utree, files_dir, wt)
            _ensure_active(parent_dest, e["name"])
            recurse(e["path"], wt, ustate, gitdir)

    recurse("", dest, root_state, os.path.join(dest, ".git"))


def reconstruct(rec, payload_dir, objstore, dest, shared):
    """Rebuild the generation's materialized tree at `dest`: the
    superproject, then every initialized submodule unit."""
    os.makedirs(dest, exist_ok=True)
    problem = _units_problem(rec)
    if problem:
        raise ms.PromotionError("bad_record", "submodules: " + problem)
    tree = _read_tree(payload_dir)
    state = None
    if rec["root_kind"] == "git":
        state = _read_state(payload_dir)
        restore_git_unit(rec["generation_id"], state, os.path.join(payload_dir, "git"),
                         dest, os.path.join(objstore, "git"), shared)
    write_tree(tree, os.path.join(objstore, "files"), dest)
    if state is not None:
        _restore_units(rec, payload_dir, objstore, dest, shared, state)
    return tree, state


# ---------------------------------------------------------------------------
# validation (destination) and the pull packer (authority)
# ---------------------------------------------------------------------------


def _import_objects(env, rec, staging, sp, tree):
    declared = rec.get("payload") or {}
    for e in tree["entries"]:
        if e["type"] != "file":
            continue
        sha = e["sha256"]
        dst = os.path.join(sp["files"], sha)
        if os.path.lexists(dst):
            continue
        src = os.path.join(staging, "objects", sha)
        if not os.path.isfile(src):
            raise ms.PromotionError("missing_base", "object %s" % sha)
        if declared.get("objects/" + sha) != sha:
            raise ms.PromotionError("object_mismatch", sha)
        _link_or_copy(src, dst)


def _import_git(gid, base, git_dir, state):
    """Unbundle one unit's `git/bundle` into its bare store repository and
    keep its refs reachable under refs/gen/<gid>/."""
    bundle = os.path.join(base, "git", "bundle")
    if os.path.exists(bundle):
        rc, _o, err = git(["bundle", "unbundle", bundle], git_dir=git_dir, isolated=True)
        if rc != 0:
            text = err.decode("utf-8", "replace")
            reason = "missing_base" if ("prerequisite" in text or "lacks" in text) else "bad_bundle"
            raise ms.PromotionError(reason, text.strip()[:200])
    pairs = _git_unit_refs(state)
    shas = sorted({s for _n, s in pairs})
    if shas:
        rc, out, _e = git(["cat-file", "--batch-check"], git_dir=git_dir, isolated=True,
                          stdin="".join(s + "\n" for s in shas).encode("ascii"))
        for line in out.decode("ascii", "replace").splitlines():
            if line.endswith(" missing"):
                raise ms.PromotionError("missing_base", "commit " + line.split(" ")[0])
        lines = "".join("update %s %s\n" % (_gref(gid, n), s) for n, s in pairs)
        rc, _o, err = git(["update-ref", "--stdin"], git_dir=git_dir, isolated=True,
                          stdin=lines.encode("utf-8", "surrogateescape"))
        if rc != 0:
            raise ms.PromotionError("store_ref_failed", err.decode("utf-8", "replace")[:200])
    _make_private(git_dir)


def _check_untracked(base, tree):
    ulist = os.path.join(base, "git", "untracked.list")
    if os.path.exists(ulist):
        with open(ulist, "rb") as f:
            listed = {_fs(p) for p in _split_nul(f.read())}
        if not listed <= {e["path"] for e in tree["entries"]}:
            raise ms.PromotionError("bad_payload", "untracked.list names files outside tree.json")


def _verify_units(dest, entries, unit_fps):
    """After reconstruction: the parent's index gitlink and each unit's HEAD
    equal the record, and every initialized unit fingerprint matches."""
    for e in entries:
        parent = e.get("parent") or ""
        pdir = os.path.join(dest, parent) if parent else dest
        rel = e["path"][len(parent) + 1:] if parent else e["path"]
        rc, out, _e = git(["ls-files", "-s", "--", rel], cwd=pdir, isolated=True)
        line = out.decode("utf-8", "surrogateescape").split("\t")[0].split(" ") if rc == 0 and out else []
        if not (len(line) == 3 and line[0] == "160000" and line[1] == e["gitlink"]):
            raise ms.PromotionError("gitlink_mismatch", "%s: reconstructed index gitlink differs from the record"
                                    % e["path"])
        if e["state"] != "initialized":
            continue
        udir = os.path.join(dest, e["path"])
        if not os.path.lexists(os.path.join(udir, ".git")):
            raise ms.PromotionError("reconstruct_failed", "%s was not reconstructed" % e["path"])
        rc, out, _e = git(["rev-parse", "-q", "--verify", "HEAD^{commit}"], cwd=udir, isolated=True)
        head = out.decode("ascii", "replace").strip() if rc == 0 else None
        if head != e.get("head"):
            raise ms.PromotionError("gitlink_mismatch", "%s: reconstructed HEAD differs from the record"
                                    % e["path"])
        if unit_fps.get(e["path"]) != e["fingerprint"]:
            raise ms.PromotionError("fingerprint_mismatch", "unit %s differs from the source" % e["path"])


def validate_root(env, staging):
    """Import the payload into the object store, reconstruct the exact state
    (superproject and every submodule unit) in a disposable directory and
    compare the semantic fingerprints."""
    rec = _read_json(os.path.join(staging, ms.RECORD_NAME))
    if rec is None or rec.get("schema") != rt.SOURCE_GEN_SCHEMA or rt.validate_generation_record(rec):
        raise ms.PromotionError("bad_record")
    problem = _units_problem(rec)
    if problem:
        raise ms.PromotionError("bad_record", "submodules: " + problem)
    _check_unit_names(rec, rec.get("payload") or {})
    rid = rec["root_id"]
    gid = rec["generation_id"]
    sp = ensure_store(env, rid, git_repo=rec["root_kind"] == "git")
    tree = _read_tree(staging)
    state = None
    units = []  # (entry, base, tree, state)
    if rec["root_kind"] == "git":
        state = _read_state(staging)
        _check_untracked(staging, tree)
        for e in rec["submodules"]:
            if e["state"] == "initialized":
                base = unit_base(staging, e["path"])
                utree, ustate = _read_tree(base), _read_state(base)
                _check_untracked(base, utree)
                units.append((e, base, utree, ustate))
    _import_objects(env, rec, staging, sp, tree)
    for _e, _b, utree, _s in units:
        _import_objects(env, rec, staging, sp, utree)
    if state is not None:
        _import_git(gid, staging, sp["git"], state)
        for e, base, _t, ustate in units:
            _import_git(gid, base, ensure_module_store(env, rid, e["path"]), ustate)
    _make_private(sp["files"])
    disp = ms.new_staging(env, "root", "val-" + rid)
    try:
        dest = os.path.join(disp, "tree")
        try:
            reconstruct(rec, staging, sp["base"], dest, shared=True)
            unit_fps = {}
            fp = fingerprint_dir(dest, rec["root_kind"], rec["manifest_fingerprint"],
                                 submodules=rec["submodules"], unit_fps=unit_fps)
            if state is not None:
                _verify_units(dest, rec["submodules"], unit_fps)
        except BuildError as e:
            raise ms.PromotionError("reconstruct_failed", str(e))
        except Mutated as e:
            raise ms.PromotionError("reconstruct_failed", str(e))
        if fp != rec["content_fingerprint"]:
            raise ms.PromotionError("fingerprint_mismatch", "reconstruction differs from the source")
    finally:
        ms.discard(disp)


def _existing_commits(git_dir, cwd, shas):
    shas = sorted(set(s for s in shas if s and HEXOID.match(s)))
    if not shas:
        return []
    rc, out, _e = git(["cat-file", "--batch-check"], cwd=cwd, git_dir=git_dir, isolated=bool(git_dir),
                      stdin="".join(s + "^{commit}\n" for s in shas).encode("ascii"))
    ok = []
    if rc != 0:
        return ok
    for s, line in zip(shas, out.decode("ascii", "replace").splitlines()):
        if not line.endswith(" missing") and " commit " in line:
            ok.append(s)
    return ok


def _pack_git_unit(gen_base, out_base, store_git, gid, state, base_tips):
    """Copy one unit's state and patches and bundle what a puller holding
    `base_tips` lacks, from the unit's store repository."""
    os.makedirs(os.path.join(out_base, "git"), mode=0o700, exist_ok=True)
    for name in ("state.json", "staged.patch", "unstaged.patch", "untracked.list"):
        src = os.path.join(gen_base, "git", name)
        if os.path.exists(src):
            shutil.copyfile(src, os.path.join(out_base, "git", name))
    names = [_gref(gid, n) for n, _s in _git_unit_refs(state)]
    prereq = _existing_commits(store_git, None, base_tips)
    if names:
        args = ["bundle", "create", os.path.join(out_base, "git", "bundle")] + names + ["^" + s for s in prereq]
        rc, _o, err = git(args, git_dir=store_git, isolated=True)
        if rc != 0 and b"empty bundle" not in err.lower():
            raise ms.PromotionError("pack_failed", err.decode("utf-8", "replace")[:200])


def _mkdirs_private(path):
    parts = []
    cur = path
    while not os.path.isdir(cur):
        parts.append(cur)
        cur = os.path.dirname(cur)
    for p in reversed(parts):
        os.mkdir(p, 0o700)


def pack_root(env, key, gen_dir, have):
    """A self-contained payload for a host that holds generation `have` (or
    nothing): per unit (superproject and every initialized submodule) a
    bundle with `have`'s tips as prerequisites when `have` is known here, and
    every content object `have` did not reference."""
    rec = _read_json(os.path.join(gen_dir, ms.RECORD_NAME))
    if rec is None:
        raise ms.PromotionError("bad_record")
    problem = _units_problem(rec)
    if problem:
        raise ms.PromotionError("bad_record", "submodules: " + problem)
    gid = rec["generation_id"]
    sp = store_paths(env, key)
    paths = [""] + [e["path"] for e in rec["submodules"] if e["state"] == "initialized"]
    if rec["root_kind"] != "git":
        paths = [""]
    trees = {p: _read_tree(unit_base(gen_dir, p)) for p in paths}
    base_shas, base_tips = set(), {}
    if have and have != gid and rt.GID_RE.match(have):
        hdir = ms.generation_dir(env, "root", key, have)
        try:
            hrec = _read_json(os.path.join(hdir, ms.RECORD_NAME)) or {}
            hpaths = [""] + [e["path"] for e in hrec.get("submodules") or [] if e.get("state") == "initialized"]
            for p in hpaths:
                htree = _read_tree(unit_base(hdir, p))
                base_shas |= {e["sha256"] for e in htree["entries"] if e["type"] == "file"}
                if rec["root_kind"] == "git":
                    base_tips[p] = _read_state(unit_base(hdir, p)).get("tips") or []
        except (ms.PromotionError, KeyError, TypeError):
            base_shas, base_tips = set(), {}
    out = ms.new_staging(env, "root", key)
    try:
        for p in paths:
            ob = unit_base(out, p)
            if p:
                _mkdirs_private(ob)
            shutil.copyfile(os.path.join(unit_base(gen_dir, p), "tree.json"), os.path.join(ob, "tree.json"))
            if rec["root_kind"] == "git":
                store_git = sp["git"] if not p else module_store_dir(sp["base"], p)
                _pack_git_unit(unit_base(gen_dir, p), ob, store_git, gid,
                               _read_state(unit_base(gen_dir, p)), base_tips.get(p, []))
        os.mkdir(os.path.join(out, "objects"), 0o700)
        for p in paths:
            for e in trees[p]["entries"]:
                if e["type"] != "file" or e["sha256"] in base_shas:
                    continue
                dst = os.path.join(out, "objects", e["sha256"])
                if not os.path.lexists(dst):
                    src = os.path.join(sp["files"], e["sha256"])
                    if not os.path.isfile(src):
                        raise ms.PromotionError("pack_failed", "object %s missing" % e["sha256"])
                    _link_or_copy(src, dst)
        rec2 = dict(rec)
        rec2["payload"] = ms.hash_payload(out)
        ms.write_record(out, rec2)
    except BaseException:
        ms.discard(out)
        raise
    return out


def register():
    mt.VALIDATORS["root"] = validate_root
    mt.PACKERS["root"] = pack_root


# ---------------------------------------------------------------------------
# capture
# ---------------------------------------------------------------------------


def _write_bytes(path, data):
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, "wb") as f:
        f.write(data)


def _copy_object(src, dst, want_sha):
    """Copy one live file into staging; the content read must hash to the
    fingerprinted value."""
    h = hashlib.sha256()
    try:
        fd = os.open(src, os.O_RDONLY | os.O_NOFOLLOW)
    except OSError as e:
        raise Mutated(str(e))
    out = os.open(dst, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    try:
        with os.fdopen(fd, "rb") as fi, os.fdopen(out, "wb") as fo:
            for chunk in iter(lambda: fi.read(1 << 20), b""):
                h.update(chunk)
                fo.write(chunk)
    except OSError as e:
        raise Mutated(str(e))
    if h.hexdigest() != want_sha:
        raise Mutated("content changed during capture")


_DIFF_ARGS = ["--binary", "--full-index", "--no-renames", "--no-textconv", "--no-ext-diff",
              "--no-color", "--ignore-submodules=all", "--src-prefix=a/", "--dst-prefix=b/"]


def capture_git_unit(root_abs, unit_dir, gs, sc, base_tips):
    """Write the git parts of one unit into `unit_dir` (git/). -> the
    state.json dict."""
    os.makedirs(unit_dir, mode=0o700, exist_ok=True)
    base = [] if gs["head"] else [EMPTY_TREE]
    staged = git_ok(["diff", "--cached"] + _DIFF_ARGS + base, "diff --cached", cwd=root_abs)
    unstaged = git_ok(["diff"] + _DIFF_ARGS, "diff", cwd=root_abs)
    ita = [_fs(p) for p in _split_nul(git_ok(
        ["diff", "--name-only", "--diff-filter=A", "-z", "--no-renames", "--ignore-submodules=all"],
        "diff ita", cwd=root_abs))]
    _write_bytes(os.path.join(unit_dir, "staged.patch"), staged)
    _write_bytes(os.path.join(unit_dir, "unstaged.patch"), unstaged)
    _write_bytes(os.path.join(unit_dir, "untracked.list"),
                 b"".join(os.fsencode(p) + b"\0" for p in sc.untracked))
    cfg = []
    rc, out, _e = git(["config", "--local", "-z", "--get-regexp", r"^(remote|branch|submodule)\."], cwd=root_abs)
    if rc == 0:
        for rec in _split_nul(out):
            k, _n, v = rec.partition(b"\n")
            cfg.append([k.decode("utf-8", "surrogateescape"), v.decode("utf-8", "surrogateescape")])
    sym = gs["symbolic"]
    tips = sorted({x for x in [gs["head"]] + [r["peeled"] or r["sha"] for r in gs["refs"]] if x})
    state = {
        "version": 1, "root_kind": "git",
        "head": {"symbolic": sym, "commit": gs["head"],
                 "branch": sym[len("refs/heads/"):] if sym and sym.startswith("refs/heads/") else None},
        "refs": [{"name": r["name"], "sha": r["sha"]} for r in gs["refs"]],
        "gitlinks": gs["gitlinks"], "intent_to_add": ita, "config": cfg,
        "lfs_pointer_files": list(sc.lfs_pointer_files), "tips": tips,
    }
    names = (["HEAD"] if gs["head"] else []) + [r["name"] for r in gs["refs"]]
    if names:
        prereq = _existing_commits(None, root_abs, base_tips)
        args = ["bundle", "create", os.path.join(unit_dir, "bundle")] + names + ["^" + s for s in prereq]
        rc, _o, err = git(args, cwd=root_abs)
        if rc != 0 and b"empty bundle" not in err.lower():
            raise BuildError("bundle: " + err.decode("utf-8", "replace").strip()[:300])
    rt.write_json_atomic(os.path.join(unit_dir, "state.json"), state)
    return state


def _build(ut, staging, have, base_tips, unit_tips):
    """Write every unit of the live tree `ut` into `staging`: the shared
    content objects once, then per unit its git parts and tree.json."""
    objdir = os.path.join(staging, "objects")
    os.mkdir(objdir, 0o700)
    sent = set()
    for u in walk_units(ut):
        base = unit_base(staging, u.path)
        if u.path:
            _mkdirs_private(base)
        tree_paths = set(u.sc.untracked) | set(u.sc.included_ignored)
        tree_entries = [e for e in u.view.entries if e["path"] in tree_paths]
        tree_entries.sort(key=lambda e: _bkey(e["path"]))
        for e in tree_entries:
            if e["type"] != "file":
                continue
            sha = e["sha256"]
            if sha in have or sha in sent:
                continue
            _copy_object(os.path.join(u.abs, e["path"]), os.path.join(objdir, sha), sha)
            sent.add(sha)
        if u.view.gs is not None:
            capture_git_unit(u.abs, os.path.join(base, "git"), u.view.gs, u.sc,
                             base_tips if not u.path else unit_tips.get(u.path, []))
        rt.write_json_atomic(os.path.join(base, "tree.json"), {"version": 1, "entries": tree_entries})


def _fetch_facts(env, args):
    """-> (facts dict, None) or (None, reason)."""
    if env.is_authority():
        try:
            return source_status(env, **args), None
        except KeyError as e:
            return None, "unknown thread: %s" % e
    cmd = ["source-status"]
    for k, v in sorted(args.items()):
        cmd += ["--root-id" if k == "root_id" else "--thread", v]
    rc, out, _e = rt.capture_remote(env, cmd)
    if rc is None or rc == 255:
        return None, "unreachable"
    if rc != 0:
        return None, "source-status exit %s" % rc
    for line in out.splitlines()[::-1]:
        try:
            v = json.loads(line)
        except ValueError:
            continue
        if isinstance(v, dict) and "current" in v:
            return v, None
    return None, "source-status gave no result"


def _record_error(env, thread, error):
    tid = thread["thread_id"]
    if env.is_authority():
        return record_source_error(env, tid, error)
    rc, _o, _e = rt.capture_remote(env, ["record-source-error", tid], stdin_text=rt.jdump(error) + "\n")
    return rc == 0


def capture_source(env, thread, allow_size=False, facts=None):
    """Capture the thread's root as a source generation. -> (status, detail)."""
    rid, rel = thread.get("root_id"), thread.get("root")
    if thread.get("controller") != env.host():
        return "not_controller", "controller is %s" % thread.get("controller")
    if not rel or not rid:
        return "no_root", "thread has no root"
    elig = mr.eligibility(env, rel)
    if elig["status_only"]:
        return "status_only", elig["reason"]
    if thread.get("worktree_lock") != rid:
        return "no_lock", "thread does not hold the worktree lock"
    root_abs = os.path.join(os.path.realpath(env.home), rel)
    if not os.path.isdir(root_abs):
        return "no_root", "not a directory: %s" % root_abs
    if facts is None:
        facts, why = _fetch_facts(env, {"root_id": rid})
        if facts is None:
            return ("unreachable" if why == "unreachable" else "error"), why
    rules = mr.resolve_rules(env, root_abs)
    sc = mr.scan(env, root_abs, rules)
    cur = facts.get("current")
    try:
        ut = scan_tree(env, root_abs, rules, sc=sc)
    except BuildError as e:
        return "error", str(e)
    extra = [(u.sc, u.abs, u.path) for u in walk_units(ut) if u.path]
    cap = mr.cap_check(env, root_abs, cur is None, bool(allow_size or facts.get("mirror_allow_size")),
                       prescan=sc, extra=extra)
    if cap is not None:
        old = thread.get("error")
        if not (isinstance(old, dict) and old.get("code") == cap["code"]
                and (old.get("details") or {}).get("bytes") == cap["details"]["bytes"]):
            _record_error(env, thread, cap)
        return "over_cap", cap["message"]
    plan = (False, True) if cur is not None else (True,)
    status, detail = "error", ""
    for full in plan:
        status, detail = _attempt(env, thread, root_abs, rules, ut if full == plan[0] else None,
                                  facts, full)
        if status == "rejected" and str(detail).startswith("missing_base") and not full:
            continue
        break
    if status in ("promoted", "unchanged"):
        old = thread.get("error")
        if isinstance(old, dict) and old.get("code") == mr.CAP_ERROR_CODE:
            _record_error(env, thread, None)
    return status, detail


def _attempt(env, thread, root_abs, rules, ut, facts, full):
    rid = thread["root_id"]
    mfp = rules.manifest_fingerprint
    try:
        if ut is None:
            ut = scan_tree(env, root_abs, rules)
        hash_tree(ut, mfp)
    except Mutated as e:
        return "retry", "source changed while reading: %s" % e
    except BuildError as e:
        return "error", str(e)
    if any(u.view.gs is not None and u.view.gs["unmerged"] for u in walk_units(ut)):
        return "retry", "unmerged index entries"
    fp1 = ut.fp
    cur = facts.get("current")
    if (not full and cur and cur.get("content_fingerprint") == fp1
            and cur.get("control_epoch") == thread["control_epoch"]
            and cur.get("source_host") == env.host()):
        return "unchanged", cur["generation_id"]
    base = None if (full or not cur) else cur
    have = set(facts.get("objects") or []) if base else set()
    staging = ms.new_staging(env, "root", rid)
    try:
        try:
            _build(ut, staging, have, (base or {}).get("tips") or [], (base or {}).get("unit_tips") or {})
        except Mutated as e:
            return "retry", "source changed during capture: %s" % e
        except BuildError as e:
            return "error", str(e)
        rt.fault_point("source.capture")
        if CAPTURE_HOOK is not None:
            CAPTURE_HOOK()
        try:
            ut2 = scan_tree(env, root_abs, rules)
            hash_tree(ut2, mfp)
        except Mutated as e:
            return "retry", "source changed during capture: %s" % e
        except BuildError as e:
            return "error", str(e)
        if ut2.fp != fp1:
            return "retry", "source changed during capture"
        ts = rt.now_ts()
        units = list(walk_units(ut))
        subs = unit_entries(ut)
        excluded = sorted({x for u in units for x in u.sc.excluded_present}, key=_bkey)
        pointers = sum(len(u.sc.lfs_pointer_files) for u in units)
        record = rt.source_generation_record(
            generation_id=rt.new_generation_id(ts), root=thread["root"], root_id=rid,
            root_kind=ut.sc.root_kind, source_host=env.host(), thread_id=thread["thread_id"],
            control_epoch=thread["control_epoch"], worktree_lock=thread["worktree_lock"],
            created_at=ts, content_fingerprint=fp1, manifest_fingerprint=mfp,
            byte_count=sum(sum(u.view.sizes.values()) for u in units),
            base_generation=base["generation_id"] if base else None, submodules=subs,
            excluded_present=excluded,
            lfs={"pointer_files": pointers, "unsmudged": bool(pointers)},
            payload=ms.hash_payload(staging), complete_hosts=[])
        problems = rt.validate_generation_record(record)
        if problems:
            return "error", "invalid record: " + "; ".join(problems[:3])
        ms.write_record(staging, record)
        if env.is_authority():
            res, detail = ms.promote_on_authority(env, "root", record, staging, validate=lambda s: validate_root(env, s))
        else:
            res, detail = mt.push_generation(env, "root", record, staging)
        return ("promoted" if res == "promoted" else res), detail
    finally:
        ms.discard(staging)


# ---------------------------------------------------------------------------
# authority facts and thread errors
# ---------------------------------------------------------------------------


def source_status(env, root_id=None, thread_id=None):
    """Authority: {current, mirror_allow_size, objects[, thread]}. Raises
    KeyError(thread_id) for an unknown thread."""
    out = {}
    if thread_id is not None:
        thread = rt.Store(env).load_thread(thread_id)
        if thread is None:
            raise KeyError(thread_id)
        out["thread"] = thread
        root_id = thread.get("root_id")
    if not root_id:
        out.update(current=None, mirror_allow_size=False, objects=[])
        return out
    rec = ms.read_current(env, "root", root_id)
    cur = None
    if rec is not None:
        tips = []
        state = _read_json(os.path.join(ms.generation_dir(env, "root", root_id, rec["generation_id"]),
                                        "git", "state.json"))
        if state is not None:
            tips = list(state.get("tips") or [])
        cur = {k: rec.get(k) for k in ("generation_id", "created_at", "content_fingerprint", "source_host",
                                       "control_epoch", "base_generation", "byte_count",
                                       "manifest_fingerprint")}
        cur["tips"] = tips
        cur["unit_tips"] = {}
        gdir = ms.generation_dir(env, "root", root_id, rec["generation_id"])
        for e in rec.get("submodules") or []:
            if isinstance(e, dict) and e.get("state") == "initialized" and _safe_rel(e.get("path")):
                us = _read_json(os.path.join(unit_base(gdir, e["path"]), "git", "state.json"))
                if us is not None:
                    cur["unit_tips"][e["path"]] = list(us.get("tips") or [])
    idx = ms.load_index(env, "root", root_id)
    try:
        objs = sorted(n for n in os.listdir(store_paths(env, root_id)["files"]) if HEX64.match(n))
    except OSError:
        objs = []
    out.update(current=cur, mirror_allow_size=bool(idx.get("mirror_allow_size")), objects=objs)
    return out


def record_source_error(env, thread_id, error):
    st = rt.Store(env)
    with st.lock():
        t = st.load_thread(thread_id)
        if t is None:
            return False
        t["error"] = error
        st.save_thread(t)
        ms._bump(st)
    return True


# ---------------------------------------------------------------------------
# CLI
# ---------------------------------------------------------------------------


def _jprint(obj):
    sys.stdout.write(rt.jdump(obj) + "\n")


def cmd_source_status(env, args):
    opts = {}
    if len(args) == 2 and args[0] == "--root-id" and rt.ROOT_ID_RE.match(args[1]):
        opts = {"root_id": args[1]}
    elif len(args) == 2 and args[0] == "--thread" and rt.norm_uuid(args[1]):
        opts = {"thread_id": rt.norm_uuid(args[1])}
    else:
        return rt.usage_error("source-status --root-id <root_id> | --thread <thread_id>")
    if not env.is_authority():
        return rt.relay_remote(env, ["source-status"] + list(args))
    try:
        _jprint(source_status(env, **opts))
    except KeyError:
        rt.err("unknown thread")
        return rt.EX_UNKNOWN_THREAD
    return 0


def cmd_record_source_error(env, args):
    tid = rt.norm_uuid(args[0]) if len(args) == 1 else None
    if tid is None:
        return rt.usage_error("record-source-error <thread_id>   (error JSON or null on stdin)")
    if not env.is_authority():
        return rt.relay_remote(env, ["record-source-error"] + list(args))
    try:
        err = json.loads(sys.stdin.read() or "null")
    except ValueError:
        rt.err("stdin is not JSON")
        return rt.EX_USAGE
    if err is not None and not (isinstance(err, dict) and isinstance(err.get("code"), str)):
        rt.err("error must be null or an object with a code")
        return rt.EX_USAGE
    if not record_source_error(env, tid, err):
        rt.err("unknown thread %s" % tid)
        return rt.EX_UNKNOWN_THREAD
    return 0


_RESULT_EXIT = {"promoted": 0, "unchanged": 0, "status_only": 0, "unreachable": 6}


def cmd_snapshot_source(env, args):
    allow = "--allow-size" in args
    rest = [a for a in args if a != "--allow-size"]
    tid = rt.norm_uuid(rest[0]) if len(rest) == 1 else None
    if tid is None:
        return rt.usage_error("snapshot-source <thread_id> [--allow-size]")
    facts, why = _fetch_facts(env, {"thread_id": tid})
    if facts is None:
        rt.err("cannot read the thread: %s" % why)
        if why == "unreachable":
            return rt.EX_UNREACHABLE
        return rt.EX_UNKNOWN_THREAD if "unknown thread" in why else rt.EX_FAIL
    status, detail = capture_source(env, facts["thread"], allow_size=allow, facts=facts)
    _jprint({"result": status, "detail": detail})
    return _RESULT_EXIT.get(status, rt.EX_FAIL)


def _under(path, top):
    return path == top or path.startswith(top.rstrip("/") + "/")


def cmd_materialize_source(env, args):
    rid = dest = None
    i = 0
    try:
        while i < len(args):
            if args[i] == "--dest":
                dest = args[i + 1]
                i += 2
            elif rid is None and not args[i].startswith("-"):
                rid = args[i]
                i += 1
            else:
                raise ValueError
    except (IndexError, ValueError):
        rid = None
    if rid is None or not rt.ROOT_ID_RE.match(rid) or not dest:
        return rt.usage_error("materialize-source <root_id> --dest <dir>")
    given = os.path.abspath(dest)
    if os.path.islink(given):
        rt.err("--dest must not be a symbolic link")
        return rt.EX_FAIL
    dest_abs = os.path.realpath(given)
    local = ms.read_current(env, "root", rid)
    if not env.is_authority():
        have = local["generation_id"] if local else None
        res, detail = mt.pull_generation(env, "root", rid, have)
        if res == "rejected" and "missing_base" in str(detail) and have:
            res, detail = mt.pull_generation(env, "root", rid, None)
        if res in ("rejected", "unreachable") and local is None:
            rt.err("cannot fetch the generation: %s %s" % (res, detail))
            return rt.EX_UNREACHABLE if res == "unreachable" else rt.EX_FAIL
        local = ms.read_current(env, "root", rid)
    if local is None:
        rt.err("no generation for root %s on this host" % rid)
        return rt.EX_FAIL
    rec = local
    gen_dir = ms.generation_dir(env, "root", rid, rec["generation_id"])
    live = os.path.join(os.path.realpath(env.home), rec["root"])
    for guard in (live, os.path.realpath(env.state)):
        if _under(dest_abs, guard) or _under(guard, dest_abs):
            rt.err("refusing to materialize into %s: it is, contains or lies inside %s" % (dest_abs, guard))
            return rt.EX_FAIL
    allowed_top = {p.split("/")[0] for p in rec["excluded_present"]}
    preserved = []
    made_dest = False
    if os.path.lexists(dest_abs):
        if not os.path.isdir(dest_abs):
            rt.err("--dest exists and is not a directory")
            return rt.EX_FAIL
        names = os.listdir(dest_abs)
        extra = sorted(n for n in names if n not in allowed_top)
        if extra:
            rt.err("destination is not empty (%s ...); only excluded entries may pre-exist" % extra[0])
            return rt.EX_FAIL
        preserved = [p for p in rec["excluded_present"] if os.path.lexists(os.path.join(dest_abs, p))]
    else:
        os.makedirs(dest_abs)
        os.chmod(dest_abs, 0o755)
        made_dest = True
    sp = store_paths(env, rid)
    os.umask(0o022)  # a sandbox working tree is the user's, not v2 state
    failure = None
    try:
        _tree, state = reconstruct(rec, gen_dir, sp["base"], dest_abs, shared=False)
        fp = fingerprint_dir(dest_abs, rec["root_kind"], rec["manifest_fingerprint"], skip=preserved,
                             submodules=rec["submodules"])
        if fp != rec["content_fingerprint"]:
            failure = "materialized tree does not match the generation fingerprint"
    except (ms.PromotionError, BuildError, Mutated) as e:
        failure = "materialization failed: %s" % e
    if failure:
        if made_dest:  # only a directory this call made is ever removed
            shutil.rmtree(dest_abs, ignore_errors=True)
        rt.err(failure)
        return rt.EX_FAIL
    ptrs = list((state or {}).get("lfs_pointer_files") or [])
    for e in rec["submodules"]:
        if e["state"] == "initialized":
            us = _read_json(os.path.join(unit_base(gen_dir, e["path"]), "git", "state.json")) or {}
            ptrs += [e["path"] + "/" + p for p in us.get("lfs_pointer_files") or []]
    line = mr.notice(rec["excluded_present"], dest_abs, mr.lfs_unsmudged(dest_abs, ptrs))
    if line:
        sys.stdout.write(line + "\n")
    return 0
