#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
# P2-P05: hot conversation generations. A laptop-controlled Claude thread and
# pi thread are snapshotted from their bindings' transcripts: pushed and
# promoted on the authority, unchanged content makes no new generation, a
# partial tail or a mutation during capture abandons (retry), ineligible
# threads are skipped, pinned ones (also by root) are captured. Materializing
# on the other fake host into a sandbox provider home applies the adapter's
# destination rewrites. Live capture never installs and never touches
# Claude trust; only the sandbox materialize does.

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
field() { jq -r "$1"; }
fp_of() { shasum -a 256 "$1" | cut -d' ' -f1; }
gen_count() { find "$A_STATE/mirrors/conversations/$1/generations" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l | tr -d ' '; }
cur_gid() { jq -r .generation_id "$A_STATE/mirrors/conversations/$1/current.json" 2>/dev/null; }
snap() { laptop_rw snapshot-conversation "$1"; }
empty_or_absent() { [ -z "$(ls -A "$1" 2>/dev/null)" ]; }
make_old() { p2_fake_clock "$(($(date +%s) - 60 * 86400))"; }
make_now() { unset RW_THREADS_FAKE_CLOCK; }

# Credentials that must never be read, copied or changed.
echo '{"oauthAccount":"SECRET-TOKEN-LAPTOP","projects":{}}' >"$LHOME/.claude.json"
LCJ_SUM="$(cksum <"$LHOME/.claude.json")"
mkdir -p "$LHOME/.claude" "$LHOME/.pi/agent"
echo 'SECRET-TOKEN-CRED' >"$LHOME/.claude/.credentials.json"
echo 'SECRET-TOKEN-PI' >"$LHOME/.pi/agent/auth.json"

# --- fixtures: Claude and pi threads controlled by the laptop -------------------
PROJ="$LHOME/Developer/proj"
PIPROJ="$LHOME/Developer/pi-proj"
mkdir -p "$PROJ" "$PIPROJ"
CS=c1c1c1c1-0000-4000-8000-0000000000a1
CDIR="$LHOME/.claude/projects/$(printf '%s' "$PROJ" | sed 's/[^A-Za-z0-9]/-/g')"
CFILE="$CDIR/$CS.jsonl"
mkdir -p "$CDIR"
{
  printf '{"type":"summary","summary":"hello"}\n'
  printf '{"type":"user","sessionId":"%s","cwd":"%s","message":"first"}\n' "$CS" "$PROJ"
  printf '{"type":"assistant","sessionId":"%s","cwd":"%s","message":"second"}\n' "$CS" "$PROJ"
  printf '{"type":"system","note":"no cwd here"}\n'
} >"$CFILE"
PS=01aaaaaa-0000-7000-8000-0000000000a2
PDIR="$LHOME/.pi/agent/sessions/--Users-k-pi-proj--"
PNAME="2026-11-01T10-00-00-000Z_$PS.jsonl"
PFILE="$PDIR/$PNAME"
mkdir -p "$PDIR"
printf '{"type":"session","version":3,"id":"%s","timestamp":"2026-11-01T10:00:00.000Z","cwd":"%s"}\n{"type":"message","n":"one"}\n{"type":"message","n":"two"}\n' \
  "$PS" "$PIPROJ" >"$PFILE"

extra="{\"root\":\"Developer/proj\",\"transcript_path\":\"$CFILE\"}" # (bash 3.2: no commas in nested quotes)
res="$(ingest_auth "$(evt_json bind laptop claude "$CS" "" "" "$extra")")"
CT="$(field .thread_id <<<"$res")"
extra="{\"root\":\"Developer/pi-proj\",\"transcript_path\":\"$PFILE\"}"
res="$(ingest_auth "$(evt_json bind laptop pi "$PS" "" "" "$extra")")"
PT="$(field .thread_id <<<"$res")"
check "setup: threads created" test -n "$CT" -a -n "$PT"
journal_before="$(journal_count)"

# === 1. snapshot pushes and promotes ============================================
out="$(snap "$CT")"
eq "claude: promoted" "$(field .result <<<"$out")" "promoted"
G1="$(cur_gid "$CT")"
CD="$A_STATE/mirrors/conversations/$CT"
check "claude: authority current generation exists" test -f "$CD/generations/$G1/generation.json"
eq "claude: payload is exactly session.jsonl, meta.json and the record" \
  "$(ls "$CD/generations/$G1" | paste -sd, -)" "generation.json,meta.json,session.jsonl"
check "claude: session.jsonl is the exact provider bytes" cmp -s "$CD/generations/$G1/session.jsonl" "$CFILE"
eq "claude: record fingerprint is sha256 of session.jsonl" "$(jq -r .content_fingerprint "$CD/generations/$G1/generation.json")" "$(fp_of "$CFILE")"
eq "claude: record payload names" "$(jq -c '.payload | keys' "$CD/generations/$G1/generation.json")" '["meta.json","session.jsonl"]'
eq "claude: record binding and host" \
  "$(jq -c '[.source_host, .control_epoch, .binding.host, .binding.provider, .binding.session_id, .binding.transcript_path, .complete_hosts]' "$CD/generations/$G1/generation.json")" \
  "[\"laptop\",1,\"laptop\",\"claude\",\"$CS\",\"$CFILE\",[]]"
eq "claude: the registered pointer says the authority holds it" \
  "$(jq -c .latest_conversation_generation.complete_hosts "$A_DIR/threads/$CT.json")" '["fakeworker"]'
eq "claude: neutral meta fields" "$(jq -c 'keys' "$CD/generations/$G1/meta.json")" \
  '["captured_at","provider","provider_path","root","session_id","source_home","source_host","source_project_path"]'
eq "claude: neutral meta values" \
  "$(jq -c '[.provider, .session_id, .source_host, .source_home, .source_project_path, .root, .provider_path]' "$CD/generations/$G1/meta.json")" \
  "[\"claude\",\"$CS\",\"laptop\",\"$LHOME\",\"$PROJ\",\"Developer/proj\",\"$CFILE\"]"
eq "claude: thread pointer registered" "$(jq -r .latest_conversation_generation.generation_id "$A_DIR/threads/$CT.json")" "$G1"
eq "claude: no journal event" "$(journal_count)" "$journal_before"

out="$(snap "$PT")"
eq "pi: promoted" "$(field .result <<<"$out")" "promoted"
PG1="$(cur_gid "$PT")"
PD="$A_STATE/mirrors/conversations/$PT"
check "pi: session.jsonl is the exact provider bytes" cmp -s "$PD/generations/$PG1/session.jsonl" "$PFILE"
eq "pi: meta provider path" "$(jq -r .provider_path "$PD/generations/$PG1/meta.json")" "$PFILE"
eq "pi: meta project path from the header cwd" "$(jq -r .source_project_path "$PD/generations/$PG1/meta.json")" "$PIPROJ"

# --- unchanged: no new generation -------------------------------------------------
out="$(snap "$CT")"
eq "unchanged transcript: result" "$(field .result <<<"$out")" "unchanged"
eq "unchanged transcript: no new generation" "$(gen_count "$CT")/$(cur_gid "$CT")" "1/$G1"

# --- changed: a new generation, the old one stays immutable -------------------------
printf '{"type":"user","sessionId":"%s","cwd":"%s","message":"third"}\n' "$CS" "$PROJ" >>"$CFILE"
out="$(snap "$CT")"
eq "changed transcript: promoted" "$(field .result <<<"$out")" "promoted"
G2="$(cur_gid "$CT")"
check "changed transcript: a second generation, current moved" test "$G2" != "$G1" -a "$(gen_count "$CT")" = 2
check "changed transcript: the first generation is untouched" test "$(jq -r .content_fingerprint "$CD/generations/$G1/generation.json")" != "$(fp_of "$CFILE")"

# --- a partial last line returns retry and promotes nothing --------------------------
printf '{"type":"assistant","message":"half a rec' >>"$CFILE"
out="$(snap "$CT")"
eq "partial tail: retry" "$(field .result <<<"$out")" "retry"
eq "partial tail: nothing promoted" "$(gen_count "$CT")/$(cur_gid "$CT")" "2/$G2"
check "partial tail: staging discarded" empty_or_absent "$L_STATE/mirrors/staging"
printf 'ord"}\n' >>"$CFILE"
out="$(snap "$CT")"
eq "tail completed: promoted" "$(field .result <<<"$out")" "promoted"
G3="$(cur_gid "$CT")"
eq "tail completed: three generations" "$(gen_count "$CT")" "3"

# --- mutation between the two hashes abandons -----------------------------------------
out="$(RW_THREADS_TEST_APPEND_DURING_CAPTURE='{"type":"assistant","message":"late"}
' snap "$CT")"
eq "mutation during capture: retry" "$(field .result <<<"$out")" "retry"
eq "mutation during capture: nothing promoted" "$(gen_count "$CT")/$(cur_gid "$CT")" "3/$G3"
check "mutation during capture: staging discarded" empty_or_absent "$L_STATE/mirrors/staging"
out="$(snap "$CT")"
eq "after the writer stops: promoted" "$(field .result <<<"$out")" "promoted"

# === 2. eligibility ===============================================================
make_old
res="$(ingest_auth "$(evt_json bind laptop claude "old-1" "" "" '{"root":"Developer/oldroot"}')")"
OLD1="$(field .thread_id <<<"$res")"
res="$(ingest_auth "$(evt_json bind laptop claude "old-2" "" "" '{"root":"Developer/oldroot"}')")"
OLD2="$(field .thread_id <<<"$res")"
res="$(ingest_auth "$(evt_json bind laptop claude "old-3" "" "" '{"root":"Developer/otherroot"}')")"
OLD3="$(field .thread_id <<<"$res")"
res="$(ingest_auth "$(evt_json status laptop claude "wk-1" working "" '{"root":"Developer/workroot"}')")"
WORK="$(field .thread_id <<<"$res")"
make_now
mk_old_transcript() { # <session> <cwd>
  local d
  d="$LHOME/.claude/projects/$(printf '%s' "$2" | sed 's/[^A-Za-z0-9]/-/g')"
  mkdir -p "$d"
  printf '{"type":"user","sessionId":"%s","cwd":"%s","message":"old"}\n' "$1" "$2" >"$d/$1.jsonl"
}
mk_old_transcript old-1 "$LHOME/Developer/oldroot"
mk_old_transcript old-2 "$LHOME/Developer/oldroot"
mk_old_transcript old-3 "$LHOME/Developer/otherroot"
mk_old_transcript wk-1 "$LHOME/Developer/workroot"
out="$(snap "$OLD1")"
eq "old, unpinned, not working: ineligible" "$(field .result <<<"$out")" "ineligible"
eq "old: no generation" "$(gen_count "$OLD1")" "0"
out="$(snap "$WORK")"
eq "old but working: promoted" "$(field .result <<<"$out")" "promoted"
laptop_rw pin "$OLD2" >/dev/null
out="$(snap "$OLD2")"
eq "old and pinned: promoted" "$(field .result <<<"$out")" "promoted"
out="$(snap "$OLD1")"
eq "old, unpinned, but another thread of its root is pinned: promoted" "$(field .result <<<"$out")" "promoted"
out="$(snap "$OLD3")"
eq "old thread on an unpinned root stays ineligible" "$(field .result <<<"$out")" "ineligible"
laptop_rw unpin "$OLD2" >/dev/null
rm -rf "$A_STATE/mirrors/conversations/$OLD1"
out="$(snap "$OLD1")"
eq "after unpin: ineligible again" "$(field .result <<<"$out")" "ineligible"

# --- control: only the controller host captures ------------------------------------
out="$(auth_rw snapshot-conversation "$CT")"
eq "authority refuses a thread the laptop controls" "$(field .result <<<"$out")" "not_controller"
extra="{\"root\":\"Developer/wproj\",\"transcript_path\":\"$AHOME/.claude/projects/wc-1.jsonl\"}"
res="$(ingest_auth "$(evt_json bind fakeworker claude "wc-1" "" "" "$extra")")"
WCT="$(field .thread_id <<<"$res")"
mkdir -p "$AHOME/.claude/projects"
printf '{"type":"user","sessionId":"wc-1","cwd":"%s/Developer/wproj","message":"on the authority"}\n' "$AHOME" >"$AHOME/.claude/projects/wc-1.jsonl"
out="$(snap "$WCT")"
eq "laptop refuses a thread the authority controls" "$(field .result <<<"$out")" "not_controller"
out="$(auth_rw snapshot-conversation "$WCT")"
eq "authority-controlled thread promotes locally" "$(field .result <<<"$out")" "promoted"
eq "authority-controlled generation is complete on the authority" \
  "$(jq -c .latest_conversation_generation.complete_hosts "$A_DIR/threads/$WCT.json")" '["fakeworker"]'

# === 3. live capture never installs or touches trust or credentials ==================
check "snapshot never invoked an adapter install" bash -c '! grep -q " install$" "$1"' _ "$RW_ADAPTER_CALL_LOG"
check "snapshot never invoked an adapter at all" test ! -s "$RW_ADAPTER_CALL_LOG"
eq "laptop ~/.claude.json untouched" "$(cksum <"$LHOME/.claude.json")" "$LCJ_SUM"
check "no credential content in the mirrors" bash -c '! grep -rq SECRET-TOKEN "$1" "$2"' _ "$A_STATE" "$L_STATE"
check "every generation holds only session.jsonl, meta.json and the record" bash -c '
  for g in "$1"/mirrors/conversations/*/generations/*; do
    [ "$(ls "$g" | paste -sd, -)" = "generation.json,meta.json,session.jsonl" ] || exit 1
  done' _ "$A_STATE"
check "authority mirror state is private (0700/0600)" p2_assert_private "$A_STATE/mirrors"
check "laptop mirror state is private" p2_assert_private "$L_STATE"

# === 4. materialize on the other fake host into sandbox provider homes ================
DEST_A="$SANDBOX/dest-claude"
mkdir -p "$DEST_A"
WPROJ="/home/w/Developer/proj"
out="$(auth_rw materialize-conversation "$CT" --dest-home "$DEST_A" --dest-path "$WPROJ")"
eq "materialize claude: installed line" "$(sed -n 1p <<<"$out")" \
  "installed: $DEST_A/.claude/projects/-home-w-Developer-proj/$CS.jsonl"
INST="$DEST_A/.claude/projects/-home-w-Developer-proj/$CS.jsonl"
check "claude: transcript lands under the destination slug" test -f "$INST"
eq "claude: every cwd rewritten to the destination path" \
  "$(jq -r 'select(has("cwd")) | .cwd' "$INST" | sort -u)" "$WPROJ"
eq "claude: lines without a cwd are kept" "$(grep -c 'no cwd here' "$INST")" "1"
eq "claude: line count preserved" "$(wc -l <"$INST" | tr -d ' ')" "$(wc -l <"$CD/generations/$(cur_gid "$CT")/session.jsonl" | tr -d ' ')"
check "claude: resume-cmd names the destination path" bash -c '[[ "$1" == *"cd $2 && claudef"*"--resume $3"* ]]' _ "$(sed -n 2p <<<"$out")" "$WPROJ" "$CS"
eq "claude: trust seeded inside the sandbox home only" \
  "$(jq -r --arg p "$WPROJ" '.projects[$p].hasTrustDialogAccepted' "$DEST_A/.claude.json")" "true"
check "claude: installed transcript is 0600" test "$(mode_of "$INST")" = 600
check "claude: no install temporary left" bash -c '! find "$1" -name ".rw-install.*" -o -name ".rw-materialize-*" | grep -q .' _ "$DEST_A"
eq "claude: the real laptop ~/.claude.json is still untouched" "$(cksum <"$LHOME/.claude.json")" "$LCJ_SUM"
check "claude: nothing written under the real laptop provider store" test ! -e "$LHOME/.claude/projects/-home-w-Developer-proj"

DEST_P="$SANDBOX/dest-pi"
mkdir -p "$DEST_P"
PWPROJ="/home/w/Developer/pi-proj"
# A newer, unrelated session already sits in the destination project dir.
OTHERD="$DEST_P/.pi/agent/sessions/--home-w-Developer-pi-proj--"
mkdir -p "$OTHERD"
printf '{"type":"session","id":"zzother","timestamp":"2026-12-31T00:00:00.000Z","cwd":"%s"}\n' "$PWPROJ" >"$OTHERD/2026-12-31T00-00-00-000Z_zzother.jsonl"
out="$(auth_rw materialize-conversation "$PT" --dest-home "$DEST_P" --dest-path "$PWPROJ")"
PINST="$OTHERD/$PNAME"
eq "materialize pi: installed line (the exact recorded file name)" "$(sed -n 1p <<<"$out")" "installed: $PINST"
check "pi: the exact session file installed" test -f "$PINST"
eq "pi: header cwd rewritten" "$(head -n1 "$PINST" | jq -r .cwd)" "$PWPROJ"
eq "pi: header id kept" "$(head -n1 "$PINST" | jq -r .id)" "$PS"
check "pi: every other line byte for byte" cmp -s <(tail -n +2 "$PINST") <(tail -n +2 "$PFILE")
check "pi: resume-cmd names the destination path" bash -c '[[ "$1" == *"cd $2 && pif --session"* ]]' _ "$(sed -n 2p <<<"$out")" "$PWPROJ"
resolve_cmd="$(sed -n 2p <<<"$out")"
resolve_cmd="${resolve_cmd#resume: }"
show_arg=' && printf "%s\n" '
resolve_cmd="${resolve_cmd//cd $PWPROJ/cd /}" # the destination path need not exist here
got="$(cd "$SANDBOX" && HOME="$DEST_P" bash -c "${resolve_cmd/ && pif --session /$show_arg}" 2>/dev/null)"
check "pi: resume resolves this session, not the newer one" bash -c '[[ "$1" == *"_$2.jsonl" ]]' _ "$got" "$PS"
check "pi: installed transcript is 0600" test "$(mode_of "$PINST")" = 600
check "pi: no .claude.json in the pi sandbox home" test ! -e "$DEST_P/.claude.json"

# The laptop has no local generation yet (it only pushed): it pulls first.
check "laptop holds no local generation before materialize" test ! -e "$L_STATE/mirrors/conversations/$CT/current.json"
DEST_L="$SANDBOX/dest-laptop"
mkdir -p "$DEST_L"
out="$(laptop_rw materialize-conversation "$CT" --dest-home "$DEST_L" --dest-path "$LHOME/Developer/elsewhere")"
LSLUG="$(printf '%s' "$LHOME/Developer/elsewhere" | sed 's/[^A-Za-z0-9]/-/g')"
check "laptop materialize pulled the generation first" test -f "$L_STATE/mirrors/conversations/$CT/current.json"
check "laptop materialize installed under the destination slug" test -f "$DEST_L/.claude/projects/$LSLUG/$CS.jsonl"
eq "laptop materialize: cwd rewritten" "$(jq -r 'select(has("cwd")) | .cwd' "$DEST_L/.claude/projects/$LSLUG/$CS.jsonl" | sort -u)" "$LHOME/Developer/elsewhere"
eq "laptop pull reported the copy complete on the authority" \
  "$(jq -c '.latest_conversation_generation.complete_hosts' "$A_DIR/threads/$CT.json")" '["fakeworker","laptop"]'

# --- refusals -------------------------------------------------------------------------
out="$(laptop_rw materialize-conversation "$CT" --dest-home "$LHOME" --dest-path "$WPROJ" 2>&1)"
rc=$?
check "the invoking user's home is refused as dest-home" test "$rc" -ne 0
check "the refusal says why" bash -c '[[ "$1" == *"real home"* ]]' _ "$out"
check "refused: nothing installed under the real home" test ! -e "$LHOME/.claude/projects/-home-w-Developer-proj"
out="$(auth_rw materialize-conversation "$CT" --dest-home "$AHOME" --dest-path "$WPROJ" 2>&1)"
check "the authority's home is refused as dest-home" test "$?" -ne 0
out="$(laptop_rw materialize-conversation "$CT" --dest-path "$WPROJ" 2>&1)"
check "dest-home is required" test "$?" -eq 64
out="$(laptop_rw materialize-conversation "$CT" --dest-home "$SANDBOX/no-such-dir" --dest-path "$WPROJ" 2>&1)"
check "dest-home must exist" test "$?" -eq 64
out="$(laptop_rw materialize-conversation "$CT" --dest-home "$DEST_A" --dest-path "relative/path" 2>&1)"
check "dest-path must be absolute" test "$?" -eq 64
out="$(laptop_rw materialize-conversation "$OLD3" --dest-home "$DEST_A" --dest-path "$WPROJ" 2>&1)"
check "a thread with no generation cannot be materialized" test "$?" -ne 0
link="$SANDBOX/home-link"
ln -s "$LHOME" "$link"
out="$(laptop_rw materialize-conversation "$CT" --dest-home "$link" --dest-path "$WPROJ" 2>&1)"
check "a symlink to the real home is refused too" test "$?" -ne 0

# === 5. adapter install is atomic ===================================================
CL="$RW_PLUGIN/libexec/adapters/claude"
PI="$RW_PLUGIN/libexec/adapters/pi"
BADHOME="$SANDBOX/bad-home"
mkdir -p "$BADHOME"
bad="$SANDBOX/bad-snap"
mkdir -p "$bad"
printf '{"type":"user","cwd":"/old","message":"ok"}\n{"type":"user","cwd":"/old","message":"trunc' >"$bad/session.jsonl"
echo '{"provider":"claude","session_id":"bad-1"}' >"$bad/manifest.json"
HOME="$BADHOME" "$CL" install --snapshot "$bad" --dest-path /home/w/x >/dev/null 2>&1
check "claude: a corrupt snapshot fails the install" test "$?" -ne 0
check "claude: nothing placed, no trust seeded, no temporary" bash -c '[ ! -e "$1/.claude.json" ] && ! find "$1/.claude" -type f 2>/dev/null | grep -q .' _ "$BADHOME"
good="$SANDBOX/good-snap"
mkdir -p "$good"
printf '{"type":"user","cwd":"/old","message":"ok"}\n' >"$good/session.jsonl"
echo '{"provider":"claude","session_id":"bad-1"}' >"$good/manifest.json"
HOME="$BADHOME" "$CL" install --snapshot "$good" --dest-path /home/w/x >/dev/null 2>&1
before="$(cksum <"$BADHOME/.claude/projects/-home-w-x/bad-1.jsonl")"
HOME="$BADHOME" "$CL" install --snapshot "$bad" --dest-path /home/w/x >/dev/null 2>&1
eq "claude: a failed install leaves the previous transcript intact" "$(cksum <"$BADHOME/.claude/projects/-home-w-x/bad-1.jsonl")" "$before"
check "claude: no .rw-install temporary after success or failure" bash -c '! find "$1" -name ".rw-install.*" | grep -q .' _ "$BADHOME"
echo '{"provider":"claude","session_id":"../escape"}' >"$good/manifest.json"
HOME="$BADHOME" "$CL" install --snapshot "$good" --dest-path /home/w/x >/dev/null 2>&1
check "claude: an unsafe session id is refused" test "$?" -ne 0
# Over ssh the worker side is atomic as well.
echo '{"provider":"claude","session_id":"bad-2"}' >"$good/manifest.json"
"$CL" install --snapshot "$good" --dest-path "$AHOME/Developer/atomic" --worker fakeworker >/dev/null 2>&1
check "claude over ssh: installed, private, no temporary" bash -c '
  f="$(ls "$1"/.claude/projects/*/bad-2.jsonl)"; [ "$(stat -f %Lp "$f")" = 600 ] && ! find "$1/.claude" -name ".rw-install.*" | grep -q .' _ "$AHOME"
# pi: the manifest must name the very session in the header.
pgood="$SANDBOX/pi-snap"
mkdir -p "$pgood"
printf '{"type":"session","id":"pid-a","timestamp":"2026-11-01T10:00:00.000Z","cwd":"/old"}\n{"n":1}\n' >"$pgood/session.jsonl"
echo '{"provider":"pi","session_id":"pid-b"}' >"$pgood/manifest.json"
HOME="$BADHOME" "$PI" install --snapshot "$pgood" --dest-path /home/w/p >/dev/null 2>&1
check "pi: a manifest naming another session is refused" test "$?" -ne 0
check "pi: nothing placed for the refused install" bash -c '! find "$1/.pi" -type f 2>/dev/null | grep -q .' _ "$BADHOME"
echo '{"provider":"pi","session_id":"pid-a","provider_file":"2026-11-01T10-00-00-000Z_pid-a.jsonl"}' >"$pgood/manifest.json"
HOME="$BADHOME" "$PI" install --snapshot "$pgood" --dest-path /home/w/p >/dev/null 2>&1
check "pi: the recorded file name is installed" test -f "$BADHOME/.pi/agent/sessions/--home-w-p--/2026-11-01T10-00-00-000Z_pid-a.jsonl"
echo '{"provider":"pi","session_id":"pid-a","provider_file":"someone-elses_pid-z.jsonl"}' >"$pgood/manifest.json"
HOME="$BADHOME" "$PI" install --snapshot "$pgood" --dest-path /home/w/q >/dev/null 2>&1
check "pi: a recorded name that carries another id is ignored" test -f "$BADHOME/.pi/agent/sessions/--home-w-q--/2026-11-01T10-00-00-000Z_pid-a.jsonl"

finish
