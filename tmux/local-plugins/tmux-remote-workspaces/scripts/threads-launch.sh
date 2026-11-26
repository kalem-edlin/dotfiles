#!/usr/bin/env bash
# Starts the thread-mirroring (v2) background processes for this tmux server.
# Called by tmux-remote-workspaces.tmux on every plugin load, so it must be
# idempotent: `rwthreads.py client` and `rwthreads.py mirror-loop` hold a
# flock and a second instance exits at once, which is what makes a config
# reload safe.
#
# Nothing starts unless thread_mirroring.mode is exactly "shadow" (docs:
# remote-thread-mirroring-p2-plan.md, "Shadow isolation"). In `off` and
# `control` this script runs jq and nothing else (no python, no ssh), and
# removes a stale feed.json (remove_stale_feed).
#
# Config: $TMUX_REMOTE_WORKSPACES_CONFIG, else the plugin's config.json.

set -uo pipefail

PLUGIN_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RWTHREADS="$PLUGIN_DIR/libexec/threads/rwthreads.py"
CONFIG_FILE="${TMUX_REMOTE_WORKSPACES_CONFIG:-$PLUGIN_DIR/config.json}"

threads_mode() {
  jq -r 'if (.thread_mirroring | type) == "object" then (.thread_mirroring.mode // "off") else "off" end' \
    "$CONFIG_FILE" 2>/dev/null || printf 'off'
}

# This host is the authority? Decided by rwthreads itself (I3), asked only
# after the mode check passed.
threads_is_authority() {
  [ "$("$RWTHREADS" whoami --json 2>/dev/null | jq -r '.is_authority' 2>/dev/null)" = "true" ]
}

# Detached from tmux's run-shell: no stdio, no controlling terminal hangup.
threads_detached() {
  (nohup "$@" </dev/null >/dev/null 2>&1 &)
}

# This tmux server's pid, or nothing when tmux cannot say.
threads_tmux_pid() {
  local tmux_pid
  tmux_pid="$(tmux display-message -p '#{pid}' 2>/dev/null || true)"
  case "$tmux_pid" in '' | *[!0-9]*) return 0 ;; esac
  printf '%s' "$tmux_pid"
}

# The laptop client (D13): one per tmux server. Non-authority hosts only.
start_threads_client() {
  local tmux_pid
  tmux_pid="$(threads_tmux_pid)"
  [ -n "$tmux_pid" ] || return 0
  threads_detached "$RWTHREADS" client --tmux-server-pid "$tmux_pid"
}

# The mirror loop (W6): one per host state namespace, on every host including
# the authority. It holds a flock, so a reload starts a process that exits 0.
start_mirror_loop() {
  local tmux_pid
  tmux_pid="$(threads_tmux_pid)"
  [ -n "$tmux_pid" ] || return 0
  threads_detached "$RWTHREADS" mirror-loop --tmux-server-pid "$tmux_pid"
}

# Outside shadow, a feed.json left from an earlier shadow period would keep
# the picker showing stale remote-thread rows, so it is removed. Nothing is
# created and no other v2 path is touched.
remove_stale_feed() {
  local feed="${THREAD_MIRROR_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/thread-mirror-v2}/feed.json"
  if [ -f "$feed" ] && [ ! -L "$feed" ]; then
    rm -f -- "$feed"
  fi
}

threads_launch_main() {
  if [ "$(threads_mode)" != "shadow" ]; then
    remove_stale_feed
    return 0
  fi
  local is_authority=0
  threads_is_authority && is_authority=1
  [ "$is_authority" = 1 ] || start_threads_client
  start_mirror_loop
  return 0
}

threads_launch_main
exit 0
