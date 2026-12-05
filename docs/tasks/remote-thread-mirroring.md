# Remote thread mirroring

Status: built in shadow mode on branch `peer-hosts-build` (2026-12-05). This document describes the peer topology, which is the design going forward. The older single-authority topology is still the default and keeps working until cutover, when it is deleted (see "Cutover"). Everything stays behind `thread_mirroring.mode`, which ships as `off`.

Related docs:

- `docs/tmux-remote-workspaces.md`: `rw` roots, ownership records and the legacy handoff.
- `docs/tmux-agent-sessions.md`: Claude and Pi state and the status taps.
- `docs/tasks/remote-owned-directories.md`: root ownership and provider adapters.

## Goal

An agent thread and its folder live on more than one Mac. Any peer can run the thread. A bot, driven by Kalem from his phone, can start a thread, be woken when it needs input, read it and push it forward with the laptop asleep. Copying happens in the background, so moving a thread never waits for a final copy, and no crash or partition throws work away silently.

Non-goals: mirroring dependencies, build output or caches (D10); zero loss after an abrupt sleep or network loss (D3); a bot, ntfy or webhook client inside the core (D7); merging diverged work automatically (D26).

## The model

Nouns:

- **Peer**: a host that can own threads. The laptop and the mini.
- **Observer**: a host that only reads. The Grok Bot box.
- **Root**: a folder `rw` mirrors. A git worktree or a plain folder.
- **Thread**: one Claude or Pi conversation running in a root.
- **Owner**: the one peer that runs a root and its thread.
- **Checkpoint**: a root's files and its thread's transcript, captured together.
- **Light state**: thread records, status events, transcripts and file maps.
- **Recovery copy**: content kept aside because it differed from the winner.

Rules:

1. Each root has one owner, and its thread follows it.
2. The owner runs the agent, writes status and fires webhooks. No other host does.
3. Ownership is a claim `(epoch, host id)`. The higher claim wins.
4. The owner regularly saves a checkpoint to the other peers.
5. Light state is copied to every host. File contents and subscription secrets never reach an observer.
6. A take moves ownership to another peer, starting from the newest checkpoint.
7. Differing content is preserved as a recovery copy. It is never merged or deleted.
8. A host outside the roster runs `ssh <peer> rw threads ...`.

## Hosts

The roster is `thread_mirroring.peers`, an ordered list of `{alias, host_id, role}` with role `peer` or `observer` (B4). `alias` is the SSH destination and display name; `host_id` is a lowercase UUID that never changes and breaks ties. Order is routing order only. A duplicate or malformed entry makes the roster invalid, which blocks every mutation (exit 7) while reads still run.

A host knows itself by `$STATE/peer/host-id`, written once by `rw threads peer-init <alias>` (B5). It refuses to change an existing ID. Every peer-to-peer call carries the roster's membership fingerprint (sha256 of its canonical JSON); a mismatch refuses the call with `membership_mismatch` and shows in `rw threads peer-doctor` (B6).

The observer receives everything except file contents and subscription secrets. That includes full raw transcripts, journals with messages and caller tags, status and file maps (Kalem, 2026-12-05). It never owns, takes, starts or runs a thread and never runs a hook. On an observer, `start`, `send`, `take`, `subscribe`, `unsubscribe`, `watch` and every transfer command exit 7 with `observer is read-only`.

All host traffic is OpenSSH over the tailnet with the existing aliases (D18).

## Ownership

One rule: the root has an owner, and its thread follows it (D22).

The store keeps two records that always move together: a thread claim on the thread record (`controller`, `control_epoch`, `owner_host_id`, B8) and a root claim in `peer/root-claims/<root_id>.json` (`root_epoch`, `owner_host_id`, `thread_id` or null, B9). Both order by `(epoch, host id)`; between equal thread claims the higher `rev` wins. `start` and `take` set both. A host writes only while it holds both winning claims. A losing claim is logged to `peer/claim-history.jsonl`.

A root holds at most one live thread. `start` on a root held by another thread is refused unless that thread is `done` and its pane is gone, in which case the new thread adopts the root claim.

Two isolated peers can both write before they see each other's claim. The rule converges once they talk but does not prevent it; preventing it would need a quorum, which would stop one reachable peer from taking. Recovery (below) contains the damage instead.

## Roots

Every `rw threads` root mirrors under one rule, with or without a thread (D24). `rw threads roots add <dir>` admits a plain folder or a git worktree with no thread; `rw threads roots [--json]` lists roots with owner, latest checkpoint, holders, map age and recovery records (B21). A plain folder mirrors exactly as a git root does.

What travels is set by the global `mirror-ignore` file beside `config.json` (D9). Excluded matter stays where it is and is rebuilt by the owner when needed (D10). Submodules travel as nested roots (D11). A root under `never_mirror` cannot enter the registry: `start`, `take` and `roots add` refuse it (D12).

## Copying

**Light state** (D25). The owner keeps a file map per root: path, type, mode, size, mtime and content hash, rolled up into one folder fingerprint (B16). A stat cache rehashes only changed files. Maps are rescanned on status changes, every `light_scan_seconds` (5) while a thread is `working`, and on the safety pass. The file map and the checkpoint use the same folder fingerprint, so "map newer than checkpoint" compares like with like. Open thread transcripts (working, awaiting, recently done, or pinned) are copied as append deltas, resent whole after a rewrite (B17).

**Replication** (B11). `peer-sync` swaps digests with each reachable peer and exchanges what either side lacks or holds older. Import is idempotent: events dedupe by `event_id`, keyed records apply the claim order, tombstones beat their records. An imported event wakes local watches but never runs a hook. Every local commit, claim change or subscription change kicks a sync.

**Observer feed** (D28, B18). The Grok Bot box accepts no inbound SSH from the Macs, so the observer pulls. `rw threads observer-follow` on the observer holds one `ssh <peer> rw threads observer-feed` stream per peer and reconnects with its cursor. The feed sends threads, claims, events, maps and transcript deltas, then each later change. The observer's receiver rejects any record outside an allowlist, so subscriptions, secrets and file contents cannot land there even by mistake.

**Checkpoints** (D23, B20). After a turn starts or ends, and on the safety pass every `safety_pass_seconds` (120), the owner captures a source generation and, for a thread, a conversation generation under the same claims, then writes one checkpoint record pairing them with the folder fingerprint and transcript fingerprint. It pushes both payloads to every other peer. A peer adds itself to the checkpoint's `holders` only after both payloads verify locally, and only a holder can be a take destination.

**Peer loop** (B19). `rw threads peer-loop` is the one daemon per peer: syncs, light scans, heavy captures and pushes, retrying an unreachable peer after 15, 30 and 60 seconds. The tmux plugin launcher starts it on peers and starts `observer-follow` on observers.

## Take

`rw threads take <id>|--root <dir> --to <alias> [--when now] [--force]` (D23, B22). Any peer accepts it and routes to the destination.

- **Clean take**, owner reachable: the owner refuses a `working` thread unless `--when now`, stops the provider, captures and pushes a checkpoint, and moves both claims to the destination. The destination materializes the checkpoint and resumes the provider in a `rwt-<id8>` tmux session.
- **Forced take**, owner unreachable: the serving peer syncs with every reachable peer and picks the newest checkpoint the destination holds. It prints a report: the owner's last status and its age, the checkpoint time, and whether the file map or transcript is newer than the checkpoint. Without `--force` it stops there (exit 2). With `--force` it refuses a `working` last status unless `--when now`, then claims `(highest epoch seen + 1, destination)` and materializes.

No checkpoint means no take (exit 1). Materializing never overwrites unknown content at the destination: anything that matches no known tree is preserved first. Exit codes: 0 taken, 1 refused, 2 pending, 6 unreachable, 7 `never_mirror` or observer, 44 unknown thread.

## Recovery

Differing content is preserved, never merged or deleted (D26, B23). It happens in two places:

- **At the destination of a take**, before the checkpoint is materialized over content that matches no known tree.
- **At a returning owner** that learns it lost (at the next peer-loop pass or `peer-sync`). It stops the stale provider and compares its live folder fingerprint and transcript with the checkpoint the winner took. Any difference is preserved.

A git root's content is committed from a temporary index (tracked and untracked files) and kept at `refs/rw-recovery/<key>/<recovery_id>` in the root's repository, with a bundle so the ref survives the take swapping in the checkpoint's `.git`. A plain folder is copied to the sibling directory `<root>.rw-recovery-<recovery_id>`. A returning owner also keeps its transcript at `peer/recovery/<recovery_id>/session.jsonl`.

Each one gets a record `peer/recovery/<recovery_id>.json` naming the side (winner or loser), both claims, the base checkpoint and which fingerprints differed. `show` and `roots` list them. Cleanup is by hand.

Not captured: git-ignored files, the real index, stashes and submodule contents of a git root. A clean take's old owner never learns it lost, so edits it makes after its release checkpoint are not detected.

## Status, journal and wakes

Statuses are `working`, `awaiting` and `done` (D8), published by the Claude and Pi taps from the same lifecycle signals as tmux agent state. Only the owner commits status. Each event carries `event_id`, `origin_host_id`, `origin_sequence`, `thread_id`, `status`, `message`, `caller_tag`, `root` and an opaque `cursor` (B10). Consumers pass the cursor back unchanged with `--after`; a decimal `--after` is refused in peer topology (exit 64).

**Message.** A `working` event has no message. An `awaiting` or `done` event, a wake and `show` carry all assistant text the agent produced since the last prompt sent to the thread, not only its final message, so a status summary followed by turns that only react to background or subagent notices is still delivered. Thinking, tool arguments and tool results are excluded. Past 64 KiB the tail is kept behind a `[... N earlier bytes cut ...]` marker and `message_truncated` is true. Task notifications, system reminders and tool results are not prompts, so they do not reset the text. This works for `claudef` and `pif` transcripts.

**Wakes** (D20, D29, B15). A bot waits by `subscribe`, never by polling:

```text
rw threads subscribe <id>|--all --until <status>[,<status>...] --url-file <file>|-
                     [--tag <opaque>] [--ttl <seconds>] [--after <cursor>]
rw threads unsubscribe <subscription-id>
```

The first line of the file is the URL. Optional lines `auth=bearer` or `auth=hmac`, `secret=<value>` and `header=<name>` add `Authorization: Bearer <secret>` or a Stripe-style `t=<unix>,v1=<hex HMAC-SHA256 of "<unix>.<body>">` header (default `Stripe-Signature`). The URL and secret travel only on that file or stdin, never in argv, environment or logs, and rest in 0600 files. If the thread already matches, subscribe prints `{"result":"matched",...}` and registers nothing; otherwise it prints `{"result":"armed",...}` with a baseline cursor. A subscribe through a non-owner peer is forwarded to the owner and exits 6 if the owner is unreachable.

Subscriptions replicate to peers only. The owner claims a matching subscription in the same lock as the event commit, by writing a tombstone `(subscription_id, event_id)`, and runs the one global `on_status` hook (D7). The shipped `hooks/on-status-webhook` POSTs `{thread_id, status, message, message_truncated, caller_tag, tag, subscription_id, event_id, sequence, root, host, occurred_at, cursor}`. There is no retry; a missed wake is recovered with `watch --after <cursor>`. During a partition two isolated owners may both deliver; consumers dedupe by subscription and event ID.

## Commands

| Command | What it does |
|---|---|
| `start --root <dir> --provider claude\|pi [--worker <alias>] [--caller-tag <s>] --prompt-file <f>\|-` | Creates the thread on the serving peer (or `--worker`), starts a detached `rwt-<id8>` tmux session and types `claudef`/`pif --session-id <sid> "<prompt>"`. Prints `thread_id`, `session_id`, `owner`, `cursor` (B13) |
| `send <id> --prompt-file <f>\|-` | On the owner, bracketed-pastes the prompt into the thread's pane and presses Enter. Prints the cursor before the paste. Refuses a thread whose pane it did not start (`no_pane`) or that is gone (B14) |
| `subscribe`, `unsubscribe` | Webhook wakes, above |
| `watch [<id>] [--after <cursor>] [--until <statuses>]` | Streams events, or blocks once until a status matches. Peers only |
| `show <id> [--json]` | Status and message, with `source`, `served_by`, `fresh`, `age_seconds` and recovery records |
| `list [--json]` | One row per thread |
| `take` | Above |
| `roots`, `roots add <dir>` | Root registry |
| `pin`, `unpin <id>` | Keeps a thread open for transcript copying (D1) |
| `mode [off\|shadow]` | Host-local mode override; `off` stops this host's loops (I32) |
| `peer-init`, `peer-doctor`, `peer-sync`, `peer-loop`, `observer-follow` | Identity, health, replication and daemons |
| `peer-sandbox init` | A separate state directory and wrapper for live validation (B26) |

Routing (D27, B12): reads serve from the local merged store and report `served_by` and `fresh` (true when this host owns the thread or synced with its owner within `peer_fresh_seconds`, 120). A mutation runs on the owner, locally or relayed over SSH; an unreachable owner gives exit 6, or the forced-take path for `take`. Refusals are JSON on stdout `{"result":"refused","reason":...}` with exit 1. Other exit codes: 6 unreachable, 7 mode, observer or blocked roster, 10 expired cursor, 44 unknown, 64 usage.

## Configuration

```json
"thread_mirroring": {
  "mode": "shadow",
  "topology": "peer",
  "peers": [
    {"alias": "laptop", "host_id": "<uuid>", "role": "peer"},
    {"alias": "mini", "host_id": "<uuid>", "role": "peer"},
    {"alias": "grokbot-user-156026500", "host_id": "<uuid>", "role": "observer"}
  ],
  "recent_days": 30,
  "on_status": ["hooks/on-status-webhook"],
  "on_status_timeout_seconds": 5,
  "first_generation_cap_bytes": 1073741824,
  "never_mirror": ["Developer/tools", "Developer/ghidra_proj"],
  "safety_pass_seconds": 120
}
```

`topology` is `"authority"` (default, and for any unknown value) or `"peer"` (B1). Peer topology runs in `shadow` mode: threads and roots in the peer store are fully peer managed, while legacy `rw` ownership records, panes and `rw handoff` are never read or written (B2). `control` mode is refused with exit 7. The peer store is `$STATE/peer/`, where `$STATE` is `THREAD_MIRROR_STATE_DIR` or `~/.local/state/thread-mirror-v2` (B3).

Peer code reuses the authority machinery: on a peer `Env.is_authority()` is true and the store roots at `peer/`, so each peer is the local authority for what it owns (B7). The authority-era implementation decisions it still relies on are I1 (mode gate), I6 and I7 (taps and status normalization), I9 (FIFO waits), I11 (hook runner), I21 and I22 (generation payload and fingerprint), I32 (mode override) and I33 (hook path); their text is in history.

## Cutover

The authority topology keeps working until this cutover (D30):

1. Finish or abandon every open thread in the authority store. Its subscriptions are not carried over; bots subscribe again against peer threads.
2. Stop the old loop: `rw threads mode off` on each host stops the laptop client and mirror loop.
3. Add the roster and `"topology": "peer"` to `config.json`, run `rw threads peer-init <alias>` on every host, then `rw threads mode shadow`. The launcher starts `peer-loop` on peers and `observer-follow` on the observer.
4. Delete the authority topology in code, with no switch kept: the authority store and laptop client, `feed.json` and its picker rows, the decimal cursor path and the off-roster relay. The old `authority/` state directory is left unread and can be removed by hand.

There is no importer, no cutover marker and no soak drill.

## Testing

One smoke file, `tests/test_threads_smoke.sh`, runs in under a minute (B24, B25). It uses simulated hosts in one sandbox: each with its own HOME and state directory, a fake ssh that dispatches by alias and can cut hosts off, and a fake tmux. Live validation runs through a `peer-sandbox init` wrapper so the default `thread-mirror-v2` namespace and its loops are never touched (B26). Problems found in real use get fixed then; no large test suites.

## Decision record

Decisions that still hold. Superseded ones are listed under "History".

- **D1** Open threads (working, recent within `recent_days`, or pinned) have their transcripts copied. `pin` and `unpin` change only that.
- **D3** Copying never blocks the agent. A checkpoint follows each turn start and end within seconds; changes outside a turn are caught by the two-minute safety pass. An abrupt loss can cost the work since the last checkpoint.
- **D6** A thread has a stable UUID owned by the mirror; provider session IDs are bindings. An optional caller tag is opaque data, never code.
- **D7** Status events are the source of truth. One optional global `on_status` command, run by the owner, turns events into notifications. No per-thread hooks, no built-in delivery.
- **D8** Statuses are `working`, `awaiting`, `done`, independent of tmux attention state. Messages carry all assistant text since the last prompt, tail kept when large.
- **D9** One global `mirror-ignore` file in dotfiles decides what is kept out of the mirror; no `.gitignore` edits.
- **D10** Excluded matter is rebuilt on demand by the owner. A first generation over `first_generation_cap_bytes` is refused until `mirror-now --allow-size`. LFS objects never travel.
- **D11** Submodules travel as nested roots.
- **D12** `never_mirror` roots cannot enter the root registry; status still publishes for a local thread there.
- **D18** All host traffic is OpenSSH over the tailnet, using the existing aliases.
- **D20** Wakes are opaque webhook registrations stored by the core and delivered by the hook; bearer and Stripe-style hmac auth, secrets only on stdin or a file.
- **D21** Two roles: peer and observer. A host outside the roster ssh's to a peer.
- **D22** The root has an owner and its thread follows it; the higher `(epoch, host id)` wins.
- **D23** A checkpoint (files and transcript captured together) is the only thing a take starts from. Clean take when the owner is reachable; forced take with a report and `--force` when not.
- **D24** Every root mirrors under one rule, git or plain, with or without a thread.
- **D25** Light state goes to every host as it changes; file contents and subscription secrets never reach an observer.
- **D26** Differing content at a take destination or a returning owner is kept as a git recovery ref or a sibling folder, with a record in `peer/recovery/`. Never merged or deleted.
- **D27** Events dedupe by `event_id` and order per origin; cursors are opaque. Reads serve locally; mutations run on the owner.
- **D28** The observer pulls a feed from each peer and serves `list` and `show` from its copy. It is never an owner or a wake path.
- **D29** Subscriptions replicate to peers only and are claimed and delivered by the owner. A duplicate wake during a partition is accepted.
- **D30** Cutover is plain: finish or abandon threads, stop the old loop, switch to peer topology, delete the authority path.

## Risks

- **R18 Lost wake.** A failed POST is not retried; pair `subscribe` with a later `watch --after`.
- **R21 Split brain.** A forced take during a partition can leave two writers until they meet. Recovery keeps both trees but cannot undo side effects of two agents.
- **R22 Light-state cost.** Hashing and transcript copying use CPU, bandwidth and observer disk.
- **R23 Secrets on every peer.** Every peer stores subscription targets and secrets.
- **R24 Duplicate wake.** Isolated owners can both POST one event.
- **R25 Recovery growth.** Recovery copies and replicas are never pruned.
- **R26 Membership drift.** A differing roster blocks mutations rather than guessing.
- **R27 Observer sensitivity.** The observer holds full transcripts, which can contain secrets the agents read. Kalem accepted this on 2026-12-05.
- **R28 Peer fan-out.** Every peer stores every root's checkpoints, so storage and first-sync traffic grow with the peer count.

## Not built / later

- Prompt queueing: `send` to an unreachable owner exits 6.
- Observer pull over a held stream; may become a timer pull over `peer-sync`.
- Pruning of replicas, generations and recovery copies.
- Peer `control` mode, which would fold `/remote-handoff`, `rw handoff`, `handback` and `reclaim` into `take`.
- A sleep trigger for checkpoints in the peer loop.
- Deferred from the 2026-12-05 over-engineering review, to revisit at cutover or on live evidence:
  - F2: the observer's own streaming transport (about 500 lines) beside digest and exchange; replace it with a timer pull if it misbehaves.
  - F3: file maps carry a per-file list nobody reads.
  - F5: checkpoint holders bookkeeping.
  - F7: clean take is a separate protocol from forced take.
  - F8: transcript deltas are over-built (generations, anchors, chunk hashes).
  - F10: authority vocabulary and about 25 topology branches in peer code; removed when the authority path is deleted.
  - F11: duplicated plumbing (two tmux helpers and env vars, a copied daemon, dead guards).
  - F12: knobs, caps and test seams for cases that will not happen; add no more.
  - F13: tests that prove properties nobody needs; replaced by the smoke file.
  - F14: three tombstone kinds for subscriptions.

## History

- 2026-11-22 to 2026-11-28: one always-on authority (the mini) owned all control records, the journal and hooks; the laptop held a client stream and wrote `feed.json` for picker rows. Built P0 to P2 in shadow mode, then event-driven sync, `rw threads mode` and webhook subscriptions.
- 2026-12-04: redesigned around equal peer hosts and an observer. 2026-12-05: built as W1 to W5 against contract B1 to B26, then cut to this document.
- Superseded and moved to history: D2, D4, D5, D13 to D17 and D19 (authority, laptop client, picker rows, absent-controller take), the importer of the old D30, implementation decisions I1 to I44, build findings F1 to F17 (a separate series from the review's), risks R1 to R20 and R29, K1 to K4, operator steps S1 and S2, and phases P0 to P5.
- Full text: `git show 60701d4:docs/tasks/remote-thread-mirroring.md` for the authority-era design and the peer redesign, and `git show e6c38eb:docs/tasks/remote-thread-mirroring.md` for the build contract and the W1 to W5 build notes.
