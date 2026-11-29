# Sandbox lag, event-driven loop, production settings (2026-11-28)

Harness: `../p2-sandbox-lag.sh all <log> 25 20 8` (fake two hosts, stub tmux,
fake ssh, throwaway repos, the laptop client and both mirror loops running for
real, no power listener). Samples are taken by `../p2-drill.sh`, which reads only
the journal events (`rw threads watch`) and `rw threads list --json`.

## Events run: production settings

Safety pass 120 s, coalesce window 1 s, nothing overridden. Each sample is one
fake turn played through the publisher spool as the hooks send it:
`UserPromptSubmit` (a committed `working` event), a few seconds of work,
`Stop` (the `awaiting` event). Lag is measured from the `awaiting` event's
`committed_at` to the first poll (every 0.5 s, relayed `list --json`) that shows
a new generation id on the authority.

| channel | what changes | count | ok | max | p95 | bound |
|---|---|---|---|---|---|---|
| conversation | the turn's transcript lines (4 s turn) | 25 | 25 | 1.70 s | 1.69 s | 10 s |
| source | a marker edited 8 s into a 14 s turn | 25 | 24 | 2.52 s | 2.52 s | 30 s |

The 23rd source sample was a `before_event` (a safety pass landed between the
marker and the turn's end and promoted it first) and is not counted, as the
drill defines. No timeouts, errors or rejections. Both channels land about one
coalesce window plus the capture after the event; the poll resolution (0.5 s)
is inside the numbers.

Pass durations from the loop log (`pass <reasons>: <s> s`, the pass body only,
without the 1 s coalesce wait), laptop:

| pass | count | median | p95 | max |
|---|---|---|---|---|
| status (a turn start or end: conversation snapshot and source capture of the one thread; logged `feed,status` because the generation registration of the previous pass kicks the feed too) | 101 | 0.58 s | 0.98 s | 1.02 s |
| feed (pull pass: a new control revision, nothing to pull) | 101 | 0.01 s | 0.04 s | 0.04 s |
| safety (full pass, nothing changed) | 4 | 0.30 s | 0.67 s | 0.67 s |
| start | 1 | 1.14 s | | |

The authority's passes are 0.00 s (no thread it controls). The status passes
here carry a few-line repo and a small transcript; a large transcript costs one
copy of its size (R12).

## Idle run: a change with no status event (safety interval shortened)

Safety pass SHORTENED to 20 s for this run so it finishes in minutes; no status
event is sent. A transcript append (conversation) or a marker write (source) is
measured from the change to the new generation.

| channel | count | ok | max | p95 | bound (20 s safety + one pass) |
|---|---|---|---|---|---|
| conversation-idle | 8 | 8 | 16.79 s | 16.79 s | about 21 s |
| source-idle | 8 | 8 | 20.30 s | 20.30 s | about 21 s |

Nothing was promoted before the safety pass: every sample waited for it (the
lags are 13 to 20 s because each change came shortly after the previous
promotion, which was itself a safety pass, so it waited most of an interval). Production is the same with
120 s, so about 2.5 minutes. `test_threads_mirror_loop.sh` proves the same
with a 8 s interval and a stricter check (a quiet loop promotes nothing in the
first 3 s, the safety pass promotes it).

Raw log: `sandbox-lag-2026-11-28-events.jsonl` (snapshot, 25 + 25 turn samples,
snapshot, 8 + 8 idle samples, snapshot). Real-host numbers come from drill (a)
in `README.md`; real sleep delivery is drill (b) (`power-events.js` was
exercised here only through its own posted notifications).
