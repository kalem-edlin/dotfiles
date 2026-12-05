#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
# shellcheck disable=SC2016 # jq programs are single-quoted
# Peer topology, W4 part 2 (B20, B22): paired checkpoints for threads, the
# clean take of a reachable owner, the forced take of an unreachable one with
# its exposure report, the working guard, claim convergence after competing
# takes, and the rule that a take never overwrites differing content. Three
# simulated peers, an observer and a client (threads_peer_lib.sh): fake ssh,
# a recording fake tmux ($RW_THREADS_TMUX_BIN), no claude or pi, no network.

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

# tmux_calls -- the recorded fake-tmux calls (all hosts share one log).
tmux_calls() { cat "$FAKE_TMUX_LOG"; }

# mkthread <alias> <session> <home-relative root> <status> [message]
# A claude thread bound at that peer, with a transcript and a root with files.
# Sets TID and TROOT (absolute) and TRANS.
mkthread() {
  local a="$1" sid="$2" rel="$3" status="$4" msg="${5:-}" home slug extra
  home="$(peer_home "$a")"
  TROOT="$home/$rel"
  mkdir -p "$TROOT/src"
  slug="$(printf '%s' "$TROOT" | sed 's/[^A-Za-z0-9]/-/g')"
  mkdir -p "$home/.claude/projects/$slug"
  TRANS="$home/.claude/projects/$slug/$sid.jsonl"
  printf '{"type":"user","cwd":"%s","sessionId":"%s","message":{"content":"hello"}}\n' "$TROOT" "$sid" >"$TRANS"
  printf '{"type":"assistant","cwd":"%s","sessionId":"%s","message":{"content":[{"type":"text","text":"first answer"}]}}\n' "$TROOT" "$sid" >>"$TRANS"
  printf 'main of %s\n' "$rel" >"$TROOT/src/main.txt"
  printf '#!/bin/sh\n' >"$TROOT/run.sh"
  chmod 755 "$TROOT/run.sh"
  extra="{\"root\":\"$rel\",\"transcript_path\":\"$TRANS\"}" # (bash 3.2: no commas in nested quotes)
  pingest "$a" "$(evt_json bind "$a" claude "$sid" "" "" "$extra")" >/dev/null
  pevent "$a" status claude "$sid" "$status" "$msg" >/dev/null
  TID="$(ptid "$a" claude "$sid")"
}
tfile() { printf '%s/threads/%s.json' "$(peer_dir "$1")" "$2"; }
cfile() { printf '%s/root-claims/%s.json' "$(peer_dir "$1")" "$2"; }
# the newest checkpoint record of a key at a host
newest_cp() { ls -d "$(peer_dir "$1")/checkpoints/$2"/*.json 2>/dev/null | tail -1; }
claims_are() { # <alias> <tid> <rid> <epoch> <owner id> -- thread and root claim at that host
  jq -e --argjson e "$4" --arg o "$5" '.control_epoch == $e and .owner_host_id == $o' "$(tfile "$1" "$2")" >/dev/null &&
    jq -e --argjson e "$4" --arg o "$5" '.root_epoch == $e and .owner_host_id == $o' "$(cfile "$1" "$3")" >/dev/null
}
tree_sig() {
  /usr/bin/python3 - "$1" <<'PY'
import hashlib, os, sys
root = sys.argv[1]
rows = []
for dp, dn, fn in os.walk(root):
    dn[:] = sorted(d for d in dn if d != ".git")
    for n in sorted(fn):
        p = os.path.join(dp, n)
        h = hashlib.sha256(open(p, "rb").read()).hexdigest()[:16]
        rows.append("%s %s %s" % (os.path.relpath(p, root), "x" if os.stat(p).st_mode & 0o111 else "-", h))
print("\n".join(sorted(rows)))
PY
}
iso_in() { /usr/bin/python3 -c 'import sys, datetime; print((datetime.datetime.utcnow() + datetime.timedelta(seconds=float(sys.argv[1]))).strftime("%Y-%m-%dT%H:%M:%S.000Z"))' "$1"; }

# ===========================================================================
# B20: a thread's checkpoint pairs source and conversation under the same claims
# ===========================================================================
mkthread pa 5aaaaaaa-0001-4000-8000-000000000001 work/proj1 awaiting "all done here"
T1="$TID"
R1="$(jq -r .root_id "$(tfile pa "$T1")")"
# W2 records the provider pane in the thread's local object (fixture).
jq -c '.local = {"pane": "%77"}' "$(tfile pa "$T1")" >"$SANDBOX/t.json" && cp "$SANDBOX/t.json" "$(tfile pa "$T1")"
out="$(prw pa peer-loop --once)"
check "the pass captured conversation and source and made a checkpoint" jqok --arg t "$T1" '.heavy.threads[$t].conversation == "promoted" and .heavy.threads[$t].source == "promoted" and .heavy.threads[$t].checkpoint_result == "created"' <<<"$out"
CP1="$(newest_cp pa "$T1")"
check "checkpoint: key, ids, fingerprints and both claims" jqok --arg t "$T1" --arg r "$R1" --arg a "$PA" '
  .key == $t and .thread_id == $t and .root_id == $r and (.source_generation_id | length > 0) and (.conversation_generation_id | length > 0)
  and (.tree_hash | test("^[0-9a-f]{64}$")) and (.source_fingerprint | test("^[0-9a-f]{64}$")) and (.transcript_fingerprint | test("^[0-9a-f]{64}$"))
  and .thread_claim == {control_epoch: 1, owner_host_id: $a} and .root_claim == {root_epoch: 1, owner_host_id: $a, thread_id: $t}' "$CP1"
check "holders: pa, pb and pc (each after validating both payloads)" jqok --arg a "$PA" --arg b "$PB" --arg c "$PC" '.holders == ([$a,$b,$c] | sort)' "$CP1"
check "the transcript fingerprint is the conversation generation's content fingerprint" jqok --argjson g "$(cat "$(peer_state pa)/mirrors/conversations/$T1/generations/$(jq -r .conversation_generation_id "$CP1")/generation.json")" '.transcript_fingerprint == $g.content_fingerprint' "$CP1"
for a in pb pc; do
  check "$a holds both generations of the checkpoint" bash -c '[ -s "$1/mirrors/conversations/$3/generations/$4/generation.json" ] && [ -s "$1/mirrors/roots/$2/generations/$5/generation.json" ]' _ \
    "$(peer_state "$a")" "$R1" "$T1" "$(jq -r .conversation_generation_id "$CP1")" "$(jq -r .source_generation_id "$CP1")"
done
check "the observer got neither payload nor checkpoint" bash -c '[ ! -e "$1/checkpoints" ] && [ ! -e "$2/mirrors" ]' _ "$(peer_dir ob)" "$(peer_state ob)"
eq "a second pass with nothing changed makes no new checkpoint" "$(prw pa peer-loop --once >/dev/null; ls "$(peer_dir pa)/checkpoints/$T1" | wc -l | tr -d ' ')" "1"

# ===========================================================================
# B22: clean take pa -> pb
# ===========================================================================
prw pa take "$T1" --to nobody >/dev/null 2>&1
eq "take --to an alias outside the roster exits 1" "$?" "1"
prw pa take "$T1" --to ob >/dev/null 2>&1
eq "take --to an observer exits 1" "$?" "1"
prw cl take "$(new_uuid)" --to pb >/dev/null 2>&1 </dev/null
eq "a client holds no threads: an unknown thread is 44, not a role refusal" "$?" "44"
: >"$FAKE_TMUX_LOG"
out="$(prw pa take "$T1" --to pb)"
rc=$?
eq "clean take pa -> pb (relayed to the destination): exit 0" "$rc" "0"
check "...reports taken, clean" jqok '.result == "taken" and .mode == "clean" and .owner == "pb" and .control_epoch == 2 and .root_epoch == 2' <<<"$out"
for a in pa pb pc; do
  check "$a agrees: thread and root claims are (2, pb)" claims_are "$a" "$T1" "$R1" 2 "$PB"
done
check "the root claim names the thread" jqok --arg t "$T1" '.thread_id == $t' "$(cfile pb "$R1")"
check "pb materialized the tree exactly (content, exec bit)" test "$(tree_sig "$(peer_home pa)/work/proj1")" = "$(tree_sig "$(peer_home pb)/work/proj1")"
check "pb installed the transcript for its own path" grep -q "\"cwd\":\"$(peer_home pb)/work/proj1\"" "$(peer_home pb)/.claude/projects/$(printf '%s' "$(peer_home pb)/work/proj1" | sed 's/[^A-Za-z0-9]/-/g')/5aaaaaaa-0001-4000-8000-000000000001.jsonl"
check "the old owner stopped its provider pane" grep -q -- "kill-pane -t %77" "$FAKE_TMUX_LOG"
SESS="rwt-${T1:0:8}"
check "the destination resumed in a detached session rwt-<8> in the root" grep -q -- "new-session -d -s $SESS -c $(peer_home pb)/work/proj1" "$FAKE_TMUX_LOG"
check "...with the thread's environment" bash -c 'l="$(grep -- "new-session -d -s $1" "$2")"; case "$l" in *THREAD_MIRROR_STATE_DIR=*pb/home/state*TMUX_REMOTE_WORKSPACES_CONFIG=*RW_THREADS_PLUGIN_DIR=*RW_THREADS_THREAD_ID='"$T1"'*) exit 0;; esac; exit 1' _ "$SESS" "$FAKE_TMUX_LOG"
check "...and typed the adapter's resume command (claudef --resume <session>)" grep -q -- "send-keys -t $SESS -l cd .*claudef --resume 5aaaaaaa-0001-4000-8000-000000000001" "$FAKE_TMUX_LOG"
check "pb recorded the pane in the thread's local object, never replicated" jqok --arg s "$SESS" '.local.session == $s and (.local.pane | length > 0)' "$(tfile pb "$T1")"
check "pa's local pane record is gone" jqok '(.local.pane // null) == null' "$(tfile pa "$T1")"
check "local state did not replicate (pc has none)" jqok '(.local // {}) == {}' "$(tfile pc "$T1")"
out="$(pevent pa status claude 5aaaaaaa-0001-4000-8000-000000000001 awaiting "late from the old owner")"
check "the old owner refuses status commits: not_owner" jqok '.result == "rejected" and .reason == "not_owner"' <<<"$out"
out="$(pevent pb status claude 5aaaaaaa-0001-4000-8000-000000000001 working)"
check "the new owner commits" jqok '.result == "committed"' <<<"$out"
pevent pb status claude 5aaaaaaa-0001-4000-8000-000000000001 awaiting "pb is answering" >/dev/null
out="$(prw pb peer-loop --once)"
check "pb's loop checkpoints under its own claims" jqok --arg t "$T1" '.heavy.threads[$t].checkpoint_result == "created"' <<<"$out"
check "...thread claim (2, pb), root claim (2, pb)" jqok --arg b "$PB" '.thread_claim == {control_epoch: 2, owner_host_id: $b} and .root_claim.root_epoch == 2 and .root_claim.owner_host_id == $b' "$(newest_cp pb "$T1")"
check "...and pa holds it (pa is now a destination peer)" jqok --arg a "$PA" '.holders | index($a) != null' "$(newest_cp pa "$T1")"
eq "taking a thread you own: already_owner" "$(prw pb take "$T1" | jq -r .result)" "already_owner"

# ===========================================================================
# B22: forced take of an unreachable owner
# ===========================================================================
mkthread pa 5aaaaaaa-0002-4000-8000-000000000002 work/proj2 awaiting "last words from pa"
T2="$TID"
R2="$(jq -r .root_id "$(tfile pa "$T2")")"
prw pa peer-loop --once >/dev/null
CP2="$(newest_cp pb "$T2")"
CP2ID="$(jq -r .checkpoint_id "$CP2")"
# W3's replicated light state, simulated at pb: a map and a transcript newer than the checkpoint
mkdir -p "$(peer_dir pb)/light/maps" "$(peer_dir pb)/light/transcripts"
MAPAT="$(iso_in 30)"
printf '{"root_id":"%s","owner_host_id":"%s","root_epoch":1,"rev":9,"scanned_at":"%s","tree_hash":"%s","entries":[]}\n' "$R2" "$PA" "$MAPAT" "$(printf 'f%.0s' $(seq 64))" >"$(peer_dir pb)/light/maps/$R2.json"
cp "$TRANS" "$(peer_dir pb)/light/transcripts/$T2.jsonl"
printf '{"type":"user","cwd":"x","message":{"content":"written after the checkpoint"}}\n' >>"$(peer_dir pb)/light/transcripts/$T2.jsonl"
sleep 1
pnet_down pa
prw pb take "$T2" --to pb >"$SANDBOX/o" 2>"$SANDBOX/err"
rc=$?
eq "forced take without --force: exit 2" "$rc" "2"
check "the report has exactly the contract's fields" jqok '(keys | sort) == (["owner","owner_reachable","last_status","last_status_at","last_status_age_seconds","checkpoint_id","checkpoint_at","file_map_newer","file_map_at","transcript_newer"] | sort)' "$SANDBOX/o"
check "...owner pa, unreachable, last status from the replicated journal" jqok '.owner == "pa" and .owner_reachable == false and .last_status == "awaiting" and (.last_status_at | endswith("Z"))' "$SANDBOX/o"
check "...the age is a small non-negative number" jqok '.last_status_age_seconds >= 0 and .last_status_age_seconds < 300' "$SANDBOX/o"
check "...the checkpoint pb holds, with its time" jqok --arg id "$CP2ID" --arg at "$(jq -r .created_at "$CP2")" '.checkpoint_id == $id and .checkpoint_at == $at' "$SANDBOX/o"
check "...the owner's file map is newer than the checkpoint" jqok --arg at "$MAPAT" '.file_map_newer == true and .file_map_at == $at' "$SANDBOX/o"
check "...and so is its transcript" jqok '.transcript_newer == true' "$SANDBOX/o"
check "...nothing moved without --force" claims_are pb "$T2" "$R2" 1 "$PA"
check "...nothing materialized" test ! -e "$(peer_home pb)/work/proj2"
# an older map does not count
printf '{"root_id":"%s","owner_host_id":"%s","root_epoch":1,"rev":3,"scanned_at":"%s","tree_hash":"%s","entries":[]}\n' "$R2" "$PA" "$(jq -r .created_at "$CP2")" "$(jq -r .tree_hash "$CP2")" >"$(peer_dir pb)/light/maps/$R2.json"
cp "$TRANS" "$(peer_dir pb)/light/transcripts/$T2.jsonl"
prw pb take "$T2" >"$SANDBOX/o" 2>/dev/null
check "a map with the checkpoint's tree hash and a transcript equal to it are not newer" jqok '.file_map_newer == false and .transcript_newer == false' "$SANDBOX/o"
rm -rf "$(peer_dir pb)/light"
prw pb take "$T2" >"$SANDBOX/o" 2>"$SANDBOX/err"
check "without W3's light state the unknowns are null, with a note" jqok '.file_map_newer == null and .file_map_at == null and .transcript_newer == null' "$SANDBOX/o"
check "...the note says so on stderr" grep -q "unknown" "$SANDBOX/err"
: >"$FAKE_TMUX_LOG"
out="$(prw pb take "$T2" --force 2>/dev/null)"
rc=$?
eq "--force: exit 0" "$rc" "0"
check "...the report line, then the result" jqok -s '.[0].owner_reachable == false and .[1].result == "taken" and .[1].mode == "forced" and .[1].control_epoch == 2 and .[1].root_epoch == 2' <<<"$out"
check "claims are (max seen + 1, pb) for both" claims_are pb "$T2" "$R2" 2 "$PB"
check "pb materialized the checkpoint tree" test "$(tree_sig "$(peer_home pa)/work/proj2")" = "$(tree_sig "$(peer_home pb)/work/proj2")"
check "pb resumed the provider in rwt-<8>" grep -q -- "new-session -d -s rwt-${T2:0:8}" "$FAKE_TMUX_LOG"
check "pb recorded the pane locally" jqok '(.local.pane | length) > 0' "$(tfile pb "$T2")"
pnet_up pa
psync_all
for a in pa pc; do check "after pa returns and syncs, $a agrees on (2, pb)" claims_are "$a" "$T2" "$R2" 2 "$PB"; done
out="$(pevent pa status claude 5aaaaaaa-0002-4000-8000-000000000002 awaiting "the returning owner")"
check "the returning owner can no longer commit (not_owner)" jqok '.result == "rejected" and .reason == "not_owner"' <<<"$out"

finish
