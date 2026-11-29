#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
# shellcheck disable=SC2016,SC2030,SC2031,SC2119 # check bash -c bodies are single-quoted on purpose; HOME is a sandbox
# Thread mirroring P2, W4: nested submodule source generations.
#   P2-P12  A superproject with an initialized submodule that holds an
#           initialized nested submodule, every level dirty (a commit not yet
#           pushed, staged and unstaged edits, untracked and included-ignored
#           files, an excluded directory matching a superproject-relative
#           manifest rule) plus one uninitialized submodule, is snapshotted on
#           the laptop, promoted on the authority and reconstructed into
#           sandbox destinations that have no `.git/modules`: the missing
#           module arrives as a full bundle, every repository matches its
#           source (status, diffs, HEAD, refs, untracked and ignored content),
#           the gitlinks match, `git submodule status --recursive` shows the
#           initialized checkouts without `-` and the uninitialized one with
#           it, the excluded nested paths are absent and named in the notice,
#           a later commit in the submodule travels as an incremental bundle,
#           an authority-owned superproject is pulled by the laptop, a
#           tampered payload (gitlink, HEAD, fingerprint) is refused, and no
#           `git submodule` / clone / pull / lfs command and no network fetch
#           ever ran.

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
p2_install_fakes

SDRV="$RW_TEST_DIR/submodules_driver.py"
LDRV="$RW_TEST_DIR/source_driver.py"
sdrv() { /usr/bin/python3 "$SDRV" "$@"; }
ldrv() { /usr/bin/python3 "$LDRV" "$@"; }
asdrv() {
  (export HOME="$FAKE_WORKER_HOME" RW_THREADS_HOST=fakeworker
    unset XDG_STATE_HOME THREAD_MIRROR_STATE_DIR
    /usr/bin/python3 "$SDRV" "$@")
}
EXCL=(out dist build)

# Manifest rules are addressed with superproject-relative paths.
export RW_THREADS_MIRROR_IGNORE="$SANDBOX/mirror-ignore"
cat >"$RW_THREADS_MIRROR_IGNORE" <<'EOF'
[*]
build
lib/FairPlayed/FairPlayed/out
lib/FairPlayed/vendor/nested/dist
EOF

UP="$SANDBOX/upstream"
mkdir -p "$UP"
gitp() { git -c protocol.file.allow=always "$@"; }
commit_all() { git -C "$1" add -A && git -C "$1" commit -qm "$2"; }

# --- upstream repositories (local paths; nothing is ever fetched) ------------
W="$SANDBOX/work"
mkdir -p "$W"
git init -q -b main "$W/nested"
printf 'out\ndist\n.cache\n' >"$W/nested/.gitignore"
echo n1 >"$W/nested/n.txt"
echo m1 >"$W/nested/m.txt"
commit_all "$W/nested" "nested initial"
git clone -q --bare "$W/nested" "$UP/nested.git"

git init -q -b main "$W/sublib"
printf 'FairPlayed/out\n.env.local\n.cache\n' >"$W/sublib/.gitignore"
echo s1 >"$W/sublib/s.txt"
printf '#!/bin/sh\necho lib\n' >"$W/sublib/lib.sh"
chmod +x "$W/sublib/lib.sh"
mkdir "$W/sublib/FairPlayed"
echo code >"$W/sublib/FairPlayed/code.txt"
commit_all "$W/sublib" "sublib initial"
gitp -C "$W/sublib" submodule -q add --name nestedmod "$UP/nested.git" vendor/nested
commit_all "$W/sublib" "sublib adds nested"
git clone -q --bare "$W/sublib" "$UP/sublib.git"

git init -q -b main "$W/unini"
echo u >"$W/unini/u.txt"
commit_all "$W/unini" "unini initial"
git clone -q --bare "$W/unini" "$UP/unini.git"

# mk_super <dir> <origin-url> -- a superproject with the initialized
# lib/FairPlayed (and its nested vendor/nested) and the deinitialized lib/rea.
mk_super() {
  local r="$1" url="$2"
  mkdir -p "$r"
  git init -q -b main "$r"
  git -C "$r" remote add origin "$url"
  printf 'build\n.env\n' >"$r/.gitignore"
  echo readme >"$r/README.md"
  echo top >"$r/top.txt"
  gitp -C "$r" submodule -q add "$UP/sublib.git" lib/FairPlayed
  gitp -C "$r" submodule -q add "$UP/unini.git" lib/rea
  gitp -C "$r" submodule -q update --init --recursive lib/FairPlayed
  commit_all "$r" "super initial"
  git -C "$r" submodule -q deinit -f lib/rea
}

# dirty_super <dir> -- every level dirty.
dirty_super() {
  local r="$1" s="$1/lib/FairPlayed" n="$1/lib/FairPlayed/vendor/nested"
  # nested: unpushed commit, staged, unstaged, untracked, included ignored, excluded
  echo n2 >>"$n/n.txt"
  git -C "$n" commit -qam "nested local commit (not pushed)"
  echo staged-m >>"$n/m.txt"
  git -C "$n" add m.txt
  echo unstaged-n >>"$n/n.txt"
  echo untracked-n >"$n/untracked-n.txt"
  mkdir "$n/.cache" "$n/dist"
  echo nested-cache >"$n/.cache/state"
  echo EXCLUDED_TOKEN_NESTED >"$n/dist/x.js"
  # submodule
  echo s2 >>"$s/s.txt"
  git -C "$s" commit -qam "sub local commit (not pushed)"
  git -C "$s" add vendor/nested
  echo staged-s >>"$s/FairPlayed/code.txt"
  git -C "$s" add FairPlayed/code.txt
  echo unstaged-s >>"$s/s.txt"
  chmod -x "$s/lib.sh"
  echo untracked-s >"$s/untracked-s.txt"
  echo ENV=1 >"$s/.env.local"
  mkdir -p "$s/FairPlayed/out" "$s/.cache"
  echo sub-cache >"$s/.cache/state"
  head -c 65536 /dev/urandom >"$s/FairPlayed/out/big.bin"
  echo EXCLUDED_TOKEN_SUB >"$s/FairPlayed/out/note.txt"
  # superproject
  git -C "$r" add lib/FairPlayed
  echo staged-top >>"$r/top.txt"
  git -C "$r" add top.txt
  echo unstaged-readme >>"$r/README.md"
  echo untracked-top >"$r/notes.txt"
  echo TOPENV=1 >"$r/.env"
  mkdir "$r/build"
  echo EXCLUDED_TOKEN_TOP >"$r/build/o"
}

bind_thread() { # <host> <session> <root-rel> -> thread id
  local res
  res="$(ingest_auth "$(evt_json bind "$1" claude "$2" "" "" "{\"root\":\"$3\"}")")"
  jq -r .thread_id <<<"$res"
}
root_id_of() { jq -r .root_id "$A_DIR/threads/$1.json"; }
cur_gid() { jq -r .generation_id "$1/mirrors/roots/$2/current.json"; }
gen_dir() { printf '%s/mirrors/roots/%s/generations/%s' "$1" "$2" "$3"; }
UB() { printf '%s/submodules/%s/.git' "$1" "$2"; } # <gen-dir> <unit path>

# same_repo <label> <src> <dest> -- one repository (superproject or unit)
# equals its source in git state.
same_repo() {
  local label="$1" src="$2" dest="$3" quick="${4:-}"
  eq "$label: git status --porcelain=v2" "$(git -C "$dest" status --porcelain=v2)" "$(git -C "$src" status --porcelain=v2)"
  eq "$label: HEAD" "$(git -C "$dest" rev-parse HEAD)" "$(git -C "$src" rev-parse HEAD)"
  [ -z "$quick" ] || return 0
  eq "$label: staged diff" "$(git -C "$dest" diff --cached --binary --ignore-submodules=all | shasum)" "$(git -C "$src" diff --cached --binary --ignore-submodules=all | shasum)"
  eq "$label: unstaged diff" "$(git -C "$dest" diff --binary --ignore-submodules=all | shasum)" "$(git -C "$src" diff --binary --ignore-submodules=all | shasum)"
  eq "$label: log of every ref" "$(git -C "$dest" log --all --format='%H %s')" "$(git -C "$src" log --all --format='%H %s')"
  eq "$label: remotes" "$(git -C "$dest" remote -v)" "$(git -C "$src" remote -v)"
  eq "$label: index entries (gitlinks included)" "$(git -C "$dest" ls-files -s | shasum)" "$(git -C "$src" ls-files -s | shasum)"
  eq "$label: untracked files" "$(git -C "$dest" ls-files --others --exclude-standard)" "$(git -C "$src" ls-files --others --exclude-standard)"
  eq "$label: branch and upstream" "$(git -C "$dest" for-each-ref --format='%(refname) %(objectname)')" "$(git -C "$src" for-each-ref --format='%(refname) %(objectname)')"
}

# same_as_source <label> <src> <dest> [quick] -- the whole reconstruction
# (quick: files, status, HEAD and the gitlinks only).
same_as_source() {
  local label="$1" src="$2" dest="$3" quick="${4:-}" sub
  eq "$label: every file, exec bit and symlink (submodules, untracked and ignored included)" \
    "$(ldrv tree-lines "$dest" "${EXCL[@]}")" "$(ldrv tree-lines "$src" "${EXCL[@]}")"
  same_repo "$label: superproject" "$src" "$dest" "$quick"
  for sub in lib/FairPlayed lib/FairPlayed/vendor/nested; do
    same_repo "$label: $sub" "$src/$sub" "$dest/$sub" "$quick"
  done
  eq "$label: git submodule status --recursive" "$(git -C "$dest" submodule status --recursive)" "$(git -C "$src" submodule status --recursive)"
}

# bundle_is_full / bundle_is_incremental <src repo> <bundle>
bundle_is_full() {
  rm -rf "$SANDBOX/empty-repo"
  git init -q "$SANDBOX/empty-repo"
  git -C "$SANDBOX/empty-repo" bundle verify "$1" >/dev/null 2>&1
}
bundle_is_incremental() {
  git -C "$1" bundle verify "$2" >/dev/null 2>&1 || return 1
  ! bundle_is_full "$2"
}

# ============================================================================
# P2-P12: a laptop-controlled superproject with nested dirty submodules
# ============================================================================
LSRC="$HOME/Developer/super"
mk_super "$LSRC" https://github.com/acme/super.git
eq "fixture: the source shows two initialized checkouts and one deinitialized" \
  "$(git -C "$LSRC" submodule status --recursive | cut -c1)" "$(printf ' \n \n-')"
dirty_super "$LSRC"

TID="$(bind_thread laptop sess-sub-1 Developer/super)"
RID="$(root_id_of "$TID")"
check "setup: thread bound to a root" test -n "$RID"

# GIT_TRACE (no wrapper, no per-call overhead) logs every git command line of
# a window: proves what never ran.
GLOG="$SANDBOX/git-argv.log"
: >"$GLOG"
traced() { GIT_TRACE="$GLOG" "$@"; }

out="$(traced laptop_rw snapshot-source "$TID")"
eq "snapshot 1: promoted on the authority" "$(jq -r .result <<<"$out")" "promoted"
G1="$(jq -r .detail <<<"$out")"
GD1="$(gen_dir "$A_STATE" "$RID" "$G1")"
REC1="$GD1/generation.json"
eq "snapshot 1: current.json names it" "$(cur_gid "$A_STATE" "$RID")" "$G1"
eq "snapshot 1: every gitlink recorded, parents first" \
  "$(jq -c '[.submodules[] | [.path, .name, .parent, .state]]' "$REC1")" \
  '[["lib/FairPlayed","lib/FairPlayed",null,"initialized"],["lib/FairPlayed/vendor/nested","nestedmod","lib/FairPlayed","initialized"],["lib/rea","lib/rea",null,"uninitialized"]]'
eq "snapshot 1: uninitialized gitlink is gitlink-only" "$(jq -c '.submodules[2] | [.head, .fingerprint]' "$REC1")" '[null,null]'
eq "snapshot 1: gitlinks equal the commits the superproject and the submodule index record" \
  "$(jq -r '[.submodules[] | .gitlink] | join(",")' "$REC1")" \
  "$(git -C "$LSRC" ls-files -s lib/FairPlayed | cut -d' ' -f2),$(git -C "$LSRC/lib/FairPlayed" ls-files -s vendor/nested | cut -d' ' -f2),$(git -C "$LSRC" ls-files -s lib/rea | cut -d' ' -f2)"
eq "snapshot 1: each initialized unit's HEAD is its recorded gitlink (staged, not drifted)" \
  "$(jq -c '[.submodules[] | select(.state == "initialized") | .head == .gitlink]' "$REC1")" '[true,true]'
eq "snapshot 1: record heads are the live HEADs" \
  "$(jq -r '[.submodules[] | .head // "none"] | join(",")' "$REC1")" \
  "$(git -C "$LSRC/lib/FairPlayed" rev-parse HEAD),$(git -C "$LSRC/lib/FairPlayed/vendor/nested" rev-parse HEAD),none"
LIVE="$(sdrv fp-live "$LSRC")"
eq "snapshot 1: superproject fingerprint is the live tree's (covers every unit)" "$(jq -r .content_fingerprint "$REC1")" "$(jq -r .fingerprint <<<"$LIVE")"
eq "snapshot 1: each unit fingerprint is the live unit's" \
  "$(jq -c '[.submodules[] | select(.state == "initialized") | .fingerprint]' "$REC1")" \
  "$(jq -c '[.units["lib/FairPlayed"], .units["lib/FairPlayed/vendor/nested"]]' <<<"$LIVE")"
eq "snapshot 1: excluded entries recorded superproject-relative" "$(jq -c .excluded_present "$REC1")" \
  '["build","lib/FairPlayed/FairPlayed/out","lib/FairPlayed/vendor/nested/dist"]'
check "snapshot 1: nested payload parts exist for both initialized units and none for the other" bash -c '
  for u in lib/FairPlayed lib/FairPlayed/vendor/nested; do
    d="$1/submodules/$u/.git"
    for f in git/bundle git/state.json git/staged.patch git/unstaged.patch git/untracked.list tree.json; do [ -f "$d/$f" ] || exit 1; done
  done; [ ! -e "$1/submodules/lib/rea" ]' _ "$GD1"
eq "snapshot 1: every payload file is declared" "$(cd "$GD1" && find . -type f ! -name generation.json | sed 's|^\./||' | sort | paste -sd, -)" "$(jq -r '.payload | keys | join(",")' "$REC1")"
check "snapshot 1: the object store keeps a bare repository per module" bash -c '
  b="$1/mirrors/roots/$2/object-store/modules"
  [ -d "$b/lib%2FFairPlayed/objects" ] && [ -d "$b/lib%2FFairPlayed%2Fvendor%2Fnested/objects" ] && [ ! -e "$b/lib%2Frea" ]' _ "$A_STATE" "$RID"
check "snapshot 1: the module bundles carry full history (nothing missing at a destination)" bash -c '
  e="$2"; for u in lib/FairPlayed lib/FairPlayed/vendor/nested; do
    rm -rf "$e"; git init -q "$e"
    git -C "$e" bundle verify "$1/submodules/$u/.git/git/bundle" >/dev/null 2>&1 || exit 1
  done' _ "$GD1" "$SANDBOX/empty-full"
check "snapshot 1: excluded content is in no payload, store or bundle" bash -c '! grep -rl "EXCLUDED_TOKEN" "$1" "$2" 2>/dev/null | grep -q .' _ "$A_STATE" "$L_STATE"
check "snapshot 1: no excluded directory name anywhere in the mirror state" bash -c '[ -z "$(find "$1" "$2" \( -name dist -o -name out -o -name build \) -print | head -1)" ]' _ "$A_STATE/mirrors" "$L_STATE/mirrors"
check "snapshot 1: authority mirror state is private" p2_assert_private "$A_STATE/mirrors"
check "snapshot 1: staging empty on both hosts" bash -c '[ -z "$(ls -A "$1" 2>/dev/null)" ] && [ -z "$(ls -A "$2" 2>/dev/null)" ]' _ "$A_STATE/mirrors/staging" "$L_STATE/mirrors/staging"
check "snapshot 1: the laptop kept no copy (it only pushed)" bash -c '[ ! -d "$1/mirrors/roots/$2/object-store/modules" ]' _ "$L_STATE" "$RID"

# --- materialize on the authority into a destination with no .git/modules ----
DA="$SANDBOX/recon-auth-1"
out="$(traced auth_rw materialize-source "$RID" --dest "$DA")"
eq "authority recon: the notice names every excluded path absent here, nested ones included" "$out" \
  "rw: excluded by mirror-ignore and absent here: build, lib/FairPlayed/FairPlayed/out, lib/FairPlayed/vendor/nested/dist"
same_as_source "authority recon" "$LSRC" "$DA"
check "authority recon: the excluded nested paths are absent" bash -c '[ ! -e "$1/lib/FairPlayed/FairPlayed/out" ] && [ ! -e "$1/lib/FairPlayed/vendor/nested/dist" ] && [ ! -e "$1/build" ]' _ "$DA"
check "authority recon: included ignored files travel at every level" bash -c '
  [ "$(cat "$1/.env")" = TOPENV=1 ] && [ "$(cat "$1/lib/FairPlayed/.env.local")" = ENV=1 ] &&
  [ "$(cat "$1/lib/FairPlayed/vendor/nested/.cache/state")" = nested-cache ] && [ "$(cat "$1/lib/FairPlayed/.cache/state")" = sub-cache ]' _ "$DA"
check "authority recon: untracked files travel at every level" bash -c '
  [ -f "$1/notes.txt" ] && [ -f "$1/lib/FairPlayed/untracked-s.txt" ] && [ -f "$1/lib/FairPlayed/vendor/nested/untracked-n.txt" ]' _ "$DA"
check "authority recon: the unpushed commits are in the module git directories" bash -c '
  git -C "$1/lib/FairPlayed" log --format=%s -1 | grep -q "sub local commit" &&
  git -C "$1/lib/FairPlayed/vendor/nested" log --format=%s -1 | grep -q "nested local commit"' _ "$DA"
check "authority recon: administrative state sits under .git/modules/<name>, nested under modules/<name>" bash -c '
  [ -f "$1/.git/modules/lib/FairPlayed/HEAD" ] && [ -f "$1/.git/modules/lib/FairPlayed/modules/nestedmod/HEAD" ] &&
  [ ! -e "$1/.git/modules/lib/rea" ]' _ "$DA"
check "authority recon: checkouts are attached by a .git file and core.worktree" bash -c '
  [ -f "$1/lib/FairPlayed/.git" ] && grep -q "^gitdir: .*\.git/modules/lib/FairPlayed$" "$1/lib/FairPlayed/.git" &&
  [ -f "$1/lib/FairPlayed/vendor/nested/.git" ] && grep -q "^gitdir: .*modules/nestedmod$" "$1/lib/FairPlayed/vendor/nested/.git" &&
  [ -n "$(git -C "$1" --git-dir="$1/.git/modules/lib/FairPlayed" config core.worktree)" ] &&
  [ "$(git -C "$1/lib/FairPlayed" rev-parse --show-toplevel)" = "$(cd "$1/lib/FairPlayed" && pwd -P)" ]' _ "$DA"
check "authority recon: the uninitialized gitlink is an empty directory with no checkout" bash -c '[ -d "$1/lib/rea" ] && [ -z "$(ls -A "$1/lib/rea")" ]' _ "$DA"
eq "authority recon: submodule status shows no '-' for initialized checkouts, '-' for the other" \
  "$(git -C "$DA" submodule status --recursive | cut -c1 | paste -sd, -)" " , ,-"
eq "authority recon: the same gitlinks as the source" \
  "$(git -C "$DA" submodule status --recursive | awk '{print $1, $2}' | sed 's/^[-+ ]//')" \
  "$(git -C "$LSRC" submodule status --recursive | awk '{print $1, $2}' | sed 's/^[-+ ]//')"
RECSUB="$(jq -c '.submodules' "$REC1")"
eq "authority recon: reconstruction fingerprints equal the record, unit by unit" \
  "$(sdrv fp-dir "$DA" "$(jq -r .manifest_fingerprint "$REC1")" "$REC1" build lib/FairPlayed/FairPlayed/out lib/FairPlayed/vendor/nested/dist | jq -c '[.fingerprint, .units["lib/FairPlayed"], .units["lib/FairPlayed/vendor/nested"]]')" \
  "$(jq -c '[.content_fingerprint, .submodules[0].fingerprint, .submodules[1].fingerprint]' "$REC1")"
eq "authority recon: the record is untouched by materialization" "$(jq -c '.submodules' "$REC1")" "$RECSUB"

# --- the laptop pulls its own generation back (full pull, no base) ------------
DL="$SANDBOX/recon-laptop-1"
out="$(traced laptop_rw materialize-source "$RID" --dest "$DL")"
eq "laptop recon: notice" "$out" "rw: excluded by mirror-ignore and absent here: build, lib/FairPlayed/FairPlayed/out, lib/FairPlayed/vendor/nested/dist"
same_as_source "laptop recon" "$LSRC" "$DL" quick
eq "laptop pulled the generation" "$(cur_gid "$L_STATE" "$RID")" "$G1"
check "laptop recon: module bare repositories arrived with the pull" bash -c '[ -d "$1/mirrors/roots/$2/object-store/modules/lib%2FFairPlayed%2Fvendor%2Fnested/objects" ]' _ "$L_STATE" "$RID"
check "laptop mirror state is private" p2_assert_private "$L_STATE/mirrors"

# --- unchanged ---------------------------------------------------------------
out="$(traced laptop_rw snapshot-source "$TID")"
eq "snapshot again: unchanged" "$(jq -r .result <<<"$out")" "unchanged"

# ============================================================================
# a second snapshot after new commits in the submodules is incremental per module
# ============================================================================
S="$LSRC/lib/FairPlayed"
N="$S/vendor/nested"
echo n3 >"$N/n3.txt"
git -C "$N" add n3.txt
git -C "$N" commit -qm "nested second commit"
echo s3 >>"$S/s.txt"
git -C "$S" commit -qam "sub second commit (the superproject does not record it yet)"
echo late >"$S/late-untracked.txt"
out="$(traced laptop_rw snapshot-source "$TID")"
eq "snapshot 2: promoted" "$(jq -r .result <<<"$out")" "promoted"
G2="$(jq -r .detail <<<"$out")"
GD2="$(gen_dir "$A_STATE" "$RID" "$G2")"
REC2="$GD2/generation.json"
eq "snapshot 2: base generation is the first" "$(jq -r .base_generation "$REC2")" "$G1"
eq "snapshot 2: the submodule moved ahead of the superproject's gitlink (drift is carried)" \
  "$(jq -c '[.submodules[] | select(.state == "initialized") | .head == .gitlink]' "$REC2")" '[false,true]'
check "snapshot 2: the submodule bundle is incremental (needs the base commits)" bundle_is_incremental "$S" "$(UB "$GD2" lib/FairPlayed)/git/bundle"
check "snapshot 2: the nested bundle is incremental" bundle_is_incremental "$N" "$(UB "$GD2" lib/FairPlayed/vendor/nested)/git/bundle"
check "snapshot 2: submodule bundle smaller than the full one" test "$(wc -c <"$(UB "$GD2" lib/FairPlayed)/git/bundle")" -lt "$(wc -c <"$(UB "$GD1" lib/FairPlayed)/git/bundle")"
check "snapshot 2: no superproject bundle (the superproject has no new commit)" test ! -f "$GD2/git/bundle"
check "snapshot 2: unchanged objects are not re-sent" bash -c 'big="$(ls "$1"/objects | wc -l | tr -d " ")"; [ "$big" -le 3 ]' _ "$GD2"
eq "snapshot 2: fingerprints are the live ones" "$(jq -r .content_fingerprint "$REC2")" "$(sdrv fp-live "$LSRC" | jq -r .fingerprint)"
DA2="$SANDBOX/recon-auth-2"
traced auth_rw materialize-source "$RID" --dest "$DA2" >/dev/null
same_as_source "incremental authority recon" "$LSRC" "$DA2" quick
eq "incremental recon: submodule status marks the drifted checkout with +" \
  "$(git -C "$DA2" submodule status | cut -c1 | paste -sd, -)" "+,-"
DL2="$SANDBOX/recon-laptop-2"
traced laptop_rw materialize-source "$RID" --dest "$DL2" >/dev/null
same_as_source "incremental laptop recon" "$LSRC" "$DL2"
eq "incremental: laptop is on the new generation" "$(cur_gid "$L_STATE" "$RID")" "$G2"
check "incremental pull: the laptop received a smaller submodule bundle than the full one" \
  test "$(wc -c <"$(UB "$(gen_dir "$L_STATE" "$RID" "$G2")" lib/FairPlayed)/git/bundle")" -lt "$(wc -c <"$(UB "$GD1" lib/FairPlayed)/git/bundle")"
check "incremental pull: the laptop's submodule bundle needs commits it already had" \
  bundle_is_incremental "$S" "$(UB "$(gen_dir "$L_STATE" "$RID" "$G2")" lib/FairPlayed)/git/bundle"
check "state private (authority)" p2_assert_private "$A_STATE/mirrors"
check "state private (laptop)" p2_assert_private "$L_STATE/mirrors"
eq "the first generation is still reconstructable from its own directory and the store" \
  "$(asdrv validate "$GD1" none | jq -r .result)" "valid"

# ============================================================================
# validation: gitlink, HEAD and unit fingerprints are verified
# ============================================================================
# kind -> [result, reason]; the driver validates each tampered copy of GD2.
VAL="$(asdrv validate "$GD2" none entry-gitlink entry-head state-gitlink entry-fingerprint unit-mode entry-name entry-parent stray-unit-file | jq -s -c 'map([.kind, .result, .reason // ""])')"
vres() { jq -r --arg k "$1" '.[] | select(.[0] == $k) | .[1] + ":" + .[2]' <<<"$VAL"; }
eq "an untampered copy validates" "$(vres none)" "valid:"
eq "tampered gitlink in the record: the superproject gitlink mismatch is refused" "$(vres entry-gitlink)" "rejected:gitlink_mismatch"
eq "tampered unit HEAD in the record: refused" "$(vres entry-head)" "rejected:gitlink_mismatch"
eq "tampered gitlink in the superproject index state: refused" "$(vres state-gitlink)" "rejected:gitlink_mismatch"
eq "tampered unit fingerprint in the record: refused" "$(vres entry-fingerprint)" "rejected:fingerprint_mismatch"
eq "tampered unit file mode: the unit fingerprint mismatch is refused" "$(vres unit-mode)" "rejected:fingerprint_mismatch"
eq "unsafe module name: refused" "$(vres entry-name)" "rejected:bad_record"
eq "a unit under an uninitialized parent: refused" "$(vres entry-parent)" "rejected:bad_record"
eq "a payload file outside any initialized unit: refused" "$(vres stray-unit-file)" "rejected:bad_payload"
eq "refused candidates never became current" "$(cur_gid "$A_STATE" "$RID")" "$G2"

# ============================================================================
# an authority-controlled superproject, pulled by the laptop
# ============================================================================
ASRC="$FAKE_WORKER_HOME/Developer/asuper"
mk_super "$ASRC" https://github.com/acme/asuper.git
dirty_super "$ASRC"
ATID="$(bind_thread fakeworker sess-sub-auth Developer/asuper)"
ARID="$(root_id_of "$ATID")"
out="$(traced auth_rw snapshot-source "$ATID")"
eq "authority thread: promoted locally" "$(jq -r .result <<<"$out")" "promoted"
AG1="$(jq -r .detail <<<"$out")"
ADL="$SANDBOX/recon-asuper-laptop"
traced laptop_rw materialize-source "$ARID" --dest "$ADL" >/dev/null
eq "authority thread: the laptop pulled it" "$(cur_gid "$L_STATE" "$ARID")" "$AG1"
same_as_source "authority thread, laptop recon" "$ASRC" "$ADL" quick
check "authority thread: the pull carried a full module store for the units" bash -c '[ -d "$1/mirrors/roots/$2/object-store/modules/lib%2FFairPlayed/objects" ]' _ "$L_STATE" "$ARID"
echo a-new >"$ASRC/lib/FairPlayed/vendor/nested/a-new.txt"
git -C "$ASRC/lib/FairPlayed/vendor/nested" add a-new.txt
git -C "$ASRC/lib/FairPlayed/vendor/nested" commit -qm "authority nested commit"
out="$(traced auth_rw snapshot-source "$ATID")"
AG2="$(jq -r .detail <<<"$out")"
AGD2="$(gen_dir "$A_STATE" "$ARID" "$AG2")"
check "authority thread: the second generation's nested bundle is incremental" bundle_is_incremental "$ASRC/lib/FairPlayed/vendor/nested" "$(UB "$AGD2" lib/FairPlayed/vendor/nested)/git/bundle"
ADL2="$SANDBOX/recon-asuper-laptop-2"
traced laptop_rw materialize-source "$ARID" --dest "$ADL2" >/dev/null
same_as_source "authority thread, incremental laptop recon" "$ASRC" "$ADL2"
LGD2="$(gen_dir "$L_STATE" "$ARID" "$AG2")"
check "authority thread: the pull packed only what the laptop lacked for the nested module" \
  bundle_is_incremental "$ASRC/lib/FairPlayed/vendor/nested" "$(UB "$LGD2" lib/FairPlayed/vendor/nested)/git/bundle"
check "authority thread: the laptop's own mirror state is private" p2_assert_private "$L_STATE/mirrors"

# ============================================================================
# materialize next to host-local excluded paths; refusals; first-generation cap
# ============================================================================
DPRE="$SANDBOX/recon-pre"
mkdir -p "$DPRE/lib/FairPlayed/FairPlayed/out"
echo host-local >"$DPRE/lib/FairPlayed/FairPlayed/out/keep"
out="$(laptop_rw materialize-source "$RID" --dest "$DPRE")"
eq "pre-existing nested excluded path: the notice names only what is absent" "$out" \
  "rw: excluded by mirror-ignore and absent here: build, lib/FairPlayed/vendor/nested/dist"
eq "pre-existing nested excluded path: left byte-identical, nothing added inside" "$(find "$DPRE/lib/FairPlayed/FairPlayed/out" -type f | wc -l | tr -d ' ')/$(cat "$DPRE/lib/FairPlayed/FairPlayed/out/keep")" "1/host-local"
eq "pre-existing nested excluded path: the rest of the tree is the generation" \
  "$(ldrv tree-lines "$DPRE" "${EXCL[@]}")" "$(ldrv tree-lines "$LSRC" "${EXCL[@]}")"
eq "pre-existing nested excluded path: submodule status" "$(git -C "$DPRE" submodule status --recursive)" "$(git -C "$LSRC" submodule status --recursive)"

# ============================================================================
# no submodule update/init/clone/pull/lfs, no network fetch
# ============================================================================
# argv_has <log> <word> -- some logged command line has <word> as one argument.
argv_has() { awk -v w="$2" '/trace: (built-in|run_command|exec): / {for (i = 1; i <= NF; i++) if ($i == w || $i == "git-" w) f = 1} END {exit !f}' "$1"; }
argv_lacks() { ! argv_has "$@"; }
# fetch_urls <log> -- the logged fetch command lines that name a URL or a host.
fetch_urls() { awk '/trace: (built-in|run_command): / {f = 0; for (i = 1; i <= NF; i++) if ($i == "fetch") f = 1; if (f && ($0 ~ /:\/\// || $0 ~ /@/)) print}' "$1"; }
check "git was traced (GIT_TRACE saw capture, import and reconstruction)" argv_has "$GLOG" unbundle
check "git was traced: bundles were created and trees read" argv_has "$GLOG" read-tree
for w in submodule submodule--helper clone pull push lfs ls-remote; do
  check "no git $w ran during capture, validation or materialization" argv_lacks "$GLOG" "$w"
done
check "fetches did run (against the local object store)" argv_has "$GLOG" fetch
eq "every fetch targets a local object store (no URL, no host)" "$(fetch_urls "$GLOG" | wc -l | tr -d ' ')" "0"
: >"$GLOG"
traced git -C "$LSRC" submodule status >/dev/null
check "control: the trace does log a git submodule command" argv_has "$GLOG" submodule
check "the live source was not touched by any capture or materialization" bash -c '
  [ "$(git -C "$1" submodule status | cut -c1 | paste -sd, -)" = "+,-" ]' _ "$LSRC"

# ============================================================================
# a submodule moved to a path the first generation never held, and a
# submodule nested checkout that is removed: still a consistent generation
# ============================================================================
git -C "$LSRC" submodule -q deinit -f lib/FairPlayed 2>/dev/null
out="$(laptop_rw snapshot-source "$TID")"
eq "deinitializing a submodule yields an uninitialized, gitlink-only entry" \
  "$(jq -r .result <<<"$out")/$(jq -c '[.submodules[] | .state]' "$(gen_dir "$A_STATE" "$RID" "$(jq -r .detail <<<"$out")")/generation.json")" 'promoted/["uninitialized","uninitialized"]'
DA3="$SANDBOX/recon-auth-3"
auth_rw materialize-source "$RID" --dest "$DA3" >/dev/null
eq "deinitialized: reconstruction status equals the source" "$(git -C "$DA3" status --porcelain=v2)" "$(git -C "$LSRC" status --porcelain=v2)"
eq "deinitialized: submodule status is '-' for both" "$(git -C "$DA3" submodule status --recursive | cut -c1 | paste -sd, -)" "-,-"

# ============================================================================
# the first-generation cap counts the submodules' bytes
# ============================================================================
threads_shadow '"first_generation_cap_bytes": 3000'
CSRC="$HOME/Developer/capsuper"
mkdir -p "$CSRC"
git init -q -b main "$CSRC"
echo tiny >"$CSRC/a.txt"
gitp -C "$CSRC" submodule -q add "$UP/unini.git" lib/big
commit_all "$CSRC" "cap super"
head -c 20000 /dev/urandom >"$CSRC/lib/big/payload.bin"
CTID="$(bind_thread laptop sess-sub-cap Developer/capsuper)"
CRID="$(root_id_of "$CTID")"
out="$(laptop_rw snapshot-source "$CTID")"
eq "cap: a first generation whose bytes are in a submodule is refused" "$(jq -r .result <<<"$out")" "over_cap"
eq "cap: the contributors name the submodule" "$(jq -r '.error.details.contributors[0].path' "$A_DIR/threads/$CTID.json")" "lib/big"
check "cap: nothing was promoted" test ! -e "$A_STATE/mirrors/roots/$CRID/current.json"
out="$(laptop_rw snapshot-source "$CTID" --allow-size)"
eq "cap: promoted after the confirmation" "$(jq -r .result <<<"$out")" "promoted"
DC="$SANDBOX/recon-cap"
auth_rw materialize-source "$CRID" --dest "$DC" >/dev/null
eq "cap: the confirmed generation round-trips" "$(ldrv tree-lines "$DC")" "$(ldrv tree-lines "$CSRC")"

finish
