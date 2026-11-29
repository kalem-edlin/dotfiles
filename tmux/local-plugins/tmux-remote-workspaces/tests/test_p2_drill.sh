#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
# shellcheck disable=SC2016 # bash -c bodies and jq programs are deliberately single-quoted
# Thread mirroring P2, W9: the real-host drill recorder (p2-drill.sh) run
# against the fake two hosts, event driven (a 600 s safety pass, so only the turn events
# promote; coalesce 0.2 s). The "agent" is fake-turn (threads_p2_lib.sh): it spools a turn
# start, works for a few seconds and spools the turn end, as the hooks would.
#   snapshot  one JSON line with the whoami, the per-thread fields and the
#             local mirror facts, and nothing from transcripts or sources
#   lag       conversation and source, measured from the turn's Done/Awaiting
#             `committed_at` (source: the script writes the marker inside the
#             turn, only with --allow-write-marker, only on the controlling
#             host), the interactive mode (the operator sends the prompt),
#             the -idle channels (no event: the safety pass), timeouts recorded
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
export P2_DRILL_POLL=0.2 P2_DRILL_GAP_MIN=0.1 P2_DRILL_GAP_MAX=0.5 P2_DRILL_TIMEOUT=30 P2_DRILL_TURN_TIMEOUT=60 P2_DRILL_MARKER_DELAY=4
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
  export RW_THREADS_MIRROR_SAFETY_SECONDS=600 RW_THREADS_MIRROR_COALESCE_SECONDS=0.2
  "$RW" threads client --tmux-server-pid "$LSERVER" >/dev/null 2>&1 &
  "$RW" threads mirror-loop --tmux-server-pid "$LSERVER" >/dev/null 2>&1 &
  "$AUTH" threads mirror-loop --tmux-server-pid "$ASERVER" >/dev/null 2>&1 &
)
check "setup: client and both loops up" wait_for 8 bash -c '[ -n "$(cat "$1/client/pid" 2>/dev/null)" ] && [ -n "$(cat "$2/pid" 2>/dev/null)" ] && [ -n "$(cat "$3/pid" 2>/dev/null)" ]' _ "$L_STATE" "$LSTATE_LOOP" "$ASTATE_LOOP"
both_gens() { [ -s "$A_STATE/mirrors/conversations/$T1/current.json" ] && [ -n "$(ls "$A_STATE/mirrors/roots" 2>/dev/null)" ]; }
check "setup: first generations promoted" wait_for 30 both_gens
sleep 2.5 # let the first pass settle
p2_write_fake_turn "$SANDBOX/bin/fake-turn"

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
# lag source (a marker written inside a turn, measured from the turn's Done)
# =============================================================================
# the thread has been "working" since its bind: one turn ends it (an operator's thread is idle)
bash "$SANDBOX/bin/fake-turn" 1 >/dev/null 2>&1
check "setup: the thread is awaiting (the baseline every measurement starts from)" wait_for 10 bash -c '"$1" threads list --json | jq -e --arg t "$2" ".threads[] | select(.thread_id == \$t and .status == \"awaiting\")" >/dev/null' _ "$RW" "$T1"
sleep 3 # the turn-end pass
export P2_DRILL_CHANGE_CMD="bash '$SANDBOX/bin/fake-turn' 7"
drill lag source "$T1" 2 --label src-test >/dev/null 2>"$SANDBOX/e1.err"
eq "lag source without --allow-write-marker exits 64" "$?" "64"
check "...and wrote no marker" test ! -e "$LPROJ/.p2-drill-marker"
check "...and recorded no measurement" test -z "$(type_lines lag)"
drill lag source "$T1" 2 --allow-write-marker --non-interactive --label src-test >"$SANDBOX/lag-src.out" 2>&1
eq "lag source x2: exit 0" "$?" "0"
cat "$SANDBOX/lag-src.out"
eq "lag source: the marker has one timestamped line per measurement" "$(wc -l <"$LPROJ/.p2-drill-marker" | tr -d ' ')" "2"
check "lag source: marker lines are timestamps and nothing else" bash -c 'grep -Eq "^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]+Z turn marker$" "$1" && [ "$(wc -l <"$1" | tr -d " ")" = 2 ]' _ "$LPROJ/.p2-drill-marker"
eq "lag source: two measurement lines" "$(type_lines lag | wc -l | tr -d ' ')" "2"
eq "lag source: line fields" "$(type_lines lag | head -n1 | jq -c '[.channel,.label,.thread_id,.mode,.iteration,.count,.timed_out,.error]')" "[\"source\",\"src-test\",\"$T1\",\"non-interactive\",1,2,false,null]"
check "lag source: lag is a positive number measured from the turn's end event" bash -c 'type_ok=$(jq -s "all(.[]; .outcome == \"promoted\" and (.lag_seconds | type == \"number\") and .lag_seconds <= 8 and .lag_seconds > 0 and .event.status == \"awaiting\" and (.event.committed_at | type == \"string\"))" <<<"$1"); [ "$type_ok" = true ]' _ "$(type_lines lag)"
eq "lag source: the generation id changed in each measurement" "$(type_lines lag | jq -s 'all(.[]; .from_generation != .to_generation and .to_generation != null)')" "true"
check "lag source: prints max and p95" grep -Eq '"count":2,"max":[0-9.]+,"p95":[0-9.]+' "$SANDBOX/lag-src.out"
marker_travelled() {
  rm -rf "$SANDBOX/dest-marker"
  auth_rw materialize-source "$RID1" --dest "$SANDBOX/dest-marker" >/dev/null 2>&1 &&
    [ "$(wc -l <"$SANDBOX/dest-marker/.p2-drill-marker" 2>/dev/null | tr -d ' ')" = 2 ]
}
check "lag source: the marker travelled in the source generation (it is an ordinary untracked file)" wait_for 15 marker_travelled

# a host that does not control the thread refuses to write the marker
LINES_BEFORE="$(lines_of "$LPROJ/.p2-drill-marker")"
P2_DRILL_RW="$AUTH" drill lag source "$T1" 1 --allow-write-marker --non-interactive >/dev/null 2>"$SANDBOX/e2.err"
eq "lag source on a host that does not control the thread: exit 1" "$?" "1"
check "...with the reason" grep -q 'does not control the thread' "$SANDBOX/e2.err"
eq "...and the marker is untouched" "$(lines_of "$LPROJ/.p2-drill-marker")" "$LINES_BEFORE"

# =============================================================================
# lag conversation (measured from the turn's Done)
# =============================================================================
unset P2_DRILL_CHANGE_CMD
drill lag conversation "$T1" 1 --non-interactive >/dev/null 2>"$SANDBOX/e3.err"
eq "lag conversation non-interactive without a change command: exit 64" "$?" "64"
export P2_DRILL_CHANGE_CMD="bash '$SANDBOX/bin/fake-turn' 3"
PROMPTS0="$(grep -c '"message":"prompt"' "$CFILE")"
drill lag conversation "$T1" 3 --non-interactive --label conv-test >"$SANDBOX/lag-conv.out" 2>&1
eq "lag conversation x3 (fake turns): exit 0" "$?" "0"
cat "$SANDBOX/lag-conv.out"
eq "lag conversation: three measurement lines" "$(type_lines lag | jq -s '[.[] | select(.channel == "conversation")] | length')" "3"
check "lag conversation: every lag measured from the turn end, within a few seconds" bash -c '[ "$(jq -s "[.[] | select(.channel == \"conversation\")] | all(.[]; .outcome == \"promoted\" and .lag_seconds != null and .lag_seconds <= 6 and .event.status == \"awaiting\")" <<<"$1")" = true ]' _ "$(type_lines lag)"
eq "lag conversation: the turns were played by the change command (three prompts appended)" "$(($(grep -c '"message":"prompt"' "$CFILE") - PROMPTS0))" "3"
unset P2_DRILL_CHANGE_CMD

# the interactive mode: the operator sends one prompt when the script says so
unset P2_DRILL_CHANGE_CMD
bash "$DRILL" lag conversation "$T1" 1 --label interactive </dev/null >"$SANDBOX/lag-int.out" 2>"$SANDBOX/lag-int.err" &
INT=$!
check "interactive: the script asks for ONE prompt and writes nothing itself" wait_for 15 grep -q 'send ONE prompt' "$SANDBOX/lag-int.err"
eq "interactive: no measurement before the operator acts" "$(type_lines lag | jq -s '[.[] | select(.label == "interactive")] | length')" "0"
bash "$SANDBOX/bin/fake-turn" 2
check "interactive: the measurement finishes" wait_for 30 bash -c '! kill -0 "$1" 2>/dev/null' _ "$INT"
wait "$INT"
eq "interactive: exit 0" "$?" "0"
eq "interactive: recorded as interactive, promoted" "$(type_lines lag | jq -rs '[.[] | select(.label == "interactive")] | .[0] | [.mode,.outcome,.timed_out] | join(",")')" "interactive,promoted,false"

# a turn that never comes, and a turn that changes nothing: both are recorded and exit 1
P2_DRILL_CHANGE_CMD=true P2_DRILL_TURN_TIMEOUT=4 drill lag conversation "$T1" 1 --non-interactive --label noturn >/dev/null 2>"$SANDBOX/e4.err"
eq "lag: a turn that never ends exits 1" "$?" "1"
check "lag: ...says so" grep -q 'no promotion measured' "$SANDBOX/e4.err"
eq "lag: ...and records timed_out with a null lag" "$(type_lines lag | jq -sc '[.[] | select(.label == "noturn")] | .[0] | [.timed_out,.lag_seconds,.outcome]')" '[true,null,"error"]'
FAKE_TURN_QUIET=1 P2_DRILL_CHANGE_CMD="bash '$SANDBOX/bin/fake-turn' 1" drill lag conversation "$T1" 1 --non-interactive --label quiet --timeout 3 >/dev/null 2>"$SANDBOX/e5.err"
eq "lag: a turn after which nothing was promoted exits 1" "$?" "1"
eq "lag: ...recorded as a timeout after the event" "$(type_lines lag | jq -sc '[.[] | select(.label == "quiet")] | .[0] | [.timed_out,.lag_seconds,.outcome,(.event.status)]')" '[true,null,"timeout","awaiting"]'
drill lag teleport "$T1" 1 >/dev/null 2>&1
eq "lag: an unknown channel is a usage error" "$?" "64"
drill lag source not-a-uuid 1 --allow-write-marker >/dev/null 2>&1
eq "lag: a bad thread id is a usage error" "$?" "64"
drill lag source "$T1" 0 --allow-write-marker >/dev/null 2>&1
eq "lag: a zero count is a usage error" "$?" "64"
drill lag source 00000000-0000-4000-8000-000000000000 1 --allow-write-marker >/dev/null 2>&1
eq "lag: a thread that is not listed exits 1" "$?" "1"

# =============================================================================
# the -idle channels: no status event, so the safety pass is what promotes
# =============================================================================
for d in "$LSTATE_LOOP" "$ASTATE_LOOP"; do kill "$(loop_pid "$d")" 2>/dev/null; done
check "idle: the loops stop" wait_for 8 bash -c '! kill -0 "$1" 2>/dev/null && ! kill -0 "$2" 2>/dev/null' _ "$(loop_pid "$LSTATE_LOOP")" "$(loop_pid "$ASTATE_LOOP")"
(
  export RW_THREADS_MIRROR_SAFETY_SECONDS=4 RW_THREADS_MIRROR_COALESCE_SECONDS=0.2
  "$RW" threads mirror-loop --tmux-server-pid "$LSERVER" >/dev/null 2>&1 &
  "$AUTH" threads mirror-loop --tmux-server-pid "$ASERVER" >/dev/null 2>&1 &
)
check "idle: loops with a 4 s safety pass are up" wait_for 8 bash -c '[ -n "$(cat "$1/pid" 2>/dev/null)" ] && [ -n "$(cat "$2/pid" 2>/dev/null)" ]' _ "$LSTATE_LOOP" "$ASTATE_LOOP"
sleep 3
drill lag source-idle "$T1" 1 --allow-write-marker --label idle-test >"$SANDBOX/lag-idle.out" 2>&1
eq "lag source-idle: exit 0" "$?" "0"
P2_DRILL_CHANGE_CMD="printf '{\"type\":\"user\",\"sessionId\":\"$S1\",\"cwd\":\"$LPROJ\",\"message\":\"outside any turn\"}\n' >>'$CFILE'" \
  drill lag conversation-idle "$T1" 1 --non-interactive --label idle-test >>"$SANDBOX/lag-idle.out" 2>&1
eq "lag conversation-idle: exit 0" "$?" "0"
cat "$SANDBOX/lag-idle.out"
eq "idle: both are recorded from the change, with no turn event" "$(type_lines lag | jq -sc '[.[] | select(.label == "idle-test")] | map([.channel, .outcome, .event]) ')" '[["source-idle","promoted",null],["conversation-idle","promoted",null]]'
check "idle: promoted within the (4 s) safety pass plus a pass" bash -c '[ "$(jq -s "[.[] | select(.label == \"idle-test\")] | all(.[]; .lag_seconds > 0 and .lag_seconds <= 14)" <<<"$1")" = true ]' _ "$(type_lines lag)"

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
check "summary: source row with count, max and p95" grep -Eq '^lag  source	src-test	measurements=2	ok=2	timed_out=0	before_event=0	max=[0-9.]+ s	p95=[0-9.]+ s$' "$SANDBOX/summary.out"
check "summary: conversation row" grep -Eq '^lag  conversation	conv-test	measurements=3	ok=3	timed_out=0	before_event=0	max=[0-9.]+ s	p95=[0-9.]+ s$' "$SANDBOX/summary.out"
check "summary: the idle rows" grep -Eq '^lag  source-idle	idle-test	measurements=1	ok=1	timed_out=0	before_event=0	max=[0-9.]+ s	p95=[0-9.]+ s$' "$SANDBOX/summary.out"
check "summary: the timed-out measurement shows in its row" grep -Eq '^lag  conversation	quiet	measurements=1	ok=0	timed_out=1	before_event=0	max=- s	p95=- s$' "$SANDBOX/summary.out"
check "summary: lists the timeout under errors" grep -q 'lag   .* quiet conversation thread=.* iteration=1: ' "$SANDBOX/summary.out"
check "summary: lists the list error of the broken snapshot" grep -q 'snap  .* broken: rw threads list --json exited 1' "$SANDBOX/summary.out"
check "summary: lists the rejected generation" grep -q 'with-rejection rejected generations on this host: source=0 conversation=1' "$SANDBOX/summary.out"
drill summary --label conv-test >"$SANDBOX/summary2.out"
eq "summary --label: only that label's rows" "$(grep -c '^lag  ' "$SANDBOX/summary2.out")" "1"
eq "summary --label: no unrelated errors" "$(tail -n1 "$SANDBOX/summary2.out")" "  none"
P2_DRILL_LOG="$SANDBOX/absent.jsonl" drill summary >"$SANDBOX/summary3.out"
eq "summary: an empty log is reported, exit 0" "$?/$(cat "$SANDBOX/summary3.out")" "0/no measurements in $SANDBOX/absent.jsonl"
check "the whole log is JSON lines" bash -c 'jq -e . "$1" >/dev/null' _ "$LOGF"
eq "the log never contained transcript, assistant message or env text" "$(grep -c 'SECRET\|operator turn\|Awaiting your input' "$LOGF")" "0"

finish
