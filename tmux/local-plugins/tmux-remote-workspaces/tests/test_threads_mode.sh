#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
# `rw threads mode` (docs/tasks/remote-thread-mirroring.md, I32): shows the
# mode and its source, sets a host-local override without touching
# config.json, removes the override when the config already names the mode,
# stops this host's v2 processes on off, refuses control, and agrees with
# scripts/threads-mode.sh. Sandbox only: no tmux server, no ssh.

set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
rw_test_sandbox
# shellcheck source=threads_lib.sh
source "$RW_TEST_DIR/threads_lib.sh"
threads_install_wrapper

OVR="$L_STATE/mode"
LAUNCH_LOG="$SANDBOX/launch.log"
printf '#!/usr/bin/env bash\nsource "%s/scripts/threads-mode.sh"\nprintf "%%s\\n" "$(threads_mode)" >>"%s"\n' \
  "$RW_PLUGIN" "$LAUNCH_LOG" >"$SANDBOX/fake-launch.sh"
export RW_THREADS_LAUNCH_SCRIPT="$SANDBOX/fake-launch.sh"
helper_mode() { bash -c 'source "$1/scripts/threads-mode.sh"; threads_mode' _ "$RW_PLUGIN"; }
cfg_sum() { cksum <"$SANDBOX/config.json"; }
gone() { ! kill -0 "$1" 2>/dev/null; }
PIDS=""
trap 'for p in $PIDS; do kill "$p" 2>/dev/null; done; rm -rf "$SANDBOX" 2>/dev/null || { sleep 1; rm -rf "$SANDBOX"; }' EXIT

# --- config off, no override -------------------------------------------------
threads_config '"mode": "off", "authority": "fakeworker"'
out="$(laptop_rw mode)"
eq "show: off from config" "$out" "$(printf 'mode: off\nsource: config\nconfig.json: off')"
eq "show --json" "$(laptop_rw mode --json | jq -c '{mode,source,config_mode}')" '{"mode":"off","source":"config","config_mode":"off"}'
check "show in off creates no v2 state" test ! -e "$L_STATE"
laptop_rw whoami >/dev/null 2>&1
eq "other commands still exit 7 in off" "$?" "7"

# --- set shadow: override written, config untouched, launcher run ------------
before="$(cfg_sum)"
laptop_rw mode shadow >"$SANDBOX/out" 2>&1
eq "mode shadow exits 0" "$?" "0"
eq "override holds shadow" "$(cat "$OVR")" "shadow"
eq "override file 0600" "$(mode_of "$OVR")" "600"
eq "state dir 0700" "$(mode_of "$L_STATE")" "700"
eq "config.json unchanged" "$(cfg_sum)" "$before"
eq "launcher ran and saw shadow" "$(tail -n1 "$LAUNCH_LOG")" "shadow"
check "output names the override" grep -qF "source: override ($OVR)" "$SANDBOX/out"
eq "whoami now works" "$(laptop_rw whoami --json | jq -r .mode)" "shadow"
eq "helper agrees (shadow)" "$(helper_mode)" "shadow"

# --- off: override removed (config says off), processes stopped ---------------
mkdir -p "$L_STATE/client" "$L_STATE/mirror-loop"
# A process whose command line names rwthreads.py, and one that does not
# (a pid file left pointing at a recycled pid).
perl -e '$0 = "python3 rwthreads.py client"; sleep 600' &
fake_client=$!
sleep 600 &
stranger=$!
PIDS="$fake_client $stranger"
printf '%s\n' "$fake_client" >"$L_STATE/client/pid"
printf '%s\n' "$stranger" >"$L_STATE/mirror-loop/pid"
printf '{}' >"$L_STATE/feed.json"
unset RW_THREADS_LAUNCH_SCRIPT # the real launcher: outside shadow it only removes feed.json
laptop_rw mode off >/dev/null 2>&1
eq "mode off exits 0" "$?" "0"
check "override removed when config already says off" test ! -e "$OVR"
wait_for 5 gone "$fake_client"
check "the rwthreads client was signalled" gone "$fake_client"
check "a pid file naming another program is left alone" kill -0 "$stranger"
check "feed.json removed" test ! -e "$L_STATE/feed.json"
check "real launcher made no tmux call outside shadow" bash -c '! grep -q . "$1" 2>/dev/null' _ "$FAKE_TMUX_LOG"
laptop_rw whoami >/dev/null 2>&1
eq "back to exit 7" "$?" "7"
eq "helper agrees (off)" "$(helper_mode)" "off"
export RW_THREADS_LAUNCH_SCRIPT="$SANDBOX/fake-launch.sh"

# --- config shadow: an off override, then back --------------------------------
threads_shadow
laptop_rw mode off >/dev/null 2>&1
eq "off over a shadow config writes the override" "$(cat "$OVR")" "off"
eq "show says override" "$(laptop_rw mode --json | jq -c '{mode,source,config_mode}')" '{"mode":"off","source":"override","config_mode":"shadow"}'
laptop_rw whoami >/dev/null 2>&1
eq "override off gates" "$?" "7"
eq "helper agrees (override off)" "$(helper_mode)" "off"
laptop_rw mode shadow >/dev/null 2>&1
check "shadow over a shadow config removes the override" test ! -e "$OVR"
printf 'bogus\n' >"$OVR"
eq "an invalid override falls back to config" "$(laptop_rw mode --json | jq -c '{mode,source}')" '{"mode":"shadow","source":"config"}'
eq "helper agrees (invalid override)" "$(helper_mode)" "shadow"
rm -f "$OVR"

# --- control: refused both ways -------------------------------------------------
laptop_rw mode control >/dev/null 2>&1
eq "mode control refused (P3)" "$?" "7"
check "nothing written for control" test ! -e "$OVR"
threads_config '"mode": "control", "authority": "fakeworker"'
laptop_rw mode off >/dev/null 2>"$SANDBOX/err"
eq "leaving control refused" "$?" "7"
check "refusal names the rollback" grep -q "safe rollback" "$SANDBOX/err"
check "nothing written when leaving control is refused" test ! -e "$OVR"

# --- usage ------------------------------------------------------------------------
laptop_rw mode sideways >/dev/null 2>&1
eq "unknown mode is a usage error" "$?" "64"
laptop_rw mode shadow off >/dev/null 2>&1
eq "two modes is a usage error" "$?" "64"

finish
