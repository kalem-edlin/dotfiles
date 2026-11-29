# P2 real-host drills (W9 operator runbook)

Remote thread mirroring P2 runs in `shadow` mode only: it copies, it never
controls. These drills put the sandbox results next to real-host numbers. Run
them on the laptop unless a step says otherwise. Use throwaway drill
repositories, never `decompilation`, `idol-app` or any root you care about.

Evidence files in this directory:

- `sandbox-lag-<date>.md` / `.jsonl`: the sandbox lag runs (what the real
  numbers are compared with). `sandbox-lag-2026-11-28-events.*` is the one for
  the event-driven loop (turn-end, sleep/wake, handoff and a 2-minute safety
  pass); the 2026-11-25 and 2026-11-26 files measured the retired 8 s / 25 s
  loop and Watchman and are kept as history.
- `../p2-drill.sh`: the recorder. It reads only `rw threads whoami|list --json`
  and the names and `generation_id` of local mirror files. It never opens a
  transcript, a source file or an `.env`.
- `../p2-sandbox-lag.sh`: how the sandbox evidence was produced (not for real hosts).

How the loop works, so the drills measure the right thing: a thread mirrors
when a turn ends or starts (a committed status event kicks the loop), on laptop
sleep (best effort), on handoff/take, and on a slow safety pass about every 2
minutes (`thread_mirroring.safety_pass_seconds`, 120). The laptop pulls when
the client accepts a new control revision. `rw threads mirror-kick --reason
<r>` is the manual kick. Everything the loop did is in
`$STATE/mirror-loop/status.json` (`triggers`, `last_trigger`, `power`,
`last_pass`) and `$STATE/mirror-loop/log` (`pass <reasons>: <s> s`,
`power: sleep`, `power: wake (power|clock)`).

Hand back `~/p2-drill.jsonl` (laptop) and, for drills that use the mini, the
same file from the mini plus the notes each drill asks for.

## Setup

```sh
P2=~/.config/tmux/local-plugins/tmux-remote-workspaces/tests/p2-drill.sh
RWBIN=~/.config/tmux/local-plugins/tmux-remote-workspaces/scripts/rw   # also on the mini
STATE=~/.local/state/thread-mirror-v2
```

Prerequisites (all of them, before any drill):

1. The automated suite is green on this branch and S1 (see the plan,
   "Operator work") is finished before the decompilation root is ever enabled.
   Drills below do not touch `decompilation`.
2. The mini has pulled this branch (`git -C ~/Developer/dotfiles pull`), so
   both hosts have the same `mirror-ignore`. Compare:
   `rw threads mirror-rules ~/Developer/p2-drill-repo` on both hosts must give
   the same manifest fingerprint.
3. Turn shadow on with one command per host, mini first:
   `ssh mini "$RWBIN threads mode shadow"`, then `rw threads mode shadow` on
   the laptop. It writes the host-local override `$STATE/mode` (0600),
   never edits the tracked `config.json` (which stays `off`), and runs the
   plugin launcher, so one client (laptop only) and one mirror loop per host
   start when that host's tmux server runs. `rw threads mode` on each host
   must print `mode: shadow`, `source: override (...)`, `config.json: off`.
   If a loop did not start (no tmux server at the time), reload tmux there
   (`tmux source-file ~/.config/tmux/tmux.conf`). Optional for webhook
   wake-ups: a host-local `on_status` other than the shipped
   `hooks/on-status-webhook` needs the old skip-worktree edit; the default
   needs none.
4. `rw threads whoami --json` shows `"host":"laptop"`, `"authority":"mini"`,
   `"mode":"shadow"` on the laptop and `"host":"mini"`, `"is_authority":true`
   on the mini (`ssh mini "$RWBIN threads whoami --json"`). If the laptop shows
   `kalems-macbook-pro` instead of `laptop`, stop: pin the hostname first.
5. Processes: `pgrep -fl 'rwthreads.py (client|mirror-loop)'` shows one client
   and one loop on the laptop and one loop on the mini. The mini's loop runs
   only while its tmux server runs (R16): start one there if `pgrep tmux` is
   empty.
5b. Rebuild the agent picker on the laptop so `prefix o` has the W8 rows,
   with the same command `setup/lib.sh` runs:
   `go -C ~/Developer/dotfiles/tmux/local-plugins/tmux-agent-sessions/picker build -trimpath -ldflags='-s -w' -o ../bin/agent-picker .`
   then reload tmux. `tmux list-keys | grep agent-picker` confirms
   `prefix o` is bound to it.
6. Drill fixtures. On the laptop: `~/Developer/p2-drill-repo` (a git repo with
   an `origin` remote and a few files). Start `claudef` in it and send one
   prompt, so a laptop-controlled thread exists:
   `rw threads list --root Developer/p2-drill-repo` gives its id (`$T`).
   On the mini: `~/Developer/p2-drill-mini` likewise, with an agent started in
   a mini tmux session, giving `$TM`, an authority-controlled thread.
7. `$P2 snapshot baseline` on the laptop and on the mini. Every thread you
   use shows two available generations with complete hosts before you start.

Every drill ends with `$P2 snapshot <drill>-end` and `$P2 summary`. A drill
passes only when every criterion in its section and these standing ones hold:

- **No stale-epoch promotion.** For every `current.json` on both hosts, the
  generation's `control_epoch` equals the thread's current epoch (command in
  drill f). Refused payloads sit under `mirrors/*/*/rejected/` and count in the
  snapshot's `local.rejected`; they are expected after a takeover and never
  current.
- **No live destination or provider store touched.** The only files the drills
  write are the marker `.p2-drill-marker` in the drill repo, the drill logs, and
  what the agents themselves write. Check afterwards that mtimes under
  `~/.claude/projects` and `~/.pi/agent/sessions` changed only for the drill
  threads, and that `rw status` is unchanged (legacy ownership untouched).
- **Lag bounds.** Under normal connectivity a conversation generation is
  promoted within 10 s and a source generation within 30 s of the committed
  status event that triggered it (a turn end or a turn start), measured by
  `p2-drill.sh` from that event's `committed_at` (the journal, read through
  `rw threads watch`) to the first poll showing the new generation, with about
  0.5 s plus one list call of resolution and the two hosts' clock skew. A
  change made outside any turn is promoted within `safety_pass_seconds` (120 s)
  plus one pass, about 2.5 minutes. Report the exact numbers; a value up to 1 s
  above a bound counts as the bound only when that resolution explains it.

## a. Normal-connectivity lag (P2-P06)

```sh
$P2 snapshot a-start
$P2 lag conversation "$T" 20 --label a-conversation     # send ONE prompt when asked; any answer
$P2 lag source "$T" 20 --allow-write-marker --label a-source
$P2 lag source-idle "$T" 5 --allow-write-marker --label a-idle
$P2 snapshot a-end
$P2 summary
jq '{triggers, last_trigger, power, last_pass}' "$STATE/mirror-loop/status.json"
grep ' pass ' "$STATE/mirror-loop/log" | tail -n 80       # every pass and how long it took
```

Conversation: the script waits for the turn's Done/Awaiting event and measures
from its `committed_at`. Send one short prompt each time it asks; do not press
anything. Source: the script writes the marker 8 s after the turn's Working
event, so it must land inside the turn: for each of the 20 prompts ask the agent
to keep busy for 20 to 25 s ("run `sleep 25` in the shell, then say done"). The
lag is again from that turn's Done. If another trigger (a sleep, the safety
pass) promoted the marker before the turn ended, the sample is recorded as
`before_event` and not counted: repeat until there are 20 counted samples.
Source-idle writes the marker with no turn running and measures from the write:
that is the safety-pass bound.

Pass: 20 counted measurements each for conversation and source, no timeouts,
conversation max at most 10 s, source max at most 30 s, source-idle max at most
150 s (120 s safety interval plus one pass), no errors in `summary`. Also record
from `status.json`: `triggers.status` (at least two per turn), `triggers.safety`
(about one per 2 minutes of the drill), the longest `pass status` and
`pass safety` in the log. Delete `.p2-drill-marker` from the drill repo at the
end of all drills (it is an ordinary untracked file).

## b. Laptop sleep and wake

```sh
$P2 snapshot b-before
echo "$(date -u +%FT%TZ) pre-sleep" >> ~/Developer/p2-drill-repo/.p2-drill-marker   # a change outside any turn
pmset sleepnow          # or close the lid; stay asleep at least 5 minutes
```

While asleep, from the mini: `$P2 snapshot b-asleep` (the mini's
`~/p2-drill.jsonl`) and `rw threads list --json | jq .laptop_heartbeat` (the
age grows). After waking, at +10 s, +60 s and +180 s: `$P2 snapshot b-wake-N`,
then `$P2 lag conversation "$T" 1 --label b-after-wake`. Then read the loop's
account of it:

```sh
grep -E 'power:| pass (sleep|wake)' "$STATE/mirror-loop/log" | tail -n 8
jq '{triggers, power}' "$STATE/mirror-loop/status.json"
```

The sleep trigger is best effort (a listener that delays nothing and a pass that
may be cut off by the sleep itself), so record what happened rather than only
pass or fail: the log should show `power: sleep` before the machine slept
(note its time against the marker's), and after waking `power: wake (power)` (or
`(clock)` when the listener missed it) and a `pass wake` line. Record whether
the pre-sleep marker's source generation reached the mini before sleep (compare
the mini's `snapshot` generation id with the one in `b-before`); if it did not,
it must arrive in the wake pass, and that is still a pass.

Pass: `client_alive` and `mirror_loop_alive` true (or restarted by the next
plugin load) and one of each; a `pass wake` line within 30 s of the wake; the
feed `revision` catches up with the authority's within 2 minutes; after waking,
a new turn is promoted within the normal bounds; staging entries return to 0;
no `list_error` older than 2 minutes; the previous current generations stayed
current throughout; no rejected generation; the `power-events.js` listener is
running exactly once (`jq .power.state` is `running`, one `osascript` process
with that script) and has no orphan after a plugin reload.

## c. Abrupt SSH loss and recovery

```sh
$P2 snapshot c-before
# Wi-Fi off. Send one prompt in the drill thread and let the answer finish
# (the transcript grows while ssh is down; the turn's events spool). Wait 2 minutes.
$P2 snapshot c-down
# Wi-Fi on.
$P2 snapshot c-up-10s ; sleep 50 ; $P2 snapshot c-up-60s
$P2 lag conversation "$T" 1 --label c-after
grep -E ' pass ' "$STATE/mirror-loop/log" | tail -n 12     # unreachable passes and the retry
```

Pass: client and loop stay alive with no restart; `list_error` appears only
while down; the loop logs `(authority unreachable)` passes and then retries (15,
30, then every 60 s, as `pass retry`), and the client's reconnect kicks it at
once; the conversation generation produced during the outage reaches the
authority within the client's reconnect backoff (at most 60 s) plus 10 s of ssh
being back; the previous current generation stayed current while down; a
spooled status event arrives exactly once (journal line count of the thread
grows by one); staging entries return to 0 within 5 minutes; no rejected
generation.

## d. Authority process restart and reboot

Restart (the mini's loop only):

```sh
$P2 snapshot d1-before
ssh mini 'kill "$(cat ~/.local/state/thread-mirror-v2/mirror-loop/pid)"'
$P2 lag conversation "$T" 1 --label d1-loop-down       # still promoted: receive-generation needs no loop
# Meanwhile drive the mini thread one turn. Its kick waits as a file in mirror-loop/kicks/.
ssh mini 'ls ~/.local/state/thread-mirror-v2/mirror-loop/kicks | wc -l'      # expect 2 or more
ssh mini '~/.config/tmux/local-plugins/tmux-remote-workspaces/scripts/threads-launch.sh'
$P2 snapshot d1-restarted ; sleep 40 ; $P2 snapshot d1-caught-up
ssh mini 'ls ~/.local/state/thread-mirror-v2/mirror-loop/kicks | wc -l'      # expect 0
```

Pass: while the loop is down, laptop-controlled generations still promote
(measured from the turn's Done, within the normal bounds), and the mini thread's
turn is mirrored by the loop's first pass (it consumes the leftover kicks and
runs a full pass at start): its generations appear within 10 s (conversation) and
30 s (source) after the loop is back; the `kicks/` directory is empty afterwards;
exactly one mirror loop on the mini; orphan staging is cleaned by reconcile; no
stale-epoch promotion.

Reboot:

```sh
$P2 snapshot d2-before
ssh mini 'sudo shutdown -r now'
# While it is down: change the laptop thread (prompt, answer); note the time.
rw threads list >/dev/null; echo "exit $?"            # expect 6
# When the mini is back and its tmux server runs:
$P2 snapshot d2-back-10s ; sleep 60 ; $P2 snapshot d2-back-70s
$P2 lag conversation "$T" 1 --label d2-after
```

Pass: `list` exits 6 while down and 0 afterwards without touching the laptop;
the client reconnects within 60 s (feed revision equals the authority's);
the outage's generation and status event arrive exactly once; every
pre-reboot current generation is still current or superseded by a newer one
with the same epoch; record how long the mini's tmux server (and so its mirror
loop, R16) took to come back; no rejected generation.

## e. Laptop offline while the authority thread works

Needs a third host on the tailnet (the Bot's host, or a phone terminal).

```sh
# third host:
ssh mini "$RWBIN threads list --json" | jq '.threads[] | {thread_id,controller,status}'
# laptop: pmset sleepnow  (stay asleep for the whole drill)
# third host:
( ssh mini "$RWBIN threads watch $TM --until awaiting,done" >/tmp/p2-watch.out; echo "exit $?" >/tmp/p2-watch.exit ) &
ssh mini 'find ~/.local/state/thread-mirror-v2/authority/waiters -type p | wc -l'   # expect 1
sleep 120; ssh mini 'ps -o pid,%cpu,time,command -p "$(pgrep -f "threads watch" | head -1)"'
# drive the mini thread to the end of a turn (prompt it in its mini tmux session)
```

Then `ssh mini "$RWBIN threads show $TM"`, `ssh mini "$RWBIN threads list"`,
and wake the laptop.

Pass: the watch stays blocked and silent with exactly one waiter FIFO and no
CPU growth over the 2 minutes, then prints exactly one journal line (byte for
byte the last line of `authority/journal.jsonl`) and exits 0; `show` and `list`
work with the laptop asleep; the laptop-controlled thread lists with its last
status; after waking, the laptop pulls the mini thread's generations (laptop
`snapshot` shows them in `current_*_generations`) and no generation commit
produced a journal line (journal line count for each thread equals the number
of real status events).

## f. Shadow takeover via legacy `/remote-handoff` (stale-epoch rejection)

Use the drill repo only.

```sh
$P2 snapshot f-before
# Make a change right before handing off, so a push may be in flight:
$P2 lag source "$T" 1 --allow-write-marker --label f-pre &
# In the drill thread's Claude pane: /remote-handoff   (legacy handoff to the mini)
$P2 snapshot f-after-handoff ; sleep 60 ; $P2 snapshot f-after-60s
ssh mini 'for d in ~/.local/state/thread-mirror-v2/mirrors/*/*/; do
  g=$(jq -r .generation_id "$d/current.json"); jq -c "{id:.generation_id,epoch:.control_epoch,host:.source_host}" "$d/generations/$g/generation.json"; done'
ssh mini 'find ~/.local/state/thread-mirror-v2/mirrors -path "*/rejected/*/rejected.json" -exec jq -c "{reason}" {} +'
# afterwards: rw handback   (legacy), then $P2 snapshot f-after-handback
```

Pass: `list` shows the thread's controller moved to the mini with
`control_epoch` 2 (and back with 3 after handback); no `current.json` on
either host names a generation whose `source_host` is `laptop` with epoch 1
after the epoch moved; any in-flight old-epoch payload is under `rejected/`
with a stale-epoch reason (record the reason strings, or "none in flight");
the legacy handoff itself behaves exactly as before (`rw status` agrees).

## g. Retention

Fixtures: four threads in four drill repos, each with at least 4 generations
(make changes with `lag conversation`): **old** (done, unpinned), **recent**
(done within the window), **active** (working: leave a turn running), **pinned**
(`rw threads pin <id>`, done). To make "old" and "recent" differ within one
afternoon set `thread_mirroring.recent_days` to `0.003` (about 4 minutes) in
that host's config, stop touching the old thread, and finish the recent
thread's last turn just before pruning. Restore `recent_days` afterwards.

```sh
du -sk "$STATE/mirrors" > ~/p2-ret-before.du
find "$STATE/mirrors" -path '*/generations/*' -maxdepth 4 -type d | sort > ~/p2-ret-before.txt
ls -ld ~/.claude/projects/* > ~/p2-ret-providers-before.txt
$P2 snapshot g-before
rw threads prune-mirrors --json > ~/p2-ret.json
du -sk "$STATE/mirrors" > ~/p2-ret-after.du
find "$STATE/mirrors" -path '*/generations/*' -maxdepth 4 -type d | sort > ~/p2-ret-after.txt
diff ~/p2-ret-before.txt ~/p2-ret-after.txt
jq -r '.removed[]' ~/p2-ret.json | sort | diff - <(comm -23 ~/p2-ret-before.txt ~/p2-ret-after.txt)  # object files aside
$P2 snapshot g-after
```

Repeat on the mini (`ssh mini`, its own state).

Pass: exactly these deletions, no others: old unpinned keeps only its current
generation; recent, active and pinned keep current and previous; objects
referenced by a kept generation stay (every kept generation still materializes:
`rw threads materialize-source <root_id> --dest /tmp/p2-ret-check-N` for each
current root; delete the directory afterwards); the neutral archive
(`$STATE/conversation-archive`), the live drill repos, and provider stores are
untouched; disk use after is lower by about `bytes_freed`. Record both `.du`
numbers and `bytes_freed`.

## h. Picker: view popup and the `prefix e` cap row (R15)

View popup, with the mini thread present and no local pane for it:

1. `prefix o` opens the picker; the remote thread row is shown (under its
   worktree when present). Before pressing anything:
   `pgrep -fl 'rwthreads.py|ssh '` in another window shows nothing new from the
   picker itself (rows come from `feed.json`).
2. Press `ctrl-v` (or `C-a v`) on the row: the picker closes and a popup shows
   `rw threads show <id>` output. Press `enter` and `C-a T` on the row: nothing
   happens (no session, pane, or attach: compare `tmux list-sessions` and
   `tmux list-panes -a | wc -l` before and after).
3. Stale marker: `kill "$(cat $STATE/client/pid)"`, wait over two heartbeat
   intervals (2 minutes with the default 60 s), open the picker: rows grey.
   Restart the client with `~/.config/tmux/local-plugins/tmux-remote-workspaces/scripts/threads-launch.sh`.

Cap row: in the laptop config set `first_generation_cap_bytes` to `1000`,
create `~/Developer/p2-drill-cap` (git repo with `head -c 20000 /dev/urandom >big.bin`),
start `claudef` in it, send one prompt.

1. Within 30 s `rw threads list --json | jq '.threads[] | select(.root=="Developer/p2-drill-cap") | .error.code'`
   prints `"first_generation_over_cap"`; no source generation exists for it.
2. In a pane in that directory press `prefix e`: two rows, `first mirror
   refused: <size>, over the <cap> cap (largest: ...)` and `mirror anyway,
   allow this size once`. Select the second.
3. The error clears and a source generation appears within about 30 s.
   `rw status` shows the root unchanged (still local, no pending handoff).
4. Restore the cap (1073741824) and the config flags.

Pass: every step as described; neither row ever calls handoff; the view popup
never attaches or resumes a provider.

## i. Rollback

Run when P2 is finished or has failed:

```sh
# on each host (mini: ssh mini "$RWBIN threads mode off"):
rw threads mode off            # removes the override, stops this host's client and loop, removes feed.json
rw threads mode                # expect mode: off, source: config
pgrep -fl 'rwthreads.py' ; echo "exit $?"                              # expect no rows, exit 1
rw threads whoami; echo "exit $?"                                      # expect 7
test ! -e "$STATE/feed.json" && echo "feed removed"
git status --short tmux/local-plugins/tmux-remote-workspaces/config.json   # expect nothing
sleep 150; find "$STATE" -newermt '-140 seconds' -type f | head         # nothing new appears
```

Pass: no `client` or `mirror-loop` v2 process on either host; every
`rw threads` command exits 7; nothing under the state directory changes after
the processes stop; the picker shows no remote-thread rows; `rw status`,
`rw handoff` and `rw handback` behave as before P2. The v2 state directory can
stay (it is inert) or be removed with `rm -rf "$STATE"` on both hosts once
the evidence is saved; legacy handoff state is separate and untouched.
Remove `.p2-drill-marker` from the drill repos.
