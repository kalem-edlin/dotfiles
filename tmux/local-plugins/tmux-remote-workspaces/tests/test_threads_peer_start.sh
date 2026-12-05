#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
# shellcheck disable=SC1010,SC2016 # "done" is an argument word; jq programs are single-quoted
# Peer topology, W2 (start, send, the live sandbox): B13 start, B14 send,
# B26 peer-sandbox. The provider is simulated by raw tap records fed into the
# owner's spool; the real hook delivers to a local receiver; tmux is a fake
# that records every call (and each load-buffer's stdin). No real tmux, ssh,
# claude or pi, and no state outside the sandbox.

set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
rw_test_sandbox
# shellcheck source=threads_lib.sh
source "$RW_TEST_DIR/threads_lib.sh"
# shellcheck source=threads_peer_lib.sh
source "$RW_TEST_DIR/threads_peer_lib.sh"

RECV_PID=""
cleanup() {
  peer_stop_receiver
  rm -rf "$SANDBOX" 2>/dev/null || { sleep 1; rm -rf "$SANDBOX"; }
}
trap cleanup EXIT

jqok() { jq -e "$@" >/dev/null; }
export RW_THREADS_SEND_SETTLE=0

# --- a fake tmux that records argv (TAB-separated, one call per line, the
# calling host first), saves each load-buffer's stdin, hands out pane ids and
# answers display-message only for live panes ---------------------------------
export FAKE_TMUX_DIR="$SANDBOX/faketmux"
mkdir -p "$FAKE_TMUX_DIR"
: >"$FAKE_TMUX_DIR/calls.log"
cat >"$SANDBOX/bin/tmux" <<'EOF'
#!/usr/bin/env bash
d="$FAKE_TMUX_DIR"
printf '%s\t' "${FAKE_PEER_SELF:-local}" "$@" >>"$d/calls.log"
printf '\n' >>"$d/calls.log"
cmd="${1:-}"
shift
case "$cmd" in
  new-session)
    [ -e "$d/fail-new-session" ] && { echo "no server running" >&2; exit 1; }
    n=$(($(cat "$d/pane-counter" 2>/dev/null || echo 0) + 1))
    echo "$n" >"$d/pane-counter"
    echo "%$n" >>"$d/panes"
    echo "%$n"
    ;;
  load-buffer)
    n=$(find "$d" -maxdepth 1 -name 'loaded.*' | wc -l | tr -d ' ')
    cat >"$d/loaded.$n"
    ;;
  display-message)
    pane=""
    while [ $# -gt 0 ]; do [ "$1" = -t ] && pane="$2"; shift; done
    grep -qx -- "$pane" "$d/panes" 2>/dev/null && echo "$pane" || exit 1
    ;;
esac
exit 0
EOF
chmod +x "$SANDBOX/bin/tmux"
tcalls() { cat "$FAKE_TMUX_DIR/calls.log"; }
# tmux_called <host> <arg>... -- some call by <host> had exactly these consecutive arguments.
tmux_called() {
  local host="$1" seq
  shift
  seq="$(printf '\t%s' "$@")"$'\t'
  tcalls | grep -F -- "$seq" | grep -q -- "^$host"$'\t'
}
tcount() { tcalls | grep -c -- "$1" || true; }
last_pane() { tail -n1 "$FAKE_TMUX_DIR/panes"; }

PA="$(peer_id pa)"
PB="$(peer_id pb)"
PC="$(peer_id pc)"
BSECRET="bearer-secret-5e3f"
HSECRET="hmac-secret-a1c9"
PEER_ON_STATUS="[\"$RW_PLUGIN/hooks/on-status-webhook\"]"
peer_setup
peer_init_all
peer_start_receiver "$BSECRET" "$HSECRET"
check "the receiver is listening" test -n "${BASE:-}"
printf '%s/bearer\nauth=bearer\nsecret=%s\n' "$BASE" "$BSECRET" >"$SANDBOX/u-bearer"
printf '%s/hmac\nauth=hmac\nheader=X-Webhook-Sig\nsecret=%s\n' "$BASE" "$HSECRET" >"$SANDBOX/u-hmac"
nthreads() { find "$(peer_dir "$1")/threads" -name '*.json' 2>/dev/null | wc -l | tr -d ' '; }

check "py_compile: peer_start.py" /usr/bin/python3 -c '
import sys
compile(open(sys.argv[1]).read(), sys.argv[1], "exec")' "$RW_PLUGIN/libexec/threads/peer_start.py"

mkdir -p "$(peer_home pa)/proj/start1" "$(peer_home pa)/proj/viacl" "$(peer_home pa)/Developer/tools/x" \
  "$(peer_home pb)/proj/own" "$(peer_home pc)/proj/viab" "$(peer_home pc)/proj/down"
PROMPT1="SECRET-PROMPT-7731 please summarize the repository"
printf '%s\n' "$PROMPT1" >"$SANDBOX/prompt1"

# ===========================================================================
# usage and refusals: nothing is created, no tmux session is started
# ===========================================================================
prw pa start --root proj/start1 --provider claude --prompt-file "$SANDBOX/prompt1" --bogus >/dev/null 2>&1
eq "start: an unknown flag is a usage error" "$?" "64"
prw pa start --root proj/start1 --provider vim --prompt-file "$SANDBOX/prompt1" >/dev/null 2>&1
eq "start: an unknown provider is a usage error" "$?" "64"
prw pa start --root proj/start1 --provider claude >/dev/null 2>&1
eq "start: no prompt file is a usage error" "$?" "64"
prw pa start --root proj/start1 --provider claude --prompt-file - </dev/null >/dev/null 2>&1
eq "start: an empty prompt is a usage error" "$?" "64"
prw pa start --root proj/start1 --provider claude --prompt-file "$SANDBOX/missing" >/dev/null 2>&1
eq "start: an unreadable prompt file is a usage error" "$?" "64"
for sub in "start --root proj/start1 --provider claude --prompt-file -" "send $(new_uuid) --prompt-file -"; do
  # shellcheck disable=SC2086
  prw ob $sub <"$SANDBOX/prompt1" >/dev/null 2>"$SANDBOX/err"
  eq "an observer cannot ${sub%% *} (exit 7)" "$?" "7"
done
out="$(prw pa start --root Developer/tools/x --provider claude --prompt-file "$SANDBOX/prompt1" 2>"$SANDBOX/err")"
eq "start: a never_mirror root is refused (exit 1)" "$?" "1"
check "...as never_mirror, and says which entry" jqok '.result == "refused" and .reason == "never_mirror" and .entry == "Developer/tools"' <<<"$out"
out="$(prw pa start --root proj/nowhere --provider claude --prompt-file "$SANDBOX/prompt1" 2>/dev/null)"
eq "start: a missing root is refused (exit 1)" "$?" "1"
check "...as root_missing" jqok '.reason == "root_missing"' <<<"$out"
out="$(prw pa start --root /etc --provider claude --prompt-file "$SANDBOX/prompt1" 2>/dev/null)"
eq "start: a root outside the home directory is refused" "$?" "1"
touch "$FAKE_TMUX_DIR/fail-new-session"
out="$(prw pa start --root proj/start1 --provider claude --prompt-file "$SANDBOX/prompt1" 2>/dev/null)"
eq "start: a tmux that cannot start the session fails (exit 1)" "$?" "1"
check "...as tmux_failed" jqok '.reason == "tmux_failed"' <<<"$out"
rm -f "$FAKE_TMUX_DIR/fail-new-session"
eq "...and left no thread, no prompt file and no root claim" "$(nthreads pa)$(ls "$(peer_dir pa)/prompts" 2>/dev/null | wc -l | tr -d ' ')$(ls "$(peer_dir pa)/root-claims" 2>/dev/null | wc -l | tr -d ' ')" "000"
eq "none of the refusals started a tmux session that stayed (only the failed attempt called new-session)" "$(tcount new-session)" "1"

# ===========================================================================
# B13 start on the owner
# ===========================================================================
out="$(prw pa start --root proj/start1 --provider claude --caller-tag bot-1 --prompt-file "$SANDBOX/prompt1")"
check "start prints started with thread, provider, session, owner, root and a cursor" jqok --arg root "proj/start1" \
  '.result == "started" and .provider == "claude" and .owner == "pa" and .root == $root
   and (.thread_id | test("^[0-9a-f-]{36}$")) and (.session_id | test("^[0-9a-f-]{36}$")) and (.cursor | startswith("c1."))' <<<"$out"
T1="$(jq -r .thread_id <<<"$out")"
SID1="$(jq -r .session_id <<<"$out")"
CUR0="$(jq -r .cursor <<<"$out")"
SESS1="rwt-${T1:0:8}"
PANE1="$(last_pane)"
TF="$(peer_dir pa)/threads/$T1.json"
check "the thread: owner pa, epoch 1, caller tag, status null, the pre-written binding" jqok --arg id "$PA" --arg sid "$SID1" \
  '.owner_host_id == $id and .control_epoch == 1 and .controller == "pa" and .caller_tag == "bot-1" and .status == null
   and .root == "proj/start1" and .provider == "claude" and (.bindings | length == 1) and .bindings[0].session_id == $sid and .bindings[0].host == "pa"' "$TF"
eq "the binding file maps claude--<session> to the thread" "$(ptid pa claude "$SID1")" "$T1"
check "the thread's pane is recorded in its local-only sub-object" jqok --arg s "$SESS1" --arg p "$PANE1" \
  '.local.tmux_session == $s and .local.pane == $p and (.local.prompt_file | endswith("/prompts/'"$T1"'.txt"))' "$TF"
RID="$(jq -r .root_id "$TF")"
check "the root claim names this host and thread" jqok --arg id "$PA" --arg t "$T1" \
  '.owner_host_id == $id and .thread_id == $t and .root_epoch == 1 and .root == "proj/start1"' "$(peer_dir pa)/root-claims/$RID.json"
eq "the prompt file holds the prompt" "$(cat "$(peer_dir pa)/prompts/$T1.txt")" "$PROMPT1"
eq "...mode 0600 in a 0700 directory" "$(mode_of "$(peer_dir pa)/prompts/$T1.txt") $(mode_of "$(peer_dir pa)/prompts")" "600 700"

check "tmux: a detached session rwt-<8> in the root" tmux_called pa new-session -d -s "$SESS1" -c "$(peer_home pa)/proj/start1"
for kv in "THREAD_MIRROR_STATE_DIR=$(peer_state pa)" "TMUX_REMOTE_WORKSPACES_CONFIG=$(peer_cfg pa)" \
  "RW_THREADS_PLUGIN_DIR=$RW_PLUGIN" "RW_THREADS_THREAD_ID=$T1"; do
  check "tmux: -e ${kv%%=*} is set for the provider" tmux_called pa -e "$kv"
done
LINE1="claudef --session-id $SID1 \"\$(cat $(peer_dir pa)/prompts/$T1.txt)\""
check "tmux: the launch line is typed literally into the pane (send-keys -l), then Enter" bash -c '
  tcalls=$(cat "$1")
  printf "%s\n" "$tcalls" | grep -qxF "$(printf "pa\tsend-keys\t-t\t%s\t-l\t%s\t" "$2" "$3")" &&
  printf "%s\n" "$tcalls" | grep -qxF "$(printf "pa\tsend-keys\t-t\t%s\tEnter\t" "$2")"' _ "$FAKE_TMUX_DIR/calls.log" "$PANE1" "$LINE1"
check "...it carries --session-id and no prompt text" bash -c '! grep -q "SECRET-PROMPT" "$1"' _ "$FAKE_TMUX_DIR/calls.log"

# a second start in the same root while the first thread holds it
out="$(prw pa start --root proj/start1 --provider claude --prompt-file "$SANDBOX/prompt1" 2>/dev/null)"
eq "start: a root held by another live thread is refused (exit 1)" "$?" "1"
check "...as root_held, naming the holder" jqok --arg t "$T1" '.reason == "root_held" and .thread_id == $t' <<<"$out"
eq "...and nothing new was created (still one thread, one new-session call besides the failed one)" "$(nthreads pa) $(tcount new-session)" "1 2"
# a subdirectory of a git worktree starts in that directory but the thread's root is the worktree
# (the tap derives it the same way, so the first bind never moves it)
mkdir -p "$(peer_home pa)/proj/repo/.git" "$(peer_home pa)/proj/repo/sub"
out="$(prw pa start --root proj/repo/sub --provider claude --prompt-file "$SANDBOX/prompt1")"
check "start in a subdirectory of a git worktree: the root is the worktree" jqok '.root == "proj/repo"' <<<"$out"
check "...launched in the subdirectory" tmux_called pa -c "$(peer_home pa)/proj/repo/sub"
check "...with a git root claim" jqok '.kind == "git" and .root == "proj/repo"' "$(peer_dir pa)/root-claims/$(jq -r .root_id "$(peer_dir pa)/threads/$(jq -r .thread_id <<<"$out").json").json"
out="$(prw pa list --json)"
check "a started thread lists with a null status before any event" jqok --arg t "$T1" '.threads | map(select(.thread_id == $t)) | length == 1 and .[0].status == null' <<<"$out"

# ===========================================================================
# B13 start relayed (B12): --worker, a client, an unreachable worker
# ===========================================================================
: >"$PEER_ROOT/ssh.log"
out="$(prw pb start --root proj/viab --provider pi --worker pc --caller-tag via-pb --prompt-file - <"$SANDBOX/prompt1")"
check "start --worker pc from pb runs on pc and says so" jqok --arg id "$PC" '.result == "started" and .owner == "pc" and .provider == "pi" and .root == "proj/viab"' <<<"$out"
T2="$(jq -r .thread_id <<<"$out")"
SID2="$(jq -r .session_id <<<"$out")"
check "...the thread is on pc, not on pb" bash -c '[ -e "$1/threads/$3.json" ] && [ ! -e "$2/threads/$3.json" ]' _ "$(peer_dir pc)" "$(peer_dir pb)" "$T2"
check "...pc typed pif --session-id into its own pane" tmux_called pc -l "pif --session-id $SID2 \"\$(cat $(peer_dir pc)/prompts/$T2.txt)\""
check "...and ran new-session in pc's root with pc's namespace" bash -c '
  grep -F "$(printf "\tnew-session\t-d\t-s\trwt-%s\t-c\t%s\t" "$2" "$3")" "$1" | grep -q "^pc" &&
  grep -F "$(printf "\t-e\tTHREAD_MIRROR_STATE_DIR=%s\t" "$4")" "$1" | grep -q "^pc"' _ "$FAKE_TMUX_DIR/calls.log" "${T2:0:8}" "$(peer_home pc)/proj/viab" "$(peer_state pc)"
check "...the relay carried the fingerprint and the prompt on stdin only" bash -c '
  grep -q -e "pb	pc	.*--peer-call .* start --root proj/viab --provider pi --caller-tag via-pb --prompt-file -" "$1" && ! grep -q "SECRET-PROMPT" "$1"' _ "$PEER_ROOT/ssh.log"
eq "start --worker <self> runs locally (no ssh)" "$(: >"$PEER_ROOT/ssh.log"; prw pb start --root proj/own --provider claude --worker pb --prompt-file "$SANDBOX/prompt1" | jq -r '.owner + " " + (.thread_id | length | tostring)'; wc -l <"$PEER_ROOT/ssh.log" | tr -d ' ')" "pb 36
0"
prw pb start --root proj/viab --provider pi --worker pc --prompt-file "$SANDBOX/prompt1" >"$SANDBOX/o" 2>/dev/null
eq "start relayed to a root another thread holds: refused with exit 1, the owner's JSON echoed" "$?" "1"
check "...root_held" jqok '.reason == "root_held"' "$SANDBOX/o"
prw pb start --root proj/viab --provider pi --worker ob --prompt-file "$SANDBOX/prompt1" >/dev/null 2>&1
eq "start --worker names an observer: usage error" "$?" "64"
prw pb start --root proj/viab --provider pi --worker nobody --prompt-file "$SANDBOX/prompt1" >/dev/null 2>&1
eq "start --worker names an alias that is not in the roster: usage error" "$?" "64"
pnet_down pc
prw pb start --root proj/down --provider pi --worker pc --prompt-file "$SANDBOX/prompt1" >/dev/null 2>&1
eq "start --worker with the worker down exits 6" "$?" "6"
pnet_up pc
out="$(prw cl start --root proj/viacl --provider claude --prompt-file "$SANDBOX/prompt1" 2>/dev/null)"
check "start from a client relays (the client reads the prompt file) and lands on the first peer" jqok '.result == "started" and .owner == "pa"' <<<"$out"
check "...the client's ssh carried --prompt-file - and no file path or text" bash -c '
  grep -q "cl	pa	.* start --root proj/viacl --provider claude --prompt-file -" "$1" && ! grep -q -e "SECRET-PROMPT" -e "prompt1" "$1"' _ "$PEER_ROOT/ssh.log"
T3="$(jq -r .thread_id <<<"$out")"

# ===========================================================================
# the provider's first records resolve to the started thread (taps -> process-spool)
# ===========================================================================
HOME_A="$(peer_home pa)"
raw_claude "$(peer_state pa)" SessionStart "$SID1" "$HOME_A/proj/start1" '{"source":"startup"}'
tick
raw_claude "$(peer_state pa)" UserPromptSubmit "$SID1" "$HOME_A/proj/start1" '{"prompt":"the prompt"}'
prw pa process-spool
eq "the SessionStart bind lands on the started thread (no second thread for the session)" "$(ptid pa claude "$SID1") $(nthreads pa)" "$T1 3"
check "...the thread is working, root unchanged, owner unchanged, the local pane kept" jqok --arg id "$PA" --arg p "$PANE1" \
  '.status == "working" and .root == "proj/start1" and .owner_host_id == $id and .local.pane == $p and (.bindings | length == 1)' "$TF"
check "...the root claim still names the thread" jqok --arg t "$T1" '.thread_id == $t and .root_epoch == 1' "$(peer_dir pa)/root-claims/$RID.json"
check "...the first event carries the caller tag and origin fields" jqok --arg t "$T1" --arg id "$PA" \
  '.thread_id == $t and .caller_tag == "bot-1" and .origin_host_id == $id and .status == "working"' <<<"$(pjournal pa | tail -n1)"
# the other peers learn the thread (replicated), without the local-only pane
psync_all
check "pb holds the thread with an empty local sub-object (the pane never replicates)" jqok --arg id "$PA" \
  '.owner_host_id == $id and .local == {}' "$(peer_dir pb)/threads/$T1.json"
check "...and the binding" test "$(ptid pb claude "$SID1")" = "$T1"

# ===========================================================================
# B15 subscribe through a non-owner, a real authenticated POST (bearer)
# ===========================================================================
out="$(prw pb subscribe "$T1" --until awaiting,done --url-file "$SANDBOX/u-bearer" --tag wake-1)"
check "subscribe through pb is relayed to the owner and arms with an opaque cursor" jqok --arg t "$T1" \
  '.result == "armed" and .thread_id == $t and (.cursor | startswith("c1."))' <<<"$out"
S1="$(jq -r .subscription_id <<<"$out")"
check "...the registration lives on the owner" test -e "$(peer_dir pa)/subscriptions/$S1.json"
raw_claude "$(peer_state pa)" Stop "$SID1" "$HOME_A/proj/start1" '{"last_assistant_message":"Need a decision.\n\nAwaiting your input."}'
prw pa process-spool
check "an awaiting event delivers a POST" wait_for 10 recv_is 1
rec="$(tail -n1 "$RECV_LOG")"
check "...authenticated with the bearer token" jqok '.method == "POST" and .path == "/bearer" and .auth_ok == true' <<<"$rec"
check "...the body carries thread_id, status, event_id, subscription_id and cursor (and no secret)" jqok --arg t "$T1" --arg s "$S1" --arg h "$BSECRET" \
  '(.body | fromjson) as $b | $b.thread_id == $t and $b.status == "awaiting" and ($b.event_id | length == 36) and $b.subscription_id == $s
   and ($b.cursor | startswith("c1.")) and $b.tag == "wake-1" and $b.caller_tag == "bot-1" and $b.message == "Need a decision.\n\nAwaiting your input."
   and (.body | contains($h) | not)' <<<"$rec"
CUR_AWAIT="$(jq -r '.body | fromjson | .cursor' <<<"$rec")"
sleep 1
eq "exactly one POST (one-shot)" "$(nrecv)" "1"

# ===========================================================================
# re-arm with --after <cursor>, send, then done delivers an hmac-signed POST
# ===========================================================================
out="$(prw pb subscribe "$T1" --until done --after "$CUR_AWAIT" --url-file "$SANDBOX/u-hmac" --tag wake-2)"
check "re-arming with --after <the webhook cursor> arms (the current awaiting does not match done)" jqok '.result == "armed" and (.cursor | startswith("c1."))' <<<"$out"
S2="$(jq -r .subscription_id <<<"$out")"
out="$(prw pb subscribe "$T1" --until awaiting --after "$CUR_AWAIT" --url-file "$SANDBOX/u-hmac" --tag wake-3)"
check "...and --after the very event cursor does not re-match that event" jqok '.result == "armed"' <<<"$out"
prw pa unsubscribe "$(jq -r .subscription_id <<<"$out")" >/dev/null
out="$(prw pb subscribe "$T1" --until awaiting --url-file "$SANDBOX/u-hmac" --tag wake-4)"
check "...while without --after the current awaiting state matches at once, with a cursor" jqok '.result == "matched" and .event.status == "awaiting" and (.cursor | startswith("c1."))' <<<"$out"
eq "(matching registers nothing: the receiver still holds one POST)" "$(nrecv)" "1"

printf 'Follow-up: now run the tests\nand report "back".\n' >"$SANDBOX/followup"
: >"$PEER_ROOT/ssh.log"
out="$(prw pb send "$T1" --prompt-file - <"$SANDBOX/followup")"
check "send through pb is relayed to the owner and prints sent with a cursor" jqok --arg t "$T1" '.result == "sent" and .thread_id == $t and (.cursor | startswith("c1."))' <<<"$out"
SENT_CUR="$(jq -r .cursor <<<"$out")"
check "...pb relayed with the fingerprint, the text only on stdin" bash -c '
  grep -q "pb	pa	.*--peer-call .* send '"$T1"' --prompt-file -" "$1" && ! grep -q "Follow-up" "$1"' _ "$PEER_ROOT/ssh.log"
check "tmux: load-buffer from stdin, then paste-buffer -p -d into the recorded pane, then Enter" bash -c '
  awk -F"\t" -v pane="$2" "
    \$1 == \"pa\" && \$2 == \"load-buffer\" { a = NR }
    \$1 == \"pa\" && \$2 == \"paste-buffer\" && index(\$0, \"\tpaste-buffer\t-p\t-d\t\") && index(\$0, \"\t-t\t\" pane \"\t\") { b = NR }
    \$1 == \"pa\" && \$2 == \"send-keys\" && index(\$0, \"\t-t\t\" pane \"\tEnter\t\") { c = NR }
    END { exit !(a && b && c && a < b && b < c) }" "$1"' _ "$FAKE_TMUX_DIR/calls.log" "$PANE1"
check "...the buffer got the prompt bytes exactly" bash -c '[ "$(cat "$1")" = "$(cat "$2")" ]' _ "$FAKE_TMUX_DIR/loaded.0" "$SANDBOX/followup"
check "...no prompt text in any tmux argument" bash -c '! grep -q "Follow-up" "$1"' _ "$FAKE_TMUX_DIR/calls.log"
out="$(prw pc subscribe "$T1" --until done --after "$SENT_CUR" --url-file "$SANDBOX/u-hmac" --tag wake-5)"
check "the sent cursor works as --after on a third peer (relayed to the owner): armed" jqok '.result == "armed"' <<<"$out"
prw pa unsubscribe "$(jq -r .subscription_id <<<"$out")" >/dev/null

raw_claude "$(peer_state pa)" UserPromptSubmit "$SID1" "$HOME_A/proj/start1" '{"prompt":"Follow-up"}'
tick
raw_claude "$(peer_state pa)" Stop "$SID1" "$HOME_A/proj/start1" '{"last_assistant_message":"All tests pass."}'
prw pa process-spool
check "the done event delivers one POST" wait_for 10 recv_is 2
rec="$(tail -n1 "$RECV_LOG")"
check "...hmac-signed, and the signature verifies at the receiver" jqok '.path == "/hmac" and .auth_ok == true' <<<"$rec"
check "...for the re-armed subscription, with the done event and its cursor" jqok --arg t "$T1" --arg s "$S2" \
  '(.body | fromjson) as $b | $b.thread_id == $t and $b.status == "done" and $b.subscription_id == $s and $b.tag == "wake-2"
   and $b.message == "All tests pass." and ($b.cursor | startswith("c1."))' <<<"$rec"
sleep 1
eq "...and nothing else was delivered" "$(nrecv)" "2"

# ===========================================================================
# send refusals
# ===========================================================================
prw pb send "$(new_uuid)" --prompt-file "$SANDBOX/followup" >/dev/null 2>&1
eq "send: an unknown thread exits 44" "$?" "44"
prw pb send "$T1" --prompt-file - </dev/null >/dev/null 2>&1
eq "send: an empty prompt is a usage error" "$?" "64"
prw pb send "$T1" >/dev/null 2>&1
eq "send: no prompt file is a usage error" "$?" "64"
pnet_down pa
prw pb send "$T1" --prompt-file "$SANDBOX/followup" >"$SANDBOX/o" 2>"$SANDBOX/err"
eq "send with the owner down exits 6" "$?" "6"
eq "...and pasted nothing" "$(tcount load-buffer)" "1"
check "...naming the owner" grep -q "owner pa unreachable" "$SANDBOX/err"
pnet_up pa
# a thread started by no `start` has no pane on its owner
pingest pb "$(evt_json bind pb claude tapped1 "" "" '{"root":"proj/own2"}')" >/dev/null
TT="$(ptid pb claude tapped1)"
out="$(prw pb send "$TT" --prompt-file "$SANDBOX/followup" 2>/dev/null)"
eq "send to a thread without a recorded pane exits 1" "$?" "1"
check "...as no_pane" jqok '.reason == "no_pane"' <<<"$out"
# the pane is gone
grep -vx -- "$PANE1" "$FAKE_TMUX_DIR/panes" >"$FAKE_TMUX_DIR/panes.new"
mv "$FAKE_TMUX_DIR/panes.new" "$FAKE_TMUX_DIR/panes"
out="$(prw pa send "$T1" --prompt-file "$SANDBOX/followup" 2>/dev/null)"
eq "send when the pane is gone exits 1" "$?" "1"
check "...as pane_gone, and pasted nothing more" jqok '.reason == "pane_gone"' <<<"$out"
eq "(still one load-buffer)" "$(tcount load-buffer)" "1"
# a done holder whose pane is gone no longer holds its root
out="$(prw pa start --root proj/start1 --provider claude --prompt-file "$SANDBOX/prompt1" 2>/dev/null)"
eq "start into a root whose done holder lost its pane succeeds" "$?" "0"
T4="$(jq -r .thread_id <<<"$out")"
check "...the claim moved to the new thread; the old thread lost its lock" jqok --arg t "$T4" '.thread_id == $t' "$(peer_dir pa)/root-claims/$RID.json"
check "...old thread worktree_lock is null" jqok '.worktree_lock == null' "$TF"

# ===========================================================================
# the taps publish into the sandbox namespace; B26 peer-sandbox
# ===========================================================================
SBX="$SANDBOX/sbx-state"
SA="aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
SB="bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"
SO="cccccccc-cccc-4ccc-8ccc-cccccccccccc"
"$RW" threads peer-sandbox init --state "$SBX" --peers "sa=$SA:peer,sb=$SB:peer" >/dev/null 2>&1
eq "peer-sandbox init works under the default (mode off) configuration without --self" "$?" "0"
out="$("$RW" threads peer-sandbox init --state "$SBX" --peers "sa=$SA:peer,sb=$SB:peer,so=$SO:observer" --self sa)"
eq "peer-sandbox init --self exits 0" "$?" "0"
check "...and reports the files, the membership and the persisted host ID" jqok --arg s "$SBX" --arg id "$SA" \
  '.result == "initialized" and .state == $s and .config == ($s + "/config.json") and .wrapper == ($s + "/rw")
   and (.membership | test("^[0-9a-f]{64}$")) and .host_id == $id' <<<"$out"
eq "the sandbox directory is 0700, config.json and mode are 0600, the wrapper is 0700" \
  "$(mode_of "$SBX") $(mode_of "$SBX/config.json") $(mode_of "$SBX/mode") $(mode_of "$SBX/rw")" "700 600 600 700"
eq "the mode file says shadow (the taps read it first)" "$(cat "$SBX/mode")" "shadow"
check "config.json: peer topology, shadow, the roster in order, on_status is this checkout's absolute hook" jqok --arg h "$RW_PLUGIN/hooks/on-status-webhook" \
  '.thread_mirroring | .topology == "peer" and .mode == "shadow" and .on_status == [$h]
   and (.peers | map(.alias + ":" + .role) == ["sa:peer", "sb:peer", "so:observer"]) and .on_status_timeout_seconds > 0'  "$SBX/config.json"
check "...never_mirror is copied from the tracked config" bash -c '[ "$(jq -c .thread_mirroring.never_mirror "$1")" = "$(jq -c .thread_mirroring.never_mirror "$2")" ]' _ "$SBX/config.json" "$RW_PLUGIN/config.json"
check "...mode comes first in thread_mirroring (the taps match it with a regex)" bash -c '
  /usr/bin/python3 - "$1" <<"PY"
import re, sys
cfg = open(sys.argv[1]).read()
re_ = r"\"thread_mirroring\"[[:space:]]*:[[:space:]]*\{[^{}]*\"mode\"[[:space:]]*:[[:space:]]*\"shadow\"".replace("[[:space:]]", r"\s")
sys.exit(0 if re.search(re_, cfg) else 1)
PY' _ "$SBX/config.json"
check "the wrapper exports the namespace, itself as the remote rw, and execs this checkout" bash -c '
  grep -q "^export THREAD_MIRROR_STATE_DIR=$2\$" "$1" && grep -q "^export TMUX_REMOTE_WORKSPACES_CONFIG=$2/config.json\$" "$1" &&
  grep -q "^export RW_THREADS_PLUGIN_DIR=$3\$" "$1" && grep -q "^export RW_THREADS_REMOTE_RW=$2/rw\$" "$1" &&
  grep -q "^exec $3/scripts/rw \"\$@\"\$" "$1"' _ "$SBX/rw" "$SBX" "$RW_PLUGIN"
out="$(env -u RW_THREADS_HOST -u THREAD_MIRROR_STATE_DIR -u TMUX_REMOTE_WORKSPACES_CONFIG "$SBX/rw" threads whoami --json)"
check "the wrapper runs: this host is sa, a peer, with the persisted ID, in the sandbox state" jqok --arg id "$SA" \
  '.host == "sa" and .role == "peer" and .host_id == $id and .mode == "shadow" and .roster_valid == true' <<<"$out"
eq "peer/host-id is 0600" "$(mode_of "$SBX/peer/host-id")" "600"
"$RW" threads peer-sandbox init --state "$XDG_STATE_HOME/thread-mirror-v2" --peers "sa=$SA:peer" >/dev/null 2>&1
eq "peer-sandbox refuses the default thread-mirror-v2 namespace" "$?" "1"
"$RW" threads peer-sandbox init --state "$SANDBOX/sbx2" --peers "sa=$SA:peer,sa=$SB:peer" >/dev/null 2>&1
eq "peer-sandbox refuses a duplicate alias" "$?" "64"
"$RW" threads peer-sandbox init --state "$SANDBOX/sbx2" --peers "sa=NOT-A-UUID:peer" >/dev/null 2>&1
eq "peer-sandbox refuses a bad host ID" "$?" "64"
"$RW" threads peer-sandbox init --state "$SANDBOX/sbx2" --peers "sa=$SA:peer" --self zz >/dev/null 2>&1
eq "peer-sandbox refuses a --self outside the roster" "$?" "64"
check "(a failed init left no sandbox directory)" test ! -e "$SANDBOX/sbx2"
eq "init is idempotent for the same --self" "$("$RW" threads peer-sandbox init --state "$SBX" --peers "sa=$SA:peer,sb=$SB:peer,so=$SO:observer" --self sa | jq -r .peer_init)" "unchanged"

# start through the wrapper; the provider's environment (from the recorded -e
# arguments) drives the real tap, which must publish into the sandbox store
mkdir -p "$HOME/proj/sandbox-root"
: >"$FAKE_TMUX_DIR/calls.log"
out="$(env -u RW_THREADS_HOST "$SBX/rw" threads start --root proj/sandbox-root --provider claude --prompt-file - <"$SANDBOX/prompt1")"
check "start through the sandbox wrapper" jqok '.result == "started" and .owner == "sa" and .root == "proj/sandbox-root"' <<<"$out"
TS="$(jq -r .thread_id <<<"$out")"
SIDS="$(jq -r .session_id <<<"$out")"
check "...the thread is in the sandbox store, not the default namespace" bash -c '[ -e "$1/peer/threads/$2.json" ] && [ ! -e "$3/thread-mirror-v2" ]' _ "$SBX" "$TS" "$XDG_STATE_HOME"
PENV=()
while IFS= read -r kv; do PENV+=("$kv"); done < <(tcalls | awk -F'\t' '$2 == "new-session" { for (i = 3; i <= NF; i++) if ($i == "-e") print $(i + 1) }')
eq "the provider environment names the sandbox namespace, config, plugin and thread" "$(printf '%s\n' "${PENV[@]}" | sed -n 's/=.*//p' | sort | paste -sd, -)" "RW_THREADS_PLUGIN_DIR,RW_THREADS_THREAD_ID,THREAD_MIRROR_STATE_DIR,TMUX_REMOTE_WORKSPACES_CONFIG"
TAP="$RW_PLUGIN/../tmux-agent-sessions/scripts/agent-state"
tap() { # tap <event> <extra-json> -- the real publisher in the provider's environment
  jq -nc --arg sid "$SIDS" --arg cwd "$HOME/proj/sandbox-root" "{session_id: \$sid, cwd: \$cwd, transcript_path: null} + $2" |
    env -i PATH="$PATH" HOME="$HOME" "${PENV[@]}" TMUX="$SANDBOX/fake-socket,$$,0" TMUX_PANE=%99 bash "$TAP" claude "$1"
}
tap SessionStart '{source: "startup"}'
check "the real tap's SessionStart reaches the sandbox store and binds the started thread" wait_for 10 test -s "$SBX/peer/bindings/claude--$SIDS"
eq "...to the thread start created" "$(tr -d '\n' <"$SBX/peer/bindings/claude--$SIDS")" "$TS"
tap UserPromptSubmit '{prompt: "go"}'
check "the real tap's UserPromptSubmit commits working in the sandbox journal" wait_for 10 bash -c '[ "$(jq -r .status "$1/peer/journal.jsonl" 2>/dev/null | tail -n1)" = working ]' _ "$SBX"
eq "...one thread there, and the default namespace was never created" "$(find "$SBX/peer/threads" -name '*.json' | wc -l | tr -d ' ') $([ -e "$XDG_STATE_HOME/thread-mirror-v2" ] && echo exists || echo absent)" "1 absent"

finish
