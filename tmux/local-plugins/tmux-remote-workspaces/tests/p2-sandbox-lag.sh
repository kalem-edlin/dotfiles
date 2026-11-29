#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
# shellcheck disable=SC2016 # bash -c bodies are deliberately single-quoted
# Sandbox lag evidence for P2-P06 with the PRODUCTION settings (the code
# defaults: safety pass 120 s, coalesce window 1 s, no power listener),
# measured with p2-drill.sh against the fake two hosts: stub tmux, fake ssh,
# throwaway repos. Nothing real is touched. Not a test_*.sh file: the events
# run takes about 15 minutes at 25 samples per channel.
#
# usage: p2-sandbox-lag.sh <events|idle|all> <log.jsonl> [count] [idle-safety-seconds] [idle-count] [idle-count]
#   events   one fake turn per sample (UserPromptSubmit, a few seconds of work,
#            Stop through the publisher spool, as the hooks send them):
#              conversation  from the turn's Awaiting event `committed_at` to
#                            the new conversation generation on the authority
#              source        a marker edited inside the turn (8 s after
#                            Working), from the same Done to the new source
#                            generation
#   idle     changes with no status event at all, from the change to the
#            generation (the safety pass): source marker and transcript append.
#            The safety interval is SHORTENED for this run (default 20 s, 8 samples
#            per channel) so it finishes in minutes; the bound it proves is safety + one pass.
#   all      both (the loops restart between the runs)
# Writes the drill log (snapshot, the samples, snapshot) to <log.jsonl>,
# prints the drill summary, and the duration of every pass the loops logged.

set -uo pipefail
MODE="${1:-}"
OUTLOG="${2:-}"
COUNT="${3:-25}"
IDLE_SAFETY="${4:-20}"
IDLE_COUNT="${5:-8}"
case "$MODE" in events | idle | all) ;; *)
  echo "usage: p2-sandbox-lag.sh <events|idle|all> <log.jsonl> [count] [idle-safety-seconds] [idle-count]" >&2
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
cleanup() {
  local d p
  for d in "$L_STATE/mirror-loop" "$A_STATE/mirror-loop" "$L_STATE/client"; do
    p="$(cat "$d/pid" 2>/dev/null)"
    [ -z "$p" ] || kill "$p" 2>/dev/null
  done
  for p in "$LSERVER" "$ASERVER"; do [ -z "$p" ] || kill "$p" 2>/dev/null; done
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
p2_write_fake_turn "$SANDBOX/bin/fake-turn"

# start_loops [VAR=value...] -- the client and both loops on fake tmux servers,
# with only the given overrides: every other setting is the production default
start_loops() {
  sleep 86400 &
  LSERVER=$!
  disown "$LSERVER"
  sleep 86400 &
  ASERVER=$!
  disown "$ASERVER"
  (
    unset RW_THREADS_MIRROR_SAFETY_SECONDS RW_THREADS_MIRROR_COALESCE_SECONDS
    # shellcheck disable=SC2163
    for kv in "$@"; do export "$kv"; done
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
  # the thread has been "working" since its bind: one turn ends it, as an
  # operator's idle thread would be (every measurement starts from Awaiting)
  bash "$SANDBOX/bin/fake-turn" 1 >/dev/null 2>&1
  is_awaiting() { "$RW" threads list --json | jq -e --arg t "$T1" '.threads[] | select(.thread_id == $t and .status == "awaiting")' >/dev/null 2>&1; }
  wait_for 20 is_awaiting || {
    echo "setup failed: the thread never reached awaiting" >&2
    exit 1
  }
  sleep 5
}
stop_loops() {
  local d p
  for d in "$L_STATE/mirror-loop" "$A_STATE/mirror-loop" "$L_STATE/client"; do
    p="$(cat "$d/pid" 2>/dev/null)"
    [ -z "$p" ] || kill "$p" 2>/dev/null
  done
  for p in "$LSERVER" "$ASERVER"; do [ -z "$p" ] || kill "$p" 2>/dev/null; done
  sleep 2
}

export P2_DRILL_RW="$RW" P2_DRILL_LOG="$OUTLOG" P2_DRILL_STATE_DIR="$L_STATE"
export P2_DRILL_CHANGE_CMD="bash '$SANDBOX/bin/fake-turn' 4"
: >"$OUTLOG"

if [ "$MODE" = events ] || [ "$MODE" = all ]; then
  start_loops
  bash "$DRILL" snapshot "sandbox-events-start" >/dev/null
  printf 'settings: safety pass 120 s, coalesce window 1 s (production defaults), no power listener\n'
  # a turn lasts 4 s for the conversation channel and 14 s for the source channel (marker at +8 s)
  P2_DRILL_CHANGE_CMD="bash '$SANDBOX/bin/fake-turn' 4" \
    bash "$DRILL" lag conversation "$T1" "$COUNT" --non-interactive --label events
  P2_DRILL_CHANGE_CMD="bash '$SANDBOX/bin/fake-turn' 14" \
    bash "$DRILL" lag source "$T1" "$COUNT" --allow-write-marker --non-interactive --label events
  bash "$DRILL" snapshot "sandbox-events-end" >/dev/null
  stop_loops
  cp "$L_STATE/mirror-loop/log" "$SANDBOX/loop-log.events" 2>/dev/null
  cp "$A_STATE/mirror-loop/log" "$SANDBOX/authority-log.events" 2>/dev/null
fi

if [ "$MODE" = idle ] || [ "$MODE" = all ]; then
  start_loops "RW_THREADS_MIRROR_SAFETY_SECONDS=$IDLE_SAFETY"
  bash "$DRILL" snapshot "sandbox-idle-start" >/dev/null
  printf 'settings: safety pass SHORTENED to %s s for this run, no status event is sent\n' "$IDLE_SAFETY"
  P2_DRILL_CHANGE_CMD="printf '{\"type\":\"user\",\"sessionId\":\"$S1\",\"cwd\":\"$LPROJ\",\"message\":\"outside any turn\"}\n' >>'$CFILE'" \
    bash "$DRILL" lag conversation-idle "$T1" "$IDLE_COUNT" --non-interactive --label "idle-${IDLE_SAFETY}s"
  bash "$DRILL" lag source-idle "$T1" "$IDLE_COUNT" --allow-write-marker --non-interactive --label "idle-${IDLE_SAFETY}s"
  bash "$DRILL" snapshot "sandbox-idle-end" >/dev/null
  stop_loops
  cp "$L_STATE/mirror-loop/log" "$SANDBOX/loop-log.idle" 2>/dev/null
  cp "$A_STATE/mirror-loop/log" "$SANDBOX/authority-log.idle" 2>/dev/null
fi

bash "$DRILL" summary

# the duration of every pass the loops logged ("pass <reasons>: <s> s")
for f in "$SANDBOX"/loop-log.* "$SANDBOX"/authority-log.*; do
  [ -f "$f" ] || continue
  printf 'passes in %s\n' "$(basename "$f")"
  /usr/bin/python3 - "$f" <<'PY'
import re, sys
rows = {}
for line in open(sys.argv[1]):
    m = re.search(r" pass ([a-z,_-]+): ([0-9.]+) s", line)
    if m:
        rows.setdefault(m.group(1), []).append(float(m.group(2)))
for k in sorted(rows):
    v = sorted(rows[k])
    p95 = v[max(0, int(round(0.95 * len(v) + 0.4999)) - 1)]
    print("  %-14s n=%-3d median=%.2f p95=%.2f max=%.2f" % (k, len(v), v[len(v) // 2], p95, v[-1]))
PY
done
