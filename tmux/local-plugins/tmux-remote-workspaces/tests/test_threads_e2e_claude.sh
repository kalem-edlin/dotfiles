#!/usr/bin/env bash
# End to end, P1: the real Claude publisher (tmux-agent-sessions/scripts/agent-state)
# with its shadow-mode tap, the real rwthreads.py runtime, and the authority
# journal on this host (authority-local, so no ssh). The tap starts
# process-spool detached, exactly as in a live hook. A fake tmux answers the
# publisher; the real tmux is never run.

# shellcheck source=tests/lib.sh
. "$(dirname "$0")/lib.sh"
rw_test_sandbox
unset AGENT_STATE_OFF AGENT_STATE_PANE THREAD_MIRROR_STATE_DIR RW_THREADS_REMOTE_RW

AGENT_STATE="$RW_PLUGIN/../tmux-agent-sessions/scripts/agent-state"

# The publisher's tmux: display-message answers "<pane> <server pid> 1"
# (validated pane and server); everything else is logged and ignored.
cat >"$SANDBOX/bin/tmux" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$FAKE_TMUX_LOG"
case "${1:-}" in
  display | display-message) printf '%s\n' "$E2E_DISPLAY" ;;
esac
exit 0
EOF
chmod +x "$SANDBOX/bin/tmux"

cat >"$SANDBOX/config.json" <<'EOF'
{
  "workers": [{"alias": "fakeworker", "platform": "darwin", "notes": "test double"}],
  "thread_mirroring": {"mode": "shadow", "authority": "laptop", "recent_days": 30,
                       "on_status": null, "on_status_timeout_seconds": 5},
  "ssh": {"connect_timeout_seconds": 3, "preflight_timeout_seconds": 3, "status_timeout_seconds": 2}
}
EOF
export RW_THREADS_HOST=laptop RW_THREADS_PLUGIN_DIR="$RW_PLUGIN"
export TMUX="$SANDBOX/fake-socket,$$,0" TMUX_PANE=%7
export E2E_DISPLAY="%7 $$ 1"

STATE="$XDG_STATE_HOME/thread-mirror-v2"
JOURNAL="$STATE/authority/journal.jsonl"
WT="$HOME/Developer/proj/wt"
mkdir -p "$WT/sub"
git init -q "$WT"
TRANSCRIPT="$HOME/transcript.jsonl"
: >"$TRANSCRIPT"
SID="0b5c3f9e-1111-4222-8333-944455556666"

hook() { # hook <event> <extra jq object>
  jq -nc --arg sid "$SID" --arg cwd "$WT/sub" --arg tp "$TRANSCRIPT" "{session_id: \$sid, cwd: \$cwd, transcript_path: \$tp} + $2" |
    bash "$AGENT_STATE" claude "$1"
}
lines() { [ -f "$JOURNAL" ] && wc -l <"$JOURNAL" | tr -d ' ' || echo 0; }
lines_are() { [ "$(lines)" = "$1" ]; }
spool_empty() { [ -z "$(ls "$STATE/spool" 2>/dev/null)" ]; }

# --- a turn: start, prompt, AskUserQuestion, answer, Stop -----------------------------
hook SessionStart '{source: "startup"}'
hook UserPromptSubmit '{prompt: "do the thing"}'
check "Working lands in the journal" wait_for 10 lines_are 1
printf '%s\n' '{"type":"assistant","isSidechain":false,"message":{"content":[{"type":"text","text":"Which option?"},{"type":"tool_use","name":"AskUserQuestion","input":{"q":"secret tool args"}}]}}' >>"$TRANSCRIPT"
hook PreToolUse '{tool_name: "AskUserQuestion", tool_input: {q: "secret tool args"}}'
check "Awaiting lands" wait_for 10 lines_are 2
hook PostToolUse '{tool_name: "AskUserQuestion"}'
check "Working again lands" wait_for 10 lines_are 3
hook PostToolUse '{tool_name: "Bash"}' # not a status signal
# Hidden pane (not visible): the tmux side writes Done via its if -F branch; the
# canonical Done never consults visibility.
hook Stop '{last_assistant_message: "All done.", background_tasks: []}'
check "Done lands" wait_for 10 lines_are 4
check "the spool drains" wait_for 10 spool_empty

eq "statuses in order" "$(jq -r .status "$JOURNAL" | paste -sd, -)" "working,awaiting,working,done"
eq "sequences in order" "$(jq -r .sequence "$JOURNAL" | paste -sd, -)" "1,2,3,4"
eq "Working has null messages" "$(jq -r 'select(.status=="working") | .message' "$JOURNAL" | sort -u)" "null"
eq "Awaiting carries the visible text, not tool arguments" "$(jq -r 'select(.status=="awaiting") | .message' "$JOURNAL")" "Which option?"
eq "Done carries the last assistant message" "$(jq -r 'select(.status=="done") | .message' "$JOURNAL")" "All done."
eq "root is the home-relative worktree" "$(jq -r .root "$JOURNAL" | sort -u)" "Developer/proj/wt"
eq "one thread" "$(jq -r .thread_id "$JOURNAL" | sort -u | wc -l | tr -d ' ')" "1"
eq "host and epoch" "$(jq -r '"\(.host) \(.control_epoch) \(.provider)"' "$JOURNAL" | sort -u)" "laptop 1 claude"

# The pane publisher is unchanged: Stop still writes the visible/hidden branch.
check "tmux side still chooses idle/finished by visibility" grep -q 'if -F -t %7 .*pane_active.*finished' "$FAKE_TMUX_LOG"

# --- a second turn ending in the marker, with a visible pane ----------------------------
hook UserPromptSubmit '{prompt: "next"}'
check "second Working lands" wait_for 10 lines_are 5
hook Stop "{last_assistant_message: \"Pick one.\\n\\nAwaiting your input.\", background_tasks: []}"
check "Awaiting by marker lands" wait_for 10 lines_are 6
eq "marker turn ends Awaiting" "$(tail -n1 "$JOURNAL" | jq -r .status)" "awaiting"

# --- watch and show over the same journal --------------------------------------------
TID="$(head -n1 "$JOURNAL" | jq -r .thread_id)"
eq "one-shot watch returns the current Awaiting at once" \
  "$("$RW_PLUGIN/scripts/rw" threads watch "$TID" --until awaiting,done | jq -r .sequence)" "6"
show="$("$RW_PLUGIN/scripts/rw" threads show "$TID" --json)"
eq "show names its source and freshness" "$(jq -r '"\(.status) \(.source) \(.fresh)"' <<<"$show")" "awaiting journal true"

# --- off: the same hooks leave nothing new --------------------------------------------
sed -i.bak 's/"mode": "shadow"/"mode": "off"/' "$SANDBOX/config.json"
before="$(find "$STATE" -type f | sort | xargs cat 2>/dev/null | cksum)"
hook UserPromptSubmit '{prompt: "off now"}'
hook Stop '{last_assistant_message: "x", background_tasks: []}'
sleep 1
eq "off: no v2 change" "$(find "$STATE" -type f | sort | xargs cat 2>/dev/null | cksum)" "$before"
eq "off: rw threads exits 7" "$("$RW_PLUGIN/scripts/rw" threads whoami >/dev/null 2>&1; echo $?)" "7"

finish
