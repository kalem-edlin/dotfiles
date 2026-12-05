#!/usr/bin/env bash
# Starts the thread-mirroring (v2) background processes for this tmux server.
# Called by tmux-remote-workspaces.tmux on every plugin load, so it must be
# idempotent: `rwthreads.py client` and `rwthreads.py mirror-loop` hold a
# flock and a second instance exits at once, which is what makes a config
# reload safe.
#
# In the peer topology (thread_mirroring.topology "peer") a peer starts the
# peer loop instead of the client and mirror loop; observers and clients start
# nothing here (observer-follow is a spot for the light-state unit).
#
# Nothing starts unless the mode is exactly "shadow" (docs:
# remote-thread-mirroring-p2-plan.md, "Shadow isolation"); the mode is the
# `rw threads mode` override when present, else thread_mirroring.mode
# (threads-mode.sh). In `off` and `control` this script runs jq and nothing
# else (no python, no ssh), and removes a stale feed.json (remove_stale_feed).
#
# Config: $TMUX_REMOTE_WORKSPACES_CONFIG, else the plugin's config.json.

set -uo pipefail

PLUGIN_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RWTHREADS="$PLUGIN_DIR/libexec/threads/rwthreads.py"
CONFIG_FILE="${TMUX_REMOTE_WORKSPACES_CONFIG:-$PLUGIN_DIR/config.json}"

# shellcheck source=threads-mode.sh
source "$PLUGIN_DIR/scripts/threads-mode.sh"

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

# Peer topology (B19, I43): the role of this host (peer, observer, client) as
# rwthreads itself decides it, or nothing in the authority topology.
threads_peer_role() {
  "$RWTHREADS" whoami --json 2>/dev/null | jq -r '.role // empty' 2>/dev/null
}

# The peer loop (B19): replication, heavy mirroring, checkpoints. One per
# host state namespace; it holds a flock, so a reload starts a process that
# exits 0. Peers only.
start_peer_loop() {
  local tmux_pid
  tmux_pid="$(threads_tmux_pid)"
  if [ -n "$tmux_pid" ]; then
    threads_detached "$RWTHREADS" peer-loop --tmux-server-pid "$tmux_pid"
  else
    threads_detached "$RWTHREADS" peer-loop
  fi
}

# The observer's feed follower (B18) belongs to the light-state unit (W3):
# start it here when that unit adds `observer-follow`, e.g.
#   threads_detached "$RWTHREADS" observer-follow
start_observer_follow() {
  return 0
}

# Outside shadow, a feed.json left from an earlier shadow period would keep
# the picker showing stale remote-thread rows, so it is removed. Nothing is
# created and no other v2 path is touched.
remove_stale_feed() {
  local feed
  feed="$(threads_state_dir)/feed.json"
  if [ -f "$feed" ] && [ ! -L "$feed" ]; then
    rm -f -- "$feed"
  fi
}

threads_launch_main() {
  if [ "$(threads_mode)" != "shadow" ]; then
    remove_stale_feed
    return 0
  fi
  local role
  role="$(threads_peer_role)"
  case "$role" in
    peer) start_peer_loop; return 0 ;;     # no authority client, no mirror loop
    observer) start_observer_follow; return 0 ;;
    client) return 0 ;;                    # a client stores nothing and runs nothing
  esac
  local is_authority=0
  threads_is_authority && is_authority=1
  [ "$is_authority" = 1 ] || start_threads_client
  start_mirror_loop
  return 0
}

threads_launch_main
exit 0
