#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
# shellcheck disable=SC2016 # bash -c bodies and jq programs are deliberately single-quoted
# Thread mirroring P2, W9: one fake-two-host end-to-end case.
#
# The laptop client and both mirror loops run for real (fake tmux-server pids,
# conversation pass 1 s, source pass 2 s, no Watchman). A laptop-controlled
# Claude thread is bound through the publisher spool (raw record +
# process-spool) and an authority-controlled pi thread through the authority's
# ingest. A public one-shot `rw threads watch --until awaiting,done` is parked
# BEFORE any mirroring and must stay blocked, with no output and exactly one
# waiter FIFO, through generation commits, feed updates, materialization and
# retention; then a real awaiting Stop releases it byte for byte. Finally the
# laptop goes offline and the authority-controlled thread stays listable,
# showable and watchable from the authority.
# Stub tmux and fake ssh only; no real watchman, tmux, ssh or provider store.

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
threads_config "\"mode\": \"shadow\", \"authority\": \"fakeworker\", \"recent_days\": 30, \"client_heartbeat_seconds\": 0.5, \"on_status\": [\"$SANDBOX/hook.sh\"], \"on_status_timeout_seconds\": 2"
export RW_THREADS_CLIENT_BACKOFF_MIN=0.2 RW_THREADS_CLIENT_BACKOFF_MAX=1

OUT="$SANDBOX/out"
mkdir -p "$OUT"
LSERVER=""
ASERVER=""
BG=()
cleanup() {
  local p
  for p in "${BG[@]:-}"; do
    [ -z "$p" ] || { pkill -P "$p" 2>/dev/null; kill "$p" 2>/dev/null; }
  done
  for d in "$LSTATE_LOOP" "$ASTATE_LOOP" "$L_STATE/client"; do
    p="$(loop_pid "$d")"
    [ -z "$p" ] || kill "$p" 2>/dev/null
  done
  for p in "$LSERVER" "$ASERVER"; do [ -z "$p" ] || kill "$p" 2>/dev/null; done
  rm -rf "$SANDBOX" 2>/dev/null || { sleep 1; rm -rf "$SANDBOX"; }
}
trap cleanup EXIT

waiters() { find "$A_DIR/waiters" -type p 2>/dev/null | wc -l | tr -d ' '; }
bytes_of() { wc -c <"$1" | tr -d ' '; }
hook_bytes() { [ -f "$HOOK_LOG" ] && bytes_of "$HOOK_LOG" || echo 0; }
slug() { printf '%s' "$1" | sed 's/[^A-Za-z0-9]/-/g'; }
row() { jq -c --arg t "$1" '.threads[] | select(.thread_id == $t)' "$2"; }
cur_of() { jq -r .generation_id "$1/current.json" 2>/dev/null; }

# --- fixtures -------------------------------------------------------------------
LPROJ="$LHOME/Developer/proj"
APROJ="$AHOME/Developer/pi-proj"
mk_repo() { # <dir> <name>
  p2_git_repo "$1"
  git -C "$1" remote add origin "https://example.invalid/$2.git"
  printf '.env\nnode_modules\n' >"$1/.gitignore"
  echo one >"$1/a.txt"
  echo two >"$1/b.txt"
  git -C "$1" add .gitignore a.txt b.txt
  git -C "$1" commit -qm second
}
mk_repo "$LPROJ" proj
mk_repo "$APROJ" pi-proj
LPROJ="$(cd "$LPROJ" && pwd -P)"
APROJ="$(cd "$APROJ" && pwd -P)"

S1=e2e-claude-1
CDIR="$LHOME/.claude/projects/$(slug "$LPROJ")"
CFILE="$CDIR/$S1.jsonl"
mkdir -p "$CDIR"
{
  printf '{"type":"summary","summary":"hello"}\n'
  printf '{"type":"user","sessionId":"%s","cwd":"%s","message":"first"}\n' "$S1" "$LPROJ"
  printf '{"type":"assistant","sessionId":"%s","cwd":"%s","message":"second"}\n' "$S1" "$LPROJ"
} >"$CFILE"
PS=01aaaaaa-0000-7000-8000-0000000000e2
PDIR="$AHOME/.pi/agent/sessions/--$(slug "${APROJ#/}")--"
PNAME="2026-11-01T10-00-00-000Z_$PS.jsonl"
PFILE="$PDIR/$PNAME"
mkdir -p "$PDIR"
printf '{"type":"session","version":3,"id":"%s","timestamp":"2026-11-01T10:00:00.000Z","cwd":"%s"}\n{"type":"message","n":"one"}\n' \
  "$PS" "$APROJ" >"$PFILE"

sleep 600 &
LSERVER=$!
disown "$LSERVER"
sleep 600 &
ASERVER=$!
disown "$ASERVER"

# --- bind the laptop thread through the publisher spool ------------------------------
raw_claude "$L_STATE" UserPromptSubmit "$S1" "$LPROJ" "{\"transcript_path\":\"$CFILE\"}"
laptop_rw process-spool
eq "bind: process-spool exits 0" "$?" "0"
T1="$(tr -d '\n' <"$A_DIR/bindings/claude--$S1" 2>/dev/null)"
check "bind: the laptop thread exists on the authority" test -n "$T1"
eq "bind: controlled by the laptop at epoch 1, working" "$(jq -c '[.controller,.control_epoch,.status,.root]' "$A_DIR/threads/$T1.json")" '["laptop",1,"working","Developer/proj"]'
RID1="$(jq -r .root_id "$A_DIR/threads/$T1.json")"
# the authority-controlled pi thread
extra="{\"root\":\"Developer/pi-proj\",\"transcript_path\":\"$PFILE\"}" # (bash 3.2: no commas in nested quotes)
res="$(ingest_auth "$(evt_json bind fakeworker pi "$PS" "" "" "$extra")")"
T2="$(jq -r .thread_id <<<"$res")"
ingest_auth "$(evt_json status fakeworker pi "$PS" working "" "$extra")" >/dev/null
RID2="$(jq -r .root_id "$A_DIR/threads/$T2.json")"
eq "bind: the pi thread is controlled by the authority" "$(jq -c '[.controller,.control_epoch,.status]' "$A_DIR/threads/$T2.json")" '["fakeworker",1,"working"]'
check "bind: both threads have a root id" test -n "$RID1" -a -n "$RID2" -a "$RID1" != "$RID2"
CONV1="$A_STATE/mirrors/conversations/$T1"
ROOT1="$A_STATE/mirrors/roots/$RID1"
CONV2="$A_STATE/mirrors/conversations/$T2"
ROOT2="$A_STATE/mirrors/roots/$RID2"

# --- the public one-shot watch, parked before any mirroring --------------------------
"$RW" threads watch "$T1" --until awaiting,done >"$OUT/watch.out" 2>"$OUT/watch.err" &
WATCH_PID=$!
BG+=("$WATCH_PID")
waiters_is() { [ "$(waiters)" = "$1" ]; }
check "watch: parked on exactly one FIFO before any mirroring" wait_for 8 waiters_is 1
JSUM0="$(journal_sum)"
HOOK0="$(hook_bytes)"
watch_blocked() { # the one-shot watch is still waiting, silent, with one FIFO
  alive "$WATCH_PID" && [ "$(bytes_of "$OUT/watch.out")" = 0 ] && [ "$(waiters)" = 1 ]
}
check "watch: no mirror state exists yet" test ! -e "$A_STATE/mirrors"

# --- start the client and both loops (each with a fake tmux server pid) --------------
FASTENV=(RW_THREADS_MIRROR_CONV_SECONDS=1 RW_THREADS_MIRROR_SOURCE_SECONDS=2 RW_THREADS_MIRROR_SETTLE_MS=200 RW_THREADS_WATCHMAN_BIN=none)
(
  # shellcheck disable=SC2163
  for kv in "${FASTENV[@]}"; do export "$kv"; done
  "$RW" threads client --tmux-server-pid "$LSERVER" >"$OUT/client.out" 2>&1 &
  "$RW" threads mirror-loop --tmux-server-pid "$LSERVER" >"$OUT/lloop.out" 2>&1 &
  "$AUTH" threads mirror-loop --tmux-server-pid "$ASERVER" >"$OUT/aloop.out" 2>&1 &
)
check "start: laptop client up" wait_for 8 loop_up "$L_STATE/client"
check "start: laptop loop up" wait_for 8 loop_up "$LSTATE_LOOP"
check "start: authority loop up" wait_for 8 loop_up "$ASTATE_LOOP"
eq "start: laptop loop and client record the laptop tmux server" "$(cat "$LSTATE_LOOP/tmux-server-pid")/$(cat "$L_STATE/client/tmux-server-pid" 2>/dev/null)" "$LSERVER/$LSERVER"
eq "start: authority loop records the authority tmux server" "$(cat "$ASTATE_LOOP/tmux-server-pid")" "$ASERVER"

# --- provider transcripts grow, every source class changes ---------------------------
printf '{"type":"user","sessionId":"%s","cwd":"%s","message":"third"}\n' "$S1" "$LPROJ" >>"$CFILE"
printf '{"type":"message","n":"two"}\n' >>"$PFILE"
mutate() { # <repo> <tag>
  local r="$1" t="$2"
  echo "committed-$t" >"$r/committed-$t.txt"
  git -C "$r" add "committed-$t.txt"
  git -C "$r" commit -qm "commit $t"
  echo "staged-$t" >"$r/staged-$t.txt"
  git -C "$r" add "staged-$t.txt"
  echo "unstaged-$t" >>"$r/a.txt"
  echo "untracked-$t" >"$r/untracked-$t.txt"
  echo "SECRET_$t=1" >"$r/.env"
  mkdir -p "$r/node_modules"
  echo "EXCLUDED-$t" >"$r/node_modules/x"
}
mutate "$LPROJ" L
mutate "$APROJ" A

# --- both generations of the laptop thread land on the authority ---------------------
check "mirror: laptop source generation promoted on the authority" wait_for 30 test -s "$ROOT1/current.json"
check "mirror: laptop conversation generation promoted on the authority" wait_for 30 test -s "$CONV1/current.json"
src_matches() { # <rw-fn> <root_id> <dest> <repo>
  rm -rf "$3"
  "$1" materialize-source "$2" --dest "$3" >/dev/null 2>&1 || return 1
  [ "$(git -C "$3" rev-parse HEAD)" = "$(git -C "$4" rev-parse HEAD)" ] &&
    [ "$(git -C "$3" status --porcelain=v1 | sort)" = "$(git -C "$4" status --porcelain=v1 | sort)" ] &&
    diff -r -x .git -x node_modules "$3" "$4" >/dev/null 2>&1
}
conv_matches() { cmp -s "$1/generations/$(cur_of "$1")/session.jsonl" "$2" 2>/dev/null; }
check "mirror: the authority's source generation holds every change (HEAD, index, tree)" \
  wait_for 40 src_matches auth_rw "$RID1" "$SANDBOX/dest-a-src1" "$LPROJ"
check "mirror: the authority's conversation generation is the transcript byte for byte" \
  wait_for 20 conv_matches "$CONV1" "$CFILE"
# the authority-controlled thread: generations on the authority, then pulled by the laptop
check "mirror: authority source generation for the pi thread" wait_for 30 test -s "$ROOT2/current.json"
check "mirror: authority conversation generation for the pi thread" wait_for 30 test -s "$CONV2/current.json"
check "mirror: the pi conversation generation holds the appended line" \
  wait_for 20 conv_matches "$CONV2" "$PFILE"
LROOT2="$L_STATE/mirrors/roots/$RID2"
LCONV2="$L_STATE/mirrors/conversations/$T2"
check "pull: the laptop pulled the pi thread's source generation" wait_for 40 test -s "$LROOT2/current.json"
check "pull: the laptop pulled the pi thread's conversation generation" wait_for 40 test -s "$LCONV2/current.json"
eq "pull: laptop holds exactly the authority's current source generation" "$(cur_of "$LROOT2")" "$(cur_of "$ROOT2")"
eq "pull: laptop holds exactly the authority's current conversation generation" "$(cur_of "$LCONV2")" "$(cur_of "$CONV2")"

# --- list --json (relayed from the laptop) and the laptop feed ---------------------------
FEED="$L_STATE/feed.json"
list_ready() { # both threads show both generations with the expected complete hosts, relayed and in the feed
  laptop_rw list --json >"$OUT/list.json" 2>/dev/null || return 1
  local f
  for f in "$OUT/list.json" "$FEED"; do
    jq -e --arg t1 "$T1" --arg t2 "$T2" --arg c1 "$(cur_of "$CONV1")" --arg s1 "$(cur_of "$ROOT1")" '
      def r(t): .threads[] | select(.thread_id == t);
      (r($t1).generations | .source.available and .conversation.available and
         (.source.complete_hosts) == ["fakeworker"] and (.conversation.complete_hosts) == ["fakeworker"]) and
      (r($t2).generations | .source.available and .conversation.available and
         (.source.complete_hosts | sort) == ["fakeworker","laptop"] and (.conversation.complete_hosts | sort) == ["fakeworker","laptop"])' \
      "$f" >/dev/null 2>&1 || return 1
  done
}
check "list/feed: both threads show source and conversation generations with the right complete hosts" wait_for 40 list_ready
eq "list: the laptop thread is complete on the authority only (the controller pushed it)" \
  "$(row "$T1" "$OUT/list.json" | jq -c '[.generations.source.complete_hosts, .generations.conversation.complete_hosts]')" '[["fakeworker"],["fakeworker"]]'
eq "list: two threads" "$(jq '.threads | length' "$OUT/list.json")" "2"
eq "list: laptop thread controller, epoch and status" "$(row "$T1" "$OUT/list.json" | jq -c '[.controller,.control_epoch,.status]')" '["laptop",1,"working"]'
eq "list: pi thread controller, epoch and status" "$(row "$T2" "$OUT/list.json" | jq -c '[.controller,.control_epoch,.status]')" '["fakeworker",1,"working"]'
eq "list: the laptop thread's generation ids are the authority's current ones" \
  "$(row "$T1" "$OUT/list.json" | jq -r '[.generations.source.generation_id, .generations.conversation.generation_id] | join(",")')" "$(cur_of "$ROOT1"),$(cur_of "$CONV1")"
eq "list: the pi thread's complete_hosts (source)" "$(row "$T2" "$OUT/list.json" | jq -c '.generations.source.complete_hosts | sort')" '["fakeworker","laptop"]'
eq "feed: both threads present" "$(jq -r '[.threads[].thread_id] | sort | join(",")' "$FEED")" "$(printf '%s\n' "$T1" "$T2" | sort | paste -sd, -)"
eq "feed: the pi thread's generations mirror the list" \
  "$(row "$T2" "$FEED" | jq -c '[.generations.source.available, .generations.conversation.available]')" "[true,true]"
check "feed: private (0600/0700)" p2_assert_private "$FEED"
check "watch: still blocked after the generations were promoted and listed" watch_blocked

# --- materialize each thread's source and conversation on the other host ---------------
dest="$SANDBOX/dest-a-src1"
check "materialize laptop thread's source on the authority matches the laptop repo" src_matches auth_rw "$RID1" "$dest" "$LPROJ"
check "materialize: .env travels (included ignored file)" test "$(cat "$dest/.env" 2>/dev/null)" = "SECRET_L=1"
check "materialize: node_modules/x is not in the mirror" test ! -e "$dest/node_modules/x"
check "materialize: committed, staged, unstaged and untracked files are all there" bash -c '
  cd "$1" && [ "$(cat committed-L.txt)" = committed-L ] && [ "$(cat staged-L.txt)" = staged-L ] &&
  [ "$(tail -n1 a.txt)" = unstaged-L ] && [ "$(cat untracked-L.txt)" = untracked-L ]' _ "$dest"
eq "materialize: the staged change is still staged, the unstaged one still unstaged" \
  "$(git -C "$dest" status --porcelain=v1 | grep -E 'staged-L|^ M a.txt' | sort | paste -sd'|' -)" "$(git -C "$LPROJ" status --porcelain=v1 | grep -E 'staged-L|^ M a.txt' | sort | paste -sd'|' -)"
DH1="$SANDBOX/dest-a-home1"
mkdir -p "$DH1"
out="$(auth_rw materialize-conversation "$T1" --dest-home "$DH1" --dest-path "$SANDBOX/dest-a-src1")"
eq "materialize laptop thread's conversation on the authority: exit 0" "$?" "0"
INST1="$DH1/.claude/projects/$(slug "$SANDBOX/dest-a-src1")/$S1.jsonl"
check "materialize: the Claude transcript is installed in the sandbox home" test -f "$INST1"
eq "materialize: line count equals the source transcript" "$(wc -l <"$INST1" | tr -d ' ')" "$(wc -l <"$CFILE" | tr -d ' ')"
eq "materialize: non-path content is the source (user message line)" "$(jq -r 'select(.message == "third") | .message' "$INST1")" "third"
eq "materialize: cwd rewritten to the destination" "$(jq -r 'select(has("cwd")) | .cwd' "$INST1" | sort -u)" "$SANDBOX/dest-a-src1"
check "materialize: resume line printed" bash -c '[[ "$1" == *"resume:"* ]]' _ "$out"

dest2="$SANDBOX/dest-l-src2"
check "materialize pi thread's source on the laptop matches the authority repo" src_matches laptop_rw "$RID2" "$dest2" "$APROJ"
check "materialize: pi .env travels, node_modules does not" bash -c '[ "$(cat "$1/.env")" = SECRET_A=1 ] && [ ! -e "$1/node_modules/x" ]' _ "$dest2"
DH2="$SANDBOX/dest-l-home2"
mkdir -p "$DH2"
laptop_rw materialize-conversation "$T2" --dest-home "$DH2" --dest-path "$SANDBOX/dest-l-src2" >"$OUT/mat2.out"
eq "materialize pi thread's conversation on the laptop: exit 0" "$?" "0"
INST2="$DH2/.pi/agent/sessions/--$(printf '%s' "${SANDBOX#/}/dest-l-src2" | tr / -)--/$PNAME" # the adapter keeps dots and underscores
check "materialize: the pi session is installed in the sandbox home" test -f "$INST2"
check "materialize: pi lines after the header are the source byte for byte" cmp -s <(tail -n +2 "$INST2") <(tail -n +2 "$PFILE")
eq "materialize: pi header cwd rewritten to the destination" "$(head -n1 "$INST2" | jq -r .cwd)" "$SANDBOX/dest-l-src2"
check "nothing wrote the real provider stores (laptop sources stay as written)" cmp -s "$CFILE" "$CDIR/$S1.jsonl"
check "nothing was written under the laptop project path by materialization" test ! -e "$LHOME/.pi"
check "watch: still blocked after materialization" watch_blocked

# --- retention: current generations remain -----------------------------------------------
snap_cur() { printf '%s %s %s %s\n' "$(cur_of "$1/$2")" "$(cur_of "$1/$3")" "$(cur_of "$1/$4")" "$(cur_of "$1/$5")"; }
A_BEFORE="$(snap_cur "$A_STATE/mirrors" "roots/$RID1" "conversations/$T1" "roots/$RID2" "conversations/$T2")"
L_BEFORE="$(cur_of "$LROOT2") $(cur_of "$LCONV2")"
auth_rw prune-mirrors --json >"$OUT/prune-a.json"
eq "prune-mirrors on the authority exits 0" "$?" "0"
laptop_rw prune-mirrors --json >"$OUT/prune-l.json"
eq "prune-mirrors on the laptop exits 0" "$?" "0"
eq "prune: the authority kept every current generation" "$(snap_cur "$A_STATE/mirrors" "roots/$RID1" "conversations/$T1" "roots/$RID2" "conversations/$T2")" "$A_BEFORE"
eq "prune: the laptop kept its pulled current generations" "$(cur_of "$LROOT2") $(cur_of "$LCONV2")" "$L_BEFORE"
check "prune: every current generation directory still exists" bash -c '
  for p in "$@"; do d="${p%%|*}"; g="${p##*|}"; [ -f "$d/generations/$g/generation.json" ] || exit 1; done' _ \
  "$ROOT1|$(cur_of "$ROOT1")" "$CONV1|$(cur_of "$CONV1")" "$ROOT2|$(cur_of "$ROOT2")" "$CONV2|$(cur_of "$CONV2")" \
  "$LROOT2|$(cur_of "$LROOT2")" "$LCONV2|$(cur_of "$LCONV2")"
check "prune: the current source generation still materializes" src_matches auth_rw "$RID1" "$SANDBOX/dest-a-src1b" "$LPROJ"
eq "prune: reports removed paths as a list" "$(jq -r '.removed | type' "$OUT/prune-a.json")" "array"

# --- the one-shot watch survived everything, then returns on a real event ----------------
check "watch: still blocked after the retention pass" watch_blocked
eq "watch: no journal line was written by any mirroring step" "$(journal_sum)" "$JSUM0"
eq "watch: no on-status hook ran since it parked" "$(hook_bytes)" "$HOOK0"
eq "watch: nothing was printed" "$(bytes_of "$OUT/watch.out")" "0"
eq "watch: exactly one waiter FIFO" "$(waiters)" "1"
LINES0="$(journal_count)"
raw_claude "$L_STATE" Stop "$S1" "$LPROJ" "{\"transcript_path\":\"$CFILE\",\"last_assistant_message\":\"All set.\\nAwaiting your input.\"}"
laptop_rw process-spool
check "watch: the awaiting Stop releases it" wait_for 10 dead "$WATCH_PID"
wait "$WATCH_PID"
eq "watch: exit 0" "$?" "0"
eq "watch: one journal line was added" "$(($(journal_count) - LINES0))" "1"
eq "watch: output is that single journal line, byte for byte" "$(cat "$OUT/watch.out")" "$(tail -n1 "$JOURNAL")"
eq "watch: the line is the awaiting event of the laptop thread" "$(jq -r '[.thread_id,.status] | join(",")' "$OUT/watch.out")" "$T1,awaiting"
eq "watch: exactly one line of output" "$(wc -l <"$OUT/watch.out" | tr -d ' ')" "1"
eq "watch: its FIFO is gone" "$(waiters)" "0"
hook_ran() { [ "$(hook_bytes)" -gt "$HOOK0" ]; }
check "watch: the on-status hook ran for the real event" wait_for 5 hook_ran
check "the real awaiting event reached the feed" wait_for 10 bash -c 'jq -e --arg t "$1" ".threads[] | select(.thread_id == \$t and .status == \"awaiting\")" "$2" >/dev/null' _ "$T1" "$FEED"

# --- the laptop goes offline -------------------------------------------------------------
LCLIENT="$(loop_pid "$L_STATE/client")"
LLOOP="$(loop_pid "$LSTATE_LOOP")"
kill "$LSERVER"
check "offline: the laptop client exits with its tmux server" wait_for 8 dead "$LCLIENT"
check "offline: the laptop mirror loop exits with its tmux server" wait_for 8 dead "$LLOOP"
check "offline: the authority loop keeps running" loop_up "$ASTATE_LOOP"
p2_ssh_down # the laptop is also unreachable from here on; the authority never needed it
auth_rw list --json >"$OUT/offline-list.json"
eq "offline: authority list exits 0" "$?" "0"
eq "offline: both threads are listed" "$(jq '.threads | length' "$OUT/offline-list.json")" "2"
eq "offline: the laptop thread lists with its last status" "$(row "$T1" "$OUT/offline-list.json" | jq -r .status)" "awaiting"
eq "offline: the laptop thread keeps its controller" "$(row "$T1" "$OUT/offline-list.json" | jq -r .controller)" "laptop"
auth_rw show "$T1" --json >"$OUT/offline-show1.json"
eq "offline: show of the laptop thread exits 0" "$?" "0"
eq "offline: ...with the last committed text, not fresh" "$(jq -c '[.status,.message,.fresh]' "$OUT/offline-show1.json")" '["awaiting","All set.\nAwaiting your input.",false]'
printf '{"type":"message","n":"offline-work"}\n' >>"$PFILE"
auth_rw show "$T2" --json >"$OUT/offline-show2.json"
eq "offline: show of the authority thread exits 0" "$?" "0"
eq "offline: ...and it is fresh (the authority controls it)" "$(jq -r .fresh "$OUT/offline-show2.json")" "true"
auth_rw watch "$T2" --until awaiting,done >"$OUT/offline-watch.out" 2>"$OUT/offline-watch.err" &
OWATCH=$!
BG+=("$OWATCH")
check "offline: a watch of the authority thread parks on one FIFO" wait_for 8 waiters_is 1
ing_pi() { ingest_auth "$(evt_json status fakeworker pi "$PS" "$1" "$2")" >/dev/null; }
sleep 0.5
check "offline: the authority watch is blocked while the pi thread works" alive "$OWATCH"
ing_pi awaiting "pi needs input"
check "offline: the authority thread's awaiting event releases the watch" wait_for 10 dead "$OWATCH"
wait "$OWATCH"
eq "offline: authority watch exit 0" "$?" "0"
eq "offline: authority watch output is the journal line" "$(cat "$OUT/offline-watch.out")" "$(tail -n1 "$JOURNAL")"
eq "offline: ...for the pi thread" "$(jq -r '[.thread_id,.status,.message] | join(",")' "$OUT/offline-watch.out")" "$T2,awaiting,pi needs input"
p2_ssh_up

finish
