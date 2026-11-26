#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
# Thread mirroring P2, W2: host-bound roots (D12, P2-P13). A root equal to or
# under a thread_mirroring.never_mirror entry, or a linked worktree whose
# repository sits inside one, is status-only; take_refusal (the predicate P3's
# `take` will call) refuses it with exit 7.

set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
rw_test_sandbox
# shellcheck source=threads_lib.sh
source "$RW_TEST_DIR/threads_lib.sh"
# shellcheck source=threads_p2_lib.sh
source "$RW_TEST_DIR/threads_p2_lib.sh"
threads_install_wrapper
threads_shadow '"never_mirror": ["Developer/tools", "Developer/ghidra_proj"]'

DRIVER="$RW_TEST_DIR/mirror_rules_driver.py"
ldrv() { /usr/bin/python3 "$DRIVER" "$@"; }

mkdir -p "$HOME/Developer/tools/sub/deep" "$HOME/Developer/ghidra_proj/g1" \
  "$HOME/Developer/toolsmith" "$HOME/Developer/tools-extra" "$HOME/Developer/normal" "$HOME/Work"
p2_git_repo "$HOME/Developer/tools/repo"
p2_git_repo "$HOME/Developer/normal/repo"
p2_git_repo "$HOME/Developer/toolsmith/repo"
git -C "$HOME/Developer/tools/repo" worktree add -q "$HOME/Work/wt-tools" -b feat-tools
git -C "$HOME/Developer/normal/repo" worktree add -q "$HOME/Work/wt-normal" -b feat-normal
git -C "$HOME/Developer/toolsmith/repo" worktree add -q "$HOME/Work/wt-smith" -b feat-smith

# expect <label> <root> <status_only true|false> <entry-json>
expect() {
  local label="$1" root="$2" want="$3" entry="$4" got
  got="$(ldrv eligibility "$root")"
  eq "$label: status_only" "$(jq -r .status_only <<<"$got")" "$want"
  eq "$label: eligible is the complement" "$(jq -r .eligible <<<"$got")" "$([ "$want" = true ] && echo false || echo true)"
  eq "$label: never_mirror_entry" "$(jq -c .never_mirror_entry <<<"$got")" "$entry"
  eq "$label: reason" "$(jq -c .reason <<<"$got")" "$([ "$want" = true ] && echo '"never_mirror"' || echo null)"
}

expect "equal to an entry (relative)" "Developer/tools" true '"Developer/tools"'
expect "equal to an entry (absolute)" "$HOME/Developer/tools" true '"Developer/tools"'
expect "directly under an entry" "Developer/tools/sub" true '"Developer/tools"'
expect "deep under an entry" "$HOME/Developer/tools/sub/deep" true '"Developer/tools"'
expect "a repository nested below an entry" "$HOME/Developer/tools/repo" true '"Developer/tools"'
expect "a path under an entry that does not exist" "Developer/tools/ghost/x" true '"Developer/tools"'
expect "second entry" "$HOME/Developer/ghidra_proj/g1" true '"Developer/ghidra_proj"'
expect "name prefix only (Developer/toolsmith)" "$HOME/Developer/toolsmith" false null
expect "name prefix with a dash (Developer/tools-extra)" "Developer/tools-extra" false null
expect "an unrelated root" "$HOME/Developer/normal" false null
expect "a repository below an unrelated root" "$HOME/Developer/normal/repo" false null
expect "linked worktree of a repository inside an entry" "$HOME/Work/wt-tools" true '"Developer/tools"'
expect "linked worktree of an unrelated repository" "$HOME/Work/wt-normal" false null
expect "linked worktree of a prefix-only repository" "$HOME/Work/wt-smith" false null
expect "a root outside the home is not an entry match" "$SANDBOX" false null

# --- the CLI ----------------------------------------------------------------------
cj="$(laptop_rw eligibility "$HOME/Developer/tools/sub" --json)"
eq "cli: exits 0 and prints the eligibility object" "$(jq -c '[.root,.eligible,.status_only,.reason,.never_mirror_entry]' <<<"$cj")" \
  '["Developer/tools/sub",false,true,"never_mirror","Developer/tools"]'
eq "cli: same object as the library" "$(jq -S -c . <<<"$cj")" "$(ldrv eligibility "$HOME/Developer/tools/sub" | jq -S -c .)"
cw="$(laptop_rw eligibility "$HOME/Work/wt-tools")"
eq "cli (no --json): linked worktree is status-only" "$(jq -c '[.status_only,.never_mirror_entry]' <<<"$cw")" '[true,"Developer/tools"]'
eq "cli: root is reported home-relative" "$(jq -r .root <<<"$cw")" "Work/wt-tools"
cn="$(laptop_rw eligibility "$HOME/Developer/toolsmith" --json)"
eq "cli: name prefix is eligible" "$(jq -c '[.eligible,.status_only,.reason]' <<<"$cn")" '[true,false,null]'
eq "cli: relative form equals the absolute form" "$(laptop_rw eligibility Developer/toolsmith --json | jq -S -c .)" "$(jq -S -c . <<<"$cn")"
laptop_rw eligibility >/dev/null 2>&1
eq "cli: missing root is a usage error (64)" "$?" "64"
laptop_rw eligibility "$HOME/Developer/tools" --bogus >/dev/null 2>&1
eq "cli: unknown flag is a usage error (64)" "$?" "64"
check "cli: eligibility created no v2 state" bash -c '[ -z "$(find "$1" -type d -name thread-mirror-v2 2>/dev/null)" ]' _ "$SANDBOX"

# --- take_refusal --------------------------------------------------------------------
for root in "Developer/tools" "Developer/tools/sub/deep" "Developer/tools/repo" "Work/wt-tools" "Developer/ghidra_proj/g1"; do
  r="$(ldrv take-refusal "$root")"
  eq "take_refusal: $root refused with 7" "$(jq -r '.[0]' <<<"$r")" "7"
  check "take_refusal: $root reason names the root and the entry" bash -c \
    'jq -e ".[1]|test(\"status-only\") and test(\"never_mirror\")" <<<"$1" >/dev/null' _ "$r"
done
for root in "Developer/toolsmith" "Developer/tools-extra" "Developer/normal/repo" "Work/wt-normal" "Work/wt-smith"; do
  eq "take_refusal: $root allowed" "$(ldrv take-refusal "$root")" "null"
done
eq "take_refusal: a thread with no root is not refused here" \
  "$(/usr/bin/python3 -I -c '
import importlib.util, sys
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("rwthreads", sys.argv[1])
rt = importlib.util.module_from_spec(spec); sys.modules["rwthreads"] = rt; spec.loader.exec_module(rt)
print(rt.mirror_rules.take_refusal(rt.Env(), {"root": None}))' "$THREADS_PY")" "None"

# --- configuration drives the list -----------------------------------------------------
threads_shadow '"never_mirror": []'
eq "config: an empty never_mirror list makes every root eligible" "$(ldrv eligibility "$HOME/Developer/tools" | jq -c .status_only)" "false"
threads_shadow '"never_mirror": ["Work/wt-normal/", "/abs", "a/../b", 3]'
eq "config: an entry with a trailing slash matches; invalid entries are ignored" \
  "$(ldrv eligibility "$HOME/Work/wt-normal" | jq -c .status_only)" "true"
eq "config: ignored invalid entries match nothing" "$(ldrv eligibility "$HOME/Developer/tools" | jq -c .status_only)" "false"
threads_shadow

# --- off and control ---------------------------------------------------------------------
for mode in off control; do
  threads_config "\"mode\": \"$mode\", \"authority\": \"fakeworker\""
  out="$("$RW" threads eligibility "$HOME/Developer/tools" 2>&1)"
  rc=$?
  eq "$mode: eligibility exits 7" "$rc" "7"
  eq "$mode: eligibility prints only the gate message" "$(printf '%s' "$out" | head -n 1 | cut -c1-12)" "rw threads: "
done

finish
