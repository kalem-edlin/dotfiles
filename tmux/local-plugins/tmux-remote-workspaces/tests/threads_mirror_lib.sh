#!/usr/bin/env bash
# Shared fixtures for the mirror-loop tests (test_threads_mirror_loop.sh and
# test_threads_mirror_faults.sh). Sourced after lib.sh, rw_test_sandbox,
# threads_lib.sh, threads_p2_lib.sh, threads_install_wrapper and
# p2_install_fakes. Defines the hooked ssh (takeover / dropped push), the
# loop start/stop helpers, a lag meter and the sandbox cleanup trap. Stub
# tmux and fake ssh only.
#
# shellcheck disable=SC2034 # variables are used by the sourcing tests
# shellcheck disable=SC2016 # bash -c bodies are deliberately single-quoted

LHOME="$HOME"
AHOME="$FAKE_WORKER_HOME"
AUTH="$SANDBOX/rw-authority"
HOOK_LOG="$SANDBOX/hook.log"
cat >"$SANDBOX/hook.sh" <<EOF
#!/usr/bin/env bash
cat >>"$HOOK_LOG"
EOF
chmod +x "$SANDBOX/hook.sh"
threads_config "\"mode\": \"shadow\", \"authority\": \"fakeworker\", \"recent_days\": 30, \"on_status\": [\"$SANDBOX/hook.sh\"], \"on_status_timeout_seconds\": 2"

# An ssh that can (a) run a takeover bind on the authority right before a
# generation arrives, and (b) drop the connection at that moment.
cat >"$SANDBOX/bin/ssh-hook" <<EOF
#!/usr/bin/env bash
if [[ "\$*" == *receive-generation* ]]; then
  if [ -e "$SANDBOX/takeover.arm" ]; then
    rm -f "$SANDBOX/takeover.arm"
    "$AUTH" threads ingest <"$SANDBOX/takeover.json" >/dev/null
  fi
  if [ -e "$SANDBOX/drop.receive" ]; then
    echo "ssh: connection reset" >&2
    exit 255
  fi
fi
exec "$SANDBOX/bin/ssh" "\$@"
EOF
chmod +x "$SANDBOX/bin/ssh-hook"
export RW_SSH_BIN="$SANDBOX/bin/ssh-hook"
cat >"$SANDBOX/bin/watchman-broken" <<'EOF'
#!/usr/bin/env bash
echo "this is not json"
exit 3
EOF
chmod +x "$SANDBOX/bin/watchman-broken"

# --- helpers ----------------------------------------------------------------------
LSTATE_LOOP="$L_STATE/mirror-loop"
ASTATE_LOOP="$A_STATE/mirror-loop"
field() { jq -r "$1"; }
ngen() { find "$1/generations" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l | tr -d ' '; }
cur_gid() { jq -r .generation_id "$1/current.json" 2>/dev/null; }
empty_or_absent() { [ -z "$(ls -A "$1" 2>/dev/null)" ]; }
alive() { kill -0 "$1" 2>/dev/null; }
dead() { ! kill -0 "$1" 2>/dev/null; }
journal_sum() { if [ -f "$JOURNAL" ]; then cksum <"$JOURNAL"; else echo none; fi; }
lag_ok() { /usr/bin/python3 -c 'import sys; sys.exit(0 if float(sys.argv[1]) <= float(sys.argv[2]) else 1)' "$1" "$2"; }
gen_ge() { [ "$(ngen "$1")" -ge "$2" ]; }
gen_gt() { [ "$(ngen "$1")" -gt "$2" ]; }
loop_pid() { cat "$1/pid" 2>/dev/null; }
loop_up() { local p; p="$(loop_pid "$1")"; [ -n "$p" ] && alive "$p"; }
status_ge() { [ "$(jq -r "$2" "$1/status.json" 2>/dev/null || echo 0)" -ge "$3" ] 2>/dev/null; }

# start_loop laptop|auth [VAR=value...] -- a detached daemon (it setsids itself).
start_loop() {
  local who="$1"
  shift
  (
    # shellcheck disable=SC2163
    for kv in "$@"; do export "$kv"; done
    if [ "$who" = laptop ]; then
      "$RW" threads mirror-loop >/dev/null 2>&1 &
    else
      "$AUTH" threads mirror-loop >/dev/null 2>&1 &
    fi
  )
}
stop_loop() { # <loop dir>
  local p
  p="$(loop_pid "$1")"
  [ -z "$p" ] || kill "$p" 2>/dev/null
  wait_for 6 bash -c '! kill -0 "$1" 2>/dev/null' _ "${p:-999999}"
}
FAST=(RW_THREADS_MIRROR_CONV_SECONDS=1 RW_THREADS_MIRROR_SOURCE_SECONDS=2 RW_THREADS_MIRROR_SETTLE_MS=200)
NOWM=(RW_THREADS_WATCHMAN_BIN=none)
SERVER_PID=""
WPIDS=()
cleanup() {
  local p
  for d in "$LSTATE_LOOP" "$ASTATE_LOOP" "$L_STATE/client"; do
    p="$(loop_pid "$d")"
    [ -z "$p" ] || kill "$p" 2>/dev/null
  done
  for p in "${WPIDS[@]:-}"; do [ -z "$p" ] || kill "$p" 2>/dev/null; done
  [ -z "$SERVER_PID" ] || kill "$SERVER_PID" 2>/dev/null
  rm -rf "$SANDBOX" 2>/dev/null || { sleep 1; rm -rf "$SANDBOX"; }
}
trap cleanup EXIT

# append_lag <file> <text> <gens-dir> <timeout> -- append, then the seconds
# until a new generation directory appears (or "timeout").
append_lag() {
  /usr/bin/python3 - "$@" <<'PY'
import os, sys, time
path, text, gdir, limit = sys.argv[1], sys.argv[2], sys.argv[3], float(sys.argv[4])
def n():
    try:
        return len(os.listdir(gdir))
    except OSError:
        return 0
base = n()
with open(path, "a") as f:
    f.write(text)
t0 = time.time()
while time.time() - t0 < limit:
    if n() > base:
        print("%.2f" % (time.time() - t0))
        sys.exit(0)
    time.sleep(0.02)
print("timeout")
PY
}


mk_thread() { # <session> <root-rel> <home> -> prints "<thread_id> <transcript>" (laptop: also binds)
  local sid="$1" rel="$2" home="$3" proj cdir cfile res extra
  proj="$home/$rel"
  if [ "$home" = "$LHOME" ]; then p2_git_repo "$proj"; else git clone -q "$LHOME/$rel" "$proj"; fi
  cdir="$home/.claude/projects/$(printf '%s' "$proj" | sed 's/[^A-Za-z0-9]/-/g')"
  cfile="$cdir/$sid.jsonl"
  mkdir -p "$cdir"
  {
    printf '{"type":"summary","summary":"hello"}\n'
    printf '{"type":"user","sessionId":"%s","cwd":"%s","message":"first"}\n' "$sid" "$proj"
    printf '{"type":"assistant","sessionId":"%s","cwd":"%s","message":"second"}\n' "$sid" "$proj"
  } >"$cfile"
  if [ "$home" = "$LHOME" ]; then
    extra="{\"root\":\"$rel\",\"transcript_path\":\"$cfile\"}" # (bash 3.2: no commas in nested quotes)
    res="$(ingest_auth "$(evt_json bind laptop claude "$sid" "" "" "$extra")")"
    printf '%s %s\n' "$(field .thread_id <<<"$res")" "$cfile"
  fi
}

once() { # <host> [VAR=value...] -- one full pass; prints the summary JSON
  local who="$1"
  shift
  (
    # shellcheck disable=SC2163
    for kv in "$@"; do export "$kv"; done
    if [ "$who" = laptop ]; then "$RW" threads mirror-loop --once; else "$AUTH" threads mirror-loop --once; fi
  )
}
