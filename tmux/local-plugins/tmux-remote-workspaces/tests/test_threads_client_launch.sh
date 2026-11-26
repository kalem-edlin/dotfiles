#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
# Thread mirroring P2 (W7, proof P2-P14): the plugin launcher starts the
# laptop client only in shadow mode, only off the authority, and a reload
# never starts a second one. Stub tmux and fake ssh only.

set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
rw_test_sandbox
# shellcheck source=threads_lib.sh
source "$RW_TEST_DIR/threads_lib.sh"
# shellcheck source=threads_p2_lib.sh
source "$RW_TEST_DIR/threads_p2_lib.sh"
threads_install_wrapper

LAUNCH="$RW_PLUGIN/scripts/threads-launch.sh"
TMUX_PLUGIN="$RW_PLUGIN/tmux-remote-workspaces.tmux"

# A stand-in for the tmux server: the client lives as long as this pid does,
# and its number makes the client's command line unique to this run.
sleep 600 &
SERVER_PID=$!
disown "$SERVER_PID"
export FAKE_TMUX_SERVER="$SERVER_PID:1700000000"
cleanup() {
  local p
  p="$(cat "$L_STATE/client/pid" 2>/dev/null)"
  [ -z "$p" ] || kill "$p" 2>/dev/null
  p="$(cat "$L_STATE/mirror-loop/pid" 2>/dev/null)"
  [ -z "$p" ] || kill "$p" 2>/dev/null
  kill "$SERVER_PID" 2>/dev/null
}
trap 'cleanup; rm -rf "$SANDBOX" 2>/dev/null || { sleep 1; rm -rf "$SANDBOX"; }' EXIT

# clients -- how many client processes belong to this run's fake server.
clients() {
  local n=0 line
  while IFS= read -r line; do
    case "$line" in *"rwthreads.py client --tmux-server-pid $SERVER_PID"*) n=$((n + 1)) ;; esac
  done < <(/bin/ps axww -o command= 2>/dev/null)
  printf '%s\n' "$n"
}
clients_is() { [ "$(clients)" = "$1" ]; }
ssh_calls() { wc -l <"$FAKE_SSH_LOG" | tr -d ' '; }
tmux_calls() { wc -l <"$FAKE_TMUX_LOG" 2>/dev/null | tr -d ' '; }
stop_client() {
  local p
  wait_for 5 test -s "$L_STATE/client/pid"
  p="$(cat "$L_STATE/client/pid" 2>/dev/null)"
  [ -z "$p" ] || kill "$p" 2>/dev/null
  wait_for 5 clients_is 0
  # the mirror loop (W6) the launcher also starts would otherwise keep making
  # ssh calls into the sections that count them
  p="$(cat "$L_STATE/mirror-loop/pid" 2>/dev/null)"
  [ -z "$p" ] || kill "$p" 2>/dev/null
}

# --- off and control: nothing at all -----------------------------------------------
for body in '"mode": "off", "authority": "fakeworker"' '"mode": "control", "authority": "fakeworker"' ''; do
  label="${body:-no thread_mirroring block}"
  threads_config "$body"
  : >"$FAKE_SSH_LOG"
  : >"$FAKE_TMUX_LOG"
  bash "$LAUNCH"
  eq "launcher ($label): exits 0" "$?" "0"
  sleep 0.3
  eq "launcher ($label): no client process" "$(clients)" "0"
  eq "launcher ($label): no ssh call" "$(ssh_calls)" "0"
  eq "launcher ($label): no tmux call" "$(tmux_calls)" "0"
  check "launcher ($label): no v2 state created" test ! -e "$L_STATE"
done

# The plugin entry runs the launcher: same result with the stub tmux.
threads_config '"mode": "off", "authority": "fakeworker"'
: >"$FAKE_SSH_LOG"
bash "$TMUX_PLUGIN"
sleep 0.3
eq "plugin load (off): no client process" "$(clients)" "0"
eq "plugin load (off): no ssh call" "$(ssh_calls)" "0"
check "plugin load (off): no v2 state created" test ! -e "$L_STATE"

# A feed.json left from an earlier shadow period is removed outside shadow
# (rollback), and only that file: the rest of the v2 state stays as it was.
for mode in off control; do
  threads_config "\"mode\": \"$mode\", \"authority\": \"fakeworker\""
  mkdir -p "$L_STATE/client" && chmod 700 "$L_STATE" "$L_STATE/client"
  echo '{"schema":"thread-mirror-v2/feed"}' >"$L_STATE/feed.json"
  echo 3 >"$L_STATE/client/revision"
  : >"$FAKE_SSH_LOG"
  bash "$LAUNCH"
  check "launcher ($mode): a stale feed.json is removed" test ! -e "$L_STATE/feed.json"
  check "launcher ($mode): other v2 state is left alone" test -f "$L_STATE/client/revision"
  eq "launcher ($mode): still no client process" "$(clients)" "0"
  eq "launcher ($mode): still no ssh call" "$(ssh_calls)" "0"
done
rm -rf "$L_STATE"

# --- shadow, not the authority: exactly one client ------------------------------------
threads_shadow '"client_heartbeat_seconds": 0.5'
: >"$FAKE_SSH_LOG"
bash "$LAUNCH"
eq "launcher (shadow): exits 0" "$?" "0"
check "launcher (shadow): one client starts" wait_for 5 clients_is 1
check "launcher (shadow): pid file written" wait_for 5 test -s "$L_STATE/client/pid"
CPID="$(cat "$L_STATE/client/pid")"
check "launcher (shadow): the pid file names the client process" kill -0 "$CPID"
check "launcher (shadow): the client reached the authority (control stream)" \
  wait_for 5 grep -q 'watch --control --host laptop' "$FAKE_SSH_LOG"
eq "launcher (shadow): client records its tmux server" "$(cat "$L_STATE/client/tmux-server-pid")" "$SERVER_PID"

bash "$LAUNCH"
bash "$LAUNCH"
bash "$TMUX_PLUGIN"
sleep 1
eq "reload x3: still exactly one client" "$(clients)" "1"
eq "reload x3: the original client is the one running" "$(cat "$L_STATE/client/pid")" "$CPID"
check "reload x3: that client is alive" kill -0 "$CPID"

# --- a client that died is replaced by the next load -------------------------------------
stop_client
eq "client stopped" "$(clients)" "0"
bash "$LAUNCH"
check "after the client died, the next load starts one" wait_for 5 clients_is 1
stop_client

# --- the plugin entry itself (stub tmux) starts one, and a reload keeps one ---------------
bash "$TMUX_PLUGIN"
check "plugin load (shadow): starts one client" wait_for 5 clients_is 1
bash "$TMUX_PLUGIN"
sleep 1
eq "plugin reload (shadow): still one client" "$(clients)" "1"
stop_client

# --- the authority host runs no client -----------------------------------------------------
: >"$FAKE_SSH_LOG"
RW_THREADS_HOST=fakeworker bash "$LAUNCH"
eq "launcher (shadow, authority): exits 0" "$?" "0"
sleep 0.5
eq "launcher (shadow, authority): no client process" "$(clients)" "0"
eq "launcher (shadow, authority): no ssh call" "$(ssh_calls)" "0"

# --- an unreadable config or unknown tmux pid starts nothing -------------------------------
echo '{ not json' >"$SANDBOX/config.json"
bash "$LAUNCH"
sleep 0.3
eq "launcher (broken config): no client" "$(clients)" "0"
threads_shadow
FAKE_TMUX_SERVER="x:1" bash "$LAUNCH"
sleep 0.3
eq "launcher (no tmux pid): no client" "$(clients)" "0"

finish
