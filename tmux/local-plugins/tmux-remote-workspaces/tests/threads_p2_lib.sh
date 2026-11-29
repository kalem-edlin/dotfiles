#!/usr/bin/env bash
# Shared fixtures for the P2 (mirror prototype) thread tests. Sourced after
# lib.sh, rw_test_sandbox and threads_lib.sh. No tmux server, no real ssh,
# no network. Later units may append to P2_COMMANDS.
#
# shellcheck disable=SC2034 # P2_COMMANDS and the exports are used by the sourcing tests

# Every P2 subcommand later units add. The gate test runs each one in `off`
# and `control` and expects exit 7 with nothing created, no ssh
# and no process left behind.
P2_COMMANDS=(
  "list"
  "list --json"
  "list --host laptop"
  "client --tmux-server-pid 1"
  "mirror-rules /tmp"
  "mirror-now 00000000-0000-4000-8000-000000000000 --allow-size"
  "eligibility /tmp"
  "client"
  "mirror-loop"
  "mirror-loop --once"
  "mirror-kick"
  "mirror-kick --reason handoff"
  "mirror-kick --thread 00000000-0000-4000-8000-000000000000 --reason status"
  "snapshot-source"
  "materialize-source"
  "source-status --root-id 1"
  "record-source-error 00000000-0000-4000-8000-000000000000"
  "snapshot-conversation"
  "materialize-conversation"
  "archive-seed"
  "archive-status --host laptop"
  "archive-import --host laptop"
  "conversation-meta 00000000-0000-4000-8000-000000000000"
  "prune-mirrors"
  "prune-mirrors --json"
  "watch --control --host laptop"
  "heartbeat"
  "receive-generation --kind root"
  "fetch-generation --kind root --key 1"
  "mark-complete --kind root --key 1 --gid x --host laptop"
  "reconcile-mirrors"
  "subscribe"
  "unsubscribe"
)

# p2_install_fakes -- the P2 test doubles that need no process: no power
# listener (RW_THREADS_POWER_EVENTS_CMD=none, so a test loop never starts
# osascript; tests that want one set their own command after this). Idempotent.
p2_install_fakes() {
  export RW_THREADS_POWER_EVENTS_CMD=none
}

# p2_fake_clock <epoch-seconds> -- time for rwthreads.py's now_ts().
p2_fake_clock() {
  printf '%s\n' "$1" >"$SANDBOX/fake-clock"
  export RW_THREADS_FAKE_CLOCK="$SANDBOX/fake-clock"
}

# p2_advance_clock <seconds> -- move the fake clock forward.
p2_advance_clock() {
  local now
  now="$(cat "$SANDBOX/fake-clock")"
  p2_fake_clock "$(/usr/bin/python3 -c 'import sys; print(float(sys.argv[1]) + float(sys.argv[2]))' "$now" "$1")"
}

# p2_ssh_down / p2_ssh_up -- the fake ssh (lib.sh) exits 255 while
# $FAKE_SSH_DOWN exists.
p2_ssh_down() { : >"$FAKE_SSH_DOWN"; }
p2_ssh_up() { rm -f "$FAKE_SSH_DOWN"; }

# p2_git_repo <dir> -- a throwaway repo (branch main) with one commit, using
# the isolated git config rw_test_sandbox sets up.
p2_git_repo() {
  mkdir -p "$1"
  git init -q -b main "$1"
  echo base >"$1/base.txt"
  git -C "$1" add base.txt
  git -C "$1" commit -qm base
}

# p2_assert_private <path> -- succeeds when every directory under (and
# including) <path> is 0700 and every file is 0600. Use with `check`.
p2_assert_private() {
  [ -e "$1" ] || return 1
  local bad
  bad="$(find "$1" -type d ! -perm 0700 -print -o -type f ! -perm 0600 -print 2>/dev/null | head -n 1)"
  [ -z "$bad" ] || {
    printf '     not private: %s\n' "$bad" >&2
    return 1
  }
}

# p2_procs_matching <pattern> -- how many processes have both <pattern> and
# the sandbox path in their command line, so a test never sees the user's
# own processes. Prints the count.
p2_procs_matching() {
  local n=0 line
  while IFS= read -r line; do
    case "$line" in
      *"$1"*) case "$line" in *"$SANDBOX"*) n=$((n + 1)) ;; esac ;;
    esac
  done < <(/bin/ps axww -o command= 2>/dev/null)
  printf '%s\n' "$n"
}

# p2_write_fake_turn <path> -- a script that plays one agent turn of the
# laptop thread through the publisher spool, as the taps and hooks would:
# `fake-turn <seconds>` appends the prompt to the transcript, spools
# UserPromptSubmit (a committed `working` event, which kicks the mirror
# loop), sleeps while the "agent works" (a source drill edits the marker
# meanwhile), appends the answer, and spools Stop (the `awaiting` event that
# ends the turn). Needs $RW, $L_STATE, $S1, $LPROJ and $CFILE set when it is
# written (they are baked in); it uses the sandbox environment it inherits.
# With FAKE_TURN_QUIET set the turn leaves the transcript alone (events only).
p2_write_fake_turn() {
  {
    printf '#!/usr/bin/env bash\nset -u\nRW=%q\nL_STATE=%q\nS1=%q\nLPROJ=%q\nCFILE=%q\n' "$RW" "$L_STATE" "$S1" "$LPROJ" "$CFILE"
    declare -f raw_file raw_claude
    cat <<'BODY'
secs="${1:-3}"
[ -n "${FAKE_TURN_QUIET:-}" ] || printf '{"type":"user","sessionId":"%s","cwd":"%s","message":"prompt"}\n' "$S1" "$LPROJ" >>"$CFILE"
raw_claude "$L_STATE" UserPromptSubmit "$S1" "$LPROJ" "{\"transcript_path\":\"$CFILE\"}"
"$RW" threads process-spool
sleep "$secs"
[ -n "${FAKE_TURN_QUIET:-}" ] || printf '{"type":"assistant","sessionId":"%s","cwd":"%s","message":"answer"}\n' "$S1" "$LPROJ" >>"$CFILE"
raw_claude "$L_STATE" Stop "$S1" "$LPROJ" "{\"transcript_path\":\"$CFILE\",\"last_assistant_message\":\"All set.\\nAwaiting your input.\"}"
"$RW" threads process-spool
BODY
  } >"$1"
  chmod +x "$1"
}
