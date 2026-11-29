#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
# shellcheck disable=SC2016 # bash -c bodies are deliberately single-quoted
# Thread mirroring P2, W6: the event-driven mirror loop (mirror_loop.py).
#   kick      one small request file, nothing else created, never raises, a
#             full directory collapses into one overflow request
#   triggers  a status kick (CLI and the real process-spool path) promotes a
#             thread's conversation and source with no interval; with no kick
#             nothing is promoted before the safety pass and the safety pass
#             promotes it; a fake power listener's `sleep` runs a pass and
#             `wake` runs reconcile plus a pass; a wall-clock jump is a wake;
#             a new control revision on the laptop makes the loop pull; the
#             real power-events.js (JXA) starts, ticks, reports and dies with
#             its pipe; leftover requests are consumed at start; an idle loop
#             blocks (no CPU growth)
#   Also one loop per namespace, exit with the tmux server, the launcher
#   (shadow only, none in off/control, a reload never doubles it), and the
#   public one-shot `watch --until` staying blocked through every generation
#   commit (no journal line, no hook, no waiter wake) and returning the real
#   event byte for byte. P2-P07 (failures) is test_threads_mirror_faults.sh.
# Stub tmux and fake ssh only; no real watchman, tmux or ssh. Real sleep
# delivery cannot be tested here (only the listener's own posted notifications).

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
# the launcher and the single-instance guard (stub tmux, nothing else running)
# ============================================================================
LAUNCH="$RW_PLUGIN/scripts/threads-launch.sh"
TMUX_PLUGIN="$RW_PLUGIN/tmux-remote-workspaces.tmux"
sleep 600 &
SERVER_PID=$!
disown "$SERVER_PID"
export FAKE_TMUX_SERVER="$SERVER_PID:1700000000"
loops() { # mirror-loop processes of this run's fake tmux server
  local n=0 line
  while IFS= read -r line; do
    case "$line" in *"rwthreads.py mirror-loop --tmux-server-pid $SERVER_PID"*) n=$((n + 1)) ;; esac
  done < <(/bin/ps axww -o command= 2>/dev/null)
  printf '%s\n' "$n"
}
loops_is() { [ "$(loops)" = "$1" ]; }
ssh_calls() { wc -l <"$FAKE_SSH_LOG" | tr -d ' '; }
for body in '"mode": "off", "authority": "fakeworker"' '"mode": "control", "authority": "fakeworker"' ''; do
  label="${body:-no thread_mirroring block}"
  threads_config "$body"
  : >"$FAKE_SSH_LOG"
  bash "$LAUNCH"
  eq "launcher ($label): exits 0" "$?" "0"
  sleep 0.3
  eq "launcher ($label): no mirror loop" "$(loops)" "0"
  eq "launcher ($label): no ssh call" "$(ssh_calls)" "0"
  check "launcher ($label): no v2 state created" test ! -e "$L_STATE"
done
for mode in off control; do
  threads_config "\"mode\": \"$mode\", \"authority\": \"fakeworker\""
  "$RW" threads mirror-loop --once >/dev/null 2>&1
  eq "mirror-loop --once in $mode exits 7" "$?" "7"
  "$RW" threads prune-mirrors --json >/dev/null 2>&1
  eq "prune-mirrors in $mode exits 7" "$?" "7"
  check "$mode: nothing created" test ! -e "$L_STATE"
done
threads_config "\"mode\": \"shadow\", \"authority\": \"fakeworker\", \"recent_days\": 30, \"on_status\": [\"$SANDBOX/hook.sh\"], \"on_status_timeout_seconds\": 2"

# The loop checks its tmux server's pid whenever it wakes and at least once
# per safety interval, so these loops get a 3 s safety pass.
export RW_THREADS_MIRROR_SAFETY_SECONDS=3
bash "$LAUNCH"
check "launcher (shadow, laptop): one mirror loop starts" wait_for 8 loops_is 1
check "launcher (shadow): pid file written" wait_for 5 test -s "$LSTATE_LOOP/pid"
LP="$(loop_pid "$LSTATE_LOOP")"
check "launcher (shadow): the pid file names the loop" alive "$LP"
eq "launcher (shadow): the loop records its tmux server" "$(cat "$LSTATE_LOOP/tmux-server-pid")" "$SERVER_PID"
bash "$LAUNCH"
bash "$LAUNCH"
bash "$TMUX_PLUGIN"
sleep 1
eq "reload x3: still exactly one mirror loop" "$(loops)" "1"
eq "reload x3: the original loop is the one running" "$(loop_pid "$LSTATE_LOOP")" "$LP"
"$RW" threads mirror-loop --tmux-server-pid "$SERVER_PID" &
SECOND=$!
check "a second instance exits at once" wait_for 5 dead "$SECOND"
wait "$SECOND"
eq "...with exit 0" "$?" "0"
eq "...and the first loop is untouched" "$(loops)/$(loop_pid "$LSTATE_LOOP")" "1/$LP"
"$RW" threads mirror-loop --once >/dev/null 2>&1
eq "--once while a loop runs: exits 0 (same guard)" "$?" "0"

kill "$LP"
check "a killed loop is gone" wait_for 5 loops_is 0
bash "$LAUNCH"
check "after the loop died, the next load starts one" wait_for 8 loops_is 1
LP="$(loop_pid "$LSTATE_LOOP")"

# the loop exits when its tmux server is gone (checked whenever it wakes, and
# the safety pass is the longest it sleeps)
kill "$SERVER_PID"
check "the loop exits when the tmux server pid is gone (within the safety interval)" wait_for 8 loops_is 0
check "...and removes its pid file" test ! -e "$LSTATE_LOOP/pid"
sleep 600 &
SERVER_PID=$!
disown "$SERVER_PID"
export FAKE_TMUX_SERVER="$SERVER_PID:1700000000"

# a new tmux server takes the loop over at once: the new instance wakes the old
# loop (which blocks in select) so it sees its server is gone and lets go
export RW_THREADS_MIRROR_SAFETY_SECONDS=600 # a loop that would not notice for 10 minutes
bash "$LAUNCH"
check "takeover: a loop for the new server starts" wait_for 8 loops_is 1
OLD_SERVER="$SERVER_PID"
OLD_LOOP="$(loop_pid "$LSTATE_LOOP")"
kill "$OLD_SERVER"
sleep 600 &
SERVER_PID=$!
disown "$SERVER_PID"
export FAKE_TMUX_SERVER="$SERVER_PID:1700000000"
"$RW" threads mirror-loop --tmux-server-pid "$SERVER_PID" >/dev/null 2>&1 &
check "takeover: the old loop (600 s safety) lets go as soon as the new instance wakes it" wait_for 8 dead "$OLD_LOOP"
check "takeover: the new instance holds the lock under the new server pid" wait_for 8 bash -c '[ "$(cat "$1/tmux-server-pid" 2>/dev/null)" = "$2" ] && [ "$(cat "$1/pid" 2>/dev/null)" != "$3" ]' _ "$LSTATE_LOOP" "$SERVER_PID" "$OLD_LOOP"
kill "$(loop_pid "$LSTATE_LOOP")" 2>/dev/null
check "takeover: the new loop is stopped" wait_for 6 loops_is 0
export RW_THREADS_MIRROR_SAFETY_SECONDS=3

# the authority host runs one too (no client)
: >"$FAKE_SSH_LOG"
RW_THREADS_HOST=fakeworker bash "$LAUNCH"
check "launcher (shadow, authority): a mirror loop starts as well" wait_for 8 loops_is 1
sleep 0.5
eq "launcher (shadow, authority): no ssh call (it reads its own store)" "$(ssh_calls)" "0"
bash "$LAUNCH"
sleep 0.5
eq "launcher: a second load on the same namespace keeps one" "$(loops)" "1"
kill "$SERVER_PID"
check "authority loop exits with its tmux server" wait_for 8 loops_is 0
SERVER_PID=""
FAKE_TMUX_SERVER="4242:1700000000"
export FAKE_TMUX_SERVER
# the laptop client the launcher also started is gone with the server
kill "$(cat "$L_STATE/client/pid" 2>/dev/null)" 2>/dev/null # the W7 client notices the server within a heartbeat; do not wait
sleep 0.5
rm -f "$L_STATE/feed.json" # the client wrote it before there were any threads
unset RW_THREADS_MIRROR_SAFETY_SECONDS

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
LPROJ_ABS="$(cd "$LPROJ" && pwd -P)"
check "setup: nothing hooked yet" test ! -s "$HOOK_LOG"

# A public one-shot watch that must stay blocked through every generation commit.
"$AUTH" threads watch "$T1" --until awaiting,done >"$SANDBOX/watch.out" 2>"$SANDBOX/watch.err" &
WATCH_PID=$!
WPIDS+=("$WATCH_PID")
waiters() { find "$A_DIR/waiters" -type p 2>/dev/null | wc -l | tr -d ' '; }
waiters_is() { [ "$(waiters)" = "$1" ]; }
hook_bytes() { [ -f "$HOOK_LOG" ] && wc -c <"$HOOK_LOG" | tr -d ' ' || echo 0; }
check "setup: the public watch is blocked on its FIFO" wait_for 5 waiters_is 1

# ============================================================================
# event-driven passes (P2-P06 as amended 2026-11-28). Every loop below has a
# 600 s safety pass unless a case says otherwise, so only an event (or the
# case's own timer) can promote anything.
# ============================================================================
BASE=(RW_THREADS_MIRROR_SAFETY_SECONDS=600 RW_THREADS_MIRROR_COALESCE_SECONDS=0.3 RW_THREADS_MIRROR_ARCHIVE_RETRY_SECONDS=600)
KICKS="$LSTATE_LOOP/kicks"
now_s() { /usr/bin/python3 -c 'import time; print("%.3f" % time.time())'; }
span() { /usr/bin/python3 -c 'import sys; print("%.2f" % (float(sys.argv[2]) - float(sys.argv[1])))' "$1" "$2"; }
cpu_cs() { # centiseconds of CPU time a process has used so far
  ps -o time= -p "$1" 2>/dev/null | /usr/bin/python3 -c '
import sys
t = sys.stdin.read().strip()
m, s = t.split(":")
print(int(round((int(m) * 60 + float(s)) * 100)))'
}
cur_changed() { [ "$(cur_gid "$1")" != "$2" ]; }
both_changed() { cur_changed "$CONV1" "$GC" && cur_changed "$ROOT1" "$GS"; }
none_changed() { ! cur_changed "$CONV1" "$GC" && ! cur_changed "$ROOT1" "$GS"; }
note_gens() { GC="$(cur_gid "$CONV1")"; GS="$(cur_gid "$ROOT1")"; }
edit_both() { # a transcript line and a source edit: what a turn leaves behind
  printf '{"type":"user","sessionId":"%s","cwd":"%s","message":"%s"}\n' "$S1" "$LPROJ" "$1" >>"$CFILE1"
  printf '%s\n' "$1" >>"$LPROJ/base.txt"
}
# status.json of a loop that already ran is still there: it counts only when it is this loop's
passes_ge() { [ "$(jq -r .pid "$LSTATE_LOOP/status.json" 2>/dev/null)" = "$(loop_pid "$LSTATE_LOOP")" ] && status_ge "$LSTATE_LOOP" .passes "$1"; }
both_present() { [ -s "$CONV1/current.json" ] && [ -s "$ROOT1/current.json" ]; }
trig_ge() { status_ge "$LSTATE_LOOP" ".triggers.$1" "$2"; }
archive_done() { [ "$(jq -r .archive_done "$LSTATE_LOOP/status.json" 2>/dev/null)" = true ]; }
lag_under() { /usr/bin/python3 -c 'import sys; sys.exit(0 if float(sys.argv[1]) <= float(sys.argv[2]) else 1)' "$1" "$2"; }

# --- a kick is one small file; nothing else is created, nothing runs ---------------
KS="$SANDBOX/kick-state"
THREAD_MIRROR_STATE_DIR="$KS" "$RW" threads mirror-kick --thread "$T1" --reason status
eq "kick: mirror-kick exits 0 with no loop running" "$?" "0"
eq "kick: exactly one request file" "$(find "$KS" -type f | wc -l | tr -d ' ')" "1"
check "kick: it is named <time_ns>-status-<thread>.kick" bash -c 'find "$1" -type f | grep -Eq "/[0-9]{19,20}-status-$2\.kick$"' _ "$KS" "$T1"
eq "kick: only mirror-loop/kicks was created" "$(cd "$KS" && find . -type d | sort | paste -sd, -)" ".,./mirror-loop,./mirror-loop/kicks"
eq "kick: the request names the reason and the thread" "$(jq -c '[.reason,.threads]' "$KS"/mirror-loop/kicks/*.kick)" "[\"status\",[\"$T1\"]]"
eq "kick: the kicks directory is private" "$(mode_of "$KS/mirror-loop/kicks")" "700"
eq "kick: the request file is private" "$(mode_of "$KS"/mirror-loop/kicks/*.kick)" "600"
THREAD_MIRROR_STATE_DIR="$KS" "$RW" threads mirror-kick --thread not-a-thread >/dev/null 2>&1
eq "kick: a bad thread id is a usage error (64)" "$?" "64"
THREAD_MIRROR_STATE_DIR="$KS" "$RW" threads mirror-kick --reason 'Bad Reason' >/dev/null 2>&1
eq "kick: a bad reason is a usage error (64)" "$?" "64"
eq "kick: ...and neither wrote a request" "$(find "$KS" -type f | wc -l | tr -d ' ')" "1"
THREAD_MIRROR_STATE_DIR=/dev/null/state "$RW" threads mirror-kick --reason handoff >/dev/null 2>&1
eq "kick: an unwritable state directory still exits 0 (never raises)" "$?" "0"
for i in $(seq 1 255); do : >"$KS/mirror-loop/kicks/00000000000000000001-status-all-$i.kick"; done
THREAD_MIRROR_STATE_DIR="$KS" "$RW" threads mirror-kick --reason status
THREAD_MIRROR_STATE_DIR="$KS" "$RW" threads mirror-kick --reason status
check "kick: at 256 requests the next ones collapse into one overflow request" test "$(find "$KS/mirror-loop/kicks" -type f | wc -l | tr -d ' ')" = 257 -a -f "$KS/mirror-loop/kicks/overflow-all.kick"
eq "kick: the overflow request asks for a full pass" "$(jq -c '[.reason,.threads]' "$KS/mirror-loop/kicks/overflow-all.kick")" '["safety",null]'
check "kick: no waiters directory is invented for a loop that is not running" test ! -e "$KS/mirror-loop/waiters"
/bin/rm -rf "$KS"

# --- leftover requests are consumed at start; an idle loop blocks -------------------
"$RW" threads mirror-kick --thread "$T1" --reason status
eq "start: a request left with no loop running" "$(find "$KICKS" -type f -name '*.kick' | wc -l | tr -d ' ')" "1"
start_loop laptop "${BASE[@]}"
check "start: the first conversation and source generations appear" wait_for 30 both_present
check "start: the first pass finishes" wait_for 20 passes_ge 1
check "start: the leftover request was consumed" wait_for 10 empty_or_absent "$KICKS"
check "start: it counted as a status trigger" wait_for 10 trig_ge status 1
check "start: the archive seed is finished (nothing else is scheduled)" wait_for 30 archive_done
LOOP1="$(loop_pid "$LSTATE_LOOP")"
eq "start: one conversation generation, one source generation, current set" "$(ngen "$CONV1")/$(ngen "$ROOT1")/$(test -f "$CONV1/current.json" && test -f "$ROOT1/current.json" && echo ptr)" "1/1/ptr"
check "start: the loop holds one waiter FIFO" test "$(find "$LSTATE_LOOP/waiters" -type p | wc -l | tr -d ' ')" = 1
PASSES0="$(jq -r .passes "$LSTATE_LOOP/status.json")"
CPU0="$(cpu_cs "$LOOP1")"
sleep 4
CPU1="$(cpu_cs "$LOOP1")"
printf '     idle loop: %s cs of CPU over 4 s, passes %s -> %s\n' "$((CPU1 - CPU0))" "$PASSES0" "$(jq -r .passes "$LSTATE_LOOP/status.json")"
check "idle: no CPU growth while it blocks (at most 3 cs in 4 s)" test "$((CPU1 - CPU0))" -le 3
eq "idle: no pass ran" "$(jq -r .passes "$LSTATE_LOOP/status.json")" "$PASSES0"
eq "idle: no churn, no new generation" "$(ngen "$CONV1")/$(ngen "$ROOT1")" "1/1"

# --- a status kick promotes both channels without any interval ---------------------
note_gens
edit_both "turn-ended-1"
sleep 1.5
check "status: with no kick, a change waits (600 s safety pass)" none_changed
T0="$(now_s)"
"$RW" threads mirror-kick --thread "$T1" --reason status
check "status: the kick promotes the conversation and the source" wait_for 15 both_changed
T1S="$(now_s)"
LAG_K="$(span "$T0" "$T1S")"
printf '     measured kick -> conversation and source promoted: %s s (coalesce 0.3 s)\n' "$LAG_K"
check "status: ...within a few seconds" lag_under "$LAG_K" 8
check "status: the promoted conversation is the transcript, byte for byte" cmp -s "$CONV1/generations/$(cur_gid "$CONV1")/session.jsonl" "$CFILE1"
auth_rw materialize-source "$RID1" --dest "$SANDBOX/recon-1" >/dev/null 2>&1
eq "status: the promoted source generation holds the edit" "$(tail -n1 "$SANDBOX/recon-1/base.txt" 2>/dev/null)" "turn-ended-1"
check "status: counted" trig_ge status 2
check "status: last_pass names its reason and a duration" bash -c 'jq -e ".last_pass.reasons == [\"status\"] and (.last_pass.seconds | type == \"number\")" "$1" >/dev/null' _ "$LSTATE_LOOP/status.json"
printf '     status pass took %s s\n' "$(jq -r .last_pass.seconds "$LSTATE_LOOP/status.json")"
# bursts merge: three kicks inside the coalesce window are one pass
P1="$(jq -r .passes "$LSTATE_LOOP/status.json")"
for i in 1 2 3; do "$RW" threads mirror-kick --thread "$T1" --reason status; done
check "status: a burst of kicks is consumed" wait_for 10 empty_or_absent "$KICKS"
check "status: ...and ran" wait_for 10 passes_ge "$((P1 + 1))"
sleep 0.5
check "status: ...as at most two passes (the window merges back-to-back events)" test "$(jq -r .passes "$LSTATE_LOOP/status.json")" -le "$((P1 + 2))"

# --- the real path: a committed status event from process-spool kicks the loop -----
note_gens
edit_both "turn-started-2"
sleep 1
check "spool: a change waits until an event" none_changed
raw_claude "$L_STATE" UserPromptSubmit "$S1" "$LPROJ" "{\"transcript_path\":\"$CFILE1\"}"
T0="$(now_s)"
laptop_rw process-spool
check "spool: a committed status event promotes the thread's mirror" wait_for 15 both_changed
LAG_P="$(span "$T0" "$(now_s)")"
printf '     measured process-spool (turn start) -> both promoted: %s s\n' "$LAG_P"
check "spool: ...within a few seconds" lag_under "$LAG_P" 8
eq "spool: the journal holds the event itself and nothing from any generation or kick" "$(journal_count)" "1"
stop_loop "$LSTATE_LOOP"

# --- no kick: nothing until the safety pass, then the safety pass promotes it -----
note_gens
SAFE=8
start_loop laptop RW_THREADS_MIRROR_SAFETY_SECONDS=$SAFE RW_THREADS_MIRROR_COALESCE_SECONDS=0.3 RW_THREADS_MIRROR_ARCHIVE_RETRY_SECONDS=600
check "safety: the first pass finishes" wait_for 20 passes_ge 1
T0="$(now_s)"
edit_both "outside-any-turn"
sleep 3
check "safety: a change outside any turn is not promoted by a quiet loop (3 s in)" none_changed
check "safety: the safety pass promotes it" wait_for 20 both_changed
LAG_SF="$(span "$T0" "$(now_s)")"
printf '     measured change with no event -> promoted by the safety pass: %s s (safety %s s)\n' "$LAG_SF" "$SAFE"
check "safety: ...and within one interval plus a pass" lag_under "$LAG_SF" "$((SAFE + 8))"
check "safety: counted" trig_ge safety 1
stop_loop "$LSTATE_LOOP"

# --- sleep and wake from a (fake) power listener -----------------------------------
POWER="$SANDBOX/power.events"
: >"$POWER"
note_gens
start_loop laptop "${BASE[@]}" "RW_THREADS_POWER_EVENTS_CMD=tail -n 0 -f $POWER" RW_THREADS_MIRROR_WAKE_DEDUP_SECONDS=0
check "power: the listener runs" wait_for 15 bash -c '[ "$(jq -r .power.state "$1/status.json" 2>/dev/null)" = running ]' _ "$LSTATE_LOOP"
check "power: the first pass finishes" wait_for 20 passes_ge 1
note_gens
edit_both "before-sleep"
sleep 1
check "power: nothing moves before the event" none_changed
T0="$(now_s)"
echo sleep >>"$POWER"
check "power: a sleep line runs one pass at once (conversation and source)" wait_for 15 both_changed
LAG_SL="$(span "$T0" "$(now_s)")"
printf '     measured sleep line -> both promoted: %s s\n' "$LAG_SL"
check "power: ...within a few seconds" lag_under "$LAG_SL" 8
check "power: the sleep is counted and logged" bash -c 'jq -e ".triggers.sleep == 1 and .power.sleeps == 1 and .power.last_event == \"sleep\"" "$1/status.json" >/dev/null && grep -q "power: sleep" "$1/log"' _ "$LSTATE_LOOP"
# wake: reconcile (an orphaned staging directory of a dead process goes) and a full pass
mkdir -p "$L_STATE/mirrors/staging/conversation-$T1-999999-deadbeef"
note_gens
edit_both "after-wake"
sleep 1
check "power: nothing moves before the wake line" none_changed
echo wake >>"$POWER"
check "power: a wake line runs reconcile and a full pass" wait_for 15 both_changed
check "power: ...the dead process's staging directory was reconciled away" test ! -e "$L_STATE/mirrors/staging/conversation-$T1-999999-deadbeef"
check "power: the wake is counted and logged" bash -c 'jq -e ".triggers.wake == 1 and .power.wakes == 1" "$1/status.json" >/dev/null && grep -q "power: wake" "$1/log"' _ "$LSTATE_LOOP"
LOOP_PW="$(loop_pid "$LSTATE_LOOP")"
check "power: the listener child exists while the loop runs" bash -c '[ "$(/bin/ps axww -o command= | grep -c "[t]ail -n 0 -f $1")" -ge 1 ]' _ "$POWER"
stop_loop "$LSTATE_LOOP"
check "power: the listener child exits with the loop" wait_for 6 bash -c '[ "$(/bin/ps axww -o command= | grep -c "[t]ail -n 0 -f $1")" = 0 ]' _ "$POWER"
# a listener that dies is restarted later; a listener that cannot start does no harm
note_gens
start_loop laptop "${BASE[@]}" "RW_THREADS_POWER_EVENTS_CMD=exit 3" RW_THREADS_MIRROR_POWER_RETRY_SECONDS=1
check "power: a listener that exits is noticed" wait_for 15 bash -c '[ "$(jq -r .power.starts "$1/status.json" 2>/dev/null)" -ge 2 ] 2>/dev/null' _ "$LSTATE_LOOP"
check "power: ...and restarted (it never blocked the loop)" loop_up "$LSTATE_LOOP"
stop_loop "$LSTATE_LOOP"

# --- the real listener script (JXA): starts, ticks, reports sleep/wake, dies with its pipe ---
if [ "$(uname)" = Darwin ] && [ -x /usr/bin/osascript ]; then
  JXA="/usr/bin/osascript -l JavaScript $RW_PLUGIN/libexec/threads/power-events.js"
  note_gens
  start_loop laptop "${BASE[@]}" "RW_THREADS_POWER_EVENTS_CMD=$JXA" RW_POWER_EVENTS_SELFTEST=1 RW_POWER_EVENTS_TICK_SECONDS=1
  check "jxa: power-events.js posted sleep and wake to itself and the loop saw both" wait_for 25 bash -c 'jq -e ".power.sleeps >= 1 and .power.wakes >= 1 and .power.ticks >= 1" "$1/status.json" >/dev/null' _ "$LSTATE_LOOP"
  stop_loop "$LSTATE_LOOP"
  check "jxa: the script exits with the loop" wait_for 8 bash -c '[ "$(/bin/ps axww -o command= | grep -c "[p]ower-events.js")" = 0 ]'
  # the default (no command set) on a non-authority darwin host is the same script; not on the authority
  (
    unset RW_THREADS_POWER_EVENTS_CMD
    for kv in "${BASE[@]}"; do export "$kv"; done
    "$RW" threads mirror-loop >/dev/null 2>&1 &
    "$AUTH" threads mirror-loop >/dev/null 2>&1 &
  )
  default_running() { [ "$(jq -r .power.state "$LSTATE_LOOP/status.json" 2>/dev/null)" = running ] && alive "$(jq -r .power.pid "$LSTATE_LOOP/status.json")"; }
  check "jxa: with no command set, the laptop loop starts power-events.js" wait_for 20 default_running
  LPW="$(jq -r .power.pid "$LSTATE_LOOP/status.json")"
  check "jxa: ...it is osascript running the script" bash -c '/bin/ps -o command= -p "$1" | grep -q "osascript -l JavaScript .*power-events.js"' _ "$LPW"
  check "jxa: the authority's loop runs without one" wait_for 20 bash -c '[ "$(jq -r .power.state "$1/status.json" 2>/dev/null)" = disabled ]' _ "$ASTATE_LOOP"
  stop_loop "$LSTATE_LOOP"
  stop_loop "$ASTATE_LOOP"
  check "jxa: the default listener exits with its loop" wait_for 8 dead "$LPW"
fi

# --- wake by clock jump (no listener, or a listener that missed it) ----------------
SKEW="$SANDBOX/clock-skew"
echo 0 >"$SKEW"
note_gens
start_loop laptop "${BASE[@]}" "RW_THREADS_MIRROR_CLOCK_SKEW_FILE=$SKEW" RW_THREADS_MIRROR_CLOCK_JUMP_SECONDS=30
check "clock: the first pass finishes" wait_for 20 passes_ge 1
note_gens
edit_both "slept-through"
mkdir -p "$L_STATE/mirrors/staging/root-$RID1-999998-deadbeef"
echo 120 >"$SKEW" # wall time jumped 120 s ahead of monotonic time
"$RW" threads mirror-kick --reason feed # only wakes the loop and pulls; it promotes nothing of ours
check "clock: a jump ahead of monotonic time runs a wake pass (reconcile and full)" wait_for 15 both_changed
check "clock: ...counted as a wake and logged with its cause" bash -c 'jq -e ".triggers.wake == 1" "$1/status.json" >/dev/null && grep -q "power: wake (clock)" "$1/log"' _ "$LSTATE_LOOP"
check "clock: ...reconcile ran" test ! -e "$L_STATE/mirrors/staging/root-$RID1-999998-deadbeef"
eq "clock: a small drift is not a wake" "$(echo 125 >"$SKEW"; "$RW" threads mirror-kick --reason feed; sleep 1.5; jq -r .triggers.wake "$LSTATE_LOOP/status.json")" "1"
stop_loop "$LSTATE_LOOP"

# --- feed: a new control revision on the laptop makes the loop pull ---------------
# (the laptop client and the authority's loop run for real; both loops have a 600 s safety pass)
slug() { printf '%s' "$1" | sed 's/[^A-Za-z0-9]/-/g'; }
APROJ="$AHOME/Developer/pi-proj"
p2_git_repo "$APROJ"
git -C "$APROJ" remote add origin https://example.invalid/pi-proj.git
APROJ="$(cd "$APROJ" && pwd -P)"
PS=01aaaaaa-0000-7000-8000-0000000000f1
PDIR="$AHOME/.pi/agent/sessions/--$(slug "${APROJ#/}")--"
PFILE="$PDIR/2026-11-01T10-00-00-000Z_$PS.jsonl"
mkdir -p "$PDIR"
printf '{"type":"session","version":3,"id":"%s","timestamp":"2026-11-01T10:00:00.000Z","cwd":"%s"}\n{"type":"message","n":"one"}\n' "$PS" "$APROJ" >"$PFILE"
export RW_THREADS_CLIENT_BACKOFF_MIN=0.2 RW_THREADS_CLIENT_BACKOFF_MAX=1
start_loop laptop "${BASE[@]}"
"$RW" threads client >/dev/null 2>&1 &
CLIENT_BG=$!
WPIDS+=("$CLIENT_BG")
check "feed: the client is up and the loop has run its first pass" wait_for 20 passes_ge 1
check "feed: the client's first snapshot kicked the loop" wait_for 20 trig_ge feed 1
FEED0="$(jq -r .triggers.feed "$LSTATE_LOOP/status.json")"
extra="{\"root\":\"Developer/pi-proj\",\"transcript_path\":\"$PFILE\"}"
res="$(ingest_auth "$(evt_json bind fakeworker pi "$PS" "" "" "$extra")")"
T2="$(jq -r .thread_id <<<"$res")"
ingest_auth "$(evt_json status fakeworker pi "$PS" working "" "$extra")" >/dev/null
RID2="$(jq -r .root_id "$A_DIR/threads/$T2.json")"
check "feed: a new revision on the authority kicks the laptop loop again" wait_for 20 trig_ge feed "$((FEED0 + 1))"
sleep 1 # the status event's hook runs detached
JSUMX="$(journal_sum)"
HOOKX="$(hook_bytes)"
LCONV2="$L_STATE/mirrors/conversations/$T2"
LROOT2="$L_STATE/mirrors/roots/$RID2"
check "feed: nothing to pull yet (the authority holds no generation of the pi thread)" test ! -e "$LCONV2/current.json"
start_loop auth "${BASE[@]}"
T0="$(now_s)"
check "feed: the authority's loop promotes the pi thread's generations" wait_for 30 test -s "$A_STATE/mirrors/conversations/$T2/current.json" -a -s "$A_STATE/mirrors/roots/$RID2/current.json"
check "feed: the laptop pulled both generations by the feed kick, long before any safety pass" wait_for 30 test -s "$LCONV2/current.json" -a -s "$LROOT2/current.json"
LAG_FD="$(span "$T0" "$(now_s)")"
printf '     measured authority loop start -> laptop pulled both generations: %s s\n' "$LAG_FD"
eq "feed: no safety pass ran on the laptop (600 s interval)" "$(jq -r .triggers.safety "$LSTATE_LOOP/status.json")" "0"
eq "feed: the laptop holds the authority's current generations" "$(jq -r .generation_id "$LCONV2/current.json")/$(jq -r .generation_id "$LROOT2/current.json")" "$(jq -r .generation_id "$A_STATE/mirrors/conversations/$T2/current.json")/$(jq -r .generation_id "$A_STATE/mirrors/roots/$RID2/current.json")"
# a newer authority generation arrives with the next revision
G_OLD="$(jq -r .generation_id "$LCONV2/current.json")"
printf '{"type":"message","n":"two"}\n' >>"$PFILE"
auth_rw mirror-kick --thread "$T2" --reason status
conv2_changed() { [ "$(jq -r .generation_id "$LCONV2/current.json" 2>/dev/null)" != "$G_OLD" ]; }
T0="$(now_s)"
check "feed: a newer authority generation reaches the laptop through the feed kick" wait_for 30 conv2_changed
printf '     measured authority status kick -> laptop pulled the newer conversation: %s s\n' "$(span "$T0" "$(now_s)")"
eq "feed: still no safety pass on the laptop" "$(jq -r .triggers.safety "$LSTATE_LOOP/status.json")" "0"
stop_loop "$LSTATE_LOOP"
stop_loop "$ASTATE_LOOP"
kill "$CLIENT_BG" 2>/dev/null
kill "$(cat "$L_STATE/client/pid" 2>/dev/null)" 2>/dev/null

# --- generation commits and kicks wake nothing public -------------------------------
eq "no journal line was written by any generation, pull or kick" "$(journal_sum)" "$JSUMX"
eq "no on-status hook ran for them" "$(hook_bytes)" "$HOOKX"
check "the public one-shot watch is still blocked" alive "$WATCH_PID"
eq "...and nothing was printed" "$(wc -c <"$SANDBOX/watch.out" | tr -d ' ')" "0"
eq "...with its waiter FIFO still registered" "$(waiters)" "1"

# ============================================================================
# the public watch: blocked through all of it, then the real event, byte for byte
# ============================================================================
eq "generation commits never wrote the journal" "$(journal_sum)" "$JSUMX"
eq "generation commits never ran the on-status hook" "$(hook_bytes)" "$HOOKX"
check "the public one-shot watch is still blocked after every generation commit" alive "$WATCH_PID"
eq "...with nothing printed" "$(wc -c <"$SANDBOX/watch.out" | tr -d ' ')" "0"
eq "...and its waiter FIFO registered" "$(waiters)" "1"
J_BASE="$(journal_count)"
ingest_auth "$(evt_json status laptop claude "$S1" "done" "all done")" >/dev/null
check "the real status event releases the watch" wait_for 8 dead "$WATCH_PID"
wait "$WATCH_PID"
eq "...with exit 0" "$?" "0"
eq "...printing the journal line byte for byte" "$(cat "$SANDBOX/watch.out")" "$(tail -n1 "$JOURNAL")"
hook_grew() { [ "$(hook_bytes)" -gt "$HOOKX" ]; }
check "...and only then the on-status hook ran" wait_for 5 hook_grew
eq "one status event, one journal line" "$(journal_count)" "$((J_BASE + 1))"

finish
