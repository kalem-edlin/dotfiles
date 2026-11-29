#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
# Thread mirroring P2, W2: the first-generation size cap (P2-P11). Logical
# bytes of tracked + untracked + included ignored content, never LFS object
# storage and never excluded paths; the exact top-ten contributor list; the
# `mirror-now --allow-size` confirmation; later generations are never capped.

set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
rw_test_sandbox
# shellcheck source=threads_lib.sh
source "$RW_TEST_DIR/threads_lib.sh"
# shellcheck source=threads_p2_lib.sh
source "$RW_TEST_DIR/threads_p2_lib.sh"
threads_install_wrapper
threads_shadow '"first_generation_cap_bytes": 1000'
p2_install_fakes

DRIVER="$RW_TEST_DIR/mirror_rules_driver.py"
ldrv() { /usr/bin/python3 "$DRIVER" "$@"; }

export RW_THREADS_MIRROR_IGNORE="$SANDBOX/mirror-ignore"
printf '[*]\nnode_modules\n*.bin\n' >"$RW_THREADS_MIRROR_IGNORE"

# bytes <n> <file> -- a file of exactly n bytes.
bytes() { mkdir -p "$(dirname "$2")" && head -c "$1" /dev/zero >"$2"; }

R="$HOME/Developer/big"
p2_git_repo "$R" # base.txt, 5 bytes
printf 'node_modules\n.env\ndist\n' >"$R/.gitignore"
bytes 400 "$R/apps/foo/a.bin"      # tracked, matches the *.bin rule: still counted
bytes 300 "$R/apps/foo/sub/b.bin"  # same two-component group apps/foo
bytes 250 "$R/lib/rea"             # a file at depth 2 is its own contributor
bytes 10 "$R/top.txt"
for i in 01 02 03 04 05 06 07 08 09 10 11 12; do bytes 25 "$R/many/d$i/f"; done
git -C "$R" add .
git -C "$R" commit -qm tracked
bytes 150 "$R/apps/bar/u.bin"      # untracked, matches the rule: counted
printf 'SECRET=123456789012\n' >"$R/.env" # 20 bytes, ignored and included
bytes 5000 "$R/node_modules/x/huge.bin"    # excluded by the rules
bytes 600 "$R/dist/x.bin"                  # ignored by git, excluded by *.bin
bytes 4000 "$R/.git/lfs/objects/aa/bb/obj" # LFS object storage: never counted
GI="$(wc -c <"$R/.gitignore" | tr -d ' ')"
TOTAL=$((700 + 250 + 10 + 300 + 150 + 20 + 5 + GI))
TOP='[{"path":"apps/foo","bytes":700},{"path":"lib/rea","bytes":250},{"path":"apps/bar","bytes":150},{"path":"many/d01","bytes":25},{"path":"many/d02","bytes":25},{"path":"many/d03","bytes":25},{"path":"many/d04","bytes":25},{"path":"many/d05","bytes":25},{"path":"many/d06","bytes":25},{"path":"many/d07","bytes":25}]'

# --- size accounting ------------------------------------------------------------
sz="$(ldrv size "$R")"
eq "size: tracked + untracked + included ignored, no LFS store, no excluded paths" "$(jq -r .bytes <<<"$sz")" "$TOTAL"
eq "size: ten largest contributors, two-component grouping, ties by path" "$(jq -c .contributors <<<"$sz")" "$TOP"

NORULES="$SANDBOX/no-rules"
: >"$NORULES"
total_all="$(RW_THREADS_MIRROR_IGNORE="$NORULES" ldrv size "$R" | jq -r .bytes)"
eq "size: without rules the excluded 5600 bytes would count (LFS still not)" "$total_all" "$((TOTAL + 5600))"

# --- cap_check ---------------------------------------------------------------------
err="$(ldrv cap "$R" 1 0)"
eq "cap: first generation over the cap is refused with the thread error" "$(jq -r .code <<<"$err")" "first_generation_over_cap"
eq "cap: details.bytes" "$(jq -r .details.bytes <<<"$err")" "$TOTAL"
eq "cap: details.cap is the configured cap" "$(jq -r .details.cap <<<"$err")" "1000"
eq "cap: exact top-ten contributors" "$(jq -c .details.contributors <<<"$err")" "$TOP"
check "cap: message names the byte count and the cap" bash -c \
  'jq -e ".message|test(\"$1\") and test(\"1000\")" <<<"$2" >/dev/null' _ "$TOTAL" "$err"
check "cap: at is an RFC 3339 timestamp" bash -c 'jq -e ".at|test(\"^[0-9]{4}-[0-9]{2}-[0-9]{2}T.*Z$\")" <<<"$1" >/dev/null' _ "$err"
eq "cap: allow_size passes the first generation" "$(ldrv cap "$R" 1 1)" "null"
eq "cap: a later generation is never capped" "$(ldrv cap "$R" 0 0)" "null"

S="$HOME/Developer/small"
p2_git_repo "$S"
eq "cap: a first generation under the cap is allowed" "$(ldrv cap "$S" 1 0)" "null"

# the cap compares with >: exactly at the cap is allowed
threads_shadow "\"first_generation_cap_bytes\": $TOTAL"
eq "cap: exactly at the cap is allowed" "$(ldrv cap "$R" 1 0)" "null"
threads_shadow "\"first_generation_cap_bytes\": $((TOTAL - 1))"
eq "cap: one byte over is refused" "$(ldrv cap "$R" 1 0 | jq -r .code)" "first_generation_over_cap"
threads_shadow '"first_generation_cap_bytes": 1000'

# --- mirror-now --allow-size ---------------------------------------------------------
SID="sess-size-1"
res="$(ingest_auth "$(evt_json bind laptop claude "$SID" "" "" '{"root":"Developer/big"}')")"
TID="$(jq -r .thread_id <<<"$res")"
check "setup: thread bound to the root" test -n "$TID"
THREAD="$A_DIR/threads/$TID.json"
RID="$(jq -r .root_id "$THREAD")"
check "setup: root_id set" test -n "$RID" -a "$RID" != "null"
# the scheduler (W3/W6) stores this error object on the thread
tmp="$(mktemp "$SANDBOX/thr.XXXXXX")"
jq --argjson e "$err" '.error = $e' "$THREAD" >"$tmp" && mv "$tmp" "$THREAD"
chmod 600 "$THREAD"
before_ctl="$(jq -c '[.controller,.control_epoch,.worktree_lock]' "$THREAD")"
jbefore="$(journal_count)"
: >"$FAKE_SSH_LOG"

out="$(laptop_rw mirror-now "$TID" --allow-size 2>&1)"
rc=$?
eq "mirror-now (from the laptop, relayed): exit 0" "$rc" "0"
eq "mirror-now: prints allowed <id>" "$out" "allowed $TID"
check "mirror-now: relayed to the authority" grep -q "mirror-now" "$FAKE_SSH_LOG"
check "mirror-now: no legacy handoff anywhere" bash -c '! grep -qi handoff "$1"' _ "$FAKE_SSH_LOG"
IDX="$A_DIR/mirror-index/roots/$RID.json"
eq "mirror-now: the root's mirror-index records the allowance" "$(jq -c '[.kind,.key,.mirror_allow_size]' "$IDX")" "[\"root\",\"$RID\",true]"
eq "mirror-now: the cap error is cleared" "$(jq -c .error "$THREAD")" "null"
eq "mirror-now: ownership untouched" "$(jq -c '[.controller,.control_epoch,.worktree_lock]' "$THREAD")" "$before_ctl"
eq "mirror-now: no journal event" "$(journal_count)" "$jbefore"
check "mirror-now: authority files are private" p2_assert_private "$A_DIR/mirror-index"

# a different error is not cleared; the allowance is idempotent
jq '.error = {"code":"other","message":"m","at":"2026-01-01T00:00:00.000Z","details":{}}' "$THREAD" >"$tmp" && mv "$tmp" "$THREAD"
chmod 600 "$THREAD"
out="$(auth_rw mirror-now "$TID" --allow-size 2>&1)"
eq "mirror-now (on the authority): allowed again" "$out" "allowed $TID"
eq "mirror-now: an unrelated error stays" "$(jq -r .error.code "$THREAD")" "other"
eq "mirror-now: allowance still set" "$(jq -r .mirror_allow_size "$IDX")" "true"

out="$(laptop_rw mirror-now "$TID" 2>&1)"
rc=$?
eq "mirror-now without --allow-size: usage exit 64" "$rc" "64"
out="$(laptop_rw mirror-now "$(new_uuid)" --allow-size 2>&1)"
rc=$?
eq "mirror-now: unknown thread exits 44" "$rc" "44"
res="$(ingest_auth "$(evt_json bind laptop claude "sess-noroot" "")")"
NID="$(jq -r .thread_id <<<"$res")"
out="$(auth_rw mirror-now "$NID" --allow-size 2>&1)"
rc=$?
eq "mirror-now: a thread with no root exits 1" "$rc" "1"

# --- off and control: nothing is created ---------------------------------------------
for mode in off control; do
  threads_config "\"mode\": \"$mode\", \"authority\": \"fakeworker\""
  : >"$FAKE_SSH_LOG"
  out="$(THREAD_MIRROR_STATE_DIR="$SANDBOX/gate-state" "$RW" threads mirror-now "$TID" --allow-size 2>&1)"
  rc=$?
  eq "$mode: mirror-now exits 7" "$rc" "7"
  check "$mode: mirror-now created no state and made no ssh call" bash -c \
    '[ ! -e "$1" ] && [ ! -s "$2" ]' _ "$SANDBOX/gate-state" "$FAKE_SSH_LOG"
done
threads_shadow '"first_generation_cap_bytes": 1000'

finish
