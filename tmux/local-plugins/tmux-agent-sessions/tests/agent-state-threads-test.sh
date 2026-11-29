#!/usr/bin/env bash
# Thread-mirroring tap of scripts/agent-state (docs/tasks/remote-thread-mirroring.md,
# I6): off-like configs do nothing and fork nothing, shadow writes one raw spool
# record per relevant event and starts the runtime detached. A fake tmux shim
# and a stub runtime stand in for everything real; the real tmux is never run.

set -u

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLUGIN_DIR="$(cd "$TEST_DIR/.." && pwd)"
SCRIPT="$PLUGIN_DIR/scripts/agent-state"
FIXTURES="$TEST_DIR/fixtures/agent-state"

command -v jq >/dev/null 2>&1 || {
  printf 'missing test dependency: jq\n' >&2
  exit 1
}

scratch="$(mktemp -d "${TMPDIR:-/tmp}/agent-state-threads-test.XXXXXX")" || exit 1
trap 'rm -rf "$scratch"' EXIT

shim_dir="$scratch/bin"
mkdir -p "$shim_dir" "$scratch/tmux-tmpdir"
LOG="$scratch/tmux.log"
export AGENT_STATE_TEST_LOG="$LOG"

cat >"$shim_dir/tmux" <<'EOF'
#!/usr/bin/env bash
line=""
for arg in "$@"; do line="$line$arg"$'\x1f'; done
printf '%s\n' "${line%$'\x1f'}" >>"$AGENT_STATE_TEST_LOG"
case "${1:-}" in
  display | display-message) printf '%s\n' "$AGENT_STATE_TEST_DISPLAY" ;;
esac
exit 0
EOF
cat >"$shim_dir/date" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "+%s" ]; then echo 1700000000; else exec /bin/date "$@"; fi
EOF
# Whole-table ps is empty (no background shells); per-pid lookups stay real.
cat >"$shim_dir/ps" <<'EOF'
#!/usr/bin/env bash
case " $* " in
  *" -A "*) ;;
  *) exec /bin/ps "$@" ;;
esac
EOF
chmod +x "$shim_dir/tmux" "$shim_dir/date" "$shim_dir/ps"

PATH="$shim_dir:$PATH"
export PATH
unset TMUX TMUX_PANE AGENT_STATE_OFF AGENT_STATE_PANE THREAD_MIRROR_STATE_DIR \
  XDG_STATE_HOME TMUX_REMOTE_WORKSPACES_CONFIG RW_THREADS_PLUGIN_DIR
export TMUX_TMPDIR="$scratch/tmux-tmpdir"
if [ "$(command -v tmux)" != "$shim_dir/tmux" ]; then
  printf 'ABORT: tmux does not resolve to the shim\n' >&2
  exit 1
fi

PANE="%7"
SERVER_PID=$$
FAKE_TMUX="$scratch/fake-socket,$SERVER_PID,0"
export AGENT_STATE_TEST_DISPLAY="$PANE $SERVER_PID 1"

# Stub runtime: logs its argv, one line per start.
plugin="$scratch/plugin"
RT_LOG="$scratch/runtime.log"
export RT_LOG
mkdir -p "$plugin/libexec/threads"
cat >"$plugin/libexec/threads/rwthreads.py" <<'EOF'
#!/bin/bash
echo "$*" >>"$RT_LOG"
EOF
chmod +x "$plugin/libexec/threads/rwthreads.py"
STATE="$scratch/state"
SPOOL="$STATE/spool"

cfg() { # cfg NAME JSON: writes $scratch/NAME.json
  printf '%s' "$2" >"$scratch/$1.json"
}
cfg shadow '{
  "workers": [{"alias": "mini"}],
  "thread_mirroring": {
    "mode": "shadow",
    "authority": "mini",
    "recent_days": 30,
    "on_status": null
  }
}'
cfg shadow-compact '{"thread_mirroring":{"mode":"shadow"}}'
cfg off '{"thread_mirroring": {"mode": "off", "authority": "mini"}}'
cfg control '{"thread_mirroring": {"mode": "control"}}'
cfg unknown '{"thread_mirroring": {"mode": "Shadow "}}'
cfg unknown2 '{"thread_mirroring": {"mode": "banana"}}'
cfg noblock '{"workers": [], "ssh": {}}'
cfg nomode '{"thread_mirroring": {"authority": "mini"}}'
cfg other-block '{"other": {"mode": "shadow"}, "thread_mirroring": {"mode": "off"}}'
cfg after-block '{"thread_mirroring": {"mode": "off"}, "other": {"mode": "shadow"}}'
cfg other-key '{"thread_mirroring": {"authority": "shadow", "mode": "off"}}'
cfg empty ''
cfg garbage 'not json at all'

pass=0
fail=0
status=0
ok() { pass=$((pass + 1)); }
not_ok() {
  fail=$((fail + 1))
  printf 'FAIL: %s\n' "$1" >&2
  [ $# -lt 2 ] || printf '  expected: %s\n  actual:   %s\n' "$2" "$3" | tr '\037' '|' >&2
}
check() { # check NAME EXPECTED ACTUAL
  if [ "$2" = "$3" ]; then ok; else not_ok "$1" "$2" "$3"; fi
}

# run_hook SHELL EVENT FIXTURE CONFIG [env...]: one publisher run, with the
# plugin dir, state dir and config pointed at the scratch fixtures.
run_hook() {
  local shell="$1" event="$2" fixture="$3" config="$4"
  shift 4
  : >"$LOG"
  env TMUX="$FAKE_TMUX" TMUX_PANE="$PANE" RW_THREADS_PLUGIN_DIR="$plugin" \
    THREAD_MIRROR_STATE_DIR="$STATE" TMUX_REMOTE_WORKSPACES_CONFIG="$config" "$@" \
    "$shell" "$SCRIPT" claude "$event" <"$fixture" >"$scratch/stdout" 2>"$scratch/stderr"
  status=$?
}
quiet() {
  if [ "$status" -eq 0 ] && [ ! -s "$scratch/stdout" ] && [ ! -s "$scratch/stderr" ]; then
    ok
  else
    not_ok "$1: exit $status, stdout/stderr not empty"
  fi
}
reset() { rm -rf "$STATE" "$RT_LOG"; }
# Waits (up to ~5s) until the stub runtime has logged $1 lines.
wait_runtime() {
  local want="$1" i=0
  while [ "$i" -lt 50 ]; do
    if [ -f "$RT_LOG" ] && [ "$(wc -l <"$RT_LOG" | tr -d ' ')" -ge "$want" ]; then return 0; fi
    sleep 0.1
    i=$((i + 1))
  done
  return 1
}
raw_count() { find "$SPOOL" -maxdepth 1 -name '*.raw' 2>/dev/null | wc -l | tr -d ' '; }

EVENTS="SessionStart:session-start UserPromptSubmit:user-prompt PreToolUse:pre-tool-use PostToolUse:post-tool-use Notification:notification-elicitation-dialog Stop:stop-plain"
BASELINE_EVENTS="$EVENTS Notification:notification-idle-prompt SessionStart:session-start-resume Stop:stop-marker CwdChanged:cwd-changed SubagentStart:subagent-start SubagentStop:subagent-stop SessionEnd:session-end"

# Baseline tmux argv with a config that is off, per event.
mkdir -p "$scratch/baseline"
for pair in $BASELINE_EVENTS; do
  run_hook "$BASH" "${pair%%:*}" "$FIXTURES/${pair#*:}.json" "$scratch/off.json"
  cp "$LOG" "$scratch/baseline/${pair%%:*}-${pair#*:}"
done

# --- off-like configurations: nothing written, nothing started ---------------

for name in off control unknown unknown2 noblock nomode other-block after-block other-key empty garbage MISSING; do
  reset
  for pair in $BASELINE_EVENTS; do
    run_hook "$BASH" "${pair%%:*}" "$FIXTURES/${pair#*:}.json" "$scratch/$name.json"
    quiet "config $name, ${pair%%:*}"
    check "config $name: tmux argv for ${pair%%:*} (${pair#*:}) unchanged" \
      "$(cat "$scratch/baseline/${pair%%:*}-${pair#*:}")" "$(cat "$LOG")"
  done
  sleep 0.2
  if [ ! -e "$STATE" ]; then ok; else not_ok "config $name created a state dir"; fi
  if [ ! -e "$RT_LOG" ]; then ok; else not_ok "config $name started the runtime"; fi
done

# Off still forks nothing: with no tmux on PATH after the guards would matter,
# so check the stronger statement that no process other than the existing
# script's own tools runs. The stub runtime is the only new process shadow can
# start, and it never ran above; the state dir was never made.

# Plugin dir default: the config next to the script (the repo's own config.json
# has mode off) must be read, and must not start anything.
reset
: >"$LOG"
env TMUX="$FAKE_TMUX" TMUX_PANE="$PANE" THREAD_MIRROR_STATE_DIR="$STATE" \
  "$BASH" "$SCRIPT" claude UserPromptSubmit <"$FIXTURES/user-prompt.json" >/dev/null 2>&1
if [ ! -e "$STATE" ]; then ok; else not_ok "default plugin dir config created a state dir"; fi

# --- shadow: one raw record per relevant event --------------------------------

reset
for shell in "$BASH" /bin/bash; do
  [ -x "$shell" ] || continue
  for conf in shadow shadow-compact; do
    reset
    n=0
    for pair in $EVENTS; do
      event="${pair%%:*}"
      fixture="$FIXTURES/${pair#*:}.json"
      run_hook "$shell" "$event" "$fixture" "$scratch/$conf.json"
      quiet "$shell $conf $event"
      check "$shell $conf: $event tmux argv unchanged" \
        "$(cat "$scratch/baseline/$event-${pair#*:}" 2>/dev/null)" "$(cat "$LOG")"
      n=$((n + 1))
    done
    check "$shell $conf: one raw file per relevant event" "$n" "$(raw_count)"
    wait_runtime "$n" && ok || not_ok "$shell $conf: runtime started $n times (got $([ -f "$RT_LOG" ] && wc -l <"$RT_LOG"))"
    check "$shell $conf: runtime argv" "$(printf 'process-spool\n%.0s' $(seq 1 "$n"))" "$(cat "$RT_LOG" 2>/dev/null)"
    # Exact record shape for every file.
    shape_ok=1
    for f in "$SPOOL"/*.raw; do
      ev="$(jq -r '.event' "$f")"
      pair=""
      for p in $EVENTS; do [ "${p%%:*}" = "$ev" ] && pair="$p"; done
      if ! jq -e --slurpfile hook "$FIXTURES/${pair#*:}.json" --arg event "$ev" '
          (keys | sort) == ["at", "event", "hook", "kind"]
          and .kind == "claude-hook" and .event == $event
          and (.at | type == "string" and test("^[0-9]+(\\.[0-9]+)?$"))
          and .hook == $hook[0]' "$f" >/dev/null 2>&1; then
        shape_ok=0
        not_ok "$shell $conf: record shape for $ev: $(cat "$f")"
      fi
      case "$(basename "$f")" in
        *-[0-9]*-[0-9]*.raw) ;;
        *)
          shape_ok=0
          not_ok "file name $(basename "$f") is not <at>-<pid>-<random>.raw"
          ;;
      esac
    done
    [ "$shape_ok" = 1 ] && ok
    # Private permissions; no temp files left behind.
    check "$shell $conf: spool dir mode" 700 "$(stat -f %Lp "$SPOOL" 2>/dev/null || stat -c %a "$SPOOL")"
    check "$shell $conf: state dir mode" 700 "$(stat -f %Lp "$STATE" 2>/dev/null || stat -c %a "$STATE")"
    check "$shell $conf: raw file mode" 600 "$(stat -f %Lp "$(ls "$SPOOL"/*.raw | head -1)" 2>/dev/null || stat -c %a "$(ls "$SPOOL"/*.raw | head -1)")"
    check "$shell $conf: no temp files left" 0 "$(find "$SPOOL" -name '.*' -type f | wc -l | tr -d ' ')"
  done
done

# at: EPOCHREALTIME when the shell has it, else the epoch seconds from date.
reset
run_hook /bin/bash UserPromptSubmit "$FIXTURES/user-prompt.json" "$scratch/shadow.json"
check "bash 3.2 at is the date stub's seconds" 1700000000 "$(jq -r .at "$SPOOL"/*.raw)"

# Events that I7 does not use write nothing, start nothing.
reset
for pair in CwdChanged:cwd-changed SubagentStart:subagent-start SubagentStop:subagent-stop SessionEnd:session-end; do
  run_hook "$BASH" "${pair%%:*}" "$FIXTURES/${pair#*:}.json" "$scratch/shadow.json"
  quiet "shadow ${pair%%:*}"
  check "shadow ${pair%%:*}: tmux argv unchanged" \
    "$(cat "$scratch/baseline/${pair%%:*}-${pair#*:}")" "$(cat "$LOG")"
done
sleep 0.2
if [ ! -e "$SPOOL" ] && [ ! -e "$RT_LOG" ]; then ok; else not_ok "irrelevant events wrote a record or started the runtime"; fi

# Tool events other than AskUserQuestion write nothing.
reset
jq '.tool_name = "Bash"' "$FIXTURES/pre-tool-use.json" >"$scratch/pre-bash.json"
jq '.tool_name = "Bash"' "$FIXTURES/post-tool-use.json" >"$scratch/post-bash.json"
run_hook "$BASH" PreToolUse "$scratch/pre-bash.json" "$scratch/shadow.json"
run_hook "$BASH" PostToolUse "$scratch/post-bash.json" "$scratch/shadow.json"
sleep 0.2
if [ ! -e "$SPOOL" ] && [ ! -e "$RT_LOG" ]; then ok; else not_ok "non-AskUserQuestion tool events wrote a record"; fi

# Empty or non-object hook input writes nothing; the tmux behavior still runs.
reset
printf '' >"$scratch/empty-input"
printf '["a"]' >"$scratch/array-input"
printf 'plain text' >"$scratch/text-input"
for f in empty-input array-input text-input; do
  run_hook "$BASH" Stop "$scratch/$f" "$scratch/shadow.json"
  quiet "shadow Stop with $f"
done
sleep 0.2
if [ ! -e "$SPOOL" ] && [ ! -e "$RT_LOG" ]; then ok; else not_ok "empty/non-object input wrote a record"; fi

# Guards still win: a nested agent and a missing pane write nothing in shadow.
reset
run_hook "$BASH" UserPromptSubmit "$FIXTURES/user-prompt.json" "$scratch/shadow.json" AGENT_STATE_OFF=1
: >"$LOG"
env TMUX="$FAKE_TMUX" RW_THREADS_PLUGIN_DIR="$plugin" THREAD_MIRROR_STATE_DIR="$STATE" \
  TMUX_REMOTE_WORKSPACES_CONFIG="$scratch/shadow.json" \
  "$BASH" "$SCRIPT" claude UserPromptSubmit <"$FIXTURES/user-prompt.json" >/dev/null 2>&1
sleep 0.2
if [ ! -e "$STATE" ]; then ok; else not_ok "guarded runs wrote a spool in shadow"; fi

# A missing runtime still spools (the next process-spool picks the file up).
reset
run_hook "$BASH" UserPromptSubmit "$FIXTURES/user-prompt.json" "$scratch/shadow.json" RW_THREADS_PLUGIN_DIR="$scratch/no-such-plugin"
quiet "shadow without a runtime"
check "shadow without a runtime still spools" 1 "$(raw_count)"

# The runtime is detached: a runtime that never exits does not hold the hook,
# and it holds none of the hook's pipes.
reset
slow="$scratch/slow-plugin"
mkdir -p "$slow/libexec/threads"
printf '#!/bin/bash\nsleep 5\n' >"$slow/libexec/threads/rwthreads.py"
chmod +x "$slow/libexec/threads/rwthreads.py"
start=$SECONDS
printf '%s' "$(cat "$FIXTURES/user-prompt.json")" |
  env TMUX="$FAKE_TMUX" TMUX_PANE="$PANE" RW_THREADS_PLUGIN_DIR="$slow" THREAD_MIRROR_STATE_DIR="$STATE" \
    TMUX_REMOTE_WORKSPACES_CONFIG="$scratch/shadow.json" "$BASH" "$SCRIPT" claude UserPromptSubmit |
  cat >"$scratch/piped"
if [ $((SECONDS - start)) -lt 3 ]; then ok; else not_ok "hook waited for the runtime"; fi

# --- the rw threads mode override (I32) ---------------------------------------
# A valid override wins over config.json; an invalid one falls back to it.
for case in "shadow:off:1" "off:shadow:0" "control:shadow:0" "bogus:shadow:1" "bogus:off:0"; do
  word="${case%%:*}"
  rest="${case#*:}"
  conf="${rest%%:*}"
  want="${rest#*:}"
  reset
  mkdir -p "$STATE"
  printf '%s\n' "$word" >"$STATE/mode"
  run_hook "$BASH" UserPromptSubmit "$FIXTURES/user-prompt.json" "$scratch/$conf.json"
  quiet "override $word, config $conf"
  check "override $word, config $conf: raw records" "$want" "$(raw_count)"
done
reset

# --- ordering ------------------------------------------------------------------

# Back to back events: the files' mtime order equals the event order, whatever
# the clock resolution (bash 3.2 has one second).
reset
order="SessionStart:session-start UserPromptSubmit:user-prompt PreToolUse:pre-tool-use PostToolUse:post-tool-use Notification:notification-idle-prompt Stop:stop-plain UserPromptSubmit:user-prompt Stop:stop-plain"
for shell in "$BASH" /bin/bash; do
  [ -x "$shell" ] || continue
  reset
  expected=""
  for pair in $order; do
    run_hook "$shell" "${pair%%:*}" "$FIXTURES/${pair#*:}.json" "$scratch/shadow.json"
    expected="$expected${pair%%:*} "
  done
  # ls -t is newest first; mtime resolution is fine on APFS (ns).
  actual="$(cd "$SPOOL" && ls -tr *.raw | while read -r f; do jq -r .event "$f"; done | tr '\n' ' ')"
  check "$shell: mtime order equals event order" "$expected" "$actual"
done

printf '%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
