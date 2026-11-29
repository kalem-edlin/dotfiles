#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
# shellcheck disable=SC1010,SC2010 # "done" is an argument word here, not a keyword
# Thread mirroring v2, P0: the mode gate (I1), state namespace and
# permissions (I2), host identity (I3), authority records, epochs, dedupe and
# worktree locks (I4, I5, I8), pin, retention (I13). Sandbox homes, a fake
# ssh and no tmux server: see lib.sh and threads_lib.sh.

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

check "py_compile: rwthreads.py" /usr/bin/python3 -c \
  'import sys; compile(open(sys.argv[1]).read(), sys.argv[1], "exec")' "$THREADS_PY"
check "rwthreads.py is executable with the system python shebang" \
  bash -c '[ -x "$1" ] && [ "$(head -n1 "$1")" = "#!/usr/bin/python3" ]' _ "$THREADS_PY"

v2_dirs() { find "$SANDBOX" -name 'thread-mirror-v2*' 2>/dev/null | wc -l | tr -d ' '; }

# --- P0: off creates nothing and refuses (I1) ----------------------------------
off_case() { # <label> <config-body or ->
  local label="$1" body="$2" out rc sub
  if [ "$body" = "-" ]; then threads_config ""; else threads_config "$body"; fi
  : >"$FAKE_SSH_LOG"
  for sub in whoami "watch" "show 00000000-0000-4000-8000-000000000000" "pin x" "ingest" "process-spool" "prune-journal"; do
    # shellcheck disable=SC2086 # word splitting of the subcommand is intended
    out="$("$RW" threads $sub 2>&1 </dev/null)"
    rc=$?
    eq "off ($label): rw threads $sub exits 7" "$rc" "7"
    eq "off ($label): rw threads $sub message" "$out" "rw threads: thread mirroring is off (thread_mirroring.mode)"
  done
  eq "off ($label): no v2 state anywhere in the sandbox" "$(v2_dirs)" "0"
  eq "off ($label): no ssh was started" "$(wc -l <"$FAKE_SSH_LOG" | tr -d ' ')" "0"
  p2_gate_case "off ($label)" "thread mirroring is off (thread_mirroring.mode)"
}

# p2_gate_case <label> <message> -- every P2 command exits 7 with the gate
# message and creates nothing, starts no process, calls neither ssh nor
# watchman (the config is already set by the caller).
p2_gate_case() {
  local label="$1" msg="$2" sub out rc procs_before
  : >"$FAKE_SSH_LOG"
  : >"$FAKE_WATCHMAN_LOG"
  procs_before="$(p2_procs_matching rwthreads)"
  rm -rf "$SANDBOX/explicit-state"
  for sub in "${P2_COMMANDS[@]}"; do
    # shellcheck disable=SC2086 # word splitting of the subcommand is intended
    out="$(THREAD_MIRROR_STATE_DIR="$SANDBOX/explicit-state" "$RW" threads $sub 2>&1 </dev/null)"
    rc=$?
    eq "$label: P2 rw threads $sub exits 7" "$rc" "7"
    eq "$label: P2 rw threads $sub message" "$out" "rw threads: $msg"
  done
  eq "$label: P2 commands created no thread-mirror-v2 path" "$(v2_dirs)" "0"
  check "$label: P2 commands did not create THREAD_MIRROR_STATE_DIR" test ! -e "$SANDBOX/explicit-state"
  eq "$label: P2 commands made no ssh call" "$(wc -l <"$FAKE_SSH_LOG" | tr -d ' ')" "0"
  eq "$label: P2 commands made no watchman call" "$(wc -l <"$FAKE_WATCHMAN_LOG" | tr -d ' ')" "0"
  eq "$label: P2 commands left no process behind" "$(p2_procs_matching rwthreads)" "$procs_before"
}
off_case "no block" -
off_case "mode off" '"mode": "off", "authority": "fakeworker"'
off_case "no mode key" '"authority": "fakeworker"'
off_case "unknown mode" '"mode": "turbo", "authority": "fakeworker"'
off_case "mode of wrong type" '"mode": 3, "authority": "fakeworker"'
rm -f "$SANDBOX/config.json"
out="$("$RW" threads whoami 2>&1)"
eq "off (no config file): exit 7 message" "$out" "rw threads: thread mirroring is off (thread_mirroring.mode)"
threads_config '"mode": "off"'
THREAD_MIRROR_STATE_DIR="$SANDBOX/explicit-state" "$RW" threads whoami >/dev/null 2>&1
check "off: THREAD_MIRROR_STATE_DIR is not created" test ! -e "$SANDBOX/explicit-state"

# The tap-side raw record is neither read nor consumed while off.
mkdir -p "$L_STATE/spool"
echo '{"kind":"pi-status"}' >"$L_STATE/spool/0-1-x.raw"
"$RW" threads process-spool >/dev/null 2>&1
check "off: process-spool leaves a raw record untouched" test -f "$L_STATE/spool/0-1-x.raw"
rm -rf "$L_STATE"

# control: accepted by the schema, not built (I1).
threads_config '"mode": "control", "authority": "fakeworker"'
out="$("$RW" threads whoami 2>&1)"
rc=$?
eq "control: exit 7" "$rc" "7"
eq "control: message" "$out" "rw threads: control mode is not built yet (P3)"
eq "control: nothing created" "$(v2_dirs)" "0"
p2_gate_case "control" "control mode is not built yet (P3)"

# Existing rw commands are unchanged: usage still lists them and the
# dispatcher still rejects an unknown command (and now lists threads).
usage="$("$RW" --help 2>&1)"
for c in handoff handback bg request open switch forget reclaim status close doctor; do
  check "rw --help still lists $c" grep -q "^  $c" <<<"$usage"
done
check "rw --help lists threads" grep -q '^  threads' <<<"$usage"
"$RW" nosuchcommand >/dev/null 2>&1
eq "rw unknown command still exits 64" "$?" "64"
"$RW" >/dev/null 2>&1
eq "rw with no command still exits 64" "$?" "64"
check "rw config.json default: mode off, authority mini" bash -c \
  'jq -e ".thread_mirroring == {mode:\"off\",authority:\"mini\",recent_days:30,on_status:null,on_status_timeout_seconds:5,first_generation_cap_bytes:1073741824,never_mirror:[\"Developer/tools\",\"Developer/ghidra_proj\"],client_heartbeat_seconds:60,absent_after_seconds:120,safety_pass_seconds:120}" "$1" >/dev/null' _ "$RW_PLUGIN/config.json"

# --- shadow: host identity (I3) -------------------------------------------------
threads_shadow
out="$(laptop_rw whoami --json)"
eq "whoami laptop json" "$out" '{"host":"laptop","authority":"fakeworker","mode":"shadow","is_authority":false}'
out="$(auth_rw whoami --json)"
eq "whoami authority json" "$out" '{"host":"fakeworker","authority":"fakeworker","mode":"shadow","is_authority":true}'
check "whoami text form" bash -c '"$@" | grep -q "^is_authority: yes"' _ "$SANDBOX/rw-authority" threads whoami
check "rw threads --help prints the usage" bash -c '"$1" threads --help | grep -q "^usage: rw threads"' _ "$RW"
"$RW" threads >/dev/null 2>&1
eq "rw threads with no subcommand exits 64" "$?" "64"
"$RW" threads frobnicate >/dev/null 2>&1
eq "rw threads with an unknown subcommand exits 64" "$?" "64"
laptop_rw whoami --bogus >/dev/null 2>&1
eq "whoami rejects unknown flag with 64" "$?" "64"

# Host identity, amended I3: RW_THREADS_HOST, else a worker/authority
# hostname (persisted), else a host-alias naming a worker, else `laptop`.
whoami_host() { env -u RW_THREADS_HOST RW_THREADS_FAKE_HOSTNAME="$1" "$RW" threads whoami --json | jq -r .host; }
eq "unknown hostname is laptop" "$(whoami_host some-random-host.local)" "laptop"
check "unknown hostname creates no host-alias file" test ! -e "$L_STATE/host-alias"
eq "the real hostname (unknown to the config) is laptop" "$(env -u RW_THREADS_HOST -u RW_THREADS_FAKE_HOSTNAME "$RW" threads whoami --json | jq -r .host)" "laptop"
check "the real hostname creates no host-alias file" test ! -e "$L_STATE/host-alias"
mkdir -p "$L_STATE"
echo pinned-name >"$L_STATE/host-alias"
eq "a stale non-worker host-alias is ignored: laptop" "$(whoami_host some-random-host)" "laptop"
eq "a stale non-worker host-alias file is untouched" "$(cat "$L_STATE/host-alias")" "pinned-name"
echo fakeworker >"$L_STATE/host-alias"
eq "host-alias naming a worker wins for an unknown hostname" "$(whoami_host mac)" "fakeworker"
echo fakeworker >"$L_STATE/host-alias"
eq "a worker hostname wins over host-alias (case and domain ignored)" "$(whoami_host FakeWorker.example.com)" "fakeworker"
rm -rf "$L_STATE"
eq "worker hostname resolves to its alias" "$(whoami_host fakeworker.tail1234.ts.net)" "fakeworker"
eq "worker alias persisted to host-alias" "$(cat "$L_STATE/host-alias")" "fakeworker"
eq "host-alias is 0600" "$(mode_of "$L_STATE/host-alias")" "600"
eq "state dir is 0700" "$(mode_of "$L_STATE")" "700"
echo stale >"$L_STATE/host-alias"
eq "a worker hostname repairs a stale host-alias" "$(whoami_host fakeworker)" "fakeworker"
eq "stale host-alias rewritten" "$(cat "$L_STATE/host-alias")" "fakeworker"
rm -rf "$L_STATE"
mkdir -p "$L_STATE"
echo fakeworker >"$L_STATE/host-alias"
eq "host-alias naming the authority gives the authority" "$(whoami_host mac)" "fakeworker"
eq "RW_THREADS_HOST still wins over everything" "$(RW_THREADS_HOST=elsewhere RW_THREADS_FAKE_HOSTNAME=fakeworker "$RW" threads whoami --json | jq -r .host)" "elsewhere"
eq "an invalid RW_THREADS_HOST falls through to the hostname rule" "$(RW_THREADS_HOST='bad host' RW_THREADS_FAKE_HOSTNAME=mac "$RW" threads whoami --json | jq -r .host)" "fakeworker"
rm -rf "$L_STATE"

# --- authority records (I4, I5, I8) ---------------------------------------------
ROOT_A="Developer/proj-a"
r="$(ingest_auth "$(evt_json bind laptop claude s1 "" "" "{\"root\":\"$ROOT_A\"}")")"
T1="$(jq -r .thread_id <<<"$r")"
eq "bind: committed with no sequence" "$(jq -c '[.result,.sequence,.control_epoch]' <<<"$r")" '["committed",null,1]'
check "thread id is a UUID" bash -c '[[ "$1" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]]' _ "$T1"
check "bind adds no journal entry" test "$(journal_count)" = 0
TH="$A_DIR/threads/$T1.json"
check "thread record has the I5 schema" bash -c '
  jq -e "(.schema==\"thread-mirror-v2/thread\") and .version==1 and (keys | sort) == ([\"bindings\",\"caller_tag\",\"control_epoch\",\"controller\",\"created_at\",\"error\",\"last_activity_at\",\"latest_conversation_generation\",\"latest_source_generation\",\"pending\",\"pinned\",\"provider\",\"root\",\"root_id\",\"schema\",\"status\",\"status_event_sequence\",\"status_sequence\",\"thread_id\",\"updated_at\",\"version\",\"worktree_lock\"] | sort)" "$1" >/dev/null' _ "$TH"
eq "thread record: controller/epoch/status" "$(jq -c '[.controller,.control_epoch,.status,.pinned,.caller_tag]' "$TH")" '["laptop",1,null,false,null]'
RID="$(printf '%s' "$ROOT_A" | cksum | awk '{print $1}')"
eq "root_id is rw_root_id (cksum)" "$(jq -r .root_id "$TH")" "$RID"
eq "worktree lock held by the thread" "$(jq -r .worktree_lock "$TH")" "$RID"
eq "lock file names the thread" "$(jq -r .thread_id "$A_DIR/worktree-locks/$RID.json")" "$T1"
eq "binding file maps the session to the thread" "$(tr -d '\n' <"$A_DIR/bindings/claude--s1")" "$T1"

# Event ids are UUIDs and sequences are monotonic.
ingest_auth "$(evt_json status laptop claude s1 working)" "$(evt_json status laptop claude s1 awaiting 'need input')" \
  "$(evt_json status laptop claude s1 working)" "$(evt_json status laptop claude s1 done 'all done')" >/dev/null
eq "journal sequences are 1..4" "$(journal_lines | jq -r .sequence | paste -sd, -)" "1,2,3,4"
eq "journal statuses in order" "$(journal_statuses)" "working,awaiting,working,done"
check "every event id is a UUID" bash -c '! jq -r .event_id "$1" | grep -qvE "^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$"' _ "$JOURNAL"
eq "thread_status_sequence is per thread" "$(journal_lines | jq -r .thread_status_sequence | paste -sd, -)" "1,2,3,4"
eq "event carries the spec fields" "$(head -n1 "$JOURNAL" | jq -r 'keys | sort | join(",")')" \
  "caller_tag,committed_at,control_epoch,event_id,host,message,message_truncated,occurred_at,provider,root,sequence,status,thread_id,thread_status_sequence"
eq "working has a null message" "$(head -n1 "$JOURNAL" | jq -c .message)" "null"
eq "thread record follows the journal" "$(jq -c '[.status,.status_sequence,.status_event_sequence]' "$TH")" '["done",4,4]'

# --- dedupe ---------------------------------------------------------------------
dup="$(evt_json status laptop claude s1 awaiting 'dup me')"
a="$(ingest_auth "$dup" | jq -r .result)"
b="$(ingest_auth "$dup" | jq -r .result)"
eq "first ingest commits" "$a" "committed"
eq "replay is a duplicate" "$b" "duplicate"
eq "duplicate did not append" "$(journal_count)" "5"
c="$(ingest_auth "$dup" "$dup" | jq -r .result | paste -sd, -)"
eq "replayed twice in one batch: both duplicates" "$c" "duplicate,duplicate"
eq "duplicate result keeps the sequence" "$(ingest_auth "$dup" | jq -r .sequence)" "5"

# --- noop rules (I8 step 5) -------------------------------------------------------
ingest_auth "$(evt_json status laptop claude s1 working)" >/dev/null
n0="$(journal_count)"
r="$(ingest_auth "$(evt_json status laptop claude s1 working)")"
eq "working while working is a noop" "$(jq -r .result <<<"$r")" "noop"
eq "noop did not append" "$(journal_count)" "$n0"
noopev="$(evt_json status laptop claude s1 working)"
ingest_auth "$noopev" >/dev/null
ingest_auth "$(evt_json status laptop claude s1 done fin)" >/dev/null
r="$(ingest_auth "$noopev")"
eq "a replayed noop stays a noop (not appended later)" "$(jq -r .result <<<"$r")" "noop"
n1="$(journal_count)"
r="$(ingest_auth "$(evt_json status laptop claude s1 done '' '{"only_if_status":"working"}')")"
eq "conditional done is dropped when the thread is not working" "$(jq -r .result <<<"$r")" "noop"
eq "conditional noop did not append" "$(journal_count)" "$n1"
ingest_auth "$(evt_json status laptop claude s1 working)" >/dev/null
r="$(ingest_auth "$(evt_json status laptop claude s1 done '' '{"only_if_status":"working"}')")"
eq "conditional done applies when the thread is working" "$(jq -r .result <<<"$r")" "committed"
eq "conditional done carries a null message" "$(journal_lines | tail -n1 | jq -c '[.status,.message]')" '["done",null]'

# --- stale epochs and shadow observed takeover (I8 steps 3, 4) --------------------
r="$(ingest_auth "$(evt_json bind fakeworker claude s1 "" "" "{\"root\":\"$ROOT_A\"}")")"
eq "bind from the other host: takeover bumps the epoch" "$(jq -c '[.result,.control_epoch,.takeover]' <<<"$r")" '["committed",2,true]'
eq "controller moved" "$(jq -c '[.controller,.control_epoch,.worktree_lock]' "$TH")" "[\"fakeworker\",2,\"$RID\"]"
eq "the worktree lock moved with the thread (epoch 2)" "$(jq -c '[.thread_id,.control_epoch]' "$A_DIR/worktree-locks/$RID.json")" "[\"$T1\",2]"
n2="$(journal_count)"
stale="$(evt_json status laptop claude s1 working '' "{\"thread_id\":\"$T1\",\"control_epoch\":1}")"
r="$(ingest_auth "$stale")"
eq "old host at the old epoch is rejected as stale" "$(jq -c '[.result,.reason,.current_epoch]' <<<"$r")" '["rejected","stale_epoch",2]'
eq "stale event did not append" "$(journal_count)" "$n2"
eq "stale event logged in rejected.jsonl" "$(jq -r 'select(.reason=="stale_epoch") | .event.event_id' "$A_DIR/rejected.jsonl" | tail -n1)" "$(jq -r .event_id <<<"$stale")"
r="$(ingest_auth "$stale")"
eq "replaying the stale event is rejected again, same reason" "$(jq -c '[.result,.reason]' <<<"$r")" '["rejected","stale_epoch"]'
eq "...and is not logged twice" "$(grep -c "$(jq -r .event_id <<<"$stale")" "$A_DIR/rejected.jsonl")" "1"
ep() { printf '{"thread_id":"%s","control_epoch":%s}' "$T1" "$1"; }
e="$(evt_json status fakeworker claude s1 working '' "$(ep 1)")"
r="$(ingest_auth "$e")"
eq "new host at the old epoch is rejected too" "$(jq -r .reason <<<"$r")" "stale_epoch"
e="$(evt_json status laptop claude s1 working '' "$(ep 2)")"
r="$(ingest_auth "$e")"
eq "right epoch from a non-controller host is rejected" "$(jq -r .reason <<<"$r")" "not_controller"
r="$(ingest_auth "$(evt_json status laptop claude s1 working)")"
eq "no epoch from a non-controller host is rejected" "$(jq -r .reason <<<"$r")" "not_controller"
e="$(evt_json status fakeworker claude s1 working '' "$(ep 2)")"
r="$(ingest_auth "$e")"
eq "the controller at the current epoch commits" "$(jq -c '[.result,.control_epoch]' <<<"$r")" '["committed",2]'
eq "journal event carries the epoch and host" "$(journal_lines | tail -n1 | jq -c '[.host,.control_epoch]')" '["fakeworker",2]'
r="$(ingest_auth "$(evt_json bind laptop claude s1 "" "" "{\"root\":\"$ROOT_A\"}")")"
eq "handback bind: epoch 3, controller laptop" "$(jq -c '[.control_epoch,.takeover]' <<<"$r")" '[3,true]'
r="$(ingest_auth "$(evt_json bind laptop claude s1)")"
eq "a bind from the controller does not bump the epoch" "$(jq -r .control_epoch <<<"$r")" "3"

# --- worktree writer lock: two threads, one root ------------------------------------
r2="$(ingest_auth "$(evt_json bind laptop claude s2 "" "" "{\"root\":\"$ROOT_A\"}")")"
T2="$(jq -r .thread_id <<<"$r2")"
check "second session is a different thread" test "$T1" != "$T2"
eq "second thread gets worktree_lock null" "$(jq -c .worktree_lock "$A_DIR/threads/$T2.json")" "null"
eq "lock file still names the first thread" "$(jq -r .thread_id "$A_DIR/worktree-locks/$RID.json")" "$T1"
ingest_auth "$(evt_json status laptop claude s2 working)" >/dev/null
eq "the lockless thread still journals status" "$(journal_lines | tail -n1 | jq -r .thread_id)" "$T2"
eq "first thread still holds the lock" "$(jq -r .worktree_lock "$TH")" "$RID"
r3="$(ingest_auth "$(evt_json bind laptop pi s3 "" "" '{"root":"Developer/proj-b"}')")"
T3="$(jq -r .thread_id <<<"$r3")"
eq "a different root locks independently" "$(jq -r .worktree_lock "$A_DIR/threads/$T3.json")" "$(printf '%s' Developer/proj-b | cksum | awk '{print $1}')"
r4="$(ingest_auth "$(evt_json bind laptop claude s4)")"
eq "a thread with no root holds no lock" "$(jq -c '[.root,.worktree_lock]' "$A_DIR/threads/$(jq -r .thread_id <<<"$r4").json")" '[null,null]'
ingest_auth "$(evt_json bind laptop claude s2 "" "" "{\"root\":\"Developer/proj-b\"}")" >/dev/null
eq "moving the second thread to a held root keeps it lockless" "$(jq -c .worktree_lock "$A_DIR/threads/$T2.json")" "null"
ingest_auth "$(evt_json bind laptop claude s2 "" "" '{"root":"Developer/proj-c"}')" >/dev/null
eq "moving to a free root takes its lock" "$(jq -r .worktree_lock "$A_DIR/threads/$T2.json")" "$(printf '%s' Developer/proj-c | cksum | awk '{print $1}')"

# --- refused input ----------------------------------------------------------------
n3="$(journal_count)"
r="$(ingest_auth "$(evt_json status laptop claude 'a/b' working)")"
eq "session id outside [A-Za-z0-9._-] is refused" "$(jq -r .reason <<<"$r")" "bad_session_id"
check "...and creates no binding file" test ! -e "$A_DIR/bindings/claude--a/b"
r="$(ingest_auth "$(evt_json status laptop claude '../../x' working)")"
eq "path traversal in a session id is refused" "$(jq -r .reason <<<"$r")" "bad_session_id"
r="$(ingest_auth '{"event_id":"../../../etc/passwd","kind":"bind"}')"
eq "bad event id is refused" "$(jq -r .reason <<<"$r")" "bad_event_id"
r="$(ingest_auth "$(evt_json status laptop claude s1 sleeping)")"
eq "unknown status is refused" "$(jq -r .reason <<<"$r")" "bad_status"
r="$(ingest_auth "$(evt_json status laptop codex s9 working)")"
eq "unknown provider is refused" "$(jq -r .reason <<<"$r")" "bad_provider"
r="$(printf 'not json\n' | auth_rw ingest)"
eq "malformed line is refused, not fatal" "$(jq -r .reason <<<"$r")" "bad_json"
eq "refusals appended nothing" "$(journal_count)" "$n3"
laptop_rw ingest </dev/null >/dev/null 2>&1
eq "ingest on a non-authority host is refused" "$?" "1"
check "...and creates no authority store there" test ! -e "$L_STATE/authority"

# --- pin (D1) -------------------------------------------------------------------------
out="$(auth_rw pin "$T1")"
eq "pin prints" "$out" "pinned $T1"
eq "pin sets the flag" "$(jq -r .pinned "$TH")" "true"
check "pin does not change control or status" bash -c 'jq -e ".controller==\"laptop\" and .control_epoch==3 and .status==\"working\"" "$1" >/dev/null' _ "$TH"
auth_rw unpin "$T1" >/dev/null
eq "unpin clears the flag" "$(jq -r .pinned "$TH")" "false"
auth_rw pin "$(new_uuid)" >/dev/null 2>&1
eq "pin of an unknown thread exits 44" "$?" "44"
auth_rw pin not-a-uuid >/dev/null 2>&1
eq "pin with a malformed id exits 64" "$?" "64"
laptop_rw pin "$T1" >/dev/null
eq "pin from the laptop runs on the authority over ssh" "$(jq -r .pinned "$TH")" "true"
check "...through the sandbox ssh with the connect timeout" bash -c 'grep -q "threads pin" "$1"' _ "$FAKE_SSH_LOG"
laptop_rw unpin "$T1" >/dev/null
touch "$FAKE_SSH_DOWN"
laptop_rw pin "$T1" >/dev/null 2>&1
eq "pin with the authority unreachable exits 6" "$?" "6"
eq "...and changed nothing" "$(jq -r .pinned "$TH")" "false"
rm -f "$FAKE_SSH_DOWN"

# --- retention (I13) ---------------------------------------------------------------------
cnt="$(journal_count)"
auth_rw prune-journal --older-than-seconds 86400 >/dev/null
eq "prune keeps recent events" "$(journal_count)" "$cnt"
sleep 1.1
auth_rw prune-journal --older-than-seconds 1 >/dev/null
eq "prune drops events older than the window" "$(journal_count)" "0"
meta="$(cat "$A_DIR/journal-meta.json")"
eq "journal-meta first_sequence advances past pruned events" "$(jq -r '.first_sequence == .next_sequence' <<<"$meta")" "true"
ingest_auth "$(evt_json status laptop claude s3 working)" >/dev/null
eq "sequences continue after a prune" "$(journal_lines | jq -r .sequence)" "$(jq -r '.next_sequence - 1' "$A_DIR/journal-meta.json")"
check "thread records survive a prune" test -f "$TH"

# --- permissions (I2) ----------------------------------------------------------------------
bad_modes="$(find "$A_STATE" -type f ! -perm 600 -o -type d ! -perm 700 -o -type p ! -perm 600 2>/dev/null | wc -l | tr -d ' ')"
eq "authority state: files 0600, dirs 0700" "$bad_modes" "0"
check "v2 touched nothing under tmux-remote-workspaces state" test ! -e "$TMUX_REMOTE_WORKSPACES_STATE_DIR"

finish
