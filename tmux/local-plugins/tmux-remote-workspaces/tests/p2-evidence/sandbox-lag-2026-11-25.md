# Sandbox lag evidence, 2026-11-25 (P2-P06)

Production intervals (conversation pass 10 s, source pass 30 s, Watchman
settle 2 s), the fake two hosts (stub tmux, fake ssh on one machine), a
laptop-controlled Claude thread on a throwaway git repo. 20 measurements per
channel and mode, made by `../p2-drill.sh lag ... --non-interactive` and run
by `../p2-sandbox-lag.sh`. Raw records: `sandbox-lag-2026-11-25.jsonl`
(`type: lag` lines, plus a snapshot before and after each mode).

The two modes ran concurrently in two independent sandboxes.

- `periodic`: Watchman absent (`RW_THREADS_WATCHMAN_BIN=none`); the loop's
  `status.json` reported `watch.mode: periodic`.
- `watchman`: a fake watchman delivered one settled event per source change,
  2 s after the change (the production settle); `status.json` reported
  `watch.mode: watchman`. Conversation passes are periodic in both modes by
  design (Watchman watches roots, not provider stores), so the two
  conversation rows are two samples of the same path.

Source changes: `p2-drill.sh` appends a line to `.p2-drill-marker` in the repo.
Conversation changes: a line appended to the Claude transcript by the sandbox
change command. Lag is measured to the first `rw threads list --json` poll
(every 0.5 s, relayed to the authority) that shows a new generation id for the
channel on the authority.

| channel | mode | count | timeouts | max (s) | p95 (s) | median (s) |
|---|---|---|---|---|---|---|
| source | periodic | 20 | 0 | 29.43 | 26.42 | 17.42 |
| source | watchman | 20 | 0 | 3.47 | 3.46 | 3.42 |
| conversation | periodic | 20 | 0 | 10.43 | 10.42 | 7.92 |
| conversation | watchman | 20 | 0 | 10.43 | 9.42 | 5.94 |

`summary` output over the raw file: no errors, no rejections, staging entries 0
in every snapshot.

## Reading the conversation numbers honestly

Source is within bound in both modes (periodic max 29.43 s against 30 s).
Conversation shows three values just over 10 s (10.427, 10.422, 10.426). The
poll-based number is an upper bound: each value is the time at which a 0.5 s
poll returned, and a poll through the fake ssh takes about 0.4 s, so the
resolution is about +/-0.5 s. To remove the poll from the picture, a separate
run of 20 conversation appends watched the authority's `generations/`
directory every 20 ms (periodic mode, production intervals, random gaps of
1-12 s between changes). Sorted, in seconds
(`sandbox-lag-2026-11-25.conversation-fs.txt`):

```
1.065 1.824 2.078 2.940 4.527 4.584 5.856 5.908 5.954 6.061 6.496 7.102 7.637 8.040 8.106 9.151 9.275 9.314 9.321 10.367
```

count 20, max 10.37 s, p95 9.32 s. So the true worst-case conversation lag is
the 10 s interval plus about 0.4 s of capture and push; it exceeds a strict
"at most 10 s" by that amount. Whether the bound means "interval" or "interval plus capture" is the driver's
call (the W9 brief allows capture time on top of the source bound). The source
maximum with Watchman absent is 29.43 s, inside 30 s with capture included.
