#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
# shellcheck disable=SC2016 # bash -c bodies are deliberately single-quoted
# Thread mirroring P2, W6, P2-P08: retention (prune-mirrors / mirror_loop.prune_mirrors).
# A thread is retained while working, within recent_days of last_activity_at,
# or pinned; a root while any associated thread is retained. Outside retention
# every non-current generation goes (except a base of a kept one) together
# with content objects no kept generation references; the current generation,
# rejected/, the neutral archive, provider stores, live workspaces and the
# bare git object store stay. Fake clock via --now, fake hosts, no loop.

set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
rw_test_sandbox
# shellcheck source=threads_lib.sh
source "$RW_TEST_DIR/threads_lib.sh"
# shellcheck source=threads_p2_lib.sh
source "$RW_TEST_DIR/threads_p2_lib.sh"
umask 077 # every file this test writes into v2 state is private, as rwthreads writes them
threads_install_wrapper
HOOK_LOG="$SANDBOX/hook.log"
cat >"$SANDBOX/hook.sh" <<EOF
#!/usr/bin/env bash
cat >>"$HOOK_LOG"
EOF
chmod +x "$SANDBOX/hook.sh"
threads_config "\"mode\": \"shadow\", \"authority\": \"fakeworker\", \"recent_days\": 30, \"on_status\": [\"$SANDBOX/hook.sh\"], \"on_status_timeout_seconds\": 2"
p2_install_fakes

AHOME="$FAKE_WORKER_HOME"
field() { jq -r "$1"; }
NOW="$(date +%s)"
DAY=86400
iso_at() { /usr/bin/python3 -c 'import sys, datetime; print(datetime.datetime.fromtimestamp(float(sys.argv[1]), datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.000Z"))' "$1"; }
set_thread() { # <tid> <jq filter> -- edit a thread record on the authority
  local f="$A_DIR/threads/$1.json"
  jq -c "$2" "$f" >"$f.tmp" && mv "$f.tmp" "$f"
}
conv_dir() { printf '%s/mirrors/conversations/%s' "$A_STATE" "$1"; }
root_dir() { printf '%s/mirrors/roots/%s' "$A_STATE" "$1"; }
gens_of() { find "$1/generations" -mindepth 1 -maxdepth 1 -exec basename {} \; 2>/dev/null | LC_ALL=C sort; }
cur_gid() { jq -r .generation_id "$1/current.json"; }
ngen() { gens_of "$1" | grep -c . || true; }
cksum_tree() { if [ -e "$1" ]; then (cd "$1" && find . -type f -exec cksum {} + | LC_ALL=C sort | cksum); else echo absent; fi; }
inventory() { (cd "$A_STATE/mirrors" && find . -path ./staging -prune -o -print | LC_ALL=C sort); }
journal_sum() { if [ -f "$JOURNAL" ]; then cksum <"$JOURNAL"; else echo none; fi; }
prune() { auth_rw prune-mirrors --now "$NOW" --json; }

# mk_thread <name> <session> <root-rel> -- an authority-controlled thread with
# a transcript, a git root (created once) and three conversation generations.
mk_thread() {
  local name="$1" sid="$2" rel="$3" proj="$AHOME/$3" cdir cfile extra res tid i
  [ -d "$proj/.git" ] || p2_git_repo "$proj"
  cdir="$AHOME/.claude/projects/$(printf '%s' "$proj" | sed 's/[^A-Za-z0-9]/-/g')"
  cfile="$cdir/$sid.jsonl"
  mkdir -p "$cdir"
  printf '{"type":"user","sessionId":"%s","cwd":"%s","message":"%s-0"}\n' "$sid" "$proj" "$name" >"$cfile"
  extra="{\"root\":\"$rel\",\"transcript_path\":\"$cfile\"}" # (bash 3.2: no commas in nested quotes)
  res="$(ingest_auth "$(evt_json bind fakeworker claude "$sid" "" "" "$extra")")"
  tid="$(field .thread_id <<<"$res")"
  for i in 1 2 3; do
    auth_rw snapshot-conversation "$tid" >/dev/null
    printf '{"type":"assistant","sessionId":"%s","cwd":"%s","message":"%s-%s"}\n' "$sid" "$proj" "$name" "$i" >>"$cfile"
  done
  auth_rw snapshot-conversation "$tid" >/dev/null # a fourth: 4 generations, the last current
  printf '%s\n' "$tid"
}
# mk_root_gens <tid> <root-rel> -- four source generations (an incremental chain)
mk_root_gens() {
  local tid="$1" proj="$AHOME/$2" i
  for i in 1 2 3 4; do
    echo "edit-$i" >>"$proj/base.txt"
    echo "file-$i" >"$proj/new-$i.txt"
    auth_rw snapshot-source "$tid" >/dev/null
  done
}

# --- fixtures ---------------------------------------------------------------------
T_OLD="$(mk_thread old s-old Developer/r-old)"
T_REC="$(mk_thread recent s-rec Developer/r-rec)"
T_WORK="$(mk_thread working s-work Developer/r-work)"
T_PIN="$(mk_thread pinned s-pin Developer/r-pin)"
T_OLDP="$(mk_thread oldp s-oldp Developer/r-pin)" # shares the pinned thread's root
for spec in "$T_OLD:Developer/r-old" "$T_REC:Developer/r-rec" "$T_WORK:Developer/r-work" "$T_PIN:Developer/r-pin"; do
  mk_root_gens "${spec%%:*}" "${spec#*:}"
done
R_OLD="$(jq -r .root_id "$A_DIR/threads/$T_OLD.json")"
R_REC="$(jq -r .root_id "$A_DIR/threads/$T_REC.json")"
R_WORK="$(jq -r .root_id "$A_DIR/threads/$T_WORK.json")"
R_PIN="$(jq -r .root_id "$A_DIR/threads/$T_PIN.json")"
eq "setup: the unpinned thread shares the pinned thread's root" "$(jq -r .root_id "$A_DIR/threads/$T_OLDP.json")" "$R_PIN"
eq "setup: it does not hold the worktree lock (no generations of its own)" "$(jq -r .worktree_lock "$A_DIR/threads/$T_OLDP.json")" "null"
for t in "$T_OLD" "$T_REC" "$T_WORK" "$T_PIN" "$T_OLDP"; do
  eq "setup: $t has four conversation generations" "$(ngen "$(conv_dir "$t")")" "4"
done
for r in "$R_OLD" "$R_REC" "$R_WORK" "$R_PIN"; do
  eq "setup: root $r has four source generations" "$(ngen "$(root_dir "$r")")" "4"
done
eq "setup: the root's generations are an incremental chain" "$(for g in $(gens_of "$(root_dir "$R_OLD")/"); do jq -r '.base_generation // "-"' "$(root_dir "$R_OLD")/generations/$g/generation.json"; done | paste -sd, - | sed 's/[0-9]\{20\}-[0-9a-f]\{8\}/G/g')" "-,G,G,G"

# retention state: ages, working, pins
auth_rw pin "$T_PIN" >/dev/null
for t in "$T_OLD" "$T_WORK" "$T_PIN" "$T_OLDP"; do
  set_thread "$t" ".last_activity_at = \"$(iso_at $((NOW - 60 * DAY)))\""
done
set_thread "$T_REC" ".last_activity_at = \"$(iso_at $((NOW - 5 * DAY)))\""
set_thread "$T_WORK" '.status = "working"'
eq "setup: pin sticks on the thread" "$(jq -r .pinned "$A_DIR/threads/$T_PIN.json")" "true"

# --- hand-made extras: a chain break, objects only removed generations use, an orphan ---
GOLD="$(gens_of "$(root_dir "$R_OLD")" | head -1)"
ROLD="$(root_dir "$R_OLD")"
X1=00000000000000000001-aaaaaaaa
cp -Rp "$ROLD/generations/$GOLD" "$ROLD/generations/$X1"
SHA_ONLY="$(printf 'only-used-by-the-forged-generation' | shasum -a 256 | cut -d' ' -f1)"
SHA_ORPHAN="$(printf 'orphan-object-nobody-lists' | shasum -a 256 | cut -d' ' -f1)"
printf 'only-used-by-the-forged-generation' >"$ROLD/object-store/files/$SHA_ONLY"
ln "$ROLD/object-store/files/$SHA_ONLY" "$ROLD/generations/$X1/objects/$SHA_ONLY"
printf 'orphan-object-nobody-lists' >"$ROLD/object-store/files/$SHA_ORPHAN"
chmod 600 "$ROLD/object-store/files/$SHA_ONLY" "$ROLD/object-store/files/$SHA_ORPHAN"
jq -c --arg g "$X1" '.generation_id = $g | .base_generation = null' "$ROLD/generations/$X1/generation.json" >"$ROLD/generations/$X1/generation.json.tmp" \
  && mv "$ROLD/generations/$X1/generation.json.tmp" "$ROLD/generations/$X1/generation.json"
jq -c --arg s "$SHA_ONLY" '.entries += [{"path": "forged.txt", "type": "file", "mode": "644", "sha256": $s}]' "$ROLD/generations/$X1/tree.json" >"$ROLD/generations/$X1/tree.json.tmp" \
  && mv "$ROLD/generations/$X1/tree.json.tmp" "$ROLD/generations/$X1/tree.json"
IDX_OLD="$A_DIR/mirror-index/roots/$R_OLD.json"
jq -c --arg g "$X1" --arg t "$T_OLD" '.generations[$g] = {"created_at": "2001-01-01T00:00:00.000Z", "complete_hosts": ["fakeworker"], "base_generation": null, "control_epoch": 1, "thread_id": $t}' "$IDX_OLD" >"$IDX_OLD.tmp" && mv "$IDX_OLD.tmp" "$IDX_OLD"
# a rejected payload, the neutral archive, a live workspace and a provider store that must never be touched
mkdir -p "$(conv_dir "$T_OLD")/rejected/stale-1" "$A_STATE/conversation-archive/payloads/claude/arch-sess/$(printf 'x' | shasum -a 256 | cut -d' ' -f1)"
echo rejected-payload >"$(conv_dir "$T_OLD")/rejected/stale-1/session.jsonl"
mkdir -p "$(root_dir "$R_OLD")/rejected/stale-2"
echo rejected-source >"$(root_dir "$R_OLD")/rejected/stale-2/tree.json"
echo archived >"$A_STATE/conversation-archive/payloads/claude/arch-sess/$(printf 'x' | shasum -a 256 | cut -d' ' -f1)/session.jsonl"
mkdir -p "$AHOME/Developer/live-ws" && echo precious >"$AHOME/Developer/live-ws/work.txt"

# --- the expected outcome ------------------------------------------------------------
# Outside retention only the current generation stays; a retained mirror
# keeps its current generation and the one before it (thinning).
expect=()
out_of_retention() { # <dir>: every generation but the current one
  local d="$1" g
  for g in $(gens_of "$d" | grep -v "^$(cur_gid "$d")$"); do expect+=("$d/generations/$g"); done
}
thinned() { # <dir>: every generation but the current one and its predecessor
  local d="$1" g prev
  prev="$(gens_of "$d" | grep -v "^$(cur_gid "$d")$" | tail -n1)"
  for g in $(gens_of "$d" | grep -v "^$(cur_gid "$d")$" | grep -v "^$prev$"); do expect+=("$d/generations/$g"); done
}
# 40 days earlier every thread is retained: every mirror is thinned
# (the forged generation X1 is the oldest of its root, so it goes too).
for t in "$T_OLD" "$T_OLDP" "$T_REC" "$T_WORK" "$T_PIN"; do thinned "$(conv_dir "$t")"; done
for r in "$R_OLD" "$R_REC" "$R_WORK" "$R_PIN"; do thinned "$(root_dir "$r")"; done
expect_clock=("${expect[@]}")
# A submodule unit's tree lists an object no superproject tree lists: the
# object must survive every pass (it is part of the current generation).
SHA_UNIT="$(printf 'used-only-by-a-submodule-unit' | shasum -a 256 | cut -d' ' -f1)"
CUR_OLD="$(cur_gid "$ROLD")"
mkdir -p "$ROLD/generations/$CUR_OLD/submodules/lib/x/.git"
printf '{"entries":[{"path":"u.txt","type":"file","mode":"644","sha256":"%s"}]}\n' "$SHA_UNIT" \
  >"$ROLD/generations/$CUR_OLD/submodules/lib/x/.git/tree.json"
printf 'used-only-by-a-submodule-unit' >"$ROLD/object-store/files/$SHA_UNIT"
chmod 600 "$ROLD/object-store/files/$SHA_UNIT" "$ROLD/generations/$CUR_OLD/submodules/lib/x/.git/tree.json"
chmod 700 "$ROLD/generations/$CUR_OLD/submodules" "$ROLD/generations/$CUR_OLD/submodules/lib" "$ROLD/generations/$CUR_OLD/submodules/lib/x" "$ROLD/generations/$CUR_OLD/submodules/lib/x/.git"
expect_objs=("$ROLD/object-store/files/$SHA_ONLY" "$ROLD/object-store/files/$SHA_ORPHAN")
sorted() { printf '%s\n' "$@" | LC_ALL=C sort; }

# the state that must survive
SUM_CURRENT="$(find "$A_STATE/mirrors" -name current.json -exec cksum {} + | LC_ALL=C sort | cksum)"
SUM_REJECTED="$(cksum_tree "$(conv_dir "$T_OLD")/rejected")/$(cksum_tree "$(root_dir "$R_OLD")/rejected")"
SUM_ARCHIVE="$(cksum_tree "$A_STATE/conversation-archive")"
SUM_LIVE="$(cksum_tree "$AHOME/Developer/live-ws")/$(cksum_tree "$AHOME/Developer/r-old")/$(cksum_tree "$AHOME/.claude/projects")"
SUM_KEPT="$(for t in "$T_REC" "$T_WORK" "$T_PIN"; do cksum_tree "$(conv_dir "$t")"; done | cksum)/$(for r in "$R_REC" "$R_WORK" "$R_PIN"; do cksum_tree "$(root_dir "$r")"; done | cksum)"
SUM_GIT="$(find "$ROLD/object-store/git/objects" -type f | wc -l | tr -d ' ')"
JSUM="$(journal_sum)"
inventory >"$SANDBOX/inv-before"

# === pass 0: forty days earlier every thread is still within recent_days ===========
out="$(auth_rw prune-mirrors --now $((NOW - 40 * DAY)) --json)"
eq "clock: 40 days earlier every thread is retained: exactly the thinning is removed" "$(jq -r '.removed[]' <<<"$out")" "$(sorted "${expect_clock[@]}")"
eq "clock: ...the retained set says why" "$(jq -c '[.kept.threads["'"$T_OLD"'"], .kept.threads["'"$T_WORK"'"], .kept.threads["'"$T_PIN"'"]]' <<<"$out")" '["recent","working","pinned"]'
check "clock: the forged oldest generation went with the thinning" test ! -e "$ROLD/generations/$X1"
for d in $(for t in "$T_OLD" "$T_OLDP" "$T_REC" "$T_WORK" "$T_PIN"; do conv_dir "$t"; echo; done; for r in "$R_OLD" "$R_REC" "$R_WORK" "$R_PIN"; do root_dir "$r"; echo; done); do
  eq "clock: ${d#"$A_STATE/mirrors/"} keeps two generations" "$(ngen "$d")" "2"
done
eq "clock: the current generations are exactly as before" "$(find "$A_STATE/mirrors" -name current.json -exec cksum {} + | LC_ALL=C sort | cksum)" "$SUM_CURRENT"
inventory >"$SANDBOX/inv-zero"
eq "clock: nothing outside the removed paths changed" "$(inventory | /usr/bin/python3 -c '
import sys, json
before = set(open(sys.argv[1]).read().split("\n"))
after = set(sys.stdin.read().split("\n"))
removed = json.loads(sys.argv[2])
root = sys.argv[3]
gone = sorted(before - after)
gids = {r.rsplit("/", 1)[1] for r in removed if "/generations/" in r}
bad = [p for p in gone if not any(("%s/%s" % (root, p[2:])) == r or ("%s/%s" % (root, p[2:])).startswith(r + "/") for r in removed)
       and not any(("/object-store/git/refs/gen/" + g) in p for g in gids)
       and not p.endswith("/object-store/git/refs/gen")]
print("added=%d unexplained=%d" % (len(after - before), len(bad)))
' "$SANDBOX/inv-before" "$(jq -c .removed <<<"$out")" "$A_STATE/mirrors")" "added=0 unexplained=0"
cp "$SANDBOX/inv-zero" "$SANDBOX/inv-before"

# Pass A, at the real now: the old unpinned threads and their root fall out
# of retention and keep only their current generation; retained mirrors are
# not thinned further (they already hold exactly two).
expect=()
for t in "$T_OLD" "$T_OLDP"; do out_of_retention "$(conv_dir "$t")"; done
out_of_retention "$ROLD"
expect_gens=("${expect[@]}")

# === pass A: default object grace: every generation goes, young objects stay ==========
out="$(prune)"
printf '%s\n' "$out" >"$SANDBOX/prune-a.json"
eq "A: valid JSON with removed, bytes and the disk use" "$(jq -r '[(.removed|type), (.bytes_freed|type), (.bytes_before|type), (.bytes_after|type)] | join(",")' <<<"$out")" "array,number,number,number"
eq "A: exactly the expected generation directories were removed" "$(jq -r '.removed[]' <<<"$out")" "$(sorted "${expect_gens[@]}")"
for d in "${expect_gens[@]}"; do check "A: gone: ${d#"$A_STATE/mirrors/"}" test ! -e "$d"; done
for o in "${expect_objs[@]}"; do check "A: a fresh object is left alone by the default grace: ${o##*/}" test -f "$o"; done
check "A: bytes were freed" test "$(jq -r .bytes_freed <<<"$out")" -gt 0
check "A: mirrors use less disk afterwards" test "$(jq -r .bytes_after <<<"$out")" -lt "$(jq -r .bytes_before <<<"$out")"
check "A: the reported use dropped by at least what was freed" test "$(( $(jq -r .bytes_before <<<"$out") - $(jq -r .bytes_after <<<"$out") ))" -ge "$(jq -r .bytes_freed <<<"$out")"
printf '     pass A freed %s bytes: mirrors %s -> %s bytes\n' "$(jq -r .bytes_freed <<<"$out")" "$(jq -r .bytes_before <<<"$out")" "$(jq -r .bytes_after <<<"$out")"
eq "A: the current generations are exactly as before" "$(find "$A_STATE/mirrors" -name current.json -exec cksum {} + | LC_ALL=C sort | cksum)" "$SUM_CURRENT"
for t in "$T_OLD" "$T_OLDP"; do
  eq "A: $t keeps one conversation generation, the current one" "$(gens_of "$(conv_dir "$t")" | paste -sd, -)" "$(cur_gid "$(conv_dir "$t")")"
done
for t in "$T_REC" "$T_WORK" "$T_PIN"; do
  d="$(conv_dir "$t")"
  eq "A: retained conversation $t is thinned to its current generation and the one before" "$(ngen "$d")" "2"
  check "A: ...the current one among them" test -d "$d/generations/$(cur_gid "$d")"
done
for r in "$R_REC" "$R_WORK" "$R_PIN"; do
  eq "A: retained root $r is thinned to two generations" "$(ngen "$(root_dir "$r")")" "2"
done
eq "A: the old root keeps only its current generation (a base is not a dependency)" "$(gens_of "$ROLD" | paste -sd, -)" "$(cur_gid "$ROLD")"
check "A: the chain's oldest generation is gone" test ! -d "$ROLD/generations/$GOLD"
eq "A: its git refs/gen refs went with the removed generations" "$(git -C "$ROLD/object-store/git" for-each-ref "refs/gen/$GOLD/" | wc -l | tr -d ' ')" "0"
check "A: the current generation's refs are still there" test "$(git -C "$ROLD/object-store/git" for-each-ref "refs/gen/$(cur_gid "$ROLD")/" | wc -l | tr -d ' ')" -gt 0
SUM_KEPT="$(for t in "$T_REC" "$T_WORK" "$T_PIN"; do cksum_tree "$(conv_dir "$t")"; done | cksum)/$(for r in "$R_REC" "$R_WORK" "$R_PIN"; do cksum_tree "$(root_dir "$r")"; done | cksum)"
eq "A: rejected payloads untouched" "$(cksum_tree "$(conv_dir "$T_OLD")/rejected")/$(cksum_tree "$(root_dir "$R_OLD")/rejected")" "$SUM_REJECTED"
eq "A: the neutral archive untouched" "$(cksum_tree "$A_STATE/conversation-archive")" "$SUM_ARCHIVE"
eq "A: live workspaces and provider stores untouched" "$(cksum_tree "$AHOME/Developer/live-ws")/$(cksum_tree "$AHOME/Developer/r-old")/$(cksum_tree "$AHOME/.claude/projects")" "$SUM_LIVE"
eq "A: the bare git object store keeps every object" "$(find "$ROLD/object-store/git/objects" -type f | wc -l | tr -d ' ')" "$SUM_GIT"
eq "A: the mirror index lost exactly the removed conversation generations" "$(jq -c '.generations | keys' "$A_DIR/mirror-index/conversations/$T_OLD.json")" "[\"$(cur_gid "$(conv_dir "$T_OLD")")\"]"
eq "A: ...and the removed source generation" "$(jq -r --arg g "$X1" '.generations | has($g)' "$IDX_OLD")" "false"
eq "A: ...and the rest of the chain" "$(jq -r '.generations | length' "$IDX_OLD")" "1"
eq "A: the index keeps its current pointer" "$(jq -r .current "$IDX_OLD")" "$(cur_gid "$ROLD")"
eq "A: nothing outside the removed paths changed" "$(inventory | /usr/bin/python3 -c '
import sys, json
before = set(open(sys.argv[1]).read().split("\n"))
after = set(sys.stdin.read().split("\n"))
removed = json.loads(sys.argv[2])
root = sys.argv[3]
gone = sorted(before - after)
added = sorted(after - before)
gids = {r.rsplit("/", 1)[1] for r in removed if "/generations/" in r}
bad = [p for p in gone if not any(("%s/%s" % (root, p[2:])) == r or ("%s/%s" % (root, p[2:])).startswith(r + "/") for r in removed)
       and not any(("/object-store/git/refs/gen/" + g) in p for g in gids)
       and not p.endswith("/object-store/git/refs/gen")]
print("added=%d unexplained=%d" % (len(added), len(bad)))
' "$SANDBOX/inv-before" "$(jq -c .removed <<<"$out")" "$A_STATE/mirrors")" "added=0 unexplained=0"
eq "A: no journal line, no hook, nothing written by retention" "$(journal_sum)" "$JSUM"
check "A: no on-status hook ran" test ! -s "$HOOK_LOG"

SUM_KEPT2="$(for t in "$T_REC" "$T_WORK"; do cksum_tree "$(conv_dir "$t")"; done | cksum)/$(for r in "$R_REC" "$R_WORK"; do cksum_tree "$(root_dir "$r")"; done | cksum)"
# the current generation of the old root still materializes exactly
auth_rw materialize-source "$R_OLD" --dest "$SANDBOX/recon-old" >/dev/null 2>&1
check "A: the old root's current generation still reconstructs the live tree" bash -c 'diff -r -x .git "$1" "$2" >/dev/null' _ "$AHOME/Developer/r-old" "$SANDBOX/recon-old"

# === pass B: no grace: objects no kept generation references go ======================
out="$(RW_THREADS_MIRROR_PRUNE_GRACE_SECONDS=0 prune)"
eq "B: exactly the unreferenced objects were removed" "$(jq -r '.removed[]' <<<"$out")" "$(sorted "${expect_objs[@]}")"
for o in "${expect_objs[@]}"; do check "B: gone: ${o##*/}" test ! -e "$o"; done
check "B: the freed bytes count a hard-linked object once" test "$(jq -r .bytes_freed <<<"$out")" -eq "$(( $(printf 'only-used-by-the-forged-generation' | wc -c) + $(printf 'orphan-object-nobody-lists' | wc -c) ))"
CURO="$ROLD/object-store/files"
check "B: every object the current generation lists is still in the store" bash -c 'for s in $(jq -r ".entries[] | select(.type==\"file\") | .sha256" "$1/generations/$2/tree.json"); do [ -f "$3/$s" ] || exit 1; done' _ "$ROLD" "$(cur_gid "$ROLD")" "$CURO"
check "B: the submodule unit's object survives" test -f "$ROLD/object-store/files/$SHA_UNIT"
check "B: every kept generation's objects are too" bash -c 'for g in "$1"/generations/*; do for s in $(jq -r ".entries[] | select(.type==\"file\") | .sha256" "$g/tree.json"); do [ -f "$2/$s" ] || exit 1; done; done' _ "$ROLD" "$CURO"
eq "B: the current generations are exactly as before" "$(find "$A_STATE/mirrors" -name current.json -exec cksum {} + | LC_ALL=C sort | cksum)" "$SUM_CURRENT"
eq "B: the retained mirrors are untouched" "$(for t in "$T_REC" "$T_WORK" "$T_PIN"; do cksum_tree "$(conv_dir "$t")"; done | cksum)/$(for r in "$R_REC" "$R_WORK" "$R_PIN"; do cksum_tree "$(root_dir "$r")"; done | cksum)" "$SUM_KEPT"

# === pass C: running it again is a no-op ============================================
inventory >"$SANDBOX/inv-c1"
out="$(RW_THREADS_MIRROR_PRUNE_GRACE_SECONDS=0 prune)"
eq "C: a second run removes nothing" "$(jq -c '[.removed, .bytes_freed, .refs_removed]' <<<"$out")" "[[],0,0]"
inventory >"$SANDBOX/inv-c2"
check "C: the tree is byte-for-byte the same list" cmp -s "$SANDBOX/inv-c1" "$SANDBOX/inv-c2"
out="$(auth_rw mirror-loop --once)"
eq "C: the loop's own pass also prunes nothing more" "$(jq -c '.prune.removed' <<<"$out")" "[]"
eq "C: ...and creates no generation of these old threads" "$(ngen "$(conv_dir "$T_OLD")")/$(ngen "$ROLD")" "1/1"

# === retention rules by the fake clock ==============================================
out="$(prune)"
eq "clock: at the real now the unpinned old thread is out, the pinned and working threads are in" "$(jq -c '[(.kept.threads | has("'"$T_OLD"'")), .kept.threads["'"$T_WORK"'"], .kept.threads["'"$T_PIN"'"], .kept.threads["'"$T_REC"'"]]' <<<"$out")" '[false,"working","pinned","recent"]'
eq "clock: the root pinned via another thread is pinned" "$(jq -c '.kept.pinned_roots' <<<"$out")" "[\"$R_PIN\"]"
eq "clock: ...and retained, though its other thread is not" "$(jq -c '[(.kept.threads | has("'"$T_OLDP"'")), (.kept.roots | has("'"$R_PIN"'"))]' <<<"$out")" "[false,true]"

# === unpinning releases the root; bases can be released too ==========================
auth_rw unpin "$T_PIN" >/dev/null
out="$(prune)"
eq "unpin: the pinned thread and its root are out of retention after 60 idle days (its current generations stay)" "$(jq -c '[(.kept.threads | has("'"$T_PIN"'")), (.kept.roots | has("'"$R_PIN"'"))]' <<<"$out")" "[false,false]"
eq "unpin: its mirrors were pruned down to their current generations" "$(ngen "$(conv_dir "$T_PIN")")/$(ngen "$(root_dir "$R_PIN")")" "1/1"
check "unpin: the current conversation generation is complete" test -f "$(conv_dir "$T_PIN")/generations/$(cur_gid "$(conv_dir "$T_PIN")")/session.jsonl"
eq "after every pass the git objects themselves are untouched" "$(find "$ROLD/object-store/git/objects" -type f | wc -l | tr -d ' ')" "$SUM_GIT"
rm -rf "$SANDBOX/recon-old"
auth_rw materialize-source "$R_OLD" --dest "$SANDBOX/recon-old" >/dev/null 2>&1
check "the only generation left still reconstructs the live tree" bash -c 'diff -r -x .git "$1" "$2" >/dev/null' _ "$AHOME/Developer/r-old" "$SANDBOX/recon-old"
eq "the same git history (HEAD) comes back" "$(git -C "$SANDBOX/recon-old" rev-parse HEAD)" "$(git -C "$AHOME/Developer/r-old" rev-parse HEAD)"
eq "the retained mirrors are still untouched by later passes" "$(for t in "$T_REC" "$T_WORK"; do cksum_tree "$(conv_dir "$t")"; done | cksum)/$(for r in "$R_REC" "$R_WORK"; do cksum_tree "$(root_dir "$r")"; done | cksum)" "$SUM_KEPT2"
eq "no journal line, no hook through any of it" "$(journal_sum)/$(test -s "$HOOK_LOG" && echo hook || echo none)" "$JSUM/none"
check "state stays private" p2_assert_private "$A_STATE/mirrors"

# === a non-authority host: thread data from the authority; none, no pruning ===========
p2_ssh_down
laptop_rw prune-mirrors --now "$NOW" --json >"$SANDBOX/lp.json" 2>/dev/null
eq "laptop without thread data: exits 6 (authority unreachable)" "$?" "6"
eq "laptop without thread data: skipped, nothing removed" "$(jq -c '[.skipped, .removed]' "$SANDBOX/lp.json")" '["no thread data",[]]'
p2_ssh_up
laptop_rw materialize-source "$R_REC" --dest "$SANDBOX/recon-lap" >/dev/null 2>&1 # the laptop pulls the recent root
laptop_rw prune-mirrors --now "$NOW" --json >"$SANDBOX/lp.json" 2>/dev/null
eq "laptop: with the authority's thread list the run succeeds" "$?" "0"
eq "laptop: its single pulled generation (current) is never pruned" "$(ngen "$(printf '%s/mirrors/roots/%s' "$L_STATE" "$R_REC")")" "1"
eq "laptop: nothing removed" "$(jq -c .removed "$SANDBOX/lp.json")" "[]"

finish
