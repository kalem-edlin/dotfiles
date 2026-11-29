#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
# Thread mirroring P2, W2: mirror-ignore rule composition on both fake hosts
# (P2-P09), tracked/untracked immunity, exclusion bookkeeping and the exact
# resume notice (P2-P10 predicates). Git's own ignore engine decides every
# match; the driver is tests/mirror_rules_driver.py.

set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
rw_test_sandbox
# shellcheck source=threads_lib.sh
source "$RW_TEST_DIR/threads_lib.sh"
# shellcheck source=threads_p2_lib.sh
source "$RW_TEST_DIR/threads_p2_lib.sh"
threads_install_wrapper
threads_shadow

DRIVER="$RW_TEST_DIR/mirror_rules_driver.py"
ldrv() { /usr/bin/python3 "$DRIVER" "$@"; }
adrv() {
  (export HOME="$FAKE_WORKER_HOME" RW_THREADS_HOST=fakeworker
    unset XDG_STATE_HOME THREAD_MIRROR_STATE_DIR
    /usr/bin/python3 "$DRIVER" "$@")
}
v2_dirs() { find "$SANDBOX" -type d -name thread-mirror-v2 2>/dev/null | wc -l | tr -d ' '; }
scratch_count() { find "${TMPDIR:-/tmp}" -maxdepth 1 -name 'rw-mirror-rules-*' 2>/dev/null | wc -l | tr -d ' '; }

export RW_THREADS_MIRROR_IGNORE="$SANDBOX/mirror-ignore"
cat >"$RW_THREADS_MIRROR_IGNORE" <<'EOF'
# test manifest: comments and blank lines are dropped

[*]
node_modules
build
*.log
!keep.log

[github.com/acme/proj]
*.tmp
!important.tmp
dist/
deep/nested/skip.cfg
*.draft
[~/Developer/plain]
cache
[~/Developer/proj]
secret/
!x.tmp
EOF

# mk_proj <home> <origin-url> -- the same repository content on either host.
mk_proj() {
  local url="$2" r="$1/Developer/proj"
  mkdir -p "$r"
  git init -q -b main "$r"
  git -C "$r" remote add origin "$url"
  printf 'node_modules\nbuild\n*.log\n*.tmp\ndist\nsecret\n.env\n*.cfg\nenvs\next-link\n' >"$r/.gitignore"
  mkdir -p "$r/src" "$r/build"
  echo 'int main;' >"$r/src/main.c"
  echo tracked-in-build >"$r/build/tracked.txt"
  echo draft >"$r/t.draft"
  git -C "$r" add .gitignore src t.draft
  git -C "$r" add -f build/tracked.txt
  git -C "$r" commit -qm init
  echo draft >"$r/a.draft" # untracked, not git-ignored, matches a mirror rule
  echo notes >"$r/notes.md"
  mkdir -p "$r/node_modules/pkg" "$r/apps/web/node_modules" "$r/dist" "$r/secret" \
    "$r/deep/nested" "$r/deep/other" "$r/envs"
  echo m >"$r/node_modules/pkg/index.js"
  echo x >"$r/apps/web/node_modules/x.js"
  echo out >"$r/build/out.bin"
  echo l >"$r/debug.log"
  echo l >"$r/keep.log"
  echo t >"$r/x.tmp"
  echo t >"$r/important.tmp"
  echo b >"$r/dist/bundle.js"
  echo k >"$r/secret/key"
  echo SECRET=1 >"$r/.env"
  echo c >"$r/deep/nested/keep.cfg"
  echo c >"$r/deep/nested/skip.cfg"
  echo c >"$r/deep/other/skip.cfg"
  echo c >"$r/my secret.cfg"
  echo c >"$r/nl"$'\n'"name.cfg"
  echo c >"$r/"$'\xc3\xbcn\xc3\xaf'".cfg"
  echo a >"$r/envs/a.txt"
  ln -s /etc "$r/envs/link"
  ln -s /etc "$r/ext-link"
}

mk_proj "$HOME" "git@github.com:Acme/Proj.git"
mk_proj "$FAKE_WORKER_HOME" "https://github.com/acme/proj.git"
LR="$HOME/Developer/proj"
AR="$FAKE_WORKER_HOME/Developer/proj"

# --- parser ------------------------------------------------------------------
printf '# c\n[*]\n  \nfoo   \nbar\\ \n#not\n[~/x]\nbaz\r\n\n' >"$SANDBOX/m-parse"
eq "parse: sections, comments, trailing spaces trimmed (escaped space kept), CRLF" \
  "$(ldrv parse "$SANDBOX/m-parse")" '[["*",["foo","bar\\ "]],["~/x",["baz"]]]'

# --- P2-P09: one merged rule list on both hosts -------------------------------
before_v2="$(v2_dirs)"
before_scratch="$(scratch_count)"
lj="$(laptop_rw mirror-rules "$LR" --json)"
aj="$(auth_rw mirror-rules "$AR" --json)"
eq "laptop: sections in file order" "$(jq -c .sections <<<"$lj")" '["*","github.com/acme/proj","~/Developer/proj"]'
eq "laptop: merged rules in file order" "$(jq -c .rules <<<"$lj")" \
  '["node_modules","build","*.log","!keep.log","*.tmp","!important.tmp","dist/","deep/nested/skip.cfg","*.draft","secret/","!x.tmp"]'
eq "laptop: root_kind git, identity, root_rel" "$(jq -c '[.root_kind,.remote_identity,.root_rel]' <<<"$lj")" '["git","github.com/acme/proj","Developer/proj"]'
eq "authority: same sections" "$(jq -c .sections <<<"$aj")" "$(jq -c .sections <<<"$lj")"
eq "authority: same rules" "$(jq -c .rules <<<"$aj")" "$(jq -c .rules <<<"$lj")"
eq "both hosts: same manifest_fingerprint" "$(jq -r .manifest_fingerprint <<<"$aj")" "$(jq -r .manifest_fingerprint <<<"$lj")"
eq "both hosts: same file_fingerprint" "$(jq -r .file_fingerprint <<<"$aj")" "$(jq -r .file_fingerprint <<<"$lj")"
eq "file_fingerprint is the sha256 of the manifest bytes" "$(jq -r .file_fingerprint <<<"$lj")" \
  "$(shasum -a 256 <"$RW_THREADS_MIRROR_IGNORE" | awk '{print $1}')"
canon="$(jq -S -c '{sections: .sections, rules: .rules}' <<<"$lj")"
eq "manifest_fingerprint is sha256 of the canonical sections+rules JSON" "$(jq -r .manifest_fingerprint <<<"$lj")" \
  "$(printf '%s' "$canon" | shasum -a 256 | awk '{print $1}')"
eq "mirror-rules created no v2 state" "$(v2_dirs)" "$before_v2"
eq "mirror-rules left no scratch repository behind" "$(scratch_count)" "$before_scratch"

# --- rule matching: negation, nested paths, spaces/newline/non-ASCII, symlinks --
sj="$(ldrv scan "$LR")"
eq "excluded_present: top-most excluded entries only, exact" "$(jq -c .excluded_present <<<"$sj")" \
  '["apps/web/node_modules","build","debug.log","deep/nested/skip.cfg","dist","node_modules","secret"]'
eq "included_ignored: negation, nested, odd names, symlinks recorded" "$(jq -c .included_ignored <<<"$sj")" \
  '[".env","deep/nested/keep.cfg","deep/other/skip.cfg","envs/a.txt","envs/link","ext-link","important.tmp","keep.log","my secret.cfg","nl\nname.cfg","x.tmp","ünï.cfg"]'
eq "symlinks: recorded, not followed (nothing walked out of the root)" "$(jq -c .symlinks <<<"$sj")" '["envs/link","ext-link"]'
check "no path under a symlink was walked" bash -c '! jq -e ".included_ignored[]|select(startswith(\"ext-link/\") or startswith(\"envs/link/\"))" <<<"$1" >/dev/null' _ "$sj"
eq "tracked files stay in the git channel even when a rule matches (build/, *.draft)" "$(jq -c .tracked <<<"$sj")" \
  '[".gitignore","build/tracked.txt","src/main.c","t.draft"]'
eq "untracked files stay in the git channel even when a rule matches" "$(jq -c .untracked <<<"$sj")" '["a.draft","notes.md"]'
check "tracked/untracked matches are not in excluded_present" bash -c \
  '! jq -e ".excluded_present[]|select(.==\"t.draft\" or .==\"a.draft\" or .==\"build/tracked.txt\")" <<<"$1" >/dev/null' _ "$sj"
eq "mirror-rules JSON: matched is excluded_present" "$(jq -c .matched <<<"$lj")" "$(jq -c .excluded_present <<<"$sj")"
eq "mirror-rules JSON: included_ignored_count" "$(jq -r .included_ignored_count <<<"$lj")" "12"
asj="$(adrv scan "$AR")"
eq "authority scan: same excluded entries" "$(jq -c .excluded_present <<<"$asj")" "$(jq -c .excluded_present <<<"$sj")"
eq "authority scan: same included ignored set" "$(jq -c .included_ignored <<<"$asj")" "$(jq -c .included_ignored <<<"$sj")"

# --- file order decides: the same rules in another order ---------------------
cat >"$SANDBOX/mirror-ignore-2" <<'EOF'
[~/Developer/proj]
!x.tmp
[github.com/acme/proj]
*.tmp
[*]
node_modules
EOF
j2="$(RW_THREADS_MIRROR_IGNORE="$SANDBOX/mirror-ignore-2" laptop_rw mirror-rules "$LR" --json)"
eq "reordered manifest: sections follow the file" "$(jq -c .sections <<<"$j2")" '["~/Developer/proj","github.com/acme/proj","*"]'
eq "reordered manifest: another fingerprint" "$([ "$(jq -r .manifest_fingerprint <<<"$j2")" != "$(jq -r .manifest_fingerprint <<<"$lj")" ] && echo yes)" yes
check "reordered manifest: last match wins (x.tmp excluded again)" bash -c \
  'jq -e ".matched|index(\"x.tmp\")" <<<"$1" >/dev/null' _ "$j2"

# --- linked worktree elsewhere in the home inherits the repo section ----------
mkdir -p "$HOME/Work"
git -C "$LR" worktree add -q "$HOME/Work/wt-feat" -b feat
find "$HOME/Work/wt-feat" -not -path '*/.git' -not -path '*/.git/*' | sort >"$SANDBOX/wt-before"
wj="$(laptop_rw mirror-rules "$HOME/Work/wt-feat" --json)"
eq "worktree: inherits the repo section, not the home-relative one" "$(jq -c .sections <<<"$wj")" '["*","github.com/acme/proj"]'
eq "worktree: root_rel and kind" "$(jq -c '[.root_rel,.root_kind]' <<<"$wj")" '["Work/wt-feat","git"]'
eq "worktree: rules are the repo sections' rules" "$(jq -c .rules <<<"$wj")" \
  '["node_modules","build","*.log","!keep.log","*.tmp","!important.tmp","dist/","deep/nested/skip.cfg","*.draft"]'
find "$HOME/Work/wt-feat" -not -path '*/.git' -not -path '*/.git/*' | sort >"$SANDBOX/wt-after"
check "worktree: nothing was written into it" cmp -s "$SANDBOX/wt-before" "$SANDBOX/wt-after"
eq "worktree: git status clean" "$(git -C "$HOME/Work/wt-feat" status --porcelain)" ""
eq "worktree: no mirror-ignore file anywhere in it" "$(find "$HOME/Work/wt-feat" -name 'mirror-ignore*' | wc -l | tr -d ' ')" "0"

# --- no origin: only the home-relative key can match ---------------------------
mkdir -p "$HOME/Developer/noorigin" "$HOME/Developer/other"
for d in noorigin other; do
  git init -q -b main "$HOME/Developer/$d"
  echo x >"$HOME/Developer/$d/f.txt"
  git -C "$HOME/Developer/$d" add f.txt
  git -C "$HOME/Developer/$d" commit -qm i
done
printf '[*]\nnode_modules\n[~/Developer/noorigin]\ncache\n[github.com/acme/proj]\nnever-for-noorigin\n' >"$SANDBOX/mirror-ignore-3"
printf 'cache\nnode_modules\n' >"$HOME/Developer/noorigin/.gitignore"
mkdir -p "$HOME/Developer/noorigin/cache" "$HOME/Developer/noorigin/node_modules"
echo c >"$HOME/Developer/noorigin/cache/c"
echo n >"$HOME/Developer/noorigin/node_modules/n"
export RW_THREADS_MIRROR_IGNORE="$SANDBOX/mirror-ignore-3"
nj="$(laptop_rw mirror-rules "$HOME/Developer/noorigin" --json)"
eq "no origin: remote_identity null, matches by ~/path only" "$(jq -c '[.remote_identity,.sections]' <<<"$nj")" '[null,["*","~/Developer/noorigin"]]'
eq "no origin: both entries excluded" "$(jq -c .matched <<<"$nj")" '["cache","node_modules"]'
oj="$(laptop_rw mirror-rules "$HOME/Developer/other" --json)"
eq "no origin, no path section: only [*]" "$(jq -c .sections <<<"$oj")" '["*"]'

# --- plain (non-git) root -------------------------------------------------------
P="$HOME/Developer/plain"
mkdir -p "$P/cache" "$P/node_modules" "$P/sub/dir" "$P/sub/node_modules"
echo k >"$P/keep.txt"
echo c >"$P/cache/x"
echo n >"$P/node_modules/a"
echo f >"$P/sub/dir/f.txt"
echo b >"$P/sub/node_modules/b"
echo q >"$P/p"$'\n'"q.txt"
ln -s /etc "$P/link"
printf '[*]\nnode_modules\n[~/Developer/plain]\ncache\n' >"$SANDBOX/mirror-ignore-4"
export RW_THREADS_MIRROR_IGNORE="$SANDBOX/mirror-ignore-4"
pj="$(laptop_rw mirror-rules "$P" --json)"
eq "plain: kind and sections" "$(jq -c '[.root_kind,.remote_identity,.sections]' <<<"$pj")" '["plain",null,["*","~/Developer/plain"]]'
eq "plain: matched entries (pruned directories)" "$(jq -c .matched <<<"$pj")" '["cache","node_modules","sub/node_modules"]'
psj="$(ldrv scan "$P")"
eq "plain: every other file is carried, symlink recorded" "$(jq -c .included_ignored <<<"$psj")" '["keep.txt","link","p\nq.txt","sub/dir/f.txt"]'
eq "plain: symlink list" "$(jq -c .symlinks <<<"$psj")" '["link"]'
eq "plain: no git channel" "$(jq -c '[.tracked,.untracked,.root_kind]' <<<"$psj")" '[[],[],"plain"]'
export RW_THREADS_MIRROR_IGNORE="$SANDBOX/mirror-ignore"

# a plain root inside a repository is walked as a plain root and never enters .git
mkdir -p "$LR/sub-plain"
echo z >"$LR/sub-plain/z.txt"
spj="$(ldrv scan "$LR/sub-plain")"
eq "subdirectory of a repository is a plain root" "$(jq -c '[.root_kind,.included_ignored]' <<<"$spj")" '["plain",["z.txt"]]'
rm -rf "$LR/sub-plain"

# --- P2-P10: nested repositories, the v2 state dir and .git are never entered ----
mkdir -p "$P/vendor/clone/.git" "$P/.local/state/thread-mirror-v2/mirrors/generations/g1"
echo h >"$P/vendor/clone/.git/HEAD"
echo w >"$P/vendor/clone/w.txt"
echo s >"$P/.local/state/thread-mirror-v2/mirrors/generations/g1/payload"
env_scan="$(THREAD_MIRROR_STATE_DIR="$P/.local/state/thread-mirror-v2" ldrv scan "$P")"
eq "a nested .git and the v2 state dir are never carried" "$(jq -c .included_ignored <<<"$env_scan")" \
  '["keep.txt","link","p\nq.txt","sub/dir/f.txt","vendor/clone/w.txt"]'
eq "code-rule exclusions (.git, v2 state) are not reported as excluded" "$(jq -c .excluded_present <<<"$env_scan")" '["cache","node_modules","sub/node_modules"]'

# --- LFS pointers (hand-built; git-lfs need not be installed) --------------------
L="$HOME/Developer/lfsrepo"
mkdir -p "$L"
git init -q -b main "$L"
printf '*.bin filter=lfs diff=lfs merge=lfs -text\n' >"$L/.gitattributes"
POINTER=$'version https://git-lfs.github.com/spec/v1\noid sha256:4d7a214614ab2935c943f9e0ff69d22eadbb8f32b1258daaa5e2ca24d17e2393\nsize 12345\n'
printf '%s' "$POINTER" >"$L/big.bin"
printf 'real smudged bytes\n' >"$L/real.bin"
printf '%s' "$POINTER" >"$L/not-lfs.txt"
echo t >"$L/t.txt"
git -C "$L" add .
git -C "$L" commit -qm lfs
mkdir -p "$L/.git/lfs/objects/4d/7a"
head -c 3000 /dev/zero >"$L/.git/lfs/objects/4d/7a/4d7a21"
lj2="$(ldrv scan "$L")"
eq "lfs: only filter=lfs files whose content is a pointer" "$(jq -c .lfs_pointer_files <<<"$lj2")" '["big.bin"]'
eq "lfs: pointer files stay tracked" "$(jq -c .tracked <<<"$lj2")" '[".gitattributes","big.bin","not-lfs.txt","real.bin","t.txt"]'

# --- P2-P10: the notice line ----------------------------------------------------
D="$SANDBOX/dest"
rm -rf "$D"
mkdir -p "$D/node_modules" "$D/apps/web/node_modules" "$D/build"
eq "notice: nothing absent gives no line" "$(ldrv notice "$D" 0 node_modules build apps/web/node_modules)" ""
eq "notice: excluded paths present on the destination are not reported" \
  "$(ldrv notice "$D" 0 node_modules build apps/web/node_modules | wc -c | tr -d ' ')" "0"
rm -rf "$D/build"
eq "notice: some absent, only those are listed" "$(ldrv notice "$D" 0 node_modules build apps/web/node_modules)" \
  "rw: excluded by mirror-ignore and absent here: build"
rm -rf "$D/apps"
eq "notice: stable bytewise order, one line" "$(ldrv notice "$D" 0 node_modules build apps/web/node_modules)" \
  "rw: excluded by mirror-ignore and absent here: apps/web/node_modules, build"
eq "notice: uppercase sorts before underscore before lowercase (bytewise)" \
  "$(ldrv notice "$D" 0 alpha _x Zed)" "rw: excluded by mirror-ignore and absent here: Zed, _x, alpha"
eq "notice: git lfs objects comes last" "$(ldrv notice "$D" 1 zzz build)" \
  "rw: excluded by mirror-ignore and absent here: build, zzz, git lfs objects"
eq "notice: only the lfs entry when nothing else is absent" "$(ldrv notice "$D" 1 node_modules)" \
  "rw: excluded by mirror-ignore and absent here: git lfs objects"
ln -s /nonexistent "$D/dangling"
eq "notice: a dangling symlink at the destination counts as present" "$(ldrv notice "$D" 0 dangling)" ""
eq "notice: exactly one line" "$(ldrv notice "$D" 1 a b c | wc -l | tr -d ' ')" "1"

mkdir -p "$SANDBOX/dest-lfs"
printf '%s' "$POINTER" >"$SANDBOX/dest-lfs/big.bin"
eq "lfs_unsmudged: pointer text still at the destination" "$(ldrv lfs-unsmudged "$SANDBOX/dest-lfs" big.bin)" "true"
printf 'real smudged bytes\n' >"$SANDBOX/dest-lfs/big.bin"
eq "lfs_unsmudged: smudged content is not reported" "$(ldrv lfs-unsmudged "$SANDBOX/dest-lfs" big.bin)" "false"
eq "lfs_unsmudged: a missing file is not a pointer" "$(ldrv lfs-unsmudged "$SANDBOX/dest-lfs" nope.bin)" "false"
eq "lfs_unsmudged: no pointer files" "$(ldrv lfs-unsmudged "$SANDBOX/dest-lfs")" "false"
printf '%s' "$POINTER" >"$SANDBOX/dest-lfs/big.bin"
eq "notice: lfs flag derived from the destination" \
  "$(DRV_LFS_FILES="big.bin" ldrv notice "$SANDBOX/dest-lfs" auto)" \
  "rw: excluded by mirror-ignore and absent here: git lfs objects"
printf 'real\n' >"$SANDBOX/dest-lfs/big.bin"
eq "notice: smudged destination reports nothing" "$(DRV_LFS_FILES="big.bin" ldrv notice "$SANDBOX/dest-lfs" auto)" ""

# --- off/control: the new commands are gated like every other command -----------
threads_config '"mode": "off"'
out="$(laptop_rw mirror-rules "$LR" 2>&1)"
rc=$?
eq "off: mirror-rules exits 7" "$rc" "7"
eq "off: mirror-rules message" "$out" "rw threads: thread mirroring is off (thread_mirroring.mode)"
threads_shadow

finish
