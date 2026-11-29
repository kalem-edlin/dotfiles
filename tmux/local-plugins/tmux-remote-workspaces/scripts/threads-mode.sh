# shellcheck shell=bash
# Sourced helpers: the thread-mirroring mode as rwthreads.py's Env reads it
# (docs/tasks/remote-thread-mirroring.md, I1 and I32). The host-local
# override written by `rw threads mode` wins; else thread_mirroring.mode in
# config.json; anything missing or unknown is "off". Needs jq for the config
# read; creates nothing.
#
# Callers may set CONFIG_FILE; otherwise TMUX_REMOTE_WORKSPACES_CONFIG, else
# the plugin's config.json beside this script's directory.

threads_state_dir() {
  printf '%s' "${THREAD_MIRROR_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/thread-mirror-v2}"
}

threads_mode() {
  local override word='' cfg
  override="$(threads_state_dir)/mode"
  if [ -f "$override" ]; then
    IFS= read -r word <"$override" || :
    case "$word" in off | shadow | control) printf '%s' "$word"; return 0 ;; esac
  fi
  cfg="${CONFIG_FILE:-${TMUX_REMOTE_WORKSPACES_CONFIG:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/config.json}}"
  word="$(jq -r 'if (.thread_mirroring | type) == "object" then (.thread_mirroring.mode // "off") else "off" end' \
    "$cfg" 2>/dev/null)" || word=off
  case "$word" in shadow | control) printf '%s' "$word" ;; *) printf 'off' ;; esac
}
