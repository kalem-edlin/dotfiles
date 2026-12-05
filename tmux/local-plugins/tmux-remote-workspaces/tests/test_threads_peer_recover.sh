#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
# shellcheck disable=SC2016 # jq programs are single-quoted
# Peer topology, W5 (B23): returning-owner recovery. A take preserves
# differing content at the destination (a sibling copy for a plain root, a
# refs/rw-recovery ref for a git root) and proceeds; a report-only forced take
# preserves nothing; a losing owner that comes back with a changed tree or
# transcript records and preserves both; nothing is ever deleted. Simulated
# peers (threads_peer_lib.sh), fake ssh and tmux.

set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
rw_test_sandbox
# shellcheck source=threads_lib.sh
source "$RW_TEST_DIR/threads_lib.sh"
# shellcheck source=threads_p2_lib.sh
source "$RW_TEST_DIR/threads_p2_lib.sh"
# shellcheck source=threads_peer_lib.sh
source "$RW_TEST_DIR/threads_peer_lib.sh"

trap 'rm -rf "$SANDBOX" 2>/dev/null || { sleep 1; rm -rf "$SANDBOX"; }' EXIT

jqok() { jq -e "$@" >/dev/null; }

PA="$(peer_id pa)"
PB="$(peer_id pb)"
PC="$(peer_id pc)"
peer_setup
peer_init_all
: >"$FAKE_TMUX_LOG"

# mkthread <alias> <session> <home-relative root> <status> [git]
# A claude thread bound at that peer, with a transcript and a root with files.
# Sets TID, TROOT (absolute) and TRANS.
mkthread() {
  local a="$1" sid="$2" rel="$3" status="$4" kind="${5:-plain}" home slug extra
  home="$(peer_home "$a")"
  TROOT="$home/$rel"
  mkdir -p "$TROOT/src"
  slug="$(printf '%s' "$TROOT" | sed 's/[^A-Za-z0-9]/-/g')"
  mkdir -p "$home/.claude/projects/$slug"
  TRANS="$home/.claude/projects/$slug/$sid.jsonl"
  printf '{"type":"user","cwd":"%s","sessionId":"%s","message":{"content":"hello"}}\n' "$TROOT" "$sid" >"$TRANS"
  printf 'main of %s\n' "$rel" >"$TROOT/src/main.txt"
  if [ "$kind" = git ]; then
    git -C "$TROOT" init -q && git -C "$TROOT" add -A &&
      git -C "$TROOT" -c user.name=t -c user.email=t@t commit -q -m first
  fi
  extra="{\"root\":\"$rel\",\"transcript_path\":\"$TRANS\"}"
  pingest "$a" "$(evt_json bind "$a" claude "$sid" "" "" "$extra")" >/dev/null
  pevent "$a" status claude "$sid" "$status" "" >/dev/null
  TID="$(ptid "$a" claude "$sid")"
}
tfile() { printf '%s/threads/%s.json' "$(peer_dir "$1")" "$2"; }
# recs <alias> -- the recovery record files of a host
recs() { ls "$(peer_dir "$1")"/recovery/*.json 2>/dev/null; }
nrecs() { recs "$1" | grep -c . || true; }

# ===========================================================================
# winner side, plain root: differing content at the destination is preserved
# ===========================================================================
mkthread pa 6aaaaaaa-0001-4000-8000-000000000001 work/plain awaiting
T1="$TID"
R1="$(jq -r .root_id "$(tfile pa "$T1")")"
prw pa peer-loop --once >/dev/null
DEST="$(peer_home pb)/work/plain"
mkdir -p "$DEST" && printf 'stranger\n' >"$DEST/stranger.txt"
prw pa take "$T1" --to pb >"$SANDBOX/o" 2>"$SANDBOX/err"
eq "take into a differing plain root proceeds: exit 0" "$?" "0"
check "...pb's root is now the checkpoint tree" test "$(cat "$DEST/src/main.txt")" = "main of work/plain" -a ! -e "$DEST/stranger.txt"
SIB="$(ls -d "$DEST".rw-recovery-* 2>/dev/null | head -1)"
check "...the old content is the sibling <root>.rw-recovery-<id>" test -n "$SIB" -a "$(cat "$SIB/stranger.txt")" = "stranger"
RID1="${SIB##*.rw-recovery-}"
check "...with a record naming the root, base checkpoint and fingerprints" jqok --arg id "$RID1" --arg r "$R1" --arg p "$SIB" '
  .recovery_id == $id and .side == "winner" and .root_id == $r and .preserved == {mode: "sibling", path: $p}
  and (.fingerprints.live.tree_hash | length == 64) and (.claims.root.owner_host_id | length > 0)' "$(peer_dir pb)/recovery/$RID1.json"
check "pb's roots view lists the record" jqok --arg id "$RID1" '.roots[] | select(.root == "work/plain") | .recovery[0].recovery_id == $id' <<<"$(prw pb roots --json)"

# ===========================================================================
# a forced take without --force only reports: nothing is preserved
# ===========================================================================
mkthread pa 6aaaaaaa-0002-4000-8000-000000000002 work/gitp awaiting git
T2="$TID"
R2="$(jq -r .root_id "$(tfile pa "$T2")")"
prw pa peer-loop --once >/dev/null
GDEST="$(peer_home pb)/work/gitp"
mkdir -p "$GDEST" && git -C "$GDEST" init -q && printf 'tracked\n' >"$GDEST/a.txt" &&
  git -C "$GDEST" add -A && git -C "$GDEST" -c user.name=t -c user.email=t@t commit -q -m other &&
  printf 'untracked\n' >"$GDEST/b.txt"
NB="$(nrecs pb)"
pnet_down pa
prw pb take "$T2" >"$SANDBOX/o" 2>/dev/null
eq "report-only forced take over a differing root: exit 2" "$?" "2"
check "...printed the report" jqok '.owner_reachable == false' "$SANDBOX/o"
eq "...preserved nothing" "$(nrecs pb)" "$NB"
check "...and moved nothing" test -e "$GDEST/b.txt" -a ! -e "$GDEST.rw-recovery-x"

# ===========================================================================
# winner side, git root: the recovery ref; and the loser comes back changed
# ===========================================================================
prw pb take "$T2" --force >"$SANDBOX/o" 2>"$SANDBOX/err"
eq "forced take into a differing git root proceeds: exit 0" "$?" "0"
check "...pb has the checkpoint tree" test "$(cat "$GDEST/src/main.txt")" = "main of work/gitp" -a ! -e "$GDEST/a.txt"
REF="$(git -C "$GDEST" for-each-ref --format='%(refname)' "refs/rw-recovery/$T2/" | head -1)"
check "...the repository has refs/rw-recovery/<thread>/<id>" test -n "$REF"
check "...the ref holds the old tracked and untracked files" bash -c '[ "$(git -C "$1" show "$2:a.txt")" = tracked ] && [ "$(git -C "$1" show "$2:b.txt")" = untracked ]' _ "$GDEST" "$REF"
RID2="${REF##*/}"
check "...and a winner record points at it" jqok --arg ref "$REF" '.preserved.ref == $ref and .side == "winner" and .thread_id != null' "$(peer_dir pb)/recovery/$RID2.json"

# pa, partitioned and still the stale owner, kept working: tree and transcript change
printf 'edited while away\n' >"$TROOT/src/main.txt"
printf 'new file\n' >"$TROOT/extra.txt"
printf '{"type":"user","cwd":"x","message":{"content":"typed while away"}}\n' >>"$TRANS"
jq -c '.local = {"pane": "%88"}' "$(tfile pa "$T2")" >"$SANDBOX/t.json" && cp "$SANDBOX/t.json" "$(tfile pa "$T2")"
: >"$FAKE_TMUX_LOG"
pnet_up pa
psync_all
prw pa peer-loop --once >/dev/null
eq "the returning owner wrote exactly one loser record" "$(grep -l '"side":"loser"' $(recs pa) 2>/dev/null | wc -l | tr -d ' ')" "1"
LREC="$(grep -l '"side":"loser"' $(recs pa))"
check "...naming both claims, the base checkpoint and tree and transcript as differing" jqok --arg t "$T2" '
  .thread_id == $t and .claims.lost.control_epoch == 1 and .claims.winner.control_epoch == 2
  and (.base_checkpoint | length > 0) and (.fingerprints.differing | index("tree_hash") != null and index("transcript_fingerprint") != null)' "$LREC"
check "...it stopped the stale provider" grep -q -- "kill-pane -t %88" "$FAKE_TMUX_LOG"
LREF="$(jq -r .preserved.ref "$LREC")"
check "...the ref in pa's repository holds the edit and the new file" bash -c '[ "$(git -C "$1" show "$2:src/main.txt")" = "edited while away" ] && [ "$(git -C "$1" show "$2:extra.txt")" = "new file" ]' _ "$TROOT" "$LREF"
check "...the transcript copy holds the typed line" grep -q "typed while away" "$(peer_dir pa)/recovery/$(jq -r .recovery_id "$LREC")/session.jsonl"
check "show lists the recovery record" jqok '.recovery | length == 1' <<<"$(prw pa show "$T2" --json)"

# ===========================================================================
# nothing is deleted
# ===========================================================================
prw pa peer-loop --once >/dev/null
psync_all
eq "later passes add no record at pa" "$(nrecs pa)" "1"
check "the plain sibling, its record and the winner's ref and bundle all remain" bash -c '[ -f "$1/stranger.txt" ] && [ -f "$2" ] && git -C "$3" rev-parse -q --verify "$4" >/dev/null && [ -s "$5/recovery/$6.bundle" ]' _ \
  "$SIB" "$(peer_dir pb)/recovery/$RID1.json" "$GDEST" "$REF" "$(peer_dir pb)" "$RID2"

finish
