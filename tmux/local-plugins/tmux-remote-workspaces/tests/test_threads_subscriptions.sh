#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
# shellcheck disable=SC1010,SC2010 # "done" is an argument word here, not a keyword
# Thread mirroring v2 (I35): wake-up registrations. `rw threads subscribe` and
# `unsubscribe` (armed vs matched, claim on commit, TTL, relay with the URL on
# stdin), and the shipped hooks/on-status-webhook against a local receiver on
# 127.0.0.1. No tmux server, no real ssh, no outside network.

set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
rw_test_sandbox
# shellcheck source=threads_lib.sh
source "$RW_TEST_DIR/threads_lib.sh"
# shellcheck source=threads_p2_lib.sh
source "$RW_TEST_DIR/threads_p2_lib.sh"
threads_install_wrapper
threads_shadow

RECV_PID=""
cleanup() {
  [ -z "$RECV_PID" ] || kill "$RECV_PID" 2>/dev/null
  rm -rf "$SANDBOX" 2>/dev/null || { sleep 1; rm -rf "$SANDBOX"; }
}
trap cleanup EXIT

jqok() { jq -e "$@" >/dev/null; }
SUBS="$A_DIR/subscriptions"
SECRET="secret-token-9f3a"
URL="https://hooks.invalid/wake/$SECRET"
URLF="$SANDBOX/url.txt"
printf '%s\n' "$URL" >"$URLF"

ev() { ingest_auth "$(evt_json status fakeworker claude "$1" "$2" "${3:-}")" >/dev/null; }
tid() { tr -d '\n' <"$A_DIR/bindings/claude--$1"; }
last_seq() { journal_lines | jq -r .sequence | tail -n1; }
nfiles() { find "$SUBS" -name '*.json' 2>/dev/null | wc -l | tr -d ' '; }
sub() { auth_rw subscribe "$@"; }
subfile() { printf '%s/%s.json' "$SUBS" "$1"; }

# --- no hook: refused (exit 7) -------------------------------------------------------
ev a working
TA="$(tid a)"
out="$(sub "$TA" --until done --url-file "$URLF" 2>&1)"
rc=$?
eq "no on_status: exit 7" "$rc" "7"
eq "...with the explanatory message" "$out" "rw threads: subscriptions need thread_mirroring.on_status"
check "...and nothing stored" test ! -e "$SUBS"
threads_shadow '"on_status": []'
sub --all --until done --url-file "$URLF" >/dev/null 2>&1
eq "an invalid on_status also refuses with 7" "$?" "7"
laptop_rw subscribe "$TA" --until done --url-file "$URLF" >/dev/null 2>&1
eq "relayed from the laptop: the authority's exit 7 comes back" "$?" "7"

# --- armed / matched, claim on commit -----------------------------------------------
HOOKDIR="$SANDBOX/rec"
mkdir -p "$HOOKDIR/calls"
cat >"$HOOKDIR/record.sh" <<EOF
#!/usr/bin/env bash
n=\$(/usr/bin/python3 -c 'import time; print(time.time_ns())')
cat >"$HOOKDIR/calls/\$n.tmp"
mv "$HOOKDIR/calls/\$n.tmp" "$HOOKDIR/calls/\$n.json"
exit 0
EOF
chmod +x "$HOOKDIR/record.sh"
threads_shadow "\"on_status\": [\"$HOOKDIR/record.sh\"]"
calls() { ls "$HOOKDIR/calls" 2>/dev/null | grep -c '\.json$' || true; }
calls_is() { [ "$(calls)" = "$1" ]; }
LASTCALL=""
call_for() { grep -lF "$1" "$HOOKDIR/calls"/*.json 2>/dev/null | head -n1; }
# evw <session> <status> [message] -- a committed event, then wait for its hook
# call; $LASTCALL is that call's payload file.
evw() {
  local eid
  ev "$@"
  eid="$(journal_lines | tail -n1 | jq -r .event_id)"
  wait_for 10 test -n "$(call_for "$eid")"
  LASTCALL="$(call_for "$eid")"
}

ev b working
TB="$(tid b)"
eq "setup: two events" "$(journal_count)" "2"
out="$(sub "$TA" --until awaiting,done --url-file "$URLF" --tag "t1")"
rc=$?
eq "subscribe on a non-matching thread: exit 0" "$rc" "0"
eq "...one line of output" "$(wc -l <<<"$out" | tr -d ' ')" "1"
SID="$(jq -r .subscription_id <<<"$out")"
check "...armed JSON" jqok --arg t "$TA" '.result == "armed" and .thread_id == $t
  and .statuses == ["awaiting","done"] and .after == 2 and (.subscription_id | test("^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$"))
  and (.expires_at | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.]+Z$")) and (keys | length == 6)' <<<"$out"
check "the output does not echo the url" bash -c '! grep -qF "$1" <<<"$2"' _ "$SECRET" "$out"
eq "stored registration is 0600" "$(mode_of "$(subfile "$SID")")" "600"
eq "the subscriptions directory is 0700" "$(mode_of "$SUBS")" "700"
check "stored fields" jqok --arg t "$TA" --arg s "$SID" --arg u "$URL" '
  .schema == "thread-mirror-v2/subscription" and .version == 1 and .subscription_id == $s
  and .thread_id == $t and .statuses == ["awaiting","done"] and .after == 2 and .target == $u
  and .tag == "t1" and (.created_at | type == "string") and (.expires_at | type == "string")
  and (keys | length == 10)' "$(subfile "$SID")"

# --- auth: a subscriber can hand a secret over the same channel ----------------------
ASECRET="auth-secret-7f0c"
printf '%s\nauth=bearer\nsecret=%s\n' "$URL" "$ASECRET" >"$SANDBOX/url-auth.txt"
out="$(sub "$TB" --until done --url-file "$SANDBOX/url-auth.txt" --tag auth-tag)"
SIDAU="$(jq -r .subscription_id <<<"$out")"
check "an auth subscribe arms" jqok '.result == "armed"' <<<"$out"
check "...without echoing the secret" bash -c '! grep -qF "$1" <<<"$2"' _ "$ASECRET" "$out"
check "auth fields ride with the registration" jqok --arg s "$ASECRET" '
  .auth == "bearer" and .header == null and .secret == $s and .tag == "auth-tag"
  and (keys | length == 12)' "$(subfile "$SIDAU")"
eq "the auth registration is 0600 too" "$(mode_of "$(subfile "$SIDAU")")" "600"
printf '%s\nauth=hmac\nheader=X-Webhook-Sig\nsecret=%s\n' "$URL" "$ASECRET" >"$SANDBOX/url-hmac.txt"
out="$(sub "$TB" --until done --url-file "$SANDBOX/url-hmac.txt")"
SIDHM="$(jq -r .subscription_id <<<"$out")"
check "hmac auth stores the scheme and the header" jqok --arg s "$ASECRET" '
  .auth == "hmac" and .header == "X-Webhook-Sig" and .secret == $s' "$(subfile "$SIDHM")"

# A non-matching event leaves it armed; the hook still runs without `subscriptions`.
SIDB="$(sub "$TB" --until done --url-file "$URLF" | jq -r .subscription_id)"
evw b awaiting "b asks"
check "a non-matching status leaves the registration armed" test -f "$(subfile "$SIDB")"
check "...and the hook payload has no subscriptions key" bash -c '! jq -e "has(\"subscriptions\")" "$1" >/dev/null' _ "$LASTCALL"
eq "...and the payload is the journal line, unchanged" "$(jq -cS . "$LASTCALL")" "$(journal_lines | tail -n1 | jq -cS .)"

# A matching commit claims and consumes it.
evw a awaiting "a asks"
P="$LASTCALL"
check "a matching commit puts the registration into the hook payload" jqok --arg s "$SID" --arg u "$URL" \
  '.subscriptions == [{subscription_id: $s, target: $u, tag: "t1"}]' "$P"
eq "...and the rest of the payload is the journal line" "$(jq -cS 'del(.subscriptions)' "$P")" "$(journal_lines | tail -n1 | jq -cS .)"
eq "...the journal line itself has no subscriptions" "$(journal_lines | tail -n1 | jq -r 'has("subscriptions")')" "false"
check "...the registration is consumed" test ! -e "$(subfile "$SID")"
evw a working
evw a awaiting "a asks again"
check "a second matching event delivers nothing to it" bash -c '! jq -e "has(\"subscriptions\")" "$1" >/dev/null' _ "$LASTCALL"
check "the other thread's registration is still armed" test -f "$(subfile "$SIDB")"

# Matched at once: the thread already matches.
n_before="$(nfiles)"
out="$(sub "$TA" --until awaiting --url-file "$URLF")"
rc=$?
eq "already matching: exit 0" "$rc" "0"
eq "...one line" "$(wc -l <<<"$out" | tr -d ' ')" "1"
eq "...result matched with the event that set the status" "$(jq -cS . <<<"$out")" \
  "$(jq -cS -n --slurpfile e <(journal_lines | tail -n1) '{result: "matched", event: $e[0]}')"
eq "...and nothing registered" "$(nfiles)" "$n_before"

# --after waits for a later turn instead.
seq_now="$(last_seq)"
out="$(sub "$TA" --until awaiting --after "$seq_now" --url-file "$URLF")"
check "--after at the head: armed although the status matches" jqok --argjson s "$seq_now" '.result == "armed" and .after == $s' <<<"$out"
SIDA="$(jq -r .subscription_id <<<"$out")"
out="$(sub "$TA" --until awaiting --after $((seq_now - 1)) --url-file "$URLF")"
eq "--after behind a journaled matching event: matched at once" "$(jq -r '[.result, .event.sequence] | join(",")' <<<"$out")" "matched,$seq_now"
evw a working
check "a working event does not fire it" test -f "$(subfile "$SIDA")"
evw a awaiting "third ask"
check "the next awaiting fires it" jqok --arg s "$SIDA" '.subscriptions | length == 1 and .[0].subscription_id == $s and .[0].tag == null' "$LASTCALL"
out="$(sub "$TA" --until done --after 99999 --url-file "$URLF")"
check "--after ahead of the journal: armed beyond that cursor" jqok '.result == "armed" and .after == 99999' <<<"$out"
SIDF="$(jq -r .subscription_id <<<"$out")"
evw a done "a finished"
check "...an event below the cursor does not fire it" test -f "$(subfile "$SIDF")"

# --all never matches at once and matches any thread.
ev c done "c already done"
TC="$(tid c)"
out="$(sub --all --until done --url-file "$URLF" --tag all-tag)"
check "--all armed even though threads are already done" jqok '.result == "armed" and .thread_id == null' <<<"$out"
SIDALL="$(jq -r .subscription_id <<<"$out")"
evw d working
evw d done "d finished"
check "--all fires on any thread" jqok --arg s "$SIDALL" '.subscriptions | map(.subscription_id) | index($s) != null' "$LASTCALL"
check "...and is consumed" test ! -e "$(subfile "$SIDALL")"

# Several registrations on one event, in creation order.
S1="$(sub "$TC" --until working --url-file "$URLF" --tag first | jq -r .subscription_id)"
S2="$(sub --all --until working --url-file "$URLF" --tag second | jq -r .subscription_id)"
evw c working
check "two registrations ride one event, oldest first" jqok --arg a "$S1" --arg b "$S2" \
  '.subscriptions | map(.subscription_id) == [$a, $b]' "$LASTCALL"

# --- TTL ---------------------------------------------------------------------------------
p2_fake_clock "$(date +%s)"
out="$(sub "$TC" --until awaiting --url-file "$URLF" --ttl 10)"
ST="$(jq -r .subscription_id <<<"$out")"
check "--ttl sets expires_at about 10 s ahead" /usr/bin/python3 -c '
import sys, json, datetime
o = json.loads(sys.argv[1]); c = json.load(open(sys.argv[2]))
f = lambda s: datetime.datetime.strptime(s, "%Y-%m-%dT%H:%M:%S.%fZ")
sys.exit(0 if (f(o["expires_at"]) - f(c["created_at"])).total_seconds() == 10 else 1)' "$out" "$(subfile "$ST")"
p2_advance_clock 11
evw c awaiting "after the ttl"
check "an expired registration is not delivered" bash -c '! jq -e "has(\"subscriptions\")" "$1" >/dev/null' _ "$LASTCALL"
check "...and is removed" test ! -e "$(subfile "$ST")"
unset RW_THREADS_FAKE_CLOCK

# --- unsubscribe and errors ----------------------------------------------------------------
out="$(auth_rw unsubscribe "$SIDB")"
eq "unsubscribe prints the id" "$out" "unsubscribed $SIDB"
check "...and deletes the registration" test ! -e "$(subfile "$SIDB")"
auth_rw unsubscribe "$SIDB" >/dev/null 2>&1
eq "unsubscribe of an unknown id exits 44" "$?" "44"
auth_rw unsubscribe not-a-uuid >/dev/null 2>&1
eq "unsubscribe with a malformed id exits 64" "$?" "64"
auth_rw unsubscribe >/dev/null 2>&1
eq "unsubscribe with no id exits 64" "$?" "64"
sub "$(new_uuid)" --until done --url-file "$URLF" >/dev/null 2>&1
eq "unknown thread exits 44" "$?" "44"
usage_case() {
  local desc="$1"
  shift
  sub "$@" >/dev/null 2>&1
  eq "usage: $desc exits 64" "$?" "64"
}
usage_case "no --until" "$TA" --url-file "$URLF"
usage_case "no url file" "$TA" --until done
usage_case "neither id nor --all" --until done --url-file "$URLF"
usage_case "both an id and --all" "$TA" --all --until done --url-file "$URLF"
usage_case "an unknown status" "$TA" --until sleeping --url-file "$URLF"
usage_case "--all with --after" --all --until done --after 1 --url-file "$URLF"
usage_case "a ttl over 30 days" "$TA" --until done --ttl 2592001 --url-file "$URLF"
usage_case "a zero ttl" "$TA" --until done --ttl 0 --url-file "$URLF"
usage_case "a negative cursor" "$TA" --until done --after -1 --url-file "$URLF"
usage_case "a malformed id" not-a-uuid --until done --url-file "$URLF"
usage_case "a missing url file" "$TA" --until done --url-file "$SANDBOX/nope"
usage_case "an unknown option" "$TA" --until done --url-file "$URLF" --bogus
: >"$SANDBOX/empty.txt"
usage_case "an empty url" "$TA" --until done --url-file "$SANDBOX/empty.txt"
printf 'https://a.invalid/x\nhttps://b.invalid/y\n' >"$SANDBOX/two.txt"
usage_case "a two-line url" "$TA" --until done --url-file "$SANDBOX/two.txt"
printf '%s\nsecret=%s\n' "$URL" "$ASECRET" >"$SANDBOX/secret-only.txt"
usage_case "a secret without auth" "$TA" --until done --url-file "$SANDBOX/secret-only.txt"
printf '%s\nauth=hmac\n' "$URL" >"$SANDBOX/auth-only.txt"
usage_case "an auth without a secret" "$TA" --until done --url-file "$SANDBOX/auth-only.txt"
printf '%s\nauth=jwt\nsecret=%s\n' "$URL" "$ASECRET" >"$SANDBOX/bad-auth.txt"
usage_case "an unknown auth scheme" "$TA" --until done --url-file "$SANDBOX/bad-auth.txt"
printf '%s\nauth=bearer\nheader=X Sig\nsecret=%s\n' "$URL" "$ASECRET" >"$SANDBOX/spaced-header.txt"
usage_case "a header with a space" "$TA" --until done --url-file "$SANDBOX/spaced-header.txt"
printf '%s\nauth=bearer\nbogus=1\nsecret=%s\n' "$URL" "$ASECRET" >"$SANDBOX/bogus-line.txt"
usage_case "an unknown config line" "$TA" --until done --url-file "$SANDBOX/bogus-line.txt"
printf '%s\nauth=bearer\nsecret=%s\nsecret=%s\n' "$URL" "$ASECRET" "$ASECRET" >"$SANDBOX/dup-secret.txt"
usage_case "a duplicated config line" "$TA" --until done --url-file "$SANDBOX/dup-secret.txt"
printf 'https://a.invalid/x\nloose\n' >"$SANDBOX/loose-line.txt"
usage_case "a loose second line" "$TA" --until done --url-file "$SANDBOX/loose-line.txt"
printf 'https://a.invalid/\001x' >"$SANDBOX/ctl.txt"
usage_case "a url with a control character" "$TA" --until done --url-file "$SANDBOX/ctl.txt"
/usr/bin/python3 -c 'print("https://a.invalid/" + "x" * 4090)' >"$SANDBOX/long.txt"
usage_case "a url over 4096 bytes" "$TA" --until done --url-file "$SANDBOX/long.txt"
usage_case "a tag over 1024 bytes" "$TA" --until done --url-file "$URLF" --tag "$(/usr/bin/python3 -c 'print("t" * 1025)')"
out="$(sub "$TA" --until done --url-file "$SANDBOX/two.txt" 2>&1)"
check "a refused url is never echoed" bash -c '! grep -q "a.invalid" <<<"$1"' _ "$out"
printf 'https://a.invalid/ok' >"$SANDBOX/nonl.txt" # no trailing newline is fine
out="$(sub "$TA" --until working --url-file "$SANDBOX/nonl.txt" --tag "")"
check "a url without a trailing newline is accepted; an empty tag means none" bash -c '
  jq -e ".tag == null and .target == \"https://a.invalid/ok\"" "$1" >/dev/null' _ "$(subfile "$(jq -r .subscription_id <<<"$out")")"
eq "...a stdin url works too" "$(printf '%s\n' "$URL" | sub "$TA" --until working --url-file - | jq -r .result)" "armed"

# --- cap -----------------------------------------------------------------------------------
rm -rf "$SUBS"
/usr/bin/python3 - "$SUBS" <<'PY'
import json, os, sys, uuid
d = sys.argv[1]
os.makedirs(d, mode=0o700, exist_ok=True)
for i in range(1004):
    sid = str(uuid.uuid4())
    exp = "2999-01-01T00:00:00.000Z" if i < 999 else "2000-01-01T00:00:00.000Z"
    rec = {"schema": "thread-mirror-v2/subscription", "version": 1, "subscription_id": sid,
           "thread_id": None, "statuses": ["done"], "after": 0, "target": "https://x.invalid/%d" % i,
           "tag": None, "created_at": "2026-01-01T00:00:00.000Z", "expires_at": exp}
    with open(os.path.join(d, sid + ".json"), "w") as f:
        json.dump(rec, f)
PY
eq "cap setup: 1004 files (5 expired)" "$(nfiles)" "1004"
sub --all --until done --url-file "$URLF" >/dev/null 2>&1
eq "999 live + 5 expired: still room for one (expired ones are pruned)" "$?" "0"
eq "...the expired files are gone" "$(nfiles)" "1000"
out="$(sub --all --until done --url-file "$URLF" 2>&1)"
eq "1000 live registrations: exit 1" "$?" "1"
check "...with a message" grep -q "too many live subscriptions" <<<"$out"
rm -rf "$SUBS"

# --- relay from the laptop: the url travels on stdin, never in the ssh argv ------------------
: >"$FAKE_SSH_LOG"
out="$(laptop_rw subscribe "$TA" --until working --url-file "$URLF" --tag lap)"
rc=$?
eq "laptop subscribe --url-file <path>: exit 0" "$rc" "0"
check "...armed on the authority" jqok --arg t "$TA" '.result == "armed" and .thread_id == $t' <<<"$out"
SIDL="$(jq -r .subscription_id <<<"$out")"
check "...stored with the url the laptop file held" jqok --arg u "$URL" '.target == $u and .tag == "lap"' "$(subfile "$SIDL")"
out="$(printf '%s\n' "$URL" | laptop_rw subscribe "$TA" --until working --url-file -)"
eq "laptop subscribe --url-file - (stdin): armed" "$(jq -r .result <<<"$out")" "armed"
SIDL2="$(jq -r .subscription_id <<<"$out")"
check "...stored with the url from stdin" jqok --arg u "$URL" '.target == $u' "$(subfile "$SIDL2")"
check "the fake ssh recorded both calls" test "$(grep -c 'threads subscribe' "$FAKE_SSH_LOG")" = 2
check "the url is absent from the recorded ssh argv" bash -c '! grep -qF "$1" "$2"' _ "$SECRET" "$FAKE_SSH_LOG"
check "the local file path is absent from the ssh argv too (always sent as -)" bash -c '! grep -qF "$1" "$2"' _ "$URLF" "$FAKE_SSH_LOG"
check "the remote command carries --url-file -" grep -q -- "--url-file -" "$FAKE_SSH_LOG"
out="$(laptop_rw subscribe "$TA" --until done --url-file "$SANDBOX/two.txt" 2>&1)"
eq "laptop with a bad url file: exit 64 before any ssh" "$?" "64"
check "...no ssh call for it" test "$(grep -c 'threads subscribe' "$FAKE_SSH_LOG")" = 2
laptop_rw subscribe "$(new_uuid)" --until done --url-file "$URLF" >/dev/null 2>&1
eq "laptop subscribe of an unknown thread: 44 comes back" "$?" "44"
out="$(laptop_rw unsubscribe "$SIDL")"
eq "laptop unsubscribe relays" "$out" "unsubscribed $SIDL"
check "...and removed it" test ! -e "$(subfile "$SIDL")"
p2_ssh_down
laptop_rw subscribe "$TA" --until done --url-file "$URLF" >/dev/null 2>&1
eq "authority unreachable: subscribe exits 6" "$?" "6"
laptop_rw unsubscribe "$SIDL2" >/dev/null 2>&1
eq "authority unreachable: unsubscribe exits 6" "$?" "6"
p2_ssh_up
check "no state under the laptop's v2 directory holds the url" bash -c '! grep -rqF "$1" "$2" 2>/dev/null' _ "$SECRET" "$L_STATE"
# Auth config lines relay over the same stdin channel as the url.
out="$(laptop_rw subscribe "$TC" --until done --url-file "$SANDBOX/url-auth.txt")"
check "a laptop auth subscription relays and arms on the authority" jqok '.result == "armed"' <<<"$out"
SIDLH="$(jq -r .subscription_id <<<"$out")"
check "...with the auth fields stored" jqok --arg s "$ASECRET" '.auth == "bearer" and .secret == $s' "$(subfile "$SIDLH")"
check "the secret is absent from the recorded ssh argv" bash -c '! grep -qF "$1" "$2"' _ "$ASECRET" "$FAKE_SSH_LOG"
check "no state under the laptop v2 directory holds the secret" bash -c '! grep -rqF "$1" "$2" 2>/dev/null' _ "$ASECRET" "$L_STATE"
laptop_rw unsubscribe "$SIDLH" >/dev/null
check "...and the auth registration can be withdrawn again" test ! -e "$(subfile "$SIDLH")"
rm -rf "$SUBS"

# --- the shipped hook, end to end against a local receiver --------------------------------------
RECV_LOG="$SANDBOX/recv.jsonl"
RECV_PORT="$SANDBOX/recv.port"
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
        body = raw.decode("utf-8", "replace")
        # Verify the wake-up credentials the shipped hook is supposed to send.
        auth_ok = None  # null when the delivery carried no credentials
        if self.headers.get("Authorization", "").startswith("Bearer "):
            token = self.headers["Authorization"][len("Bearer "):]
            auth_ok = EXPECT_BEARER is not None and hmac.compare_digest(token, EXPECT_BEARER)
        elif self.headers.get("X-Webhook-Sig", "").startswith("t="):
            fields = dict(kv.partition("=")[::2]
                          for kv in self.headers["X-Webhook-Sig"].split(","))
            ts, v1 = fields.get("t", ""), fields.get("v1", "")
            if EXPECT_HMAC is not None and ts and v1:
                want = hmac.new(EXPECT_HMAC.encode(), ("%s." % ts).encode() + raw,
                                hashlib.sha256).hexdigest()
                auth_ok = hmac.compare_digest(v1, want)
            else:
                auth_ok = False
        rec = {"method": self.command, "path": self.path,
               "content_type": self.headers.get("Content-Type"),
               "headers": dict(self.headers.items()),
               "auth_ok": auth_ok, "body": body, "at": time.time()}
        with lock, open(log, "a") as f:
            f.write(json.dumps(rec) + "\n")
        if self.path.startswith("/hang"):
            time.sleep(60)
        if self.path.startswith("/slow"):
            time.sleep(1.2)
        code = 404 if self.path.startswith("/status404") else 200
        self.send_response(code)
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
EXPECT_BEARER="$ASECRET" EXPECT_HMAC="$ASECRET" /usr/bin/python3 "$SANDBOX/receiver.py" "$RECV_LOG" "$RECV_PORT" >/dev/null 2>&1 &
RECV_PID=$!
check "the receiver is listening" wait_for 10 test -s "$RECV_PORT"
PORT="$(cat "$RECV_PORT")"
BASE="http://127.0.0.1:$PORT"
nrecv() { [ -f "$RECV_LOG" ] && wc -l <"$RECV_LOG" | tr -d ' ' || echo 0; }
recv_is() { [ "$(nrecv)" = "$1" ]; }

# A fake curl first on PATH records argv and the environment (and the config
# it read on stdin), then runs the real curl.
CURL_LOG="$SANDBOX/curl-calls.log"
CURL_STDIN_LOG="$SANDBOX/curl-stdin.log"
export CURL_LOG CURL_STDIN_LOG
cat >"$SANDBOX/bin/curl" <<'EOF'
#!/usr/bin/env bash
{ printf 'ARGV'; printf ' [%s]' "$@"; printf '\n'; env; echo ---; } >>"$CURL_LOG"
tee "$CURL_STDIN_LOG" | /usr/bin/curl "$@"
EOF
chmod +x "$SANDBOX/bin/curl"

# The relative argv[0] resolves beside config.json (I33).
mkdir -p "$SANDBOX/hooks"
ln -s "$RW_PLUGIN/hooks/on-status-webhook" "$SANDBOX/hooks/on-status-webhook"
threads_shadow '"on_status": ["hooks/on-status-webhook"], "on_status_timeout_seconds": 5'
jq '.caller_tag = "bot/tag \"7\""' "$A_DIR/threads/$TA.json" >"$SANDBOX/t.json" && cp "$SANDBOX/t.json" "$A_DIR/threads/$TA.json"
HLOG="$A_DIR/hooks/hook.log"
WLOG="$A_DIR/hooks/webhook.log"
LONG="$(/usr/bin/python3 -c 'print("é" * 2500 + "z" * 500, end="")')"

ev a working
RURL="$BASE/ok/$SECRET"
printf '%s\n' "$RURL" >"$SANDBOX/rurl.txt"
SIDR="$(sub "$TA" --until awaiting --url-file "$SANDBOX/rurl.txt" --tag 'opaque "tag" \ 1' | jq -r .subscription_id)"
ev a awaiting "$LONG"
check "the hook POSTs to the receiver" wait_for 10 recv_is 1
REC="$(tail -n1 "$RECV_LOG")"
eq "method and path" "$(jq -r '[.method, .path] | join(" ")' <<<"$REC")" "POST /ok/$SECRET"
eq "Content-Type" "$(jq -r .content_type <<<"$REC")" "application/json"
BODY="$(jq -r .body <<<"$REC")"
J="$(journal_lines | tail -n1)"
check "body fields" jqok --argjson j "$J" --arg s "$SIDR" --arg t "$TA" '
  (keys | sort) == ["caller_tag","event_id","host","message","message_truncated","occurred_at","root","sequence","status","subscription_id","tag","thread_id"]
  and .thread_id == $t and .status == "awaiting" and .caller_tag == "bot/tag \"7\"" and .tag == "opaque \"tag\" \\ 1"
  and .subscription_id == $s and .event_id == $j.event_id and .sequence == $j.sequence
  and .root == $j.root and .host == "fakeworker" and .occurred_at == $j.occurred_at' <<<"$BODY"
eq "the message is cut at 2000 characters" "$(jq -r '.message | length' <<<"$BODY")" "2000"
eq "...it is the start of the event message" "$(jq -r '.message[0:3]' <<<"$BODY")" "$(printf 'ééé')"
eq "...and message_truncated is true" "$(jq -r .message_truncated <<<"$BODY")" "true"
check "the registration was consumed" test ! -e "$(subfile "$SIDR")"
check "the webhook log has one delivery line" wait_for 10 test -s "$WLOG"
check "...with at, event_id, subscription_id and the http code" jqok --arg s "$SIDR" --arg e "$(jq -r .event_id <<<"$J")" \
  '.subscription_id == $s and .event_id == $e and .http_code == 200 and (.at | type == "string") and (keys | length == 4)' "$WLOG"
eq "the webhook log is 0600" "$(mode_of "$WLOG")" "600"
check "the core's hook log shows a clean exit" wait_for 10 bash -c 'jq -e --arg e "$2" "select(.event_id == \$e) | .exit == 0 and (has(\"timeout\") | not)" "$1" >/dev/null' _ "$HLOG" "$(jq -r .event_id <<<"$J")"
check "payload files are gone" wait_for 10 bash -c '! ls "$1"/*.json "$1"/.webhook-body-* >/dev/null 2>&1' _ "$A_DIR/hooks"
check "curl ran" test -s "$CURL_LOG"
check "the url is not in curl's argv" bash -c '! grep "^ARGV" "$1" | grep -qF -e "$2" -e "127.0.0.1"' _ "$CURL_LOG" "$SECRET"
check "the url is not in curl's environment" bash -c '! grep -qF "$1" "$2"' _ "$SECRET" "$CURL_LOG"
check "curl read its config from stdin" grep -q '^ARGV.*\[-K\] \[-\]' "$CURL_LOG"
check "the url is in no file under the authority state directory" bash -c '! grep -rqF "$1" "$2"' _ "$SECRET" "$A_STATE"
check "...none under the laptop state either" bash -c '! grep -rqF "$1" "$2" 2>/dev/null' _ "$SECRET" "$L_STATE"
check "...the message text is not in the webhook log" bash -c '! grep -q "zzz" "$1"' _ "$WLOG"

# A short message is not marked truncated; an http error status is logged as the code.
S404="$(sub "$TA" --until working --url-file <(printf '%s\n' "$BASE/status404/$SECRET") | jq -r .subscription_id)"
ev a working
check "second delivery arrives" wait_for 10 recv_is 2
eq "a Working event: null message, not truncated" "$(tail -n1 "$RECV_LOG" | jq -c '.body | fromjson | [.status, .message, .message_truncated]')" '["working",null,false]'
check "an HTTP 404 is logged as the code" wait_for 10 bash -c 'jq -e --arg s "$2" "select(.subscription_id == \$s) | .http_code == 404" "$1" >/dev/null' _ "$WLOG" "$S404"
ev a awaiting "short question"
SS="$(sub --all --until done --url-file <(printf '%s\n' "$BASE/ok/short") | jq -r .subscription_id)"
ev a done "short text"
check "third delivery arrives" wait_for 10 recv_is 3
eq "a short message is sent whole and not truncated" "$(tail -n1 "$RECV_LOG" | jq -c '.body | fromjson | [.message, .message_truncated]')" '["short text",false]'

# --- authenticated wake-ups: bearer and Stripe-style HMAC -------------------------------
printf '%s\nauth=bearer\nsecret=%s\n' "$BASE/ok/bearer" "$ASECRET" >"$SANDBOX/url-bearer.txt"
SB="$(sub "$TA" --until awaiting --url-file "$SANDBOX/url-bearer.txt" | jq -r .subscription_id)"
ev a awaiting "bearer wake"
check "the bearer delivery arrives" wait_for 10 recv_is 4
REC="$(tail -n1 "$RECV_LOG")"
eq "the receiver verified the bearer token" "$(jq -r .auth_ok <<<"$REC")" "true"
eq "method and path" "$(jq -r '[.method, .path] | join(" ")' <<<"$REC")" "POST /ok/bearer"
eq "the Authorization header" "$(jq -r '.headers.Authorization' <<<"$REC")" "Bearer $ASECRET"
check "the bearer header reached curl only via its stdin config" bash -c \
  'grep -q "Authorization: Bearer $1" "$2"' _ "$ASECRET" "$CURL_STDIN_LOG"
check "the secret is not in curl's argv" bash -c '! grep "^ARGV" "$1" | grep -qF "$2"' _ "$CURL_LOG" "$ASECRET"
check "...nor in curl's environment" bash -c '! grep -qF "$1" "$2"' _ "$ASECRET" "$CURL_LOG"
check "...nor in the webhook log" bash -c '! grep -qF "$1" "$2"' _ "$ASECRET" "$WLOG"
check "...nor in the core's hook log" bash -c '! grep -qF "$1" "$2"' _ "$ASECRET" "$HLOG"
check "...and the registration was consumed" test ! -e "$(subfile "$SB")"

# HMAC: a Stripe-style t=<unix>,v1=<hex> signature on a subscriber-chosen header.
printf '%s\nauth=hmac\nheader=X-Webhook-Sig\nsecret=%s\n' "$BASE/ok/hmac" "$ASECRET" >"$SANDBOX/url-hmac-http.txt"
SHM="$(sub "$TA" --until done --url-file "$SANDBOX/url-hmac-http.txt" | jq -r .subscription_id)"
ev a done "hmac wake"
check "the hmac delivery arrives" wait_for 10 recv_is 5
REC="$(tail -n1 "$RECV_LOG")"
eq "the receiver verified the hmac signature" "$(jq -r .auth_ok <<<"$REC")" "true"
eq "method and path" "$(jq -r '[.method, .path] | join(" ")' <<<"$REC")" "POST /ok/hmac"
VT="$(jq -r '.headers["X-Webhook-Sig"]' <<<"$REC")"
check "the signature header is t=<unix>,v1=<64 hex>" /usr/bin/python3 -c '
import re, sys
sys.exit(0 if re.fullmatch(r"t=\d+,v1=[0-9a-f]{64}", sys.argv[1]) else 1)' "$VT"
check "the hmac header reached curl only via its stdin config" bash -c \
  'grep -q "X-Webhook-Sig: t=" "$1"' _ "$CURL_STDIN_LOG"
check "the secret still never hits argv, logs or state" bash -c \
  '! grep "^ARGV" "$2" | grep -qF "$1" && ! grep -qF "$1" "$3" && ! grep -qF "$1" "$4" && ! grep -qF "$1" "$5" && ! grep -rqF "$1" "$6"' _ "$ASECRET" "$CURL_LOG" "$HLOG" "$WLOG" "$A_STATE"
check "...and the hmac registration was consumed" test ! -e "$(subfile "$SHM")"

# Two subscriptions on one event are delivered in parallel.
for i in 1 2; do
  sub "$TA" --until working --url-file <(printf '%s\n' "$BASE/slow/$i") >/dev/null
done
before="$(nrecv)"
ev a working
check "both slow deliveries reach the receiver" wait_for 10 recv_is $((before + 2))
a1="$(tail -n2 "$RECV_LOG" | jq -r .at | head -n1)"
a2="$(tail -n2 "$RECV_LOG" | jq -r .at | tail -n1)"
check "...at the same moment (parallel, not one after the other)" /usr/bin/python3 -c "import sys; sys.exit(0 if abs(float('$a2') - float('$a1')) < 0.6 else 1)"
EID="$(journal_lines | tail -n1 | jq -r .event_id)"
check "...and the hook finished in about one delivery's time, not two" wait_for 10 bash -c \
  'jq -e --arg e "$2" "select(.event_id == \$e) | .exit == 0 and .duration_ms < 2300" "$1" >/dev/null' _ "$HLOG" "$EID"
eq "...two delivery lines for that event" "$(jq -c --arg e "$EID" 'select(.event_id == $e and .http_code == 200)' "$WLOG" | wc -l | tr -d ' ')" "2"

# A receiver that never answers: curl times out and the hook ends inside the core's timeout.
ev a awaiting "next"
sub "$TA" --until done --url-file <(printf '%s\n' "$BASE/hang/$SECRET") >/dev/null
before="$(nrecv)"
t0="$(/usr/bin/python3 -c 'import time; print(time.time())')"
ev a done "to a dead end"
EID="$(journal_lines | tail -n1 | jq -r .event_id)"
check "the hanging receiver got the request" wait_for 10 recv_is $((before + 1))
check "curl gave up (curl_exit 28) and it was logged" wait_for 12 bash -c \
  'jq -e --arg e "$2" "select(.event_id == \$e) | .curl_exit == 28 and (has(\"http_code\") | not)" "$1" >/dev/null' _ "$WLOG" "$EID"
check "the core's hook log: exit 0, no timeout, under the 5 s limit" wait_for 12 bash -c \
  'jq -e --arg e "$2" "select(.event_id == \$e) | .exit == 0 and (has(\"timeout\") | not) and .duration_ms < 5000" "$1" >/dev/null' _ "$HLOG" "$EID"
check "no curl process is left behind" bash -c '! ps -axo command | grep -v grep | grep -q "curl.*--max-time"'
check "the url never reached the webhook log" bash -c '! grep -qF "$1" "$2"' _ "$SECRET" "$WLOG"
check "...nor the core's hook log" bash -c '! grep -qF "$1" "$2"' _ "$SECRET" "$HLOG"
check "...nor anywhere else in the state (after consumption)" bash -c '! grep -rqF "$1" "$2"' _ "$SECRET" "$A_STATE"

# --- the hook run directly ------------------------------------------------------------------
HOOK="$RW_PLUGIN/hooks/on-status-webhook"
HS="$SANDBOX/hookstate"
hook_run() { THREAD_MIRROR_STATE_DIR="$HS" "$HOOK"; }
: >"$CURL_LOG"
echo '{"event_id":"e1","status":"done"}' | hook_run
eq "no subscriptions key: exit 0" "$?" "0"
echo '{"event_id":"e1","status":"done","subscriptions":[]}' | hook_run
eq "an empty list: exit 0" "$?" "0"
check "...no curl, no state written" bash -c 'test ! -s "$1" && test ! -e "$2"' _ "$CURL_LOG" "$HS"
printf 'not json' | hook_run
eq "an unreadable payload: exit 1" "$?" "1"
echo '{"event_id":"e2","status":"done","subscriptions":[{"subscription_id":"s1","target":"ftp://x.invalid/a","tag":null},{"subscription_id":"s2","target":"file:///etc/passwd","tag":null},{"subscription_id":"s3","target":"","tag":null}]}' | hook_run
eq "unsupported targets: exit 0" "$?" "0"
eq "...logged as unsupported_target" "$(jq -r 'select(.event_id == "e2") | .error' "$HS/authority/hooks/webhook.log" | sort -u)" "unsupported_target"
eq "...one line each" "$(wc -l <"$HS/authority/hooks/webhook.log" | tr -d ' ')" "3"
check "...and curl was never started" test ! -s "$CURL_LOG"
# Rotation past ~256 KiB.
/usr/bin/python3 -c 'print(("x" * 99 + "\n") * 3000, end="")' >"$HS/authority/hooks/webhook.log"
echo '{"event_id":"e3","status":"done","subscriptions":[{"subscription_id":"s9","target":"gopher://x","tag":null}]}' | hook_run
check "the log rotates to .1 past the cap" test -s "$HS/authority/hooks/webhook.log.1"
eq "...and starts fresh" "$(wc -l <"$HS/authority/hooks/webhook.log" | tr -d ' ')" "1"
eq "...both 0600" "$(mode_of "$HS/authority/hooks/webhook.log") $(mode_of "$HS/authority/hooks/webhook.log.1")" "600 600"
# A target with quote and backslash characters reaches curl intact (config escaping).
printf '%s\n' "$BASE/ok/q" >/dev/null
before="$(nrecv)"
echo "{\"event_id\":\"e4\",\"status\":\"done\",\"message\":\"m\",\"subscriptions\":[{\"subscription_id\":\"s10\",\"target\":\"$BASE/ok/a%22b?x=\\\\y\",\"tag\":null}]}" | hook_run
check "a url with a backslash is escaped for the curl config" wait_for 10 recv_is $((before + 1))
eq "...and arrives as written" "$(tail -n1 "$RECV_LOG" | jq -r .path)" '/ok/a%22b?x=\y'
check "its log line carries the code" jqok 'select(.event_id == "e4") | .http_code == 200' "$HS/authority/hooks/webhook.log"
# A hand-written payload that asks for auth without a secret is refused, not
# sent without auth. (The core never produces this shape.)
echo '{"event_id":"e5","status":"done","subscriptions":[{"subscription_id":"s12","target":"http://127.0.0.1:1/x","tag":null,"auth":"hmac"}]}' | hook_run
eq "auth without a secret: logged as invalid_auth, not delivered" \
  "$(jq -r 'select(.event_id == "e5") | .error' "$HS/authority/hooks/webhook.log")" "invalid_auth"
eq "...and curl was never started for it" "$(grep -c '^ARGV' "$CURL_LOG")" "1"

# The tracked config enables the shipped hook; the file is executable and has no shell in it.
check "hooks/on-status-webhook is executable" test -x "$HOOK"
eq "...with a python3 shebang" "$(head -n1 "$HOOK")" "#!/usr/bin/python3"
check "tracked config.json points on_status at it" jqok '.thread_mirroring.on_status == ["hooks/on-status-webhook"]' "$RW_PLUGIN/config.json"
check "the repository holds no webhook url" bash -c '! grep -rqE "https?://[^ \"]*(hooks\.slack|discord(app)?\.com/api/webhooks|ntfy\.sh)" "$1/hooks" "$1/libexec/threads/subscriptions.py"' _ "$RW_PLUGIN"

finish
