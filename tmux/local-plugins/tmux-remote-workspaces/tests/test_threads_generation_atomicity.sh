#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
# Thread mirroring P2, W3, P2-P04: a mirror killed at any point leaves the
# previous complete generation current and resumable. Faults are injected with
# RW_THREADS_FAULT at source.capture, source.transfer, source.validate,
# source.rename and source.pointer; the authority-side points are reached by
# exporting the variable (the fake ssh passes the environment through, so the
# authority process dies). Also: staging never counts as complete, reconcile
# leaves no staging on either host, a stale-epoch payload is rejected and never
# promoted, a source mutated mid-capture abandons the candidate, a missing base
# makes the same call send a full generation, and a tampered payload is refused.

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

bind_thread() { # <host> <session> <root-rel> -> thread id
  local res
  res="$(ingest_auth "$(evt_json bind "$1" claude "$2" "" "" "{\"root\":\"$3\"}")")"
  jq -r .thread_id <<<"$res"
}
cur_gid() { jq -r .generation_id "$1/mirrors/roots/$2/current.json"; }
idx_json() { printf '%s/mirror-index/roots/%s.json' "$A_DIR" "$1"; }
empty_dir() { [ -z "$(ls -A "$1" 2>/dev/null)" ]; }
# every generation directory is registered in the authority's mirror index
all_registered() {
  local rid="$1" g
  for g in "$A_STATE/mirrors/roots/$rid/generations"/*; do
    [ -e "$g" ] || continue
    jq -e --arg g "$(basename "$g")" '.generations[$g]' "$(idx_json "$rid")" >/dev/null || return 1
  done
}
recon_digest() { # <host-rw-fn> <rid> <dest>
  "$1" materialize-source "$2" --dest "$3" >/dev/null 2>&1 && ldrv tree-lines "$3"
}

mk_repo() {
  local r="$1"
  mkdir -p "$r"
  git init -q -b main "$r"
  printf 'node_modules\n.env\n' >"$r/.gitignore"
  echo one >"$r/a.txt"
  echo two >"$r/b.txt"
  git -C "$r" add -A
  git -C "$r" commit -qm initial
  echo untracked >"$r/u.txt"
  echo SECRET=1 >"$r/.env"
  mkdir -p "$r/node_modules/x"
  echo EXCLUDED >"$r/node_modules/x/i.js"
}

# ============================================================================
# the kill matrix on a laptop-controlled root
# ============================================================================
SRC="$HOME/Developer/atom"
mk_repo "$SRC"
TID="$(bind_thread laptop sess-atom-1 Developer/atom)"
RID="$(jq -r .root_id "$A_DIR/threads/$TID.json")"
out="$(laptop_rw snapshot-source "$TID")"
eq "G1: promoted" "$(jq -r .result <<<"$out")" "promoted"
PREV="$(jq -r .detail <<<"$out")"
BASE_DIGEST="$(ldrv tree-lines "$SRC" node_modules)"
eq "G1: materializes on the authority" "$(recon_digest auth_rw "$RID" "$SANDBOX/recon-g1")" "$BASE_DIGEST"

for point in capture transfer validate rename pointer; do
  echo "edit-$point" >>"$SRC/a.txt"
  NEW_DIGEST="$(ldrv tree-lines "$SRC" node_modules)"
  (
    export RW_THREADS_FAULT="source.$point"
    laptop_rw snapshot-source "$TID" >"$SANDBOX/kill-$point.out" 2>&1
  )
  rc=$?
  check "$point: the interrupted snapshot did not report success" test "$rc" -ne 0
  eq "$point: the previous generation is still current" "$(cur_gid "$A_STATE" "$RID")" "$PREV"
  eq "$point: the previous generation materializes and round-trips" "$(recon_digest auth_rw "$RID" "$SANDBOX/recon-$point-a")" "$BASE_DIGEST"
  case "$point" in
    capture | pointer) eq "$point: the laptop can pull and materialize it too" "$(recon_digest laptop_rw "$RID" "$SANDBOX/recon-$point-l")" "$BASE_DIGEST" ;;
  esac
  case "$point" in
    capture | transfer) check "$point: a partial candidate sits in laptop staging" bash -c '[ -n "$(ls -A "$1")" ]' _ "$L_STATE/mirrors/staging" ;;
    validate | rename) check "$point: a partial candidate sits in authority staging" bash -c '[ -n "$(ls -A "$1")" ]' _ "$A_STATE/mirrors/staging" ;;
    pointer) check "$point: nothing is left in staging (renamed and registered)" empty_dir "$A_STATE/mirrors/staging" ;;
  esac
  check "$point: staging never counts as complete (no unregistered generation directory)" all_registered "$RID"
  check "$point: no staging directory is a registered generation" bash -c '
    for s in "$1"/*; do [ -e "$s" ] || continue
      ! jq -e --arg g "$(basename "$s")" ".generations[\$g]" "$2" >/dev/null || exit 1; done' _ "$A_STATE/mirrors/staging" "$(idx_json "$RID")"
  laptop_rw reconcile-mirrors >/dev/null
  auth_rw reconcile-mirrors >/dev/null
  check "$point: reconcile leaves no staging on the laptop" empty_dir "$L_STATE/mirrors/staging"
  check "$point: reconcile leaves no staging on the authority" empty_dir "$A_STATE/mirrors/staging"
  check "$point: every generation directory is registered after reconcile" all_registered "$RID"
  if [ "$point" = pointer ]; then
    LATER="$(cur_gid "$A_STATE" "$RID")"
    check "$point: reconcile promotes the fully registered later generation" test "$LATER" != "$PREV"
    eq "$point: it is the thread's registered pointer" "$(jq -r .latest_source_generation.generation_id "$A_DIR/threads/$TID.json")" "$LATER"
    eq "$point: it materializes and round-trips" "$(recon_digest auth_rw "$RID" "$SANDBOX/recon-$point-b")" "$NEW_DIGEST"
    out="$(laptop_rw snapshot-source "$TID")"
    eq "$point: the next snapshot is unchanged" "$(jq -r .result <<<"$out")" "unchanged"
    PREV="$LATER"
  else
    eq "$point: reconcile leaves the previous generation current" "$(cur_gid "$A_STATE" "$RID")" "$PREV"
    out="$(laptop_rw snapshot-source "$TID")"
    eq "$point: the next snapshot promotes" "$(jq -r .result <<<"$out")" "promoted"
    PREV="$(jq -r .detail <<<"$out")"
    eq "$point: the new generation materializes" "$(recon_digest auth_rw "$RID" "$SANDBOX/recon-$point-c")" "$NEW_DIGEST"
  fi
  BASE_DIGEST="$NEW_DIGEST"
  check "$point: mirror state is private on both hosts" bash -c '. "$1"; p2_assert_private "$2" && p2_assert_private "$3"' _ "$RW_TEST_DIR/threads_p2_lib.sh" "$A_STATE/mirrors" "$L_STATE/mirrors"
done

# ============================================================================
# kills when the authority is the source (capture and promotion in one process)
# ============================================================================
ASRC="$FAKE_WORKER_HOME/Developer/aatom"
mk_repo "$ASRC"
ATID="$(bind_thread fakeworker sess-atom-auth Developer/aatom)"
ARID="$(jq -r .root_id "$A_DIR/threads/$ATID.json")"
out="$(auth_rw snapshot-source "$ATID")"
APREV="$(jq -r .detail <<<"$out")"
ABASE="$(ldrv tree-lines "$ASRC" node_modules)"
for point in validate pointer; do
  echo "aedit-$point" >>"$ASRC/a.txt"
  ANEW="$(ldrv tree-lines "$ASRC" node_modules)"
  (
    export RW_THREADS_FAULT="source.$point"
    auth_rw snapshot-source "$ATID" >/dev/null 2>&1
  )
  check "authority source, $point: killed" test "$?" -ne 0
  eq "authority source, $point: the previous generation is still current" "$(cur_gid "$A_STATE" "$ARID")" "$APREV"
  eq "authority source, $point: the laptop pulls and materializes it" "$(recon_digest laptop_rw "$ARID" "$SANDBOX/recon-a-$point-l")" "$ABASE"
  auth_rw reconcile-mirrors >/dev/null
  check "authority source, $point: no staging after reconcile" empty_dir "$A_STATE/mirrors/staging"
  check "authority source, $point: every generation directory is registered" all_registered "$ARID"
  out="$(auth_rw snapshot-source "$ATID")"
  case "$point" in
    pointer)
      eq "authority source, $point: the registered generation is current and unchanged" "$(jq -r .result <<<"$out")" "unchanged"
      APREV="$(cur_gid "$A_STATE" "$ARID")" ;;
    *)
      eq "authority source, $point: the next snapshot promotes" "$(jq -r .result <<<"$out")" "promoted"
      APREV="$(jq -r .detail <<<"$out")" ;;
  esac
  ABASE="$ANEW"
  eq "authority source, $point: the current generation round-trips on the laptop" "$(recon_digest laptop_rw "$ARID" "$SANDBOX/recon-a-$point-m")" "$ABASE"
done

# ============================================================================
# source mutation between the two fingerprints abandons the candidate
# ============================================================================
echo mutate-me >>"$SRC/b.txt"
CUR_BEFORE="$(cur_gid "$A_STATE" "$RID")"
gens_before="$(ls "$A_STATE/mirrors/roots/$RID/generations" | wc -l | tr -d ' ')"
out="$(ldrv capture "$TID" --mutate "$SRC/b.txt")"
eq "mutation mid-capture: the candidate is abandoned (retry)" "$(jq -r .status <<<"$out")" "retry"
eq "mutation mid-capture: no generation was added" "$(ls "$A_STATE/mirrors/roots/$RID/generations" | wc -l | tr -d ' ')" "$gens_before"
eq "mutation mid-capture: current is unchanged" "$(cur_gid "$A_STATE" "$RID")" "$CUR_BEFORE"
check "mutation mid-capture: laptop staging is discarded" empty_dir "$L_STATE/mirrors/staging"
check "mutation mid-capture: nothing reached the authority staging" empty_dir "$A_STATE/mirrors/staging"
out="$(laptop_rw snapshot-source "$TID")"
eq "mutation mid-capture: the next quiet snapshot promotes" "$(jq -r .result <<<"$out")" "promoted"
PREV="$(jq -r .detail <<<"$out")"
BASE_DIGEST="$(ldrv tree-lines "$SRC" node_modules)"

# ============================================================================
# stale-epoch payloads: rejected under rejected/, never promoted
# ============================================================================
echo stale-1 >>"$SRC/a.txt"
ingest_auth "$(evt_json bind fakeworker claude sess-atom-1 "")" >/dev/null
eq "takeover: the authority controls the thread at epoch 2" "$(jq -c '[.controller,.control_epoch]' "$A_DIR/threads/$TID.json")" '["fakeworker",2]'
out="$(laptop_rw snapshot-source "$TID")"
eq "takeover: the real laptop snapshot sees it no longer controls the thread" "$(jq -r .result <<<"$out")" "not_controller"
out="$(ldrv capture "$TID" --epoch 1 --controller laptop)"
eq "stale controller: the payload is pushed and rejected" "$(jq -r .status <<<"$out")" "rejected"
eq "stale controller: reason" "$(jq -r .detail <<<"$out")" "not_controller"
ingest_auth "$(evt_json bind laptop claude sess-atom-1 "")" >/dev/null
eq "laptop takes the thread back at epoch 3" "$(jq -c '[.controller,.control_epoch]' "$A_DIR/threads/$TID.json")" '["laptop",3]'
echo stale-2 >>"$SRC/a.txt"
out="$(ldrv capture "$TID" --epoch 1)"
eq "stale epoch: rejected" "$(jq -r .status <<<"$out")" "rejected"
eq "stale epoch: reason" "$(jq -r .detail <<<"$out")" "stale_epoch"
eq "stale epoch: current is unchanged" "$(cur_gid "$A_STATE" "$RID")" "$PREV"
check "stale epoch: the payload is retained under rejected/" bash -c 'ls "$1/mirrors/roots/$2/rejected" | grep -q stale_epoch' _ "$A_STATE" "$RID"
check "stale epoch: the rejected generation is not a generation" all_registered "$RID"
eq "stale epoch: the index records both rejections" "$(jq -c '[.rejected[].reason]' "$(idx_json "$RID")")" '["not_controller","stale_epoch"]'
check "stale epoch: nothing stale is left in staging" empty_dir "$A_STATE/mirrors/staging"
out="$(laptop_rw snapshot-source "$TID")"
eq "after the takeover cycle the real controller promotes at epoch 3" "$(jq -r .result <<<"$out")" "promoted"
PREV="$(jq -r .detail <<<"$out")"
eq "the new generation carries epoch 3" "$(jq -r .control_epoch "$A_STATE/mirrors/roots/$RID/generations/$PREV/generation.json")" "3"
BASE_DIGEST="$(ldrv tree-lines "$SRC" node_modules)"
eq "and it materializes" "$(recon_digest auth_rw "$RID" "$SANDBOX/recon-epoch3")" "$BASE_DIGEST"

# ============================================================================
# a missing base makes the same call send a full generation
# ============================================================================
echo base-commit >"$SRC/c-new.txt"
git -C "$SRC" add c-new.txt
git -C "$SRC" commit -qm "commit after the store loses its history"
rm -rf "$A_STATE/mirrors/roots/$RID/object-store/git"
out="$(laptop_rw snapshot-source "$TID")"
eq "missing base: the call still promotes" "$(jq -r .result <<<"$out")" "promoted"
MB="$(jq -r .detail <<<"$out")"
eq "missing base: it was sent as a full generation" "$(jq -r .base_generation "$A_STATE/mirrors/roots/$RID/generations/$MB/generation.json")" "null"
check "missing base: the failed incremental attempt was rejected, not promoted" bash -c 'jq -e "[.rejected[].reason] | index(\"missing_base\")" "$1" >/dev/null' _ "$(idx_json "$RID")"
BASE_DIGEST="$(ldrv tree-lines "$SRC" node_modules)"
eq "missing base: the full generation materializes" "$(recon_digest auth_rw "$RID" "$SANDBOX/recon-fullretry")" "$BASE_DIGEST"
eq "missing base: and the laptop round-trips it" "$(recon_digest laptop_rw "$RID" "$SANDBOX/recon-fullretry-l")" "$BASE_DIGEST"
PREV="$MB"

# ============================================================================
# a tampered payload is refused by the authority's reconstruction
# ============================================================================
GD="$A_STATE/mirrors/roots/$RID/generations/$PREV"
TAMP="$SANDBOX/tampered"
mkdir -p "$TAMP"
export COPYFILE_DISABLE=1 # macOS tar would add AppleDouble files
tar -C "$GD" -cf - . | tar -C "$TAMP" -xf -
NEWGID="$(printf '%020d-%s' "$(($(echo "$PREV" | cut -d- -f1 | sed 's/^0*//') + 1000))" deadbeef)"
jq --arg g "$NEWGID" --arg f "$(printf 'a%.0s' $(seq 1 64))" '.generation_id=$g | .content_fingerprint=$f | .base_generation=null' "$GD/generation.json" >"$TAMP/generation.json"
res="$(tar -C "$TAMP" -cf - . | auth_rw receive-generation --kind root)"
eq "tampered fingerprint: rejected" "$(jq -r .result <<<"$res")" "rejected"
eq "tampered fingerprint: reason" "$(jq -r .detail <<<"$res" | cut -d: -f1)" "fingerprint_mismatch"
eq "tampered fingerprint: current unchanged" "$(cur_gid "$A_STATE" "$RID")" "$PREV"
mv "$TAMP/tree.json" "$TAMP/tree.json.bak"
res="$(tar -C "$TAMP" -cf - . | auth_rw receive-generation --kind root)"
eq "missing payload file: rejected" "$(jq -r .result <<<"$res")" "rejected"
mv "$TAMP/tree.json.bak" "$TAMP/tree.json"
jq '.refs[0].name = "refs/heads/x\nupdate refs/heads/evil"' "$TAMP/git/state.json" >"$TAMP/git/state.new"
mv "$TAMP/git/state.new" "$TAMP/git/state.json"
jq --arg h "$(shasum -a 256 "$TAMP/git/state.json" | cut -d' ' -f1)" '.payload["git/state.json"] = $h' "$TAMP/generation.json" >"$TAMP/generation.new"
mv "$TAMP/generation.new" "$TAMP/generation.json"
res="$(tar -C "$TAMP" -cf - . | auth_rw receive-generation --kind root)"
eq "hostile state.json (ref name with a newline): rejected" "$(jq -r .detail <<<"$res" | cut -d: -f1)" "bad_payload"
check "nothing tampered was registered" test ! -e "$A_STATE/mirrors/roots/$RID/generations/$NEWGID"
check "no staging after the rejections" empty_dir "$A_STATE/mirrors/staging"
check "authority mirror state stays private" p2_assert_private "$A_STATE/mirrors"
check "laptop mirror state stays private" p2_assert_private "$L_STATE/mirrors"
check "no journal event came from any generation" bash -c '[ ! -s "$1" ]' _ "$JOURNAL"

finish
