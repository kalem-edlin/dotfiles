#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
# Agent ordering and all-or-nothing rollback for handoff and hand-back
# (items 2, 3, 14 of the fe61a15 review), against the pane-aware tmux stub
# and a fake claude adapter (RW_ADAPTERS_DIR). No tmux server, no ssh.
#
#   2  the agent is stopped BEFORE the snapshot, so its last write travels
#      (both directions); a working agent is refused
#   14 a remote resume that fails rolls the whole handoff back: remote
#      sessions killed, local agent resumed, root stays local
#   3  a local resume that fails rolls the hand-back back: panes back on
#      their attach loops, remote agent resumed, root stays remote, nothing
#      pending, no endpoint closed

set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
rw_test_sandbox
# shellcheck source=../scripts/common.sh
source "$RW_PLUGIN/scripts/common.sh"

export FAKE_EVENTS="$SANDBOX/events"
export FAKE_TMUX_PANES="$SANDBOX/panes.tsv"
export RW_ADAPTERS_DIR="$SANDBOX/adapters"
mkdir -p "$RW_ADAPTERS_DIR"
cat >"$RW_ADAPTERS_DIR/claude" <<'ADAPTER'
#!/usr/bin/env bash
# Fake claude adapter: one agent, in $FAKE_AGENT_PANE.
cmd="$1"; shift
printf 'adapter %s %s\n' "$cmd" "$*" >>"${FAKE_EVENTS:-/dev/null}"
arg() { local want="$1"; shift; while [ $# -gt 0 ]; do [ "$1" = "$want" ] && { printf '%s' "$2"; return; }; shift; done; }
case "$cmd" in
  detect)
    [ "$(arg --pane "$@")" = "${FAKE_AGENT_PANE:-}" ] || exit 1
    jq -nc --arg p "$FAKE_AGENT_PROJECT" '{provider: "claude", session_id: "sess-1", project_path: $p, mode_flags: ""}'
    ;;
  versions) echo '{"local":"1","worker":"1","policy":"identical"}' ;;
  export)
    out="$(arg --out "$@")"; mkdir -p "$out"
    echo '{"session":1}' >"$out/session.jsonl"
    jq -nc --arg s "$(arg --session-id "$@")" '{provider: "claude", session_id: $s}' >"$out/manifest.json"
    ;;
  install) : ;;
  resume-cmd) printf 'cd %q && claudef --resume %s\n' "$(arg --dest-path "$@")" "$(arg --session-id "$@")" ;;
esac
ADAPTER
chmod +x "$RW_ADAPTERS_DIR/claude"

rw() { "$RW_PLUGIN/scripts/rw" "$@"; }
root="$HOME/Developer/agentproj"
make_plain "$root"
mkdir -p "$root/app"
export FAKE_AGENT_PANE=%1 FAKE_AGENT_PROJECT="$root/app"
wroot="$FAKE_WORKER_HOME/Developer/agentproj"
id="$(rw_root_id Developer/agentproj)"
panes() {
  printf 'pane_id=%%1\tpane_current_path=%s\tsession_name=s1\twindow_index=0\tpane_index=0\tpane_current_command=zsh\tpane_pid=999998\t@agent_state=%s\t@workspace-last-command=claudef\n' "$root/app" "${1:-idle}"
  printf 'pane_id=%%2\tpane_current_path=%s\tsession_name=s1\twindow_index=0\tpane_index=1\tpane_current_command=zsh\tpane_pid=999997\n' "$root"
}
order() { # <first-pattern> <second-pattern>: line of first < line of second
  local a b
  a="$(grep -n -m1 -- "$1" "$FAKE_EVENTS" | cut -d: -f1)"
  b="$(grep -n -m1 -- "$2" "$FAKE_EVENTS" | cut -d: -f1)"
  [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ]
}
opt() { tr '\t' '\n' <"$FAKE_TMUX_PANES" | awk -v p="pane_id=$1" '/^pane_id=/ { cur = $0 } cur == p' | sed -n "s/^$2=//p" | head -n1; }

# --- 2: a working agent is refused --------------------------------------------
panes working >"$FAKE_TMUX_PANES"
rw handoff --worker fakeworker --root "$root" >/dev/null 2>"$SANDBOX/err"
eq "2: handoff with a working agent: exit 1" "$?" "1"
check "2: says it is working" grep -q "is working" "$SANDBOX/err"
check "2: nothing was synced" test ! -e "$wroot"

# --- 14: remote resume fails -> everything rolls back -----------------------------
panes idle >"$FAKE_TMUX_PANES"
: >"$FAKE_EVENTS"
export FAKE_AGENT_LASTWRITE="$root/app/agent.log" FAKE_TMUX_REMOTE_CMD=zsh FAKE_LOCAL_RESUME_OK=1
rw handoff --worker fakeworker --root "$root" >/dev/null 2>"$SANDBOX/err"
eq "14: remote resume unverified: exit 1" "$?" "1"
check "14: says it rolled back" grep -q "Rolled back" "$SANDBOX/err"
check "14: the root stays local (no worker-owned record)" bash -c "! jq -e '.owner == \"worker\"' '$(rw_owned_record_file "$id")' >/dev/null 2>&1"
check "14: the remote sessions were killed" grep -q "^tmux kill-session -t =rw-" "$FAKE_EVENTS"
check "14: the local agent was resumed in its pane" grep -q "^tmux send-keys -t %1 cd .* && claudef --resume sess-1 Enter" "$FAKE_EVENTS"
eq "14: the pane carries no endpoint" "$(opt %1 @rw-endpoint)" ""
check "14: no pane was replaced" bash -c "! grep -q '^tmux respawn-pane' '$FAKE_EVENTS'"
eq "14: the worker mirror records the synced copy as focus-owned" \
  "$(jq -r .owner "$TMUX_REMOTE_WORKSPACES_WORKER_STATE_DIR/owned/$id/record.json")" "focus"

# --- 2: handoff stops the agent before the snapshot ---------------------------------
panes idle >"$FAKE_TMUX_PANES"
: >"$FAKE_EVENTS"
rm -f "$root/app/agent.log"
export FAKE_TMUX_REMOTE_CMD=claude
rw handoff --worker fakeworker --root "$root" >/dev/null 2>"$SANDBOX/err"
eq "2: handoff: exit 0" "$?" "0"
check "2: the local agent is stopped before the transfer" order "^tmux display-message -pt %1 -F #{pane_pid}" "rsync --server"
check "2: its transcript is exported after the transfer" order "rsync --server" "^adapter export"
eq "2: the agent's last write reached the worker copy" "$(cat "$wroot/app/agent.log" 2>/dev/null)" "last local write"
eq "2: root is worker-owned" "$(jq -r .owner "$(rw_owned_record_file "$id")")" "worker"
check "2: both panes were replaced by attach loops" bash -c "[ \$(grep -c '^tmux respawn-pane' '$FAKE_EVENTS') -eq 2 ]"
check "2: endpoint stamped on the agent pane" test -n "$(opt %1 @rw-endpoint)"
eq "2: @workspace-last-command cleared" "$(opt %1 @workspace-last-command)" ""
ep="$(opt %1 @rw-endpoint)"
eq "2: the endpoint records a handed-off agent" "$(rw_read_endpoint "$ep" | jq -r .agent.state)" "handed-off"

# --- 3: local resume fails -> the hand-back rolls back ----------------------------------
# (The laptop copy is frozen now: the fake local agent no longer writes.)
unset FAKE_AGENT_LASTWRITE
: >"$FAKE_EVENTS"
export FAKE_LOCAL_RESUME_OK=0 FAKE_REMOTE_LASTWRITE="$wroot/app/agent.log"
rw handback --root "$root" >/dev/null 2>"$SANDBOX/err"
eq "3: local resume unverified: exit 1" "$?" "1"
check "3: says it rolled back" grep -q "Rolled back" "$SANDBOX/err"
eq "3: root stays worker-owned" "$(jq -r .owner "$(rw_owned_record_file "$id")")" "worker"
eq "3: nothing pending" "$(jq -r 'has("pending")' "$(rw_owned_record_file "$id")")" "false"
check "3: no endpoint was closed" bash -c "[ ! -d '$TMUX_REMOTE_WORKSPACES_STATE_DIR/tombstones' ] || [ -z \"\$(ls '$TMUX_REMOTE_WORKSPACES_STATE_DIR/tombstones')\" ]"
check "3: the agent pane is back on its attach loop" grep -q "^tmux respawn-pane -k -t %1 .*attach-loop.sh $ep" "$FAKE_EVENTS"
eq "3: and carries its endpoint again" "$(opt %1 @rw-endpoint)" "$ep"
check "3: the remote agent was resumed" grep -q "^tmux send-keys -t rw-.*-$ep cd .* && claudef --resume sess-1 Enter" "$FAKE_EVENTS"
check "3: the remote agent was stopped before the pull" order "list-panes -t =rw-.*-$ep -F #{pane_pid}" "rsync --server"

# --- 2: hand-back stops the remote agent before the pull ------------------------------------
: >"$FAKE_EVENTS"
export FAKE_LOCAL_RESUME_OK=1
rm -f "$wroot/app/agent.log"
rw handback --root "$root" >/dev/null 2>"$SANDBOX/err"
eq "2: hand-back: exit 0" "$?" "0"
eq "2: the remote agent's last write reached the laptop copy" "$(head -n1 "$root/app/agent.log" 2>/dev/null)" "last remote write"
check "2: the local agent resumed in the same pane" grep -q "^tmux send-keys -t %1 cd .* && claudef --resume sess-1 Enter" "$FAKE_EVENTS"
check "2: record deleted" test ! -e "$(rw_owned_record_file "$id")"
check "2: endpoint closed after every pane was back" order "^tmux send-keys -t %1 cd" "kill-session -t '=rw-.*-$ep'"

# --- C: an agent started on the worker after the handoff comes back too ------------------
unset FAKE_REMOTE_LASTWRITE
root2="$HOME/Developer/agentproj2"
make_plain "$root2"
wroot2="$FAKE_WORKER_HOME/Developer/agentproj2"
id2="$(rw_root_id Developer/agentproj2)"
printf 'pane_id=%%3\tpane_current_path=%s\tsession_name=s2\twindow_index=0\tpane_index=0\tpane_current_command=zsh\tpane_pid=999996\n' "$root2" >"$FAKE_TMUX_PANES"
export FAKE_AGENT_PANE=%99 # no local agent at handoff time
rw handoff --worker fakeworker --root "$root2" >/dev/null 2>"$SANDBOX/err"
eq "C: handoff of a shell-only root: exit 0" "$?" "0"
check "C: the shell pane went remote" test -n "$(opt %3 @rw-endpoint)"
# Now a claude agent runs in that remote pane (pane %90 under pid 999999),
# exec'd by claudef as its patched build, with a SessionStart record on the
# worker's server-scoped state.
export FAKE_PS_EXTRA="$SANDBOX/ps-extra"
echo "999990 999999 /Users/someone/.cache/claudef/bin/2.1.327 --dangerously-skip-permissions --resume live-1" >"$FAKE_PS_EXTRA"
: >"$FAKE_EVENTS"
rw handback --root "$root2" >/dev/null 2>"$SANDBOX/err"
eq "C: an unidentifiable remote agent refuses the hand-back: exit 1" "$?" "1"
check "C: says it cannot identify it" grep -q "cannot be identified" "$SANDBOX/err"
eq "C: still remote" "$(jq -r .owner "$(rw_owned_record_file "$id2")")" "worker"
check "C: nothing was stopped" bash -c "! grep -q 'kill -TERM' '$FAKE_SSH_LOG'"
state_dir="$XDG_STATE_HOME/tmux-workspace-resurrect/agents/server-4242-1700000000"
mkdir -p "$state_dir"
jq -nc --arg cwd "$wroot2" '{tool: "claude", session_id: "live-1", cwd: $cwd}' >"$state_dir/pane-90.json"

# --- 1: a remote agent mid-turn is never stopped ---------------------------------
export FAKE_REMOTE_AGENT_STATE=working
: >"$FAKE_SSH_LOG"
rw handback --root "$root2" >/dev/null 2>"$SANDBOX/err"
eq "1: hand-back while the remote agent is working: exit 1" "$?" "1"
check "1: says it is working" grep -q "is working (mid-turn)" "$SANDBOX/err"
check "1: nothing was stopped" bash -c "! grep -q 'kill -TERM' '$FAKE_SSH_LOG'"
eq "1: still remote" "$(jq -r .owner "$(rw_owned_record_file "$id2")")" "worker"
start=$(date +%s)
rw handback --root "$root2" --wait-idle 3 >/dev/null 2>"$SANDBOX/err"
rc=$?
eq "1: --wait-idle that runs out: exit 1" "$rc" "1"
check "1: --wait-idle waited" bash -c "[ \$(( \$(date +%s) - $start )) -ge 3 ]"
check "1: and said what it waited for" grep -q "waiting up to 3s" "$SANDBOX/err"
export FAKE_REMOTE_AGENT_STATE=idle

# --- 2: returned panes start with the root already local -----------------------------
rec2="$(rw_owned_record_file "$id2")"
export FAKE_ON_RESPAWN="jq -r .owner '$rec2' >>'$SANDBOX/owner-at-respawn' 2>/dev/null || echo gone >>'$SANDBOX/owner-at-respawn'"
: >"$FAKE_EVENTS"
rw handback --root "$root2" >/dev/null 2>"$SANDBOX/err"
eq "C: hand-back with a live remote agent: exit 0" "$?" "0"
eq "2: the record already says owner=focus when the local shell starts" "$(cat "$SANDBOX/owner-at-respawn")" "focus"
unset FAKE_ON_RESPAWN
check "C: the live session is exported from the worker" grep -q "^adapter export --session-id live-1 --project-path $wroot2 .*--worker fakeworker" "$FAKE_EVENTS"
check "C: and resumed here" grep -q "^tmux send-keys -t %3 cd .* && claudef --resume live-1 Enter" "$FAKE_EVENTS"
check "C: the remote agent was stopped first" order "kill -TERM 999990" "rsync --server"
check "C: root is local again" test ! -e "$(rw_owned_record_file "$id2")"
unset FAKE_PS_EXTRA

# --- thread mirroring: the handoff kick (shadow only, detached, never waited for) -----------
# A fake rwthreads (RW_THREADS_BIN) records its calls. The kick comes right after the
# local agents stopped (it is started detached, so how far the sync got is not asserted), and only when the mode is shadow (the
# `rw threads mode` override wins over config.json); `off` runs nothing extra.
cat >"$SANDBOX/fake-threads" <<EOF2
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$SANDBOX/threads-calls.log"
printf 'threads %s\n' "\$*" >>"$FAKE_EVENTS"
sleep 1 # a slow kick must not hold the handoff up
EOF2
chmod +x "$SANDBOX/fake-threads"
export RW_THREADS_BIN="$SANDBOX/fake-threads"
cp "$SANDBOX/config.json" "$SANDBOX/config.off.json"
kick_case() { # <label> <mode in config.json or -> <override word or -> <expected number of kicks>
  local label="$1" cfgmode="$2" override="$3" want="$4" k
  k=$((${k_n:-0} + 1))
  k_n=$k
  root="$HOME/Developer/kickproj$k"
  make_plain "$root"
  mkdir -p "$root/app"
  export FAKE_AGENT_PANE=%1 FAKE_AGENT_PROJECT="$root/app" FAKE_TMUX_REMOTE_CMD=claude FAKE_LOCAL_RESUME_OK=1
  panes idle >"$FAKE_TMUX_PANES"
  cp "$SANDBOX/config.off.json" "$SANDBOX/config.json"
  [ "$cfgmode" = - ] || jq --arg m "$cfgmode" '. + {thread_mirroring: {mode: $m, authority: "fakeworker"}}' "$SANDBOX/config.off.json" >"$SANDBOX/config.json"
  rm -rf "$XDG_STATE_HOME/thread-mirror-v2"
  rm -rf "$(rw_endpoints_dir)" # the fake adapter's session is "already running remotely" after an earlier case
  if [ "$override" != - ]; then
    mkdir -p "$XDG_STATE_HOME/thread-mirror-v2"
    printf '%s\n' "$override" >"$XDG_STATE_HOME/thread-mirror-v2/mode"
  fi
  : >"$FAKE_EVENTS"
  : >"$SANDBOX/threads-calls.log"
  local t0 t1
  t0="$(date +%s)"
  rw handoff --worker fakeworker --root "$root" >/dev/null 2>"$SANDBOX/err"
  rc=$?
  eq "kick ($label): the handoff itself still succeeds" "$rc" "0"
  [ "$rc" = 0 ] || sed 's/^/     /' "$SANDBOX/err"
  t1="$(date +%s)"
  check "kick ($label): a 1 s kick did not hold the handoff up for long" bash -c "[ $((t1 - t0)) -lt 30 ]"
  if [ "$want" = 1 ]; then
    check "kick ($label): mirror-kick --reason handoff was started" wait_for 5 grep -qx 'mirror-kick --reason handoff' "$SANDBOX/threads-calls.log"
    eq "kick ($label): exactly once" "$(grep -c . "$SANDBOX/threads-calls.log")" "1"
    check "kick ($label): after the local agent stopped, before the transfer" order "^tmux display-message -pt %1 -F #{pane_pid}" "^threads mirror-kick"
  else
    sleep 1.5
    eq "kick ($label): nothing was started" "$(grep -c . "$SANDBOX/threads-calls.log")" "0"
  fi
  eq "kick ($label): the root is worker-owned" "$(jq -r .owner "$(rw_owned_record_file "$(rw_root_id "Developer/kickproj$k")")")" "worker"
  check "kick ($label): no thread-mirror state was created by the handoff itself" bash -c "[ \"$override\" != - ] || [ ! -e '$XDG_STATE_HOME/thread-mirror-v2' ]"
}
kick_case "mode off" - - 0
kick_case "no thread_mirroring block, override file says shadow" - shadow 1
kick_case "config shadow" shadow - 1
kick_case "config shadow, override off" shadow off 0
kick_case "config control" control - 0
cp "$SANDBOX/config.off.json" "$SANDBOX/config.json"
unset RW_THREADS_BIN

finish
