#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
# shellcheck disable=SC1010,SC2010 # "done" is an argument word here, not a keyword
# Thread mirroring v2, P1: raw spool records (what the taps write) become
# normalized events (I6, I7), flow laptop -> authority over the fake ssh or
# in process on the authority (I8), carry capped user-visible text only (D8),
# and `show` reports its source and freshness honestly (I12).

set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
rw_test_sandbox
# shellcheck source=threads_lib.sh
source "$RW_TEST_DIR/threads_lib.sh"
threads_install_wrapper
threads_shadow

# A project on the laptop (a git worktree: it has a .git entry) and one on
# the authority, both under their homes.
PROJ="$HOME/Developer/proj"
mkdir -p "$PROJ/.git" "$PROJ/src"
WPROJ="$FAKE_WORKER_HOME/Developer/proj"
mkdir -p "$WPROJ/.git"
cl() { raw_claude "$L_STATE" "$@"; tick; }
pi() { raw_pi "$L_STATE" "$@"; tick; }
by_thread() { jq -c --arg t "$1" 'select(.thread_id == $t)' "$JOURNAL"; }
statuses_of() { by_thread "$1" | jq -r .status | paste -sd, -; }
thread_of() { # <provider--session> -> thread id
  tr -d '\n' <"$A_DIR/bindings/$1"
}

# --- Claude: Working, Awaiting, Done (I7) ----------------------------------------
TX="$HOME/claude-s1.jsonl"
cat >"$TX" <<'EOF'
{"type":"user","isSidechain":false,"message":{"role":"user","content":"first prompt"},"timestamp":"2000-01-01T00:00:00Z"}
{"type":"assistant","isSidechain":false,"message":{"role":"assistant","content":[{"type":"text","text":"OLD TURN TEXT"}]},"timestamp":"2000-01-01T00:00:01Z"}
{"type":"user","isSidechain":false,"message":{"role":"user","content":[{"type":"text","text":"do the thing"}]},"timestamp":"2000-01-01T00:00:02Z"}
{"type":"assistant","isSidechain":false,"message":{"role":"assistant","content":[{"type":"thinking","thinking":"SECRET THOUGHT"},{"type":"text","text":"Visible part one"},{"type":"tool_use","name":"Bash","input":{"command":"SECRET CMD"}}]},"timestamp":"2000-01-01T00:00:03Z"}
{"type":"user","isSidechain":false,"message":{"role":"user","content":[{"type":"tool_result","content":"SECRET RESULT"}]},"timestamp":"2000-01-01T00:00:04Z"}
{"type":"assistant","isSidechain":true,"message":{"role":"assistant","content":[{"type":"text","text":"SIDECHAIN TEXT"}]},"timestamp":"2000-01-01T00:00:05Z"}
{"type":"assistant","isSidechain":false,"message":{"role":"assistant","content":[{"type":"text","text":"Latest visible"},{"type":"tool_use","name":"AskUserQuestion","input":{"questions":[{"question":"SECRET QUESTION"}]}}]},"timestamp":"2000-01-01T00:00:06Z"}
EOF
TXJ="{\"transcript_path\":\"$TX\"}"
cl SessionStart s1 "$PROJ/src" "$TXJ"
cl UserPromptSubmit s1 "$PROJ/src" "$TXJ"
cl PreToolUse s1 "$PROJ" "{\"transcript_path\":\"$TX\",\"tool_name\":\"Bash\"}"
cl PreToolUse s1 "$PROJ" "{\"transcript_path\":\"$TX\",\"tool_name\":\"AskUserQuestion\",\"tool_input\":{\"questions\":[{\"question\":\"SECRET QUESTION\"}]}}"
cl PostToolUse s1 "$PROJ" '{"tool_name":"AskUserQuestion"}'
cl PostToolUse s1 "$PROJ" '{"tool_name":"Bash"}'
cl Stop s1 "$PROJ" "{\"transcript_path\":\"$TX\",\"last_assistant_message\":\"Final answer\\n\\nDone.\",\"background_tasks\":[]}"
laptop_rw process-spool
eq "process-spool exits 0" "$?" "0"
T1="$(thread_of claude--s1)"
eq "claude: Working, Awaiting, Working, Done in order" "$(statuses_of "$T1")" "working,awaiting,working,done"
eq "claude: Bash tool events publish nothing" "$(by_thread "$T1" | wc -l | tr -d ' ')" "4"
eq "claude: Working events have null messages" "$(by_thread "$T1" | jq -c 'select(.status=="working") | .message' | sort -u)" "null"
eq "claude: Awaiting carries the turn's latest user-visible text only" "$(by_thread "$T1" | jq -r 'select(.status=="awaiting") | .message')" "Latest visible"
eq "claude: Done carries last_assistant_message" "$(by_thread "$T1" | jq -r 'select(.status=="done") | .message')" $'Final answer\n\nDone.'
check "claude: no thinking, tool arguments, tool results or sidechain text in the journal" bash -c '! grep -qE "SECRET|SIDECHAIN|OLD TURN" "$1"' _ "$JOURNAL"
eq "claude: root is the home-relative worktree, not the subdirectory" "$(by_thread "$T1" | jq -r .root | sort -u)" "Developer/proj"
eq "claude: events came from the laptop at epoch 1" "$(by_thread "$T1" | jq -c '[.host,.control_epoch,.provider]' | sort -u)" '["laptop",1,"claude"]'
eq "claude: the spool is drained" "$(ls "$L_STATE/spool" | wc -l | tr -d ' ')" "0"
eq "claude: the binding cache holds thread and epoch" "$(jq -c '[.thread_id,.control_epoch,.host]' "$L_STATE/bindings-cache/claude--s1")" "[\"$T1\",1,\"laptop\"]"
eq "thread bound the transcript path" "$(jq -r '.bindings[0].transcript_path' "$A_DIR/threads/$T1.json")" "$TX"

# A Claude Stop is Done no matter what: there is no visibility input (D8).
cl SessionStart v1 "$PROJ" '{}'
cl SessionStart v2 "$PROJ" '{}'
cl UserPromptSubmit v1 "$PROJ" '{}'
cl UserPromptSubmit v2 "$PROJ" '{}'
cl Stop v1 "$PROJ" '{"last_assistant_message":"in view","pane_active":true,"window_active":true,"session_attached":true}'
cl Stop v2 "$PROJ" '{"last_assistant_message":"hidden","pane_active":false,"window_active":false,"session_attached":false}'
laptop_rw process-spool
eq "visible completed pane: Done" "$(statuses_of "$(thread_of claude--v1)")" "working,done"
eq "hidden completed pane: Done" "$(statuses_of "$(thread_of claude--v2)")" "working,done"

# Stop variants, conditional done, elicitation (I7).
cl Stop s2 "$PROJ" '{"last_assistant_message":"Which one?\n\nAwaiting your input."}'
cl Stop s2 "$PROJ" '{"last_assistant_message":"still going","background_tasks":[{"type":"subagent","status":"running"}]}'
cl Stop s2 "$PROJ" '{"last_assistant_message":"Q?\nAwaiting your input.  \n","background_tasks":[{"type":"subagent","status":"running"}]}'
cl Stop s2 "$PROJ" '{"last_assistant_message":"all quiet","background_tasks":[{"type":"subagent","status":"completed"},{"type":"shell","status":"Killed"}]}'
cl UserPromptSubmit s2 "$PROJ" '{}'
cl Notification s2 "$PROJ" '{"notification_type":"idle_prompt"}'
cl Notification s2 "$PROJ" '{"notification_type":"idle_prompt"}'
cl Notification s2 "$PROJ" '{"notification_type":"permission_prompt"}'
cl Notification s2 "$PROJ" "{\"notification_type\":\"elicitation_dialog\",\"transcript_path\":\"$TX\"}"
laptop_rw process-spool
T2="$(thread_of claude--s2)"
eq "claude Stop/Notification mapping" "$(statuses_of "$T2")" "awaiting,working,awaiting,done,working,done,awaiting"
eq "awaiting marker message is the whole text" "$(by_thread "$T2" | jq -c 'select(.status=="awaiting") | .message' | head -n2 | paste -sd, -)" '"Which one?\n\nAwaiting your input.","Q?\nAwaiting your input.  \n"'
eq "idle_prompt done has a null message" "$(by_thread "$T2" | jq -c 'select(.status=="done") | .message' | tail -n1)" "null"
eq "second idle_prompt (not working) was dropped" "$(by_thread "$T2" | wc -l | tr -d ' ')" "7"
eq "elicitation awaiting reads the transcript, not the dialog" "$(by_thread "$T2" | jq -r 'select(.status=="awaiting") | .message' | tail -n1)" "Latest visible"
cl Stop s3 "$PROJ" '{"last_assistant_message":"old claude"}'
laptop_rw process-spool
eq "Stop without background_tasks (older Claude) is done" "$(statuses_of "$(thread_of claude--s3)")" "done"
cl SessionEnd s3 "$PROJ" '{}'
cl PostToolUse s3 "$PROJ" '{"tool_name":"Read"}'
n="$(journal_count)"
laptop_rw process-spool
eq "ignored events append nothing" "$(journal_count)" "$n"

# --- pi: Working, Awaiting, Done ---------------------------------------------------
PS="$HOME/pi-p1.jsonl"
cat >"$PS" <<'EOF'
{"type":"session","id":"p1"}
{"type":"message","message":{"role":"user","content":[{"type":"text","text":"old question"}]}}
{"type":"message","message":{"role":"assistant","content":[{"type":"text","text":"OLD PI ANSWER"}],"stopReason":"stop"}}
{"type":"message","message":{"role":"user","content":[{"type":"text","text":"new question"}]}}
{"type":"message","message":{"role":"assistant","content":[{"type":"thinking","thinking":"PI SECRET THOUGHT"},{"type":"text","text":"pi visible text"},{"type":"toolCall","name":"bash","arguments":{"command":"PI SECRET ARGS"}}],"stopReason":"toolUse"}}
{"type":"message","message":{"role":"toolResult","content":[{"type":"text","text":"PI SECRET RESULT"}]}}
EOF
pi p1 bind "$PROJ" "" "$PS"
pi p1 working "$PROJ" "" "$PS"
pi p1 awaiting "$PROJ" $'Pick one \033[31mred\033[0m\r\nplease\a' "$PS"
pi p1 working "$PROJ" "" "$PS"
pi p1 done "$PROJ" "pi finished" "$PS"
laptop_rw process-spool
TP="$(thread_of pi--p1)"
eq "pi: Working, Awaiting, Working, Done in order" "$(statuses_of "$TP")" "working,awaiting,working,done"
eq "pi: Working has a null message" "$(by_thread "$TP" | jq -c 'select(.status=="working") | .message' | sort -u)" "null"
eq "pi: Awaiting text has terminal control sequences removed" "$(by_thread "$TP" | jq -r 'select(.status=="awaiting") | .message')" $'Pick one red\nplease'
eq "pi: Done text" "$(by_thread "$TP" | jq -r 'select(.status=="done") | .message')" "pi finished"
eq "pi: provider and session file binding" "$(jq -c '[.provider,.bindings[0].transcript_path]' "$A_DIR/threads/$TP.json")" "[\"pi\",\"$PS\"]"
eq "pi: the sequences are monotonic across providers" "$(journal_lines | jq -r .sequence | paste -sd, - | tr ',' '\n' | sort -n -c && echo sorted)" "sorted"

# --- 64 KiB cap on a multibyte message (D8) --------------------------------------
BIG="$SANDBOX/big.txt"
/usr/bin/python3 -c 'import sys; sys.stdout.write("日" * 30000)' >"$BIG" # 90000 bytes
pi pbig bind "$PROJ" "" ""
pi pbig working "$PROJ" "" ""
pi pbig done "$PROJ" "@$BIG" ""
/usr/bin/python3 -c 'import json; json.dump({"last_assistant_message": "é" * 40000 + "tail"}, open("'"$SANDBOX"'/bigclaude.json", "w"))'
cl UserPromptSubmit cbig "$PROJ" '{}'
cl Stop cbig "$PROJ" "@$SANDBOX/bigclaude.json"
laptop_rw process-spool
ev="$(by_thread "$(thread_of pi--pbig)" | jq -c 'select(.status=="done")')"
msg_bytes="$(jq -j .message <<<"$ev" | wc -c | tr -d ' ')"
eq "capped message is 21845 characters (65535 bytes: no split character)" "$(jq -r '.message | length' <<<"$ev")" "21845"
check "capped message is at most 64 KiB of UTF-8" test "$msg_bytes" -le 65536
eq "capped message sets message_truncated" "$(jq -r .message_truncated <<<"$ev")" "true"
check "capped message is valid UTF-8" bash -c 'jq -j .message <<<"$1" | /usr/bin/python3 -c "import sys; sys.stdin.buffer.read().decode(\"utf-8\")"' _ "$ev"
ev="$(by_thread "$(thread_of claude--cbig)" | jq -c 'select(.status=="done")')"
eq "claude: 40004 two-byte characters are cut to 32768" "$(jq -r '.message | length' <<<"$ev")" "32768"
eq "claude: truncated flag" "$(jq -r .message_truncated <<<"$ev")" "true"
eq "an uncapped message is not flagged" "$(by_thread "$T1" | jq -r 'select(.status=="done") | .message_truncated')" "false"

# --- flush over the fake ssh: laptop spool, authority journal (I8) -------------------
: >"$FAKE_SSH_LOG"
cl SessionStart f1 "$PROJ" '{}'
cl UserPromptSubmit f1 "$PROJ" '{}'
cl Stop f1 "$PROJ" '{"last_assistant_message":"flushed"}'
laptop_rw process-spool
eq "bind ends a batch: two ssh calls for bind + the rest" "$(grep -c 'threads ingest' "$FAKE_SSH_LOG")" "2"
TF="$(thread_of claude--f1)"
eq "flushed events committed in order" "$(statuses_of "$TF")" "working,done"
eq "events after the bind carry the epoch the bind returned" "$(by_thread "$TF" | jq -r .control_epoch | sort -u)" "1"
check "ssh used the authority alias, remote rw wrapper and BatchMode path" bash -c 'head -n1 "$1" | grep -q "^fakeworker	.*rw-authority.* threads ingest"' _ "$FAKE_SSH_LOG"

# The ssh invocation: BatchMode, the rw connect timeout (3 s in this config),
# the authority alias, then the remote rw command.
cat >"$SANDBOX/bin/ssh-args" <<EOS
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$SANDBOX/ssh-args.log"
exec "$SANDBOX/bin/ssh" "\$@"
EOS
chmod +x "$SANDBOX/bin/ssh-args"
cl UserPromptSubmit f3 "$PROJ" '{}'
RW_SSH_BIN="$SANDBOX/bin/ssh-args" laptop_rw process-spool
check "ssh argv: BatchMode, ConnectTimeout, authority, remote rw threads ingest" bash -c \
  'grep -q "^-o BatchMode=yes -o ConnectTimeout=3 fakeworker .*rw-authority.* threads ingest$" "$1"' _ "$SANDBOX/ssh-args.log"
check "...and that flush landed" test "$(statuses_of "$(thread_of claude--f3)")" = working

# Authority unreachable: the spool stays intact, the next publish drains it.
touch "$FAKE_SSH_DOWN"
n="$(journal_count)"
cl UserPromptSubmit f1 "$PROJ" '{}'
laptop_rw process-spool
eq "ssh down: process-spool still exits 0" "$?" "0"
eq "ssh down: nothing reached the journal" "$(journal_count)" "$n"
eq "ssh down: the normalized event waits in the spool" "$(ls "$L_STATE/spool" | grep -c '\.evt$')" "1"
cl Stop f1 "$PROJ" '{"last_assistant_message":"after the outage"}'
laptop_rw process-spool
eq "ssh down: both events spooled, none lost" "$(ls "$L_STATE/spool" | grep -c '\.evt$')" "2"
rm -f "$FAKE_SSH_DOWN"
cl UserPromptSubmit f2 "$PROJ" '{}'
laptop_rw process-spool
eq "the next publish drains the spool" "$(ls "$L_STATE/spool" | wc -l | tr -d ' ')" "0"
eq "the outage events landed in their original order" "$(statuses_of "$TF")" "working,done,working,done"
eq "...with their own text" "$(by_thread "$TF" | jq -r '.message' | tail -n1)" "after the outage"
eq "the new session published too" "$(statuses_of "$(thread_of claude--f2)")" "working"

# An event re-sent after a lost reply is a duplicate, not a second event.
cl UserPromptSubmit rs "$PROJ" '{}'
laptop_rw process-spool
n="$(journal_count)"
ev_json="$(evt_json status laptop claude rs done once)"
printf '%s\n%s\n' "$ev_json" "$ev_json" | auth_rw ingest >/dev/null
eq "an event sent twice appends once" "$(( $(journal_count) - n ))" "1"

# --- shadow observed takeover through the real publish path ---------------------------
cl SessionStart tk "$PROJ" '{}'
cl UserPromptSubmit tk "$PROJ" '{}'
laptop_rw process-spool
TK="$(thread_of claude--tk)"
eq "takeover setup: laptop controls at epoch 1" "$(jq -c '[.controller,.control_epoch]' "$A_DIR/threads/$TK.json")" '["laptop",1]'
# The legacy handoff resumes the session on the authority host: a bind from there.
auth_bind="$(evt_json bind fakeworker claude tk "" "" '{"root":"Developer/proj"}')"
r="$(ingest_auth "$auth_bind")"
eq "a bind from the other host bumps the epoch" "$(jq -r .control_epoch <<<"$r")" "2"
n="$(journal_count)"
cl Stop tk "$PROJ" '{"last_assistant_message":"from the old host"}'
laptop_rw process-spool
eq "the old host's status at the old epoch is rejected" "$(journal_count)" "$n"
eq "...and logged in rejected.jsonl" "$(jq -r 'select(.reason=="stale_epoch" and .thread_id=="'"$TK"'") | .event.message' "$A_DIR/rejected.jsonl")" "from the old host"
eq "...and kept in the laptop's spool-rejected.jsonl" "$(jq -r 'select(.reason=="stale_epoch") | .event.message' "$L_STATE/spool-rejected.jsonl" | tail -n1)" "from the old host"
eq "the rejected event does not stay in the spool" "$(ls "$L_STATE/spool" | wc -l | tr -d ' ')" "0"
cl SessionStart tk "$PROJ" '{}'
cl Stop tk "$PROJ" '{"last_assistant_message":"back on the laptop"}'
laptop_rw process-spool
eq "legacy handback binds again: epoch 3, and the old cache is replaced" "$(jq -r .control_epoch "$L_STATE/bindings-cache/claude--tk")" "3"
eq "...so new events commit under epoch 3" "$(by_thread "$TK" | jq -r .control_epoch | tail -n1)" "3"

# --- authority-local publisher: the same ingest path, no ssh -------------------------
: >"$FAKE_SSH_LOG"
raw_claude "$A_STATE" SessionStart a1 "$WPROJ" '{}'
tick
raw_claude "$A_STATE" UserPromptSubmit a1 "$WPROJ" '{}'
tick
raw_claude "$A_STATE" Stop a1 "$WPROJ" '{"last_assistant_message":"authority text"}'
auth_rw process-spool
TA="$(thread_of claude--a1)"
eq "authority-local events commit" "$(statuses_of "$TA")" "working,done"
eq "authority-local events carry the authority host" "$(by_thread "$TA" | jq -r .host | sort -u)" "fakeworker"
eq "authority-local publishing does not use ssh" "$(wc -l <"$FAKE_SSH_LOG" | tr -d ' ')" "0"
eq "authority-local root" "$(by_thread "$TA" | jq -r .root | sort -u)" "Developer/proj"

# Concurrent publishers: every record lands exactly once, in order.
for i in 1 2 3 4 5 6; do
  cl UserPromptSubmit cc "$PROJ" '{}'
  cl Stop cc "$PROJ" "{\"last_assistant_message\":\"turn $i\"}"
done
for i in 1 2 3 4; do laptop_rw process-spool & done
wait
eq "concurrent process-spool: all 12 events, none twice" "$(statuses_of "$(thread_of claude--cc)")" "working,done,working,done,working,done,working,done,working,done,working,done"
eq "...in hook order" "$(by_thread "$(thread_of claude--cc)" | jq -r 'select(.status=="done") | .message' | paste -sd, -)" "turn 1,turn 2,turn 3,turn 4,turn 5,turn 6"
eq "...and the spool is empty" "$(ls "$L_STATE/spool" | wc -l | tr -d ' ')" "0"

# --- show (I12) ----------------------------------------------------------------------
show_json() { "$@" --json; }
# Controller = fakeworker: its transcript lives in the worker home.
WTX="$FAKE_WORKER_HOME/claude-sh.jsonl"
cat >"$WTX" <<'EOF'
{"type":"user","message":{"role":"user","content":"go"},"timestamp":"2000-01-01T00:00:00Z"}
{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"working text so far"},{"type":"thinking","thinking":"SHOW SECRET"}]},"timestamp":"2000-01-01T00:00:01Z"}
EOF
shbind="$(evt_json bind fakeworker claude sh "" "" "{\"root\":\"Developer/proj\",\"transcript_path\":\"$WTX\"}")"
ingest_auth "$shbind" >/dev/null
ingest_auth "$(evt_json status fakeworker claude sh working)" >/dev/null
TS="$(thread_of claude--sh)"
out="$(auth_rw show "$TS" --json)"
eq "show (authority, authority-controlled, Working): transcript text" "$(jq -c '[.status,.message,.source,.fresh,.message_truncated]' <<<"$out")" '["working","working text so far","transcript",true,false]'
check "show json has the spec fields" bash -c 'jq -e "keys == [\"fresh\",\"message\",\"message_truncated\",\"observed_at\",\"source\",\"status\",\"thread_id\"]" <<<"$1" >/dev/null' _ "$out"
check "show never returns thinking" bash -c '! grep -q "SHOW SECRET" <<<"$1"' _ "$out"
out="$(laptop_rw show "$TS" --json)"
eq "show from the laptop reaches the authority's transcript" "$(jq -c '[.message,.source,.fresh]' <<<"$out")" '["working text so far","transcript",true]'
ingest_auth "$(evt_json status fakeworker claude sh done 'event text')" >/dev/null
out="$(auth_rw show "$TS" --json)"
eq "Done with an older transcript: the event message (journal), controller verified" "$(jq -c '[.message,.source,.fresh]' <<<"$out")" '["event text","journal",true]'
cat >>"$WTX" <<'EOF'
{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"newer transcript text"}]},"timestamp":"2999-01-01T00:00:00Z"}
EOF
out="$(auth_rw show "$TS" --json)"
eq "Done with a newer transcript: transcript text" "$(jq -c '[.message,.source,.fresh]' <<<"$out")" '["newer transcript text","transcript",true]'
out="$(auth_rw show "$TS")"
check "show text form: header and message" bash -c 'grep -q "^status: done" <<<"$1" && grep -q "^source: transcript (fresh)" <<<"$1" && grep -q "newer transcript text" <<<"$1"' _ "$out"

# Controller = laptop: the authority cannot reach it (no inbound ssh).
out="$(auth_rw show "$T1" --json)"
eq "show on the authority of a laptop thread: journal, fresh false" "$(jq -c '[.status,.message,.source,.fresh]' <<<"$out")" '["done","Final answer\n\nDone.","journal",false]'
out="$(auth_rw show "$(thread_of claude--f2)" --json)"
eq "...a Working laptop thread has no safe text: null, fresh false" "$(jq -c '[.status,.message,.source,.fresh]' <<<"$out")" '["working",null,"journal",false]'
# From the laptop, the controller is this host: the local transcript.
echo '{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"laptop local text"}]},"timestamp":"2999-01-01T00:00:00Z"}' >>"$TX"
out="$(laptop_rw show "$T1" --json)"
eq "show on the laptop of a laptop thread: its own transcript" "$(jq -c '[.message,.source,.fresh]' <<<"$out")" '["laptop local text","transcript",true]'
# pi, controller = laptop. Without a record timestamp the transcript cannot
# prove it is newer than the Done event (file mtime dates the last write, not
# the text), so the event message stands.
echo '{"type":"message","message":{"role":"assistant","content":[{"type":"text","text":"pi untimed text"}]}}' >>"$PS"
out="$(laptop_rw show "$TP" --json)"
eq "pi show: untimed transcript text never beats the event" "$(jq -c '[.status,.source,.fresh]' <<<"$out")" '["done","journal",true]'
# A pi entry timestamped after the event (real pi entries carry one) wins.
echo '{"type":"message","timestamp":"2999-01-01T00:00:00.000Z","message":{"role":"assistant","content":[{"type":"text","text":"pi visible text"}]}}' >>"$PS"
out="$(laptop_rw show "$TP" --json)"
eq "pi show: done event text is not older than the transcript" "$(jq -c '[.status,.source,.fresh]' <<<"$out")" '["done","transcript",true]'
eq "pi show: the transcript text after the last user prompt" "$(jq -r .message <<<"$out")" "pi visible text"
check "pi show: no thinking, tool arguments or earlier turns" bash -c '! grep -qE "PI SECRET|OLD PI" <<<"$1"' _ "$out"

# Authority unreachable from the laptop.
touch "$FAKE_SSH_DOWN"
laptop_rw show "$TS" --json >/dev/null 2>&1
eq "show with the authority down and no local text: exit 6" "$?" "6"
out="$(laptop_rw show "$T1" --json)"
eq "show with the authority down, controller is this host: transcript text" "$(jq -c '[.message,.source,.fresh,.status]' <<<"$out")" '["laptop local text","transcript",true,null]'
rm -f "$FAKE_SSH_DOWN"
auth_rw show "$(new_uuid)" >/dev/null 2>&1
eq "show of an unknown thread exits 44" "$?" "44"
laptop_rw show "$(new_uuid)" >/dev/null 2>&1
eq "...also through ssh" "$?" "44"
laptop_rw show >/dev/null 2>&1
eq "show without an id exits 64" "$?" "64"
laptop_rw show --local "$T1" >/dev/null 2>&1
eq "show --local on a non-authority host is refused" "$?" "1"

# --- state permissions (I2) -----------------------------------------------------------
bad_modes="$(find "$A_STATE" "$L_STATE" \( -type f ! -perm 600 \) -o \( -type d ! -perm 700 \) -o \( -type p ! -perm 600 \) 2>/dev/null | wc -l | tr -d ' ')"
eq "laptop and authority state: files 0600, dirs 0700" "$bad_modes" "0"
check "v2 touched nothing under tmux-remote-workspaces state" test ! -e "$TMUX_REMOTE_WORKSPACES_STATE_DIR"

finish
