#!/usr/bin/env bash
# shellcheck disable=SC2034 # exports and arrays are used by the sourcing tests
# Simulated peer hosts for the peer-topology thread tests (B24). Sourced after
# lib.sh, rw_test_sandbox and threads_lib.sh. No tmux server (the fake tmux of
# lib.sh), no real ssh, no network except a local webhook receiver.
#
# N fake hosts share one sandbox and each has its own HOME, state directory,
# config file and alias:
#
#   pa pb pc   peers, in roster (routing) order. Their host IDs sort
#              pc < pa < pb, so roster order and ID order differ.
#   ob         an observer
#   cl         a client (in no roster entry)
#
# Run `rw threads` as a host with `prw <alias> <args...>`. The fake ssh (the
# one on PATH and RW_SSH_BIN) dispatches by destination alias: it runs the
# remote command in the destination host's environment and is told who is
# calling by FAKE_PEER_SELF. Reachability is a set of files under $PEER_NET:
#
#   pnet_down <a>        a is down: every ssh to it exits 255
#   pnet_up <a>
#   pnet_cut <a> <b>     a partition between the pair (both directions)
#   pnet_heal <a> <b>
#   pnet_isolate <a>     cut a from every other host
#   pnet_heal_all
#
# Hosts keep running when cut off: a command run with prw still works, it
# just cannot reach the others. Nothing here touches a real state directory.

PEER_ROOT="$SANDBOX/peers"
PEER_NET="$PEER_ROOT/net"
PEER_ALIASES=(pa pb pc)
PEER_ALL=(pa pb pc ob cl)

peer_id() {
  case "$1" in
    pa) echo "22222222-2222-4222-8222-222222222222" ;;
    pb) echo "33333333-3333-4333-8333-333333333333" ;;
    pc) echo "11111111-1111-4111-8111-111111111111" ;;
    ob) echo "44444444-4444-4444-8444-444444444444" ;;
    *) echo "99999999-9999-4999-8999-999999999999" ;;
  esac
}
peer_home() { printf '%s/hosts/%s/home' "$PEER_ROOT" "$1"; }
peer_state() { printf '%s/state' "$(peer_home "$1")"; }
peer_dir() { printf '%s/state/peer' "$(peer_home "$1")"; } # the peer store of a host
peer_cfg() { printf '%s/hosts/%s/config.json' "$PEER_ROOT" "$1"; }

# peer_roster_json -- the default roster: pa, pb, pc as peers, ob as observer.
peer_roster_json() {
  local a out="" sep=""
  for a in pa pb pc ob; do
    out="$out$sep{\"alias\":\"$a\",\"host_id\":\"$(peer_id "$a")\",\"role\":\"$([ "$a" = ob ] && echo observer || echo peer)\"}"
    sep=","
  done
  printf '[%s]' "$out"
}

# peer_write_config <alias> [roster-json] [extra thread_mirroring fields]
# $PEER_ON_STATUS (a JSON array, default null) is the on_status hook.
peer_write_config() {
  local a="$1" roster="${2:-$(peer_roster_json)}" extra="${3:-}"
  cat >"$(peer_cfg "$a")" <<EOF
{
  "workers": [],
  "ssh": {"connect_timeout_seconds": 3, "preflight_timeout_seconds": 3, "status_timeout_seconds": 2},
  "thread_mirroring": {
    "mode": "shadow", "topology": "peer", "recent_days": 30,
    "on_status": ${PEER_ON_STATUS:-null}, "on_status_timeout_seconds": 3,
    "peers": $roster${extra:+, $extra}
  }
}
EOF
}

# peer_write_all_configs [roster-json] [extra] -- every host gets the same roster.
peer_write_all_configs() {
  local a
  for a in "${PEER_ALL[@]}"; do peer_write_config "$a" "$@"; done
}

peer_install_ssh() {
  cat >"$SANDBOX/bin/ssh" <<'EOF'
#!/usr/bin/env bash
# Fake peer ssh: `ssh [-o opt]... <alias> <command>` runs the command in
# that host's environment. FAKE_PEER_SELF is the caller. Exits 255 (like
# ssh) when the destination is down or the pair is partitioned.
dest=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o | -p | -l | -i | -F | -J) shift 2 ;;
    -*) shift ;;
    *) dest="$1"; shift; break ;;
  esac
done
cmd="$*"
self="${FAKE_PEER_SELF:-client}"
printf '%s\t%s\t%s\n' "$self" "$dest" "${cmd//$'\n'/ }" >>"$FAKE_PEER_ROOT/ssh.log"
pair="$(printf '%s\n%s\n' "$self" "$dest" | sort | paste -sd. -)"
if [ ! -d "$FAKE_PEER_ROOT/hosts/$dest" ] || [ -e "$FAKE_PEER_NET/down.$dest" ] || [ -e "$FAKE_PEER_NET/cut.$pair" ]; then
  echo "ssh: connect to host $dest port 22: Connection refused" >&2
  exit 255
fi
home="$FAKE_PEER_ROOT/hosts/$dest/home"
cd "$home" || exit 255
exec env -u XDG_STATE_HOME -u TMUX -u TMUX_PANE \
  HOME="$home" THREAD_MIRROR_STATE_DIR="$home/state" \
  TMUX_REMOTE_WORKSPACES_CONFIG="$FAKE_PEER_ROOT/hosts/$dest/config.json" \
  RW_THREADS_HOST="$dest" FAKE_PEER_SELF="$dest" \
  bash -c "$cmd"
EOF
  chmod +x "$SANDBOX/bin/ssh"
}

# peer_setup -- build the hosts, their configs and the fake network.
peer_setup() {
  local a
  mkdir -p "$PEER_NET"
  : >"$PEER_ROOT/ssh.log"
  for a in "${PEER_ALL[@]}"; do mkdir -p "$(peer_home "$a")" "$(dirname "$(peer_cfg "$a")")"; done
  export FAKE_PEER_ROOT="$PEER_ROOT" FAKE_PEER_NET="$PEER_NET"
  export RW_THREADS_REMOTE_RW="$RW"
  peer_install_ssh
  peer_write_all_configs
}

# prw <alias> <args...> -- `rw threads <args...>` as that host.
prw() {
  local a="$1"
  shift
  env -u XDG_STATE_HOME -u TMUX -u TMUX_PANE \
    HOME="$(peer_home "$a")" THREAD_MIRROR_STATE_DIR="$(peer_state "$a")" \
    TMUX_REMOTE_WORKSPACES_CONFIG="$(peer_cfg "$a")" \
    RW_THREADS_HOST="$a" FAKE_PEER_SELF="$a" \
    "$RW" threads "$@"
}

# prw_bg <alias> <args...> -- `rw threads` as that host in the background; the
# caller redirects its output and keeps $! (exec: that pid is the process).
prw_bg() {
  local a="$1"
  shift
  (exec env -u XDG_STATE_HOME -u TMUX -u TMUX_PANE \
    HOME="$(peer_home "$a")" THREAD_MIRROR_STATE_DIR="$(peer_state "$a")" \
    TMUX_REMOTE_WORKSPACES_CONFIG="$(peer_cfg "$a")" \
    RW_THREADS_HOST="$a" FAKE_PEER_SELF="$a" \
    "$RW" threads "$@") &
}

# prw_noid <alias> <args...> -- the same without RW_THREADS_HOST: the host
# identifies itself only from its persisted host-id file.
prw_noid() {
  local a="$1"
  shift
  env -u XDG_STATE_HOME -u TMUX -u TMUX_PANE -u RW_THREADS_HOST \
    HOME="$(peer_home "$a")" THREAD_MIRROR_STATE_DIR="$(peer_state "$a")" \
    TMUX_REMOTE_WORKSPACES_CONFIG="$(peer_cfg "$a")" FAKE_PEER_SELF="$a" \
    "$RW" threads "$@"
}

# prun <alias> <cmd...> -- any command in a host's environment (no rw).
prun() {
  local a="$1"
  shift
  env -u XDG_STATE_HOME -u TMUX -u TMUX_PANE \
    HOME="$(peer_home "$a")" THREAD_MIRROR_STATE_DIR="$(peer_state "$a")" \
    TMUX_REMOTE_WORKSPACES_CONFIG="$(peer_cfg "$a")" \
    RW_THREADS_HOST="$a" FAKE_PEER_SELF="$a" "$@"
}

peer_init_all() {
  local a
  for a in pa pb pc ob; do prw "$a" peer-init "$a" >/dev/null; done
}

pnet_down() { : >"$PEER_NET/down.$1"; }
pnet_up() { rm -f "$PEER_NET/down.$1"; }
pnet_pair() { printf '%s\n%s\n' "$1" "$2" | sort | paste -sd. -; }
pnet_cut() { : >"$PEER_NET/cut.$(pnet_pair "$1" "$2")"; }
pnet_heal() { rm -f "$PEER_NET/cut.$(pnet_pair "$1" "$2")"; }
pnet_isolate() {
  local a
  for a in "${PEER_ALL[@]}"; do [ "$a" = "$1" ] || pnet_cut "$1" "$a"; done
}
pnet_heal_all() { rm -f "$PEER_NET"/cut.* "$PEER_NET"/down.*; }

# pingest <alias> <json>... -- ingest normalized records on that host.
pingest() {
  local a="$1" r
  shift
  for r in "$@"; do printf '%s\n' "$r"; done | prw "$a" ingest
}

# pevent <alias> <status|bind> <provider> <session> [status] [message] -- one
# tap-style record at host <alias>; prints the ingest result.
pevent() {
  local a="$1" kind="$2" provider="$3" sid="$4" status="${5:-}" msg="${6:-}"
  pingest "$a" "$(evt_json "$kind" "$a" "$provider" "$sid" "$status" "$msg")"
}

# ptid <alias> <provider> <session> -- the thread bound to a session there.
ptid() { tr -d '\n' <"$(peer_dir "$1")/bindings/$2--$3" 2>/dev/null; }
pthread_json() { cat "$(peer_dir "$1")/threads/$2.json"; }
pjournal() { cat "$(peer_dir "$1")/journal.jsonl" 2>/dev/null || true; }
pjournal_count() { pjournal "$1" | grep -c . || true; }
# psync <alias> -- peer-sync that host with every peer it can reach.
psync() { prw "$1" peer-sync >/dev/null; }
# psync_all -- every peer syncs twice: full convergence over any cut-free graph.
psync_all() {
  local i a
  for i in 1 2; do for a in "${PEER_ALIASES[@]}"; do psync "$a"; done; done
}

# --- the local webhook receiver (the pattern of test_threads_subscriptions.sh) ---
# peer_start_receiver [bearer-secret] [hmac-secret] -- starts it; sets RECV_*,
# RECV_PID and BASE. peer_stop_receiver stops it.
peer_start_receiver() {
  RECV_LOG="$SANDBOX/recv.jsonl"
  RECV_PORT="$SANDBOX/recv.port"
  : >"$RECV_LOG"
  rm -f "$RECV_PORT"
  cat >"$SANDBOX/receiver.py" <<'PY'
#!/usr/bin/python3
import hashlib, hmac, json, os, sys, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

log, portfile = sys.argv[1], sys.argv[2]
lock = threading.Lock()
EXPECT_BEARER = os.environ.get("EXPECT_BEARER")
EXPECT_HMAC = os.environ.get("EXPECT_HMAC")


class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a):
        pass

    def handle_any(self):
        n = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(n)
        auth_ok = None
        if self.headers.get("Authorization", "").startswith("Bearer "):
            token = self.headers["Authorization"][len("Bearer "):]
            auth_ok = EXPECT_BEARER is not None and hmac.compare_digest(token, EXPECT_BEARER)
        elif self.headers.get("X-Webhook-Sig", "").startswith("t="):
            fields = dict(kv.partition("=")[::2] for kv in self.headers["X-Webhook-Sig"].split(","))
            ts, v1 = fields.get("t", ""), fields.get("v1", "")
            if EXPECT_HMAC is not None and ts and v1:
                want = hmac.new(EXPECT_HMAC.encode(), ("%s." % ts).encode() + raw, hashlib.sha256).hexdigest()
                auth_ok = hmac.compare_digest(v1, want)
            else:
                auth_ok = False
        rec = {"method": self.command, "path": self.path, "auth_ok": auth_ok,
               "body": raw.decode("utf-8", "replace"), "at": time.time()}
        with lock, open(log, "a") as f:
            f.write(json.dumps(rec) + "\n")
        self.send_response(200)
        self.send_header("Content-Length", "2")
        self.end_headers()
        self.wfile.write(b"ok")

    do_POST = do_GET = do_PUT = handle_any


srv = ThreadingHTTPServer(("127.0.0.1", 0), H)
srv.daemon_threads = True
with open(portfile, "w") as f:
    f.write(str(srv.server_address[1]))
srv.serve_forever()
PY
  EXPECT_BEARER="${1:-}" EXPECT_HMAC="${2:-}" /usr/bin/python3 "$SANDBOX/receiver.py" "$RECV_LOG" "$RECV_PORT" >/dev/null 2>&1 &
  RECV_PID=$!
  wait_for 10 test -s "$RECV_PORT" || return 1
  BASE="http://127.0.0.1:$(cat "$RECV_PORT")"
}
peer_stop_receiver() {
  [ -z "${RECV_PID:-}" ] || { kill "$RECV_PID" 2>/dev/null; wait "$RECV_PID" 2>/dev/null; }
  RECV_PID=""
}
nrecv() { [ -f "$RECV_LOG" ] && wc -l <"$RECV_LOG" | tr -d ' ' || echo 0; }
recv_is() { [ "$(nrecv)" = "$1" ]; }
