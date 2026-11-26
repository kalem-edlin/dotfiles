#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
# shellcheck disable=SC2016 # bash -c bodies and jq programs are deliberately single-quoted
# Thread mirroring P2, W9: the real-host drill recorder (p2-drill.sh) run
# against the fake two hosts with small intervals (conversation 1 s, source 2 s).
#   snapshot  one JSON line with the whoami, the per-thread fields and the
#             local mirror facts, and nothing from transcripts or sources
#   lag       source (the script writes the marker, only with
#             --allow-write-marker, only on the controlling host),
#             conversation (non-interactive change command, and the
#             interactive enter-driven mode), timeouts recorded and reported
#   summary   per channel/label count, max, p95 and every error
# Stub tmux and fake ssh only.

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
threads_config "\"mode\": \"shadow\", \"authority\": \"fakeworker\", \"recent_days\": 30, \"client_heartbeat_seconds\": 0.5, \"on_status\": null, \"on_status_timeout_seconds\": 2"
export RW_THREADS_CLIENT_BACKOFF_MIN=0.2 RW_THREADS_CLIENT_BACKOFF_MAX=1

DRILL="$RW_TEST_DIR/p2-drill.sh"
LOGF="$SANDBOX/p2-drill.jsonl"
export P2_DRILL_RW="$RW" P2_DRILL_LOG="$LOGF" P2_DRILL_STATE_DIR="$L_STATE"
export P2_DRILL_POLL=0.2 P2_DRILL_GAP_MIN=0.1 P2_DRILL_GAP_MAX=0.5 P2_DRILL_TIMEOUT=30
unset P2_DRILL_NONINTERACTIVE P2_DRILL_CHANGE_CMD
drill() { bash "$DRILL" "$@"; }

LSERVER=""
ASERVER=""
cleanup() {
  local d p
  for d in "$LSTATE_LOOP" "$ASTATE_LOOP" "$L_STATE/client"; do
    p="$(loop_pid "$d")"
    [ -z "$p" ] || kill "$p" 2>/dev/null
  done
  for p in "$LSERVER" "$ASERVER"; do [ -z "$p" ] || kill "$p" 2>/dev/null; done
  rm -rf "$SANDBOX" 2>/dev/null || { sleep 1; rm -rf "$SANDBOX"; }
}
trap cleanup EXIT
lines_of() { [ -f "$1" ] && wc -l <"$1" | tr -d ' ' || echo 0; }
type_lines() { jq -c --arg t "$1" 'select(.type == $t)' "$LOGF"; }

# --- fixtures: one laptop-controlled Claude thread, loops and client running -----------
LPROJ="$LHOME/Developer/proj"
p2_git_repo "$LPROJ"
git -C "$LPROJ" remote add origin https://example.invalid/proj.git
printf 'SECRET_ENV_TOKEN=drill-must-not-read\n' >"$LPROJ/.env"
printf '.env\n' >"$LPROJ/.gitignore"
LPROJ="$(cd "$LPROJ" && pwd -P)"
S1=drill-claude-1
CDIR="$LHOME/.claude/projects/$(printf '%s' "$LPROJ" | sed 's/[^A-Za-z0-9]/-/g')"
CFILE="$CDIR/$S1.jsonl"
mkdir -p "$CDIR"
printf '{"type":"user","sessionId":"%s","cwd":"%s","message":"SECRET-TRANSCRIPT-BODY first"}\n' "$S1" "$LPROJ" >"$CFILE"
raw_claude "$L_STATE" UserPromptSubmit "$S1" "$LPROJ" "{\"transcript_path\":\"$CFILE\"}"
laptop_rw process-spool
T1="$(tr -d '\n' <"$A_DIR/bindings/claude--$S1" 2>/dev/null)"
check "setup: laptop-controlled thread" test -n "$T1"
sleep 600 &
LSERVER=$!
disown "$LSERVER"
sleep 600 &
ASERVER=$!
disown "$ASERVER"
(
  export RW_THREADS_MIRROR_CONV_SECONDS=1 RW_THREADS_MIRROR_SOURCE_SECONDS=2 RW_THREADS_MIRROR_SETTLE_MS=200 RW_THREADS_WATCHMAN_BIN=none
  "$RW" threads client --tmux-server-pid "$LSERVER" >/dev/null 2>&1 &
  "$RW" threads mirror-loop --tmux-server-pid "$LSERVER" >/dev/null 2>&1 &
  "$AUTH" threads mirror-loop --tmux-server-pid "$ASERVER" >/dev/null 2>&1 &
)
check "setup: client and both loops up" wait_for 8 bash -c '[ -n "$(cat "$1/client/pid" 2>/dev/null)" ] && [ -n "$(cat "$2/pid" 2>/dev/null)" ] && [ -n "$(cat "$3/pid" 2>/dev/null)" ]' _ "$L_STATE" "$LSTATE_LOOP" "$ASTATE_LOOP"
both_gens() { [ -s "$A_STATE/mirrors/conversations/$T1/current.json" ] && [ -n "$(ls "$A_STATE/mirrors/roots" 2>/dev/null)" ]; }
check "setup: first generations promoted" wait_for 30 both_gens
sleep 2.5 # let the first pass settle

# =============================================================================
# snapshot
# =============================================================================
drill snapshot baseline >"$SANDBOX/snap.out"
eq "snapshot: exit 0" "$?" "0"
eq "snapshot: one line appended" "$(lines_of "$LOGF")" "1"
check "snapshot: the log is private (0600)" test "$(mode_of "$LOGF")" = 600
SNAP="$(head -n1 "$LOGF")"
eq "snapshot: type, label" "$(jq -r '[.type,.label] | join(",")' <<<"$SNAP")" "snapshot,baseline"
check "snapshot: timestamp" bash -c 'jq -e ".ts | test(\"^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]+Z$\")" <<<"$1" >/dev/null' _ "$SNAP"
eq "snapshot: whoami is the laptop's" "$(jq -c '[.whoami.host,.whoami.authority,.whoami.mode,.whoami.is_authority]' <<<"$SNAP")" '["laptop","fakeworker","shadow",false]'
eq "snapshot: no list error" "$(jq -c .list_error <<<"$SNAP")" "null"
eq "snapshot: the one thread, with only the recorded fields" \
  "$(jq -c '.threads | map(keys) | .[0]' <<<"$SNAP")" '["control_epoch","controller","error","generations","pending","provider","root","status","status_age_seconds","thread_id"]'
eq "snapshot: thread facts" "$(jq -c '.threads[0] | [.thread_id,.provider,.root,.controller,.control_epoch,.status,.error,.pending]' <<<"$SNAP")" "[\"$T1\",\"claude\",\"Developer/proj\",\"laptop\",1,\"working\",null,null]"
eq "snapshot: both generations are available with ids, ages and complete hosts" \
  "$(jq -c '.threads[0].generations | [.source.available, .conversation.available, (.source.generation_id | type), (.conversation.age_seconds | type), .source.complete_hosts, .conversation.complete_hosts]' <<<"$SNAP")" '[true,true,"string","number",["fakeworker"],["fakeworker"]]'
RID1="$(jq -r .root_id "$A_DIR/threads/$T1.json")"
eq "snapshot: the local current-generation maps are empty on the pushing laptop" "$(jq -c '[.local.current_source_generations,.local.current_conversation_generations]' <<<"$SNAP")" "[{},{}]"
eq "snapshot: staging entries and rejected counts" "$(jq -c '[.local.staging_entries,.local.rejected]' <<<"$SNAP")" '[0,{"source":0,"conversation":0}]'
eq "snapshot: client and loop alive facts" "$(jq -c '[.local.client_alive,.local.mirror_loop_alive]' <<<"$SNAP")" "[true,true]"
check "snapshot: feed revision recorded" bash -c 'jq -e ".local.feed.revision | type == \"number\"" <<<"$1" >/dev/null' _ "$SNAP"
eq "snapshot: neither transcript text nor env contents are in the log" "$(grep -c 'SECRET' "$LOGF")" "0"
printf '#!/bin/sh\nexit 1\n' >"$SANDBOX/bin/failrw"
chmod +x "$SANDBOX/bin/failrw"
P2_DRILL_RW="$SANDBOX/bin/failrw" drill snapshot broken >/dev/null 2>&1
eq "snapshot: an unreachable rw still records a line and exits 1" "$?" "1"
eq "snapshot: ...with a null whoami and a list error" "$(tail -n1 "$LOGF" | jq -c '[.whoami, .list_error, .threads]')" '[null,"rw threads list --json exited 1",[]]'
drill snapshot >/dev/null 2>&1
eq "snapshot: a missing label is a usage error" "$?" "64"

# =============================================================================
# lag source
# =============================================================================
drill lag source "$T1" 2 --label src-test >/dev/null 2>"$SANDBOX/e1.err"
eq "lag source without --allow-write-marker exits 64" "$?" "64"
check "...and wrote no marker" test ! -e "$LPROJ/.p2-drill-marker"
check "...and recorded no measurement" test -z "$(type_lines lag)"
drill lag source "$T1" 2 --allow-write-marker --non-interactive --label src-test >"$SANDBOX/lag-src.out" 2>&1
eq "lag source x2: exit 0" "$?" "0"
cat "$SANDBOX/lag-src.out"
eq "lag source: the marker has one timestamped line per measurement" "$(wc -l <"$LPROJ/.p2-drill-marker" | tr -d ' ')" "2"
check "lag source: marker lines are timestamps and nothing else" bash -c 'grep -Eq "^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]+Z iteration [12]$" "$1" && [ "$(wc -l <"$1" | tr -d " ")" = 2 ]' _ "$LPROJ/.p2-drill-marker"
eq "lag source: two measurement lines" "$(type_lines lag | wc -l | tr -d ' ')" "2"
eq "lag source: line fields" "$(type_lines lag | head -n1 | jq -c '[.channel,.label,.thread_id,.mode,.iteration,.count,.timed_out,.error]')" "[\"source\",\"src-test\",\"$T1\",\"non-interactive\",1,2,false,null]"
check "lag source: lag is a number within the source interval plus slack" bash -c 'type_ok=$(jq -s "all(.[]; (.lag_seconds | type == \"number\") and .lag_seconds <= 8 and .lag_seconds > 0)" <<<"$1"); [ "$type_ok" = true ]' _ "$(type_lines lag)"
eq "lag source: the generation id changed in each measurement" "$(type_lines lag | jq -s 'all(.[]; .from_generation != .to_generation and .to_generation != null)')" "true"
check "lag source: prints max and p95" grep -Eq '"count":2,"max":[0-9.]+,"p95":[0-9.]+' "$SANDBOX/lag-src.out"
marker_travelled() {
  rm -rf "$SANDBOX/dest-marker"
  auth_rw materialize-source "$RID1" --dest "$SANDBOX/dest-marker" >/dev/null 2>&1 &&
    [ "$(wc -l <"$SANDBOX/dest-marker/.p2-drill-marker" | tr -d ' ')" = 2 ]
}
check "lag source: the marker travelled in the source generation (it is an ordinary untracked file)" wait_for 15 marker_travelled

# a host that does not control the thread refuses to write the marker
LINES_BEFORE="$(lines_of "$LPROJ/.p2-drill-marker")"
P2_DRILL_RW="$AUTH" drill lag source "$T1" 1 --allow-write-marker --non-interactive >/dev/null 2>"$SANDBOX/e2.err"
eq "lag source on a host that does not control the thread: exit 1" "$?" "1"
check "...with the reason" grep -q 'does not control the thread' "$SANDBOX/e2.err"
eq "...and the marker is untouched" "$(lines_of "$LPROJ/.p2-drill-marker")" "$LINES_BEFORE"

# =============================================================================
# lag conversation
# =============================================================================
drill lag conversation "$T1" 1 --non-interactive >/dev/null 2>"$SANDBOX/e3.err"
eq "lag conversation non-interactive without a change command: exit 64" "$?" "64"
export P2_DRILL_CHANGE_CMD="printf '{\"type\":\"user\",\"sessionId\":\"$S1\",\"cwd\":\"$LPROJ\",\"message\":\"turn\"}\n' >>'$CFILE'"
drill lag conversation "$T1" 3 --non-interactive --label conv-test >"$SANDBOX/lag-conv.out" 2>&1
eq "lag conversation x3 (change command): exit 0" "$?" "0"
cat "$SANDBOX/lag-conv.out"
eq "lag conversation: three measurement lines" "$(type_lines lag | jq -s '[.[] | select(.channel == "conversation")] | length')" "3"
check "lag conversation: every lag within the conversation interval plus slack" bash -c '[ "$(jq -s "[.[] | select(.channel == \"conversation\")] | all(.[]; .lag_seconds != null and .lag_seconds <= 5)" <<<"$1")" = true ]' _ "$(type_lines lag)"
check "lag conversation: the transcript was only appended to by the change command" bash -c '[ "$(grep -c turn "$1")" = 3 ]' _ "$CFILE"
unset P2_DRILL_CHANGE_CMD

# the interactive mode: the operator makes one change, then presses enter
IN="$SANDBOX/operator.in"
mkfifo "$IN"
bash "$DRILL" lag conversation "$T1" 1 --label interactive <"$IN" >"$SANDBOX/lag-int.out" 2>"$SANDBOX/lag-int.err" &
INT=$!
exec 7>"$IN"
check "interactive: the script prompts and writes nothing before enter" wait_for 8 grep -q 'press enter' "$SANDBOX/lag-int.err"
eq "interactive: no new measurement before the operator acts" "$(type_lines lag | jq -s '[.[] | select(.label == "interactive")] | length')" "0"
printf '{"type":"user","sessionId":"%s","cwd":"%s","message":"operator turn"}\n' "$S1" "$LPROJ" >>"$CFILE"
echo >&7
exec 7>&-
check "interactive: the measurement finishes" wait_for 20 bash -c '! kill -0 "$1" 2>/dev/null' _ "$INT"
wait "$INT"
eq "interactive: exit 0" "$?" "0"
eq "interactive: recorded as interactive" "$(type_lines lag | jq -rs '[.[] | select(.label == "interactive")] | .[0] | [.mode,.timed_out] | join(",")')" "interactive,false"

# a measurement with no change times out, is recorded and exits 1
P2_DRILL_CHANGE_CMD=true drill lag conversation "$T1" 1 --non-interactive --label quiet --timeout 3 >/dev/null 2>"$SANDBOX/e4.err"
eq "lag: a timeout exits 1" "$?" "1"
check "lag: ...says so" grep -q 'no new generation within 3 s' "$SANDBOX/e4.err"
eq "lag: ...and records timed_out with a null lag" "$(type_lines lag | jq -sc '[.[] | select(.label == "quiet")] | .[0] | [.timed_out,.lag_seconds]')" "[true,null]"
drill lag teleport "$T1" 1 >/dev/null 2>&1
eq "lag: an unknown channel is a usage error" "$?" "64"
drill lag source not-a-uuid 1 --allow-write-marker >/dev/null 2>&1
eq "lag: a bad thread id is a usage error" "$?" "64"
drill lag source "$T1" 0 --allow-write-marker >/dev/null 2>&1
eq "lag: a zero count is a usage error" "$?" "64"
drill lag source 00000000-0000-4000-8000-000000000000 1 --allow-write-marker >/dev/null 2>&1
eq "lag: a thread that is not listed exits 1" "$?" "1"

# a snapshot that sees a thread error and a rejected generation reports them in summary
mkdir -p "$L_STATE/mirrors/conversations/$T1/rejected/stale-1"
drill snapshot with-rejection >/dev/null
eq "snapshot: counts rejected generations on this host" "$(tail -n1 "$LOGF" | jq -c .local.rejected)" '{"source":0,"conversation":1}'
rm -rf "$L_STATE/mirrors/conversations/$T1/rejected"

# =============================================================================
# summary
# =============================================================================
drill summary >"$SANDBOX/summary.out"
eq "summary: exit 0" "$?" "0"
cat "$SANDBOX/summary.out"
check "summary: source row with count, max and p95" grep -Eq '^lag  source	src-test	measurements=2	ok=2	timed_out=0	max=[0-9.]+ s	p95=[0-9.]+ s$' "$SANDBOX/summary.out"
check "summary: conversation row" grep -Eq '^lag  conversation	conv-test	measurements=3	ok=3	timed_out=0	max=[0-9.]+ s	p95=[0-9.]+ s$' "$SANDBOX/summary.out"
check "summary: the timed-out measurement shows in its row" grep -Eq '^lag  conversation	quiet	measurements=1	ok=0	timed_out=1	max=- s	p95=- s$' "$SANDBOX/summary.out"
check "summary: lists the timeout under errors" grep -q 'lag   .* quiet conversation thread=.* iteration=1: ' "$SANDBOX/summary.out"
check "summary: lists the list error of the broken snapshot" grep -q 'snap  .* broken: rw threads list --json exited 1' "$SANDBOX/summary.out"
check "summary: lists the rejected generation" grep -q 'with-rejection rejected generations on this host: source=0 conversation=1' "$SANDBOX/summary.out"
drill summary --label conv-test >"$SANDBOX/summary2.out"
eq "summary --label: only that label's rows" "$(grep -c '^lag  ' "$SANDBOX/summary2.out")" "1"
eq "summary --label: no unrelated errors" "$(tail -n1 "$SANDBOX/summary2.out")" "  none"
P2_DRILL_LOG="$SANDBOX/absent.jsonl" drill summary >"$SANDBOX/summary3.out"
eq "summary: an empty log is reported, exit 0" "$?/$(cat "$SANDBOX/summary3.out")" "0/no measurements in $SANDBOX/absent.jsonl"
check "the whole log is JSON lines" bash -c 'jq -e . "$1" >/dev/null' _ "$LOGF"
eq "the log never contained transcript or env text" "$(grep -c 'SECRET\|operator turn' "$LOGF")" "0"

finish
