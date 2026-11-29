#!/usr/bin/env bash
# Entry point for the tmux-remote-workspaces local plugin. Loaded manually
# from tmux.conf (not TPM-managed -- this package lives inside the dotfiles
# repo already), after host_indicator.sh and after tmux-workspace-resurrect,
# before TPM starts the themed plugins.

set -uo pipefail

PLUGIN_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="$PLUGIN_DIR/config.json"

if ! command -v jq >/dev/null 2>&1 || ! jq -e . "$CONFIG_FILE" >/dev/null 2>&1; then
  "$PLUGIN_DIR/../../scripts/dialog.sh" --title "Remote workspace error" -- \
    "config.json is invalid or jq is unavailable" || true
  exit 0
fi

# --- Stable session UUIDs --------------------------------------------------
# session-created hook: assign a UUID to every newly created session and
# register it in sessions.jsonl (authoritative; @session-uuid is cache only
# and does not survive a server restart).
tmux set-hook -g session-created \
  "run-shell \"bash '$PLUGIN_DIR/scripts/session-created-hook.sh' '#{session_id}' '#{session_name}'\""

# Backfill already-running sessions at plugin load (covers `prefix C-r`
# config reloads and the very first load against pre-existing sessions).
#
# NOTE: session_id/session_name/@session-uuid are fetched with one
# single-field `-F` call each rather than a TAB-joined `list-sessions -F`
# format, because tmux (observed: Homebrew 3.7b) sanitizes control
# characters -- including TAB -- to `_` in command output. That silently
# collapses a delimited multi-field record into one field and corrupts the
# split (see tmux-workspace-resurrect/scripts/save.sh for the incident this
# mirrors). A single #{...} format has nothing to delimit, so it's immune.
while IFS= read -r sid; do
  [ -n "$sid" ] || continue
  suuid="$(tmux show-option -t "$sid" -qv @session-uuid 2>/dev/null || true)"
  [ -n "$suuid" ] && continue
  # -p is load-bearing: without it the name goes to a client status line and
  # the substitution is empty (found in the W4 drill, 2026-11-18: backfill
  # never registered a pre-existing session).
  sname="$(tmux display-message -pt "$sid" -F '#{session_name}' 2>/dev/null || true)"
  bash "$PLUGIN_DIR/scripts/session-created-hook.sh" "$sid" "$sname"
done < <(tmux list-sessions -F '#{session_id}' 2>/dev/null || true)

# Repair display-only metadata on every load. A handoff can establish an
# endpoint before its local pane becomes an attach loop; that intent must not
# make a still-local process look remote in the status line.
bash "$PLUGIN_DIR/scripts/rw-refresh-indicators.sh"

# --- Per-pane remote-host status line --------------------------------------
# host_indicator.sh (tmux/scripts/host_indicator.sh) sets a single
# server-wide @catppuccin_host_text value at load time, before this plugin
# runs. Extend it minimally into a live format string: a focused remote pane
# shows its worker, local panes keep falling back to whatever
# host_indicator.sh already computed. @remote-host is a pane-scoped cache set
# exclusively by attach-loop.sh (and repaired above from the live process
# tree); format specifiers with no explicit target resolve against the
# client's active pane, which is exactly the "focused pane" semantics here.
existing_host_text="$(tmux show-option -gqv @catppuccin_host_text 2>/dev/null || true)"
case "$existing_host_text" in
  *'#{@remote-host}'*) : ;; # already wrapped (e.g. config reload) -- don't nest again
  *)
    tmux set-option -gq @catppuccin_host_text "#{?@remote-host,#{=/7/…:#{@remote-host}},${existing_host_text}}"
    ;;
esac

# Off-owner host chip (docs/tasks/remote-owned-directories.md, S6): the chip's
# colour turns Catppuccin red (#f38ba8) while the focused pane carries
# @rw-off-owner (set only by scripts/rw-refresh-indicators.sh), and keeps
# host_indicator.sh's colour otherwise. The pinned catppuccin-tmux
# (status/host.sh -> build_status_module) splices @catppuccin_host_color
# verbatim into the separator's fg and the icon cell's bg, both inside #[...]
# styles; tmux expands a #{?...} there per redraw against the client's active
# pane, so one conditional recolours both (checked on a throwaway server,
# tmux 3.7b). host_indicator.sh re-sets the plain colour on every config
# reload before this runs; the guard keeps a plugin-only reload from nesting.
# Without host_indicator.sh, the fallback is the theme's own default
# (catppuccin mocha magenta).
existing_host_color="$(tmux show-option -gqv @catppuccin_host_color 2>/dev/null || true)"
case "$existing_host_color" in
  *'@rw-off-owner'*) : ;; # already wrapped -- don't nest again
  *)
    tmux set-option -gq @catppuccin_host_color "#{?@rw-off-owner,#f38ba8,${existing_host_color:-#cba6f7}}"
    ;;
esac

# Same wrap for the directory chip: a focused remote-backed pane shows its
# LIVE remote cwd, local panes keep the existing local format. The live cwd
# arrives with no ssh round-trips: endpoint sessions are created with
# set-titles on + set-titles-string '#{pane_current_path}' (see
# rw_create_remote_session in scripts/common.sh), so the worker-side tmux
# pushes its pane_current_path through the ssh tty as an OSC 0 title and the
# local pane's #{pane_title} tracks it. The m:/* guard only trusts a title
# that looks like an absolute path (programs freely overwrite titles with
# arbitrary text); anything else falls back to the static workspace root
# (@rw-workspace, pane-scoped cache).
# Format nesting note: #{b:...} silently no-ops over a nested #{?...}
# conditional, so the conditional must be OUTERMOST with a plain
# #{=/17/…:#{b:var}} in each branch (that nesting is verified working).
existing_dir_text="$(tmux show-option -gqv @catppuccin_directory_text 2>/dev/null || true)"
rw_dir_fmt="#{?#{m:/*,#{pane_title}},#{=/17/…:#{b:pane_title}},#{=/17/…:#{b:@rw-workspace}}}"
case "$existing_dir_text" in
  *'#{?@remote-host,'*) : ;; # already wrapped -- don't nest again
  *'#{?@rw-workspace,'*)
    # One-time migration from the old intent-based condition.
    existing_dir_text="$(printf '%s' "$existing_dir_text" | sed 's/#{?@rw-workspace,/#{?@remote-host,/' )"
    tmux set-option -gq @catppuccin_directory_text "$existing_dir_text"
    ;;
  *)
    tmux set-option -gq @catppuccin_directory_text "#{?@remote-host,${rw_dir_fmt},${existing_dir_text}}"
    ;;
esac

# --- Post-restore reattach and reconciliation -------------------------------
# @resurrect-hook-post-restore-all is one "cmd; cmd; ..." string that
# tmux-resurrect evals after a restore; tmux-workspace-resurrect.tmux (loaded
# before this file, see the file-level comment) has already appended its
# sidecar replay (restore.sh) to it. The order is fixed here, whatever was
# there before and however often the config is reloaded:
#
#   1. scripts/rw-post-restore.sh  reattach every registered endpoint's
#                                  restored pane by endpoint id (D14, C6)
#   2. ...everything else, in its existing order; in practice
#      tmux-workspace-resurrect/scripts/restore.sh, the sidecar replay,
#      which skips every pane with an endpoint
#   3. scripts/rw-worker-post-restore.sh --hook
#                                  worker only (acts only where rw-* sessions
#                                  exist): drops the boot restore's bootstrap
#                                  session, re-applies the hidden endpoint
#                                  options, records the restore (C6). Covers a
#                                  Continuum restore-on-start fired by any
#                                  worker server start, not only the boot
#                                  restore wrapper.
#   4. libexec/reconcile           orphan disposal, last
#
# rw-post-restore.sh must precede the replay: the replay would otherwise
# paste a former remote pane's stale local command (the pre-handoff agent)
# into it before it is reattached.
resurrect_hook_without() {
  local list="$1" command="$2" rest="" entry
  while [ -n "$list" ]; do
    entry="${list%%; *}"
    if [ "$entry" = "$list" ]; then list=""; else list="${list#*; }"; fi
    [ "$entry" = "$command" ] && continue
    rest="${rest:+$rest; }$entry"
  done
  printf '%s' "$rest"
}

place_resurrect_hook() {
  local hook_name="$1" position="$2" command="$3"
  local option="@resurrect-hook-${hook_name}" rest
  rest="$(resurrect_hook_without "$(tmux show-option -gqv "$option")" "$command")"
  case "$position" in
    first) tmux set-option -gq "$option" "$command${rest:+; $rest}" ;;
    last) tmux set-option -gq "$option" "${rest:+$rest; }$command" ;;
  esac
}

place_resurrect_hook "post-restore-all" first "bash '$PLUGIN_DIR/scripts/rw-post-restore.sh'"
place_resurrect_hook "post-restore-all" last "bash '$PLUGIN_DIR/scripts/rw-worker-post-restore.sh' --hook"
place_resurrect_hook "post-restore-all" last "bash '$PLUGIN_DIR/libexec/reconcile'"

# --- Session renames -------------------------------------------------------
# Renamed worktree sessions must still reattach after a restore: keep
# sessions.jsonl and the endpoints' focus_session_name (and pane indices)
# current. Nothing else in the config sets this hook. Only the session id is
# passed (#{q:} escapes its '$' for the shell); the script reads the current
# name back from tmux, so a quote in a name cannot break the command and two
# quick renames cannot record the older name last.
tmux set-hook -g session-renamed \
  "run-shell -b \"bash '$PLUGIN_DIR/scripts/rw-session-renamed.sh' #{q:session_id}\""

# --- doctor -----------------------------------------------------------------
# `rw doctor` remains CLI-only; lifecycle bindings are wired from
# tmux.reset.conf directly.

# --- Copy-mode forwarding for remote-backed panes ---------------------------
# A remote-backed pane is an ssh-attached worker tmux client on the outer
# pane's alternate screen, so local copy-mode ([ / PPage) scrolls the outer
# pane's pre-attach scrollback (rw open output and older), not the worker
# pane's real history. Endpoint sessions run with `prefix None` (the inner
# tmux is a headless display layer), so a forwarded prefix sequence would
# just be typed into the remote program -- instead rw-copy-mode.sh enters
# copy-mode server-side over ssh (`tmux copy-mode -t <session>`). Once the
# inner pane is in copy-mode, every subsequent keystroke (vi motions,
# search, y, q) already flows through the ssh tty into that mode, so entry
# is the only round trip. Yank returns to the local clipboard via OSC 52
# passthrough (allow-passthrough on). Local panes (no live @remote-host) keep
# stock behavior. prefix ] deliberately NOT forwarded: local paste-buffer
# types the LOCAL buffer into the remote program, the useful direction.
tmux bind-key '[' if-shell -F '#{@remote-host}' \
  "run-shell \"bash '$PLUGIN_DIR/scripts/rw-copy-mode.sh' '#{pane_id}' || true\"" \
  'copy-mode'
tmux bind-key PPage if-shell -F '#{@remote-host}' \
  "run-shell \"bash '$PLUGIN_DIR/scripts/rw-copy-mode.sh' '#{pane_id}' --page-up || true\"" \
  'copy-mode -u'

# --- Clipboard image paste (prefix C-v) --------------------------------------
# Saves the laptop pasteboard image as ~/Pictures/rw-clips/<UTC ts>.png,
# pushes it to the worker when the pane is a remote workspace pane, and types
# the resulting path into the pane (docs/tasks/drop-to-remote-paste.md, D3).
# run-shell -b: tmux never waits on osascript or the copy.
tmux bind-key C-v run-shell -b "bash '$PLUGIN_DIR/scripts/rw-paste-image.sh' '#{pane_id}'"

# --- Thread mirroring (v2) background processes ------------------------------
# scripts/threads-launch.sh starts the laptop control-stream client (D13) only
# when thread_mirroring.mode is "shadow" and this host is not the authority.
# In "off" and "control" it runs jq and nothing else. Idempotent: the client
# holds a flock, so a config reload never starts a second one.
bash "$PLUGIN_DIR/scripts/threads-launch.sh" >/dev/null 2>&1 || true
