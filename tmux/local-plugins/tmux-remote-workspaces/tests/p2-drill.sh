#!/usr/bin/env bash
# p2-drill.sh -- real-host drill recorder for remote thread mirroring P2
# (shadow mode). Run by the operator on the LAPTOP; also runnable against the
# test sandbox (see the environment overrides). Not product code: the polling
# in `lag` is a measurement tool run by hand.
#
# It records timestamps, generation ids, controllers, epochs, complete hosts,
# error codes and local mirror counts. It never reads a provider transcript,
# a source file, an .env or any secret: the only inputs are the JSON that
# `rw threads whoami|list --json` prints (which carries no message text) and
# file NAMES plus `generation_id` from the local v2 state.
#
# usage:
#   p2-drill.sh snapshot <label>
#   p2-drill.sh lag conversation <thread_id> <count> [--label L] [--non-interactive]
#   p2-drill.sh lag source <thread_id> <count> --allow-write-marker [--label L] [--non-interactive]
#   p2-drill.sh lag source-idle <thread_id> <count> --allow-write-marker [--label L]
#   p2-drill.sh lag conversation-idle <thread_id> <count> [--label L] [--non-interactive]
#   p2-drill.sh summary [--label L]
#
# Mirroring is event driven (docs/tasks/remote-thread-mirroring.md, 2026-11-28):
# a thread mirrors when a turn ends or starts (a committed status event), on
# laptop sleep, on handoff/take, and on a slow safety pass about every 2
# minutes. So the lag is measured from the triggering event, not from the
# change:
#
# lag conversation: you send ONE prompt in the thread when the script says
#   so, and let the agent answer. The script waits for the turn's Done or
#   Awaiting event (`rw threads watch <id> --until awaiting,done --after
#   <seq>`, which prints the journal line; only its status, sequence and
#   committed_at are kept) and measures from that event's `committed_at` to
#   the first poll that shows a new conversation generation id. The script
#   never writes to a provider transcript.
# lag source: like conversation, plus the script appends a timestamped line to
#   `.p2-drill-marker` inside the thread's root MARKER_DELAY seconds after the
#   turn's Working event, i.e. inside the turn (an untracked file; delete it
#   when the drills are done). Send a prompt that keeps the agent busy for at
#   least 20 s (for example: run `sleep 25` in the shell, then say done). The
#   lag is measured from the turn's Done, the same way. A generation another
#   trigger (sleep, safety pass) promoted before Done is recorded as
#   `before_event` and not counted. It refuses unless you pass
#   --allow-write-marker and this host controls the thread.
# lag source-idle: the script appends the marker while no turn runs and
#   measures from the write to the new source generation: this is the safety
#   pass bound (safety_pass_seconds plus one pass, about 2.5 minutes).
# lag conversation-idle: make ONE change in the thread's session outside a
#   turn and press enter; measured from the enter (the safety pass bound
#   too). With --non-interactive it runs $P2_DRILL_CHANGE_CMD instead.
# With --non-interactive, `lag conversation` and `lag source` run
#   $P2_DRILL_CHANGE_CMD in the background (tests and sandbox evidence only):
#   it plays the whole turn (start event, a few seconds of work, end event).
#
# The measured lag is the time from the event to the first
# `rw threads list --json` poll (every 0.5 s, relayed to the authority) that
# shows a new generation id for that channel on the authority: an upper bound
# with about 0.5 s plus one list call of resolution. `committed_at` is the
# authority's clock and the poll time is this host's: expect their skew in the
# number (NTP keeps it well under a second).
#
# Environment:
#   P2_DRILL_RW           the rw command (default: rw on PATH, else ../scripts/rw)
#   P2_DRILL_STATE_DIR    local v2 state (default: ${THREAD_MIRROR_STATE_DIR:-
#                         ${XDG_STATE_HOME:-$HOME/.local/state}/thread-mirror-v2})
#   P2_DRILL_LOG          JSONL log (default: $HOME/p2-drill.jsonl)
#   P2_DRILL_NONINTERACTIVE=1   same as --non-interactive
#   P2_DRILL_CHANGE_CMD   command run when non-interactive (see above)
#   P2_DRILL_POLL         poll interval seconds (default 0.5)
#   P2_DRILL_TIMEOUT      give up on one measurement this many seconds after
#                         its event (default 90; 300 for the -idle channels)
#   P2_DRILL_TURN_TIMEOUT give up waiting for a turn's events after this many
#                         seconds (default 900)
#   P2_DRILL_MARKER_DELAY seconds after the Working event before the marker is
#                         written (default 8: past the turn-start pass)
#   P2_DRILL_GAP_MIN / P2_DRILL_GAP_MAX   random pause between repeated
#                         measurements, seconds (default 1 and 5)
#
# Exit codes: 0 ok, 1 a measurement timed out or a command failed, 64 usage.

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [ -n "${P2_DRILL_RW:-}" ]; then
  RW_BIN="$P2_DRILL_RW"
elif command -v rw >/dev/null 2>&1; then
  RW_BIN="$(command -v rw)"
else
  RW_BIN="$HERE/../scripts/rw"
fi
STATE_DIR="${P2_DRILL_STATE_DIR:-${THREAD_MIRROR_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/thread-mirror-v2}}"
LOG="${P2_DRILL_LOG:-$HOME/p2-drill.jsonl}"
POLL="${P2_DRILL_POLL:-0.5}"
TIMEOUT_SET="${P2_DRILL_TIMEOUT:-}"
TURN_TIMEOUT="${P2_DRILL_TURN_TIMEOUT:-900}"
MARKER_DELAY="${P2_DRILL_MARKER_DELAY:-8}"
GAP_MIN="${P2_DRILL_GAP_MIN:-1}"
GAP_MAX="${P2_DRILL_GAP_MAX:-5}"
NONINTERACTIVE="${P2_DRILL_NONINTERACTIVE:-0}"
MARKER_NAME=".p2-drill-marker"

umask 077

die() {
  printf 'p2-drill: %s\n' "$*" >&2
  exit "${DIE_CODE:-1}"
}
usage() {
  sed -n '/^# usage:/,/^# Environment:/p' "${BASH_SOURCE[0]}" | sed '$d;s/^# \{0,1\}//' >&2
  exit 64
}
need() { command -v "$1" >/dev/null 2>&1 || die "$1 is required"; }
need jq
need /usr/bin/python3

iso_now() { date -u +%Y-%m-%dT%H:%M:%SZ; }
epoch_now() { date +%s; }
rw_threads() { "$RW_BIN" threads "$@"; }
log_line() { # <json> -- append one record
  mkdir -p "$(dirname "$LOG")"
  printf '%s\n' "$1" >>"$LOG"
}
# json_or_null <text> -- the text when it is one JSON document, else null.
json_or_null() {
  if printf '%s' "$1" | jq -e . >/dev/null 2>&1; then printf '%s' "$1" | jq -c .; else printf 'null'; fi
}
pid_alive() { # <pid file>
  local p
  p="$(cat "$1" 2>/dev/null)"
  case "$p" in '' | *[!0-9]*) printf 'false' ;; *) if kill -0 "$p" 2>/dev/null; then printf 'true'; else printf 'false'; fi ;;
  esac
}
count_entries() { # <dir> -- directory entries, 0 when absent
  [ -d "$1" ] || {
    echo 0
    return
  }
  find "$1" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' '
}
current_map() { # <roots|conversations> -- {id: generation_id} from current.json
  local d id g
  for d in "$STATE_DIR/mirrors/$1"/*/; do
    [ -f "${d}current.json" ] || continue
    id="$(basename "$d")"
    g="$(jq -r '.generation_id // empty' "${d}current.json" 2>/dev/null)"
    printf '%s\t%s\n' "$id" "$g"
  done | jq -Rcn '[inputs | split("\t") | {key: .[0], value: .[1]}] | from_entries'
}
rejected_count() { # <roots|conversations>
  [ -d "$STATE_DIR/mirrors/$1" ] || {
    echo 0
    return
  }
  find "$STATE_DIR/mirrors/$1" -mindepth 3 -maxdepth 3 -path '*/rejected/*' 2>/dev/null | wc -l | tr -d ' '
}

# ---------------------------------------------------------------------------
# snapshot <label>
# ---------------------------------------------------------------------------
THREADS_FILTER='
  def gen: if . == null then null else {available, generation_id, age_seconds, complete_hosts} end;
  [.threads[] | {thread_id, provider, root, controller, control_epoch, status, status_age_seconds,
                 generations: {source: (.generations.source | gen), conversation: (.generations.conversation | gen)},
                 error: (.error.code // null), pending}]'

cmd_snapshot() {
  [ $# -eq 1 ] || usage
  local label="$1" whoami_json list_raw list_err="" threads="[]" rc
  whoami_json="$(json_or_null "$(rw_threads whoami --json 2>/dev/null)")"
  list_raw="$(rw_threads list --json 2>/dev/null)"
  rc=$?
  if [ "$rc" -eq 0 ] && printf '%s' "$list_raw" | jq -e '.threads | type == "array"' >/dev/null 2>&1; then
    threads="$(printf '%s' "$list_raw" | jq -c "$THREADS_FILTER")"
  else
    list_err="rw threads list --json exited $rc"
  fi
  local local_json
  local_json="$(jq -nc \
    --argjson roots "$(current_map roots)" \
    --argjson convs "$(current_map conversations)" \
    --argjson staging "$(count_entries "$STATE_DIR/mirrors/staging")" \
    --argjson rr "$(rejected_count roots)" \
    --argjson rc "$(rejected_count conversations)" \
    --argjson client "$(pid_alive "$STATE_DIR/client/pid")" \
    --argjson loop "$(pid_alive "$STATE_DIR/mirror-loop/pid")" \
    --argjson feed "$(json_or_null "$(jq -c '{revision, confirmed_at}' "$STATE_DIR/feed.json" 2>/dev/null)")" \
    '{current_source_generations: $roots, current_conversation_generations: $convs,
      staging_entries: $staging, rejected: {source: $rr, conversation: $rc},
      client_alive: $client, mirror_loop_alive: $loop, feed: $feed}')"
  log_line "$(jq -nc --arg ts "$(iso_now)" --argjson epoch "$(epoch_now)" --arg label "$label" \
    --argjson whoami "$whoami_json" --argjson threads "$threads" --arg lerr "$list_err" --argjson local "$local_json" \
    '{type: "snapshot", ts: $ts, epoch: $epoch, label: $label, whoami: $whoami, threads: $threads,
      list_error: (if $lerr == "" then null else $lerr end), local: $local}')"
  printf 'snapshot %s: %s thread(s)%s -> %s\n' "$label" "$(printf '%s' "$threads" | jq 'length')" "${list_err:+ ($list_err)}" "$LOG"
  [ -z "$list_err" ]
}

# ---------------------------------------------------------------------------
# lag <channel> <thread_id> <count>
# ---------------------------------------------------------------------------

# wait_change <thread_id> <channel-key> <baseline-gid|""> -- (the -idle
# channels) polls the relayed list until that thread's generation id for the
# channel differs from the baseline. Prints one JSON object; exit 0 when
# changed, 1 on timeout.
wait_change() {
  /usr/bin/python3 -I - "$RW_BIN" "$1" "$2" "$3" "$TIMEOUT" "$POLL" <<'PY'
import json, subprocess, sys, time
rw, tid, key, base, timeout, poll = sys.argv[1:7]
timeout, poll = float(timeout), float(poll)
t0 = time.time()
start = time.time()
polls = 0
err = None
gid = None
while True:
    polls += 1
    try:
        p = subprocess.run([rw, "threads", "list", "--json"], stdout=subprocess.PIPE,
                           stderr=subprocess.DEVNULL, universal_newlines=True)
        now = time.time()
        if p.returncode == 0:
            err = None
            rows = [r for r in json.loads(p.stdout).get("threads", []) if r.get("thread_id") == tid]
            if not rows:
                err = "thread not in list"
            else:
                gid = ((rows[0].get("generations") or {}).get(key) or {}).get("generation_id")
                if gid and gid != base:
                    print(json.dumps({"changed": True, "lag_seconds": round(now - t0, 3),
                                      "to_generation": gid, "polls": polls, "error": None}))
                    sys.exit(0)
        else:
            err = "rw threads list --json exited %d" % p.returncode
    except (ValueError, OSError) as e:
        now = time.time()
        err = "list failed: %s" % type(e).__name__
    if now - t0 >= timeout:
        print(json.dumps({"changed": False, "lag_seconds": None, "to_generation": gid,
                          "polls": polls, "error": err or "timeout"}))
        sys.exit(1)
    time.sleep(max(0.0, start + polls * poll - time.time()))
PY
}

# measure_turn <thread_id> <conversation|source> <marker path|-> <change cmd|-> -- one
# event-triggered measurement (see the header). Prints one JSON object; exit 0
# when a lag was measured or the generation was promoted before the event, 1
# otherwise.
measure_turn() {
  /usr/bin/python3 -I - "$RW_BIN" "$1" "$2" "$3" "$4" "$TIMEOUT" "$TURN_TIMEOUT" "$POLL" "$MARKER_DELAY" <<'PY'
import datetime, json, subprocess, sys, time
rw, tid, channel, marker, change_cmd, timeout, turn_timeout, poll, delay = sys.argv[1:10]
timeout, turn_timeout, poll, delay = float(timeout), float(turn_timeout), float(poll), float(delay)
key = "source" if channel == "source" else "conversation"
samples = []   # (time the list call returned, generation id)
errors = []


def out(**kw):
    base = {"changed": False, "lag_seconds": None, "outcome": None, "to_generation": None,
            "from_generation": None, "event_sequence": None, "event_status": None,
            "event_committed_at": None, "polls": len(samples), "error": None}
    base.update(kw)
    print(json.dumps(base))
    sys.exit(0 if base["outcome"] in ("promoted", "before_event") else 1)


def sample():
    try:
        p = subprocess.run([rw, "threads", "list", "--json"], stdout=subprocess.PIPE,
                           stderr=subprocess.DEVNULL, universal_newlines=True)
        now = time.time()
        if p.returncode != 0:
            errors.append("rw threads list --json exited %d" % p.returncode)
            return None
        rows = [r for r in json.loads(p.stdout).get("threads", []) if r.get("thread_id") == tid]
        if not rows:
            errors.append("thread not in list")
            return None
        gid = ((rows[0].get("generations") or {}).get(key) or {}).get("generation_id")
        samples.append((now, gid))
        return gid
    except (ValueError, OSError) as e:
        errors.append("list failed: %s" % type(e).__name__)
        return None


def event_of(text):
    """The last JSON object with a sequence: only status, sequence and
    committed_at are kept (the line also carries the assistant's message)."""
    for line in reversed(text.splitlines()):
        try:
            v = json.loads(line)
        except ValueError:
            continue
        if isinstance(v, dict):
            seq = v.get("sequence", v.get("status_event_sequence"))
            if isinstance(seq, int):
                return {"sequence": seq, "status": v.get("status"), "committed_at": v.get("committed_at")}
    return None


def watch(until, after=None):
    argv = [rw, "threads", "watch", tid, "--until", until]
    if after is not None:
        argv += ["--after", str(after)]
    return subprocess.Popen(argv, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                            stderr=subprocess.DEVNULL, universal_newlines=True)


def wait_watch(proc, give_up, keep_sampling=True):
    """Poll the list while a watch runs. -> its event, or None on give-up."""
    n = 0
    t0 = time.time()
    while proc.poll() is None:
        if time.time() > give_up:
            proc.kill()
            proc.wait()
            return None
        if keep_sampling:
            sample()
        n += 1
        time.sleep(max(0.0, t0 + n * poll - time.time()))
    return event_of(proc.stdout.read())


def epoch(iso):
    try:
        return datetime.datetime.strptime(iso, "%Y-%m-%dT%H:%M:%S.%fZ").replace(
            tzinfo=datetime.timezone.utc).timestamp()
    except (TypeError, ValueError):
        return None


overall = time.time() + turn_timeout
# 1. the baseline: the thread's current Awaiting or Done event (immediate when it is idle)
w = watch("awaiting,done")
base_ev = wait_watch(w, overall, keep_sampling=False)
if base_ev is None:
    out(outcome="error", error="no Awaiting/Done baseline (thread working too long, or watch failed)")
seq0 = base_ev["sequence"]
sample()
# 2. the turn
if change_cmd != "-":
    subprocess.Popen(["bash", "-c", change_cmd], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                     stderr=subprocess.DEVNULL, start_new_session=True)
else:
    sys.stderr.write("send ONE prompt in the thread now%s\n" % (
        " (keep the agent busy for at least 20 s)" if channel == "source" else ""))
    sys.stderr.flush()
gid_at_marker = None
after = seq0
if channel == "source":
    wk = watch("working", seq0)
    ev_work = wait_watch(wk, overall)
    if ev_work is None:
        out(outcome="error", error="no Working event: no prompt was sent, or the watch failed")
    after = ev_work["sequence"]
    until = time.time() + delay
    while time.time() < until:
        sample()
        time.sleep(min(poll, max(0.0, until - time.time())))
    sample()
    gid_at_marker = samples[-1][1] if samples else None
    with open(marker, "a") as f:
        f.write("%s turn marker\n" % datetime.datetime.utcnow().strftime("%Y-%m-%dT%H:%M:%SZ"))
w = watch("awaiting,done", after)
ev = wait_watch(w, overall)
if ev is None:
    out(outcome="error", error="the turn did not end (no Awaiting/Done event)")
t_ev = epoch(ev["committed_at"])
if t_ev is None:
    out(outcome="error", error="the event has no committed_at", event_sequence=ev["sequence"], event_status=ev["status"])
before = [g for (t, g) in samples if t <= t_ev]
baseline = before[-1] if before else (samples[0][1] if samples else None)
meta = dict(event_sequence=ev["sequence"], event_status=ev["status"], event_committed_at=ev["committed_at"],
            from_generation=baseline)
if channel == "source" and gid_at_marker is not None and baseline != gid_at_marker:
    out(outcome="before_event", to_generation=baseline, **meta)
# 3. wait for the promotion after the event
give_up = time.time() + timeout
n = 0
t0 = time.time()
while True:
    gid = sample()
    if gid is not None and gid != baseline and samples[-1][0] > t_ev:
        out(outcome="promoted", changed=True, lag_seconds=round(samples[-1][0] - t_ev, 3), to_generation=gid, **meta)
    if time.time() > give_up:
        out(outcome="timeout", error=(errors[-1] if errors else "timeout"), **meta)
    n += 1
    time.sleep(max(0.0, t0 + n * poll - time.time()))
PY
}

# list_row <thread_id> -> the thread's list row as JSON (empty when none)
list_row() {
  rw_threads list --json 2>/dev/null | jq -c --arg t "$1" '.threads[] | select(.thread_id == $t)' 2>/dev/null
}

stats_json() { # numbers on stdin (a JSON array) -> {count,max,p95}
  jq -c 'sort | {count: length, max: (if length == 0 then null else .[-1] end),
                 p95: (if length == 0 then null else .[((length * 95 + 99) / 100 | floor) - 1] end)}'
}

cmd_lag() {
  local channel="" tid="" count="" label="lag" allow=0
  local pos=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --allow-write-marker) allow=1 ;;
      --non-interactive) NONINTERACTIVE=1 ;;
      --label)
        [ $# -ge 2 ] || usage
        label="$2"
        shift
        ;;
      --timeout)
        [ $# -ge 2 ] || usage
        TIMEOUT_SET="$2"
        shift
        ;;
      -*) usage ;;
      *) pos+=("$1") ;;
    esac
    shift
  done
  [ "${#pos[@]}" -eq 3 ] || usage
  channel="${pos[0]}"
  tid="${pos[1]}"
  count="${pos[2]}"
  case "$channel" in conversation | source | source-idle | conversation-idle) ;; *) usage ;; esac
  case "$count" in '' | *[!0-9]* | 0) usage ;; esac
  printf '%s' "$tid" | grep -Eq '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$' || usage
  tid="$(printf '%s' "$tid" | tr 'A-F' 'a-f')"
  local mode=interactive
  [ "$NONINTERACTIVE" = 1 ] && mode=non-interactive
  case "$channel" in
    *-idle) TIMEOUT="${TIMEOUT_SET:-300}" ;;
    *) TIMEOUT="${TIMEOUT_SET:-90}" ;;
  esac

  local row
  row="$(list_row "$tid")"
  [ -n "$row" ] || die "thread $tid is not in 'rw threads list --json' (authority unreachable, or mode is off)"
  local marker=""
  case "$channel" in
    source | source-idle)
      if [ "$allow" != 1 ]; then
        DIE_CODE=64 die "lag $channel appends a line to $MARKER_NAME inside the thread's root; pass --allow-write-marker to allow it"
      fi
      local host controller root
      host="$(rw_threads whoami --json 2>/dev/null | jq -r .host)"
      controller="$(printf '%s' "$row" | jq -r .controller)"
      root="$(printf '%s' "$row" | jq -r .root)"
      [ "$host" = "$controller" ] || die "this host ($host) does not control the thread ($controller): run the source drill where it is controlled"
      case "$root" in /*) ;; *) root="$HOME/$root" ;; esac
      [ -d "$root" ] || die "root $root does not exist on this host"
      marker="$root/$MARKER_NAME"
      ;;
  esac
  if [ "$mode" = non-interactive ] && [ -z "${P2_DRILL_CHANGE_CMD:-}" ] && [ "$channel" != source-idle ]; then
    DIE_CODE=64 die "--non-interactive $channel lag needs P2_DRILL_CHANGE_CMD"
  fi

  local i=1 lags="[]" bad=0 skipped=0 base res changed lag to polls err ts outcome fromg evseq evstatus evat key
  while [ "$i" -le "$count" ]; do
    ts="$(iso_now)"
    case "$channel" in
      conversation | source)
        local cmd="-"
        [ "$mode" = non-interactive ] && cmd="$P2_DRILL_CHANGE_CMD"
        res="$(measure_turn "$tid" "$channel" "${marker:--}" "$cmd")"
        [ -n "$res" ] || res='{"changed":false,"outcome":"error","error":"measurement helper failed"}'
        ;;
      *)
        key=conversation
        [ "$channel" = source-idle ] && key=source
        row="$(list_row "$tid")"
        [ -n "$row" ] || die "thread $tid vanished from the list"
        base="$(printf '%s' "$row" | jq -r --arg k "$key" '(.generations[$k].generation_id) // ""')"
        if [ "$channel" = source-idle ]; then
          printf '%s iteration %s\n' "$ts" "$i" >>"$marker"
        elif [ "$mode" = non-interactive ]; then
          bash -c "$P2_DRILL_CHANGE_CMD" >/dev/null 2>&1 || die "P2_DRILL_CHANGE_CMD failed"
        else
          printf '[%s/%s] make ONE change in the thread outside a turn, then press enter: ' "$i" "$count" >&2
          read -r _ || die "no input"
        fi
        res="$(wait_change "$tid" "$key" "$base")"
        res="$(printf '%s' "$res" | jq -c --arg from "$base" '. + {outcome: (if .changed then "promoted" else "timeout" end), from_generation: (if $from == "" then null else $from end)}')"
        ;;
    esac
    changed="$(printf '%s' "$res" | jq -r .changed)"
    outcome="$(printf '%s' "$res" | jq -r '.outcome // "error"')"
    lag="$(printf '%s' "$res" | jq -c .lag_seconds)"
    to="$(printf '%s' "$res" | jq -c '.to_generation // null')"
    fromg="$(printf '%s' "$res" | jq -c '.from_generation // null')"
    polls="$(printf '%s' "$res" | jq -c '.polls // 0')"
    err="$(printf '%s' "$res" | jq -c '.error // null')"
    evseq="$(printf '%s' "$res" | jq -c '.event_sequence // null')"
    evstatus="$(printf '%s' "$res" | jq -c '.event_status // null')"
    evat="$(printf '%s' "$res" | jq -c '.event_committed_at // null')"
    log_line "$(jq -nc --arg ts "$ts" --arg label "$label" --arg channel "$channel" --arg tid "$tid" --arg mode "$mode" \
      --argjson i "$i" --argjson n "$count" --argjson lag "$lag" --argjson from "$fromg" --argjson to "$to" \
      --argjson polls "$polls" --argjson err "$err" --arg outcome "$outcome" --argjson evseq "$evseq" \
      --argjson evstatus "$evstatus" --argjson evat "$evat" \
      '{type: "lag", ts: $ts, label: $label, channel: $channel, thread_id: $tid, mode: $mode, iteration: $i, count: $n,
        lag_seconds: $lag, from_generation: $from, to_generation: $to, outcome: $outcome,
        event: (if $evseq == null then null else {sequence: $evseq, status: $evstatus, committed_at: $evat} end),
        polls: $polls, timed_out: ($outcome != "promoted" and $outcome != "before_event"), error: $err}')"
    case "$outcome" in
      promoted)
        printf '[%s/%s] %s lag %.2f s\n' "$i" "$count" "$channel" "$lag"
        lags="$(printf '%s' "$lags" | jq -c --argjson l "$lag" '. + [$l]')"
        ;;
      before_event)
        printf '[%s/%s] %s: promoted before the turn ended (sleep or safety pass), not counted\n' "$i" "$count" "$channel"
        skipped=$((skipped + 1))
        ;;
      *)
        printf '[%s/%s] %s: no promotion measured (%s: %s)\n' "$i" "$count" "$channel" "$outcome" "$err" >&2
        bad=$((bad + 1))
        ;;
    esac
    i=$((i + 1))
    if [ "$i" -le "$count" ]; then
      /usr/bin/python3 -I -c 'import random, sys, time; a, b = float(sys.argv[1]), float(sys.argv[2]); time.sleep(random.uniform(a, max(a, b)))' "$GAP_MIN" "$GAP_MAX"
    fi
  done
  printf '%s %s: %s%s\n' "$channel" "$label" "$(printf '%s' "$lags" | stats_json)" "$([ "$skipped" -gt 0 ] && printf ' (%s before the turn ended, not counted)' "$skipped")"
  [ "$bad" -eq 0 ]
}

# ---------------------------------------------------------------------------
# summary [--label L]
# ---------------------------------------------------------------------------
cmd_summary() {
  local label=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --label)
        [ $# -ge 2 ] || usage
        label="$2"
        shift
        ;;
      *) usage ;;
    esac
    shift
  done
  [ -s "$LOG" ] || {
    echo "no measurements in $LOG"
    return 0
  }
  jq -sr --arg label "$label" '
    def stats: sort | {count: length, max: (if length == 0 then null else .[-1] end),
                       p95: (if length == 0 then null else .[((length * 95 + 99) / 100 | floor) - 1] end)};
    def r: if . == null then "-" else ((. * 100 | round) / 100 | tostring) end;
    [.[] | select(.type == "lag" and ($label == "" or .label == $label))]
    | group_by([.channel, .label]) | .[]
    | . as $g
    | ([$g[] | select(.lag_seconds != null) | .lag_seconds] | stats) as $s
    | "\($g[0].channel)\t\($g[0].label)\tmeasurements=\($g | length)\tok=\($s.count)\ttimed_out=\([$g[] | select(.timed_out)] | length)\tbefore_event=\([$g[] | select(.outcome == "before_event")] | length)\tmax=\($s.max | r) s\tp95=\($s.p95 | r) s"
  ' "$LOG" | sed 's/^/lag  /'
  echo "errors and rejections:"
  jq -sr --arg label "$label" '
    [.[] | select($label == "" or .label == $label)]
    | .[]
    | if .type == "lag" and (.timed_out or .error != null) then
        "  lag   \(.ts) \(.label) \(.channel) thread=\(.thread_id) iteration=\(.iteration): \(.error // "timed out")"
      elif .type == "snapshot" then
        ((if .list_error != null then "  snap  \(.ts) \(.label): \(.list_error)" else empty end),
         (.threads[]? | select(.error != null) | "  snap  \(.ts) \(.label) thread=\(.thread_id) error=\(.error)"),
         (if ((.local.rejected.source // 0) + (.local.rejected.conversation // 0)) > 0
          then "  snap  \(.ts) \(.label) rejected generations on this host: source=\(.local.rejected.source) conversation=\(.local.rejected.conversation)"
          else empty end))
      else empty end
  ' "$LOG" | awk 'END { if (NR == 0) print "  none" } { print }'
}

[ $# -ge 1 ] || usage
cmd="$1"
shift
case "$cmd" in
  snapshot) cmd_snapshot "$@" ;;
  lag) cmd_lag "$@" ;;
  summary) cmd_summary "$@" ;;
  *) usage ;;
esac
