#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
# Thread mirroring P2 core: immutable generation promotion, authority
# registration under the epoch check, push and pull over the fake ssh,
# rejection of stale payloads, crash recovery (mirror_store.py and
# mirror_transport.py). Conversation-kind generations with a one-file
# payload stand in for every kind.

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
p2_install_fakes

DRIVER="$RW_TEST_DIR/gen_core_driver.py"
laptop_drv() { /usr/bin/python3 "$DRIVER" "$@"; }
auth_drv() {
  (export HOME="$FAKE_WORKER_HOME" RW_THREADS_HOST=fakeworker
    unset XDG_STATE_HOME THREAD_MIRROR_STATE_DIR
    /usr/bin/python3 "$DRIVER" "$@")
}
field() { jq -r "$1"; }

# A laptop-controlled thread (created by its bind, epoch 1).
SID="sess-core-1"
res="$(ingest_auth "$(evt_json bind laptop claude "$SID" "")")"
TID="$(field .thread_id <<<"$res")"
check "setup: thread created" test -n "$TID"
THREAD="$A_DIR/threads/$TID.json"
journal_before="$(journal_count)"

# --- push from the controller -------------------------------------------------
out="$(laptop_drv push "$TID" 1 "$SID" first)"
eq "push: promoted on the authority" "$(field .result <<<"$out")" "promoted"
G1="$(field .generation_id <<<"$out")"
CONV="$A_STATE/mirrors/conversations/$TID"
eq "push: current.json names the generation" "$(jq -r .generation_id "$CONV/current.json")" "$G1"
check "push: generation directory holds payload and record" \
  test -f "$CONV/generations/$G1/session.jsonl" -a -f "$CONV/generations/$G1/generation.json"
eq "push: thread pointer set" "$(jq -r .latest_conversation_generation.generation_id "$THREAD")" "$G1"
eq "push: complete_hosts is the authority" "$(jq -c .latest_conversation_generation.complete_hosts "$THREAD")" '["fakeworker"]'
eq "push: mirror index current" "$(jq -r .current "$A_DIR/mirror-index/conversations/$TID.json")" "$G1"
check "push: staging left empty" bash -c '[ -z "$(ls -A "$1" 2>/dev/null)" ]' _ "$A_STATE/mirrors/staging"
check "push: authority mirror state is private" p2_assert_private "$A_STATE/mirrors"
eq "push: no journal event, no watcher wake" "$(journal_count)" "$journal_before"

# --- stale epoch: retained under rejected/, never current ---------------------
out="$(laptop_drv push "$TID" 0 "$SID" stale)"
eq "stale epoch: rejected" "$(field .result <<<"$out")" "rejected"
eq "stale epoch: reason" "$(field .detail <<<"$out")" "stale_epoch"
eq "stale epoch: current unchanged" "$(jq -r .generation_id "$CONV/current.json")" "$G1"
check "stale epoch: payload kept under rejected/" bash -c 'ls "$1"/rejected | grep -q stale_epoch' _ "$CONV"
eq "stale epoch: index records the rejection" \
  "$(jq -r '.rejected[-1].reason' "$A_DIR/mirror-index/conversations/$TID.json")" "stale_epoch"

# --- unreachable authority: nothing changes, nothing lost ---------------------
p2_ssh_down
out="$(laptop_drv push "$TID" 1 "$SID" offline)"
eq "ssh down: push reports unreachable" "$(field .result <<<"$out")" "unreachable"
p2_ssh_up
eq "ssh down: current unchanged" "$(jq -r .generation_id "$CONV/current.json")" "$G1"

# --- killed during promotion: the previous generation stays current -----------
for point in conversation.rename conversation.pointer; do
  (export RW_THREADS_FAULT="$point"; laptop_drv push "$TID" 1 "$SID" "killed-$point" >/dev/null 2>&1)
  cur="$(jq -r .generation_id "$CONV/current.json")"
  check "kill at $point: current.json still names a complete generation" \
    test -f "$CONV/generations/$cur/generation.json"
  out="$(auth_rw reconcile-mirrors)"
  check "kill at $point: reconcile leaves current consistent with the index" bash -c \
    '[ "$(jq -r .generation_id "$1/current.json")" = "$(jq -r .current "$2")" ]' _ "$CONV" "$A_DIR/mirror-index/conversations/$TID.json"
  check "kill at $point: no staging left after reconcile" bash -c '[ -z "$(ls -A "$1" 2>/dev/null)" ]' _ "$A_STATE/mirrors/staging"
  check "kill at $point: every generation directory is registered" bash -c '
    for g in "$1"/generations/*; do jq -e --arg g "$(basename "$g")" ".generations[\$g]" "$2" >/dev/null || exit 1; done' \
    _ "$CONV" "$A_DIR/mirror-index/conversations/$TID.json"
done

# --- shadow takeover: the old controller can no longer promote -----------------
ingest_auth "$(evt_json bind fakeworker claude "$SID" "")" >/dev/null
eq "takeover: epoch 2, controller fakeworker" "$(jq -c '[.controller,.control_epoch]' "$THREAD")" '["fakeworker",2]'
cur_before="$(jq -r .generation_id "$CONV/current.json")"
out="$(laptop_drv push "$TID" 1 "$SID" old-controller)"
eq "old controller: rejected" "$(field .result <<<"$out")" "rejected"
eq "old controller: reason" "$(field .detail <<<"$out")" "not_controller"
eq "old controller: current unchanged" "$(jq -r .generation_id "$CONV/current.json")" "$cur_before"

# --- authority-owned generation, pulled by the laptop --------------------------
out="$(auth_drv push "$TID" 2 "$SID" authority-side)"
eq "authority-local promotion" "$(field .result <<<"$out")" "promoted"
G2="$(field .generation_id <<<"$out")"
out="$(laptop_drv pull "$TID")"
eq "pull: promoted on the laptop" "$(field .result <<<"$out")" "promoted"
LCONV="$L_STATE/mirrors/conversations/$TID"
eq "pull: laptop current.json" "$(jq -r .generation_id "$LCONV/current.json")" "$G2"
check "pull: payload identical" cmp -s "$LCONV/generations/$G2/session.jsonl" "$CONV/generations/$G2/session.jsonl"
eq "pull: complete_hosts gains laptop" "$(jq -c .latest_conversation_generation.complete_hosts "$THREAD")" '["fakeworker","laptop"]'
check "pull: laptop mirror state is private" p2_assert_private "$L_STATE/mirrors"
out="$(laptop_drv pull "$TID")"
eq "pull again: already current" "$(field .result <<<"$out")" "current"
eq "no journal event from any generation commit" "$(journal_count)" "$journal_before"

# --- the receiver refuses unsafe archives --------------------------------------
mkdir -p "$SANDBOX/evil" && ln -s /etc/passwd "$SANDBOX/evil/link"
out="$(tar -C "$SANDBOX/evil" -cf - link | auth_rw receive-generation --kind conversation)"
eq "receive: archive with a symlink rejected" "$(field .result <<<"$out")" "rejected"
out="$(/usr/bin/python3 -c '
import io, sys, tarfile
buf = io.BytesIO()
with tarfile.open(fileobj=buf, mode="w") as tf:
    ti = tarfile.TarInfo("../escape"); data = b"x"; ti.size = 1; tf.addfile(ti, io.BytesIO(data))
sys.stdout.buffer.write(buf.getvalue())' | auth_rw receive-generation --kind conversation)"
eq "receive: archive escaping staging rejected" "$(field .result <<<"$out")" "rejected"
check "receive: nothing escaped the staging directory" test ! -e "$A_STATE/mirrors/escape"
check "receive: no staging left behind" bash -c '[ -z "$(ls -A "$1" 2>/dev/null)" ]' _ "$A_STATE/mirrors/staging"

finish
