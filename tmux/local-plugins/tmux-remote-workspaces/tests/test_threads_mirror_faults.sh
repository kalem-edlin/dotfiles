#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
# shellcheck disable=SC2016 # bash -c bodies are deliberately single-quoted
# Thread mirroring P2, W6, P2-P07: the mirror loop under failure.
#   ssh loss (down, and dropped mid-push): pointers unchanged, nothing
#   half-staged, recovery promotes the next generation; kill -9 of the loop at
#   source.capture / source.transfer / conversation.capture /
#   conversation.transfer then restart (reconcile removes staging, the
#   previous current is intact, the next pass promotes); authority-side kill
#   at source.rename / source.pointer / conversation.pointer then
#   reconcile-mirrors; where a non-authority host gets its thread list; stale
#   epoch (a shadow takeover bind while the laptop loop runs: in-flight
#   conversation and source payloads are rejected, the laptop stops capturing,
#   the authority loop mirrors the thread, the laptop pulls it, never two
#   accepted writers for an epoch); laptop offline.
# Stub tmux and fake ssh only; no real watchman.

set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
rw_test_sandbox
# shellcheck source=threads_lib.sh
source "$RW_TEST_DIR/threads_lib.sh"
# shellcheck source=threads_p2_lib.sh
source "$RW_TEST_DIR/threads_p2_lib.sh"
threads_install_wrapper
p2_install_fakes
# shellcheck source=threads_mirror_lib.sh
source "$RW_TEST_DIR/threads_mirror_lib.sh"

# ============================================================================
# fixtures: a laptop-controlled Claude thread with a transcript and a root
# ============================================================================
S1=loop-sess-1
read -r T1 CFILE1 < <(mk_thread "$S1" Developer/proj "$LHOME")
RID1="$(jq -r .root_id "$A_DIR/threads/$T1.json")"
check "setup: laptop-controlled thread with a root" test -n "$T1" -a -n "$RID1"
eq "setup: controlled by the laptop at epoch 1" "$(jq -c '[.controller,.control_epoch,.worktree_lock==.root_id]' "$A_DIR/threads/$T1.json")" '["laptop",1,true]'
CONV1="$A_STATE/mirrors/conversations/$T1"
ROOT1="$A_STATE/mirrors/roots/$RID1"
LPROJ="$LHOME/Developer/proj"
check "setup: nothing hooked yet" test ! -s "$HOOK_LOG"

both_present() { [ "$(ngen "$CONV1")" -ge 1 ] && [ "$(ngen "$ROOT1")" -ge 1 ]; }
# ============================================================================
# P2-P07: ssh loss
# ============================================================================
start_loop laptop "${FAST[@]}" "${NOWM[@]}"
check "ssh loss: the loop runs" wait_for 10 loop_up "$LSTATE_LOOP"
check "ssh loss: the first generations exist" wait_for 20 both_present
sleep 1.5
CC="$(cur_gid "$CONV1")"
RC="$(cur_gid "$ROOT1")"
NC="$(ngen "$CONV1")"
NR="$(ngen "$ROOT1")"
p2_ssh_down
printf '%s\n' "$(printf '{"type":"user","sessionId":"%s","cwd":"%s","message":"while-offline"}' "$S1" "$LPROJ")" >>"$CFILE1"
echo while-offline >>"$LPROJ/base.txt"
sleep 2.6
eq "ssh down: the authority's conversation pointer did not move" "$(cur_gid "$CONV1")" "$CC"
eq "ssh down: the authority's source pointer did not move" "$(cur_gid "$ROOT1")" "$RC"
eq "ssh down: no new generation directories" "$(ngen "$CONV1")/$(ngen "$ROOT1")" "$NC/$NR"
check "ssh down: nothing half-staged is left behind" wait_for 5 empty_or_absent "$L_STATE/mirrors/staging"
check "ssh down: the loop keeps running" loop_up "$LSTATE_LOOP"
p2_ssh_up
t0="$(/usr/bin/python3 -c 'import time; print(time.time())')"
check "ssh up: the next generation of both is promoted" wait_for 12 bash -c '[ "$(jq -r .generation_id "$1/current.json")" != "$3" ] && [ "$(jq -r .generation_id "$2/current.json")" != "$4" ]' _ "$CONV1" "$ROOT1" "$CC" "$RC"
t1="$(/usr/bin/python3 -c 'import time; print(time.time())')"
printf '     recovery after ssh up: %s s\n' "$(/usr/bin/python3 -c 'import sys; print("%.2f" % (float(sys.argv[2]) - float(sys.argv[1])))' "$t0" "$t1")"
check "ssh up: the recovered conversation is the whole transcript" cmp -s "$CONV1/generations/$(cur_gid "$CONV1")/session.jsonl" "$CFILE1"
# a connection that drops exactly at push time
CC="$(cur_gid "$CONV1")"
RC="$(cur_gid "$ROOT1")"
: >"$SANDBOX/drop.receive"
printf '%s\n' "$(printf '{"type":"user","sessionId":"%s","cwd":"%s","message":"dropped-push"}' "$S1" "$LPROJ")" >>"$CFILE1"
echo dropped-push >>"$LPROJ/base.txt"
sleep 2.6
eq "dropped push: conversation pointer unchanged" "$(cur_gid "$CONV1")" "$CC"
eq "dropped push: source pointer unchanged" "$(cur_gid "$ROOT1")" "$RC"
check "dropped push: staging cleaned" wait_for 5 empty_or_absent "$L_STATE/mirrors/staging"
rm -f "$SANDBOX/drop.receive"
check "dropped push: recovery promotes the next generations" wait_for 12 bash -c '[ "$(jq -r .generation_id "$1/current.json")" != "$3" ] && [ "$(jq -r .generation_id "$2/current.json")" != "$4" ]' _ "$CONV1" "$ROOT1" "$CC" "$RC"
check "dropped push: the authority holds the full transcript" cmp -s "$CONV1/generations/$(cur_gid "$CONV1")/session.jsonl" "$CFILE1"

# ============================================================================
# P2-P07: kill -9 of the loop, then restart
# ============================================================================
LP="$(loop_pid "$LSTATE_LOOP")"
kill -9 "$LP"
check "kill -9: the loop is dead" wait_for 5 dead "$LP"
start_loop laptop "${FAST[@]}" "${NOWM[@]}"
check "kill -9: a restart takes the (released) lock" wait_for 10 bash -c '[ -s "$1/pid" ] && [ "$(cat "$1/pid")" != "$2" ] && kill -0 "$(cat "$1/pid")" 2>/dev/null' _ "$LSTATE_LOOP" "$LP"
stop_loop "$LSTATE_LOOP"


# --- where a non-authority host gets its thread list ------------------------------------
write_feed() { # <confirmed_at ISO> -- a feed.json from the authority's list, as the W7 client writes it
  laptop_rw list --json | jq --arg at "$1" '{schema: "thread-mirror-v2/feed", version: 1, revision: .revision,
    received_at: $at, confirmed_at: $at, authority: .authority, threads: .threads}' >"$L_STATE/feed.json"
}
rm -f "$L_STATE/feed.json"
out="$(once laptop)"
eq "threads: no feed -> one relayed list" "$(jq -r .threads_from <<<"$out")" "relay"
write_feed "$(date -u +%Y-%m-%dT%H:%M:%S.000Z)"
: >"$FAKE_SSH_LOG"
out="$(once laptop)"
eq "threads: a fresh feed.json is used" "$(jq -r .threads_from <<<"$out")" "feed"
check "threads: ...and no list is relayed for it" bash -c '! grep -q " list --json" "$1"' _ "$FAKE_SSH_LOG"
write_feed "2001-01-01T00:00:00.000Z"
out="$(once laptop)"
eq "threads: a stale feed.json falls back to the relay" "$(jq -r .threads_from <<<"$out")" "relay"
rm -f "$L_STATE/feed.json"
p2_ssh_down
out="$(once laptop)"
rc=$?
eq "threads: neither feed nor authority -> the pass is skipped, exit 0, no error" "$rc/$(jq -r .skipped <<<"$out")" "0/no thread data"
p2_ssh_up
for point in source.capture source.transfer conversation.capture conversation.transfer; do
  case "$point" in
    source.*)
      gens="$ROOT1"
      echo "kill-$point" >>"$LPROJ/base.txt"
      ;;
    *)
      gens="$CONV1"
      printf '%s\n' "$(printf '{"type":"user","sessionId":"%s","cwd":"%s","message":"kill-%s"}' "$S1" "$LPROJ" "$point")" >>"$CFILE1"
      ;;
  esac
  before="$(cur_gid "$gens")"
  n_before="$(ngen "$gens")"
  once laptop "RW_THREADS_FAULT=$point" >/dev/null 2>&1
  rc=$?
  eq "kill -9 at $point: the loop died by SIGKILL" "$rc" "137"
  eq "kill -9 at $point: the previous generation is still current" "$(cur_gid "$gens")" "$before"
  eq "kill -9 at $point: no new generation directory on the authority" "$(ngen "$gens")" "$n_before"
  check "kill -9 at $point: the abandoned staging is on the laptop only" bash -c '[ -n "$(ls -A "$1" 2>/dev/null)" ]' _ "$L_STATE/mirrors/staging"
  out="$(once laptop)"
  check "restart after $point: reconcile removed the staging" empty_or_absent "$L_STATE/mirrors/staging"
  eq "restart after $point: counted in the pass summary" "$(jq -r '.reconcile.staging_removed' <<<"$out")" "1"
  case "$point" in
    source.*) eq "restart after $point: the next pass promoted" "$(jq -r --arg r "$RID1" '.sources[$r]' <<<"$out")" "promoted" ;;
    *) eq "restart after $point: the next pass promoted" "$(jq -r --arg t "$T1" '.conversations[$t]' <<<"$out")" "promoted" ;;
  esac
  check "restart after $point: current moved forward" test "$(cur_gid "$gens")" != "$before"
done
check "kill matrix: the authority's conversation is the whole transcript" cmp -s "$CONV1/generations/$(cur_gid "$CONV1")/session.jsonl" "$CFILE1"

# ============================================================================
# P2-P07: authority-side kill mid-promotion, then reconcile-mirrors
# ============================================================================
for point in source.rename source.pointer conversation.pointer; do
  case "$point" in
    source.*)
      gens="$ROOT1"
      echo "auth-kill-$point" >>"$LPROJ/base.txt"
      ;;
    *)
      gens="$CONV1"
      printf '%s\n' "$(printf '{"type":"user","sessionId":"%s","cwd":"%s","message":"auth-kill-%s"}' "$S1" "$LPROJ" "$point")" >>"$CFILE1"
      ;;
  esac
  before="$(cur_gid "$gens")"
  once laptop "RW_THREADS_FAULT=$point" >"$SANDBOX/once.out" 2>/dev/null
  rc=$?
  eq "authority killed at $point: the laptop loop survived (push reported unreachable)" "$rc" "0"
  case "$point" in
    source.*) eq "authority killed at $point: pass result" "$(jq -r --arg r "$RID1" '.sources[$r]' "$SANDBOX/once.out")" "unreachable" ;;
    *) eq "authority killed at $point: pass result" "$(jq -r --arg t "$T1" '.conversations[$t]' "$SANDBOX/once.out")" "unreachable" ;;
  esac
  rec="$(auth_rw reconcile-mirrors)"
  printf '     reconcile-mirrors after %s: %s\n' "$point" "$rec"
  check "reconcile after $point: no staging left on the authority" empty_or_absent "$A_STATE/mirrors/staging"
  idxk=roots
  [ "$gens" = "$CONV1" ] && idxk=conversations
  key="$RID1"
  [ "$gens" = "$CONV1" ] && key="$T1"
  idx="$A_DIR/mirror-index/$idxk/$key.json"
  eq "reconcile after $point: current.json names the index's current generation" "$(cur_gid "$gens")" "$(jq -r .current "$idx")"
  check "reconcile after $point: every generation directory is registered" bash -c '
    for g in "$1"/generations/*; do jq -e --arg g "$(basename "$g")" ".generations[\$g]" "$2" >/dev/null || exit 1; done' _ "$gens" "$idx"
  case "$point" in
    source.pointer | conversation.pointer)
      field=latest_source_generation
      [ "$gens" = "$CONV1" ] && field=latest_conversation_generation
      eq "reconcile after $point: the thread pointer is the same generation" "$(jq -r ".$field.generation_id" "$A_DIR/threads/$T1.json")" "$(cur_gid "$gens")"
      ;;
  esac
  out="$(once laptop)"
  case "$point" in
    source.*) after="$(jq -r --arg r "$RID1" '.sources[$r]' <<<"$out")" ;;
    *) after="$(jq -r --arg t "$T1" '.conversations[$t]' <<<"$out")" ;;
  esac
  case "$point" in
    *.rename) eq "next pass after $point: promotes the lost generation" "$after" "promoted" ;;
    *) eq "next pass after $point: nothing to redo (already registered)" "$after" "unchanged" ;;
  esac
  if [ "$gens" = "$CONV1" ]; then
    check "after $point and the next pass the authority's conversation is the transcript" cmp -s "$CONV1/generations/$(cur_gid "$CONV1")/session.jsonl" "$CFILE1"
  fi
done

# ============================================================================
# P2-P07: stale epoch, no split brain, laptop offline
# ============================================================================
S2=loop-sess-2
read -r T2 CFILE2 < <(mk_thread "$S2" Developer/proj2 "$LHOME")
RID2="$(jq -r .root_id "$A_DIR/threads/$T2.json")"
mk_thread "$S2" Developer/proj2 "$AHOME" >/dev/null # the authority's own copies (same session id)
S3=loop-sess-3 # a third thread: its source push is the one caught in flight
read -r T3 _cf3 < <(mk_thread "$S3" Developer/proj3 "$LHOME")
RID3="$(jq -r .root_id "$A_DIR/threads/$T3.json")"
git clone -q "$LHOME/Developer/proj3" "$AHOME/Developer/proj3"
ROOT3="$A_STATE/mirrors/roots/$RID3"
LPROJ3="$LHOME/Developer/proj3"
CONV2="$A_STATE/mirrors/conversations/$T2"
ROOT2="$A_STATE/mirrors/roots/$RID2"
LPROJ2="$LHOME/Developer/proj2"
APROJ2="$AHOME/Developer/proj2"
ACFILE2="$(ls "$AHOME"/.claude/projects/*/"$S2".jsonl)"
start_loop laptop "${FAST[@]}" "${NOWM[@]}"
both2() { [ "$(ngen "$CONV2")" -ge 1 ] && [ "$(ngen "$ROOT2")" -ge 1 ]; }
check "stale epoch: the laptop loop mirrors its second thread (epoch 1)" wait_for 15 both2
sleep 1.5
C2="$(cur_gid "$CONV2")"
R2="$(cur_gid "$ROOT2")"
eq "stale epoch: both generations came from the laptop at epoch 1" "$(jq -c '[.source_host,.control_epoch]' "$CONV2/generations/$C2/generation.json")/$(jq -c '[.source_host,.control_epoch]' "$ROOT2/generations/$R2/generation.json")" '["laptop",1]/["laptop",1]'
LOOP2="$(loop_pid "$LSTATE_LOOP")"
# the takeover happens on the authority just before the next generation arrives
evt_json bind fakeworker claude "$S2" "" "" '{"root":"Developer/proj2"}' >"$SANDBOX/takeover.json"
: >"$SANDBOX/takeover.arm"
printf '%s\n' "$(printf '{"type":"user","sessionId":"%s","cwd":"%s","message":"in-flight"}' "$S2" "$LPROJ2")" >>"$CFILE2"
rejected_present() { [ -d "$CONV2/rejected" ] && [ -n "$(ls -A "$CONV2/rejected" 2>/dev/null)" ]; }
check "stale epoch: the in-flight laptop payload is rejected under rejected/" wait_for 12 rejected_present
check "stale epoch: the takeover bind moved control" bash -c '[ "$(jq -c "[.controller,.control_epoch]" "$1")" = "[\"fakeworker\",2]" ]' _ "$A_DIR/threads/$T2.json"
eq "stale epoch: the rejection is recorded in the mirror index" "$(jq -r '.rejected | length >= 1' "$A_DIR/mirror-index/conversations/$T2.json")" "true"
eq "stale epoch: the reason is the controller change" "$(jq -r '.rejected[0].reason' "$A_DIR/mirror-index/conversations/$T2.json")" "not_controller"
eq "stale epoch: the conversation pointer never moved" "$(cur_gid "$CONV2")" "$C2"
check "stale epoch: the rejected payload has its record and reason" bash -c 'd="$(ls -d "$1"/rejected/*/ | head -1)"; [ -f "$d/generation.json" ] && [ -f "$d/rejected.json" ]' _ "$CONV2"
sleep 2.6
eq "stale epoch: the laptop stopped capturing the thread (no new laptop generation)" "$(ngen "$CONV2")/$(ngen "$ROOT2")" "1/1"
eq "stale epoch: the source pointer never moved either" "$(cur_gid "$ROOT2")" "$R2"
check "stale epoch: the laptop loop itself kept running" test "$(loop_pid "$LSTATE_LOOP")" = "$LOOP2"
# the same for a source payload caught in flight (third thread, source edit only)
check "stale epoch: the third thread's first source generation is there" wait_for 15 gen_ge "$ROOT3" 1
R3="$(cur_gid "$ROOT3")"
evt_json bind fakeworker claude "$S3" "" "" '{"root":"Developer/proj3"}' >"$SANDBOX/takeover.json"
: >"$SANDBOX/takeover.arm"
echo in-flight-source >>"$LPROJ3/base.txt"
rejected3() { [ -d "$ROOT3/rejected" ] && [ -n "$(ls -A "$ROOT3/rejected" 2>/dev/null)" ]; }
check "stale epoch: an in-flight source payload is rejected under rejected/" wait_for 12 rejected3
eq "stale epoch: source rejection is in the index with the controller reason" "$(jq -r '.rejected[0].reason' "$A_DIR/mirror-index/roots/$RID3.json")" "not_controller"
eq "stale epoch: the source pointer never moved" "$(cur_gid "$ROOT3")" "$R3"
eq "stale epoch: the rejected source payload is not a generation" "$(ngen "$ROOT3")" "1"
# the authority loop now mirrors it; the running laptop loop pulls it
T1_STATE="$(ngen "$CONV1")/$(cur_gid "$CONV1")/$(ngen "$ROOT1")/$(cur_gid "$ROOT1")"
start_loop auth "${FAST[@]}" "${NOWM[@]}"
auth2() { [ "$(ngen "$CONV2")" -ge 2 ] && [ "$(ngen "$ROOT2")" -ge 2 ]; }
check "no split brain: the authority loop mirrors its own thread (epoch 2)" wait_for 15 auth2
AC2="$(cur_gid "$CONV2")"
AR2="$(cur_gid "$ROOT2")"
eq "no split brain: the authority's generations are the authority's at epoch 2" "$(jq -c '[.source_host,.control_epoch]' "$CONV2/generations/$AC2/generation.json")/$(jq -c '[.source_host,.control_epoch]' "$ROOT2/generations/$AR2/generation.json")" '["fakeworker",2]/["fakeworker",2]'
check "no split brain: the authority conversation is the authority's transcript" cmp -s "$CONV2/generations/$AC2/session.jsonl" "$ACFILE2"
pulled2() { [ "$(cur_gid "$L_STATE/mirrors/conversations/$T2")" = "$AC2" ] && [ "$(cur_gid "$L_STATE/mirrors/roots/$RID2")" = "$AR2" ]; }
check "the laptop loop pulls the authority's generations" wait_for 15 pulled2
check "...and the authority learns the laptop holds them" wait_for 10 bash -c '[ "$(jq -c ".latest_conversation_generation.complete_hosts" "$1")" = "[\"fakeworker\",\"laptop\"]" ]' _ "$A_DIR/threads/$T2.json"
check "no split brain: at every epoch only that epoch's controller holds accepted generations" bash -c '
  for d in "$@"; do
    for g in "$d"/generations/*/generation.json; do
      jq -e "(.control_epoch == 1 and .source_host == \"laptop\") or (.control_epoch == 2 and .source_host == \"fakeworker\")" "$g" >/dev/null || exit 1
    done
  done' _ "$CONV2" "$ROOT2"
eq "no split brain: the old controller never promoted at the new epoch" "$(jq -s '[.[] | select(.control_epoch == 2 and .source_host == "laptop")] | length' "$CONV2"/generations/*/generation.json "$ROOT2"/generations/*/generation.json)" "0"
eq "the authority loop left the laptop-controlled thread alone" "$(ngen "$CONV1")/$(cur_gid "$CONV1")/$(ngen "$ROOT1")/$(cur_gid "$ROOT1")" "$T1_STATE"
check "the laptop's pulled generation is the authority's transcript" cmp -s "$L_STATE/mirrors/conversations/$T2/generations/$AC2/session.jsonl" "$ACFILE2"
# laptop offline: the authority loop keeps mirroring its thread
stop_loop "$LSTATE_LOOP"
printf '%s\n' "$(printf '{"type":"user","sessionId":"%s","cwd":"%s","message":"laptop-is-off"}' "$S2" "$APROJ2")" >>"$ACFILE2"
echo laptop-off >>"$APROJ2/base.txt"
newer2() { [ "$(cur_gid "$CONV2")" != "$AC2" ] && [ "$(cur_gid "$ROOT2")" != "$AR2" ]; }
check "laptop offline: the authority loop mirrors its own thread on its own" wait_for 12 newer2
check "laptop offline: the new conversation is the authority's transcript" cmp -s "$CONV2/generations/$(cur_gid "$CONV2")/session.jsonl" "$ACFILE2"
eq "laptop offline: the laptop's copy is as it was" "$(cur_gid "$L_STATE/mirrors/conversations/$T2")" "$AC2"
stop_loop "$ASTATE_LOOP"


finish
