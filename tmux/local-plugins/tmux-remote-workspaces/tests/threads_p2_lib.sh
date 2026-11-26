#!/usr/bin/env bash
# Shared fixtures for the P2 (mirror prototype) thread tests. Sourced after
# lib.sh, rw_test_sandbox and threads_lib.sh. No tmux server, no real ssh, no
# real watchman, no network. Later units may append to P2_COMMANDS.
#
# shellcheck disable=SC2034 # P2_COMMANDS and the exports are used by the sourcing tests

# Every P2 subcommand later units add. The gate test runs each one in `off`
# and `control` and expects exit 7 with nothing created, no ssh, no watchman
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
)

# p2_install_fakes -- a fake `watchman` on $SANDBOX/bin that appends its argv
# (one line per call) to $FAKE_WATCHMAN_LOG and prints `{}`; the mirror loop is
# pointed at it (RW_THREADS_WATCHMAN_BIN), never at a real watchman. The
# persistent form (`--persistent ... -j`, what the mirror loop starts) reads one
# subscribe command from stdin, logs it ("subscribe <json>"), acknowledges it,
# sends the baseline fresh-instance notification and then forwards every event
# file $FAKE_WATCHMAN_EVENTS/*.evt whose first line is its subscribed root
# (second line: the notification as JSON) until its stdin closes. It prints
# its documents pretty-printed (several lines each) on purpose.
# `watch-project <root>` answers {"watch": <root>}. Idempotent.
p2_install_fakes() {
  export FAKE_WATCHMAN_LOG="$SANDBOX/watchman.log"
  export FAKE_WATCHMAN_EVENTS="$SANDBOX/watchman-events"
  mkdir -p "$FAKE_WATCHMAN_EVENTS"
  : >"$FAKE_WATCHMAN_LOG"
  cat >"$SANDBOX/bin/watchman" <<'WM'
#!/usr/bin/python3
import glob, json, os, select, sys
args = sys.argv[1:]
log = os.environ.get("FAKE_WATCHMAN_LOG", "/dev/null")
with open(log, "a") as f:
    f.write(" ".join(args) + "\n")
if "watch-project" in args:
    print(json.dumps({"version": "fake", "watch": args[-1]}))
    sys.exit(0)
if "--persistent" in args:
    line = sys.stdin.readline()
    with open(log, "a") as f:
        f.write("subscribe " + line)
    cmd = json.loads(line)
    root, name = cmd[1], cmd[2]

    def out(o):
        sys.stdout.write(json.dumps(o, indent=1) + "\n")  # pretty-printed, as the CLI does by default
        sys.stdout.flush()

    out({"version": "fake", "subscribe": name})
    out({"subscription": name, "root": root, "is_fresh_instance": True, "files": []})
    evdir = os.environ.get("FAKE_WATCHMAN_EVENTS", "")
    while True:
        r, _w, _x = select.select([sys.stdin], [], [], 0.05)
        if r and sys.stdin.readline() == "":
            break
        for f in sorted(glob.glob(evdir + "/*.evt")):
            try:
                with open(f) as fh:
                    first, rest = fh.read().split("\n", 1)
            except (OSError, ValueError):
                continue
            if first == root:
                os.unlink(f)
                out(json.loads(rest))
    sys.exit(0)
print("{}")
WM
  chmod +x "$SANDBOX/bin/watchman"
  export RW_THREADS_WATCHMAN_BIN="$SANDBOX/bin/watchman"
}

# p2_watchman_event <root-abs> <file>... -- make the fake watchman for that
# root send one settled (non-fresh) subscription notification naming the files.
p2_watchman_event() {
  local root="$1" tmp
  shift
  tmp="$FAKE_WATCHMAN_EVENTS/.tmp-$$-$RANDOM"
  {
    printf '%s\n' "$root"
    jq -nc --arg root "$root" '{subscription: "rw-mirror", root: $root, is_fresh_instance: false, files: $ARGS.positional}' --args "$@"
  } >"$tmp"
  mv "$tmp" "$FAKE_WATCHMAN_EVENTS/$$-$RANDOM.evt"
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
