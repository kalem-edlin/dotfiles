#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
# shellcheck disable=SC1010,SC2010 # "done" is an argument word here, not a keyword
# Thread mirroring v2, P1: `rw threads watch` (streaming and one-shot, I9,
# I10), reconnect and expired cursors, the global on-status hook (I11) and
# automatic journal retention (I13). No tmux server, no real ssh. The
# no-polling proof (select instrumentation) is in test_threads_unit.sh.

set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
rw_test_sandbox
# shellcheck source=threads_lib.sh
source "$RW_TEST_DIR/threads_lib.sh"
threads_install_wrapper
threads_shadow

AUTH="$SANDBOX/rw-authority"
OUT="$SANDBOX/out"
mkdir -p "$OUT"
WPIDS=()
cleanup_watchers() {
  local p
  for p in "${WPIDS[@]:-}"; do [ -z "$p" ] || kill "$p" 2>/dev/null; done
  WPIDS=()
}
trap cleanup_watchers EXIT

# ev <session> <status> [message] -- an authority-local event for a session.
ev() { ingest_auth "$(evt_json status fakeworker claude "$1" "$2" "${3:-}")" >/dev/null; }
tid() { tr -d '\n' <"$A_DIR/bindings/claude--$1"; }
nlines() { wc -l <"$1" | tr -d ' '; }
# start_watch <name> <rw-threads args...> -- background watch on the authority.
start_watch() {
  local name="$1"
  shift
  "$AUTH" threads watch "$@" >"$OUT/$name" 2>"$OUT/$name.err" &
  WPID=$!
  WPIDS+=("$WPID")
}
waiters_is() { [ "$(waiters)" = "$1" ]; }
waiters_ge() { [ "$(waiters)" -ge "$1" ]; }
lines_is() { [ "$(nlines "$1")" = "$2" ]; }
lines_ge() { [ "$(nlines "$1")" -ge "$2" ]; }
calls_is() { [ "$(calls)" = "$1" ]; }
waiters() { find "$A_DIR/waiters" -type p 2>/dev/null | wc -l | tr -d ' '; }
alive() { kill -0 "$1" 2>/dev/null; }
dead() { ! kill -0 "$1" 2>/dev/null; }
stop() { kill "$1" 2>/dev/null; wait "$1" 2>/dev/null; }
now_ms() { /usr/bin/python3 -c 'import time; print(int(time.time()*1000))'; }

# --- streaming watch -------------------------------------------------------------
ev a working
ev a awaiting "need input"
ev b working
ev a working
ev a done "a done"
TA="$(tid a)"
TB="$(tid b)"
eq "setup: 5 events" "$(journal_count)" "5"

start_watch s1
P1=$WPID
check "streaming watch registers a wake FIFO" wait_for 5 waiters_is 1
sleep 0.3
eq "streaming watch with no --after emits nothing for old events" "$(nlines "$OUT/s1")" "0"
ev b awaiting "b asks"
ev b working
check "streaming watch emits live events" wait_for 5 lines_is "$OUT/s1" 2
ev b done "b done"
check "...in order" wait_for 5 lines_is "$OUT/s1" 3
eq "emitted lines are exactly the journal events" "$(jq -cS . "$OUT/s1")" "$(tail -n3 "$JOURNAL" | jq -cS .)"
check "the watcher is blocked, not exited" alive "$P1"
stop "$P1"
check "SIGTERM removes the wake FIFO" test "$(waiters)" = 0

# Reconnect resumes by sequence.
start_watch s2 --after 3
P2=$WPID
check "watch --after 3 replays events 4..N and then blocks" wait_for 5 lines_is "$OUT/s2" 5
eq "resumed from the cursor" "$(jq -r .sequence "$OUT/s2" | paste -sd, -)" "4,5,6,7,8"
check "...still waiting for live events" alive "$P2"
ev a working
check "...and gets the next one" wait_for 5 lines_is "$OUT/s2" 6
eq "no event twice" "$(jq -r .sequence "$OUT/s2" | sort | uniq -d | wc -l | tr -d ' ')" "0"
stop "$P2"

# Filters.
start_watch f1 "$TB"
start_watch f2 --status done
start_watch f3 "$TA" --status awaiting,done
check "three filtered watchers registered" wait_for 5 waiters_is 3
ev a done "second done"
ev b awaiting "b again"
ev b done "b second done"
check "thread filter" wait_for 5 lines_is "$OUT/f1" 2
sleep 0.3
eq "thread filter: only that thread" "$(jq -r .thread_id "$OUT/f1" | sort -u)" "$TB"
eq "status filter" "$(jq -r .status "$OUT/f2" | sort -u)" "done"
eq "status filter count" "$(nlines "$OUT/f2")" "2"
eq "thread + status list filter" "$(jq -r '[.thread_id,.status] | join(" ")' "$OUT/f3" | paste -sd, -)" "$TA done"
cleanup_watchers
sleep 0.2

# Caller tag filter (nothing in P1 sets a tag: set it in the record).
jq '.caller_tag = "tag-1"' "$A_DIR/threads/$TA.json" >"$SANDBOX/t.json" && cp "$SANDBOX/t.json" "$A_DIR/threads/$TA.json"
start_watch c1 --caller-tag tag-1
check "caller tag watcher registered" wait_for 5 waiters_ge 1
ev b working
ev a working
check "caller tag filter" wait_for 5 lines_is "$OUT/c1" 1
sleep 0.2
eq "caller tag: only the tagged thread, tag in the event" "$(jq -c '[.thread_id,.caller_tag]' "$OUT/c1")" "[\"$TA\",\"tag-1\"]"
cleanup_watchers

# Usage and unknown thread.
auth_rw watch not-a-uuid >/dev/null 2>&1
eq "watch with a malformed id exits 64" "$?" "64"
auth_rw watch --after -1 >/dev/null 2>&1
eq "watch with a negative cursor exits 64" "$?" "64"
auth_rw watch --status sleeping >/dev/null 2>&1
eq "watch with an unknown status exits 64" "$?" "64"
auth_rw watch --until done >/dev/null 2>&1
eq "--until without an id exits 64" "$?" "64"
auth_rw watch "$TA" --until done --status done >/dev/null 2>&1
eq "--until with --status exits 64" "$?" "64"
auth_rw watch "$(new_uuid)" >/dev/null 2>&1
eq "streaming watch of an unknown thread exits 44" "$?" "44"
auth_rw watch "$(new_uuid)" --until done >/dev/null 2>&1
eq "one-shot watch of an unknown thread exits 44" "$?" "44"

# --- one-shot --until -----------------------------------------------------------------
ev o done "one-shot done"
TO="$(tid o)"
t0="$(now_ms)"
out="$(auth_rw watch "$TO" --until awaiting,done)"
rc=$?
t1="$(now_ms)"
eq "one-shot on a matching state exits 0" "$rc" "0"
eq "...prints exactly one event" "$(wc -l <<<"$out" | tr -d ' ')" "1"
eq "...the event that set the current status" "$(jq -r .event_id <<<"$out")" "$(journal_lines | jq -r --arg t "$TO" 'select(.thread_id==$t) | .event_id' | tail -n1)"
check "...returns immediately (no wait)" test $((t1 - t0)) -lt 1500
eq "...registered no lingering waiter" "$(waiters)" "0"

# Blocks while the state does not match, returns on the transition.
ev w working
TW="$(tid w)"
start_watch o1 "$TW" --until awaiting,done
PO=$WPID
check "one-shot blocks: waiter registered" wait_for 5 waiters_is 1
sleep 1.5
check "...still blocked a second later" alive "$PO"
eq "...and has printed nothing" "$(nlines "$OUT/o1")" "0"
cpu1="$(ps -o time= -p "$PO" | tr -d ' ')"
sleep 1.5
cpu2="$(ps -o time= -p "$PO" | tr -d ' ')"
eq "...and burned no CPU while waiting (cumulative CPU time unchanged over 1.5 s)" "$cpu2" "$cpu1"
eq "...in a sleeping state" "$(ps -o state= -p "$PO" | tr -d ' ' | cut -c1)" "S"
ev w working
sleep 0.5
check "a non-matching event does not release it" alive "$PO"
ev w awaiting "w asks"
check "a matching event releases it" wait_for 5 dead "$PO"
wait "$PO"
eq "...with exit 0" "$?" "0"
eq "...and prints that one event" "$(jq -c '[.status,.message]' "$OUT/o1")" '["awaiting","w asks"]'
eq "...one line only" "$(nlines "$OUT/o1")" "1"
eq "...and removes its FIFO" "$(waiters)" "0"

# --after: wait for a later turn even when the state already matches.
seq_now="$(jq -r .sequence "$JOURNAL" | tail -n1)"
start_watch o2 "$TW" --until awaiting,done --after "$seq_now"
PO2=$WPID
sleep 0.8
check "--after at the head blocks although the status already matches" alive "$PO2"
ev w working
ev w done "w finished"
check "...returns on the first matching event newer than the cursor" wait_for 5 dead "$PO2"
eq "...which is the Done" "$(jq -r .message "$OUT/o2")" "w finished"
older=$((seq_now - 1))
out="$(auth_rw watch "$TW" --until awaiting --after "$older")"
eq "--after with a newer matching event already journaled returns it at once" "$(jq -r .sequence <<<"$out")" "$seq_now"
# working target while done.
start_watch o3 "$TW" --until working
PO3=$WPID
sleep 0.5
check "--until working blocks while done" alive "$PO3"
ev w working
check "...and returns on working" wait_for 5 dead "$PO3"
eq "...with a null message" "$(jq -c .message "$OUT/o3")" "null"

# Expired cursors.
ev x working
ev y working
auth_rw prune-journal --older-than-seconds 0
first="$(jq -r .first_sequence "$A_DIR/journal-meta.json")"
ev x done "x end"
ev y awaiting "y asks"
out="$(auth_rw watch "$(tid x)" --until done --after 1)"
rc=$?
eq "one-shot with an expired --after exits 10" "$rc" "10"
eq "...with one cursor_expired object" "$(jq -c . <<<"$out")" "{\"record\":\"cursor_expired\",\"after\":1,\"first_sequence\":$first}"
eq "...and exactly one line" "$(wc -l <<<"$out" | tr -d ' ')" "1"
check "an expired one-shot leaves no waiter" test "$(waiters)" = 0
start_watch e1 --after 1
PE=$WPID
check "streaming watch with an expired cursor: cursor_expired + snapshots" wait_for 5 lines_ge "$OUT/e1" 1
sleep 0.5
head -n1 "$OUT/e1" | jq -e --argjson f "$first" '.record == "cursor_expired" and .after == 1 and .first_sequence == $f' >/dev/null
eq "first record is cursor_expired" "$?" "0"
check "snapshots cover every thread with a status" bash -c 'jq -e "length >= 6" <(jq -s . <(tail -n +2 "$1" | jq -c "select(.record==\"snapshot\")")) >/dev/null' _ "$OUT/e1"
eq "snapshot of y reflects its current status" "$(jq -c 'select(.record=="snapshot" and .thread_id=="'"$(tid y)"'") | [.status,.controller,.control_epoch,.caller_tag,.root]' "$OUT/e1")" '["awaiting","fakeworker",1,null,null]'
check "snapshot fields" bash -c 'tail -n +2 "$1" | head -n1 | jq -e "keys == [\"caller_tag\",\"control_epoch\",\"controller\",\"record\",\"root\",\"status\",\"status_event_sequence\",\"thread_id\"]" >/dev/null' _ "$OUT/e1"
n_before="$(nlines "$OUT/e1")"
ev y working
check "then live events continue" wait_for 5 lines_is "$OUT/e1" $((n_before + 1))
eq "...live event is a journal event, not a snapshot" "$(tail -n1 "$OUT/e1" | jq -r '.status + " " + (.event_id | length | tostring)')" "working 36"
stop "$PE"
ev y awaiting "y again"
start_watch e2 --after 1 --status awaiting
PE2=$WPID
check "expired + status filter: snapshots are filtered too" wait_for 5 lines_ge "$OUT/e2" 2
sleep 0.3
eq "...only awaiting snapshots after the cursor_expired line" "$(tail -n +2 "$OUT/e2" | jq -r .status | sort -u)" "awaiting"
stop "$PE2"
# A cursor in the future is not expired: it just waits.
start_watch e3 --after 99999
PE3=$WPID
sleep 0.5
check "a cursor ahead of the journal waits quietly" alive "$PE3"
eq "...and prints nothing" "$(nlines "$OUT/e3")" "0"
stop "$PE3"

# --- no missed transition between check and wait (race) --------------------------------
fail_race=0
for i in $(seq 1 24); do
  s="race$i"
  ev "$s" working
  T="$(tid "$s")"
  case $((i % 3)) in
    0) # watch first, commit at once
      "$AUTH" threads watch "$T" --until done >"$OUT/r$i" 2>&1 &
      WR=$!
      ev "$s" done "r$i"
      ;;
    1) # both started together: they race for the lock
      "$AUTH" threads watch "$T" --until done >"$OUT/r$i" 2>&1 &
      WR=$!
      ev "$s" done "r$i" &
      EV=$!
      wait "$EV"
      ;;
    2) # commit first, then watch (the immediate path)
      ev "$s" done "r$i"
      "$AUTH" threads watch "$T" --until done >"$OUT/r$i" 2>&1 &
      WR=$!
      ;;
  esac
  if ! wait_for 10 dead "$WR"; then
    fail_race=$((fail_race + 1))
    kill "$WR" 2>/dev/null
    printf '     race %d: watch never returned (missed transition)\n' "$i"
  else
    wait "$WR"
    rc=$?
    got="$(jq -r .message "$OUT/r$i" 2>/dev/null)"
    if [ "$rc" != 0 ] || [ "$got" != "r$i" ]; then
      fail_race=$((fail_race + 1))
      printf '     race %d: rc=%s out=%s\n' "$i" "$rc" "$(cat "$OUT/r$i")"
    fi
  fi
done
eq "24 racing watch/commit pairs: none missed" "$fail_race" "0"
eq "...and no waiter FIFO left behind" "$(waiters)" "0"

# A killed (not terminated) watcher leaves a FIFO that the next ingest removes.
start_watch k1 "$TW" --until awaiting
PK=$WPID
check "waiter registered" wait_for 5 waiters_is 1
kill -9 "$PK"
wait "$PK" 2>/dev/null
eq "SIGKILL leaves the FIFO behind" "$(waiters)" "1"
ev w awaiting "poke"
eq "the next commit removes the dead watcher's FIFO (ENXIO)" "$(waiters)" "0"

# stdin is never read: `ssh -n` closes the remote stdin pipe at once, and a
# one-shot wait must survive that.
( sleep 0.2; ) | SSH_CONNECTION="1 2 3 4" "$AUTH" threads watch >"$OUT/eof" 2>&1 &
PEOF=$!
WPIDS+=("$PEOF")
sleep 1
check "under sshd a closed stdin pipe does not end the watch" alive "$PEOF"
SSH_CONNECTION="1 2 3 4" "$AUTH" threads watch </dev/null >"$OUT/devnull" 2>&1 &
PDN=$!
WPIDS+=("$PDN")
sleep 0.8
check "under sshd stdin </dev/null does not end the watch" alive "$PDN"
cleanup_watchers

# --- watch from the laptop: over the fake ssh -------------------------------------------
: >"$FAKE_SSH_LOG"
ev lo done "laptop one-shot"
TLO="$(tid lo)"
out="$(laptop_rw watch "$TLO" --until done)"
eq "laptop one-shot goes over ssh and returns the event" "$(jq -r .message <<<"$out")" "laptop one-shot"
check "...as rw threads watch on the authority" bash -c 'grep -q "rw-authority.* threads watch .*--until done" "$1"' _ "$FAKE_SSH_LOG"
laptop_rw watch "$TLO" --until done --after 1 >/dev/null 2>&1
eq "laptop one-shot expired cursor relays exit 10" "$?" "10"
laptop_rw watch "$(new_uuid)" --until done >/dev/null 2>&1
eq "laptop relays exit 44" "$?" "44"
laptop_rw watch not-a-uuid >/dev/null 2>&1
eq "laptop validates arguments before ssh (64)" "$?" "64"
"$RW" threads watch --after 1 >"$OUT/lw" 2>&1 &
PL=$!
WPIDS+=("$PL")
check "laptop streaming watch relays the stream" wait_for 8 lines_ge "$OUT/lw" 3
eq "...as journal events or snapshots, valid NDJSON" "$(jq -c . "$OUT/lw" >/dev/null 2>&1 && echo ok)" "ok"
ev w working
base="$(nlines "$OUT/lw")"
last_relayed() { [ "$(jq -r 'select(.event_id != null) | .event_id' "$OUT/lw" | tail -n1)" = "$(tail -n1 "$JOURNAL" | jq -r .event_id)" ]; }
check "...and live events arrive through ssh" wait_for 5 last_relayed
: "$base"
cleanup_watchers
touch "$FAKE_SSH_DOWN"
laptop_rw watch "$TLO" --until done >/dev/null 2>&1
eq "laptop watch with the authority down: exit 6" "$?" "6"
rm -f "$FAKE_SSH_DOWN"

# --- global on-status hook (I11) -----------------------------------------------------------
HOOKDIR="$SANDBOX/hook"
mkdir -p "$HOOKDIR"
cat >"$HOOKDIR/record.sh" <<EOF
#!/usr/bin/env bash
# Records stdin, argv and environment; one file per invocation.
n=\$(/usr/bin/python3 -c 'import time; print(time.time_ns())')
mkdir -p "$HOOKDIR/calls"
cat >"$HOOKDIR/calls/\$n.tmp"
printf '%s\n' "\$@" >"$HOOKDIR/calls/\$n.argv"
env >"$HOOKDIR/calls/\$n.env"
mv "$HOOKDIR/calls/\$n.tmp" "$HOOKDIR/calls/\$n.json"
exit 0
EOF
chmod +x "$HOOKDIR/record.sh"
threads_shadow "\"on_status\": [\"$HOOKDIR/record.sh\", \"static-arg\"]"
calls() { ls "$HOOKDIR/calls" 2>/dev/null | grep -c '\.json$' || true; }
callf() { ls "$HOOKDIR/calls"/*.json 2>/dev/null | sort | sed -n "${1}p"; }
ev h working
check "hook runs for a committed Working event" wait_for 10 calls_is 1
payload="$(cat "$(callf 1)")"
eq "hook gets the event JSON on stdin" "$(jq -cS . <<<"$payload")" "$(tail -n1 "$JOURNAL" | jq -cS .)"
eq "hook argv is the configured array, nothing interpolated" "$(cat "$(callf 1 | sed s/json/argv/)")" "static-arg"
inj='$(touch '"$SANDBOX"'/pwned) `touch '"$SANDBOX"'/pwned2` ; x'
ev h done "$inj"
check "hook runs for Done" wait_for 10 calls_is 2
check "event text is not interpolated into the environment" bash -c '! grep -qF "pwned" "$1"' _ "$(callf 2 | sed s/json/env/)"
check "event text did not execute" test ! -e "$SANDBOX/pwned" -a ! -e "$SANDBOX/pwned2"
eq "stdin carries the message as data" "$(jq -r .message "$(callf 2)")" "$inj"
check "hooks directory holds no stale payloads" wait_for 10 bash -c '! ls "$1"/*.json >/dev/null 2>&1' _ "$A_DIR/hooks"
check "hook.log records the exit status" wait_for 10 bash -c 'test "$(grep -c "\"exit\":0" "$1")" = 2' _ "$A_DIR/hooks/hook.log"
check "hook.log names argv0 and a duration" bash -c 'jq -e ".argv0 != null and (.duration_ms|type)==\"number\" and .event_id != null" "$1" >/dev/null' _ <(head -n1 "$A_DIR/hooks/hook.log")
eq "hook.log is 0600" "$(mode_of "$A_DIR/hooks/hook.log")" "600"

# A duplicate neither appends nor runs the hook twice.
dupev="$(evt_json status fakeworker claude h working)"
ingest_auth "$dupev" >/dev/null
check "dup setup: hook ran for the first copy" wait_for 10 calls_is 3
n="$(journal_count)"
ingest_auth "$dupev" "$dupev" >/dev/null
sleep 1
eq "duplicate: nothing appended" "$(journal_count)" "$n"
eq "duplicate: hook did not run again" "$(calls)" "3"
# A rejected stale event and a noop never run the hook either.
ingest_auth "$(evt_json status fakeworker claude h working)" >/dev/null
sleep 0.6
eq "noop: no hook" "$(calls)" "3"

# A hook that sleeps past the timeout is killed (process group) and logged,
# and ingest does not wait for it.
cat >"$HOOKDIR/slow.sh" <<EOF
#!/usr/bin/env bash
mkdir "$HOOKDIR/slow.lock" 2>/dev/null || exit 0
echo \$\$ >"$HOOKDIR/slow.pid"
sleep 60 &
echo \$! >"$HOOKDIR/slow.child"
wait
EOF
chmod +x "$HOOKDIR/slow.sh"
threads_shadow "\"on_status\": [\"$HOOKDIR/slow.sh\"], \"on_status_timeout_seconds\": 2"
ev sl working
t0="$(now_ms)"
ev sl done "slow hook"
t1="$(now_ms)"
check "ingest with a 60 s hook returns promptly (well under the 2 s timeout)" test $((t1 - t0)) -lt 1800
check "the slow hook started" wait_for 10 test -s "$HOOKDIR/slow.child"
HP="$(cat "$HOOKDIR/slow.pid")"
HC="$(cat "$HOOKDIR/slow.child")"
check "slow hook and its child are running" bash -c 'kill -0 "$1" && kill -0 "$2"' _ "$HP" "$HC"
# More events commit while the hook is still running.
t0="$(now_ms)"
ev sl working
ev sl awaiting "still committing"
t1="$(now_ms)"
check "later commits are not delayed by the running hook" test $((t1 - t0)) -lt 2500
check "after the timeout the hook is killed" wait_for 8 dead "$HP"
check "...and so is its child (process group)" wait_for 3 dead "$HC"
check "hook.log records the timeout" wait_for 10 bash -c 'grep -q "\"timeout\":true" "$1"' _ "$A_DIR/hooks/hook.log"
eq "all slow-hook events are in the journal" "$(journal_lines | jq -r --arg t "$(tid sl)" 'select(.thread_id==$t) | .status' | paste -sd, -)" "working,done,working,awaiting"
rm -rf "$HOOKDIR/slow.pid" "$HOOKDIR/slow.child" "$HOOKDIR/slow.lock"

# A failing hook is logged and does not matter.
cat >"$HOOKDIR/fail.sh" <<'EOF'
#!/usr/bin/env bash
cat >/dev/null
exit 3
EOF
chmod +x "$HOOKDIR/fail.sh"
threads_shadow "\"on_status\": [\"$HOOKDIR/fail.sh\"]"
ev fl working
check "failing hook: exit status logged" wait_for 10 bash -c 'grep -q "\"exit\":3" "$1"' _ "$A_DIR/hooks/hook.log"
ev fl done "after a failing hook"
eq "failing hook: the journal is unaffected" "$(journal_lines | jq -r --arg t "$(tid fl)" 'select(.thread_id==$t) | .status' | paste -sd, -)" "working,done"
# A missing executable.
threads_shadow "\"on_status\": [\"$HOOKDIR/does-not-exist\"]"
ev ms working
check "missing hook binary: spawn error logged" wait_for 10 bash -c 'grep -q "\"error\":\"spawn:" "$1"' _ "$A_DIR/hooks/hook.log"
eq "missing hook binary: ingest unaffected" "$(journal_lines | jq -r --arg t "$(tid ms)" 'select(.thread_id==$t) | .status')" "working"
# Invalid on_status values disable the hook and are logged.
for bad in '"echo hi"' '[]' '["ok", 3]' '{"a":1}'; do
  threads_shadow "\"on_status\": $bad"
  : >"$A_DIR/hooks/hook.log"
  ev "bad$RANDOM" working
  check "on_status $bad: disabled and logged" wait_for 3 bash -c 'grep -q "on_status_invalid" "$1"' _ "$A_DIR/hooks/hook.log"
done
eq "no hook ran for those" "$(calls)" "3"
threads_shadow
before="$(calls)"
ev nh working
sleep 0.4
eq "on_status null: no hook" "$(calls)" "$before"

# --- retention from ingest (I13) -------------------------------------------------------------
threads_shadow '"recent_days": 0.00002'
jq '.last_pruned_at = 0' "$A_DIR/journal-meta.json" >"$SANDBOX/m.json" && cp "$SANDBOX/m.json" "$A_DIR/journal-meta.json"
sleep 2
ev ret working
eq "an ingest prunes events older than recent_days when an hour has passed" "$(journal_count)" "1"
eq "...and first_sequence moved to the survivor" "$(jq -r .first_sequence "$A_DIR/journal-meta.json")" "$(jq -r .sequence "$JOURNAL")"
ev ret done "kept"
eq "...and the next ingest does not prune again within the hour" "$(journal_count)" "2"

bad_modes="$(find "$A_STATE" \( -type f ! -perm 600 \) -o \( -type d ! -perm 700 \) -o \( -type p ! -perm 600 \) 2>/dev/null | wc -l | tr -d ' ')"
eq "authority state (journal, FIFOs, hooks): files 0600, dirs 0700" "$bad_modes" "0"

finish
