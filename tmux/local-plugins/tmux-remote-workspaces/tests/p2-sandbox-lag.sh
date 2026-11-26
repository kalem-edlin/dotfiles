#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
# shellcheck disable=SC2016 # bash -c bodies are deliberately single-quoted
# Sandbox lag evidence for P2-P06 with the PRODUCTION intervals (the code
# defaults: conversation 8 s, source 25 s, settle 2 s), measured with p2-drill.sh against the fake
# two hosts: stub tmux, fake ssh, fake watchman, throwaway repos. Nothing real
# is touched. Not a test_*.sh file: it takes about 10-15 minutes per mode.
#
# usage: p2-sandbox-lag.sh <periodic|watchman> <log.jsonl> [count]
#   periodic   Watchman absent: the periodic passes are what is measured
#   watchman   a fake watchman reports one settled event per source change,
#              2 s after the change (the production settle)
# Writes the drill log (snapshot, count x source lag, count x conversation
# lag, snapshot) to <log.jsonl> and prints the drill summary.

set -uo pipefail
MODE="${1:-}"
OUTLOG="${2:-}"
COUNT="${3:-20}"
case "$MODE" in periodic | watchman) ;; *)
  echo "usage: p2-sandbox-lag.sh <periodic|watchman> <log.jsonl> [count]" >&2
  exit 64
  ;;
esac
[ -n "$OUTLOG" ] || exit 64
case "$OUTLOG" in /*) ;; *) OUTLOG="$PWD/$OUTLOG" ;; esac
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
rw_test_sandbox
# shellcheck source=threads_lib.sh
source "$RW_TEST_DIR/threads_lib.sh"
# shellcheck source=threads_p2_lib.sh
source "$RW_TEST_DIR/threads_p2_lib.sh"
threads_install_wrapper
p2_install_fakes
threads_shadow
unset RW_THREADS_FAKE_CLOCK

LHOME="$HOME"
AUTH="$SANDBOX/rw-authority"
DRILL="$RW_TEST_DIR/p2-drill.sh"
LSERVER=""
ASERVER=""
FEEDER=""
cleanup() {
  local d p
  for d in "$L_STATE/mirror-loop" "$A_STATE/mirror-loop" "$L_STATE/client"; do
    p="$(cat "$d/pid" 2>/dev/null)"
    [ -z "$p" ] || kill "$p" 2>/dev/null
  done
  for p in "$LSERVER" "$ASERVER" "$FEEDER"; do [ -z "$p" ] || kill "$p" 2>/dev/null; done
  rm -rf "$SANDBOX" 2>/dev/null || { sleep 1; rm -rf "$SANDBOX"; }
}
trap cleanup EXIT

LPROJ="$LHOME/Developer/proj"
p2_git_repo "$LPROJ"
git -C "$LPROJ" remote add origin https://example.invalid/proj.git
LPROJ="$(cd "$LPROJ" && pwd -P)"
S1=lag-claude-1
CDIR="$LHOME/.claude/projects/$(printf '%s' "$LPROJ" | sed 's/[^A-Za-z0-9]/-/g')"
CFILE="$CDIR/$S1.jsonl"
mkdir -p "$CDIR"
printf '{"type":"user","sessionId":"%s","cwd":"%s","message":"first"}\n' "$S1" "$LPROJ" >"$CFILE"
raw_claude "$L_STATE" UserPromptSubmit "$S1" "$LPROJ" "{\"transcript_path\":\"$CFILE\"}"
"$RW" threads process-spool
T1="$(tr -d '\n' <"$A_DIR/bindings/claude--$S1" 2>/dev/null)"
[ -n "$T1" ] || {
  echo "setup failed: no thread" >&2
  exit 1
}

sleep 86400 &
LSERVER=$!
disown "$LSERVER"
sleep 86400 &
ASERVER=$!
disown "$ASERVER"
(
  # the production intervals: nothing but the watchman binary is overridden
  unset RW_THREADS_MIRROR_CONV_SECONDS RW_THREADS_MIRROR_SOURCE_SECONDS RW_THREADS_MIRROR_SETTLE_MS
  [ "$MODE" = periodic ] && export RW_THREADS_WATCHMAN_BIN=none
  "$RW" threads client --tmux-server-pid "$LSERVER" >/dev/null 2>&1 &
  "$RW" threads mirror-loop --tmux-server-pid "$LSERVER" >/dev/null 2>&1 &
  "$AUTH" threads mirror-loop --tmux-server-pid "$ASERVER" >/dev/null 2>&1 &
)
have_gens() { [ -s "$A_STATE/mirrors/conversations/$T1/current.json" ] && [ -n "$(ls "$A_STATE/mirrors/roots" 2>/dev/null)" ] &&
  [ -s "$A_STATE/mirrors/roots/$(ls "$A_STATE/mirrors/roots" | head -n1)/current.json" ]; }
wait_for 90 have_gens || {
  echo "setup failed: the first generations never appeared" >&2
  exit 1
}
sleep 3

if [ "$MODE" = watchman ]; then
  # Watchman reports a settled event 2 s after the last change of the root:
  # emulate it for the one thing that changes inside the root, the marker.
  (
    marker="$LPROJ/.p2-drill-marker"
    last=""
    while :; do
      size="$(stat -f %z "$marker" 2>/dev/null || echo 0)"
      if [ "$size" != "$last" ]; then
        last="$size"
        [ "$size" = 0 ] || {
          sleep 2
          p2_watchman_event "$LPROJ" .p2-drill-marker
        }
      fi
      sleep 0.1
    done
  ) &
  FEEDER=$!
  disown "$FEEDER"
fi

export P2_DRILL_RW="$RW" P2_DRILL_LOG="$OUTLOG" P2_DRILL_STATE_DIR="$L_STATE"
export P2_DRILL_CHANGE_CMD="printf '{\"type\":\"user\",\"sessionId\":\"$S1\",\"cwd\":\"$LPROJ\",\"message\":\"turn\"}\n' >>'$CFILE'"
: >"$OUTLOG"
bash "$DRILL" snapshot "sandbox-$MODE-start" >/dev/null
sleep 1
printf 'watch mode: %s\n' "$(jq -r .watch.mode "$L_STATE/mirror-loop/status.json" 2>/dev/null)" # proves the mode measured
bash "$DRILL" lag source "$T1" "$COUNT" --allow-write-marker --non-interactive --label "$MODE"
bash "$DRILL" lag conversation "$T1" "$COUNT" --non-interactive --label "$MODE"
bash "$DRILL" snapshot "sandbox-$MODE-end" >/dev/null
bash "$DRILL" summary
