#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
# P2-P01: the one-time neutral conversation archive. Both fake hosts hold
# synthetic Claude and pi transcripts in their sandbox homes; the laptop
# uploads over the fake ssh, the authority seeds itself locally. Payload
# layout and fingerprints are exact, an interrupted seed (kill, ssh down)
# resumes with only the missing entries, the completion marker is written
# only after a full enumeration with nothing deferred, no thread records or
# journal lines are created, and a completed seed never enumerates again
# even after the archive is deleted.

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
export RW_ADAPTER_CALL_LOG="$SANDBOX/adapter.log"
: >"$RW_ADAPTER_CALL_LOG"

LHOME="$HOME"
AHOME="$FAKE_WORKER_HOME"
ARCH="$A_STATE/conversation-archive"
LMARK="$L_STATE/archive-seed-complete.json"
field() { jq -r "$1"; }
fp_of() { shasum -a 256 "$1" | cut -d' ' -f1; }
count_enumerate() { grep -c ' enumerate$' "$RW_ADAPTER_CALL_LOG" || true; }
import_calls() { grep -c 'archive-import --host laptop$' "$FAKE_SSH_LOG" || true; }
payload_count() { find "$ARCH/payloads" -mindepth 3 -maxdepth 3 -type d 2>/dev/null | wc -l | tr -d ' '; }
no_thread_state() {
  local d
  for d in threads bindings worktree-locks journal.jsonl; do [ ! -e "$A_DIR/$d" ] || return 1; done
}
empty_or_absent() { [ -z "$(ls -A "$1" 2>/dev/null)" ]; }

# mk_claude <home> <slug> <session> <cwd|-> -- a complete Claude transcript.
mk_claude() {
  local dir="$1/.claude/projects/$2" cwd="$4"
  mkdir -p "$dir"
  {
    printf '{"type":"summary","summary":"s %s"}\n' "$3"
    if [ "$cwd" != "-" ]; then printf '{"type":"user","sessionId":"%s","cwd":"%s","message":"hello %s"}\n' "$3" "$cwd" "$3"; fi
    printf '{"type":"assistant","sessionId":"%s","message":"hi"}\n' "$3"
  } >"$dir/$3.jsonl"
}
# mk_pi <home> <slug> <session> <cwd> -- a complete pi session file.
mk_pi() {
  local dir="$1/.pi/agent/sessions/$2"
  mkdir -p "$dir"
  printf '{"type":"session","version":3,"id":"%s","timestamp":"2026-11-01T10:00:00.000Z","cwd":"%s"}\n{"type":"message","n":"%s"}\n' \
    "$3" "$4" "$3" >"$dir/2026-11-01T10-00-00-000Z_$3.jsonl"
}

# Credentials that must never be read into the archive.
echo '{"oauthAccount":"SECRET-TOKEN-LAPTOP"}' >"$LHOME/.claude.json"
mkdir -p "$LHOME/.claude" "$LHOME/.pi/agent"
echo 'SECRET-TOKEN-CRED' >"$LHOME/.claude/.credentials.json"
echo 'SECRET-TOKEN-PI' >"$LHOME/.pi/agent/auth.json"

# Laptop: 3 Claude (one without any cwd) + 2 pi. Authority: 1 Claude + 1 pi.
C1=c1c1c1c1-0000-4000-8000-000000000001
C2=c2c2c2c2-0000-4000-8000-000000000002
C3=c3c3c3c3-0000-4000-8000-000000000003
P1=01aaaaaa-0000-7000-8000-0000000000a1
P2=01bbbbbb-0000-7000-8000-0000000000b2
AC=a1a1a1a1-0000-4000-8000-0000000000c1
AP=01cccccc-0000-7000-8000-0000000000c2
mk_claude "$LHOME" -Users-k-proj-one "$C1" /Users/k/proj/one
mk_claude "$LHOME" -Users-k-proj-two "$C2" -
mk_claude "$LHOME" -Users-k-proj-one "$C3" /Users/k/proj/one/sub
mk_pi "$LHOME" --Users-k-proj-one-- "$P1" /Users/k/proj/one
mk_pi "$LHOME" --Users-k-proj-two-- "$P2" /Users/k/proj/two
mk_claude "$AHOME" -home-w-auth "$AC" /home/w/auth
mk_pi "$AHOME" --home-w-auth-- "$AP" /home/w/auth

# --- adapter enumeration is read-only, sorted and deterministic ---------------
e1="$("$RW_PLUGIN/libexec/adapters/claude" enumerate)"
e2="$("$RW_PLUGIN/libexec/adapters/claude" enumerate)"
eq "enumerate: deterministic" "$e1" "$e2"
eq "enumerate: sorted bytewise by provider_path" "$(jq -r .provider_path <<<"$e1")" "$(jq -r .provider_path <<<"$e1" | LC_ALL=C sort)"
eq "enumerate: claude project path comes from the transcript cwd" \
  "$(jq -r --arg s "$C1" 'select(.session_id == $s) | .project_path' <<<"$e1")" "/Users/k/proj/one"
eq "enumerate: no cwd is null (the slug is never decoded)" \
  "$(jq -c --arg s "$C2" 'select(.session_id == $s) | .project_path' <<<"$e1")" "null"
eq "enumerate: fields" "$(jq -c --arg s "$C1" 'select(.session_id == $s) | keys' <<<"$e1")" \
  '["mtime","project_path","provider","provider_path","session_id","size"]'
eq "enumerate: pi session id and cwd from the header" \
  "$("$RW_PLUGIN/libexec/adapters/pi" enumerate | jq -r --arg s "$P2" 'select(.session_id == $s) | .project_path')" "/Users/k/proj/two"
: >"$RW_ADAPTER_CALL_LOG"

# === 1. laptop seed over the fake ssh ===========================================
: >"$FAKE_SSH_LOG"
out="$(laptop_rw archive-seed)"
eq "laptop seed: complete" "$(field .result <<<"$out")" "complete"
eq "laptop seed: five entries imported" "$(field .imported <<<"$out")" "5"
eq "authority archive holds five payloads" "$(payload_count)" "5"
p="$ARCH/payloads/claude/$C1/$(fp_of "$LHOME/.claude/projects/-Users-k-proj-one/$C1.jsonl")"
check "payload directory is provider/session/fingerprint" test -d "$p"
eq "payload holds exactly session.jsonl and meta.json" "$(ls "$p" | paste -sd, -)" "meta.json,session.jsonl"
check "session.jsonl is the exact provider bytes" cmp -s "$p/session.jsonl" "$LHOME/.claude/projects/-Users-k-proj-one/$C1.jsonl"
eq "meta.json has exactly the neutral fields" "$(jq -c 'keys' "$p/meta.json")" \
  '["exported_at","fingerprint","mtime","provider","provider_path","session_id","size","source_host","source_project_path"]'
eq "meta: fingerprint is sha256 of session.jsonl" "$(jq -r .fingerprint "$p/meta.json")" "$(fp_of "$p/session.jsonl")"
eq "meta: source host and project" "$(jq -c '[.source_host, .source_project_path, .provider, .session_id]' "$p/meta.json")" \
  "[\"laptop\",\"/Users/k/proj/one\",\"claude\",\"$C1\"]"
eq "meta: provider path and size" "$(jq -c '[.provider_path, .size]' "$p/meta.json")" \
  "[\"$LHOME/.claude/projects/-Users-k-proj-one/$C1.jsonl\",$(wc -c <"$LHOME/.claude/projects/-Users-k-proj-one/$C1.jsonl" | tr -d ' ')]"
pi_file="$LHOME/.pi/agent/sessions/--Users-k-proj-two--/2026-11-01T10-00-00-000Z_$P2.jsonl"
pp="$ARCH/payloads/pi/$P2/$(fp_of "$pi_file")"
check "pi payload is exact" cmp -s "$pp/session.jsonl" "$pi_file"
eq "pi meta project path from the header" "$(jq -r .source_project_path "$pp/meta.json")" "/Users/k/proj/two"
eq "marker on the authority" "$(jq -c '[.host, .entries]' "$A_DIR/archive-seeds/laptop.json")" '["laptop",5]'
check "marker has completed_at" bash -c 'jq -e ".completed_at | type == \"string\"" "$1" >/dev/null' _ "$A_DIR/archive-seeds/laptop.json"
check "local marker cached after the authority confirmed" test -f "$LMARK"
check "no thread records, bindings, locks or journal" no_thread_state
check "the archive never lives under mirrors/" test ! -e "$A_STATE/mirrors"
check "no credential content reached the archive" bash -c '! grep -rq SECRET-TOKEN "$1"' _ "$A_STATE"
check "authority archive state is private" p2_assert_private "$A_STATE"
check "no staging left on the laptop" empty_or_absent "$L_STATE/archive-staging"
eq "five payload uploads went over ssh" "$(import_calls)" "5"

# === 2. the authority seeds itself locally =======================================
: >"$FAKE_SSH_LOG"
out="$(auth_rw archive-seed)"
eq "authority seed: complete" "$(field .result <<<"$out")" "complete"
eq "authority seed: two entries" "$(field .imported <<<"$out")" "2"
eq "authority seed: no ssh" "$(wc -l <"$FAKE_SSH_LOG" | tr -d ' ')" "0"
eq "authority marker" "$(jq -c '[.host, .entries]' "$A_DIR/archive-seeds/fakeworker.json")" '["fakeworker",2]'
eq "authority payload source host" \
  "$(jq -r .source_host "$ARCH/payloads/claude/$AC/$(fp_of "$AHOME/.claude/projects/-home-w-auth/$AC.jsonl")/meta.json")" "fakeworker"
eq "authority archive now holds seven payloads" "$(payload_count)" "7"

# === 3. a completed seed never scans again, even with the archive deleted ========
: >"$RW_ADAPTER_CALL_LOG"
: >"$FAKE_SSH_LOG"
rm -rf "$ARCH"
out="$(laptop_rw archive-seed)"
eq "after deleting the archive: laptop run is already complete" "$(field .already <<<"$out")" "true"
eq "after deleting the archive: no adapter call at all" "$(wc -c <"$RW_ADAPTER_CALL_LOG" | tr -d ' ')" "0"
eq "after deleting the archive: no ssh (local marker)" "$(wc -l <"$FAKE_SSH_LOG" | tr -d ' ')" "0"
check "after deleting the archive: nothing was re-imported" test ! -e "$ARCH"
out="$(auth_rw archive-seed)"
eq "after deleting the archive: authority run is already complete" "$(field .already <<<"$out")" "true"
eq "after deleting the archive: authority never enumerated" "$(count_enumerate)" "0"
rm -f "$LMARK"
out="$(laptop_rw archive-seed)"
eq "without the local marker the authority answers (no scan)" "$(field .result <<<"$out")/$(count_enumerate)" "complete/0"
check "the local marker is cached again" test -f "$LMARK"
eq "only archive-status went over ssh" "$(wc -l <"$FAKE_SSH_LOG" | tr -d ' ')" "1"
check "the archive is still absent" test ! -e "$ARCH"

reset_archive() {
  rm -rf "$ARCH" "$A_DIR/archive-seeds" "$LMARK"
}

# === 4. kill mid-seed: resume sends only the missing entries ======================
reset_archive
(RW_THREADS_FAULT=archive.uploaded RW_THREADS_FAULT_SKIP=1 laptop_rw archive-seed >/dev/null 2>&1)
eq "kill after the second upload: exit is SIGKILL" "$?" "137"
eq "kill: two payloads on the authority" "$(payload_count)" "2"
check "kill: no marker on the authority" test ! -e "$A_DIR/archive-seeds/laptop.json"
check "kill: no local marker" test ! -e "$LMARK"
: >"$FAKE_SSH_LOG"
out="$(laptop_rw archive-seed)"
eq "resume: complete" "$(field .result <<<"$out")" "complete"
eq "resume: only the three missing entries were imported" "$(field .imported <<<"$out")" "3"
eq "resume: two entries were already present" "$(field .present <<<"$out")" "2"
eq "resume: three uploads over ssh" "$(import_calls)" "3"
eq "resume: all five payloads, marker written once complete" "$(payload_count)/$(jq -r .entries "$A_DIR/archive-seeds/laptop.json")" "5/5"

# Killed on the authority while importing: the staged entry is never a payload.
reset_archive
(RW_THREADS_FAULT=archive.import laptop_rw archive-seed >/dev/null 2>&1)
eq "authority killed during import: nothing imported" "$(payload_count)" "0"
check "authority killed during import: no marker" test ! -e "$A_DIR/archive-seeds/laptop.json"
out="$(laptop_rw archive-seed)"
eq "after the authority kill the next run completes" "$(field .result <<<"$out")/$(payload_count)" "complete/5"
check "authority staging debris was cleaned" empty_or_absent "$A_STATE/archive-staging"

# Killed just before the marker: every payload is there, the marker is not.
reset_archive
(RW_THREADS_FAULT=archive.complete laptop_rw archive-seed >/dev/null 2>&1)
eq "kill before the marker: payloads present, no marker" \
  "$(payload_count)/$(test -e "$A_DIR/archive-seeds/laptop.json" && echo marker || echo none)" "5/none"
out="$(laptop_rw archive-seed)"
eq "kill before the marker: next run sends nothing and completes" \
  "$(field .result <<<"$out")/$(field .imported <<<"$out")/$(field .present <<<"$out")" "complete/0/5"

# === 5. ssh down mid-seed ========================================================
reset_archive
SSH_COUNT="$SANDBOX/ssh-count"
cat >"$SANDBOX/ssh-limited" <<EOF
#!/usr/bin/env bash
n=\$(( \$(cat "$SSH_COUNT" 2>/dev/null || echo 0) + 1 ))
echo "\$n" >"$SSH_COUNT"
if [ "\$n" -gt "\${SSH_LIMIT:-999}" ]; then echo "ssh: connect: refused" >&2; exit 255; fi
exec "$SANDBOX/bin/ssh" "\$@"
EOF
chmod +x "$SANDBOX/ssh-limited"
echo 0 >"$SSH_COUNT"
out="$(RW_SSH_BIN="$SANDBOX/ssh-limited" SSH_LIMIT=3 laptop_rw archive-seed)"
eq "ssh down mid-seed: unreachable, resumable" "$(field .result <<<"$out")" "unreachable"
eq "ssh down mid-seed: the two uploads before the outage arrived" "$(payload_count)" "2"
check "ssh down mid-seed: no marker" test ! -e "$A_DIR/archive-seeds/laptop.json" -a ! -e "$LMARK"
: >"$FAKE_SSH_LOG"
out="$(laptop_rw archive-seed)"
eq "ssh back: complete with only the missing entries" "$(field .result <<<"$out")/$(field .imported <<<"$out")/$(import_calls)" "complete/3/3"
eq "ssh back: marker entries" "$(jq -r .entries "$A_DIR/archive-seeds/laptop.json")" "5"
# Completion itself refused while ssh is down: no marker, the next run completes.
rm -rf "$A_DIR/archive-seeds" "$LMARK"
echo 0 >"$SSH_COUNT"
out="$(RW_SSH_BIN="$SANDBOX/ssh-limited" SSH_LIMIT=1 laptop_rw archive-seed)"
eq "ssh down before completion: unreachable and no marker" \
  "$(field .result <<<"$out")/$(test -e "$A_DIR/archive-seeds/laptop.json" && echo marker || echo none)" "unreachable/none"
out="$(laptop_rw archive-seed)"
eq "completion retried: marker, nothing re-imported" \
  "$(field .result <<<"$out")/$(field .imported <<<"$out")/$(field .present <<<"$out")" "complete/0/5"

# === 6. transcripts still being written are deferred, never recorded =============
reset_archive
PART=d4d4d4d4-0000-4000-8000-000000000004
mk_claude "$LHOME" -Users-k-proj-one "$PART" /Users/k/proj/one
printf '{"type":"user","cwd":"/Users/k/proj/one","message":"hal' >>"$LHOME/.claude/projects/-Users-k-proj-one/$PART.jsonl"
STALE=e5e5e5e5-0000-4000-8000-000000000005
mk_claude "$LHOME" -Users-k-proj-one "$STALE" /Users/k/proj/one
printf '{"type":"user","cwd":"/Users/k/proj/one","message":"cut off' >>"$LHOME/.claude/projects/-Users-k-proj-one/$STALE.jsonl"
touch -t 202001010000 "$LHOME/.claude/projects/-Users-k-proj-one/$STALE.jsonl"
out="$(laptop_rw archive-seed)"
eq "partial tail: deferred, not complete" "$(field .result <<<"$out")/$(field .deferred <<<"$out")" "deferred/1"
eq "partial tail: the quiet corrupt file is skipped, not deferred" "$(field .skipped <<<"$out")" "1"
eq "partial tail: the five complete entries were imported" "$(payload_count)" "5"
check "partial tail: no payload for the deferred session" test ! -e "$ARCH/payloads/claude/$PART"
check "partial tail: no payload for the skipped session" test ! -e "$ARCH/payloads/claude/$STALE"
check "partial tail: the marker waits" test ! -e "$A_DIR/archive-seeds/laptop.json" -a ! -e "$LMARK"
printf 'f the line"}\n' >>"$LHOME/.claude/projects/-Users-k-proj-one/$PART.jsonl"
out="$(laptop_rw archive-seed)"
eq "tail completed: only the new entry imported, marker written" \
  "$(field .result <<<"$out")/$(field .imported <<<"$out")/$(field .present <<<"$out")" "complete/1/5"
eq "tail completed: six payloads, marker entries" "$(payload_count)/$(jq -r .entries "$A_DIR/archive-seeds/laptop.json")" "6/6"

# A file that changes during export is deferred as well.
reset_archive
out="$(RW_THREADS_TEST_APPEND_DURING_CAPTURE='{"type":"assistant","message":"late"}
' laptop_rw archive-seed)"
eq "append during export: everything deferred, nothing recorded" \
  "$(field .result <<<"$out")/$(field .deferred <<<"$out")/$(payload_count)" "deferred/7/0"
check "append during export: no marker" test ! -e "$A_DIR/archive-seeds/laptop.json"
touch -t 202001010000 "$LHOME/.claude/projects/-Users-k-proj-one/$STALE.jsonl"
out="$(laptop_rw archive-seed)"
eq "after the writer stops: complete" "$(field .result <<<"$out")/$(payload_count)" "complete/6"

# === 7. the archive paths never touched thread state ============================
check "end: still no thread records, bindings, locks or journal" no_thread_state
check "end: the archive never lives under mirrors/" test ! -e "$A_STATE/mirrors"
check "end: authority state is private" p2_assert_private "$A_STATE"
check "end: laptop state is private" p2_assert_private "$L_STATE"

finish
