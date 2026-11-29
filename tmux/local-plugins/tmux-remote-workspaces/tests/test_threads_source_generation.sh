#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
# Thread mirroring P2, W3: atomic source generations and round-trip
# materialization (mirror_source.py).
#   P2-P02  committed, staged, unstaged, untracked, included-ignored and
#           environment files, an executable bit, symlinks, a plain root and an
#           authority-controlled thread pulled by the laptop all round-trip;
#           a second snapshot is incremental.
#   P2-P03  excluded entries and v2 staging are absent from every generation,
#           object store and reconstruction; tracked and untracked files that
#           match a rule still travel; materializing never touches an existing
#           excluded path and prints the exact one-line notice (LFS pointers
#           travel as pointers; `git lfs` is never run).
# Plus the first-generation cap, status-only roots and the privacy of every
# v2 path.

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

DRV="$RW_TEST_DIR/source_driver.py"
ldrv() { /usr/bin/python3 "$DRV" "$@"; }
adrv() {
  (export HOME="$FAKE_WORKER_HOME" RW_THREADS_HOST=fakeworker
    unset XDG_STATE_HOME THREAD_MIRROR_STATE_DIR
    /usr/bin/python3 "$DRV" "$@")
}
EXCL=(node_modules dist DerivedData .venv)

# `git lfs` must never run: a stub that records any call.
cat >"$SANDBOX/bin/git-lfs" <<EOF
#!/usr/bin/env bash
echo "git-lfs \$*" >>"$SANDBOX/git-lfs.log"
exit 1
EOF
chmod +x "$SANDBOX/bin/git-lfs"

# mk_proj <dir> <origin-url> -- a repository in every state a generation
# carries: history on a branch, staged and unstaged edits, a staged deletion
# and addition, an unstaged deletion, an intent-to-add file, a binary change,
# untracked files (spaces, newline in the name), an executable bit, symlinks,
# included ignored files and excluded dependency/output directories.
mk_proj() {
  local r="$1" url="$2"
  mkdir -p "$r"
  git init -q -b main "$r"
  git -C "$r" remote add origin "$url"
  printf 'node_modules\ndist\nDerivedData\n.venv\n.env\nconfig/local.json\n' >"$r/.gitignore"
  echo one >"$r/a.txt"
  echo two >"$r/b.txt"
  echo c1 >"$r/c.txt"
  echo gone >"$r/gone.txt"
  echo gone2 >"$r/gone2.txt"
  printf '#!/bin/sh\necho run\n' >"$r/run.sh"
  chmod +x "$r/run.sh"
  ln -s a.txt "$r/link"
  mkdir -p "$r/build" "$r/dir with space"
  echo tracked-build >"$r/build/tracked.txt"
  printf '\000\001\002binary' >"$r/bin.dat"
  echo spaced >"$r/dir with space/in dir.txt"
  git -C "$r" add -A
  git -C "$r" commit -qm initial
  echo second >>"$r/a.txt"
  git -C "$r" commit -qam second
  git -C "$r" tag -a v1 -m "tag v1"
  git -C "$r" checkout -q -b feature/x
  echo feat >"$r/feat.txt"
  git -C "$r" add feat.txt
  git -C "$r" commit -qm feature
  # staged edits
  echo staged >>"$r/a.txt"
  git -C "$r" add a.txt
  echo newfile >"$r/new.txt"
  git -C "$r" add new.txt
  git -C "$r" rm -q gone.txt
  # staged and unstaged edits to the same file
  echo s >>"$r/c.txt"
  git -C "$r" add c.txt
  echo u >>"$r/c.txt"
  # unstaged edits
  echo unstaged >>"$r/b.txt"
  chmod +x "$r/b.txt"
  rm "$r/gone2.txt"
  printf '\000\001\377changed' >"$r/bin.dat"
  echo ita >"$r/ita.txt"
  git -C "$r" add -N ita.txt
  # untracked
  echo notes >"$r/notes.txt"
  echo sp >"$r/my file.txt"
  echo nl >"$r/weird"$'\n'"name.txt"
  printf '#!/bin/sh\n' >"$r/tool.sh"
  chmod +x "$r/tool.sh"
  ln -s missing-target "$r/ulink"
  mkdir -p "$r/target"
  echo untracked-rule-match >"$r/target/keep.txt"
  echo untracked-build >"$r/build/untracked.txt"
  head -c 204800 /dev/urandom >"$r/big.bin"
  # included ignored and environment files
  echo SECRET=1 >"$r/.env"
  mkdir -p "$r/config"
  echo '{"local":true}' >"$r/config/local.json"
  # excluded entries
  mkdir -p "$r/node_modules/pkg" "$r/dist" "$r/DerivedData/Build" "$r/.venv/bin"
  echo EXCLUDED_TOKEN_NODE >"$r/node_modules/pkg/index.js"
  echo EXCLUDED_TOKEN_DIST >"$r/dist/out.js"
  echo EXCLUDED_TOKEN_DD >"$r/DerivedData/Build/x"
  echo EXCLUDED_TOKEN_VENV >"$r/.venv/bin/python"
}

bind_thread() { # <host> <session> <root-rel> -> thread id
  local res
  res="$(ingest_auth "$(evt_json bind "$1" claude "$2" "" "" "{\"root\":\"$3\"}")")"
  jq -r .thread_id <<<"$res"
}
root_id_of() { jq -r .root_id "$A_DIR/threads/$1.json"; }
cur_gid() { jq -r .generation_id "$1/mirrors/roots/$2/current.json"; }
gen_dir() { printf '%s/mirrors/roots/%s/generations/%s' "$1" "$2" "$3"; }
payload_bytes() { find "$1" -type f ! -name generation.json -exec cat {} + | wc -c | tr -d ' '; }
nobjects() { find "$1/objects" -type f 2>/dev/null | wc -l | tr -d ' '; }
empty_dir() { [ -z "$(ls -A "$1" 2>/dev/null)" ]; }

# same_as_source <label> <src> <dest> -- the reconstruction equals the source in
# content, modes, symlinks, status, staged and unstaged diffs, HEAD and log.
same_as_source() {
  local label="$1" src="$2" dest="$3"
  eq "$label: files, exec bits and symlinks equal" "$(ldrv tree-lines "$dest")" "$(ldrv tree-lines "$src" "${EXCL[@]}")"
  eq "$label: git status --porcelain=v2" "$(git -C "$dest" status --porcelain=v2)" "$(git -C "$src" status --porcelain=v2)"
  eq "$label: staged diff" "$(git -C "$dest" diff --cached --binary | shasum)" "$(git -C "$src" diff --cached --binary | shasum)"
  eq "$label: unstaged diff" "$(git -C "$dest" diff --binary | shasum)" "$(git -C "$src" diff --binary | shasum)"
  eq "$label: HEAD commit" "$(git -C "$dest" rev-parse HEAD)" "$(git -C "$src" rev-parse HEAD)"
  eq "$label: branch" "$(git -C "$dest" symbolic-ref HEAD)" "$(git -C "$src" symbolic-ref HEAD)"
  eq "$label: log of every ref" "$(git -C "$dest" log --all --format='%H %an %s')" "$(git -C "$src" log --all --format='%H %an %s')"
  eq "$label: tags" "$(git -C "$dest" for-each-ref refs/tags)" "$(git -C "$src" for-each-ref refs/tags)"
  eq "$label: origin remote" "$(git -C "$dest" remote -v)" "$(git -C "$src" remote -v)"
  eq "$label: index entries" "$(git -C "$dest" ls-files -s | shasum)" "$(git -C "$src" ls-files -s | shasum)"
}

# ============================================================================
# P2-P02: a laptop-controlled git thread
# ============================================================================
LSRC="$HOME/Developer/proj"
mk_proj "$LSRC" https://github.com/acme/proj.git
TID="$(bind_thread laptop sess-src-1 Developer/proj)"
RID="$(root_id_of "$TID")"
check "setup: thread bound to a root" test -n "$RID"

out="$(laptop_rw snapshot-source "$TID")"
eq "snapshot 1: promoted on the authority" "$(jq -r .result <<<"$out")" "promoted"
G1="$(jq -r .detail <<<"$out")"
eq "snapshot 1: current.json names it" "$(cur_gid "$A_STATE" "$RID")" "$G1"
GD1="$(gen_dir "$A_STATE" "$RID" "$G1")"
REC1="$GD1/generation.json"
eq "snapshot 1: git root, full generation" "$(jq -c '[.root_kind,.base_generation,.source_host,.control_epoch,.worktree_lock]' "$REC1")" "[\"git\",null,\"laptop\",1,\"$RID\"]"
check "snapshot 1: payload files" bash -c 'cd "$1" && [ -f git/bundle ] && [ -f git/state.json ] && [ -f git/staged.patch ] && [ -f git/unstaged.patch ] && [ -f git/untracked.list ] && [ -f tree.json ] && ls objects | grep -q .' _ "$GD1"
eq "snapshot 1: every payload file is declared" "$(cd "$GD1" && find . -type f ! -name generation.json | sed 's|^\./||' | sort | paste -sd, -)" "$(jq -r '.payload | keys | join(",")' "$REC1")"
eq "snapshot 1: thread pointer and complete host" "$(jq -c '[.latest_source_generation.generation_id,.latest_source_generation.complete_hosts]' "$A_DIR/threads/$TID.json")" "[\"$G1\",[\"fakeworker\"]]"
MFP="$(ldrv manifest-fp "$LSRC" | jq -r .manifest_fingerprint)"
eq "snapshot 1: manifest fingerprint recorded" "$(jq -r .manifest_fingerprint "$REC1")" "$MFP"
eq "snapshot 1: content fingerprint is the live tree's" "$(jq -r .content_fingerprint "$REC1")" "$(ldrv fp-live "$LSRC" | jq -r .fingerprint)"
eq "snapshot 1: excluded entries recorded, sorted" "$(jq -c .excluded_present "$REC1")" '[".venv","DerivedData","dist","node_modules"]'
eq "snapshot 1: lfs state recorded" "$(jq -c .lfs "$REC1")" '{"pointer_files":0,"unsmudged":false}'
eq "snapshot 1: byte count is the materialized tree" "$(jq -r .byte_count "$REC1")" "$(ldrv tree-bytes "$LSRC" "${EXCL[@]}")"
check "snapshot 1: authority mirror state is private" p2_assert_private "$A_STATE/mirrors"
check "snapshot 1: staging empty on both hosts" bash -c '[ -z "$(ls -A "$1" 2>/dev/null)" ] && [ -z "$(ls -A "$2" 2>/dev/null)" ]' _ "$A_STATE/mirrors/staging" "$L_STATE/mirrors/staging"

# Materialize on the authority and on the laptop (pulled first).
DA="$SANDBOX/recon-auth-1"
DL="$SANDBOX/recon-laptop-1"
out="$(auth_rw materialize-source "$RID" --dest "$DA")"
eq "authority materialization: notice names every absent excluded entry" "$out" "rw: excluded by mirror-ignore and absent here: .venv, DerivedData, dist, node_modules"
same_as_source "authority recon" "$LSRC" "$DA"
out="$(laptop_rw materialize-source "$RID" --dest "$DL")"
eq "laptop materialization: notice" "$out" "rw: excluded by mirror-ignore and absent here: .venv, DerivedData, dist, node_modules"
same_as_source "laptop recon" "$LSRC" "$DL"
eq "laptop pulled the generation" "$(cur_gid "$L_STATE" "$RID")" "$G1"
eq "authority knows the laptop holds it" "$(jq -c .latest_source_generation.complete_hosts "$A_DIR/threads/$TID.json")" '["fakeworker","laptop"]'
FPS="$(ldrv fp-live "$LSRC" | jq -r .fingerprint)"
eq "both reconstructions have the live fingerprint" "$(ldrv fp-dir "$DA" git "$MFP" | jq -r .fingerprint)/$(ldrv fp-dir "$DL" git "$MFP" | jq -r .fingerprint)" "$FPS/$FPS"
check "recon: executable bits" bash -c '[ -x "$1/run.sh" ] && [ -x "$1/tool.sh" ] && [ -x "$1/b.txt" ] && [ ! -x "$1/a.txt" ]' _ "$DL"
check "recon: symlinks (tracked, dangling untracked)" bash -c '[ "$(readlink "$1/link")" = a.txt ] && [ "$(readlink "$1/ulink")" = missing-target ]' _ "$DL"
check "recon: included ignored and environment files travel" bash -c '[ "$(cat "$1/.env")" = SECRET=1 ] && [ "$(cat "$1/config/local.json")" = "{\"local\":true}" ]' _ "$DL"
check "recon: newline name" test -f "$DL/weird"$'\n'"name.txt"
check "recon: space names" test -f "$DL/my file.txt" -a -f "$DL/dir with space/in dir.txt"
check "recon: laptop mirror state is private" p2_assert_private "$L_STATE/mirrors"
check "recon: authority mirror state is private after the pull" p2_assert_private "$A_STATE/mirrors"

# Unchanged: the same content makes no new generation.
out="$(laptop_rw snapshot-source "$TID")"
eq "snapshot again: unchanged" "$(jq -r .result <<<"$out")" "unchanged"
eq "snapshot again: still one generation" "$(ls "$A_STATE/mirrors/roots/$RID/generations" | wc -l | tr -d ' ')" "1"

# ============================================================================
# a second snapshot is incremental
# ============================================================================
echo more-notes >>"$LSRC/notes.txt"
echo brand-new >"$LSRC/brand new.txt"
echo c2 >>"$LSRC/c.txt"
git -C "$LSRC" add c.txt
git -C "$LSRC" commit -qm "third commit"
echo post-commit >>"$LSRC/a.txt"
out="$(laptop_rw snapshot-source "$TID")"
eq "snapshot 2: promoted" "$(jq -r .result <<<"$out")" "promoted"
G2="$(jq -r .detail <<<"$out")"
GD2="$(gen_dir "$A_STATE" "$RID" "$G2")"
eq "snapshot 2: base generation is the first" "$(jq -r .base_generation "$GD2/generation.json")" "$G1"
check "snapshot 2: payload is smaller than the full generation" test "$(payload_bytes "$GD2")" -lt "$(payload_bytes "$GD1")"
BIGSHA="$(shasum -a 256 "$LSRC/big.bin" | cut -d' ' -f1)"
check "snapshot 2: unchanged objects are not re-sent" test ! -e "$GD2/objects/$BIGSHA"
eq "snapshot 2: only the new and changed objects travel" "$(nobjects "$GD2")" "2"
check "snapshot 2: the full generation sent the big object" test -e "$GD1/objects/$BIGSHA"
check "snapshot 2: the object store holds it once" test -e "$A_STATE/mirrors/roots/$RID/object-store/files/$BIGSHA"
check "snapshot 2: bundle needs the base commits (incremental)" bash -c '
  git -C "$1" bundle verify "$2/git/bundle" >/dev/null 2>&1 &&
  mkdir "$3" && git -C "$3" init -q && ! git -C "$3" bundle verify "$2/git/bundle" >/dev/null 2>&1' _ "$LSRC" "$GD2" "$SANDBOX/empty-repo"
check "snapshot 2: bundle smaller than the full one" test "$(wc -c <"$GD2/git/bundle")" -lt "$(wc -c <"$GD1/git/bundle")"
DA2="$SANDBOX/recon-auth-2"
DL2="$SANDBOX/recon-laptop-2"
auth_rw materialize-source "$RID" --dest "$DA2" >/dev/null
same_as_source "incremental authority recon" "$LSRC" "$DA2"
laptop_rw materialize-source "$RID" --dest "$DL2" >/dev/null
same_as_source "incremental laptop recon" "$LSRC" "$DL2"
eq "incremental: laptop is on the new generation" "$(cur_gid "$L_STATE" "$RID")" "$G2"
check "incremental pull: the laptop received only the delta" test "$(nobjects "$(gen_dir "$L_STATE" "$RID" "$G2")")" -lt "$(nobjects "$GD1")"
check "state private (authority)" p2_assert_private "$A_STATE/mirrors"
check "state private (laptop)" p2_assert_private "$L_STATE/mirrors"
eq "reconstruction of the first generation still works from its own directory + store" \
  "$(/usr/bin/python3 - "$RW_PLUGIN" "$A_STATE" "$RID" "$G1" "$SANDBOX/recon-g1" <<'PY'
import importlib.util, json, os, sys
plugin, state, rid, gid, dest = sys.argv[1:6]
os.environ["THREAD_MIRROR_STATE_DIR"] = state
os.environ["RW_THREADS_HOST"] = "fakeworker"
spec = importlib.util.spec_from_file_location("rwthreads", plugin + "/libexec/threads/rwthreads.py")
rt = importlib.util.module_from_spec(spec); sys.modules["rwthreads"] = rt; spec.loader.exec_module(rt)
env = rt.Env(); src = rt.mirror_source
gd = rt.mirror_store.generation_dir(env, "root", rid, gid)
rec = json.load(open(gd + "/generation.json"))
src.reconstruct(rec, gd, src.store_paths(env, rid)["base"], dest, shared=False)
print(src.fingerprint_dir(dest, rec["root_kind"], rec["manifest_fingerprint"]) == rec["content_fingerprint"])
PY
)" "True"

# ============================================================================
# P2-P03: exclusions, immunity, host-local paths, the notice
# ============================================================================
check "P03: no excluded content in any generation or object store" bash -c '! grep -rIl "EXCLUDED_TOKEN" "$1" "$2" 2>/dev/null | grep -q .' _ "$A_STATE" "$L_STATE"
check "P03: no excluded content in the git bundles (binary)" bash -c '! grep -rl "EXCLUDED_TOKEN" "$1" "$2" 2>/dev/null | grep -q .' _ "$A_STATE" "$L_STATE"
check "P03: no excluded directory name anywhere in the mirror state" bash -c '[ -z "$(find "$1" "$2" \( -name node_modules -o -name dist -o -name DerivedData -o -name .venv \) -print | head -1)" ]' _ "$A_STATE/mirrors" "$L_STATE/mirrors"
check "P03: no excluded entry in any reconstruction" bash -c 'for d in "$@"; do for n in node_modules dist DerivedData .venv; do [ ! -e "$d/$n" ] || exit 1; done; done' _ "$DA" "$DL" "$DA2" "$DL2"
check "P03: v2 staging is absent from every generation and object store" bash -c '[ -z "$(find "$1/mirrors/roots" "$2/mirrors/roots" -name staging -print | head -1)" ]' _ "$A_STATE" "$L_STATE"
check "P03: tracked file matching a rule travels" bash -c '[ "$(cat "$1/build/tracked.txt")" = tracked-build ]' _ "$DL2"
check "P03: untracked files matching rules travel" bash -c '[ "$(cat "$1/target/keep.txt")" = untracked-rule-match ] && [ "$(cat "$1/build/untracked.txt")" = untracked-build ]' _ "$DL2"
check "P03: no LFS storage was copied or created" bash -c '[ ! -e "$1/.git/lfs" ] && [ -z "$(find "$2" "$3" -name lfs -print | head -1)" ]' _ "$DL2" "$A_STATE/mirrors/roots" "$L_STATE/mirrors/roots"

# Materializing next to an existing excluded path leaves it untouched.
DPRE="$SANDBOX/recon-pre"
mkdir -p "$DPRE/node_modules"
echo "host-local" >"$DPRE/node_modules/x"
BEFORE="$(ldrv tree-lines "$DPRE/node_modules")"
out="$(laptop_rw materialize-source "$RID" --dest "$DPRE")"
eq "existing excluded path: notice names exactly the absent entries" "$out" "rw: excluded by mirror-ignore and absent here: .venv, DerivedData, dist"
eq "existing excluded path: byte-identical" "$(ldrv tree-lines "$DPRE/node_modules")" "$BEFORE"
eq "existing excluded path: nothing else appeared inside it" "$(find "$DPRE/node_modules" -type f | wc -l | tr -d ' ')" "1"
eq "existing excluded path: the rest of the tree is the generation" \
  "$(ldrv tree-lines "$DPRE" node_modules)" "$(ldrv tree-lines "$LSRC" "${EXCL[@]}")"
out="$(laptop_rw materialize-source "$RID" --dest "$DPRE" 2>&1)"
check "re-materializing into a populated destination is refused" bash -c '! "$1" threads materialize-source "$2" --dest "$3" >/dev/null 2>&1' _ "$RW" "$RID" "$DPRE"

# --- materialize safety ----------------------------------------------------------
LIVE_BEFORE="$(ldrv tree-lines "$LSRC")"
check "materialize: --dest is required" bash -c '! "$1" threads materialize-source "$2" >/dev/null 2>&1' _ "$RW" "$RID"
check "materialize: the live root of the root id is refused" bash -c '! "$1" threads materialize-source "$2" --dest "$3" >/dev/null 2>&1' _ "$RW" "$RID" "$LSRC"
check "materialize: a directory inside the live root is refused" bash -c '! "$1" threads materialize-source "$2" --dest "$3/sub" >/dev/null 2>&1' _ "$RW" "$RID" "$LSRC"
check "materialize: an ancestor of the live root is refused" bash -c '! "$1" threads materialize-source "$2" --dest "$3" >/dev/null 2>&1' _ "$RW" "$RID" "$HOME"
ln -s "$SANDBOX/elsewhere" "$SANDBOX/linkdest"
mkdir -p "$SANDBOX/elsewhere"
check "materialize: a symbolic-link destination is refused" bash -c '! "$1" threads materialize-source "$2" --dest "$3" >/dev/null 2>&1' _ "$RW" "$RID" "$SANDBOX/linkdest"
mkdir -p "$SANDBOX/nonempty"
echo mine >"$SANDBOX/nonempty/mine.txt"
check "materialize: a destination with unrelated files is refused" bash -c '! "$1" threads materialize-source "$2" --dest "$3" >/dev/null 2>&1' _ "$RW" "$RID" "$SANDBOX/nonempty"
eq "materialize: the unrelated file is untouched" "$(cat "$SANDBOX/nonempty/mine.txt")" "mine"
eq "materialize: the live source is untouched" "$(ldrv tree-lines "$LSRC")" "$LIVE_BEFORE"
check "materialize: no provider session or tmux pane was created" bash -c '[ ! -e "$1" ] || ! grep -q "new-session\|split-window\|new-window\|respawn" "$1"' _ "$FAKE_TMUX_LOG"

# ============================================================================
# an authority-controlled thread, pulled by the laptop
# ============================================================================
ASRC="$FAKE_WORKER_HOME/Developer/aproj"
mk_proj "$ASRC" https://github.com/acme/aproj.git
ATID="$(bind_thread fakeworker sess-auth-1 Developer/aproj)"
ARID="$(root_id_of "$ATID")"
out="$(auth_rw snapshot-source "$ATID")"
eq "authority thread: promoted locally" "$(jq -r .result <<<"$out")" "promoted"
AG1="$(jq -r .detail <<<"$out")"
eq "authority thread: complete on the authority only" "$(jq -c .latest_source_generation.complete_hosts "$A_DIR/threads/$ATID.json")" '["fakeworker"]'
out="$(laptop_rw snapshot-source "$ATID")"
eq "the laptop does not snapshot a thread it does not control" "$(jq -r .result <<<"$out")" "not_controller"
ADL="$SANDBOX/recon-aproj-laptop"
laptop_rw materialize-source "$ARID" --dest "$ADL" >/dev/null
eq "authority thread: laptop pulled it" "$(cur_gid "$L_STATE" "$ARID")" "$AG1"
eq "authority thread: laptop reconstruction equals the source" "$(ldrv tree-lines "$ADL")" "$(ldrv tree-lines "$ASRC" "${EXCL[@]}")"
eq "authority thread: status, staged and unstaged diffs" \
  "$(git -C "$ADL" status --porcelain=v2 | shasum)/$(git -C "$ADL" diff --cached --binary | shasum)/$(git -C "$ADL" diff --binary | shasum)" \
  "$(git -C "$ASRC" status --porcelain=v2 | shasum)/$(git -C "$ASRC" diff --cached --binary | shasum)/$(git -C "$ASRC" diff --binary | shasum)"
echo another >>"$ASRC/notes.txt"
git -C "$ASRC" commit -qam "authority commit"
out="$(auth_rw snapshot-source "$ATID")"
AG2="$(jq -r .detail <<<"$out")"
eq "authority thread: second generation is incremental" "$(jq -r .base_generation "$(gen_dir "$A_STATE" "$ARID" "$AG2")/generation.json")" "$AG1"
ADL2="$SANDBOX/recon-aproj-laptop-2"
laptop_rw materialize-source "$ARID" --dest "$ADL2" >/dev/null
eq "authority thread: laptop round-trips the incremental generation" "$(ldrv tree-lines "$ADL2")" "$(ldrv tree-lines "$ASRC" "${EXCL[@]}")"
eq "authority thread: log of every ref" "$(git -C "$ADL2" log --all --format='%H %s')" "$(git -C "$ASRC" log --all --format='%H %s')"
check "authority thread: the pull carried only the delta" test "$(nobjects "$(gen_dir "$L_STATE" "$ARID" "$AG2")")" -lt "$(nobjects "$(gen_dir "$A_STATE" "$ARID" "$AG1")")"
check "authority thread: laptop mirror state is private" p2_assert_private "$L_STATE/mirrors"

# ============================================================================
# a plain (non-git) root
# ============================================================================
PSRC="$HOME/Developer/plainroot"
mkdir -p "$PSRC/src/deep" "$PSRC/node_modules/x" "$PSRC/build" "$PSRC/data"
echo code >"$PSRC/src/deep/code.txt"
echo "name with space" >"$PSRC/src/my file.txt"
printf '#!/bin/sh\n' >"$PSRC/run.sh"
chmod +x "$PSRC/run.sh"
ln -s src/deep/code.txt "$PSRC/shortcut"
ln -s ../elsewhere "$PSRC/data/dangling"
echo EXCLUDED_TOKEN_PLAIN >"$PSRC/node_modules/x/i.js"
echo EXCLUDED_TOKEN_PLAIN_B >"$PSRC/build/out.bin"
echo env >"$PSRC/.env"
PTID="$(bind_thread laptop sess-plain-1 Developer/plainroot)"
PRID="$(root_id_of "$PTID")"
out="$(laptop_rw snapshot-source "$PTID")"
eq "plain root: promoted" "$(jq -r .result <<<"$out")" "promoted"
PG1="$(jq -r .detail <<<"$out")"
eq "plain root: kind and payload (tree + objects, no git parts)" \
  "$(jq -c '[.root_kind, (.payload | keys | map(select(startswith("git/"))) | length)]' "$(gen_dir "$A_STATE" "$PRID" "$PG1")/generation.json")" '["plain",0]'
PDA="$SANDBOX/recon-plain-auth"
PDL="$SANDBOX/recon-plain-laptop"
out="$(auth_rw materialize-source "$PRID" --dest "$PDA")"
eq "plain root: notice" "$out" "rw: excluded by mirror-ignore and absent here: build, node_modules"
laptop_rw materialize-source "$PRID" --dest "$PDL" >/dev/null
eq "plain root: authority reconstruction equals the source" "$(ldrv tree-lines "$PDA")" "$(ldrv tree-lines "$PSRC" node_modules build)"
eq "plain root: laptop reconstruction equals the source" "$(ldrv tree-lines "$PDL")" "$(ldrv tree-lines "$PSRC" node_modules build)"
check "plain root: no .git, exec bit and symlinks preserved" bash -c '[ ! -e "$1/.git" ] && [ -x "$1/run.sh" ] && [ "$(readlink "$1/shortcut")" = src/deep/code.txt ] && [ "$(readlink "$1/data/dangling")" = ../elsewhere ]' _ "$PDL"
PMFP="$(ldrv manifest-fp "$PSRC" | jq -r .manifest_fingerprint)"
eq "plain root: the reconstruction has the live fingerprint" "$(ldrv fp-dir "$PDL" plain "$PMFP" | jq -r .fingerprint)" "$(ldrv fp-live "$PSRC" | jq -r .fingerprint)"
echo changed >>"$PSRC/src/deep/code.txt"
out="$(laptop_rw snapshot-source "$PTID")"
PG2="$(jq -r .detail <<<"$out")"
eq "plain root: second generation is incremental" "$(jq -r .base_generation "$(gen_dir "$A_STATE" "$PRID" "$PG2")/generation.json")" "$PG1"
eq "plain root: only the changed object travels" "$(nobjects "$(gen_dir "$A_STATE" "$PRID" "$PG2")")" "1"
PDL2="$SANDBOX/recon-plain-laptop-2"
laptop_rw materialize-source "$PRID" --dest "$PDL2" >/dev/null
eq "plain root: incremental round trip" "$(ldrv tree-lines "$PDL2")" "$(ldrv tree-lines "$PSRC" node_modules build)"
check "plain root: no excluded content stored" bash -c '! grep -rIl "EXCLUDED_TOKEN_PLAIN" "$1" "$2" 2>/dev/null | grep -q .' _ "$A_STATE" "$L_STATE"
check "plain root: mirror state private" p2_assert_private "$A_STATE/mirrors"

# ============================================================================
# LFS pointers travel as pointers; git lfs never runs
# ============================================================================
LFSSRC="$HOME/Developer/lfsproj"
p2_git_repo "$LFSSRC"
printf 'node_modules\n' >"$LFSSRC/.gitignore"
printf '*.bin filter=lfs diff=lfs merge=lfs -text\n' >"$LFSSRC/.gitattributes"
printf 'version https://git-lfs.github.com/spec/v1\noid sha256:%s\nsize 12345\n' "$(printf 'x' | shasum -a 256 | cut -d' ' -f1)" >"$LFSSRC/asset.bin"
git -C "$LFSSRC" add .gitignore .gitattributes asset.bin
git -C "$LFSSRC" commit -qm "lfs pointer"
mkdir -p "$LFSSRC/node_modules"
echo m >"$LFSSRC/node_modules/m.js"
LTID="$(bind_thread laptop sess-lfs-1 Developer/lfsproj)"
LRID="$(root_id_of "$LTID")"
out="$(laptop_rw snapshot-source "$LTID")"
eq "lfs: promoted" "$(jq -r .result <<<"$out")" "promoted"
LG="$(jq -r .detail <<<"$out")"
eq "lfs: the record counts the unsmudged pointer" "$(jq -c .lfs "$(gen_dir "$A_STATE" "$LRID" "$LG")/generation.json")" '{"pointer_files":1,"unsmudged":true}'
LD="$SANDBOX/recon-lfs"
out="$(laptop_rw materialize-source "$LRID" --dest "$LD")"
eq "lfs: the notice ends with git lfs objects" "$out" "rw: excluded by mirror-ignore and absent here: node_modules, git lfs objects"
check "lfs: the pointer travelled as a pointer" cmp -s "$LFSSRC/asset.bin" "$LD/asset.bin"
check "lfs: git lfs never ran" test ! -e "$SANDBOX/git-lfs.log"

# ============================================================================
# status-only roots and the first-generation cap
# ============================================================================
SOSRC="$HOME/Developer/tools/helper"
mkdir -p "$SOSRC"
echo tool >"$SOSRC/tool.txt"
STID="$(bind_thread laptop sess-tools-1 Developer/tools/helper)"
before_ssh="$(wc -l <"$FAKE_SSH_LOG" | tr -d ' ')"
out="$(laptop_rw snapshot-source "$STID")"
eq "status-only root: nothing captured" "$(jq -r .result <<<"$out")" "status_only"
check "status-only root: no generation" test ! -e "$A_STATE/mirrors/roots/$(root_id_of "$STID")"
check "status-only root: only the thread read crossed ssh" bash -c '[ "$(tail -n +$(($2 + 1)) "$1" | grep -vc source-status)" = 0 ]' _ "$FAKE_SSH_LOG" "$before_ssh"

threads_shadow '"first_generation_cap_bytes": 1500'
CSRC="$HOME/Developer/capproj"
p2_git_repo "$CSRC"
head -c 3000 /dev/zero >"$CSRC/blob.dat"
CTID="$(bind_thread laptop sess-cap-1 Developer/capproj)"
CRID="$(root_id_of "$CTID")"
before_ssh="$(wc -l <"$FAKE_SSH_LOG" | tr -d ' ')"
out="$(laptop_rw snapshot-source "$CTID")"
check "cap: first generation over the cap is refused" bash -c '[ "$(jq -r .result <<<"$1")" = over_cap ]' _ "$out"
eq "cap: the error is on the thread with the contributors" "$(jq -c '[.error.code, .error.details.cap, (.error.details.contributors | length > 0)]' "$A_DIR/threads/$CTID.json")" '["first_generation_over_cap",1500,true]'
check "cap: nothing was transferred" bash -c '[ ! -e "$1/mirrors/roots/$2/current.json" ] && ! tail -n +$(($4 + 1)) "$3" | grep -q receive-generation' _ "$A_STATE" "$CRID" "$FAKE_SSH_LOG" "$before_ssh"
laptop_rw mirror-now "$CTID" --allow-size >/dev/null
out="$(laptop_rw snapshot-source "$CTID")"
eq "cap: promoted after the confirmation" "$(jq -r .result <<<"$out")" "promoted"
eq "cap: the thread error is cleared" "$(jq -c .error "$A_DIR/threads/$CTID.json")" "null"
head -c 6000 /dev/zero | tr '\0' 'y' >"$CSRC/more.dat"
out="$(laptop_rw snapshot-source "$CTID")"
eq "cap: a later generation is never capped" "$(jq -r .result <<<"$out")" "promoted"

# --- internal commands ---------------------------------------------------------
eq "source-status on the authority" "$(auth_rw source-status --root-id "$CRID" | jq -c '[.current.generation_id != null, .mirror_allow_size, (.objects | length)]')" '[true,true,2]'
eq "source-status through the laptop relay" "$(laptop_rw source-status --thread "$CTID" | jq -r .thread.thread_id)" "$CTID"
printf '{"code":"test_error","message":"m","at":"t"}\n' | laptop_rw record-source-error "$CTID"
eq "record-source-error sets thread.error and nothing else" "$(jq -c '[.error.code, .status, .controller]' "$A_DIR/threads/$CTID.json")" '["test_error",null,"laptop"]'
printf 'null\n' | auth_rw record-source-error "$CTID"
eq "record-source-error null clears it" "$(jq -c .error "$A_DIR/threads/$CTID.json")" "null"

check "no journal event came from any generation" bash -c '[ ! -s "$1" ]' _ "$JOURNAL"
check "final: staging empty on both hosts" bash -c '[ -z "$(ls -A "$1" 2>/dev/null)" ] && [ -z "$(ls -A "$2" 2>/dev/null)" ]' _ "$A_STATE/mirrors/staging" "$L_STATE/mirrors/staging"
check "final: authority state private" p2_assert_private "$A_STATE/mirrors"
check "final: laptop state private" p2_assert_private "$L_STATE/mirrors"

finish
