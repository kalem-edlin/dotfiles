# Sandbox lag, shipped defaults (2026-11-26)

Same harness as `sandbox-lag-2026-11-25.md` (`../p2-sandbox-lag.sh periodic`,
fake two hosts, stub tmux, fake ssh, Watchman absent so only the periodic
passes run), after the mirror loop's defaults moved to 8 s (conversations)
and 25 s (sources), decision I30 in `docs/tasks/remote-thread-mirroring.md`.
The 2026-11-25 run used 10 s and 30 s passes and measured a conversation
maximum of 10.37 s, over D3's 10 s bound by the capture and push time.

| channel | mode | count | ok | max | p95 | bound |
|---|---|---|---|---|---|---|
| conversation | periodic | 20 | 20 | 7.77 s | 7.30 s | 10 s |
| source | periodic | 20 | 20 | 23.29 s | 23.28 s | 30 s |

No timeouts, errors or rejections. Raw log: `sandbox-lag-2026-11-26-periodic.jsonl`.
Real-host numbers come from drill (a) in `README.md`.
