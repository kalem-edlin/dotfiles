#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
# shellcheck disable=SC2016 # jq programs in single quotes
# Thread mirroring P2 (W7, proof P2-P14): `rw threads list` (D14), the private
# control stream (`watch --control`), the laptop client's spool flush,
# heartbeat and feed.json (D13), and the guarantee that none of it wakes a
# public watch. Stub tmux, fake ssh, no network.

set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
rw_test_sandbox
# shellcheck source=threads_lib.sh
source "$RW_TEST_DIR/threads_lib.sh"
# shellcheck source=threads_p2_lib.sh
source "$RW_TEST_DIR/threads_p2_lib.sh"
threads_install_wrapper
threads_shadow '"client_heartbeat_seconds": 0.5'
export RW_THREADS_CLIENT_BACKOFF_MIN=0.2 RW_THREADS_CLIENT_BACKOFF_MAX=1

OUT="$SANDBOX/out"
mkdir -p "$OUT"
GEN_DRIVER="$RW_TEST_DIR/gen_core_driver.py"
SET_DRIVER="$RW_TEST_DIR/threads_client_driver.py"
auth_drv() { # <driver> <args...> -- a python driver as the authority host
  (export HOME="$FAKE_WORKER_HOME" RW_THREADS_HOST=fakeworker
    unset XDG_STATE_HOME THREAD_MIRROR_STATE_DIR
    /usr/bin/python3 "$@")
}

sleep 600 &
SERVER_PID=$!
disown "$SERVER_PID"
BG=()
cleanup() {
  local p
  for p in "${BG[@]:-}"; do [ -z "$p" ] || kill "$p" 2>/dev/null; done
  p="$(cat "$L_STATE/client/pid" 2>/dev/null)"
  [ -z "$p" ] || kill "$p" 2>/dev/null
  kill "$SERVER_PID" 2>/dev/null
}
trap 'cleanup; rm -rf "$SANDBOX" 2>/dev/null || { sleep 1; rm -rf "$SANDBOX"; }' EXIT

alive() { kill -0 "$1" 2>/dev/null; }
dead() { ! kill -0 "$1" 2>/dev/null; }
auth_rev() { tr -d '\n' <"$A_DIR/control-revision" 2>/dev/null; }
tid_of() { tr -d '\n' <"$A_DIR/bindings/$1"; }
lines_of() { wc -l <"$1" | tr -d ' '; }
waiters() { find "$A_DIR/waiters" -type p 2>/dev/null | wc -l | tr -d ' '; }
control_fifos() { find "$A_DIR/control-waiters" -type p 2>/dev/null | wc -l | tr -d ' '; }
clients() {
  local n=0 line
  while IFS= read -r line; do
    case "$line" in *"rwthreads.py client --tmux-server-pid $SERVER_PID"*) n=$((n + 1)) ;; esac
  done < <(/bin/ps axww -o command= 2>/dev/null)
  printf '%s\n' "$n"
}
# ing <session> <status> [message] [extra] -- an authority-local status event; prints the thread id.
ing() { ingest_auth "$(evt_json status fakeworker claude "$1" "$2" "${3:-}" "${4:-}")" | jq -r .thread_id; }
by_thread() { jq -c --arg t "$1" 'select(.thread_id == $t)' "$JOURNAL"; }
statuses_of() { by_thread "$1" | jq -r .status | paste -sd, -; }
lines_ge() { [ "$(lines_of "$1")" -ge "$2" ]; }
waiters_is() { [ "$(waiters)" = "$1" ]; }
fifos_is() { [ "$(control_fifos)" = "$1" ]; }
client_pid_is() { [ "$(cat "$L_STATE/client/pid" 2>/dev/null)" = "$1" ]; }
spool_empty() { [ -z "$(ls -A "$L_STATE/spool" 2>/dev/null)" ]; }
r2a_done() { [ "$(statuses_of "$(tid_of claude--r2a 2>/dev/null)" 2>/dev/null)" = "working,done" ]; }
hb_client_is() { [ "$(jq -r .client_pid "$A_DIR/hosts/laptop.json" 2>/dev/null)" = "$1" ]; }

PROJ="$HOME/Developer/proj"
mkdir -p "$PROJ/.git"

# =============================================================================
# 1. list (D14): authority-local and relayed
# =============================================================================
TA="$(ing la working '' '{"root":"Developer/proj"}')"
tick
ing la awaiting "need input" >/dev/null
tick
TB="$(ing lb working '' '{"root":"Developer/tools/x"}')"
tick
TC="$(ingest_auth "$(evt_json bind laptop pi lc "" "" '{"root":"Developer/proj"}')" | jq -r .thread_id)"
auth_rw pin "$TA" >/dev/null
auth_drv "$GEN_DRIVER" push "$TA" 1 la "conv one" >/dev/null

L="$OUT/list.json"
auth_rw list --json >"$L"
eq "list --json on the authority exits 0" "$?" "0"
check "list: top-level fields" bash -c 'jq -e "(keys) as \$k | [\"revision\",\"generated_at\",\"authority\",\"laptop_heartbeat\",\"threads\"] - \$k | length == 0" "$1" >/dev/null' _ "$L"
eq "list: three threads" "$(jq '.threads | length' "$L")" "3"
eq "list: authority" "$(jq -r .authority "$L")" "fakeworker"
eq "list: revision is the authority's control revision" "$(jq -r .revision "$L")" "$(auth_rev)"
eq "list: no laptop heartbeat yet" "$(jq -c .laptop_heartbeat "$L")" "null"
check "list: every row carries every D14 field" bash -c '
  jq -e "[.threads[] | ([\"thread_id\",\"provider\",\"root\",\"root_id\",\"controller\",\"control_epoch\",\"status\",\"status_age_seconds\",\"last_activity_at\",\"pinned\",\"root_pinned\",\"pending\",\"error\",\"caller_tag\",\"bindings\",\"pane\",\"status_only\",\"never_mirror_entry\",\"generations\"] - keys | length == 0)] | all" "$1" >/dev/null' _ "$L"
check "list: generations carry both kinds" bash -c '
  jq -e "[.threads[] | .generations | (has(\"source\") and has(\"conversation\"))] | all" "$1" >/dev/null' _ "$L"
row() { jq -c --arg t "$1" '.threads[] | select(.thread_id == $t)' "$L"; }
eq "list: rows sorted by last_activity_at descending" "$(jq -r '[.threads[].thread_id] | join(",")' "$L")" "$TC,$TB,$TA"
eq "list: thread a status" "$(row "$TA" | jq -r .status)" "awaiting"
eq "list: thread a provider/root/controller" "$(row "$TA" | jq -r '[.provider,.root,.controller,.control_epoch] | join(",")')" "claude,Developer/proj,fakeworker,1"
check "list: thread a status_age_seconds is a number" bash -c 'row_json="$1"; echo "$row_json" | jq -e ".status_age_seconds | type == \"number\" and . >= 0" >/dev/null' _ "$(row "$TA")"
eq "list: thread a pinned" "$(row "$TA" | jq -r .pinned)" "true"
eq "list: thread c (same root) is root_pinned, not pinned" "$(row "$TC" | jq -r '[.pinned,.root_pinned] | join(",")')" "false,true"
eq "list: thread b (other root) is neither" "$(row "$TB" | jq -r '[.pinned,.root_pinned] | join(",")')" "false,false"
eq "list: bind-only thread has no status and no age" "$(row "$TC" | jq -c '[.status,.status_age_seconds]')" "[null,null]"
eq "list: bind-only thread is controlled by the laptop" "$(row "$TC" | jq -r .controller)" "laptop"
eq "list: bindings carry host, provider, session" "$(row "$TC" | jq -c .bindings)" '[{"host":"laptop","provider":"pi","session_id":"lc"}]'
eq "list: no pane binding is known" "$(row "$TA" | jq -c .pane)" "null"
eq "list: never_mirror root is status-only" "$(row "$TB" | jq -r '[.status_only,.never_mirror_entry] | join(",")')" "true,Developer/tools"
eq "list: ordinary root is not status-only" "$(row "$TA" | jq -c '[.status_only,.never_mirror_entry]')" "[false,null]"
eq "list: pending and error default to null" "$(row "$TA" | jq -c '[.pending,.error]')" "[null,null]"
eq "list: source generation absent" "$(row "$TA" | jq -c .generations.source)" '{"available":false}'
eq "list: conversation generation available on the authority" "$(row "$TA" | jq -r '.generations.conversation | [.available, (.complete_hosts | join(","))] | join(",")')" "true,fakeworker"
check "list: conversation generation has id and age" bash -c '
  echo "$1" | jq -e ".generations.conversation | (.generation_id | type == \"string\") and (.age_seconds | type == \"number\")" >/dev/null' _ "$(row "$TA")"

# filters
eq "list --host laptop" "$(auth_rw list --json --host laptop | jq -r '[.threads[].thread_id] | join(",")')" "$TC"
eq "list --host fakeworker" "$(auth_rw list --json --host fakeworker | jq -r '[.threads[].thread_id] | sort | join(",")')" "$(printf '%s\n' "$TA" "$TB" | sort | paste -sd, -)"
eq "list --root" "$(auth_rw list --json --root Developer/proj | jq -r '[.threads[].thread_id] | sort | join(",")')" "$(printf '%s\n' "$TA" "$TC" | sort | paste -sd, -)"
eq "list --root accepts an absolute path under the authority's home" "$(auth_rw list --json --root "$FAKE_WORKER_HOME/Developer/proj" | jq '.threads | length')" "2"
eq "list --status awaiting" "$(auth_rw list --json --status awaiting | jq -r '[.threads[].thread_id] | join(",")')" "$TA"
eq "list --status working,awaiting" "$(auth_rw list --json --status working,awaiting | jq '.threads | length')" "2"
eq "list: filters combine" "$(auth_rw list --json --host fakeworker --root Developer/proj --status awaiting | jq '.threads | length')" "1"
eq "list: a filter that matches nothing is an empty list" "$(auth_rw list --json --host nowhere | jq -c .threads)" "[]"
auth_rw list --bogus >/dev/null 2>&1
eq "list: unknown flag is a usage error" "$?" "64"
auth_rw list --status sideways >/dev/null 2>&1
eq "list: unknown status is a usage error" "$?" "64"
auth_rw list --host >/dev/null 2>&1
eq "list: a flag without its value is a usage error" "$?" "64"

HUMAN="$(auth_rw list)"
eq "list: one human line per thread" "$(printf '%s\n' "$HUMAN" | grep -c .)" "3"
check "list: human lines name the thread and status" bash -c 'grep -q "^$1 .*awaiting" <<<"$2"' _ "$TA" "$HUMAN"
check "list: pinned shows" bash -c 'grep "^$1" <<<"$2" | grep -q pinned' _ "$TA" "$HUMAN"
check "list: status-only shows" bash -c 'grep "^$1" <<<"$2" | grep -q status-only' _ "$TB" "$HUMAN"

# relayed from the laptop: the same rows (fixed clock makes ages comparable)
NOW="$(/usr/bin/python3 -c 'import time; print(time.time() + 7)')"
p2_fake_clock "$NOW"
auth_rw list --json >"$OUT/list.auth.json"
laptop_rw list --json >"$OUT/list.laptop.json"
eq "list from the laptop relays to the authority (exit 0)" "$?" "0"
eq "list: relayed output equals the authority's" "$(jq -cS . "$OUT/list.laptop.json")" "$(jq -cS . "$OUT/list.auth.json")"
check "list: the relay went through ssh to the authority" grep -q 'threads list --json' "$FAKE_SSH_LOG"
eq "list: relayed filters" "$(laptop_rw list --json --host laptop --status working,awaiting,done | jq '.threads | length')" "0"
eq "list: relayed --root and --status" "$(laptop_rw list --json --root Developer/proj --status awaiting | jq -r '.threads[0].thread_id')" "$TA"
eq "list: relayed human output equals the authority's" "$(laptop_rw list)" "$(auth_rw list)"
eq "list: ages are measured on the committed clock (status age 7s+)" \
  "$(jq -r --arg t "$TB" '.threads[] | select(.thread_id == $t) | .status_age_seconds >= 7' "$OUT/list.auth.json")" "true"
p2_ssh_down
laptop_rw list --json >/dev/null 2>&1
eq "list: authority unreachable exits 6" "$?" "6"
p2_ssh_up
unset RW_THREADS_FAKE_CLOCK

# the gate for the new commands is covered by test_threads_core.sh (P2_COMMANDS)

# =============================================================================
# 2. the private control stream
# =============================================================================
laptop_rw watch --control --host laptop >/dev/null 2>&1 </dev/null
eq "watch --control refuses to run on a non-authority host" "$?" "1"
auth_rw watch --control --host mini >/dev/null 2>&1 </dev/null
eq "watch --control --host accepts only laptop in P2" "$?" "64"
auth_rw watch --control --host laptop --bogus >/dev/null 2>&1 </dev/null
eq "watch --control rejects unknown flags" "$?" "64"
auth_rw watch --host laptop --control >/dev/null 2>&1 </dev/null
eq "public watch still rejects --control after other flags" "$?" "64"

CTL_IN="$SANDBOX/ctl.in"
mkfifo "$CTL_IN"
exec 8<>"$CTL_IN"
auth_rw watch --control --host laptop <"$CTL_IN" >"$OUT/ctl.out" 2>"$OUT/ctl.err" 8>&- &
CTL=$!
BG+=("$CTL")
check "control stream: first record is a full snapshot" wait_for 5 lines_ge "$OUT/ctl.out" 1
eq "control stream: record type" "$(head -n1 "$OUT/ctl.out" | jq -r .record)" "control_snapshot"
eq "control stream: revision matches the control revision" "$(head -n1 "$OUT/ctl.out" | jq -r .revision)" "$(auth_rev)"
eq "control stream: carries the list" "$(head -n1 "$OUT/ctl.out" | jq '.list.threads | length')" "3"
eq "control stream: snapshot list revision equals record revision" "$(head -n1 "$OUT/ctl.out" | jq '.revision == .list.revision')" "true"
check "control stream: registered a control FIFO, no public waiter" bash -c '[ "$1:$2" = "1:0" ]' _ "$(control_fifos)" "$(waiters)"
REV0="$(auth_rev)"

printf '%s\n' '{"heartbeat":{"client_pid":4321,"tmux_server_pid":99}}' >&8
check "heartbeat frame writes hosts/laptop.json" wait_for 5 test -s "$A_DIR/hosts/laptop.json"
eq "heartbeat: host" "$(jq -r .host "$A_DIR/hosts/laptop.json")" "laptop"
eq "heartbeat: pids" "$(jq -c '[.client_pid,.tmux_server_pid]' "$A_DIR/hosts/laptop.json")" "[4321,99]"
check "heartbeat: last_seen is a timestamp" bash -c 'jq -e ".last_seen | test(\"^[0-9]{4}-[0-9]{2}-[0-9]{2}T\")" "$1" >/dev/null' _ "$A_DIR/hosts/laptop.json"
eq "heartbeat: hosts/laptop.json is 0600" "$(mode_of "$A_DIR/hosts/laptop.json")" "600"
eq "heartbeat: hosts directory is 0700" "$(mode_of "$A_DIR/hosts")" "700"
printf '%s\n' 'not json' '{"heartbeat":"x"}' '{"other":1}' >&8
sleep 0.3
eq "heartbeat: does not bump the revision" "$(auth_rev)" "$REV0"
eq "heartbeat: sends no new snapshot" "$(lines_of "$OUT/ctl.out")" "1"
eq "heartbeat: junk frames change nothing" "$(jq -r .client_pid "$A_DIR/hosts/laptop.json")" "4321"

auth_rw unpin "$TA" >/dev/null
check "control stream: a revision change sends a replacement snapshot" wait_for 5 lines_ge "$OUT/ctl.out" 2
eq "control stream: replacement revision is current" "$(tail -n1 "$OUT/ctl.out" | jq -r .revision)" "$(auth_rev)"
eq "control stream: replacement shows the unpin" "$(tail -n1 "$OUT/ctl.out" | jq -r --arg t "$TA" '.list.threads[] | select(.thread_id == $t) | .pinned')" "false"
eq "control stream: replacement carries the heartbeat" "$(tail -n1 "$OUT/ctl.out" | jq -c '.list.laptop_heartbeat | [.client_pid,.tmux_server_pid]')" "[4321,99]"
check "control stream: heartbeat age is a number" bash -c 'tail -n1 "$1" | jq -e ".list.laptop_heartbeat.age_seconds | type == \"number\"" >/dev/null' _ "$OUT/ctl.out"
exec 8>&-
check "control stream: stdin EOF ends it" wait_for 5 dead "$CTL"
wait "$CTL" 2>/dev/null
eq "control stream: exits 0 on EOF" "$?" "0"
eq "control stream: its FIFO is removed" "$(control_fifos)" "0"

# =============================================================================
# 3. nothing but a journal commit wakes a public watch
# =============================================================================
TW="$(ing wa working '' '{"root":"Developer/projw"}')"
auth_rw watch "$TW" --until awaiting,done >"$OUT/oneshot.out" 2>"$OUT/oneshot.err" &
OS=$!
BG+=("$OS")
check "one-shot watch parks on a journal FIFO" wait_for 5 waiters_is 1
REV1="$(auth_rev)"
auth_rw pin "$TW" >/dev/null
ingest_auth "$(evt_json bind fakeworker claude wb "" "" "{\"thread_id\":\"$TW\"}")" >/dev/null
ing wa working >/dev/null # a noop save
auth_drv "$GEN_DRIVER" push "$TW" 1 wa "conv w" >/dev/null
auth_drv "$SET_DRIVER" set "$TW" error '{"code":"x","message":"m","at":"t","details":null}' >/dev/null
auth_drv "$SET_DRIVER" set "$TW" pending '{"action":"take","to":"laptop"}' >/dev/null
check "pin, bind, noop, generation, error and pending each bumped the control revision" test "$(auth_rev)" -ge "$((REV1 + 6))"
sleep 0.7
check "...and the one-shot watch is still blocked" alive "$OS"
eq "...with no output" "$(lines_of "$OUT/oneshot.out")" "0"
eq "...and it still holds exactly one journal FIFO" "$(waiters)" "1"
JN="$(journal_count)"
ing wa awaiting "now it asks" >/dev/null
check "the real awaiting event releases it" wait_for 5 dead "$OS"
wait "$OS" 2>/dev/null
eq "one-shot watch exits 0" "$?" "0"
eq "one-shot output is byte-identical to the journal line" "$(cat "$OUT/oneshot.out")" "$(tail -n1 "$JOURNAL")"
eq "only the awaiting event was journaled" "$(( $(journal_count) - JN ))" "1"
eq "public watch left no FIFO behind" "$(waiters)" "0"

# =============================================================================
# 4. the laptop client: spool flush (R2), heartbeat, feed, reconnect
# =============================================================================
# An event spooled while the authority is unreachable, and a raw record that
# was never normalized: both wait; neither is followed by a later provider event.
cl() { raw_claude "$L_STATE" "$@"; tick; }
p2_ssh_down
cl UserPromptSubmit r2a "$PROJ" '{}'
laptop_rw process-spool
cl Stop r2a "$PROJ" '{"last_assistant_message":"offline answer"}'
eq "setup: one normalized .evt waits in the spool" "$(find "$L_STATE/spool" -name '*.evt' | wc -l | tr -d ' ')" "1"
eq "setup: one raw record waits in the spool" "$(find "$L_STATE/spool" -name '*.raw' | wc -l | tr -d ' ')" "1"

"$RW" threads client --tmux-server-pid "$SERVER_PID" >"$OUT/client.out" 2>&1 &
CLIENT=$!
BG+=("$CLIENT")
check "client: pid file names the client process" wait_for 5 client_pid_is "$CLIENT"
sleep 0.6
check "ssh down: nothing reached the authority" test ! -e "$A_DIR/bindings/claude--r2a"
check "ssh down: the client keeps retrying and stays alive" alive "$CLIENT"
p2_ssh_up
check "connect: the spooled .evt and .raw drain with no later provider event (R2)" \
  wait_for 8 r2a_done
check "connect: the spool is empty" wait_for 5 spool_empty
eq "connect: the offline text arrived" "$(by_thread "$(tid_of claude--r2a)" | jq -r .message | tail -n1)" "offline answer"

check "heartbeat: hosts/laptop.json names the client pid" wait_for 8 hb_client_is "$CLIENT"
eq "heartbeat: and the tmux server pid" "$(jq -r .tmux_server_pid "$A_DIR/hosts/laptop.json")" "$SERVER_PID"
eq "heartbeat: hosts/laptop.json is 0600" "$(mode_of "$A_DIR/hosts/laptop.json")" "600"
LS1="$(jq -r .last_seen "$A_DIR/hosts/laptop.json")"
seen_moved() { [ "$(jq -r .last_seen "$A_DIR/hosts/laptop.json")" != "$1" ]; }
check "heartbeat: repeats while connected" wait_for 8 seen_moved "$LS1"

row_is() { echo ".threads | map(select(.thread_id == \"$1\" and $2)) | length == 1"; }
FEED="$L_STATE/feed.json"
feed_rev() { jq -r .revision "$FEED" 2>/dev/null; }
feed_current() { [ "$(feed_rev)" = "$(auth_rev)" ]; }
feed_has() { jq -e "$1" "$FEED" >/dev/null 2>&1; }
rev_gt() { [ "$(feed_rev)" -gt "$1" ]; }
check "feed: exists and matches the authority's revision" wait_for 8 feed_current
check "feed: schema fields" bash -c 'jq -e "(keys) as \$k | [\"schema\",\"version\",\"revision\",\"received_at\",\"confirmed_at\",\"authority\",\"heartbeat_seconds\",\"laptop_heartbeat\",\"threads\"] - \$k | length == 0" "$1" >/dev/null' _ "$FEED"
eq "feed: schema id" "$(jq -r '[.schema,.version] | join(",")' "$FEED")" "thread-mirror-v2/feed,1"
eq "feed: authority and heartbeat interval" "$(jq -c '[.authority,.heartbeat_seconds]' "$FEED")" '["fakeworker",0.5]'
NOAGE='.threads | map(del(.status_age_seconds) | .generations |= with_entries(.value |= del(.age_seconds)))'
eq "feed: rows are the list rows (ages aside)" "$(jq -cS "$NOAGE" "$FEED")" "$(auth_rw list --json | jq -cS "$NOAGE")"
check "feed: includes the flushed offline thread" feed_has "$(row_is "$(tid_of claude--r2a)" '.status == "done"')"
eq "feed: client/revision persists the feed revision" "$(tr -d '\n' <"$L_STATE/client/revision")" "$(feed_rev)"
check "feed: feed.json is 0600" p2_assert_private "$FEED"
check "feed: client state is private" p2_assert_private "$L_STATE/client"
check "feed: hosts directory is private" p2_assert_private "$A_DIR/hosts"
check "feed: carries the authority's view of the laptop heartbeat" wait_for 8 feed_has ".laptop_heartbeat.client_pid == $CLIENT"
CONF1="$(jq -r .confirmed_at "$FEED")"
confirmed_moved() { [ "$(jq -r .confirmed_at "$FEED")" != "$1" ]; }
check "feed: confirmed_at refreshes on every heartbeat while the stream is alive" wait_for 8 confirmed_moved "$CONF1"
REC1="$(jq -r .received_at "$FEED")"
sleep 0.6
eq "feed: received_at moves only with a snapshot" "$(jq -r .received_at "$FEED")" "$REC1"

feed_step() { # <description> <jq predicate on feed.json> <command...>
  local desc="$1" pred="$2" before
  shift 2
  before="$(feed_rev)"
  "$@" >/dev/null
  check "$desc: feed shows the change" wait_for 8 feed_has "$pred"
  check "$desc: new revision" rev_gt "$before"
  check "$desc: feed is at the authority's revision" wait_for 8 feed_current
}

feed_step "committed status event" "$(row_is "$TB" '.status == "awaiting"')" ing lb awaiting "b asks"
NB="$(ingest_auth "$(evt_json bind fakeworker claude fe-bind)" | jq -r .thread_id)"
feed_step "bind-only" "$(row_is "$NB" '.status == null')" ingest_auth "$(evt_json bind fakeworker claude fe-bind2 "" "" "{\"thread_id\":\"$NB\"}")"
feed_step "pin" "$(row_is "$TB" '.pinned == true')" auth_rw pin "$TB"
feed_step "error" "$(row_is "$TB" '.error.code == "boom"')" auth_drv "$SET_DRIVER" set "$TB" error '{"code":"boom","message":"m","at":"t","details":null}'
feed_step "pending" "$(row_is "$TB" '.pending.action == "take"')" auth_drv "$SET_DRIVER" set "$TB" pending '{"action":"take","to":"laptop"}'
feed_step "generation registration" "$(row_is "$TB" '.generations.conversation.available == true')" auth_drv "$GEN_DRIVER" push "$TB" 1 lb "conv b"
feed_step "noop status save" "$(row_is "$TB" '.status == "awaiting"')" ing lb awaiting

# Reconnect: the ssh child dies and the link is down; an event spooled in the
# meantime flushes on the next connect and the feed continues.
KEPT="$(feed_rev)"
CONNECTS="$(grep -c 'watch --control --host laptop' "$FAKE_SSH_LOG")"
p2_ssh_down
for c in $(pgrep -P "$CLIENT"); do kill "$c" 2>/dev/null; done
sleep 0.5
check "ssh drop: the client survives" alive "$CLIENT"
cl UserPromptSubmit r3 "$PROJ" '{}'
laptop_rw process-spool
eq "ssh drop: the new event waits in the spool" "$(find "$L_STATE/spool" -name '*.evt' | wc -l | tr -d ' ')" "1"
check "ssh drop: the control stream's FIFO is gone" wait_for 5 fifos_is 0
p2_ssh_up
check "reconnect: the spool flushed on connect" wait_for 8 test -s "$A_DIR/bindings/claude--r3"
R3="$(tid_of claude--r3)"
check "reconnect: feed continues with the next revision" wait_for 8 feed_has "$(row_is "$R3" '.status == "working"')"
check "reconnect: feed revision advanced" rev_gt "$KEPT"
check "reconnect: feed is at the authority's revision" wait_for 8 feed_current
check "reconnect: a new control stream was opened" test "$(grep -c 'watch --control --host laptop' "$FAKE_SSH_LOG")" -gt "$CONNECTS"
eq "reconnect: still the same client process" "$(cat "$L_STATE/client/pid")" "$CLIENT"
eq "reconnect: persisted revision follows" "$(tr -d '\n' <"$L_STATE/client/revision")" "$(feed_rev)"

# One client per state namespace.
"$RW" threads client --tmux-server-pid "$SERVER_PID" >/dev/null 2>&1
eq "a second client exits 0" "$?" "0"
eq "...and there is still exactly one client process" "$(clients)" "1"
eq "...the original one" "$(cat "$L_STATE/client/pid")" "$CLIENT"
"$RW" threads client >/dev/null 2>&1
eq "a second client without a server pid also exits 0" "$?" "0"
eq "...and still one process" "$(clients)" "1"

# The authority has no client.
auth_rw client --tmux-server-pid 1 >/dev/null 2>"$OUT/auth-client.err"
eq "client on the authority exits 0 at once" "$?" "0"
check "...with a note" grep -q 'non-authority' "$OUT/auth-client.err"
check "...and creates no client state" test ! -e "$A_STATE/client"
"$RW" threads client --tmux-server-pid nope >/dev/null 2>&1
eq "client: a bad server pid is a usage error" "$?" "64"

# list reports the live heartbeat.
laptop_rw list --json >"$OUT/list.live.json"
eq "list: laptop_heartbeat names the client" "$(jq -c '.laptop_heartbeat | [.client_pid,.tmux_server_pid]' "$OUT/list.live.json")" "[$CLIENT,$SERVER_PID]"
check "list: laptop_heartbeat has last_seen and age" bash -c 'jq -e ".laptop_heartbeat | (.last_seen | type == \"string\") and (.age_seconds | type == \"number\")" "$1" >/dev/null' _ "$OUT/list.live.json"

# The client ends when its tmux server is gone.
FINAL="$(jq -r .confirmed_at "$FEED")"
kill "$SERVER_PID" 2>/dev/null
check "tmux server gone: the client exits" wait_for 8 dead "$CLIENT"
check "...removing its pid file" test ! -e "$L_STATE/client/pid"
check "...and its control stream" wait_for 5 fifos_is 0
eq "...the feed is left as it was (the picker reads it as stale)" "$(jq -r .confirmed_at "$FEED" | head -c 4)" "$(printf '%s' "$FINAL" | head -c 4)"
"$RW" threads client --tmux-server-pid "$SERVER_PID" >/dev/null 2>&1
eq "a client for a server that does not exist exits 0 without starting" "$?" "0"
eq "...and no process" "$(clients)" "0"

finish
