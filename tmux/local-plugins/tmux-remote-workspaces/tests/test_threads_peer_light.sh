#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
# shellcheck disable=SC1010,SC2016,SC2086 # "done" is an argument word; jq programs are single-quoted
# Peer topology, W3 (light state): file maps with a stat cache and a tree
# hash (B16), transcript deltas (B17), replication through peer-sync, and the
# observer projection (B18, D28, I42): observer-feed on the peers,
# observer-follow on the observer, the strict receiver, no file contents and
# no subscription data on the observer, reads with every peer down.
# Simulated hosts, fake ssh, no tmux server (threads_peer_lib.sh).

set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
rw_test_sandbox
# shellcheck source=threads_lib.sh
source "$RW_TEST_DIR/threads_lib.sh"
# shellcheck source=threads_peer_lib.sh
source "$RW_TEST_DIR/threads_peer_lib.sh"

WPIDS=()
cleanup() {
  local p
  for p in "${WPIDS[@]:-}"; do [ -z "$p" ] || kill "$p" 2>/dev/null; done
  sleep 0.2
  rm -rf "$SANDBOX" 2>/dev/null || { sleep 1; rm -rf "$SANDBOX"; }
}
trap cleanup EXIT

jqok() { jq -e "$@" >/dev/null; }
stop_pid() { kill "$1" 2>/dev/null; wait "$1" 2>/dev/null; }
same_file() { cmp -s "$1" "$2"; }

PA="$(peer_id pa)"
PB="$(peer_id pb)"
export RW_THREADS_MIRROR_IGNORE="$SANDBOX/mirror-ignore"
printf '[*]\nnode_modules\n*.log\n' >"$RW_THREADS_MIRROR_IGNORE"
export RW_THREADS_LIGHT_TRACE="$SANDBOX/trace.jsonl"
: >"$RW_THREADS_LIGHT_TRACE"
export RW_THREADS_FEED_BACKOFF="0.3,0.6,1"
export RW_THREADS_FEED_STABLE="2"
peer_setup
peer_init_all

check "py_compile: peer_light" /usr/bin/python3 -c '
import sys
compile(open(sys.argv[1]).read(), sys.argv[1], "exec")' "$RW_PLUGIN/libexec/threads/peer_light.py"

# --- fixtures ---------------------------------------------------------------
MARKER="FILE-CONTENT-MARKER-7f3c9a21"
HA="$(peer_home pa)"
HB="$(peer_home pb)"
mkdir -p "$HA/proj/a/src" "$HA/proj/a/notes" "$HA/proj/a/node_modules/x" "$HB/proj/b/src"
printf 'int main(void) { return 0; }\n' >"$HA/proj/a/src/main.c"
printf '# readme\n' >"$HA/proj/a/README.md"
printf '%s\n' "$MARKER" >"$HA/proj/a/notes/marker.txt"
printf 'junk\n' >"$HA/proj/a/node_modules/x/junk.js"
printf 'log\n' >"$HA/proj/a/debug.log"
printf 'b file\n' >"$HB/proj/b/src/b.c"
oldtime() { find "$1" -type f -exec touch -t "${2:-202001010000}" {} +; }
oldtime "$HA/proj/a"
oldtime "$HB/proj/b"
# a git root: tracked, untracked and ignored-but-mirrored files
GR="$HA/proj/g"
mkdir -p "$GR/build" "$GR/node_modules/m" "$GR/src"
git init -q -b main "$GR"
printf 'build\nnode_modules\n' >"$GR/.gitignore"
printf 'tracked\n' >"$GR/src/t.c"
git -C "$GR" add .gitignore src/t.c
printf 'untracked\n' >"$GR/src/u.c"
printf 'obj\n' >"$GR/build/out.o"
printf 'dep\n' >"$GR/node_modules/m/dep.js"
oldtime "$GR"

claude_line() { # <role> <text> -> one transcript line
  if [ "$1" = user ]; then
    jq -nc --arg t "$2" '{type: "user", message: {role: "user", content: $t}, timestamp: "2026-12-05T10:00:00.000Z"}'
  else
    jq -nc --arg t "$2" '{type: "assistant", message: {role: "assistant", content: [{type: "text", text: $t}]}, timestamp: "2026-12-05T10:00:05.000Z"}'
  fi
}
TXA="$HA/.claude/projects/-p/sess-a1.jsonl"
TXB="$HB/.claude/projects/-p/sess-b1.jsonl"
TXG="$HA/.claude/projects/-p/sess-g1.jsonl"
mkdir -p "$(dirname "$TXA")" "$(dirname "$TXB")"
{ claude_line user "do a"; claude_line assistant "a is working"; } >"$TXA"
{ claude_line user "do b"; claude_line assistant "b is working"; } >"$TXB"
{ claude_line user "do g"; claude_line assistant "g is working"; } >"$TXG"

mkthread() { # <host> <session> <root> <transcript> -> thread id
  local extra
  extra="$(jq -nc --arg r "$3" --arg p "$4" '{root: $r, transcript_path: $p}')"
  pingest "$1" "$(evt_json bind "$1" claude "$2" "" "" "$extra")" >/dev/null
  ptid "$1" claude "$2"
}
T1="$(mkthread pa a1 proj/a "$TXA")"
T2="$(mkthread pb b1 proj/b "$TXB")"
T4="$(mkthread pa g1 proj/g "$TXG")"
pevent pa status claude a1 working >/dev/null
pevent pb status claude b1 working >/dev/null
pevent pa status claude g1 working >/dev/null
RID_A="$(jq -r .root_id "$(peer_dir pa)/threads/$T1.json")"
RID_G="$(jq -r .root_id "$(peer_dir pa)/threads/$T4.json")"
RID_B="$(jq -r .root_id "$(peer_dir pb)/threads/$T2.json")"
LA() { peer_dir pa; }

# ===========================================================================
# B16 file maps on the owner
# ===========================================================================
out="$(prw pa light-pass --json)"
check "first pass: both roots scanned, every file hashed once" jqok --arg a "$RID_A" \
  '.ok and ([.roots[] | select(.root_id == $a)][0] | .scanned and .changed and .rev == 1 and .hashed == .files and .files == 3)' <<<"$out"
MAPA="$(peer_dir pa)/light/maps/$RID_A.json"
check "the map has the B16 shape" jqok --arg a "$RID_A" --arg o "$PA" \
  '.root_id == $a and .owner_host_id == $o and .root_epoch == 1 and .rev == 1 and (.scanned_at | type == "string")
   and (.tree_hash | test("^[0-9a-f]{64}$")) and (.entries | length) == 3
   and all(.entries[]; length == 6 and (.[1] == "f") and (.[2] | type == "number") and (.[5] | test("^[0-9a-f]{64}$")))' "$MAPA"
check "mirror-ignore: node_modules and *.log are absent from the map" jqok \
  '[.entries[][0]] | sort == ["README.md", "notes/marker.txt", "src/main.c"]' "$MAPA"
check "the entry hash is the file sha256" jqok --arg h "$(shasum -a 256 "$HA/proj/a/src/main.c" | cut -d' ' -f1)" \
  '[.entries[] | select(.[0] == "src/main.c")][0][5] == $h' "$MAPA"
check "the git root map: tracked, untracked and the ignored-but-mirrored file; no node_modules" jqok \
  '[.entries[][0]] | sort == [".gitignore", "build/out.o", "src/t.c", "src/u.c"]' "$(peer_dir pa)/light/maps/$RID_G.json"
eq "the map file is 0600" "$(mode_of "$MAPA")" "600"
eq "the light directory is 0700" "$(mode_of "$(peer_dir pa)/light")" "700"
TH1="$(jq -r .tree_hash "$MAPA")"

out="$(prw pa light-pass --json)"
check "second pass: nothing rehashed, nothing changed, rev stays 1" jqok --arg a "$RID_A" \
  '([.roots[] | select(.root_id == $a)][0]) | .scanned and (.changed | not) and .hashed == 0 and .rev == 1' <<<"$out"
eq "...and the tree hash is the same" "$(jq -r .tree_hash "$MAPA")" "$TH1"

printf 'int main(void) { return 42; }\n' >"$HA/proj/a/src/main.c"
touch -t 202001010001 "$HA/proj/a/src/main.c"
out="$(prw pa light-pass --json)"
check "a modified file: exactly one rehash, the tree changes, rev 2" jqok --arg a "$RID_A" \
  '([.roots[] | select(.root_id == $a)][0]) | .changed and .hashed == 1 and .rev == 2' <<<"$out"
check "...the map has the new hash" jqok --arg h "$(shasum -a 256 "$HA/proj/a/src/main.c" | cut -d' ' -f1)" \
  '[.entries[] | select(.[0] == "src/main.c")][0][5] == $h and .rev == 2' "$MAPA"
TH2="$(jq -r .tree_hash "$MAPA")"
check "...the tree hash differs" test "$TH2" != "$TH1"

chmod 755 "$HA/proj/a/README.md"
out="$(prw pa light-pass --json)"
check "a mode change alone: no rehash, the tree hash and rev still change" jqok --arg a "$RID_A" \
  '([.roots[] | select(.root_id == $a)][0]) | .changed and .hashed == 0 and .rev == 3' <<<"$out"

printf 'more\n' >"$HA/proj/a/node_modules/x/more.js"
printf 'more\n' >"$HA/proj/a/other.log"
out="$(prw pa light-pass --json)"
check "excluded paths changing leaves the map alone" jqok --arg a "$RID_A" \
  '([.roots[] | select(.root_id == $a)][0]) | (.changed | not) and .rev == 3' <<<"$out"
prw pa light-pass --root proj/a --json | jqok '.roots | length == 1'
eq "light-pass --root scans only that root" "$?" "0"
prw pa light-pass --root proj/nothing >/dev/null 2>&1
eq "light-pass --root of an unclaimed root exits 1" "$?" "1"

# light_due: a working thread makes a debounced scan due within light_scan_seconds
due="$(prw pa light-pass --due | jq -r .due_seconds)"
check "light_due: a working owned thread schedules a scan within 5 seconds" /usr/bin/python3 -c 'import sys; v=float(sys.argv[1]); sys.exit(0 if 0 <= v <= 5 else 1)' "$due"
eq "light_due: nothing scheduled on a peer with no working thread" "$(prw pc light-pass --due | jq -r .due_seconds)" "null"

# ===========================================================================
# replication of maps and transcripts through peer-sync (B11, B17)
# ===========================================================================
check "the owner indexed the transcript of the open thread" jqok --arg o "$PA" \
  '.owner_host_id == $o and .source == "provider" and .size > 0 and (.sha256 | test("^[0-9a-f]{64}$"))' "$(peer_dir pa)/light/transcripts/$T1.json"
check "...and kept no second copy of the bytes (it reads the provider file)" test ! -e "$(peer_dir pa)/light/transcripts/$T1.jsonl"
check "a kick was left so a loop replicates the light change" bash -c 'ls "$1"/*-light.kick >/dev/null 2>&1' _ "$(peer_dir pa)/kicks"

prw pb light-pass >/dev/null
psync pb
psync pc
check "the map replicated to pb byte for byte" same_file "$MAPA" "$(peer_dir pb)/light/maps/$RID_A.json"
check "...and to pc" same_file "$MAPA" "$(peer_dir pc)/light/maps/$RID_A.json"
check "the digest of pb carries the map revision" jqok --arg a "$RID_A" --arg o "$PA" '.light.maps[$a] == [1, $o, 3]' <<<"$(prw pb peer-digest)"
check "the transcript replicated byte for byte (pb)" same_file "$TXA" "$(peer_dir pb)/light/transcripts/$T1.jsonl"
check "...and pc" same_file "$TXA" "$(peer_dir pc)/light/transcripts/$T1.jsonl"
check "...with an index record naming the owner" jqok --arg o "$PA" '.owner_host_id == $o and .source == "replica" and .size > 0' "$(peer_dir pb)/light/transcripts/$T1.json"
eq "the replica is 0600" "$(mode_of "$(peer_dir pb)/light/transcripts/$T1.jsonl")" "600"
check "pb's own transcript replicated to pa" same_file "$TXB" "$(peer_dir pa)/light/transcripts/$T2.jsonl"
check "peers hold the replicated map of another owner (pa holds pb's)" test -s "$(peer_dir pa)/light/maps/$RID_B.json"

# append: only the missing bytes travel
size0="$(wc -c <"$TXA" | tr -d ' ')"
claude_line assistant "a made progress" >>"$TXA"
claude_line assistant "a is nearly done" >>"$TXA"
added=$(($(wc -c <"$TXA" | tr -d ' ') - size0))
prw pa light-pass >/dev/null
: >"$RW_THREADS_LIGHT_TRACE"
psync pb
check "an append travels as a delta from the replica's size, not the whole file" jqok --arg t "$T1" --argjson off "$size0" --argjson n "$added" \
  'select(.kind == "transcript_delta" and .thread_id == $t and .host == "pa") | .offset == $off and .nbytes == $n and (.reset | not)' "$RW_THREADS_LIGHT_TRACE"
check "...and the replica is byte-identical" same_file "$TXA" "$(peer_dir pb)/light/transcripts/$T1.jsonl"
: >"$RW_THREADS_LIGHT_TRACE"
psync pb
check "an idle sync really sent no delta" bash -c '! grep -q transcript_delta "$1"' _ "$RW_THREADS_LIGHT_TRACE"

# shrink: the whole file is sent again
{ claude_line user "do a"; claude_line assistant "restarted"; } >"$TXA"
prw pa light-pass >/dev/null
: >"$RW_THREADS_LIGHT_TRACE"
psync pb
check "a shrink resends the whole file with reset" jqok --arg t "$T1" \
  'select(.kind == "transcript_delta" and .thread_id == $t and .host == "pa") | .offset == 0 and .reset' "$RW_THREADS_LIGHT_TRACE"
check "...and the replica is byte-identical again" same_file "$TXA" "$(peer_dir pb)/light/transcripts/$T1.jsonl"
# rewrite at the same size
sed 's/restarted/restarted!/' "$TXA" | head -c "$(wc -c <"$TXA" | tr -d ' ')" >"$TXA.new"
mv "$TXA.new" "$TXA"
prw pa light-pass >/dev/null
psync pb
check "a same-size rewrite replicates too" same_file "$TXA" "$(peer_dir pb)/light/transcripts/$T1.jsonl"
# a replica peer never overrides: pc catches up through pb alone when pa is cut off
claude_line assistant "after the rewrite" >>"$TXA"
prw pa light-pass >/dev/null
psync pb
pnet_cut pa pc
psync pc
check "a peer catches up through another replica holder when the owner is cut off" same_file "$TXA" "$(peer_dir pc)/light/transcripts/$T1.jsonl"
pnet_heal_all

# replicas show the latest message of a thread owned elsewhere (B18, item 5)
out="$(prw pc show "$T2" --json)"
check "peer show of a thread owned elsewhere reads the replicated transcript" jqok \
  '.message == "b is working" and .source == "transcript" and .served_by == "pc" and (.age_seconds | type == "number")
   and (.transcript_replicated_at | type == "string") and .transcript_bytes > 0' <<<"$out"

# ===========================================================================
# the observer (B18, D28, I42)
# ===========================================================================
SECRET_URL="https://hooks.invalid/wake/SECRETPATH-9d41"
SECRET_VAL="SUBSECRET-5be2c1"
printf '%s\nauth=bearer\nsecret=%s\n' "$SECRET_URL" "$SECRET_VAL" >"$SANDBOX/url.txt"
printf '#!/usr/bin/env bash\ncat >/dev/null\nexit 0\n' >"$SANDBOX/record-hook.sh"
chmod +x "$SANDBOX/record-hook.sh"
PEER_ON_STATUS="[\"$SANDBOX/record-hook.sh\"]"
peer_write_all_configs
THA="$(peer_dir pa)/threads/$T1.json"
jq '.caller_tag = "bot-7"' "$THA" >"$THA.new" && mv "$THA.new" "$THA"
pevent pa status claude a1 awaiting "a asks the question" >/dev/null
pevent pa status claude g1 done "g finished" >/dev/null
prw pa subscribe "$T1" --until done --url-file "$SANDBOX/url.txt" --tag s1 >/dev/null
prw pb subscribe "$T2" --until done --url-file "$SANDBOX/url.txt" --tag s2 >/dev/null
claude_line assistant "a asks the question" >>"$TXA"
prw pa light-pass >/dev/null
prw pb light-pass >/dev/null
psync_all
check "setup: the secret is on the peers (the control for the observer greps)" bash -c 'grep -rqF "$1" "$2" && grep -rqF "$1" "$3"' _ "$SECRET_VAL" "$(peer_dir pa)" "$(peer_dir pb)"

# the sender: observer-feed --once on a peer
prw pa observer-feed --once >"$SANDBOX/feed.out" 2>"$SANDBOX/feed.err"
eq "observer-feed --once exits 0" "$?" "0"
check "the feed emits only allowlisted record types" jqok -s '[.[].record] | unique - ["hello","thread","root_claim","event","map","transcript","caught_up"] == []' "$SANDBOX/feed.out"
check "the feed carries threads, claims, events, maps and transcripts" jqok -s \
  '[.[].record] | (index("thread") != null) and (index("root_claim") != null) and (index("event") != null) and (index("map") != null) and (index("transcript") != null)' "$SANDBOX/feed.out"
check "thread records have no local sub-object and no subscription field" bash -c \
  '! jq -c "select(.record == \"thread\") | .thread | select(has(\"local\") or has(\"subscriptions\"))" "$1" | grep -q .' _ "$SANDBOX/feed.out"
check "events carry their messages and caller tags" jqok -c 'select(.record == "event" and .event.message == "a asks the question" and .event.caller_tag == "bot-7")' "$SANDBOX/feed.out"
for needle in "$SECRET_VAL" "SECRETPATH" "$MARKER" subscription tombstone; do
  check "the feed never carries '$needle'" bash -c '! grep -qiF "$1" "$2"' _ "$needle" "$SANDBOX/feed.out"
done
check "every map entry in the feed is six fields with a hash, no contents" jqok -c \
  'select(.record == "map") | .map.entries | all(.[]; length == 6 and (.[5] | test("^[0-9a-f]{64}$")))' "$SANDBOX/feed.out"
C1="$(jq -r 'select(.record == "caught_up") | .cursor' "$SANDBOX/feed.out" | tail -n1)"
check "caught_up carries a cursor" test "${C1#c1.}" != "$C1"
prw pa observer-feed --once --cursor "$C1" >"$SANDBOX/feed2.out"
check "a feed that reconnects with its cursor repeats no event" bash -c '! jq -c "select(.record == \"event\")" "$1" | grep -q .' _ "$SANDBOX/feed2.out"
prw pa observer-feed --once --cursor garbage >/dev/null 2>&1
eq "a bad cursor is a usage error" "$?" "64"
prw cl observer-feed --once >/dev/null 2>&1
check "a client cannot ask for the feed" test "$?" != "0"

# the roles
prw ob observer-feed --once >/dev/null 2>"$SANDBOX/err"
eq "observer-feed on an observer exits 7" "$?" "7"
prw pa observer-follow --once >/dev/null 2>&1
eq "observer-follow on a peer exits 7" "$?" "7"
prw ob light-pass >/dev/null 2>"$SANDBOX/err"
eq "light-pass on an observer exits 7" "$?" "7"
check "...observer is read-only" grep -q "observer is read-only" "$SANDBOX/err"
for sub in "start --root x --provider claude --prompt-file -" "send $T1 --prompt-file -" "take $T1 --to pa" \
  "subscribe $T1 --until done --url-file /dev/null" "unsubscribe $(new_uuid)" "watch" "watch $T1 --until done"; do
  prw ob $sub </dev/null >/dev/null 2>&1
  eq "observer: $sub exits 7" "$?" "7"
done

# the strict receiver (observer-ingest = the per-line path of observer-follow)
X1="$(new_uuid)"; X2="$(new_uuid)"; X3="$(new_uuid)"; X4="$(new_uuid)"
GOOD_THREAD="$(jq -c --arg id "$X1" 'select(.record == "thread") | .thread | select(.owner_host_id == "'"$PA"'") | .thread_id = $id' "$SANDBOX/feed.out" | head -n1)"
bad_lines="$SANDBOX/bad.jsonl"
{
  jq -nc --argjson t "$GOOD_THREAD" '{record: "thread", thread: $t}'
  jq -nc --argjson t "$GOOD_THREAD" --arg id "$X2" '{record: "thread", thread: ($t + {thread_id: $id, subscriptions: [{url: "x"}]})}'
  jq -nc --argjson t "$GOOD_THREAD" --arg id "$X3" '{record: "thread", thread: ($t + {thread_id: $id, local: {pane: "%1"}})}'
  jq -nc --argjson t "$GOOD_THREAD" --arg id "$X4" '{record: "thread", thread: ($t + {thread_id: $id, latest_source_generation: {generation_id: "g1", objects: ["abc"]}})}'
  jq -c 'select(.record == "event") | .event |= (. + {secret: "s3cret"})' "$SANDBOX/feed.out" | head -n1
  jq -c 'select(.record == "map") | .map.entries[0][5] = "file contents here, not a hash"' "$SANDBOX/feed.out" | head -n1
  jq -c 'select(.record == "transcript") | .delta |= (. + {contents: "raw"})' "$SANDBOX/feed.out" | head -n1
  printf '{"record":"subscription","subscription":{"target":"x"}}\n'
  printf 'not json\n'
} >"$bad_lines"
out="$(prw ob observer-ingest <"$bad_lines")"
check "the receiver applies the clean record and rejects the other eight" jqok '.counts.applied == 1 and .counts.rejected == 8' <<<"$out"
check "...naming subscription, secret, generation payload, local and content fields" jqok \
  '(.rejected | index("forbidden_field:subscriptions") != null) and (.rejected | index("forbidden_field:secret") != null)
   and (.rejected | index("forbidden_field:contents") != null) and (.rejected | index("unknown_field:local") != null)
   and (.rejected | index("bad_field:latest_source_generation") != null) and (.rejected | index("bad_map") != null)
   and (.rejected | index("unknown_record:subscription") != null)' <<<"$out"
check "the clean thread landed on the observer" test -e "$(peer_dir ob)/threads/$X1.json"
for x in "$X2" "$X3" "$X4"; do check "a rejected record leaves no trace ($x)" test ! -e "$(peer_dir ob)/threads/$x.json"; done
check "the observer copy of the clean thread keeps no local data" jqok '.local == {}' "$(peer_dir ob)/threads/$X1.json"
rm -f "$(peer_dir ob)/threads/$X1.json"

# observer-follow against two peers, in the background, with the fake ssh
prw_bg ob observer-follow >"$SANDBOX/follow.out" 2>"$SANDBOX/follow.err"
FPID=$!
WPIDS+=("$FPID")
OBD="$(peer_dir ob)"
ob_synced() {
  [ -e "$OBD/threads/$T1.json" ] && [ -e "$OBD/threads/$T2.json" ] && [ -e "$OBD/threads/$T4.json" ] \
    && same_file "$TXA" "$OBD/light/transcripts/$T1.jsonl" && same_file "$TXB" "$OBD/light/transcripts/$T2.jsonl" \
    && same_file "$TXG" "$OBD/light/transcripts/$T4.jsonl" \
    && same_file "$(peer_dir pa)/light/maps/$RID_A.json" "$OBD/light/maps/$RID_A.json" \
    && same_file "$(peer_dir pb)/light/maps/$RID_B.json" "$OBD/light/maps/$RID_B.json" \
    && [ "$(jq -s 'length' "$OBD/journal.jsonl" 2>/dev/null)" = "$(pjournal_count pa)" ]
}
check "observer-follow brings a full copy to the observer" wait_for 20 ob_synced
check "the observer copy of a thread is the owner's record without local data" jqok --arg o "$PA" \
  '.owner_host_id == $o and .local == {} and .caller_tag == "bot-7" and (has("subscriptions") | not)' "$OBD/threads/$T1.json"
check "the observer journal has the message and the caller tag" jqok -s \
  'any(.[]; .status == "awaiting" and .message == "a asks the question" and .caller_tag == "bot-7")' "$OBD/journal.jsonl"
check "...and the journal of the other owner" jqok -s 'any(.[]; .status == "done" and .message == "g finished")' "$OBD/journal.jsonl"
check "the file map of an owned root arrived byte for byte" same_file "$(peer_dir pa)/light/maps/$RID_G.json" "$OBD/light/maps/$RID_G.json"
check "the raw transcript is byte-identical to the owner's file" same_file "$TXA" "$OBD/light/transcripts/$T1.jsonl"
check "the observer holds the follow status of both feeds" wait_for 10 bash -c \
  'jq -e "[.feeds[] | select(.state == \"connected\" and .caught_up_at != null)] | length == 3" "$1" >/dev/null' _ "$OBD/observer-feeds.json"
check "...with no rejected record" jqok '[.feeds[].rejected] | add == 0' "$OBD/observer-feeds.json"
check "the observer asked each peer for a feed with the fingerprint and a cursor" bash -c '
  for p in pa pb pc; do awk -F"\t" -v p="$p" "\$1 == \"ob\" && \$2 == p && \$3 ~ /--peer-call/ && \$3 ~ /observer-feed --cursor / && \$3 ~ /--have-stdin/" "$1" | grep -q . || exit 1; done' _ "$PEER_ROOT/ssh.log"
for needle in "$SECRET_VAL" "SECRETPATH" "$MARKER"; do
  check "observer state holds no '$needle'" bash -c '! grep -rqF "$1" "$2"' _ "$needle" "$(peer_home ob)"
done
check "observer state holds no subscription and no tombstone" bash -c '
  [ -z "$(ls "$1/subscriptions" "$1/subscription-tombstones" 2>/dev/null)" ]' _ "$OBD"
check "no observer thread is owned by the observer" bash -c '! jq -e "select(.owner_host_id == \"$2\")" "$1"/threads/*.json >/dev/null 2>&1' _ "$OBD" "$(peer_id ob)"
eq "the observer light files are 0600" "$(mode_of "$OBD/light/transcripts/$T1.jsonl")" "600"
eq "...and its directories 0700" "$(mode_of "$OBD/light/transcripts")" "700"

# live: later changes stream without a reconnect
pevent pa status claude a1 done "a is finished" >/dev/null
check "a later event streams to the observer" wait_for 10 bash -c \
  'jq -e -s "any(.[]; .message == \"a is finished\" and .caller_tag == \"bot-7\")" "$1" >/dev/null' _ "$OBD/journal.jsonl"
claude_line assistant "a live transcript line" >>"$TXA"
prw pa light-pass >/dev/null
check "an appended transcript streams as a delta" wait_for 10 same_file "$TXA" "$OBD/light/transcripts/$T1.jsonl"
printf 'changed on the owner\n' >"$HA/proj/a/README.md"
touch -t 202001010002 "$HA/proj/a/README.md"
prw pa light-pass >/dev/null
check "a changed file map streams too" wait_for 10 same_file "$(peer_dir pa)/light/maps/$RID_A.json" "$OBD/light/maps/$RID_A.json"
check "...and the observer still holds no file content" bash -c '! grep -rqF "changed on the owner" "$1"' _ "$(peer_home ob)"
{ claude_line user "do a"; claude_line assistant "a restarted"; } >"$TXA"
prw pa light-pass >/dev/null
check "a rewritten transcript streams as a full resend" wait_for 10 same_file "$TXA" "$OBD/light/transcripts/$T1.jsonl"

# observer reads with every peer down, labeled with their age
pnet_down pa
pnet_down pb
pnet_down pc
out="$(prw ob show "$T1" --json)"
check "observer show: the journal message, served_by, observer, age" jqok \
  '.message == "a is finished" and .source == "journal" and .served_by == "ob" and .observer == true and .fresh == false and (.age_seconds | type == "number")' <<<"$out"
out="$(prw ob show "$T2" --json)"
check "observer show of a working thread: the latest assistant message from the replicated transcript" jqok \
  '.message == "b is working" and .source == "transcript" and .served_by == "ob" and .observer == true and (.age_seconds | type == "number") and .transcript_bytes > 0' <<<"$out"
out="$(prw ob list --json)"
check "observer list with every peer down: all threads, labeled" jqok --arg a "$T1" --arg b "$T2" --arg g "$T4" \
  '.served_by == "ob" and .observer == true and .fresh == false and ([.threads[].thread_id] | (index($a) != null) and (index($b) != null) and (index($g) != null))
   and ([.threads[] | select(.thread_id == $a)][0] | .controller == "pa" and (.status_age_seconds | type == "number"))' <<<"$out"
prw ob show "$T2" >"$SANDBOX/show.txt"
check "observer show text names the observer" grep -q "served_by: ob (observer)" "$SANDBOX/show.txt"

# reconnect with the last cursor repeats nothing
stop_pid "$FPID"
pnet_heal_all
n0="$(jq -s 'length' "$OBD/journal.jsonl")"
pevent pa status claude a1 working >/dev/null
pevent pa status claude a1 awaiting "asked again" >/dev/null
prw_bg ob observer-follow >"$SANDBOX/follow2.out" 2>"$SANDBOX/follow2.err"
FPID=$!
WPIDS+=("$FPID")
check "a reconnect catches up the events it missed" wait_for 15 bash -c \
  'jq -e -s "any(.[]; .message == \"asked again\")" "$1" >/dev/null' _ "$OBD/journal.jsonl"
eq "...exactly two new events" "$(jq -s 'length' "$OBD/journal.jsonl")" "$((n0 + 2))"
eq "...no event id is duplicated" "$(jq -r .event_id "$OBD/journal.jsonl" | sort | uniq -d | wc -l | tr -d ' ')" "0"
eq "...no (origin, sequence) is duplicated" "$(jq -r '[.origin_host_id, .origin_sequence] | @tsv' "$OBD/journal.jsonl" | sort | uniq -d | wc -l | tr -d ' ')" "0"
check "the second connection carried a cursor that was not empty" bash -c \
  'awk -F"\t" "\$1 == \"ob\" && \$3 ~ /observer-feed --cursor c1\\./" "$1" | grep -q .' _ "$PEER_ROOT/ssh.log"
stop_pid "$FPID"
prw ob observer-follow --status >"$SANDBOX/status.txt"
check "observer-follow --status reports each feed" grep -q "^pa:" "$SANDBOX/status.txt"

# once: a single catch-up and exit
out="$(prw ob observer-follow --once)"
check "observer-follow --once catches up each reachable peer and exits" jqok '.feeds.pa == "done" and .feeds.pb == "done" and .feeds.pc == "done"' <<<"$out"
pnet_down pc
out="$(prw ob observer-follow --once)"
check "...an unreachable peer is reported, the others still served" jqok '.feeds.pc == "unreachable" and .feeds.pa == "done"' <<<"$out"
pnet_up pc

finish
