#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
# shellcheck disable=SC1010,SC2010,SC2016 # "done" is an argument word; jq programs are single-quoted
# Peer topology, W1 (peer foundation): roster and identity (B4, B5), the
# membership fingerprint (B6), client and observer roles (B12), the
# replicated claims, events and cursors (B8-B11), subscription replication,
# owner-only claims and tombstones (B15). Three simulated peers, an
# observer and a client (threads_peer_lib.sh): fake ssh, fake tmux, no
# network but a local webhook receiver.

set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
rw_test_sandbox
# shellcheck source=threads_lib.sh
source "$RW_TEST_DIR/threads_lib.sh"
# shellcheck source=threads_peer_lib.sh
source "$RW_TEST_DIR/threads_peer_lib.sh"

RECV_PID=""
WPIDS=()
cleanup() {
  local p
  for p in "${WPIDS[@]:-}"; do [ -z "$p" ] || kill "$p" 2>/dev/null; done
  peer_stop_receiver
  rm -rf "$SANDBOX" 2>/dev/null || { sleep 1; rm -rf "$SANDBOX"; }
}
trap cleanup EXIT

jqok() { jq -e "$@" >/dev/null; }
nlines() { [ -f "$1" ] && grep -c . "$1" || echo 0; }
lines_is() { [ "$(nlines "$1")" = "$2" ]; }
lines_ge() { [ "$(nlines "$1")" -ge "$2" ]; }
alive() { kill -0 "$1" 2>/dev/null; }
dead() { ! kill -0 "$1" 2>/dev/null; }
# pwatch_bg <outfile> <alias> <watch args...> -- a background `watch`.
pwatch_bg() {
  local out="$1" a="$2"
  shift 2
  prw_bg "$a" watch "$@" >"$out" 2>"$out.err"
  WPID=$!
  WPIDS+=("$WPID")
}
stop_pid() { kill "$1" 2>/dev/null; wait "$1" 2>/dev/null; }

PA="$(peer_id pa)"
PB="$(peer_id pb)"
PC="$(peer_id pc)"
peer_setup
RECORD="$SANDBOX/hook-calls"
mkdir -p "$RECORD"
cat >"$SANDBOX/record-hook.sh" <<EOF
#!/usr/bin/env bash
cat >"$RECORD/\${FAKE_PEER_SELF:-unknown}-\$(/usr/bin/python3 -c 'import time; print(time.time_ns())').json"
exit 0
EOF
chmod +x "$SANDBOX/record-hook.sh"
hook_calls() { find "$RECORD" -name "$1-*.json" 2>/dev/null | wc -l | tr -d ' '; }
calls_are() { [ "$(hook_calls "$1")" = "$2" ]; }
# the hook payloads of a host that carried claimed subscriptions
hook_sub_payloads() { local f; for f in "$RECORD"/"$1"-*.json; do [ -e "$f" ] && jq -c 'select(has("subscriptions"))' "$f"; done; true; }
hook_sub_calls() { hook_sub_payloads "$1" | grep -c . || true; }
sub_calls_are() { [ "$(hook_sub_calls "$1")" = "$2" ]; }

check "py_compile: the peer modules" /usr/bin/python3 -c '
import sys
for f in sys.argv[1:]:
    compile(open(f).read(), f, "exec")' \
  "$RW_PLUGIN"/libexec/threads/peer_{config,store,watch,sync,cli}.py

# ===========================================================================
# B4 roster, B5 identity, B7 reuse
# ===========================================================================
out="$(prw pa whoami --json)"
check "a peer: topology peer, role peer, its alias and ID, authority-like" jqok --arg id "$PA" \
  '.topology == "peer" and .role == "peer" and .host == "pa" and .host_id == $id
   and .is_authority == true and .roster_valid == true and (.membership | test("^[0-9a-f]{64}$"))' <<<"$out"
check "an observer: role observer, not an authority" jqok '.role == "observer" and .is_authority == false' \
  <<<"$(prw ob whoami --json)"
check "a host in no roster entry is a client" jqok '.role == "client" and .host_id == null and .is_authority == false' \
  <<<"$(prw cl whoami --json)"

# The roster is validated as a whole (B4); an invalid one blocks mutations, not reads.
THREAD="$(new_uuid)"
bad_roster() { # <label> <roster-json>
  local label="$1" roster="$2" sub rc
  peer_write_config pa "$roster"
  for sub in "ingest" "process-spool" "pin $THREAD" "unpin $THREAD" "unsubscribe $(new_uuid)" \
    "subscribe $THREAD --until done --url-file /dev/null" "prune-journal"; do
    # shellcheck disable=SC2086 # word splitting of the subcommand is intended
    prw pa $sub </dev/null >/dev/null 2>"$SANDBOX/err"
    rc=$?
    eq "invalid roster ($label): rw threads $sub exits 7" "$rc" "7"
  done
  prw pa list --json >/dev/null 2>&1
  eq "invalid roster ($label): list still runs" "$?" "0"
  check "invalid roster ($label): whoami reports it" jqok '.roster_valid == false and (.problems | length > 0)' <<<"$(prw pa whoami --json)"
}
UB="$(peer_id pb)"
bad_roster "duplicate alias" "[{\"alias\":\"pa\",\"host_id\":\"$PA\",\"role\":\"peer\"},{\"alias\":\"pa\",\"host_id\":\"$UB\",\"role\":\"peer\"}]"
bad_roster "duplicate host id" "[{\"alias\":\"pa\",\"host_id\":\"$PA\",\"role\":\"peer\"},{\"alias\":\"pb\",\"host_id\":\"$PA\",\"role\":\"peer\"}]"
bad_roster "bad role" "[{\"alias\":\"pa\",\"host_id\":\"$PA\",\"role\":\"boss\"}]"
bad_roster "bad host id" "[{\"alias\":\"pa\",\"host_id\":\"not-a-uuid\",\"role\":\"peer\"}]"
bad_roster "uppercase host id" "[{\"alias\":\"pa\",\"host_id\":\"AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA\",\"role\":\"peer\"}]"
bad_roster "empty" "[]"
peer_write_config pa
check "nothing was ingested under the invalid rosters" bash -c '! ls "$1"/*.json >/dev/null 2>&1' _ "$(peer_dir pa)/threads"

# peer-init persists the immutable host ID and refuses to change it (I37).
eq "peer-init writes the ID from the roster" "$(prw pa peer-init pa | jq -r '.result + " " + .host_id')" "initialized $PA"
eq "...to peer/host-id" "$(cat "$(peer_dir pa)/host-id")" "$PA"
eq "...mode 0600" "$(mode_of "$(peer_dir pa)/host-id")" "600"
eq "...in a 0700 directory" "$(mode_of "$(peer_dir pa)")" "700"
eq "peer-init again is a no-op" "$(prw pa peer-init pa | jq -r .result)" "unchanged"
prw pa peer-init pb >/dev/null 2>&1
eq "peer-init of another alias is refused (RW_THREADS_HOST disagrees)" "$?" "1"
prw_noid pa peer-init pb >/dev/null 2>"$SANDBOX/err"
eq "peer-init refuses to change the persisted ID" "$?" "1"
check "...and says so" grep -q "refusing to change" "$SANDBOX/err"
eq "...the file is unchanged" "$(cat "$(peer_dir pa)/host-id")" "$PA"
prw pa peer-init nobody >/dev/null 2>&1
eq "peer-init of an alias outside the roster exits 1" "$?" "1"
eq "a host identifies itself from the host-id file alone" "$(prw_noid pa whoami --json | jq -r '.host + " " + .role')" "pa peer"
prun pa env RW_THREADS_HOST=pb "$RW" threads pin "$THREAD" >/dev/null 2>"$SANDBOX/err"
eq "RW_THREADS_HOST disagreeing with the persisted ID blocks mutations (7)" "$?" "7"
check "...naming identity_mismatch" grep -q identity_mismatch "$SANDBOX/err"
# a roster that moves the host ID of an initialized host is an identity problem too
cp "$(peer_cfg pa)" "$SANDBOX/cfg.keep"
sed "s/$PA/55555555-5555-4555-8555-555555555555/" "$SANDBOX/cfg.keep" >"$(peer_cfg pa)"
prw pa pin "$THREAD" >/dev/null 2>&1
eq "a roster entry with another ID than the persisted one blocks mutations" "$?" "7"
cp "$SANDBOX/cfg.keep" "$(peer_cfg pa)"
peer_init_all
for a in pb pc ob; do check "peer-init for $a" test -s "$(peer_dir "$a")/host-id"; done
check "a client stores nothing (no peer directory, no state)" test ! -e "$(peer_dir cl)"

# B7: ssh_argv takes an explicit destination; a peer is its own authority.
check "a peer's store is peer/ (B3), not authority/" bash -c '[ -d "$1/peer" ] && [ ! -e "$1/authority" ]' _ "$(peer_state pa)"

# ===========================================================================
# B6 membership fingerprint, peer-doctor
# ===========================================================================
FP="$(prw pa whoami --json | jq -r .membership)"
want_fp="$(/usr/bin/python3 - "$(peer_roster_json)" <<'PY'
import hashlib, json, sys
roster = json.loads(sys.argv[1])
doc = [{"alias": e["alias"], "host_id": e["host_id"], "role": e["role"]} for e in roster]
print(hashlib.sha256(json.dumps(doc, sort_keys=True, separators=(",", ":")).encode()).hexdigest())
PY
)"
eq "the fingerprint is sha256 of the canonical roster JSON" "$FP" "$want_fp"
eq "every host holding the roster computes the same fingerprint" \
  "$(for a in pa pb pc ob cl; do prw "$a" whoami --json | jq -r .membership; done | sort -u | wc -l | tr -d ' ')" "1"
check "peer-doctor on a consistent roster is ok" jqok '.ok == true and ([.peers[] | .membership] | unique == ["ok"])' \
  <<<"$(prw pa peer-doctor --json)"
prw pa peer-doctor >/dev/null 2>&1
eq "...exit 0" "$?" "0"

# pc holds the same peers in another order: membership drift (R26).
peer_write_config pc "$(peer_roster_json | jq -c '[.[2], .[0], .[1], .[3]]')"
FPC="$(prw pc whoami --json | jq -r .membership)"
check "a different order is a different fingerprint" test "$FPC" != "$FP"
prw pa peer-sync --peer pc >"$SANDBOX/o" 2>&1
eq "peer-sync against a drifted peer exits 7" "$?" "7"
eq "...result membership_mismatch" "$(jq -r .result "$SANDBOX/o")" "membership_mismatch"
prw pc peer-sync --peer pa >"$SANDBOX/o" 2>&1
eq "the drifted peer is refused by the others too" "$?" "7"
check "peer-doctor reports the mismatch" jqok '.ok == false and ([.errors[].code] | index("membership_mismatch") != null)' \
  <<<"$(prw pa peer-doctor --json)"
prw pa peer-doctor >/dev/null 2>&1
eq "...exit 1" "$?" "1"
prw pa --peer-call "$FPC" peer-digest >/dev/null 2>"$SANDBOX/err"
eq "a call carrying another fingerprint is refused (7)" "$?" "7"
check "...membership_mismatch" grep -q membership_mismatch "$SANDBOX/err"
prw pa --peer-call "$FP" peer-digest >/dev/null 2>&1
eq "a call carrying the right fingerprint is served" "$?" "0"
prw pc pin "$THREAD" >/dev/null 2>&1
check "reads on the drifted peer still run" jqok '.threads == []' <<<"$(prw pc list --json)"
check "every peer-to-peer call carried the fingerprint" bash -c '! awk -F"\t" "\$1 ~ /^p[abc]\$/ && \$2 ~ /^p[abc]\$/ && \$3 !~ /peer-hello/ && \$3 !~ /--peer-call/" "$1" | grep -q .' _ "$PEER_ROOT/ssh.log"
peer_write_config pc
eq "restored: pc and pa agree again" "$(prw pc whoami --json | jq -r .membership)" "$FP"

# ===========================================================================
# B12 client and observer roles
# ===========================================================================
for sub in "subscribe $THREAD --until done --url-file /dev/null" "unsubscribe $(new_uuid)" "pin $THREAD" "send $THREAD --prompt-file -" \
  "start --root x --provider claude --prompt-file -" "take $THREAD --to pa" "watch" "watch $THREAD --until done" "ingest" "process-spool"; do
  # shellcheck disable=SC2086
  out="$(prw ob $sub </dev/null 2>&1)"
  rc=$?
  eq "observer: $sub exits 7" "$rc" "7"
  eq "...observer is read-only" "$out" "rw threads: observer is read-only"
done
check "an observer reads its own copy and labels itself" jqok '.threads == [] and .served_by == "ob" and .observer == true and .fresh == false' \
  <<<"$(prw ob list --json)"
prw ob show "$THREAD" >/dev/null 2>&1
eq "observer show of an unknown thread: 44" "$?" "44"
prw pa start --root x --provider claude --prompt-file - </dev/null >/dev/null 2>&1
eq "start with an empty prompt is a usage error (W2 builds start; exit 64)" "$?" "64"

# ===========================================================================
# B7/B8/B9 ingest on a peer: taps -> process-spool -> send_local
# ===========================================================================
mkdir -p "$(peer_home pa)/proj/a" "$(peer_home pb)/proj/b" "$(peer_home pc)/proj/c" "$(peer_home pb)/proj/tapped"
raw_claude "$(peer_state pb)" SessionStart tap1 "$(peer_home pb)/proj/tapped" >/dev/null
tick
raw_claude "$(peer_state pb)" UserPromptSubmit tap1 "$(peer_home pb)/proj/tapped"
tick
raw_claude "$(peer_state pb)" Stop tap1 "$(peer_home pb)/proj/tapped" '{"last_assistant_message":"tapped answer"}'
prw pb process-spool
TTAP="$(ptid pb claude tap1)"
check "taps ingest locally through process-spool (a thread appears)" test -n "$TTAP"
check "...owned by this host with epoch 1, rev and owner_host_id (B8)" jqok --arg id "$PB" \
  '.owner_host_id == $id and .control_epoch == 1 and .controller == "pb" and .rev >= 1 and .local == {}' "$(peer_dir pb)/threads/$TTAP.json"
check "...and events carry origin_host_id and origin_sequence (B10)" jqok --arg id "$PB" \
  '.origin_host_id == $id and .origin_sequence == .sequence' <<<"$(pjournal pb | tail -n1)"
check "...the root claim replaced the worktree lock (B9)" jqok --arg id "$PB" --arg t "$TTAP" \
  '.owner_host_id == $id and .thread_id == $t and .root_epoch == 1 and .kind == "plain" and .root == "proj/tapped"' \
  "$(peer_dir pb)/root-claims/$(jq -r .root_id "$(peer_dir pb)/threads/$TTAP.json").json"
check "...and no worktree-lock file exists" bash -c '[ -z "$(ls "$1" 2>/dev/null)" ]' _ "$(peer_dir pb)/worktree-locks"
eq "...the root claim file is 0600" "$(mode_of "$(peer_dir pb)/root-claims/$(jq -r .root_id "$(peer_dir pb)/threads/$TTAP.json").json")" "600"
check "...a kick file was left for a later replication loop" bash -c 'ls "$1"/*.kick >/dev/null 2>&1' _ "$(peer_dir pb)/kicks"
eq "the tapped thread shows its message" "$(prw pb show "$TTAP" --json | jq -r '.message + " " + .served_by')" "tapped answer pb"

# ===========================================================================
# the fixture: one thread per peer, each with a root and events
# ===========================================================================
mkthread() { # <host> <session> <root> -> thread id on stdout
  pingest "$1" "$(evt_json bind "$1" claude "$2" "" "" "{\"root\":\"$3\"}")" >/dev/null
  ptid "$1" claude "$2"
}
T1="$(mkthread pa a1 proj/a)"
T2="$(mkthread pb b1 proj/b)"
T3="$(mkthread pc c1 proj/c)"
pevent pa status claude a1 working >/dev/null
pevent pa status claude a1 awaiting "a asks" >/dev/null
pevent pb status claude b1 working >/dev/null
pevent pb status claude b1 done "b done" >/dev/null
pevent pc status claude c1 working >/dev/null
check "each thread is owned by its creating peer" jqok --arg a "$PA" --arg b "$PB" --arg c "$PC" --slurpfile t2 "$(peer_dir pb)/threads/$T2.json" --slurpfile t3 "$(peer_dir pc)/threads/$T3.json" \
  '.owner_host_id == $a and $t2[0].owner_host_id == $b and $t3[0].owner_host_id == $c' "$(peer_dir pa)/threads/$T1.json"

# bind/status of a known session from a non-owner never takes over (B8)
prw pa peer-sync >/dev/null
before="$(pjournal_count pb)"
out="$(pevent pb bind claude a1)"
eq "a bind of a known session on a non-owner is rejected not_owner" "$(jq -r '.result + " " + .reason' <<<"$out")" "rejected not_owner"
out="$(pevent pb status claude a1 working)"
eq "...and so is a status event" "$(jq -r '.result + " " + .reason' <<<"$out")" "rejected not_owner"
eq "...nothing was journaled" "$(pjournal_count pb)" "$before"
eq "...the owner did not change (no shadow takeover)" "$(jq -r .owner_host_id "$(peer_dir pb)/threads/$T1.json")" "$PA"
eq "...and no hook ran for it" "$(hook_calls pb)" "0"

# ===========================================================================
# B11 three-peer anti-entropy
# ===========================================================================
PEER_ON_STATUS="[\"$SANDBOX/record-hook.sh\"]"
peer_write_all_configs
URL="https://hooks.invalid/wake/secret-path-7c1e"
URLF="$SANDBOX/url.txt"
printf '%s\n' "$URL" >"$URLF"
S1="$(prw pa subscribe "$T1" --until done --url-file "$URLF" --tag s1 | jq -r .subscription_id)"
S2="$(prw pb subscribe "$T2" --until awaiting --url-file "$URLF" --tag s2 | jq -r .subscription_id)"
S3="$(prw pc subscribe --all --until done --url-file "$URLF" --tag s3 | jq -r .subscription_id)"
prw pb unsubscribe "$S2" >/dev/null
check "an unsubscribe wrote a tombstone and removed the record" bash -c '[ -e "$1/subscription-tombstones/$2--unsubscribed.json" ] && [ ! -e "$1/subscriptions/$2.json" ]' _ "$(peer_dir pb)" "$S2"
prw pa peer-sync >"$SANDBOX/o"
check "peer-sync reports each other peer, in roster order" bash -c '[ "$(jq -r .peer "$1" | paste -sd, -)" = "pb,pc" ]' _ "$SANDBOX/o"
psync_all
sorted_ids() { pjournal "$1" | jq -r .event_id | sort | paste -sd, -; }
all_ids="$(for a in pa pb pc; do pjournal "$a"; done | jq -r .event_id | sort -u | paste -sd, -)"
for a in pa pb pc; do
  eq "$a holds the union of the events" "$(sorted_ids "$a")" "$all_ids"
done
norm_threads() { for f in "$(peer_dir "$1")"/threads/*.json; do jq -S 'del(.local)' "$f"; done | jq -s -S 'sort_by(.thread_id)'; }
eq "thread records converge (pa = pb)" "$(norm_threads pa | jq -c .)" "$(norm_threads pb | jq -c .)"
eq "thread records converge (pa = pc)" "$(norm_threads pa | jq -c .)" "$(norm_threads pc | jq -c .)"
eq "each host holds all three threads" "$(norm_threads pc | jq length)" "4"
claims() { for f in "$(peer_dir "$1")"/root-claims/*.json; do jq -S . "$f"; done | jq -s -S -c 'sort_by(.root_id)'; }
eq "root claims converge (pa = pb = pc)" "$( (claims pa; claims pb; claims pc) | sort -u | wc -l | tr -d ' ')" "1"
eq "...four claims" "$(claims pa | jq length)" "4"
for a in pa pb pc; do
  eq "$a: live subscriptions are s1 and s3 (s2 was withdrawn)" "$(ls "$(peer_dir "$a")/subscriptions" | sed 's/\.json//' | sort | paste -sd, -)" "$(printf '%s\n' "$S1" "$S3" | sort | paste -sd, -)"
  check "$a: the unsubscribe tombstone replicated" test -e "$(peer_dir "$a")/subscription-tombstones/$S2--unsubscribed.json"
done
check "a replicated registration keeps its target and tag (peers only)" jqok --arg u "$URL" '.target == $u and .tag == "s3" and .thread_id == null' "$(peer_dir pa)/subscriptions/$S3.json"
eq "...0600" "$(mode_of "$(peer_dir pb)/subscriptions/$S1.json")" "600"
eq "...in a 0700 directory" "$(mode_of "$(peer_dir pb)/subscriptions")" "700"
eq "...and the tombstones directory is 0700" "$(mode_of "$(peer_dir pb)/subscription-tombstones")" "700"
check "a tombstone carries no target and no secret" bash -c '! grep -q "$2" "$1"' _ "$(peer_dir pb)/subscription-tombstones/$S2--unsubscribed.json" "secret-path"
eq "imports never ran a hook: each host ran one per event it committed" "$(hook_calls pa) $(hook_calls pb) $(hook_calls pc)" "0 0 0"
check "(the events above were committed before the hook was configured)" true

# Reads from a replica name their server and freshness (B12).
check "a read on a peer that just synced is fresh and names its server" jqok '.served_by == "pb" and .fresh == true' <<<"$(prw pb list --json)"
out="$(prw pc show "$T1" --json)"
check "show on a non-owner is served from the replica, fresh after contact" jqok '.served_by == "pc" and .fresh == true and .status == "awaiting" and .source == "journal"' <<<"$out"
eq "...and its message is the owner's" "$(jq -r .message <<<"$out")" "a asks"

# Idempotent re-import: nothing changes, no event is journaled twice.
snap() { for a in pa pb pc; do pjournal "$a" | md5; prw "$a" peer-digest | jq -S -c 'del(.alias, .host_id)' | md5; done | paste -sd, -; }
s1="$(snap)"
psync_all
eq "re-importing leaves journals and digests byte-identical" "$(snap)" "$s1"
out="$(prw pa peer-sync --peer pb)"
eq "...and imports nothing" "$(jq -c .imported <<<"$out")" "{}"
for a in pa pb pc; do eq "$a: no duplicate event ids" "$(pjournal "$a" | jq -r .event_id | sort | uniq -d | wc -l | tr -d ' ')" "0"; done
# Per-origin journal order equals origin_sequence order on every peer (cursor validity).
for a in pa pb pc; do
  eq "$a: each origin's events are in sequence order" "$(pjournal "$a" | jq -s -c '[group_by(.origin_host_id)[] | map(.origin_sequence) | . == sort] | all')" "true"
done
# Imported events wake local watches; replication kicks are not made by an import.
rm -f "$(peer_dir pb)"/kicks/*.kick
pwatch_bg "$SANDBOX/w1" pb "$T1" --status working
W1=$WPID
sleep 0.4
pevent pa status claude a1 working >/dev/null
prw pa peer-sync --peer pb >/dev/null
check "an event imported from the owner wakes a watch on another peer" wait_for 5 lines_is "$SANDBOX/w1" 1
check "...with its cursor" jqok '.cursor | startswith("c1.")' "$SANDBOX/w1"
stop_pid "$W1"
eq "an import writes no replication kick" "$(ls "$(peer_dir pb)/kicks" 2>/dev/null | grep -c kick || true)" "0"
eq "...no hook ran on the importing peer" "$(hook_calls pb)" "0"

# A hook-bearing commit claims a subscription only on the origin: s3 (--all, done) fires once.
pevent pc status claude c1 done "c done" >/dev/null
check "the owner's commit claims the subscription and runs the hook" wait_for 5 sub_calls_are pc 1
check "...with the claimed registration in the payload" jqok --arg s "$S3" --arg u "$URL" \
  '.subscriptions == [{subscription_id: $s, target: $u, tag: "s3"}] and (.cursor | startswith("c1.")) and .origin_host_id != null' \
  <<<"$(hook_sub_payloads pc)"
check "...and left a claim tombstone instead of just deleting" bash -c 'ls "$1"/subscription-tombstones/"$2"--claimed--*.json >/dev/null 2>&1 && [ ! -e "$1/subscriptions/$2.json" ]' _ "$(peer_dir pc)" "$S3"
check "...with the claim fields and no target" jqok --arg id "$PC" --arg s "$S3" '.subscription_id == $s and .owner_host_id == $id and (.event_id | length == 36) and has("at") and (has("target") | not)' \
  "$(ls "$(peer_dir pc)"/subscription-tombstones/"$S3"--claimed--*.json | head -n1)"
psync_all
for a in pa pb; do
  check "$a: the claim tombstone replicated and the registration is gone" bash -c 'ls "$1"/subscription-tombstones/"$2"--claimed--*.json >/dev/null 2>&1 && [ ! -e "$1/subscriptions/$2.json" ]' _ "$(peer_dir "$a")" "$S3"
done
pevent pa status claude a1 done "a done" >/dev/null
check "s1 (thread a1, done) is claimed by its owner pa" wait_for 5 sub_calls_are pa 1
sleep 0.5
eq "...and s3 does not fire a second time anywhere" "$(hook_sub_calls pa) $(hook_sub_calls pb) $(hook_sub_calls pc)" "1 0 1"
check "...pa's payload holds only s1" jqok --arg s "$S1" '.subscriptions | length == 1 and .[0].subscription_id == $s' <<<"$(hook_sub_payloads pa)"

# Local-only fields and the owner order of records (B8).
jq '.local.note = "mine"' "$(peer_dir pa)/threads/$T1.json" >"$SANDBOX/t.json" && cp "$SANDBOX/t.json" "$(peer_dir pa)/threads/$T1.json"
prw pa pin "$T1" >/dev/null
psync_all
eq "the owner's change (pin, rev+1) replicates" "$(jq -r .pinned "$(peer_dir pc)/threads/$T1.json")" "true"
eq "...the local sub-object does not" "$(jq -c .local "$(peer_dir pc)/threads/$T1.json")" "{}"
eq "...and the owner keeps it" "$(jq -r .local.note "$(peer_dir pa)/threads/$T1.json")" "mine"
prw pb unpin "$T1" >/dev/null
eq "a pin through a non-owner is relayed to the owner" "$(jq -r .pinned "$(peer_dir pa)/threads/$T1.json")" "false"
check "...as a peer call carrying the fingerprint" bash -c 'awk -F"\t" "\$1 == \"pb\" && \$2 == \"pa\" {print \$3}" "$1" | grep -q -- "--peer-call $2 unpin $3"' _ "$PEER_ROOT/ssh.log" "$FP" "$T1"
psync_all

# ===========================================================================
# B8 equal-epoch tie-break, claim history
# ===========================================================================
split_claim() { # <host> <thread> <epoch> -- a simulated isolated take
  local h="$1" t="$2" ep="$3" f
  f="$(peer_dir "$h")/threads/$t.json"
  jq --arg id "$(peer_id "$h")" --arg h "$h" --argjson ep "$ep" \
    '.owner_host_id = $id | .controller = $h | .control_epoch = $ep | .rev = (.rev + 1)' "$f" >"$SANDBOX/t.json" && cp "$SANDBOX/t.json" "$f"
}
pnet_isolate pb
pnet_isolate pc
pnet_cut pb pc
split_claim pb "$T1" 2
split_claim pc "$T1" 2
pnet_heal_all
psync_all
for a in pa pb pc; do
  eq "$a: equal epochs break on the host ID (pb > pc), not on roster order" "$(jq -r '"\(.control_epoch) \(.controller) \(.owner_host_id)"' "$(peer_dir "$a")/threads/$T1.json")" "2 pb $PB"
done
check "pc logged its lost claim" jqok --arg t "$T1" --arg id "$PC" 'select(.kind == "thread" and .id == $t and .lost.owner_host_id == $id and .winner.owner_host_id != $id)' "$(peer_dir pc)/claim-history.jsonl"
check "pa logged the epoch 1 claim it lost" jqok --arg t "$T1" --arg id "$PA" 'select(.kind == "thread" and .id == $t and .lost.owner_host_id == $id and .lost.control_epoch == 1)' "$(peer_dir pa)/claim-history.jsonl"
check "the winner logged nothing for this thread" bash -c '! grep -q "$2" "$1" 2>/dev/null' _ "$(peer_dir pb)/claim-history.jsonl" "$T1"
eq "pa's local sub-object survived the takeover" "$(jq -r .local.note "$(peer_dir pa)/threads/$T1.json")" "mine"
eq "the generation authorization on pa now refuses the old owner (controller follows the claim)" "$(jq -r .controller "$(peer_dir pa)/threads/$T1.json")" "pb"
out="$(pevent pa status claude a1 working)"
eq "pa, no longer the owner, cannot commit (not_owner)" "$(jq -r .reason <<<"$out")" "not_owner"
out="$(pevent pb status claude a1 working)"
eq "pb, the winner, can" "$(jq -r .result <<<"$out")" "committed"
# a stale record of lower order is ignored
cp "$(peer_dir pa)/threads/$T1.json" "$SANDBOX/winner.json"
jq '.control_epoch = 1 | .owner_host_id = "'"$PA"'" | .controller = "pa" | .rev = 99' "$SANDBOX/winner.json" >"$SANDBOX/stale.json"
printf '%s\n' "$(jq -c -n --slurpfile d <(prw pa peer-digest) --slurpfile r "$SANDBOX/stale.json" '{digest: {}, records: {threads: [$r[0]]}}')" |
  prun pa "$RW" threads --peer-call "$FP" peer-exchange >/dev/null
eq "a record of a lower claim order is not applied" "$(jq -r .control_epoch "$(peer_dir pa)/threads/$T1.json")" "2"

# ===========================================================================
# B9 different-thread root claims
# ===========================================================================
mkdir -p "$(peer_home pa)/shared/r"
pnet_isolate pa
pnet_isolate pb
X="$(mkthread pa x1 shared/r)"
Y="$(mkthread pb y1 shared/r)"
RID="$(jq -r .root_id "$(peer_dir pa)/threads/$X.json")"
eq "before contact each host's thread holds the root" "$(jq -r .worktree_lock "$(peer_dir pa)/threads/$X.json") $(jq -r .worktree_lock "$(peer_dir pb)/threads/$Y.json")" "$RID $RID"
pnet_heal_all
psync_all
for a in pa pb pc; do
  eq "$a: the root claim names pb (higher host ID) and thread Y" "$(jq -r '"\(.root_epoch) \(.owner_host_id) \(.thread_id)"' "$(peer_dir "$a")/root-claims/$RID.json")" "1 $PB $Y"
done
check "pa's thread lost the worktree lock (no longer writes the root)" jqok '.worktree_lock == null' "$(peer_dir pa)/threads/$X.json"
check "pb's thread keeps it" jqok --arg r "$RID" '.worktree_lock == $r' "$(peer_dir pb)/threads/$Y.json"
check "pa logged the root claim it lost" jqok --arg r "$RID" 'select(.kind == "root" and .id == $r and .lost.owner_host_id == "'"$PA"'")' "$(peer_dir pa)/claim-history.jsonl"
# Authorization of a root generation follows the claims (mirror_store.authorize_locked).
auth_for() { # <host> <thread> -> reason or ok
  prun "$1" /usr/bin/python3 -I -c '
import importlib.util, json, sys
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("rwthreads", sys.argv[1])
m = importlib.util.module_from_spec(spec); sys.modules["rwthreads"] = m; spec.loader.exec_module(m)
env = m.Env(); st = m.Store(env)
t = st.load_thread(sys.argv[2])
rec = {"thread_id": t["thread_id"], "source_host": t["controller"], "control_epoch": t["control_epoch"], "root_id": t["root_id"]}
print(m.mirror_store.authorize_locked(st, "root", rec) or "ok")' "$RW_PLUGIN/libexec/threads/rwthreads.py" "$2"
}
eq "pb may write the root it holds" "$(auth_for pb "$Y")" "ok"
eq "pa may not (the winning root claim names pb)" "$(auth_for pa "$X")" "root_claim_lost"
eq "...nor write a thread whose claim it lost (T1 went to pb; the root gate refuses first)" "$(auth_for pa "$T1")" "root_claim_lost"
# One host, two threads, one root: the second never holds it.
Z="$(mkthread pa z1 shared/r)"
check "a second thread on a root held by another claim has no lock" jqok '.worktree_lock == null' "$(peer_dir pa)/threads/$Z.json"
eq "...and the claim is unchanged" "$(jq -r .thread_id "$(peer_dir pa)/root-claims/$RID.json")" "$Y"
# A thread-less claim of this host is adopted by the next thread on it.
mkdir -p "$(peer_home pa)/shared/free"
FREE="shared/free"
THREADLESS_RID="$(prun pa /usr/bin/python3 -I -c '
import importlib.util, sys
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("rwthreads", sys.argv[1])
m = importlib.util.module_from_spec(spec); sys.modules["rwthreads"] = m; spec.loader.exec_module(m)
env = m.Env(); st = m.Store(env)
rid = m.root_id_of(sys.argv[2])
with st.lock():
    m.peer_store.write_claim(env, st, {"root_id": rid, "root": sys.argv[2], "kind": "plain", "root_epoch": 1,
        "owner_host_id": env.peer().self_id, "owner": "pa", "thread_id": None, "updated_at": None})
print(rid)' "$RW_PLUGIN/libexec/threads/rwthreads.py" "$FREE")"
W="$(mkthread pa w1 "$FREE")"
check "a thread-less root claim of this host is adopted by its first thread" jqok --arg w "$W" --arg r "$THREADLESS_RID" \
  '.thread_id == $w and .owner_host_id == "'"$PA"'"' "$(peer_dir pa)/root-claims/$THREADLESS_RID.json"
psync_all

# ===========================================================================
# B10 cursors
# ===========================================================================
mkdir -p "$(peer_home pa)/proj/cur"
TC="$(mkthread pa cur1 proj/cur)"
pevent pa status claude cur1 working >/dev/null
pevent pa status claude cur1 awaiting "one" >/dev/null
psync_all
out="$(prw pb watch "$TC" --until awaiting)"
C0="$(jq -r .cursor <<<"$out")"
check "a one-shot match carries an opaque c1. cursor" test "${C0#c1.}" != "$C0"
eq "...which is unpadded base64url of the canonical per-origin JSON" "$(/usr/bin/python3 - "$C0" <<'PY'
import base64, json, sys
t = sys.argv[1][3:]
doc = json.loads(base64.urlsafe_b64decode(t + "=" * (-len(t) % 4)))
assert "=" not in t
print(json.dumps(doc, sort_keys=True, separators=(",", ":")) == base64.urlsafe_b64decode(t + "=" * (-len(t) % 4)).decode())
PY
)" "True"
check "...and holds the position of pa's origin" jqok --arg id "$PA" --argjson n "$(jq -r .origin_sequence <<<"$out")" \
  '. [$id] >= $n' <<<"$(/usr/bin/python3 - "$C0" <<'PY'
import base64, json, sys
t = sys.argv[1][3:]
print(base64.urlsafe_b64decode(t + "=" * (-len(t) % 4)).decode())
PY
)"
prw pb watch --after 3 >/dev/null 2>&1
eq "a decimal --after is refused in the peer topology (64)" "$?" "64"
prw pb watch --after "c1.!!" >/dev/null 2>&1
eq "an undecodable cursor is refused (64)" "$?" "64"
prw pb subscribe "$TC" --until done --after 3 --url-file "$URLF" >/dev/null 2>&1
eq "subscribe --after with a decimal: 64" "$?" "64"

# No missed and no repeated event across a reconnect on a different peer.
for i in 1 2; do pevent pa status claude a1 working >/dev/null; done # a1 is pb's now; these are rejected
snap_ids() { pjournal "$1" | jq -r .event_id | sort; }
ids_before="$(snap_ids pa)"
for i in 1 2 3; do
  pevent pa status claude cur1 working >/dev/null
  pevent pa status claude cur1 awaiting "a$i" >/dev/null
done
pevent pb status claude b1 working >/dev/null
pevent pb status claude b1 awaiting "b" >/dev/null
pevent pc status claude c1 working >/dev/null
pevent pc status claude c1 awaiting "c" >/dev/null
psync_all
ALLN="$(pjournal_count pa)"
eq "the three journals agree on the event count" "$(pjournal_count pb) $(pjournal_count pc)" "$ALLN $ALLN"
EMPTY="$(/usr/bin/python3 -c 'import base64; print("c1." + base64.urlsafe_b64encode(b"{}").decode().rstrip("="))')"
pwatch_bg "$SANDBOX/rc1" pa --after "$EMPTY"
WRC1=$WPID
check "a watch from the empty cursor replays every event of every origin once" wait_for 8 lines_is "$SANDBOX/rc1" "$ALLN"
stop_pid "$WRC1"
eq "...each exactly once" "$(jq -r .event_id "$SANDBOX/rc1" | sort | uniq -d | wc -l | tr -d ' ')" "0"
MID="$((ALLN / 2))"
CMID="$(sed -n "${MID}p" "$SANDBOX/rc1" | jq -r .cursor)"
seen_before="$(head -n "$MID" "$SANDBOX/rc1" | jq -r .event_id | sort)"
# more events everywhere, then reconnect with the mid cursor on another peer
for h in pa pb pc; do
  s=$([ "$h" = pa ] && echo cur1 || { [ "$h" = pb ] && echo b1 || echo c1; })
  pevent "$h" status claude "$s" working >/dev/null
  pevent "$h" status claude "$s" done "late $h" >/dev/null
done
psync_all
ALLN2="$(pjournal_count pc)"
pwatch_bg "$SANDBOX/rc2" pc --after "$CMID"
WRC2=$WPID
want=$((ALLN2 - MID))
check "a reconnect with a cursor from another peer delivers the rest" wait_for 8 lines_is "$SANDBOX/rc2" "$want"
sleep 0.3
stop_pid "$WRC2"
eq "...nothing repeated" "$(jq -r .event_id "$SANDBOX/rc2" | sort | uniq -d | wc -l | tr -d ' ')" "0"
eq "...nothing missed: seen before + received = all events" "$( (echo "$seen_before"; jq -r .event_id "$SANDBOX/rc2") | sort | paste -sd, -)" "$(snap_ids pc | paste -sd, -)"
check "...and no event that the cursor covered came again" bash -c '! comm -12 <(echo "$1") <(jq -r .event_id "$2" | sort) | grep -q .' _ "$seen_before" "$SANDBOX/rc2"
# the same on the thread-scoped one-shot subscribe: matched returns the event's cursor
out="$(prw pb subscribe "$TC" --until done --after "$C0" --url-file "$URLF")"
check "subscribe --after finds a later matching event and returns it with its cursor" jqok '.result == "matched" and .event.status == "done" and (.cursor | startswith("c1."))' <<<"$out"

# ===========================================================================
# B12/B15 subscribe routing, exit 6, owner-only claim, tombstones
# ===========================================================================
mkdir -p "$(peer_home pa)/proj/sub"
TS="$(mkthread pa sub1 proj/sub)"
pevent pa status claude sub1 working >/dev/null
psync_all
: >"$PEER_ROOT/ssh.log"
SECRET="auth-secret-5b2d"
BEARERF="$SANDBOX/url-bearer.txt"
printf '%s\nauth=bearer\nsecret=%s\n' "$URL" "$SECRET" >"$BEARERF"
out="$(prw pb subscribe "$TS" --until awaiting --url-file "$BEARERF" --tag via-pb)"
SR="$(jq -r .subscription_id <<<"$out")"
check "subscribe on a non-owner is relayed to the winning owner and armed there" jqok --arg t "$TS" \
  '.result == "armed" and .thread_id == $t and (.cursor | startswith("c1.")) and (keys | sort == ["cursor","expires_at","result","statuses","subscription_id","thread_id"])' <<<"$out"
check "...the registration lives on the owner first" test -e "$(peer_dir pa)/subscriptions/$SR.json"
check "...stamped with the owner's host ID" jqok --arg id "$PA" '.owner_host_id == $id and .auth == "bearer" and .after == null and (.after_cursor | startswith("c1."))' "$(peer_dir pa)/subscriptions/$SR.json"
check "...the relay carried the fingerprint and the URL on stdin only" bash -c 'awk -F"\t" "\$1 == \"pb\" && \$2 == \"pa\" {print \$3}" "$1" | grep -q -e "--peer-call $2 subscribe $3 .*--url-file -" && ! grep -q -e "$4" -e "$5" "$1"' _ "$PEER_ROOT/ssh.log" "$FP" "$TS" "secret-path-7c1e" "$SECRET"
check "...nothing of it is on the non-owner before replication" test ! -e "$(peer_dir pb)/subscriptions/$SR.json"
psync_all
check "...and it replicated to the peers afterwards" test -e "$(peer_dir pc)/subscriptions/$SR.json"
n_subs_before="$(ls "$(peer_dir pb)/subscriptions" | wc -l | tr -d ' ')"
pnet_down pa
prw pb subscribe "$TS" --until done --url-file "$URLF" >"$SANDBOX/o" 2>"$SANDBOX/err"
eq "subscribe through a non-owner whose owner is down exits 6" "$?" "6"
eq "...armed nothing locally" "$(ls "$(peer_dir pb)/subscriptions" | wc -l | tr -d ' ')" "$n_subs_before"
check "...and printed no armed result" test ! -s "$SANDBOX/o"
prw pc subscribe "$TS" --until done --url-file "$URLF" >/dev/null 2>&1
eq "...the same through the third peer" "$?" "6"
prw pb pin "$TS" >/dev/null 2>&1
eq "pin through a non-owner whose owner is down exits 6" "$?" "6"
prw pb subscribe "$(new_uuid)" --until done --url-file "$URLF" >/dev/null 2>&1
eq "subscribe to an unknown thread exits 44" "$?" "44"
prw pb unsubscribe "$SR" >/dev/null 2>&1
eq "unsubscribe with the owner down still withdraws it (tombstone, exit 0)" "$?" "0"
check "...locally, as a tombstone" test -e "$(peer_dir pb)/subscription-tombstones/$SR--unsubscribed.json"
pnet_up pa
check "the owner still holds the record until contact" test -e "$(peer_dir pa)/subscriptions/$SR.json"
psync_all
check "after contact the owner's record is gone" test ! -e "$(peer_dir pa)/subscriptions/$SR.json"
check "...and the tombstone is everywhere" bash -c 'for h in "$@"; do test -e "$h/subscription-tombstones/'"$SR"'--unsubscribed.json" || exit 1; done' _ "$(peer_dir pa)" "$(peer_dir pb)" "$(peer_dir pc)"
prw pb unsubscribe "$SR" >/dev/null 2>&1
eq "a repeated unsubscribe is idempotent" "$?" "0"
prw pb unsubscribe "$(new_uuid)" >/dev/null 2>&1
eq "an unknown subscription: 44" "$?" "44"

# --- the real hook against the local receiver: owner-only delivery, no redelivery on heal ---
HOOK="$RW_PLUGIN/hooks/on-status-webhook"
PEER_ON_STATUS="[\"$HOOK\"]"
peer_write_all_configs
BSECRET="bearer-secret-31ab"
HSECRET="hmac-secret-9d70"
peer_start_receiver "$BSECRET" "$HSECRET"
check "the receiver is listening" test -n "${BASE:-}"
printf '%s/bearer\nauth=bearer\nsecret=%s\n' "$BASE" "$BSECRET" >"$SANDBOX/u-bearer"
printf '%s/hmac\nauth=hmac\nheader=X-Webhook-Sig\nsecret=%s\n' "$BASE" "$HSECRET" >"$SANDBOX/u-hmac"
mkdir -p "$(peer_home pa)/proj/wh"
TW="$(mkthread pa wh1 proj/wh)"
pevent pa status claude wh1 working >/dev/null
psync_all
pnet_isolate pc
SB="$(prw pb subscribe "$TW" --until done --url-file "$SANDBOX/u-bearer" --tag wake-b | jq -r .subscription_id)"
SH="$(prw pa subscribe "$TW" --until awaiting --url-file "$SANDBOX/u-hmac" --tag wake-h | jq -r .subscription_id)"
prw pa peer-sync --peer pb >/dev/null
check "pc, isolated, never saw the registrations" test ! -e "$(peer_dir pc)/subscriptions/$SB.json"
pnet_heal pa pc
pnet_heal pb pc
prw pa peer-sync --peer pc >/dev/null
check "pc holds them after contact (and would hold the tombstones later)" test -e "$(peer_dir pc)/subscriptions/$SB.json"
pnet_isolate pc
pevent pa status claude wh1 awaiting "hmac wake" >/dev/null
check "the owner delivers the hmac wake-up once" wait_for 10 recv_is 1
rec="$(tail -n1 "$RECV_LOG")"
check "...to its target, verified Stripe-style" jqok '.path == "/hmac" and .auth_ok == true' <<<"$rec"
check "...with the registration, event, cursor and no secret in the body" jqok --arg s "$SH" --arg h "$HSECRET" \
  '(.body | fromjson) as $b | $b.subscription_id == $s and $b.tag == "wake-h" and $b.status == "awaiting" and $b.message == "hmac wake"
   and ($b.event_id | length == 36) and ($b.cursor | startswith("c1.")) and ($b.sequence | type == "number") and (.body | contains($h) | not)' <<<"$rec"
EID_H="$(jq -r '.body | fromjson | .event_id' <<<"$rec")"
pevent pa status claude wh1 done "bearer wake" >/dev/null
check "the owner delivers the bearer wake-up once" wait_for 10 recv_is 2
rec="$(tail -n1 "$RECV_LOG")"
check "...verified as a bearer token" jqok '.path == "/bearer" and .auth_ok == true' <<<"$rec"
sleep 1
eq "nobody else delivered: still two POSTs after pb and pc have the events" "$(nrecv)" "2"
pnet_heal_all
psync_all
sleep 1.2
eq "after the heal the importing peers do not deliver (no re-delivery)" "$(nrecv)" "2"
for h in pa pb pc; do
  check "$h: both claims are tombstoned and both registrations are gone" bash -c '
    ls "$1"/subscription-tombstones/"$2"--claimed--*.json >/dev/null 2>&1 && ls "$1"/subscription-tombstones/"$3"--claimed--*.json >/dev/null 2>&1 &&
    [ ! -e "$1/subscriptions/$2.json" ] && [ ! -e "$1/subscriptions/$3.json" ]' _ "$(peer_dir "$h")" "$SH" "$SB"
done
pevent pa status claude wh1 working >/dev/null
pevent pa status claude wh1 done "again" >/dev/null
sleep 1
eq "a later matching event delivers nothing more (one-shot)" "$(nrecv)" "2"
check "the webhook log of the owner holds ids and codes only" bash -c '! grep -q -e "$2" -e "$3" -e "$4" "$1"' _ "$(peer_dir pa)/hooks/webhook.log" "$BSECRET" "$HSECRET" "$BASE"
check "...in the peer store, not under authority/" test ! -e "$(peer_state pa)/authority"

# --- duplicate delivery during a partition (D29): two isolated owners, same IDs ---
mkdir -p "$(peer_home pa)/proj/dup"
TD="$(mkthread pa dup1 proj/dup)"
pevent pa status claude dup1 working >/dev/null
psync_all
SD="$(prw pa subscribe "$TD" --until awaiting --url-file "$SANDBOX/u-hmac" --tag dup | jq -r .subscription_id)"
psync_all
check "the registration is on both soon-to-be owners" bash -c 'test -e "$1/subscriptions/$3.json" && test -e "$2/subscriptions/$3.json"' _ "$(peer_dir pa)" "$(peer_dir pb)" "$SD"
pnet_isolate pa
pnet_isolate pb
split_claim pb "$TD" 2 # a simulated split: pb now also believes it owns the thread
EVD="$(evt_json status pa claude dup1 awaiting "duplicate wake")"
out_a="$(pingest pa "$EVD")"
out_b="$(pingest pb "$EVD")"
eq "both isolated owners commit the record (same event id)" "$(jq -r .result <<<"$out_a") $(jq -r .result <<<"$out_b")" "committed committed"
check "each delivers the wake-up once" wait_for 10 recv_is 4
sleep 0.8
eq "...and only once each" "$(nrecv)" "4"
dups="$(tail -n2 "$RECV_LOG" | jq -r '.body | fromjson | "\(.subscription_id) \(.event_id)"' | sort -u)"
eq "...with the same subscription_id and event_id" "$dups" "$SD $(jq -r .event_id <<<"$EVD")"
eq "...both verified by the receiver" "$(tail -n2 "$RECV_LOG" | jq -r .auth_ok | sort -u)" "true"
pnet_heal_all
psync_all
sleep 1
eq "healing redelivers nothing" "$(nrecv)" "4"
for h in pa pb pc; do
  eq "$h: one claim tombstone for the pair (stable ids), no registration left" "$(ls "$(peer_dir "$h")/subscription-tombstones" | grep -c "^$SD--claimed--")" "1"
  eq "$h: the thread record converged on the winner pb" "$(jq -r .owner_host_id "$(peer_dir "$h")/threads/$TD.json")" "$PB"
done
eq "the duplicate event id is journaled once per peer (events dedupe by event_id)" "$(for h in pa pb pc; do pjournal "$h" | jq -r --arg e "$(jq -r .event_id <<<"$EVD")" 'select(.event_id == $e) | .event_id'; done | wc -l | tr -d ' ')" "3"
peer_stop_receiver

# ===========================================================================
# the observer: no subscription records, no replication
# ===========================================================================
check "the observer holds no subscription directory or record" bash -c '[ ! -e "$1/subscriptions" ] && [ ! -e "$1/subscription-tombstones" ]' _ "$(peer_dir ob)"
check "...nothing of any target or secret anywhere in its state" bash -c '! grep -rqF -e "secret-path-7c1e" -e "$2" -e "$3" "$1" 2>/dev/null' _ "$(peer_state ob)" "$BSECRET" "$HSECRET"
check "peer-sync never calls the observer" bash -c '! awk -F"\t" "\$1 ~ /^p[abc]\$/ && \$2 == \"ob\"" "$1" | grep -q .' _ "$PEER_ROOT/ssh.log"
prw pa --peer-call "$FP" peer-exchange </dev/null >/dev/null 2>&1
echo '{"digest":{},"records":{}}' | prw ob --peer-call "$FP" peer-exchange >/dev/null 2>"$SANDBOX/err"
eq "a direct exchange with the observer is refused (7)" "$?" "7"
check "...observer is read-only" grep -q "observer is read-only" "$SANDBOX/err"
prw pa peer-sync --peer ob >/dev/null 2>&1
eq "peer-sync --peer <observer> is refused" "$?" "1"
check "the peer-to-peer ssh log has no URL and no secret (stdin only)" bash -c '! grep -q -e "secret-path" -e "$2" -e "$3" "$1"' _ "$PEER_ROOT/ssh.log" "$BSECRET" "$HSECRET"
check "an observer digest has no subscriptions" jqok '.subscriptions == [] and .tombstones == []' <<<"$(prw pa --peer-call "$FP" peer-digest >/dev/null; prw ob peer-digest)"

# ===========================================================================
# clients: no replica, every public command relays in roster order
# ===========================================================================
: >"$PEER_ROOT/ssh.log"
out="$(prw cl list --json)"
check "a client lists through the first peer" jqok '.served_by == "pa" and (.threads | length > 5)' <<<"$out"
pnet_down pa
out="$(prw cl list --json)"
check "...the next peer when the first is down" jqok '.served_by == "pb"' <<<"$out"
out="$(prw cl show "$TS" --json)"
check "a client show is answered by a peer replica" jqok --arg t "$TS" '.thread_id == $t and .served_by == "pb"' <<<"$out"
prw cl watch "$TS" --until working >"$SANDBOX/o" 2>&1
eq "a client one-shot watch relays through a reachable peer" "$?" "0"
check "...and returns the event with a cursor" jqok '.status == "working" and (.cursor | startswith("c1."))' "$SANDBOX/o"
out="$(prw cl subscribe "$TS" --until done --url-file "$URLF" 2>/dev/null)"
rc=$?
eq "a client subscribe whose owner is down exits 6" "$rc" "6"
pnet_down pb
pnet_down pc
prw cl list --json >/dev/null 2>&1
eq "a client with no reachable peer exits 6" "$?" "6"
pnet_heal_all
check "a client stored no replica" test ! -e "$(peer_dir cl)"
check "...and the URL never appeared in an ssh command line" bash -c '! grep -q "secret-path" "$1"' _ "$PEER_ROOT/ssh.log"

# ===========================================================================
# B10 cursor expiry (last: it empties the journal)
# ===========================================================================
prw pa prune-journal --older-than-seconds 0
out="$(prw pa watch "$TC" --until awaiting --after "c1.$(/usr/bin/python3 -c 'import base64,sys; print(base64.urlsafe_b64encode(b"{\"'"$PA"'\":1}").decode().rstrip("="))')")"
rc=$?
eq "a cursor older than the pruned journal exits 10" "$rc" "10"
check "...with a cursor_expired record" jqok '.record == "cursor_expired" and (.cursor | startswith("c1."))' <<<"$out"

finish
