#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
# shellcheck disable=SC2016 # jq programs are single-quoted
# Peer topology, W4 part 1 (B19-B21): uniform root mirrors and the peer loop.
# A plain folder and a git root with no thread mirror to every peer under
# `peer-loop --once`; checkpoints are paired, replicated and held only after
# validation; a peer that was down is not a holder until the next pass; the
# daemon (peer-up) reacts to a kick; the launcher starts it on peers only.
# Smoke version: plain-root round trip only (git roots, lagging peers, the daemon and
# the launcher were exercised by hand during the build). Three simulated peers, an observer and a client (threads_peer_lib.sh): fake
# ssh, fake tmux, no network.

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

cleanup() {
  local a p
  for a in pa pb pc ob cl; do
    p="$(cat "$(peer_state "$a")/peer-loop/pid" 2>/dev/null)"
    [ -z "$p" ] || kill "$p" 2>/dev/null
  done
  [ -z "${SERVER_PID:-}" ] || kill "$SERVER_PID" 2>/dev/null
  rm -rf "$SANDBOX" 2>/dev/null || { sleep 1; rm -rf "$SANDBOX"; }
}
trap cleanup EXIT

jqok() { jq -e "$@" >/dev/null; }
alive() { kill -0 "$1" 2>/dev/null; }

PA="$(peer_id pa)"
PB="$(peer_id pb)"
PC="$(peer_id pc)"
peer_setup
peer_init_all
export RW_THREADS_MIRROR_COALESCE_SECONDS=0.2

check "py_compile: the W4 modules" /usr/bin/python3 -c '
import sys
for f in sys.argv[1:]:
    compile(open(f).read(), f, "exec")' "$RW_PLUGIN"/libexec/threads/peer_{heavy,take}.py

# tree_sig <dir> -- path, type, exec bit and content hash or link target of every
# entry (directories included), ignoring .git.
tree_sig() {
  /usr/bin/python3 - "$1" <<'PY'
import hashlib, os, sys
root = sys.argv[1]
rows = []
for dp, dn, fn in os.walk(root):
    dn[:] = sorted(d for d in dn if d != ".git")
    for n in sorted(fn) + [d for d in dn if os.path.islink(os.path.join(dp, d))]:
        p = os.path.join(dp, n)
        rel = os.path.relpath(p, root)
        if os.path.islink(p):
            rows.append("%s L %s" % (rel, os.readlink(p)))
        else:
            h = hashlib.sha256(open(p, "rb").read()).hexdigest()[:16]
            rows.append("%s F %s %s" % (rel, "x" if os.stat(p).st_mode & 0o111 else "-", h))
print("\n".join(sorted(rows)))
PY
}
# materialized <alias> <root_id> <dest> -- the peer's current source generation
# rebuilt into a sandbox directory.
materialized() {
  prw "$1" materialize-source "$2" --dest "$3" >/dev/null 2>"$SANDBOX/mat.err"
}

# ===========================================================================
# B21: a plain folder with no thread
# ===========================================================================
HA="$(peer_home pa)"
PLAIN="$HA/work/plain"
mkdir -p "$PLAIN/src/deep/er" "$PLAIN/bin" "$PLAIN/data"
printf 'alpha\n' >"$PLAIN/src/a.txt"
printf 'beta\n' >"$PLAIN/src/deep/er/b.txt"
printf '#!/bin/sh\necho hi\n' >"$PLAIN/bin/run.sh"
chmod 755 "$PLAIN/bin/run.sh"
printf 'to delete\n' >"$PLAIN/data/old.csv"
printf 'keep\n' >"$PLAIN/data/keep.csv"
ln -s src/a.txt "$PLAIN/link-to-a"
ln -s ../data "$PLAIN/src/up-link"

out="$(prw pa roots add "$PLAIN")"
check "roots add: added, plain, epoch 1, owned here" jqok '.result == "added" and .kind == "plain" and .root_epoch == 1 and .owner == "pa" and .root == "work/plain" and .thread_id == null' <<<"$out"
RID="$(jq -r .root_id <<<"$out")"
eq "roots add again is unchanged" "$(prw pa roots add "$PLAIN" | jq -r .result)" "unchanged"
check "the root claim is a thread-less claim of pa" jqok --arg id "$PA" '.owner_host_id == $id and .thread_id == null and .root_epoch == 1' "$(peer_dir pa)/root-claims/$RID.json"
prw pa roots add /tmp >/dev/null 2>"$SANDBOX/err"
eq "roots add refuses a directory outside \$HOME (1)" "$?" "1"
mkdir -p "$HA/Developer/tools/x"
prw pa roots add "$HA/Developer/tools/x" >/dev/null 2>"$SANDBOX/err"
eq "roots add refuses a never_mirror root (7)" "$?" "7"
check "...naming never_mirror" grep -q never_mirror "$SANDBOX/err"
prw ob roots add "$PLAIN" >/dev/null 2>&1
eq "an observer cannot add a root (7)" "$?" "7"
check "an observer can list roots" prw ob roots --json
mkdir -p "$PLAIN/src/deep"
prw pa roots add "$PLAIN/src" >/dev/null 2>"$SANDBOX/err"
eq "a root inside another registered root is refused (1)" "$?" "1"

# before any pass: nothing is takeable
check "roots --json: no checkpoint yet" jqok '.roots[0].latest_checkpoint == null and .roots[0].holders == [] and .roots[0].recovery == []' <<<"$(prw pa roots --json)"

out="$(prw pa peer-loop --once)"
check "peer-loop --once: the root was captured and checkpointed" jqok --arg r "$RID" '.heavy.roots[$r].source == "promoted" and .heavy.roots[$r].checkpoint_result == "created"' <<<"$out"
CPD="$(peer_dir pa)/checkpoints/root-$RID"
check "one checkpoint record exists, 0600 in a 0700 directory" bash -c '[ "$(ls "$1" | wc -l | tr -d " ")" = 1 ]' _ "$CPD"
CPF="$CPD/$(ls "$CPD" | head -1)"
eq "...mode 0600" "$(mode_of "$CPF")" "600"
eq "...directory 0700" "$(mode_of "$CPD")" "700"
check "the checkpoint pairs a source generation with a null conversation" jqok --arg r "$RID" --arg a "$PA" '
  .key == "root-\($r)" and .thread_id == null and .conversation_generation_id == null and .transcript_fingerprint == null
  and (.source_generation_id | test("^[0-9]{20}-[0-9a-f]{8}$")) and (.tree_hash | test("^[0-9a-f]{64}$"))
  and (.source_fingerprint | test("^[0-9a-f]{64}$")) and .thread_claim == null
  and .root_claim == {root_epoch: 1, owner_host_id: $a, thread_id: null}
  and (.checkpoint_id | test("^[0-9]{20}-[0-9a-f]{8}$")) and (.created_at | endswith("Z"))' "$CPF"
check "holders: all three peers, after both payloads validated at each" jqok --arg a "$PA" --arg b "$PB" --arg c "$PC" '.holders == ([$a,$b,$c] | sort)' "$CPF"
for a in pb pc; do
  check "$a holds the same checkpoint record, with itself among the holders" jqok --arg id "$(peer_id $a)" '.holders | index($id) != null' "$(peer_dir $a)/checkpoints/root-$RID/$(basename "$CPF")"
done
check "the observer received no checkpoint and no generation" bash -c '[ ! -e "$1/checkpoints" ] && [ ! -e "$2/mirrors" ]' _ "$(peer_dir ob)" "$(peer_state ob)"

# the plain folder arrives at pb and pc exactly (content, modes, symlinks, nested dirs)
want="$(tree_sig "$PLAIN")"
for a in pb pc; do
  materialized "$a" "$RID" "$SANDBOX/m1-$a"
  eq "$a rebuilds the folder exactly (content, exec bit, symlinks, nested dirs)" "$(tree_sig "$SANDBOX/m1-$a")" "$want"
  check "$a: the symlinks are symlinks" bash -c '[ -L "$1/link-to-a" ] && [ "$(readlink "$1/link-to-a")" = src/a.txt ] && [ -L "$1/src/up-link" ]' _ "$SANDBOX/m1-$a"
  check "$a: the script keeps its exec bit" test -x "$SANDBOX/m1-$a/bin/run.sh"
done
check "roots --json at pb: owner pa, latest checkpoint, three holders, takeable by all three" jqok '
  .roots[0].owner == "pa" and (.roots[0].holders | sort) == ["pa","pb","pc"] and (.roots[0].takeable | sort) == ["pa","pb","pc"]
  and .roots[0].latest_checkpoint.checkpoint_id != null and .roots[0].map_age_seconds == null' <<<"$(prw pb roots --json)"
check "roots (text) names the root and its owner" grep -q "work/plain" <<<"$(prw pb roots)"

# an edit, a deletion and a new file propagate
printf 'alpha changed\n' >"$PLAIN/src/a.txt"
rm "$PLAIN/data/old.csv"
printf 'new\n' >"$PLAIN/src/deep/new.txt"
rm "$PLAIN/src/up-link"
prw pa peer-loop --once >/dev/null
want="$(tree_sig "$PLAIN")"
for a in pb pc; do
  materialized "$a" "$RID" "$SANDBOX/m2-$a"
  eq "$a: the edit, the deletion and the new file arrived" "$(tree_sig "$SANDBOX/m2-$a")" "$want"
  check "$a: the deleted file is gone" test ! -e "$SANDBOX/m2-$a/data/old.csv"
done
eq "two checkpoints now (one per source generation)" "$(ls "$CPD" | wc -l | tr -d ' ')" "2"
prw pa peer-loop --once >/dev/null
eq "an unchanged root writes no new checkpoint" "$(ls "$CPD" | wc -l | tr -d ' ')" "2"
check "...all holders again on the newest" jqok '.roots[0].holders | length == 3' <<<"$(prw pa roots --json)"
check "every pa -> peer generation call carried the membership fingerprint" bash -c '[ "$(awk -F"\t" "\$1 == \"pa\" && \$3 ~ /receive-generation/ && \$3 !~ /--peer-call/" "$1" | wc -l | tr -d " ")" = 0 ] && grep -q receive-generation "$1"' _ "$PEER_ROOT/ssh.log"

finish
