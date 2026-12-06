#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
# shellcheck disable=SC1010,SC2016 # "done" is an argument word; jq programs are single-quoted
# The one thread-mirroring smoke test (dotfiles, not production): six short
# journeys, under a minute in total. Fake ssh, fake tmux, a local webhook
# receiver; no real tmux, ssh, claude or pi, and nothing outside the sandbox.
#
#   1. authority mode: a hook record through process-spool, then list and show
#   2. peer: start, subscribe, a simulated Stop, exactly one authenticated POST
#   3. observer-follow --once: raw transcript, no subscription secret, no file contents
#   4. forced take: owner down, take reports (exit 2), take --force moves the claims
#   5. returning owner: its differing plain root is kept as <root>.rw-recovery-<id>
#   6. a non-git folder: roots add, peer-loop --once, materialize-source elsewhere
#
# `message` text is only asserted present and non-empty (its wording is changing).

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

# ===========================================================================
# 1. authority mode (the default topology, in live use until cutover)
# ===========================================================================
threads_install_wrapper
threads_shadow
PROJ="$HOME/Developer/proj"
mkdir -p "$PROJ/.git" "$PROJ/src"
raw_claude "$L_STATE" SessionStart s1 "$PROJ/src" '{}'
tick
raw_claude "$L_STATE" UserPromptSubmit s1 "$PROJ/src" '{}'
tick
raw_claude "$L_STATE" Stop s1 "$PROJ/src" '{"last_assistant_message":"Final answer.\n\nDone."}'
laptop_rw process-spool
eq "authority: process-spool exits 0" "$?" "0"
AT="$(tr -d '\n' <"$A_DIR/bindings/claude--s1")"
check "authority: the journal has working then done for the thread" \
  test "$(jq -r --arg t "$AT" 'select(.thread_id == $t) | .status' "$JOURNAL" | paste -sd, -)" = "working,done"
out="$(laptop_rw list --json)"
check "authority: list shows the thread, done, with its root" jqok --arg t "$AT" \
  '[.threads[] | select(.thread_id == $t)] | length == 1 and .[0].status == "done" and .[0].root == "Developer/proj"' <<<"$out"
out="$(laptop_rw show "$AT" --json)"
check "authority: show gives the thread, status done and a non-empty message" jqok --arg t "$AT" \
  '.thread_id == $t and .status == "done" and ((.message // "") | length > 0)' <<<"$out"

# ===========================================================================
# 7. revive context: turn_text spans the whole turn (human prompt to now), and
#    cap_message_tail keeps the end of an oversized message. Plain python.
# ===========================================================================
revive_out="$(HOME="$SANDBOX/revive-home" THREAD_MIRROR_STATE_DIR="$SANDBOX/revive-state" RW_THREADS_HOST=authhost \
  TMUX_REMOTE_WORKSPACES_CONFIG="$SANDBOX/revive-config.json" RW_SRC="$THREADS_PY" RW_TMP="$SANDBOX" \
  /usr/bin/python3 -I - <<'PY' 2>&1
import importlib.util, json, os, sys
sys.dont_write_bytecode = True
tmp = os.environ["RW_TMP"]
os.makedirs(os.environ["HOME"], exist_ok=True)
cfg = os.environ["TMUX_REMOTE_WORKSPACES_CONFIG"]
with open(cfg, "w") as f:
    json.dump({"workers": [], "thread_mirroring": {"mode": "shadow", "authority": "authhost"}}, f)
spec = importlib.util.spec_from_file_location("rwthreads", os.environ["RW_SRC"])
mod = importlib.util.module_from_spec(spec)
sys.modules["rwthreads"] = mod
spec.loader.exec_module(mod)

def write(name, lines):
    path = os.path.join(tmp, name)
    with open(path, "w") as f:
        f.write("\n".join(json.dumps(l) for l in lines) + "\n")
    return path

def check(desc, got, want):
    print(("ok   " if got == want else "FAIL ") + desc + ("" if got == want else " (got %r, want %r)" % (got, want)))

claude = write("revive-claude.jsonl", [
    {"type": "user", "origin": {"kind": "human"}, "message": {"role": "user", "content": "go"}},
    {"type": "assistant", "message": {"role": "assistant", "content": [{"type": "text", "text": "SYNTHESIS"}]}},
    {"type": "user", "origin": {"kind": "task-notification"}, "message": {"role": "user", "content": "<task-notification>done</task-notification>"}},
    {"type": "assistant", "message": {"role": "assistant", "content": [{"type": "text", "text": "ack"}]}},
])
pi = write("revive-pi.jsonl", [
    {"type": "message", "message": {"role": "user", "content": [{"type": "text", "text": "go"}]}},
    {"type": "message", "message": {"role": "assistant", "content": [{"type": "text", "text": "SYNTHESIS"}]}},
    {"type": "custom_message", "customType": "delegate", "content": "Delegate finished", "display": True},
    {"type": "message", "message": {"role": "assistant", "content": [{"type": "text", "text": "ack"}]}},
])
check("claude: a task-notification does not split the turn", (mod.turn_text("claude", claude) or (None,))[0], "SYNTHESIS\n\nack")
check("pi: a delegate custom_message does not split the turn", (mod.turn_text("pi", pi) or (None,))[0], "SYNTHESIS\n\nack")
text, truncated = mod.cap_message_tail("x" * 70000 + "TAILEND")
check("cap_message_tail: keeps the end, marks the cut", (text.startswith("[... "), text.endswith("TAILEND"), truncated), (True, True, True))
PY
)"
while IFS= read -r line; do
  case "$line" in
    "ok   "*) ok "revive: ${line#ok   }" ;;
    *) bad "revive: ${line#FAIL }" ;;
  esac
done <<<"$revive_out"
check "revive: all three checks ran" test "$(grep -c '^ok \|^FAIL ' <<<"$revive_out")" = 3

# ===========================================================================
# peer topology: one setup for journeys 2-6
# ===========================================================================
export RW_THREADS_SEND_SETTLE=0
export RW_THREADS_MIRROR_COALESCE_SECONDS=0.2
BSECRET="bearer-secret-5e3f"
PEER_ON_STATUS="[\"$RW_PLUGIN/hooks/on-status-webhook\"]"
peer_setup
peer_init_all
peer_start_receiver "$BSECRET"
check "the webhook receiver is listening" test -n "${BASE:-}"

# the fake tmux: records calls, hands out pane ids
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
    n=$(($(cat "$d/pane-counter" 2>/dev/null || echo 0) + 1))
    echo "$n" >"$d/pane-counter"
    echo "%$n" >>"$d/panes"
    echo "%$n"
    ;;
  load-buffer) cat >/dev/null ;;
  display-message)
    pane=""
    while [ $# -gt 0 ]; do [ "$1" = -t ] && pane="$2"; shift; done
    grep -qx -- "$pane" "$d/panes" 2>/dev/null && echo "$pane" || exit 1
    ;;
esac
exit 0
EOF
chmod +x "$SANDBOX/bin/tmux"

PA="$(peer_id pa)"
PB="$(peer_id pb)"
tfile() { printf '%s/threads/%s.json' "$(peer_dir "$1")" "$2"; }
tree_sig() {
  /usr/bin/python3 - "$1" <<'PY'
import hashlib, os, sys
root = sys.argv[1]
rows = []
for dp, dn, fn in os.walk(root):
    dn[:] = sorted(d for d in dn if d != ".git")
    for n in sorted(fn):
        p = os.path.join(dp, n)
        h = hashlib.sha256(open(p, "rb").read()).hexdigest()[:16]
        rows.append("%s %s %s" % (os.path.relpath(p, root), "x" if os.stat(p).st_mode & 0o111 else "-", h))
print("\n".join(sorted(rows)))
PY
}
claims_are() { # <alias> <tid> <rid> <epoch> <owner id>
  jq -e --argjson e "$4" --arg o "$5" '.control_epoch == $e and .owner_host_id == $o' "$(tfile "$1" "$2")" >/dev/null &&
    jq -e --argjson e "$4" --arg o "$5" '.root_epoch == $e and .owner_host_id == $o' "$(peer_dir "$1")/root-claims/$3.json" >/dev/null
}

# ===========================================================================
# 2. start, subscribe, wake: exactly one POST with the bearer header
# ===========================================================================
HA="$(peer_home pa)"
mkdir -p "$HA/proj/s1"
printf 'start-prompt please\n' >"$SANDBOX/prompt1"
printf '%s/wake\nauth=bearer\nsecret=%s\n' "$BASE" "$BSECRET" >"$SANDBOX/url.txt"
out="$(prw pa start --root proj/s1 --provider claude --prompt-file "$SANDBOX/prompt1")"
check "start: started on pa, with a thread, a session and a cursor" jqok \
  '.result == "started" and .owner == "pa" and (.thread_id | length == 36) and (.session_id | length == 36) and (.cursor | startswith("c1."))' <<<"$out"
T1="$(jq -r .thread_id <<<"$out")"
SID1="$(jq -r .session_id <<<"$out")"
check "start: the fake tmux was asked for a detached session in the root" \
  grep -q "pa.new-session.-d.-s.rwt-${T1:0:8}.-c.$HA/proj/s1" "$FAKE_TMUX_DIR/calls.log"
out="$(prw pa subscribe "$T1" --until done --url-file "$SANDBOX/url.txt" --tag wake-1)"
check "subscribe: armed with a cursor" jqok '.result == "armed" and (.cursor | startswith("c1."))' <<<"$out"
check "setup control: the secret is stored on pa while the one-shot is armed (so the observer greps mean something)" bash -c \
  'find "$2" -type f -exec grep -lF "$1" {} + | grep -q .' _ "$BSECRET" "$(peer_state pa)"
# the provider's records (simulated taps): the transcript carries a marker, the root a file marker
TX="$HA/.claude/projects/-smoke/$SID1.jsonl"
mkdir -p "$(dirname "$TX")"
printf '{"type":"user","message":{"role":"user","content":"TRANSCRIPT-MARKER-4471 go"}}\n{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"on it"}]}}\n' >"$TX"
printf 'FILE-CONTENT-MARKER-7f3c\n' >"$HA/proj/s1/notes.txt"
raw_claude "$(peer_state pa)" SessionStart "$SID1" "$HA/proj/s1" "{\"transcript_path\":\"$TX\"}"
tick
raw_claude "$(peer_state pa)" UserPromptSubmit "$SID1" "$HA/proj/s1" '{"prompt":"go"}'
tick
raw_claude "$(peer_state pa)" Stop "$SID1" "$HA/proj/s1" "{\"transcript_path\":\"$TX\",\"last_assistant_message\":\"All finished.\"}"
prw pa process-spool >/dev/null
check "a done event delivers a POST" wait_for 10 recv_is 1
sleep 0.5
eq "...exactly one POST" "$(nrecv)" "1"
rec="$(tail -n1 "$RECV_LOG")"
check "...a POST with the correct bearer token" jqok '.method == "POST" and .path == "/wake" and .auth_ok == true' <<<"$rec"
check "...the body has thread_id, status, a non-empty message and a cursor (and no secret)" jqok --arg t "$T1" --arg s "$BSECRET" \
  '(.body | fromjson) as $b | $b.thread_id == $t and $b.status == "done" and (($b.message // "") | length > 0)
   and ($b.cursor | startswith("c1.")) and (.body | contains($s) | not)' <<<"$rec"

# ===========================================================================
# 3. the observer gets the transcript but no secrets and no file contents
# ===========================================================================
prw pa light-pass >/dev/null
prw ob observer-follow --once >"$SANDBOX/follow.out" 2>"$SANDBOX/follow.err"
eq "observer-follow --once exits 0" "$?" "0"
OBD="$(peer_dir ob)"
check "the observer holds the raw transcript, byte for byte" cmp -s "$TX" "$OBD/light/transcripts/$T1.jsonl"
check "the observer has the thread, without local data or subscriptions" jqok \
  '.local == {} and (has("subscriptions") | not)' "$OBD/threads/$T1.json"
for needle in "$BSECRET" "$BASE" "FILE-CONTENT-MARKER-7f3c"; do
  check "the observer holds no '$needle'" bash -c '! grep -rqF "$1" "$2"' _ "$needle" "$(peer_home ob)"
done
check "the observer holds no subscription records" bash -c \
  '[ -z "$(ls "$1/subscriptions" "$1/subscription-tombstones" 2>/dev/null)" ]' _ "$OBD"

# ===========================================================================
# 6. a non-git folder: roots add, peer-loop --once, materialize-source elsewhere
# ===========================================================================
PLAIN="$(peer_home pc)/work/folder"
mkdir -p "$PLAIN/src/deep" "$PLAIN/bin"
printf 'alpha\n' >"$PLAIN/src/a.txt"
printf 'beta\n' >"$PLAIN/src/deep/b.txt"
printf '#!/bin/sh\necho hi\n' >"$PLAIN/bin/run.sh"
chmod 755 "$PLAIN/bin/run.sh"
ln -s src/a.txt "$PLAIN/link-to-a"
out="$(prw pc roots add "$PLAIN")"
check "roots add: added, plain, owned by pc" jqok '.result == "added" and .kind == "plain" and .owner == "pc" and .root == "work/folder"' <<<"$out"
RID="$(jq -r .root_id <<<"$out")"
out="$(prw pc peer-loop --once)"
check "peer-loop --once captured and checkpointed the folder" jqok --arg r "$RID" \
  '.heavy.roots[$r].source == "promoted" and .heavy.roots[$r].checkpoint_result == "created"' <<<"$out"
prw pb materialize-source "$RID" --dest "$SANDBOX/m-pb" >/dev/null 2>"$SANDBOX/mat.err"
eq "pb's materialize-source rebuilds the tree exactly (content, exec bit)" "$(tree_sig "$SANDBOX/m-pb")" "$(tree_sig "$PLAIN")"
check "...and the symlink stays a symlink" bash -c '[ -L "$1/link-to-a" ] && [ "$(readlink "$1/link-to-a")" = src/a.txt ]' _ "$SANDBOX/m-pb"

# ===========================================================================
# 4. forced take: owner down, take reports (exit 2), take --force moves the claims
# ===========================================================================
mkdir -p "$HA/work/plain/src"
printf 'main of plain\n' >"$HA/work/plain/src/main.txt"
TR="$HA/.claude/projects/-plain/7aaaaaaa-0001-4000-8000-000000000001.jsonl"
mkdir -p "$(dirname "$TR")"
printf '{"type":"user","cwd":"%s","message":{"content":"hello"}}\n' "$HA/work/plain" >"$TR"
extra="{\"root\":\"work/plain\",\"transcript_path\":\"$TR\"}"
pingest pa "$(evt_json bind pa claude 7aaaaaaa-0001-4000-8000-000000000001 "" "" "$extra")" >/dev/null
pevent pa status claude 7aaaaaaa-0001-4000-8000-000000000001 awaiting "last words" >/dev/null
T2="$(ptid pa claude 7aaaaaaa-0001-4000-8000-000000000001)"
R2="$(jq -r .root_id "$(tfile pa "$T2")")"
prw pa peer-loop --once >/dev/null
# pb has differing content at the destination (a plain folder of its own)
DEST="$(peer_home pb)/work/plain"
mkdir -p "$DEST" && printf 'stranger\n' >"$DEST/stranger.txt"
pnet_down pa
prw pb take "$T2" >"$SANDBOX/o" 2>"$SANDBOX/err"
eq "take of an unreachable owner without --force: exit 2" "$?" "2"
check "...it printed the report: owner pa, unreachable" jqok '.owner == "pa" and .owner_reachable == false' "$SANDBOX/o"
check "...and moved nothing (claims still pa, epoch 1)" claims_are pb "$T2" "$R2" 1 "$PA"
out="$(prw pb take "$T2" --force 2>/dev/null)"
eq "take --force: exit 0" "$?" "0"
check "...taken, forced, epoch 2" jqok -s '.[-1].result == "taken" and .[-1].mode == "forced" and .[-1].control_epoch == 2 and .[-1].root_epoch == 2' <<<"$out"
check "...claims are (2, pb) for thread and root" claims_are pb "$T2" "$R2" 2 "$PB"
check "...pb has the checkpoint tree" test "$(cat "$DEST/src/main.txt")" = "main of plain"
check "...and resumed the provider in a fake-tmux session" grep -q "pb.new-session.-d.-s.rwt-${T2:0:8}" "$FAKE_TMUX_DIR/calls.log"
SIBW="$(ls -d "$DEST".rw-recovery-* 2>/dev/null | head -1)"
check "...the destination's own differing content was kept as a sibling" test -n "$SIBW" -a "$(cat "$SIBW/stranger.txt" 2>/dev/null)" = "stranger"

# ===========================================================================
# 5. the returning owner keeps its copy: its differing plain root is a sibling
# ===========================================================================
printf 'edited while away\n' >"$HA/work/plain/src/main.txt"
printf 'new file\n' >"$HA/work/plain/extra.txt"
pnet_up pa
psync_all
prw pa peer-loop --once >/dev/null
SIBL="$(ls -d "$HA/work/plain".rw-recovery-* 2>/dev/null | head -1)"
check "the returning owner kept a <root>.rw-recovery-<id> sibling" test -n "$SIBL"
check "...holding its edit and its new file" bash -c '[ "$(cat "$1/src/main.txt")" = "edited while away" ] && [ "$(cat "$1/extra.txt")" = "new file" ]' _ "${SIBL:-/nonexistent}"
check "...with a loser record naming that path" bash -c 'grep -l "\"side\": *\"loser\"" "$1"/recovery/*.json | xargs grep -q "$2"' _ "$(peer_dir pa)" "${SIBL:-/nonexistent}"
check "pa agrees the claims are (2, pb)" claims_are pa "$T2" "$R2" 2 "$PB"

finish
