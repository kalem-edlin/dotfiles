#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
# shellcheck disable=SC2016 # bash -c bodies are deliberately single-quoted
# Thread mirroring P2, W6: the mirror loop (mirror_loop.py).
#   P2-P06  normal-connectivity lag with real time and small intervals
#           (conversation 1 s, source 2 s, settle 200 ms): a transcript append
#           and a source edit are promoted within interval + slack, a Watchman
#           settled event triggers an earlier source pass, a burst of edits
#           coalesces into one generation, a broken Watchman falls back to the
#           periodic pass. Measured lags are printed.
#   Also one loop per namespace, exit with the tmux server, the launcher
#   (shadow only, none in off/control, a reload never doubles it), and the
#   public one-shot `watch --until` staying blocked through every generation
#   commit (no journal line, no hook, no waiter wake) and returning the real
#   event byte for byte. P2-P07 (failures) is test_threads_mirror_faults.sh.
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

# the loop exits when its tmux server is gone (checked at least once a second)
kill "$SERVER_PID"
check "the loop exits when the tmux server pid is gone" wait_for 6 loops_is 0
check "...and removes its pid file" test ! -e "$LSTATE_LOOP/pid"
sleep 600 &
SERVER_PID=$!
disown "$SERVER_PID"
export FAKE_TMUX_SERVER="$SERVER_PID:1700000000"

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
check "authority loop exits with its tmux server" wait_for 6 loops_is 0
SERVER_PID=""
FAKE_TMUX_SERVER="4242:1700000000"
export FAKE_TMUX_SERVER
# the laptop client the launcher also started is gone with the server
kill "$(cat "$L_STATE/client/pid" 2>/dev/null)" 2>/dev/null # the W7 client notices the server within a heartbeat; do not wait
sleep 0.5
rm -f "$L_STATE/feed.json" # the client wrote it before there were any threads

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
JSUM0="$(journal_sum)"
check "setup: nothing hooked yet" test ! -s "$HOOK_LOG"

# A public one-shot watch that must stay blocked through every generation commit.
"$AUTH" threads watch "$T1" --until awaiting,done >"$SANDBOX/watch.out" 2>"$SANDBOX/watch.err" &
WATCH_PID=$!
WPIDS+=("$WATCH_PID")
waiters() { find "$A_DIR/waiters" -type p 2>/dev/null | wc -l | tr -d ' '; }
waiters_is() { [ "$(waiters)" = "$1" ]; }
check "setup: the public watch is blocked on its FIFO" wait_for 5 waiters_is 1

# ============================================================================
# P2-P06: lag with real time, no Watchman
# ============================================================================
start_loop laptop "${FAST[@]}" "${NOWM[@]}"
both_present() { [ "$(ngen "$CONV1")" -ge 1 ] && [ "$(ngen "$ROOT1")" -ge 1 ]; }
check "P06: the first conversation and source generations appear" wait_for 20 both_present
check "P06: one loop for this namespace" loop_up "$LSTATE_LOOP"
LOOP1="$(loop_pid "$LSTATE_LOOP")"
eq "P06: one conversation generation, one source generation, current set" "$(ngen "$CONV1")/$(ngen "$ROOT1")/$(test -f "$CONV1/current.json" && test -f "$ROOT1/current.json" && echo ptr)" "1/1/ptr"
sleep 2.2
eq "P06: an idle thread makes no new generations (no churn)" "$(ngen "$CONV1")/$(ngen "$ROOT1")" "1/1"

LAG_C="$(append_lag "$CFILE1" "$(printf '{"type":"user","sessionId":"%s","cwd":"%s","message":"third"}\n' "$S1" "$LPROJ")"$'\n' "$CONV1/generations" 8)"
printf '     measured conversation lag: %s s (interval 1 s)\n' "$LAG_C"
check "P06: a transcript append is promoted within conv interval + slack" bash -c '[ "$1" != timeout ] && /usr/bin/python3 -c "import sys; sys.exit(0 if float(sys.argv[1]) <= 4 else 1)" "$1"' _ "$LAG_C"
check "P06: the promoted conversation is the transcript, byte for byte" cmp -s "$CONV1/generations/$(cur_gid "$CONV1")/session.jsonl" "$CFILE1"
LAG_S="$(append_lag "$LPROJ/base.txt" "edited-by-agent
" "$ROOT1/generations" 10)"
printf '     measured source lag: %s s (interval 2 s)\n' "$LAG_S"
check "P06: a source edit is promoted within source interval + slack" bash -c '[ "$1" != timeout ] && /usr/bin/python3 -c "import sys; sys.exit(0 if float(sys.argv[1]) <= 5 else 1)" "$1"' _ "$LAG_S"
auth_rw materialize-source "$RID1" --dest "$SANDBOX/recon-1" >/dev/null 2>&1
eq "P06: the promoted source generation holds the edit" "$(tail -n1 "$SANDBOX/recon-1/base.txt" 2>/dev/null)" "edited-by-agent"
check "P06: the loop is still the same process" test "$(loop_pid "$LSTATE_LOOP")" = "$LOOP1"
eq "P06: status.json reports the periodic fallback (no watchman)" "$(jq -r .watch.mode "$LSTATE_LOOP/status.json")" "periodic"

# --- generation commits wake nothing public -------------------------------------------
eq "no journal line was written by any generation" "$(journal_sum)" "$JSUM0"
check "no on-status hook ran" test ! -s "$HOOK_LOG"
check "the public one-shot watch is still blocked" alive "$WATCH_PID"
eq "...and nothing was printed" "$(wc -c <"$SANDBOX/watch.out" | tr -d ' ')" "0"
eq "...with its waiter FIFO still registered" "$(waiters)" "1"
stop_loop "$LSTATE_LOOP"

# ============================================================================
# P2-P06: Watchman settle events, coalescing, fallback
# ============================================================================
SLOW=(RW_THREADS_MIRROR_CONV_SECONDS=30 RW_THREADS_MIRROR_SOURCE_SECONDS=30 RW_THREADS_MIRROR_SETTLE_MS=200)
: >"$FAKE_WATCHMAN_LOG"
start_loop laptop "${SLOW[@]}"
check "watchman: the loop watches the root" wait_for 15 status_ge "$LSTATE_LOOP" '.watch.roots' 1
eq "watchman: status.json says watchman" "$(jq -r .watch.mode "$LSTATE_LOOP/status.json")" "watchman"
check "watchman: one subscribe with the settle from the env" wait_for 10 grep -q '"settle": 200' "$FAKE_WATCHMAN_LOG"
check "watchman: subscribe is for the root" wait_for 10 grep -q "subscribe \\[\"subscribe\", \"$LPROJ_ABS\"" "$FAKE_WATCHMAN_LOG"
check "watchman: .git is ignored in the expression" wait_for 10 grep -q '"dirname", ".git"' "$FAKE_WATCHMAN_LOG"
check "watchman: heavy dirs are ignored too" wait_for 10 grep -q '"dirname", "node_modules"' "$FAKE_WATCHMAN_LOG"
check "watchman: the persistent form is used" grep -q -- '--persistent --server-encoding=json --output-encoding=json -j' "$FAKE_WATCHMAN_LOG"
G0="$(ngen "$ROOT1")"
echo quiet-edit >>"$LPROJ/base.txt"
sleep 1.6
eq "watchman: an edit with no event waits for the 30 s pass" "$(ngen "$ROOT1")" "$G0"
t0="$(/usr/bin/python3 -c 'import time; print(time.time())')"
p2_watchman_event "$LPROJ_ABS" base.txt
check "watchman: a settled event triggers an earlier source pass" wait_for 8 gen_gt "$ROOT1" "$G0"
t1="$(/usr/bin/python3 -c 'import time; print(time.time())')"
printf '     measured watchman-triggered source lag: %s s (periodic interval 30 s)\n' "$(/usr/bin/python3 -c 'import sys; print("%.2f" % (float(sys.argv[2]) - float(sys.argv[1])))' "$t0" "$t1")"
check "watchman: promoted generation holds the edit" bash -c 'cd "$1" && git status --porcelain | grep -q base.txt' _ "$LPROJ"
G1="$(ngen "$ROOT1")"
FIRST_CREATED="$(jq -r .created_at "$ROOT1/generations/$(cur_gid "$ROOT1")/generation.json")"
# a burst of edits is one generation
for i in 1 2 3 4 5 6 7 8 9 10; do echo "burst-$i" >>"$LPROJ/base.txt"; done
p2_watchman_event "$LPROJ_ABS" base.txt
check "watchman: a burst of edits is promoted" wait_for 8 gen_gt "$ROOT1" "$G1"
sleep 2.5
eq "watchman: ... as exactly one generation" "$(ngen "$ROOT1")" "$((G1 + 1))"
SECOND_CREATED="$(jq -r .created_at "$ROOT1/generations/$(cur_gid "$ROOT1")/generation.json")"
gap="$(/usr/bin/python3 - "$FIRST_CREATED" "$SECOND_CREATED" <<'PY'
import sys
from datetime import datetime
f = lambda s: datetime.strptime(s, "%Y-%m-%dT%H:%M:%S.%fZ").timestamp()
print("%.2f" % (f(sys.argv[2]) - f(sys.argv[1])))
PY
)"
printf '     gap between two event-triggered generations: %s s (minimum 2 s between passes)\n' "$gap"
check "watchman: early passes are no closer than the 2 s gap" lag_ok 1.5 "$gap"
# the baseline fresh-instance notification and an error change nothing
G2="$(ngen "$ROOT1")"
cat >"$FAKE_WATCHMAN_EVENTS/.t" <<EOF
$LPROJ_ABS
{"subscription":"rw-mirror","root":"$LPROJ_ABS","is_fresh_instance":true,"files":["a","b"]}
EOF
mv "$FAKE_WATCHMAN_EVENTS/.t" "$FAKE_WATCHMAN_EVENTS/fresh.evt"
echo fresh-edit >>"$LPROJ/base.txt"
sleep 1.5
eq "watchman: an is_fresh_instance notification does not trigger a pass" "$(ngen "$ROOT1")" "$G2"
check "watchman: the loop survived it" loop_up "$LSTATE_LOOP"
stop_loop "$LSTATE_LOOP"
check "watchman: the watchman child exits with the loop" wait_for 6 bash -c '[ -z "$(/bin/ps axww -o command= | grep "[w]atchman --persistent" | grep -F "$1")" ]' _ "$SANDBOX"

# a broken watchman: periodic pass carries on
start_loop laptop "${FAST[@]}" "RW_THREADS_WATCHMAN_BIN=$SANDBOX/bin/watchman-broken"
check "fallback: the loop runs" wait_for 10 loop_up "$LSTATE_LOOP"
LAG_F="$(append_lag "$LPROJ/base.txt" "after-broken-watchman
" "$ROOT1/generations" 10)"
printf '     measured source lag with a broken watchman: %s s (interval 2 s)\n' "$LAG_F"
check "fallback: the periodic pass still promotes" bash -c '[ "$1" != timeout ] && /usr/bin/python3 -c "import sys; sys.exit(0 if float(sys.argv[1]) <= 5 else 1)" "$1"' _ "$LAG_F"
check "fallback: the failure is counted, nothing else" wait_for 6 status_ge "$LSTATE_LOOP" '.watch.failures' 1
stop_loop "$LSTATE_LOOP"

# ============================================================================
# the public watch: blocked through all of it, then the real event, byte for byte
# ============================================================================
eq "generation commits never wrote the journal" "$(journal_sum)" "$JSUM0"
check "generation commits never ran the on-status hook" test ! -s "$HOOK_LOG"
check "the public one-shot watch is still blocked after every generation commit" alive "$WATCH_PID"
eq "...with nothing printed" "$(wc -c <"$SANDBOX/watch.out" | tr -d ' ')" "0"
eq "...and its waiter FIFO registered" "$(waiters)" "1"
ingest_auth "$(evt_json status laptop claude "$S1" "done" "all done")" >/dev/null
check "the real status event releases the watch" wait_for 8 dead "$WATCH_PID"
wait "$WATCH_PID"
eq "...with exit 0" "$?" "0"
eq "...printing the journal line byte for byte" "$(cat "$SANDBOX/watch.out")" "$(tail -n1 "$JOURNAL")"
check "...and only then the on-status hook ran" wait_for 5 test -s "$HOOK_LOG"
eq "one status event, one journal line" "$(journal_count)" "1"

finish
