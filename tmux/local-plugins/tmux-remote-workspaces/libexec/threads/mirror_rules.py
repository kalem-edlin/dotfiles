"""mirror_rules -- mirror-ignore rules, eligibility, size cap and notices (P2, W2).

Design: docs/tasks/remote-thread-mirroring.md D9, D10, D12 and the 2026-11-25
amendments; plan: docs/tasks/remote-thread-mirroring-p2-plan.md, "Rule
evaluation", "Source representation", "Eligibility, cap, notices, and
retention", work unit W2. Python 3.9 stdlib plus the system `git` and bash.

`rt` is the rwthreads module, injected by rwthreads.py (`_bind_siblings`); this
module never imports the script a second time.

Python API (the contract W3, W7 and W8 code against)
----------------------------------------------------
manifest_path(env)
    RW_THREADS_MIRROR_IGNORE when set, else <plugin>/mirror-ignore.
parse_manifest(text)
    Ordered [(section_key, [rule lines])]. Comments (`#` in column 0) and
    blank lines are dropped; rules keep gitignore syntax verbatim except that
    trailing spaces are trimmed as git does (an escaped `\\ ` is kept). A
    line that starts with `[` and ends with `]` is a section header (it wins
    over a character-class rule of that exact shape); rules before the first
    header belong to no section and are dropped.
root_identity(env, root_abs)
    {root_abs, root_rel, root_kind: "git"|"plain", remote_identity,
    git_toplevel}. root_rel and remote_identity come from the shell helpers
    rw_root_rel and rw_git_remote_identity (scripts/common.sh), called once in
    a `bash -c` that only sources that file (it defines functions and two
    variables, nothing else). root_rel is None outside $HOME or for $HOME
    itself. root_kind is "git" only when root_abs is the repository toplevel
    (a worktree, linked or not); a subdirectory of a repository or a folder
    outside any repository is "plain". remote_identity is None unless the
    root is a git root with an `origin`. git_toplevel is the physical toplevel
    when root_abs is inside a repository, else None.
resolve_rules(env, root_abs) -> Rules
    .sections (selected keys, file order), .rules (merged, file order),
    .manifest_fingerprint (sha256 of the canonical JSON
    {"sections": [...], "rules": [...]}: sorted keys, compact separators,
    ASCII), .file_fingerprint (sha256 of the manifest bytes; of nothing when
    the file is missing), .identity. `[*]` always matches;
    `[<host>/<owner>/<repo>]` when it equals the remote identity (linked
    worktrees share the origin, so they match too); `[~/<path>]` when the
    root_rel equals <path> or lies under it.
scan(env, root_abs, rules=None, prefix=None) -> Scan
    `prefix` (a superproject-relative path) marks a submodule unit (W4): rules
    match `<prefix>/<path>`, `.excluded_present` is superproject-relative and
    every other list stays relative to `root_abs`.
    .included_ignored  sorted root-relative files and symlinks the source
                       channel must carry besides tracked and untracked files:
                       git-ignored files not excluded by the rules (git
                       root), every file not excluded (plain root)
    .excluded_present  sorted top-most excluded entries that exist (an
                       excluded directory is recorded, not its children)
    .tracked, .untracked  git roots only ([] for plain); never excluded
    .symlinks          every included symlink (recorded, never followed)
    .lfs_pointer_files tracked files with `filter=lfs` whose working-tree
                       content is an LFS pointer text
    .sizes             {path: lstat bytes} of included regular files
    .root_kind, .rules (the Rules used)
    Paths are str decoded with surrogateescape (os.fsdecode), sorted bytewise;
    every internal list is NUL-delimited so spaces, newlines and non-UTF-8
    names are safe. Symlinks are never followed; `.git` directories (and
    files), the v2 state dir, rw's own state dir (staging, backups, prior
    generations) are never entered and never reported (code rule, D9
    amendment).
size_account(scan, root_abs, extra=None) -> {bytes, contributors}
    `extra`: [(Scan, abs, prefix)] of submodule units, counted by their
    superproject-relative paths.
    Logical bytes of tracked + untracked + included ignored regular files
    (git's LFS object store and excluded paths are never counted).
    contributors: the ten largest groups, each file under its path truncated
    to two components, sorted by bytes desc then path bytewise asc,
    [{path, bytes}].
cap_check(env, root_abs, first_generation, allow_size, prescan=None, extra=None)
    None when allowed, else the thread error object {code:
    "first_generation_over_cap", message, at, details: {bytes, cap,
    contributors}}. Only a first generation is capped; allow_size passes it.
notice(excluded_present_on_source, dest_root_abs, lfs_unsmudged)
    None or exactly one line `rw: excluded by mirror-ignore and absent here:
    <a>, <b>[, git lfs objects]` (bytewise order, `git lfs objects` last).
lfs_unsmudged(dest_root_abs, lfs_pointer_files) -> bool
eligibility(env, root_rel_or_abs) -> {root, eligible, status_only, reason,
    never_mirror_entry}
take_refusal(env, thread) -> None | (7, reason)
    The shared predicate P3's `take` will call; refuses a status-only root.

Rule evaluation uses Git's own ignore engine only. The merged rules are
written to `info/exclude` of a private scratch repository; paths are asked
with `git check-ignore --no-index --stdin -z -v -n` (directories with a
trailing `/`). Nothing else is consulted: `core.excludesFile` is /dev/null,
no .gitignore exists in the scratch work tree, and global/system git config
is disabled. Matching is case-sensitive on every host (core.ignoreCase is
forced off) so both hosts agree.

CLI (dispatched from rwthreads.py main): mirror-rules, eligibility, mirror-now
(cmd_mirror_rules, cmd_eligibility, cmd_mirror_now below).
"""

from __future__ import annotations

import hashlib
import json
import os
import shutil
import stat
import subprocess
import tempfile
from typing import Any

rt: Any = None  # injected by rwthreads.py

CAP_ERROR_CODE = "first_generation_over_cap"
NOTICE_PREFIX = "rw: excluded by mirror-ignore and absent here: "
LFS_NOTICE = "git lfs objects"
_LFS_MAGIC = (b"version https://git-lfs.github.com/spec/v1\n",
              b"version https://hawser.github.com/spec/v1\n")
_LFS_POINTER_MAX = 1024
_ASK_CHUNK_BYTES = 8000


# ---------------------------------------------------------------------------
# manifest
# ---------------------------------------------------------------------------


def manifest_path(env):
    p = os.environ.get("RW_THREADS_MIRROR_IGNORE")
    if p:
        return p
    return os.path.join(rt.PLUGIN_DIR, "mirror-ignore")


def _trim_rule(line):
    """Trailing spaces are ignored unless quoted with a backslash (git)."""
    out = line.rstrip(" ")
    if out != line:
        n = len(out) - len(out.rstrip("\\"))
        if n % 2 == 1:
            out += " "
    return out


def parse_manifest(text):
    sections = []
    cur = None
    for raw in text.split("\n"):
        line = raw.rstrip("\r")
        trimmed = _trim_rule(line)
        if not trimmed.strip() or line.startswith("#"):
            continue
        if trimmed.startswith("[") and trimmed.endswith("]") and len(trimmed) > 2:
            cur = (trimmed[1:-1].strip(), [])
            sections.append(cur)
            continue
        if cur is not None:
            cur[1].append(trimmed)
    return sections


def _read_manifest(env):
    try:
        with open(manifest_path(env), "rb") as f:
            return f.read()
    except OSError:
        return b""


# ---------------------------------------------------------------------------
# git and shell helpers
# ---------------------------------------------------------------------------


def _git_env():
    e = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
    return e


def _git(root, args, input_bytes=None):
    """-> (rc, stdout bytes). Never raises on a non-zero exit."""
    try:
        p = subprocess.run(["git", "-C", root] + list(args), input=input_bytes,
                           stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=os.environ.copy())
    except OSError:
        return 127, b""
    return p.returncode, p.stdout


def _split_nul(data):
    parts = data.split(b"\0")
    if parts and parts[-1] == b"":
        parts.pop()
    return parts


def _fs(b):
    return os.fsdecode(b)


def _bkey(s):
    return os.fsencode(s)


_SHELL_HELPERS = r'''
source "$1" || exit 2
rel=""
if r="$(rw_root_rel "$2" 2>/dev/null)"; then rel="$r"; fi
id=""
if [ "$3" = git ]; then id="$(rw_git_remote_identity "$2")"; fi
printf '%s\0%s\0' "$rel" "$id"
'''


def _shell_identity(env, root_abs, kind):
    """-> (root_rel or None, remote_identity or None) via the shell helpers."""
    common = os.path.join(rt.PLUGIN_DIR, "scripts", "common.sh")
    e = os.environ.copy()
    e["HOME"] = env.home
    try:
        p = subprocess.run(["bash", "-c", _SHELL_HELPERS, "mirror-rules", common, root_abs, kind],
                           stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, env=e)
    except OSError:
        return None, None
    parts = p.stdout.split(b"\0")
    if p.returncode != 0 or len(parts) < 2:
        return None, None
    rel = parts[0].decode("utf-8", "surrogateescape")
    ident = parts[1].decode("utf-8", "surrogateescape")
    return (rel or None), (ident or None)


def _toplevel(root_abs):
    rc, out = _git(root_abs, ["rev-parse", "--show-toplevel"])
    if rc != 0:
        return None
    top = out.decode("utf-8", "surrogateescape").strip("\n")
    return os.path.realpath(top) if top else None


def root_identity(env, root_abs):
    root_abs = os.path.realpath(root_abs)
    top = _toplevel(root_abs) if os.path.isdir(root_abs) else None
    kind = "git" if top is not None and top == root_abs else "plain"
    rel, ident = _shell_identity(env, root_abs, kind)
    return {"root_abs": root_abs, "root_rel": rel, "root_kind": kind,
            "remote_identity": ident, "git_toplevel": top}


# ---------------------------------------------------------------------------
# rules
# ---------------------------------------------------------------------------


def _section_matches(key, identity):
    if key == "*":
        return True
    if key.startswith("~/"):
        rel = identity.get("root_rel")
        path = key[2:].strip("/")
        return bool(rel) and bool(path) and (rel == path or rel.startswith(path + "/"))
    ident = identity.get("remote_identity")
    return ident is not None and key.lower() == ident


class Rules:
    def __init__(self, sections, rules, file_fingerprint, identity):
        self.sections = sections
        self.rules = rules
        self.file_fingerprint = file_fingerprint
        self.identity = identity
        canon = json.dumps({"sections": sections, "rules": rules}, sort_keys=True,
                           separators=(",", ":"), ensure_ascii=True)
        self.manifest_fingerprint = hashlib.sha256(canon.encode("ascii")).hexdigest()


def resolve_rules(env, root_abs):
    ident = root_identity(env, root_abs)
    data = _read_manifest(env)
    keys, rules = [], []
    for key, lines in parse_manifest(data.decode("utf-8", "replace")):
        if _section_matches(key, ident):
            keys.append(key)
            rules.extend(lines)
    return Rules(keys, rules, hashlib.sha256(data).hexdigest(), ident)


class Matcher:
    """Git's ignore engine over a scratch repository whose only ignore source
    is the merged rule list. One `git check-ignore --stdin` process answers
    every query of a scan."""

    def __init__(self, rules):
        self.rules = rules
        self.dir = None
        self.proc = None
        self.empty = not rules

    def __enter__(self):
        if self.empty:
            return self
        self.dir = tempfile.mkdtemp(prefix="rw-mirror-rules-")
        env = _git_env()
        env["GIT_CONFIG_GLOBAL"] = os.devnull
        env["GIT_CONFIG_NOSYSTEM"] = "1"
        self._env = env
        subprocess.run(["git", "init", "-q", "--template=", self.dir], env=env, check=True,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        info = os.path.join(self.dir, ".git", "info")
        os.makedirs(info, exist_ok=True)
        with open(os.path.join(info, "exclude"), "w", encoding="utf-8", errors="surrogateescape") as f:
            f.write("\n".join(self.rules) + "\n")
        self.proc = subprocess.Popen(
            ["git", "-C", self.dir, "-c", "core.excludesFile=" + os.devnull, "-c", "core.ignoreCase=false",
             "check-ignore", "--no-index", "--stdin", "-z", "-v", "-n"],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, env=env)
        return self

    def __exit__(self, *exc):
        if self.proc is not None:
            try:
                self.proc.stdin.close()
            except OSError:
                pass
            try:
                self.proc.terminate()
            except OSError:
                pass
            self.proc.wait()
            if self.proc.stdout:
                self.proc.stdout.close()
        if self.dir:
            shutil.rmtree(self.dir, ignore_errors=True)

    def _read_fields(self, count):
        fd = self.proc.stdout.fileno()
        buf = b""
        while buf.count(b"\0") < count:
            chunk = os.read(fd, 65536)
            if not chunk:
                raise RuntimeError("git check-ignore ended early")
            buf += chunk
        return buf.split(b"\0")

    def ask(self, items):
        """items: bytes paths relative to the root, a directory with a
        trailing `/`. -> list of bool, True when the path is excluded."""
        if self.empty or not items:
            return [False] * len(items)
        out = []
        i = 0
        n = len(items)
        while i < n:
            chunk, size = [], 0
            while i < n and (not chunk or size + len(items[i]) < _ASK_CHUNK_BYTES):
                chunk.append(items[i])
                size += len(items[i]) + 1
                i += 1
            self.proc.stdin.write(b"".join(p + b"\0" for p in chunk))
            self.proc.stdin.flush()
            fields = self._read_fields(4 * len(chunk))
            for k in range(len(chunk)):
                pattern = fields[4 * k + 2]
                out.append(bool(pattern) and not pattern.startswith(b"!"))
        return out


# ---------------------------------------------------------------------------
# scan
# ---------------------------------------------------------------------------


class Scan:
    def __init__(self, root_abs, rules):
        self.root_abs = root_abs
        self.rules = rules
        self.root_kind = rules.identity["root_kind"]
        self.tracked = []
        self.untracked = []
        self.included_ignored = []
        self.excluded_present = []
        self.symlinks = []
        self.lfs_pointer_files = []
        self.sizes = {}
        self.prefix = ""  # superproject-relative path of a submodule unit


def _skip_rels(env, root_abs):
    """Relative byte paths under the root that are never entered: the v2
    state dir and rw's own state dir (staging, backups, prior generations)."""
    cands = [env.state]
    rw_state = os.environ.get("TMUX_REMOTE_WORKSPACES_STATE_DIR") or os.path.join(
        os.environ.get("XDG_STATE_HOME") or os.path.join(env.home, ".local", "state"),
        "tmux-remote-workspaces")
    cands.append(rw_state)
    out = set()
    for c in cands:
        real = os.path.realpath(c)
        if real.startswith(root_abs.rstrip("/") + "/"):
            out.add(os.fsencode(real[len(root_abs.rstrip("/")) + 1:]))
    return out


def _under(rel, prefixes):
    for s in prefixes:
        if rel == s or rel.startswith(s + b"/"):
            return True
    return False


def _classify(path_b):
    try:
        st = os.lstat(path_b)
    except OSError:
        return None, 0
    if stat.S_ISLNK(st.st_mode):
        return "l", st.st_size
    if stat.S_ISREG(st.st_mode):
        return "f", st.st_size
    if stat.S_ISDIR(st.st_mode):
        return "d", 0
    return None, 0


def _is_lfs_pointer_file(path):
    try:
        st = os.lstat(path)
        if not stat.S_ISREG(st.st_mode) or st.st_size > _LFS_POINTER_MAX:
            return False
        with open(path, "rb") as f:
            data = f.read(_LFS_POINTER_MAX + 1)
    except OSError:
        return False
    return data.startswith(_LFS_MAGIC) and b"\noid sha256:" in data


class _Prefixed:
    """Matcher view for a submodule unit: every path is asked as the
    superproject-relative path `<prefix>/<path>`, so manifest rules address
    nested content from the superproject's root (D11)."""

    def __init__(self, matcher, prefix_b):
        self.matcher = matcher
        self.prefix_b = prefix_b + b"/"

    def ask(self, items):
        return self.matcher.ask([self.prefix_b + i for i in items])


def scan(env, root_abs, rules=None, prefix=None):
    """Scan a root. `prefix` (a superproject-relative path) marks the root as
    a submodule unit: rules are matched against `<prefix>/<path>` and
    `.excluded_present` is reported superproject-relative; every other list
    stays relative to `root_abs`."""
    root_abs = os.path.realpath(root_abs)
    if rules is None:
        rules = resolve_rules(env, root_abs)
    sc = Scan(root_abs, rules)
    sc.prefix = prefix or ""
    root_b = os.fsencode(root_abs)
    skip = _skip_rels(env, root_abs)
    included, excluded, symlinks = set(), set(), set()
    sizes = {}

    def record(rel_b, kind, size, ignored=True):
        """Note an included file or symlink; only the ignored channel feeds
        included_ignored (tracked and untracked paths are the git channel)."""
        rel = _fs(rel_b)
        if kind == "l":
            symlinks.add(rel)
        elif kind == "f":
            sizes[rel] = size
        else:
            return
        if ignored:
            included.add(rel)

    with Matcher(rules.rules) as m0:
        m = _Prefixed(m0, os.fsencode(prefix).rstrip(b"/")) if prefix else m0

        def walk(top):
            stack = [top]
            while stack:
                d = stack.pop()
                try:
                    it = list(os.scandir(root_b if d == b"" else root_b + b"/" + d))
                except OSError:
                    continue
                cand = []
                for e in sorted(it, key=lambda x: x.name):
                    if e.name == b".git":
                        continue
                    rel = e.name if d == b"" else d + b"/" + e.name
                    if rel in skip:
                        continue
                    try:
                        if e.is_symlink():
                            kind, size = "l", 0
                        elif e.is_dir(follow_symlinks=False):
                            kind, size = "d", 0
                        elif e.is_file(follow_symlinks=False):
                            kind, size = "f", e.stat(follow_symlinks=False).st_size
                        else:
                            continue
                    except OSError:
                        continue
                    cand.append((rel, kind, size))
                flags = m.ask([r + (b"/" if k == "d" else b"") for r, k, _ in cand])
                for (rel, kind, size), ex in zip(cand, flags):
                    if ex:
                        excluded.add(rel)
                    elif kind == "d":
                        stack.append(rel)
                    else:
                        record(rel, kind, size)

        if sc.root_kind == "plain":
            walk(b"")
        else:
            _scan_git(root_abs, root_b, sc, m, skip, excluded, record, walk)

    sc.included_ignored = sorted(included, key=_bkey)
    pre = (prefix.rstrip("/") + "/") if prefix else ""
    sc.excluded_present = sorted((pre + _fs(x) for x in excluded), key=_bkey)
    sc.symlinks = sorted(symlinks, key=_bkey)
    sc.sizes = sizes
    sc.tracked = sorted(set(sc.tracked), key=_bkey)
    sc.untracked = sorted(set(sc.untracked), key=_bkey)
    return sc


def _scan_git(root_abs, root_b, sc, m, skip, excluded, record, walk):
    # Git channel: tracked and untracked files are never excluded.
    rc, out = _git(root_abs, ["ls-files", "-z", "--cached"])
    tracked = {os.fsdecode(p) for p in _split_nul(out)} if rc == 0 else set()
    rc, out = _git(root_abs, ["ls-files", "-z", "--others", "--exclude-standard"])
    untracked_raw = _split_nul(out) if rc == 0 else []
    untracked = set()
    for p in untracked_raw:
        if p.endswith(b"/"):  # a nested repository: carry its working files
            for rel in _walk_plain(root_b, p[:-1]):
                untracked.add(os.fsdecode(rel))
        else:
            untracked.add(os.fsdecode(p))
    for rel in sorted(tracked | untracked, key=_bkey):
        if _under(os.fsencode(rel), skip):
            continue
        kind, size = _classify(root_b + b"/" + os.fsencode(rel))
        if kind is None or kind == "d":  # deleted, special, or a gitlink
            continue
        record(os.fsencode(rel), kind, size, ignored=False)
        (sc.tracked if rel in tracked else sc.untracked).append(rel)
    sc.lfs_pointer_files = _lfs_pointers(root_abs, sorted(sc.tracked, key=_bkey))
    # Ignored channel: git's own ignored set, filtered by the mirror rules.
    rc, out = _git(root_abs, ["ls-files", "-z", "--others", "--ignored", "--exclude-standard", "--directory"])
    entries = _split_nul(out) if rc == 0 else []
    entries = [e for e in entries if not _under(e.rstrip(b"/"), skip)]
    flags = m.ask(entries)
    cache = {}

    def top_excluded(rel):
        parts = rel.split(b"/")
        for k in range(1, len(parts)):
            pre = b"/".join(parts[:k])
            r = cache.get(pre)
            if r is None:
                r = cache[pre] = m.ask([pre + b"/"])[0]
            if r:
                return pre
        return rel

    for ent, ex in zip(entries, flags):
        if ent.endswith(b"/"):
            rel = ent[:-1]
            if ex:
                excluded.add(rel)
            else:
                walk(rel)
        elif ex:
            excluded.add(top_excluded(ent))
        else:
            kind, size = _classify(root_b + b"/" + ent)
            if kind in ("f", "l"):
                record(ent, kind, size)


def _walk_plain(root_b, rel_b):
    """Files and symlinks under a directory, no rules, never into `.git`."""
    stack = [rel_b]
    while stack:
        d = stack.pop()
        try:
            it = list(os.scandir(root_b + b"/" + d))
        except OSError:
            continue
        for e in it:
            if e.name == b".git":
                continue
            rel = d + b"/" + e.name
            try:
                if e.is_symlink() or e.is_file(follow_symlinks=False):
                    yield rel
                elif e.is_dir(follow_symlinks=False):
                    stack.append(rel)
            except OSError:
                continue


def _lfs_pointers(root_abs, tracked):
    if not tracked:
        return []
    data = b"".join(os.fsencode(p) + b"\0" for p in tracked)
    rc, out = _git(root_abs, ["check-attr", "-z", "--stdin", "filter"], input_bytes=data)
    if rc != 0:
        return []
    parts = _split_nul(out)
    found = []
    for i in range(0, len(parts) - 2, 3):
        if parts[i + 2] == b"lfs":
            rel = os.fsdecode(parts[i])
            if _is_lfs_pointer_file(os.path.join(root_abs, rel)):
                found.append(rel)
    return sorted(found, key=_bkey)


# ---------------------------------------------------------------------------
# size accounting and the first-generation cap (D10)
# ---------------------------------------------------------------------------


def size_account(sc, root_abs, extra=None):
    """`extra`: [(Scan, abs_path, superproject-relative prefix)] of submodule
    units, counted under their superproject-relative paths."""
    total = 0
    groups = {}
    for scan_, abs_, prefix in [(sc, root_abs, "")] + list(extra or []):
        sizes = getattr(scan_, "sizes", None)
        paths = list(scan_.tracked) + list(scan_.untracked) + list(scan_.included_ignored)
        seen = set()
        for p in paths:
            if p in seen:
                continue
            seen.add(p)
            if sizes is not None and p in sizes:
                n = sizes[p]
            elif sizes is not None and p in scan_.symlinks:
                continue
            else:
                kind, n = _classify(os.path.join(os.fsencode(abs_), os.fsencode(p)))
                if kind != "f":
                    continue
            total += n
            full = (prefix.rstrip("/") + "/" + p) if prefix else p
            key = "/".join(full.split("/")[:2])
            groups[key] = groups.get(key, 0) + n
    top = sorted(groups.items(), key=lambda kv: (-kv[1], _bkey(kv[0])))[:10]
    return {"bytes": total, "contributors": [{"path": k, "bytes": v} for k, v in top]}


def cap_check(env, root_abs, first_generation, allow_size, prescan=None, extra=None):
    if not first_generation or allow_size:
        return None
    sc = prescan if prescan is not None else scan(env, root_abs)
    acct = size_account(sc, root_abs, extra)
    cap = env.first_generation_cap_bytes
    if acct["bytes"] <= cap:
        return None
    return {
        "code": CAP_ERROR_CODE,
        "message": "first generation of %s is %d bytes, over the %d byte cap" % (
            os.path.realpath(root_abs), acct["bytes"], cap),
        "at": rt.iso(rt.now_ts()),
        "details": {"bytes": acct["bytes"], "cap": cap, "contributors": acct["contributors"]},
    }


# ---------------------------------------------------------------------------
# resume notice (D10)
# ---------------------------------------------------------------------------


def lfs_unsmudged(dest_root_abs, lfs_pointer_files):
    for rel in lfs_pointer_files or []:
        if _is_lfs_pointer_file(os.path.join(dest_root_abs, rel)):
            return True
    return False


def notice(excluded_present_on_source, dest_root_abs, lfs_unsmudged):  # noqa: A002
    absent = [e for e in excluded_present_on_source
              if not os.path.lexists(os.path.join(dest_root_abs, e))]
    names = sorted(set(absent), key=_bkey)
    if lfs_unsmudged:
        names.append(LFS_NOTICE)
    if not names:
        return None
    return NOTICE_PREFIX + ", ".join(names)


# ---------------------------------------------------------------------------
# eligibility and the take refusal (D12)
# ---------------------------------------------------------------------------


def _entry_covers(entry, rel):
    entry = entry.strip("/")
    return bool(entry) and (rel == entry or rel.startswith(entry + "/"))


def _home_rel(env, abs_path):
    home = os.path.realpath(env.home)
    p = os.path.realpath(abs_path)
    if p.startswith(home.rstrip("/") + "/"):
        return p[len(home.rstrip("/")) + 1:]
    return None


def eligibility(env, root_rel_or_abs):
    given = root_rel_or_abs
    if os.path.isabs(given):
        root_abs = os.path.realpath(given)
        rel = _home_rel(env, root_abs)
    else:
        rel = given[2:] if given.startswith("~/") else given
        rel = rel.strip("/") or None
        root_abs = os.path.join(os.path.realpath(env.home), rel) if rel else None
    hit = None
    for entry in env.never_mirror:
        if rel and _entry_covers(entry, rel):
            hit = entry
            break
    if hit is None and root_abs and os.path.isdir(root_abs):
        rc, out = _git(root_abs, ["rev-parse", "--git-common-dir"])
        common = out.decode("utf-8", "surrogateescape").strip("\n") if rc == 0 else ""
        if common:
            if not os.path.isabs(common):
                common = os.path.join(root_abs, common)
            crel = _home_rel(env, common)
            if crel:
                for entry in env.never_mirror:
                    if _entry_covers(entry, crel):
                        hit = entry
                        break
    status_only = hit is not None
    return {"root": rel if rel else given, "eligible": not status_only,
            "status_only": status_only, "reason": "never_mirror" if status_only else None,
            "never_mirror_entry": hit}


def take_refusal(env, thread):
    root = thread.get("root") if isinstance(thread, dict) else None
    if not isinstance(root, str) or not root:
        return None
    e = eligibility(env, root)
    if e["status_only"]:
        return (rt.EX_MODE, "root %s is status-only: it sits under never_mirror entry %s" % (
            e["root"], e["never_mirror_entry"]))
    return None


# ---------------------------------------------------------------------------
# CLI
# ---------------------------------------------------------------------------


def _parse_root_args(args, name):
    root, as_json = None, False
    for a in args:
        if a == "--json":
            as_json = True
        elif a.startswith("-") or root is not None:
            return None, False
        else:
            root = a
    if root is None:
        return None, False
    return root, as_json


def _emit(obj, as_json):
    import sys
    if as_json:
        sys.stdout.write(rt.jdump(obj) + "\n")
    else:
        sys.stdout.write(json.dumps(obj, indent=2, ensure_ascii=True) + "\n")


def cmd_mirror_rules(env, args):
    root, as_json = _parse_root_args(args, "mirror-rules")
    if root is None:
        return rt.usage_error("mirror-rules <root> [--json]")
    root_abs = os.path.realpath(os.path.expanduser(root))
    if not os.path.isdir(root_abs):
        rt.err("not a directory: %s" % root)
        return rt.EX_FAIL
    rules = resolve_rules(env, root_abs)
    sc = scan(env, root_abs, rules)
    ident = rules.identity
    _emit({
        "root": root_abs, "root_rel": ident["root_rel"], "root_kind": ident["root_kind"],
        "remote_identity": ident["remote_identity"], "sections": rules.sections,
        "rules": rules.rules, "manifest_fingerprint": rules.manifest_fingerprint,
        "file_fingerprint": rules.file_fingerprint, "matched": sc.excluded_present,
        "included_ignored_count": len(sc.included_ignored),
    }, as_json)
    return 0


def cmd_eligibility(env, args):
    root, as_json = _parse_root_args(args, "eligibility")
    if root is None:
        return rt.usage_error("eligibility <root> [--json]")
    _emit(eligibility(env, root), as_json)
    return 0


def cmd_mirror_now(env, args):
    if len(args) != 2 or "--allow-size" not in args:
        return rt.usage_error("mirror-now <thread_id> --allow-size")
    tid = rt.norm_uuid([a for a in args if a != "--allow-size"][0])
    if tid is None:
        return rt.usage_error("mirror-now <thread_id> --allow-size")
    if not env.is_authority():
        return rt.relay_remote(env, ["mirror-now"] + list(args))
    import sys
    st = rt.Store(env)
    with st.lock():
        t = st.load_thread(tid)
        if t is None:
            rt.err("unknown thread %s" % tid)
            return rt.EX_UNKNOWN_THREAD
        rid = t.get("root_id")
        if not rid:
            rt.err("thread %s has no root" % tid)
            return rt.EX_FAIL
        ms = rt.mirror_store
        idx = ms.load_index(env, "root", rid)
        idx["mirror_allow_size"] = True
        ms.save_index(env, "root", rid, idx)
        e = t.get("error")
        if isinstance(e, dict) and e.get("code") == CAP_ERROR_CODE:
            t["error"] = None
            st.save_thread(t)
        ms._bump(st)
    sys.stdout.write("allowed %s\n" % tid)
    return 0
