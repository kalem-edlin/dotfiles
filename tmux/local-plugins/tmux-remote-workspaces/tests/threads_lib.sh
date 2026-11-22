#!/usr/bin/env bash
# Shared fixtures for the thread-mirroring (v2) tests. Sourced after lib.sh
# and rw_test_sandbox. No tmux server, no real ssh, no network.
#
# Two "hosts" share the sandbox:
#   laptop     HOME=$HOME,             state $XDG_STATE_HOME/thread-mirror-v2
#   fakeworker HOME=$FAKE_WORKER_HOME, state $FAKE_WORKER_HOME/.local/state/...
# and is the configured authority. The fake ssh (lib.sh) runs the remote
# command inside $FAKE_WORKER_HOME and inherits the caller's environment, so
# RW_THREADS_REMOTE_RW points at a wrapper that resets the worker side.

# shellcheck disable=SC2034 # THREADS_PY and L_STATE are used by the sourcing tests
RW="$RW_PLUGIN/scripts/rw"
THREADS_PY="$RW_PLUGIN/libexec/threads/rwthreads.py"
export PYTHONDONTWRITEBYTECODE=1

L_STATE="$XDG_STATE_HOME/thread-mirror-v2" # laptop v2 state
A_STATE="$FAKE_WORKER_HOME/.local/state/thread-mirror-v2" # authority v2 state
A_DIR="$A_STATE/authority"
JOURNAL="$A_DIR/journal.jsonl"

# threads_config <mode-json-fragment> -- write the sandbox config. $1 is the
# body of the thread_mirroring object ("" means no block at all).
threads_config() {
  local body="${1-}" extra=""
  [ -z "$body" ] || extra=", \"thread_mirroring\": { $body }"
  cat >"$SANDBOX/config.json" <<EOF
{
  "workers": [{"alias": "fakeworker", "platform": "darwin", "notes": "test double"}],
  "ssh": {"connect_timeout_seconds": 3, "preflight_timeout_seconds": 3, "status_timeout_seconds": 2}$extra
}
EOF
}

# threads_shadow [extra-fields] -- shadow mode, authority fakeworker.
threads_shadow() {
  threads_config "\"mode\": \"shadow\", \"authority\": \"fakeworker\", \"recent_days\": 30, \"on_status\": null, \"on_status_timeout_seconds\": 2${1:+, $1}"
}

# The authority's rw: the real rw with the worker environment.
threads_install_wrapper() {
  cat >"$SANDBOX/rw-authority" <<EOF
#!/usr/bin/env bash
export HOME="$FAKE_WORKER_HOME"
unset XDG_STATE_HOME THREAD_MIRROR_STATE_DIR
export RW_THREADS_HOST=fakeworker
exec "$RW" "\$@"
EOF
  chmod +x "$SANDBOX/rw-authority"
  export RW_THREADS_REMOTE_RW="$SANDBOX/rw-authority"
  export RW_THREADS_HOST=laptop
}

# laptop_rw <args> / auth_rw <args>: `rw threads ...` on each host.
laptop_rw() { "$RW" threads "$@"; }
auth_rw() { "$SANDBOX/rw-authority" threads "$@"; }

# uuid
new_uuid() { /usr/bin/python3 -c 'import uuid; print(uuid.uuid4())'; }

# evt_json <kind> <host> <provider> <session> <status> [message] [extra-jq-object]
# One normalized ingest record. kind is status|bind.
evt_json() {
  local kind="$1" host="$2" provider="$3" sid="$4" status="${5:-}" msg="${6:-}" extra="${7:-}"
  [ -n "$extra" ] || extra='{}'
  jq -nc --arg kind "$kind" --arg host "$host" --arg provider "$provider" --arg sid "$sid" \
    --arg status "$status" --arg msg "$msg" --arg id "$(new_uuid)" --argjson extra "$extra" '
    {event_id: $id, kind: $kind, host: $host, provider: $provider, session_id: $sid,
     transcript_path: null, root: null, occurred_at: (now | todate)}
    + (if $kind == "status" then {status: $status, message: (if $msg == "" then null else $msg end)} else {} end)
    + $extra'
}

# ingest_auth <json>... -- ingest records on the authority; prints results.
ingest_auth() {
  local r
  for r in "$@"; do printf '%s\n' "$r"; done | auth_rw ingest
}

# journal_field <jq-filter> -- jq over every journal line.
journal_lines() { [ -f "$JOURNAL" ] && cat "$JOURNAL" || true; }
journal_count() { journal_lines | grep -c . || true; }
journal_statuses() { journal_lines | jq -r .status | paste -sd, -; }

# mode_of <path> -- octal permission bits.
mode_of() { stat -f '%Lp' "$1"; }

# --- raw spool records (what the taps write) ---------------------------------
# raw_file <state-dir> -- a fresh spool path.
raw_file() {
  (umask 077 && mkdir -p "$1/spool") # as the taps do: private directories
  printf '%s/spool/%s-%d-%s.raw' "$1" "$(/usr/bin/python3 -c 'import time; print(int(time.time()*1000))')" "$$" "$RANDOM$RANDOM"
}

# raw_claude <state-dir> <HookEvent> <session> <cwd> [hook-json-extra | @file]
raw_claude() {
  local dir="$1" ev="$2" sid="$3" cwd="$4" extra="${5:-}" f
  [ -n "$extra" ] || extra='{}'
  f="$(raw_file "$dir")"
  if [ "${extra#@}" != "$extra" ]; then
    jq -nc --arg ev "$ev" --arg sid "$sid" --arg cwd "$cwd" --slurpfile extra "${extra#@}" '
      {kind: "claude-hook", event: $ev, at: (now | tostring),
       hook: ({session_id: $sid, cwd: $cwd, transcript_path: null, hook_event_name: $ev} + $extra[0])}' >"$f"
    return
  fi
  jq -nc --arg ev "$ev" --arg sid "$sid" --arg cwd "$cwd" --argjson extra "$extra" '
    {kind: "claude-hook", event: $ev, at: (now | tostring),
     hook: ({session_id: $sid, cwd: $cwd, transcript_path: null, hook_event_name: $ev} + $extra)}' >"$f"
}

# raw_pi <state-dir> <session> <status> <cwd> [message | @file] [session-file]
raw_pi() {
  local dir="$1" sid="$2" status="$3" cwd="$4" msg="${5:-}" sfile="${6:-}" f
  f="$(raw_file "$dir")"
  if [ "${msg#@}" != "$msg" ]; then
    jq -nc --arg sid "$sid" --arg st "$status" --arg cwd "$cwd" --rawfile msg "${msg#@}" --arg sf "$sfile" '
      {kind: "pi-status", at: ((now * 1000) | floor | tostring), session_id: $sid,
       session_file: (if $sf == "" then null else $sf end), cwd: $cwd, status: $st, message: $msg}' >"$f"
    return
  fi
  jq -nc --arg sid "$sid" --arg st "$status" --arg cwd "$cwd" --arg msg "$msg" --arg sf "$sfile" '
    {kind: "pi-status", at: ((now * 1000) | floor | tostring), session_id: $sid,
     session_file: (if $sf == "" then null else $sf end), cwd: $cwd, status: $st,
     message: (if $msg == "" then null else $msg end)}' >"$f"
}

# Distinct mtimes keep hook order across files written within one tick.
tick() { sleep 0.02; }
