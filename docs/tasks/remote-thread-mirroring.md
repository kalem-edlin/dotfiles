# Remote thread mirroring and control

Status: design accepted. P0 and P1 are built in shadow mode (2026-11-22, contract below). P2 is built in shadow mode with its automated proofs passing (2026-11-25, "P2 build outcomes" at the end); its real-host drills are still pending. The 2026-11-28 revision (event-driven sync, `rw threads mode`, wake-up registrations) replaces its timed passes. The 2026-11-24 revision (heavy roots, shared control plane) is accepted and amends P2 to P4. The first 2026-12-04 revision adds optional authenticated webhook wake-ups. The final 2026-12-04 revision, "Peer hosts, uniform root mirrors and observer state" at the end, removes the single authority and supersedes the topology-specific decisions and implementation contracts named there. Everything stays behind the `thread_mirroring.mode` flag with current `rw` behavior as the default until the revised validation phases pass.

Related current-system documentation:

- `docs/tmux-remote-workspaces.md`: current `rw` ownership, transfer, endpoints, and handoff behavior.
- `docs/tmux-agent-sessions.md`: current Claude and Pi state classification.
- `docs/tasks/remote-owned-directories.md`: current root ownership and provider adapter contracts.

## Intent

Make an agent thread and its worktree available on both the laptop and the configured always-on authority, which is the `mini` worker today. A handoff changes which host controls the thread and resumes from the latest complete mirror. It does not copy the workspace synchronously.

The system must:

- keep working when the laptop is asleep or offline and the authority owns the thread;
- mirror uncommitted, staged, untracked, and conversation state without mirroring dependencies, build output, DerivedData, or caches;
- prevent two threads or hosts from writing the same thread or worktree;
- preserve the current `/remote-handoff to mini` and `/remote-handoff back` user actions;
- expose generic thread status and inspection interfaces that do not depend on Grok Bot or any other consumer;
- let consumers block for a status condition instead of polling in loops;
- support an optional opaque caller tag so an external agent driver can correlate a thread it started;
- tolerate the accepted loss windows rather than blocking a handoff for a final copy; and
- prove the new path in shadow mode before it controls any existing `rw` handoff; and
- let an external agent (driven by Kalem from his phone) read, decide and push focus-agent work forward through the always-on authority, over the tailnet, with the laptop asleep (goal added 2026-11-25, see "Agent paths with the laptop asleep").

`mini` is deployment configuration, not a code-level assumption. The design calls it the authority so another always-on worker can replace it later.

## Non-goals

- No dependency, build-output, DerivedData, or cache mirroring.
- No zero-loss guarantee after abrupt sleep, power loss, or network loss.
- No built-in Grok Bot routing, webhook client, ntfy client, or caller-tag interpretation in the core. The core stores and hands over opaque wake-up registrations (D20); delivery belongs to the `on_status` command, and the shipped `hooks/on-status-webhook` is such a command, replaceable without touching the core (revision 2026-11-28).
- No per-thread executable hooks.
- No live polling or streaming of partial assistant output while a thread is Working.
- No replacement of provider transcript formats with a new conversation format.
- Lane 2, status-only synchronization without source and conversation mirroring, is dropped.

## Decisions

### D1 Mirror active, recent, and pinned work

A thread and its root stay in the hot mirror while the thread is active, was active within the configured retention window, or is explicitly pinned. The default recent window is 30 days.

`rw threads pin <id>` pins the thread, its conversation, and its associated root. `rw threads unpin <id>` restores automatic retention. A root remains pinned while any thread associated with it is pinned.

Never delete the authoritative working copy when pruning a mirror. Pruning removes only non-owner mirror generations and hot conversation material that can be recovered from the archive.

### D2 Lock the thread and the worktree

The authority owns the control records. Each thread has one controller and a monotonically increasing control epoch. Each worktree has one writer lock held by one thread. A host may write only when both its thread epoch and worktree lock are current.

A process validates its epoch before starting another agent turn. A turn already in progress may settle after temporary authority loss, but no new turn or ownership change starts until the authority is reachable. Control records do not expire into a second writer automatically.

### D3 Accept bounded, non-blocking loss windows

Mirroring is event-driven (amended 2026-11-28, I34). A conversation generation is promoted within 10 seconds and a source generation within 30 seconds of the committed status event that triggers it (a turn start or end), and a handoff or take mirrors before control moves. A change made outside any turn is promoted within the safety interval (`safety_pass_seconds`, 120) plus one pass, about 2.5 minutes. Mirroring, status publication, and hooks never block the agent loop.

A best-effort sleep notification may start one bounded mirror pass, but must not delay sleep. Reconciliation runs after wake. An abrupt loss may omit the work since the last turn boundary or safety pass.

### D4 Archive conversations once, then maintain the hot set

Seed the existing Claude and Pi conversations into a neutral archive once. After seeding, continuously mirror only active, recent, and pinned threads. Provider-specific paths are rewritten only when materializing a conversation for resume on a host.

The initial archive is separate from the hot set and can be removed manually without changing thread control records. The system does not repeatedly copy unchanged historical conversations.

### D5 Preserve the handoff command surface

Keep `/remote-handoff to mini` and `/remote-handoff back`. With the prototype disabled they use current `rw` behavior. In control mode they request an epoch and lock transfer, then resume from the latest complete source and conversation generations.

The command returns after the authority accepts the request. Transfer and resume continue in the background. The destination starts only after the previous controller is quiescent and both locks transfer. It never waits for a final mirror pass. If no complete destination generation exists, the request fails instead of falling back to an inline workspace copy.

### D6 Use stable mirror-owned thread identity

Every managed thread has a stable UUID owned by the mirror. Claude and Pi session IDs are provider bindings, not the cross-host identity.

An optional caller tag is an opaque UTF-8 string stored in the neutral thread record. The core never treats it as a bot name, URL, command, topic, or credential.

Resume, handoff, mirroring, and `chat-move` preserve the thread ID and caller tag. A fork gets a new thread ID and clears the caller tag unless its creator explicitly supplies one. An imported existing thread has no caller tag unless one is supplied during import.

### D7 Keep the event journal authoritative and notifications generic

The authority keeps the durable status event journal. `rw threads watch` is the supported blocking interface, both as a continuous stream and as a one-shot wait for a status condition. One optional global `on-status` command can turn committed events into HTTP posts, ntfy publications, or another consumer-specific action.

Every consumer has two wake paths without a polling loop: keep a blocking watch process that returns when its condition is met, or receive a push from the global hook. The hook is a best-effort wake hint, not a second source of truth. Recovery always comes from the journal. There is no built-in webhook or ntfy delivery and no per-thread command.

### D8 Separate semantic thread status from tmux attention state

The canonical thread statuses are:

- `working`: an agent turn or its background work is active;
- `awaiting`: the completed assistant response requires human input; and
- `done`: a turn completed without an Awaiting indication.

Done is emitted regardless of pane visibility. The existing tmux `finished` versus `idle` behavior remains an attention-display concern and does not suppress or rewrite the canonical Done event. Focusing a pane creates no thread-status event.

Working events contain no assistant message. Awaiting and Done events contain only user-visible assistant text, capped at 64 KiB. A capped message sets `message_truncated` to true. Thinking, tool arguments, tool results, terminal control sequences, and internal metadata are excluded.

## Prototype flag and isolation

Add this configuration under `tmux/local-plugins/tmux-remote-workspaces/config.json`:

```json
{
  "thread_mirroring": {
    "mode": "off",
    "authority": "mini",
    "recent_days": 30,
    "on_status": ["hooks/on-status-webhook"],
    "on_status_timeout_seconds": 5,
    "safety_pass_seconds": 120
  }
}
```

(`on_status` and `safety_pass_seconds` as amended 2026-11-28; the tracked file also carries the P2 keys. A host changes its mode with `rw threads mode`, which writes a host-local override instead of editing this file: I32.)

Modes:

- `off`: current `rw` behavior is unchanged. No mirror-v2 background work runs.
- `shadow`: build mirrors, thread records, the journal, and inspection commands in an isolated state namespace. Existing handoff commands still use current internals.
- `control`: handoff commands use epochs, locks, and complete mirror generations.

Use a separate `thread-mirror-v2` state namespace during the prototype. Shadow mode must not mutate current ownership records, provider stores, panes, or handoff behavior. Moving from `control` back to `shadow` or `off` requires first materializing the latest owner state through an explicit safe rollback; it must never silently expose a stale copy.

## Mirror model

### Source generations

Only the current worktree owner publishes source generations. Extend the existing Git-aware transfer so each generation contains committed, staged, unstaged, untracked, and required Git administrative state. Include ignored source and environment files unless they match a hard exclusion.

Hard exclusions include:

- dependency directories such as `node_modules`, Pods, and virtual environments;
- build outputs such as `build`, `dist`, `.next`, and `target`;
- Xcode DerivedData;
- tool and worktree caches; and
- `rw` backup, staging, and prior mirror-generation directories.

Build into staging on the destination, validate it, and atomically promote a complete generation. A half-written worktree or `.git` state must never become resumable. Dependencies and generated artifacts are rebuilt on the controlling host.

Capture an active root when one of its threads commits a status event, on sleep, on handoff or take, and on the safety pass (D3, I34). A generation records its source host, thread epoch, root identity, creation time, and content fingerprint.

### Conversation generations

Snapshot active Claude and Pi conversations through their provider adapters on the same triggers as sources (D3, I34). Store neutral archive metadata separately from the provider files. Materialize a host-specific provider session only during resume, applying the existing home, project-slug, and cwd rewrites.

A conversation generation records the mirror thread ID, provider binding, source host, control epoch, creation time, and content fingerprint. Promotion is atomic. A generation from an old epoch may be retained for diagnosis but cannot become the current resumable generation.

### Tiny control state

Publish control and mirror metadata on change, with a periodic 60-second reconciliation. At minimum a thread record contains:

- stable thread ID and optional caller tag;
- provider and host-specific provider bindings;
- home-relative root identity;
- controller, control epoch, and worktree-lock identity;
- latest complete source and conversation generations;
- canonical status and status sequence;
- last activity time and pin state; and
- pending handoff or recovery error, when present.

State directories and files are private to the user. Conversations, environment files, and event messages may contain secrets.

## Status publication and journal

Use the same provider lifecycle signals that currently publish tmux agent state. Do not scrape the terminal or poll tmux options for status transitions.

- Claude: derive Working from prompt/turn start and in-flight work, Awaiting from the existing exact final marker or an explicit question prompt, and Done from `Stop` with no Awaiting marker.
- Pi: derive Working from `agent_start` and held background work, Awaiting from the existing marker or UI prompt, and Done from `agent_settled` with no Awaiting marker.

Only the host holding the current thread epoch may publish. A laptop-side publisher first records an event in a private local spool and sends it to the authority asynchronously. The authority rejects stale epochs and deduplicates replayed event IDs. Authority-local events use the same ingestion path without SSH.

The journal is append-only and ordered by an authority-assigned sequence. Each status event contains:

```json
{
  "event_id": "uuid",
  "sequence": 42,
  "thread_id": "uuid",
  "thread_status_sequence": 7,
  "occurred_at": "RFC3339 timestamp",
  "committed_at": "RFC3339 timestamp",
  "host": "configured host alias",
  "control_epoch": 3,
  "provider": "claude|pi",
  "root": "home-relative path",
  "caller_tag": "opaque string or null",
  "status": "working|awaiting|done",
  "message": "string or null",
  "message_truncated": false
}
```

`message` is null for Working. Events are ordered globally by `sequence` and within a thread by `thread_status_sequence`. Delivery is at least once across a watch reconnect, so consumers deduplicate by `event_id`. Re-ingesting the same event does not append it or run the hook again.

Retain journal events for at least the configured recent window. If a streaming watch requests an expired cursor, it reports a cursor-expired record followed by the current matching thread snapshots before continuing with live events. A one-shot watch with an expired `--after` cursor exits non-zero with one machine-readable cursor-expired object; the consumer can then restart without `--after` to atomically check the current state and wait.

## Thread CLI

### `rw threads watch`

```text
rw threads watch [<id>] [--after <sequence>]
                 [--caller-tag <opaque-string>] [--status <status>]
rw threads watch <id> --until <status>[,<status>...] [--after <sequence>]
```

Without `--until`, the command emits newline-delimited JSON and remains blocked for new committed events. With `--until`, it is a blocking one-shot: it exits successfully after writing the single event JSON object whose status first matches the requested set. For example, `rw threads watch <id> --until awaiting,done` can run as a background SSH process and return the moment the thread needs input or finishes.

A one-shot watch checks the thread's current committed status and establishes its journal position as one atomic authority operation, so an event cannot land between the check and the wait. If the current status already matches, it returns that status's latest event immediately. Supplying `--after` asks for the first matching event newer than that sequence instead, which lets a consumer wait for a later turn rather than receive the current state.

The command runs directly on the authority. A laptop invocation transparently connects to the configured authority, while a remote consumer can run it through its own outbound SSH connection. The authority does not require inbound SSH access to the consumer.

A streaming consumer persists the last processed sequence, reconnects with `--after`, and deduplicates by `event_id`. A one-shot consumer may be supervised and restarted after an SSH failure with the same cursor. Neither mode requires a timed polling loop.

### `rw threads subscribe` and `unsubscribe` (D20)

```text
rw threads subscribe <id>|--all --until <status>[,<status>...] --url-file <file>|-
                     [--tag <opaque>] [--ttl <seconds>] [--after <sequence>]
rw threads unsubscribe <subscription-id>
```

The webhook counterpart of a one-shot watch, for a consumer that cannot keep a process or an ssh connection open. It makes the same atomic check: when the thread already matches (or, with `--after`, a matching event newer than that sequence exists) it prints `{"result":"matched","event":...}` and registers nothing; otherwise it stores a registration and prints `{"result":"armed","subscription_id","thread_id","statuses","after","expires_at"}`. The URL is read from the file or stdin, one line of at most 4096 bytes without control characters, and is never echoed, put in an ssh argv or logged; a laptop relays it to the authority on stdin. Optional further lines of the same file (or stdin) authenticate the wake-up without touching the CLI: `auth=bearer` plus `secret=<value>` send `Authorization: Bearer <secret>`; `auth=hmac` plus `secret=<value>` and an optional `header=<name>` (default `Stripe-Signature`) send a Stripe-style `t=<unix>,v1=<hex HMAC-SHA256 of "<unix>.<body>">` signature in that header. The whole file is at most 16384 bytes; `auth` and `secret` must come together, `header` needs a secret, and the secret is one line of at most 4096 bytes without control characters. Like the URL, the secret travels only on the same stdin/file channel, is stored opaquely with the registration (0600), and reaches the hook in the payload; the hook writes it only into the curl config on curl's stdin. Subscriptions without these lines keep the plain unauthenticated POST. Exit codes: 7 without an `on_status` hook, 44 unknown thread or subscription, 64 usage, 6 authority unreachable, 10 expired cursor, 1 at 1000 live registrations.

### `rw threads show`

```text
rw threads show <id> [--json]
```

This is an on-demand read, not a background poll. For a Working thread, query the current controller once and ask its provider adapter for the latest user-visible assistant text. Prefer the transcript tail. If the provider has not persisted usable partial text, use a one-time pane capture only when the adapter can isolate the assistant response region confidently. Never return thinking, tool payloads, prompts, or unrelated pane content.

For Awaiting or Done, use the latest committed event message unless a newer provider transcript is available. Apply the same 64 KiB cap and truncated flag.

JSON output includes `thread_id`, `status`, `message`, `message_truncated`, `source` (`transcript`, `pane`, or `journal`), `observed_at`, and `fresh`. If the controller is unreachable, return the latest committed journal text with `fresh: false`; fail only when no safe text is available.

### Pinning

```text
rw threads pin <id>
rw threads unpin <id>
```

These commands change retention only. They do not take control or start an agent.

### Remote thread creation

Reserve this interface for the final phase:

```text
rw threads start --worker <alias> --root <path> \
  --provider claude|pi [--caller-tag <opaque-string>] --prompt-file -
```

The command authenticates through the existing SSH boundary, resolves the root by the normal home-relative mapping, creates the stable thread record, acquires the thread and worktree locks, starts the provider through its adapter, and writes the initial prompt from stdin. It prints the stable mirror thread ID. The caller tag is data only and cannot choose a hook or executable command.

## Global `on-status` hook

Configure at most one authority-local command as an argv array, not a shell expression. After a new status event is committed, invoke the command asynchronously with the event JSON on stdin and a closed inherited stdin after that payload. Do not interpolate event fields into a shell command or environment variable.

The hook receives every Working, Awaiting, and Done event and decides what to ignore or where to send it. This lets one owner-managed command route by caller tag, fan out to an accountability service, run `curl`, or publish to ntfy without putting those products into `rw`.

Apply the configured timeout, kill the hook process group on expiry, and record exit status or timeout in a private log. Run it once. Do not retry, delay later journal commits, or mark the thread operation failed. A consumer that needs recovery reconnects through a streaming or one-shot `rw threads watch`; it does not need to poll.

This behavior works while the laptop is offline because the authority owns both the journal and hook. If an event originated on an offline laptop and has not reached the authority, no authority-side wake can occur until connectivity returns.

When wake-up registrations (D20) match the event, the payload is the event plus `subscriptions: [{subscription_id, target, tag, auth?, header?, secret?}]`; the hook delivers to each target. The tracked config ships `["hooks/on-status-webhook"]` (a relative argv[0] containing a slash resolves beside `config.json`, I33), which POSTs to http(s) targets and ignores events without registrations.

## Handoff sequence

In control mode, a handoff does the following:

1. Resolve the stable thread and root through the authority.
2. Record a pending transfer and verify that a complete destination source and conversation generation exist.
3. Quiesce the current controller at a turn boundary. Refuse or leave the request pending rather than allowing concurrent writers.
4. Atomically increment the thread epoch and transfer both the thread controller and worktree writer lock.
5. Materialize the selected complete generations on the destination.
6. Resume the provider session through the existing adapter and publish subsequent status under the new epoch.
7. Reconcile any later-arriving old-epoch mirror or status records without promoting them.

The user command returns after step 2 is accepted. Steps 3 through 7 run in the background. A failure leaves one explicit owner and a diagnosable pending/error record; it never falls back to two writable copies.

## Failure behavior

- **Authority unreachable:** no new turn, handoff, lock acquisition, pin change, or remote thread start. Existing state remains readable.
- **Destination mirror stale within the accepted window:** resume it. This is the chosen non-blocking tradeoff.
- **No complete destination generation:** fail the handoff request without inline copying.
- **Interrupted mirror:** keep the previous complete generation; discard or diagnose staging data.
- **Stale controller:** reject status and mirror promotion with its old epoch. Do not delete the payload until reconciliation records the rejection.
- **SSH watch disconnect:** the consumer restarts its blocking stream or one-shot wait after its last sequence and may receive duplicates.
- **Hook failure:** log it and continue. The journal remains available.
- **Pane capture ambiguity:** return transcript or journal text, or report no safe text. Do not return the raw pane indiscriminately.
- **Disk growth:** prune only eligible non-owner hot generations. Never prune pins or the only complete resumable generation.

## Phases and proof

### P0 Flag, records, and isolated tests

Add the three modes, isolated v2 state paths, schemas, authority resolution, event IDs, and thread/worktree lock primitives. Keep the default `off`.

Proof:

- tests use sandbox homes, fake SSH, fake providers, and no live tmux server;
- stale epochs and duplicate events are rejected deterministically;
- two threads cannot acquire the same worktree writer lock; and
- `off` produces no v2 files, processes, or command-path changes.

### P1 Status prototype in shadow mode

Build stable thread IDs, provider status publication, the authority journal, `watch`, `show`, pinning, and the global hook. Do not change handoff internals.

Proof:

- Claude and Pi each produce Working, Awaiting, and Done in order;
- visible and hidden completed panes both produce Done;
- Working has no message, while Awaiting and Done contain only capped user-visible text;
- streaming watch reconnect resumes by sequence and handles an expired cursor;
- one-shot watch returns immediately for an already-matching state, blocks without polling otherwise, and cannot miss a transition between its state check and wait;
- hook timeout or failure never delays the agent or journal;
- a duplicate event neither appends nor invokes the hook twice; and
- `show` identifies its source and marks stale fallback honestly.

### P2 Mirror prototype in shadow mode

Seed the one-time neutral conversation archive. Build hot conversation snapshots, source generations, exclusions, atomic promotion, retention, and pins. Observe current active threads without taking control.

Proof:

- a throwaway worktree round-trips committed, staged, unstaged, untracked, ignored source, and environment files;
- dependencies, outputs, DerivedData, caches, and v2 staging are absent;
- killing a mirror mid-write leaves the previous complete generation resumable;
- Claude and Pi materialize on the other host with correct cwd and provider paths;
- measured shadow lag meets D3's bounds under normal connectivity: 10 seconds (conversation) and 30 seconds (source) from the triggering status event, and the safety interval plus one pass for out-of-turn changes;
- sleep, wake, SSH loss, authority reboot, and laptop-offline drills reconcile without split brain; and
- retention removes only eligible mirror data while pins survive.

### P3 Opt-in control

Enable `control` only for throwaway threads and roots. Switch the existing `/remote-handoff` internals under the flag, preserving its user-facing commands.

Proof:

- handoff in both directions resumes the same stable thread from complete generations;
- the command returns without a synchronous copy;
- old-epoch processes cannot publish or start another turn;
- thread and worktree contention is refused cleanly;
- failures leave exactly one recorded owner; and
- the safe rollback procedure restores the latest owner before disabling control.

### P4 Remote creation and consumer trial

Build `rw threads start`. Configure a test global hook that sends an HTTP POST, then replace it with an ntfy command without changing `rw`. Exercise both a persistent outbound SSH stream and `rw threads watch <id> --until awaiting,done` as a blocking one-shot.

Proof:

- a remote caller starts a tagged Claude or Pi thread and receives its stable ID;
- the tag survives resume and handoff, while a fork clears it by default;
- the HTTP and ntfy trials wake their consumers while the laptop is off;
- removing the hook leaves thread management, streaming and one-shot watches, and mirroring functional; and
- no consumer can turn a caller tag into authority-side code execution.

### P5 Soak and cutover decision

Run shadow and opt-in control long enough to cover laptop sleep/wake, authority restart, provider compaction/resume, network interruption, and retention. Record loss-window observations, disk growth, hook failures, and recovery outcomes.

Only after P0 through P4 pass and the soak has no unresolved ownership or generation-integrity failure may a separate reviewed change make `control` the default. Do not remove the legacy path as part of this prototype.

## Rejected designs

- **Built-in webhooks:** require URL routing, authentication, secrets, retry policy, and HTTP-specific failure handling that the global hook can supply outside the core.
- **Built-in ntfy:** adds a broker and topic/credential policy; use an `on-status` command instead.
- **Per-thread hooks:** add lifecycle and code-execution risk. Caller-provided metadata must remain data.
- **Direct journal-file consumers:** couple consumers to storage and rotation. Use `rw threads watch`.
- **Partial-response polling:** adds continuous provider-specific work for a display need served by `rw threads show` on demand.
- **Syncthing or Mutagen:** neither solves linked-worktree Git state or host-specific provider paths, and each adds another coordinator.
- **Git push as the mirror:** omits staged, unstaged, untracked, ignored, and live conversation state.
- **Blocking final flush:** contradicts the accepted handoff behavior and still cannot guarantee zero loss after abrupt disconnection.

## P0 and P1 implementation contract

Recorded 2026-11-22 when P0 and P1 were built. These are implementation decisions inside the accepted design above. Codes `I1`... are implementation decisions; `D1`-`D8` above are unchanged.

### Files

| Path | Role |
|---|---|
| `tmux/local-plugins/tmux-remote-workspaces/libexec/threads/rwthreads.py` | The whole v2 runtime: config and mode, paths, schemas, authority store, locks, ingest, journal, watch, show, pin, hook runner, publisher spool and flush. Python 3.9 stdlib only, `#!/usr/bin/python3`, the same rule as `libexec/rw-paste-shim` |
| `tmux/local-plugins/tmux-remote-workspaces/scripts/rw` | Dispatches `rw threads ...` to `rwthreads.py`. No other command changes |
| `tmux/local-plugins/tmux-remote-workspaces/config.json` | Gains the `thread_mirroring` block with `mode: "off"` |
| `tmux/local-plugins/tmux-agent-sessions/scripts/agent-state` | Claude tap (I6) |
| `pi/.config/pif/extensions/agent-state.ts` | pi tap (I6) |
| `tmux/local-plugins/tmux-remote-workspaces/tests/test_threads_*.sh` and `tests/threads_*.py` | P0/P1 proof. Sandbox homes, fake ssh, fake providers, no tmux server |

### Decisions

- I1 Mode gate. `thread_mirroring.mode` is read from `config.json` (`TMUX_REMOTE_WORKSPACES_CONFIG` overrides the path, as for the rest of rw). A missing block, a missing key or an unknown value means `off`. In `off`, `rw threads <anything>` prints `rw threads: thread mirroring is off (thread_mirroring.mode)` to stderr, exits 7 and creates nothing. `control` is accepted by the schema but nothing in P0/P1 implements it: `rw threads` refuses with exit 7 (`control mode is not built yet (P3)`) and the taps treat it as `off`. Only `shadow` runs v2 code. No existing `rw` command reads the block.
- I2 State namespace. `${THREAD_MIRROR_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/thread-mirror-v2}`, mode 0700, files 0600. Nothing under `tmux-remote-workspaces/` state is read or written by v2 code. Layout:
  - `host-alias`: this host's alias (I3).
  - `spool/`: raw publisher records waiting to be normalized and sent (I6, I7).
  - `spool-rejected.jsonl`: events the authority rejected, kept for diagnosis.
  - `bindings-cache/`: last `thread_id` and `control_epoch` the authority returned per provider session, so later events carry them.
  - `flush.lock`: one flusher at a time.
  - `authority/`: present only on the authority host (I4).
- I3 Host identity. The host alias is `RW_THREADS_HOST` when set, else the content of `host-alias`, else it is derived once and written to `host-alias`: `hostname -s` lowercased when that equals the configured authority or a configured worker alias, else `hostname -s` lowercased and reduced to `[a-z0-9-]`. It is persisted because the laptop's hostname flips (see the laptop-hostname memory note). A host is the authority when its alias equals `thread_mirroring.authority`. On a worker whose hostname is not its alias, write the alias into `host-alias` once. `rw threads whoami [--json]` prints alias, authority, mode and whether this host is the authority.
- I4 Authority store, all under `authority/`, every mutation under one `fcntl.flock` on `authority/lock`:
  - `threads/<thread_id>.json`: thread record (I5).
  - `bindings/<provider>--<session_id>`: the thread id of a provider session. Session ids are restricted to `[A-Za-z0-9._-]`; others are refused.
  - `worktree-locks/<root_id>.json`: `{root, thread_id, control_epoch, acquired_at}`. `root_id` is rw's `cksum` of the home-relative root, so it matches `rw_root_id`.
  - `journal.jsonl`: committed events, one per line, in sequence order. `journal-meta.json`: `{next_sequence, first_sequence, last_pruned_at}`.
  - `seen/<event_id>`: dedupe markers holding the committed sequence (or `rejected`), pruned with the journal.
  - `waiters/`: wake FIFOs of blocked watches (I9).
  - `hooks/`: pending hook payloads and `hook.log` (I11).
  - `rejected.jsonl`: stale-epoch and refused records, with reason.
- I5 Thread record schema (`schema: "thread-mirror-v2/thread"`, `version: 1`): `thread_id`, `caller_tag` (null; nothing in P1 sets it), `provider`, `bindings` (list of `{host, provider, session_id, transcript_path}`), `root` (home-relative or null), `root_id`, `controller` (host alias), `control_epoch`, `worktree_lock` (`root_id` when this thread holds it, else null), `latest_source_generation` and `latest_conversation_generation` (null until P2), `status` (null until the first event), `status_sequence`, `status_event_sequence` (journal sequence of the event that set `status`), `last_activity_at`, `pinned`, `pending` and `error` (null), `created_at`, `updated_at`. A root counts as pinned while any of its threads is pinned; this is computed, not stored.
- I6 Publisher taps. Each tap does nothing but a fork-free gate in `off`: the Claude tap reads `config.json` with the bash builtin `read` and matches the mode with `[[ =~ ]]`; the pi tap reads it with `fs.readFileSync` on each event. In `shadow` the tap synchronously writes one raw record into `spool/` (a few microseconds; this write is what preserves event order) and then starts `rwthreads.py process-spool` detached, never waited on. The Claude tap runs after the existing guards (live tmux pane, not a nested agent), so agents outside tmux and nested test agents publish nothing in P1. Raw record shapes:
  - Claude: `{"kind":"claude-hook","event":"<HookEvent>","at":"<EPOCHREALTIME or epoch seconds>","hook":<hook stdin JSON>}`.
  - pi: `{"kind":"pi-status","at":"<ms epoch>","session_id":...,"session_file":...,"cwd":...,"status":"bind|working|awaiting|done","message":<string|null>}`.
  File name `<at>-<pid>-<random>.raw`. The hook runs under whatever `bash` is first on Claude's PATH, which can be macOS `/bin/bash` 3.2 without `EPOCHREALTIME`, so `at` may have one-second resolution. Normalization therefore sorts by the file's `st_mtime_ns` (the write is synchronous in the hook, so it follows hook order), then `at`, then name. The tap is bash 3.2 compatible.
- I7 Normalization (Claude). Status comes from the same signals as the tmux publisher, without pane visibility:
  - `SessionStart` gives a `bind` record (no status event).
  - `UserPromptSubmit`: working.
  - `PreToolUse` with `tool_name` `AskUserQuestion`, `Notification` `elicitation_dialog`/`elicitation_url_dialog`: awaiting. Its message is the latest user-visible assistant text of the current turn read from the transcript, or null. The question's tool arguments are never used (D8).
  - `PostToolUse` `AskUserQuestion`: working.
  - `Stop`: marker on `last_assistant_message` gives awaiting; otherwise in-flight `background_tasks` gives working; otherwise done. Awaiting and done carry `last_assistant_message`. Older Claude without `background_tasks` gives done.
  - `Notification` `idle_prompt`: a conditional done (`only_if_status: "working"`) with null message, which the authority drops unless the thread is currently working. This recovers an Esc interrupt the same way the tmux publisher does.
  - Every other event is ignored.
  pi statuses are already decided in the extension: `session_start` gives bind, `agent_start` working, `ui_prompt_start` awaiting, `ui_prompt_end` working when not idle, `agent_settled` awaiting/working/done by the same rule as its pane state, and a released hold gives done. Awaiting and done carry the last assistant message's text parts only.
  Message cap: 64 KiB of UTF-8, cut on a character boundary, with `message_truncated` true. Terminal control characters other than newline and tab are removed. Working always has a null message.
- I8 Ingest. `rw threads ingest` (internal) reads newline-delimited spooled events and prints one result per line: `committed` (with `thread_id`, `control_epoch`, `sequence`), `duplicate`, `noop` or `rejected` (with reason). Under the authority lock, in order:
  1. A seen `event_id` returns `duplicate`: no append, no hook.
  2. Resolve the thread by `thread_id`, else by binding. An unknown binding creates a thread (controller = event host, epoch 1) and tries to take the root's worktree lock; a lock held by another thread leaves `worktree_lock` null.
  3. Epoch check. A status event naming an epoch other than the thread's current one is rejected as stale. A status event with no epoch is accepted only from the controller host. `bind` records skip this check, since they carry whatever epoch the host last cached.
  4. Shadow observed takeover. A `bind` record from a host that is not the controller means the legacy `rw` handoff moved the session. In shadow mode only, the authority increments the epoch and moves the controller to that host (and moves the worktree lock with the thread). This keeps shadow records truthful while legacy handoff runs; control mode (P3) will never do this.
  5. `bind` updates the binding and returns `committed` without a journal entry. A `working` while the thread is already working returns `noop`. A conditional done whose condition fails returns `noop`.
  6. Otherwise append with the next global `sequence` and the thread's next `thread_status_sequence`, update the thread record, write the `seen` marker, wake waiters (I9) and start the hook (I11) after the lock is released.
  The laptop flusher sends spooled events over `ssh <authority> <remote rw> threads ingest` (BatchMode, the rw connect timeout). The remote rw path is `RW_THREADS_REMOTE_RW` when set (tests), else `$(cd -P ~/.config/tmux && pwd)/local-plugins/tmux-remote-workspaces/scripts/rw` on the authority. An authority-local publisher calls the same ingest function in process. The flusher fills `thread_id` and `control_epoch` from `bindings-cache/` and ends a batch after each `bind` record, so the events after it carry the epoch that bind returned. A failed send leaves the spool in place; the next publish retries. There is no timer.
- I9 Blocking without polling. A watch registers a FIFO in `waiters/`, holding its own write end open so reads block, and blocks in `select` on it (and on stdout for a closed consumer). Ingest writes one byte to every FIFO after a commit (`O_NONBLOCK`; `ENXIO` means a dead watcher, whose FIFO is removed). A one-shot watch reads the thread's status, the journal position and registers its FIFO inside the authority lock, so no event can land between check and wait.
- I10 Watch output. Events are the journal objects exactly as specified above. Special records have a `record` field and no `event_id`: `{"record":"cursor_expired","after":N,"first_sequence":M}` and `{"record":"snapshot","thread_id",...,"status","status_event_sequence","caller_tag","root","controller","control_epoch"}`. A streaming watch without `--after` starts at the current journal end. Exit codes: 0 match or clean end, 1 failure, 6 authority unreachable, 7 mode off or not built, 10 one-shot cursor expired (with the one `cursor_expired` object on stdout), 64 usage, 44 unknown thread.
- I11 Hook. `on_status` must be a non-empty array of strings or null; anything else disables the hook and is logged. After the commit the authority writes the event to `hooks/<event_id>.json` and starts a detached supervisor (`rwthreads.py run-hook <file>`, new session) that runs the argv with that file as stdin, kills the process group after `on_status_timeout_seconds`, appends `{event_id, argv0, exit|timeout, duration_ms}` to `hook.log`, and deletes the payload. Run once, no retry.
- I12 Show. `source` is `transcript` or `journal`. P1 never captures a pane: no adapter can isolate the assistant region confidently yet, which the failure rules allow. The controller's transcript is read when the controller is this host (binding `transcript_path` for Claude, `session_file` for pi), or through `ssh <authority> rw threads show --local` when the controller is the authority and this host is not. A laptop controller seen from the authority is unreachable by design (no inbound ssh), so the authority returns journal text with `fresh: false`. Working reads the latest assistant text after the last user prompt. Awaiting and done prefer that transcript text when it is newer than the event, else the event message.
- I13 Retention. The journal keeps events newer than `recent_days`. Pruning rewrites `journal.jsonl` under the lock at most once an hour from ingest, and `rw threads prune-journal [--older-than-seconds N]` (internal, used by tests) forces it.

### Build outcomes (2026-11-22)

Additions made during the build, beyond I1-I13:

- I14 A status event from a host that is not the thread's controller is rejected as `not_controller` even when its epoch matches. Only a `bind` moves control (shadow takeover).
- I15 The Claude tap spools `PreToolUse` and `PostToolUse` only when `tool_name` is `AskUserQuestion`, so ordinary tool calls write nothing and start no process.
- I16 A watch relayed over ssh adds `ServerAliveInterval=30` and `ServerAliveCountMax=3`, so a dead link ends the local relay.

Review findings and their outcomes:

- F1 Fixed. The first build ended a watch on stdin EOF when it ran under sshd. `ssh -n mini rw threads watch <id> --until done` would then have exited 0 with no event, a false match. A watch now never reads stdin.
- F2 Fixed. Ingest appended the journal line before saving `next_sequence`, so a crash between them could reuse a sequence. The meta is now saved first, and a crash leaves a gap instead.
- F3 Fixed, found by the end-to-end test. `show` treated transcript text without a record timestamp as newer than the event when the file's mtime was newer. The mtime dates the last write, not that text, so `show` returned an earlier turn's question as fresh. Untimed text now never beats the event message. Real Claude and pi records carry timestamps.

Known gaps, accepted for the prototype:

- R1 A watch whose consumer disconnected stays asleep until its next write fails. Each one costs one sleeping process and one FIFO. P4's consumer trial should measure whether this needs an active disconnect check.
- R2 The laptop flusher retries only when the next event is published. An event spooled just before the laptop goes offline reaches the authority after the next hook event once connectivity returns. This is within the accepted loss window (D3).
- R3 The taps publish only for agents in a live tmux pane that own the pane (I6). An agent outside tmux has no thread record yet.
- R4 pi transcript reads take entries in file order, not pi's active branch. After a `/tree` branch switch, `show` can return text from another branch.
- R5 Shadow mode needs `mode: "shadow"` in the authority's own `config.json`, not only the laptop's, and the authority host's alias must resolve to `mini` (`rw threads whoami`; write `mini` to `~/.local/state/thread-mirror-v2/host-alias` if its hostname differs). Until then the laptop's spool grows and nothing is lost.
- R6 Seen from the authority, a thread whose controller is the laptop has journal text only (`fresh: false`), because the authority never connects to the laptop.

## Revision 2026-11-24: heavy roots and the shared control plane

Investigation and spec work only, done before P2 starts. Two problems were raised by the curator brief and answered by Kalem on 2026-11-24. Codes continue the numbering above: findings `F4`-`F10` (the build review used `F1`-`F3`), decisions `D9`-`D19`, risks `R7`-`R11`. The open decisions `K1`-`K4` were resolved on 2026-11-25 (see "Amendment 2026-11-25" and "Resolved decisions" at the end). Measurements are from 2026-11-22 and 2026-11-25, laptop on the Tailscale route, mini probed read-only.

### Intent (verbatim, condensed from the brief and the answers)

1. "Heavy roots that aren't git repos. Today, handoff works on parent directories. Some roots aren't git repos at all, or they depend on large ignored data. For example `/Users/admin/Developer/decompilation` on the mini has git-ignored apps it can't work without. Work out how mirroring should handle roots like this." Answer: a manifest, whose "purpose is an ignore list of heavy, rebuildable matter kept OUT of mirroring (maybe node_modules, maybe LFS objects, Pods, decompilation snapshots and Ghidra DBs). The host that needs them rebuilds on demand (pnpm install, git lfs pull, etc.). Mirroring stays fast and never overwhelms a host's storage. Treat 'ignore and rebuild on demand' as the general rule. It must never require editing .gitignore files across repos." Placement: per directory, or "global in dotfiles: one file mapping directories to custom ignore lists, shared by both hosts through dotfiles main, in the style of `file-mentions/.config/file-mentions/ignore`", keyed so it resolves on both hosts, with worktrees inheriting their repo's entry. The curator leans global. "decompilation: Kalem merges the two diverged copies once by hand; the manifest then excludes snapshots and Ghidra DBs." Submodules: yes, in P2.
2. "A shared tmux control plane. Every host sees the same session picker, the same statuses and the same handoff actions, and the laptop is just one client among several over Tailscale. From any host he could pull control of a thread back. For panes that another host owns, work out whether attaching over SSH or a view-only mirror is better. Personal agents would plug in at the same level of abstraction a human uses: read statuses, inject prompts, pull or confirm handoffs and ownership, without reading tmux directly." Answers: laptop as an outbound-only client, SSH as a manual fallback; CLI first, cross-host rows in the laptop picker, a mini picker deferred; `rw threads send` is the injection verb. "Keep the tooling generic, with nothing specific to Grok Bot." Both problems de-risked, not gold-plated.

### Amendment 2026-11-25 (Kalem's answers to K1-K4 and one correction)

- K1, K2, K4 accepted as recommended.
- "There is always exactly ONE laptop host (Kalem's main focus machine), however many other hosts join. Make the fixed alias `laptop` and simplify anything that assumed several client hosts."
- K3 changed: "`~/Developer/decompilation` on the laptop is the source of truth. No merge. The mini copy is cleared before the first sync." The stale `idol-app` record and the mini's `idol-app` and `rea` symlinks are cleaned up in that same step.
- "A laptop-owned thread runs on the laptop and Kalem types into it directly. The client link only carries status and pending requests. `rw threads send/take/list/show` are mainly for agents (Grok Bot) reading, deciding and acting, and `take` hands ownership of the thread, its synced chat and mirrored dir between hosts."
- Transport: "all host-to-host traffic (sync, mirroring, rw threads relays) uses the existing Tailscale tailnet as it works out of the box (MagicDNS names, plain ssh over the tailnet, Tailscale SSH if it fits). Don't invent a separate transport or diverge dotfiles practice from it." Check whether the mini can reach the laptop when awake, and say whether D13's outbound-only client is still needed.

- Addendum: "A primary goal of threads / tmux-remote-workspaces: Grok Bot agents (driven by Kalem from his phone) must be able to read, decide and push focus-agent work forward through the always-on mini, without the laptop being on. State this as an explicit goal in the spec, and check that every agent path (list, show, watch, send, take, start) works with the laptop asleep, through the mini over the tailnet." Also update the focus-agents skill's Mechanics to use `rw threads` through the mini once live, with the manual tmux send as the fallback.

The decisions below were edited in place to match; F10, D18, D19 and the asleep check were added, and the goal joined the Intent list.

### Findings

- F4 decompilation is refused today, not merely heavy. It is a git root with two submodules (`lib/rea`, `lib/FairPlayed`), and `libexec/sync/handoff:277-285` refuses any root with a gitlink before touching anything. It has never been handed off. Kalem works it on the mini through visit panes (three soft switches on 2026-11-22, all switched back at 19:17) on a copy cloned separately there. The two copies have diverged: the laptop's history contains the mini's commits plus six more (laptop HEAD `30c5f96`, mini HEAD `1f1bc0e`, no `origin` on either side), and the ignored `apps/` trees differ in both directions. The mini's commits say its live-capture lane is single-host on the mini. Sizes: laptop 8.4 GB in all, 5.6 GB git-ignored `apps/*/`, 2.3 GB tracked (the submodules included), 0.5 GB `.git`; mini 3.5 GB, 2.5 GB ignored. Of the ignored set the hand-written work product (`apps/*/source`, `learnings`, `ledger.md`, `README.md`, `decompilation.md`) is 6 MB on the laptop and 5.5 MB on the mini. The rest is dated immutable snapshots (ipa and decrypted payloads: 2.9 GB laptop, 2.4 GB mini) and regenerable Ghidra project databases (2.1 GB, laptop only: `apps/*/scripts/work-*/ghidra-proj`). The `FairPlayed` submodule holds 512 MB of ignored decrypted output (`FairPlayed/out`).
- F5 content-engine worktrees are the other real case. The ignored set is 90 to 98 percent of each worktree (4 to 18 GB each; `main` has 7.9 GB of `node_modules` across 130 collapsed ignored entries). Today's rsync channel copies all of it on every handoff. The pieces that are expensive to rebuild are small and already named by the picker's heavy table (`picker/inspect/heavy.go`): Pods 438 MB, LFS models 194 MB. Env files total 108 KB.
- F6 nothing else hosts threads. pi sessions in the last 14 days by root: dotfiles 44, idol-app 23, decompilation 21, content-engine/agentic-harness 7. The other large roots host no threads and must never be mirrored: `tools` (1.3 GB, provisioned identically on both hosts by `make rea`), `ghidra_proj` (2.5 GB of Ghidra repositories on the mini only), `brain` (4.2 GB Obsidian vault), content-engine fixture backups (1.1 GB), `ente` (855 MB, all tracked).
- F7 costs are fine; the walk is the problem. The link was Tailscale direct: 11 MB/s up, 19 MB/s down. A first full copy of decompilation is about 12 minutes; its work product about one second. `git status --ignored=matching` takes about 0.1 s on both heavy roots, so the 30 s reconcile loop is cheap. What costs is the rsync channel walking what it is told to include.
- F8 stale ownership record. The laptop holds `owned/295105254/record.json` for `~/Developer/idol-app` with `owner: worker`, 19 endpoint ids and zero live endpoints; on the mini `~/Developer/idol-app` is now a symlink to `~/Developer/decompilation` and `~/Developer/rea` a symlink into its `lib/rea`. The record no longer describes anything real. The picker and `rw status` still call the root remote.
- F9 control-plane topology today. The laptop reaches the mini. The mini cannot reach the laptop (its key is not in the laptop's `authorized_keys`, though the laptop's sshd is up). The personal-agent box's key is authorized on both Macs; the mini cannot reach that box. The mini has no outer tmux, only hidden `rw-*` sessions, and its server was not running. The cross-host status layer already exists: in shadow mode every host's events land in the authority journal, so `rw threads watch` and `show` are already the shared read path, and `libexec/remote-state` already streams a worker pane's `@agent_*` onto its laptop pane.
- F10 Tailnet reachability (probed 2026-11-25). From the mini, MagicDNS resolves `kalems-macbook-pro.tail8b3a6a.ts.net` (34 ms) and the laptop's port 22 answers while the laptop is awake; plain ssh fails only on key auth (`Permission denied (publickey)`). Neither Mac advertises Tailscale SSH host keys (`tailscale status --json`, `SSH_HostKeys` absent on both; the macOS GUI clients 1.104.7 and 1.98.10 do not run the Tailscale SSH server), and `tailscale ssh` from the mini falls through to its usage text. So Tailscale SSH does not fit; OpenSSH over the tailnet with authorized keys, which is what every `rw` alias already does, is the transport. Asleep, the laptop answers nothing on any path.

### Decisions: heavy roots

#### D9 One global mirror-ignore file in dotfiles

The manifest is `tmux/local-plugins/tmux-remote-workspaces/mirror-ignore`, beside `config.json`, tracked in dotfiles and present on both hosts through the `~/.config/tmux` link. Placement b was chosen over a per-directory file because: both hosts already share dotfiles main; one file is one place to iterate; linked worktrees inherit their repo's entry with no copying and no `/new-worktree` step; nothing is written into any repository, so no `.gitignore` edits and no untracked file that git tools would see; and the hard exclusions the design listed under "Source generations" become data in this file instead of code. Its cost is that a change must reach the other host by `git pull` of dotfiles (R7).

Format, gitignore syntax inside sections, comments allowed, in the style of `file-mentions/.config/file-mentions/ignore`:

```text
# Paths kept out of the source mirror. Patterns are relative to the root
# (the worktree top or the plain folder) and apply only to files the git
# channel does not carry: the gitignored set of a git root, the whole tree
# of a plain root. Tracked and untracked files always travel.
[*]
node_modules
.next
dist
build
target
Pods
DerivedData
.venv
venv

# content-engine needs no section: [*] covers node_modules, .next and Pods,
# and LFS objects are never mirrored (K2). A repo section looks like
# [github.com/kalem-edlin/content-engine] and matches every worktree.

[~/Developer/decompilation]
apps/*/snapshots
**/ghidra-proj
lib/FairPlayed/FairPlayed/out
lib/FairPlayed/FairPlayed/build
lib/FairPlayed/FairPlayed/payload
```

Section keys resolve identically on both hosts:

- `[*]` applies to every root.
- `[<host>/<owner>/<repo>]` is the normalized `origin` of the root's repository (`rw_git_remote_identity`, `scripts/common.sh:862-885`). Every worktree of that repository matches, on either host, because linked worktrees share the remote. This is how worktrees inherit.
- `[~/<path>]` is a home-relative root, rw's existing `root_rel`. It matches that root and any root under it, on either host whatever the home directory. It is the key for plain folders and for repositories with no `origin` (decompilation today).

Rules are concatenated in file order (`[*]` first, then every matching section), last match wins, `!` negates, as in gitignore. A pattern never excludes a tracked or untracked file: the git channel is not consulted and the mirror cannot lose a file the owner's git sees. `rw threads mirror-rules <root>` (internal, read-only) prints the merged rule list and the entries it matches, for diagnosis and tests. A generation records the manifest's content fingerprint so a reader can tell which rules built it.

#### D10 Ignore and rebuild on demand, with a size cap

Anything the manifest excludes stays where it is and is never deleted on either side; the controlling host rebuilds or fetches it when a thread needs it (`pnpm install`, `git lfs pull`, a Ghidra re-run). rw does not run the rebuild: "consume, never provision" holds. On resume the materializer prints one line into the resumed pane naming the excluded top-level entries that are absent on this host, for example `rw: excluded by mirror-ignore and absent here: node_modules, apps/expo/ios/Pods`, so the agent or user knows what to rebuild. An excluded path is host-local by definition; a project that depends on knowing where such material lives records that in its own notes, as the decompilation ledgers do.

LFS objects are never mirrored (K2, resolved). v2 drops the `--check-lfs` snapshot of the whole `.git/lfs/objects`; tracked LFS files travel as pointers inside the bundle, and the controller runs `git lfs pull` when it needs the content. The resume notice of the previous paragraph names `git lfs objects` when the repository uses LFS and the materialized tree holds unsmudged pointers. The manifest cannot express this because LFS files are tracked (D9's rule), so it is configuration, not a pattern.

The cap: a first generation whose byte count exceeds `thread_mirroring.first_generation_cap_bytes` (default 1 GiB) is refused. The refusal lists the ten largest contributors, so the fix is usually a manifest line rather than a confirmation. `prefix e` shows the refusal and a confirming row; the CLI needs `--allow-size`. Later generations are deltas and uncapped. The cap counts the whole first generation (tracked, untracked and included ignored bytes), since `ente` shows a tracked tree can be the heavy part.

#### D11 Submodules travel as nested roots

A root with gitlinks is no longer refused. Each submodule checkout is carried by the git channel as a nested root inside the same generation: its own bundle, staged and unstaged patches, untracked tar and gitlink commit, recursively for nested submodules, under its superproject-relative path. The destination materializes the checkout under the superproject's `.git/modules/<name>` without `git submodule update`, so no network is needed; a destination that lacks the module gets a full-history bundle. Manifest rules address submodule content by superproject-relative path, as the decompilation section above does. A submodule whose checkout is missing on the owner (not initialized) is mirrored as its gitlink only, and the destination is told so in the resume line of D10.

#### D12 Host-bound roots are never mirrored

A root listed under `thread_mirroring.never_mirror` (home-relative, default `["Developer/tools", "Developer/ghidra_proj"]`) or whose repository sits inside such a root cannot hold a thread record with a source generation; a thread started there is status-only and `rw threads take` refuses it with exit 7. Provisioned toolchains and Ghidra repositories (which Ghidra locks while open) belong to the host that made them. This replaces the earlier "pin to a single host" option: the only pinning is "this is never mirrored", and visiting it (soft switch) stays the way to work on it from elsewhere.

### Decisions: shared control plane

The verdict asked for by the brief: this extends the spec. D2 (authority-owned control records), D5 (handoff as an epoch and lock transfer), D7 (journal and `watch` as the one read path) and D8 (semantic status) already describe a control plane whose state lives on the authority; what was missing is a read model, a way to request control and prompts from a host that is not the controller, and the laptop behaving as a client of that state. The one direction change is to `docs/tmux-remote-workspaces.md`, "Local first": the laptop tmux server stops being the only visible coordination layer and becomes one client of the authority's thread feed. Nothing below adds a second source of truth or a second status path.

What the control plane is for, in Kalem's words: a laptop-owned thread runs on the laptop and he types into it directly; the client link carries only status and pending requests. `rw threads list`, `show`, `take` and `send` are mainly for agents reading, deciding and acting, and for the picker's remote rows. `take` hands ownership of the thread, its synced chat and its mirrored directory between hosts; nothing else moves ownership. There is exactly one laptop, alias `laptop`; every other host is the authority or a worker from `config.json`.

#### D13 The laptop holds one control stream to the authority

One long-lived process per laptop tmux server lifetime, `rwthreads.py client`, started by the plugin entry (`tmux-remote-workspaces.tmux`) when the mode is `shadow` or `control` and never in `off`. It holds one `ssh <authority> rw threads watch --control --host laptop` stream with the keepalive options of I16 and reconnects with capped backoff. On every connect it flushes the publisher spool (closing R2's gap: an event spooled while offline no longer waits for the next hook event), then acts on records addressed to `laptop`: `take` requests (D15) and `send` prompts (D16). It writes a heartbeat to the authority (`hosts/laptop.json`: `last_seen`, `client_pid`, `tmux_server_pid`) at most once a minute while connected, and mirrors the authority's thread feed into `thread-mirror-v2/feed.json` locally (D14). The authority runs the same loop in process for threads it controls itself; a further always-on worker, if one is ever added, runs the same client under its own alias. A request for a sleeping laptop stays pending on the authority and is visible as such; nothing times out into a second controller (D2).

Is the stream still needed now that F10 shows the mini can reach an awake laptop? Yes, and it is the only control path, not a fallback. Asleep, the laptop is unreachable on every path, so inbound ssh is no fallback for sleep. Awake, the live stream already delivers a record the moment the authority commits it, so an inbound push would gain no latency and would add a second delivery path to reconcile. Control therefore stays record-based: requests are written on the authority and the controller's client picks them up. What inbound ssh to the laptop does add is on-demand reads while awake: `rw threads show` from the authority can relay to a laptop-controlled thread instead of returning journal text (`fresh: false`, R6), and the mini can attach to a laptop pane (D17). That needs the mini's key in the laptop's `authorized_keys` (operator step S2) and nothing else; rw never depends on it for control.

#### D14 Thread read model and picker rows

`rw threads list [--json] [--host <alias>] [--root <path>] [--status <s>]` runs on the authority (relayed from the laptop as `watch` is) and prints one row per thread: `thread_id`, `provider`, `root`, `controller`, `status`, `status_age_seconds`, `last_activity_at`, `pinned`, `pending` (a take or send record, when present), `caller_tag`, `generations` (whether a complete source and conversation generation exist, and their ages) and the controller's pane binding (session name, window and pane index) where known. This is the feed the client mirrors into `feed.json`, and it is the only data the picker needs.

The laptop picker gains remote-thread rows. It reads `feed.json` as it reads `owned/*/record.json` today (one file read, no process, no ssh, D111 precedent). A thread whose controller is another host and which has no pane on this server appears as a row under the worktree of its root when that worktree exists here, otherwise as a bare row, with the status chip and age from the feed and a grey "stale" marker when the feed is older than two heartbeats. Actions on such a row: `enter` attaches when D17 allows it, otherwise views; `v` views (`rw threads show` in a popup); `T` requests control (`rw threads take --to <this host>`). Keys are proposals for the picker's own doc; `v` and `T` are unbound today. The mini picker is deferred (Q4): the CLI is the surface on a non-laptop host for now.

#### D15 `rw threads take`: control requests from any host

```text
rw threads take <id> --to <host-alias> [--when idle|now]
rw threads cancel <id>
```

`take` writes a pending record on the thread at the authority: `{action: "take", to, requested_by (host alias, plus caller tag when given), requested_at, when}`. Nothing moves until the current controller's client sees it. The controller then runs the accepted handoff sequence (steps 3 to 7 under "Handoff sequence"): quiesce at a turn boundary (`idle`, the default) or interrupt the turn (`now`), transfer epoch and locks, let the destination materialize and resume. A take whose destination lacks a complete generation fails as D5 says, with the error on the record. `/remote-handoff to <alias>`, `/remote-handoff back` and `rw request handback` become callers of `take` in control mode, so there is one transfer path. Hosts are `laptop`, the authority alias and the worker aliases in `config.json`. An agent-initiated take is honored at once (K1, resolved): the requester is authenticated by ssh, and `cancel` withdraws a pending take. A take moves the thread, its conversation generation and its source generation together; it is the only ownership change there is.

#### D16 `rw threads send`: the prompt-injection verb

```text
rw threads send <id> --prompt-file - [--when idle|now] [--ttl <seconds>]
```

`send` stores a prompt record on the authority (`{prompt_id, thread_id, text, requested_by, requested_at, when, ttl}`; text capped at 64 KiB, data only, never interpreted). The controller's client delivers it to the agent's pane through the provider adapter with bracketed paste and one Enter, the mechanics the focus-agents skill performs by hand today (`grokbot/skills/focus-agents/SKILL.md`, section 3, which calls this "a stopgap until the dotfiles prompt-injection command exists"). Delivery waits for the thread to leave `working` unless `--when now`. The resulting Working event carries `prompt_id`, which is how a consumer learns its prompt landed; an undelivered prompt expires after its TTL (default 24 h) with `expired` on the record. `send` refuses a thread with no live pane binding (exit 44) and never creates one. This is the curator's accepted D5 command, generic to any consumer.

#### D17 Attach when SSH exists, view otherwise

For a pane another host controls: attach over SSH when this host can reach the controller (today the laptop reaching the mini), through the existing visit endpoint and hidden `rw-*` session, so there is one attach mechanism. View-only means `rw threads show` on demand (transcript or journal text, with `fresh`), which works for every thread from every host and while the controller is asleep. No streamed terminal mirror is added: it would be a third status path, it would scrape panes against D7 and D8, and `remote-state` already carries the one pane fact the picker needs. Consequence: a laptop-controlled thread seen from the mini or by an agent is view-only until the mini's key is authorized on the laptop (S2); with it, and while the laptop is awake, the same rule makes attach available from the mini, through a hidden session the laptop client creates for the visit. Asleep, view-only from the journal is all there is, on every path.

#### D18 Transport is OpenSSH over the tailnet, as today

Every host-to-host byte (sync and mirror generations, spool flush, `watch`, `show` and `list` relays, the control stream, attach) goes over the existing OpenSSH aliases on the Tailscale tailnet, exactly as `rw` does now: `BatchMode=yes`, the configured connect timeout, the alias's `ControlMaster`. MagicDNS names may stand in for tailnet IPs in `~/.ssh/config.local`; nothing in rw cares which. Tailscale SSH is not used because the macOS GUI clients do not serve it (F10). No message bus, HTTP endpoint, relay daemon or second transport is introduced, and the dotfiles ssh practice (`ssh/.ssh/config` defaults, machine entries in the untracked `config.local`) is unchanged.

#### D19 Taking a thread from an absent controller

The asleep check below found one gap: D5 and D15 need the current controller to quiesce and hand over, and a sleeping laptop cannot. An agent that wants to push a laptop-owned thread forward while the laptop is off would be stuck, which defeats the goal. So the authority may execute a `take` itself when the controller is absent: its heartbeat (D13) is older than `thread_mirroring.absent_after_seconds` (default 120) and a complete destination source and conversation generation exist. The authority then increments the epoch, moves the thread and worktree locks to the destination, materializes the generations there and resumes, exactly as steps 4 to 7 of the handoff sequence. The default `--when idle` is judged from the last committed status: a thread whose last status is `working` is not taken from an absent controller unless `--when now` is given, because its last turn may have been cut by sleep. This is not the automatic expiry D2 forbids: nothing happens without an explicit request, and D2's epoch rule is what makes it safe. When the laptop wakes, its agent validates the epoch before any new turn, finds it stale, and that copy is frozen; any later-arriving old-epoch generation or event is recorded and not promoted. The loss is the accepted window (D3): what the laptop did after its last complete generation. The laptop client shows the user one line on wake naming the thread and the host that took it, and `rw threads show` on that thread reports the new controller. This also honors the 2026-11-21 note that a handoff must never make Kalem pick a host before leaving.

### Agent paths with the laptop asleep

The authority is the always-on mini; an agent reaches it over the tailnet with its already-authorized key (F9). "Works" means the verb completes on the authority with the laptop unreachable.

| Verb | Laptop asleep, thread controlled by the authority | Laptop asleep, thread controlled by the laptop |
|---|---|---|
| `list` | Works: authority-local read. | Works: the row shows `controller: laptop`, the last status, its age and the stale heartbeat. |
| `show` | Works: transcript on the authority. | Works, with `fresh: false` and the last committed message (R6). Nothing newer exists anywhere reachable. |
| `watch` | Works: journal and FIFO wake on the authority. | Works, but no new event can arrive until the laptop wakes and flushes its spool (R2, now on connect). |
| `send` | Works: the authority's in-process client pastes into the hidden pane at once (or when the turn ends). | Queued on the authority with its TTL; delivered when the laptop client connects. An agent that needs the work to move now takes the thread first (D19). |
| `take --to <authority>` | Not applicable. | Works through D19 when a complete generation exists and the last status is not `working` (or `--when now`); otherwise pending until the laptop wakes. Refused with the reason when no complete generation exists (D5). |
| `take --to laptop` | Pending until the laptop client connects; visible as pending. By design. | Not applicable. |
| `start --worker <authority>` | Works: P4's remote creation runs on the authority. | Not applicable. |

So every read works, `send` and `start` work for authority-controlled threads, and the one verb that needed a decision, pulling a laptop-owned thread to the authority, is covered by D19. The practical rule for an agent: long-lived threads that should be pushable while Kalem is away are started on, or taken to, the authority; a thread left on the laptop can be read and queued for, and taken when a complete generation exists.

### Amendments to the accepted sections

- "Source generations", hard exclusions: the list moves into the `[*]` section of `mirror-ignore` (D9); the code keeps only the rule that `.git`, rw staging, backups and prior generations never travel. "Include ignored source and environment files unless they match a hard exclusion" stands, with the manifest as the exclusion source.
- "Handoff sequence": step 2 is now "record a pending take" (D15); the sequence is unchanged.
- "Failure behavior" gains: **First generation over the cap:** refuse, list contributors, require confirmation. **Take for an offline host:** stays pending and visible, never expires into a transfer. **Prompt undeliverable:** expires by TTL, recorded on the prompt record.
- Configuration gains `first_generation_cap_bytes` (1073741824), `never_mirror` (`["Developer/tools", "Developer/ghidra_proj"]`) `client_heartbeat_seconds` (60) and `absent_after_seconds` (120) under `thread_mirroring`. No `self_alias` key: the laptop's alias is the constant `laptop` (K4, resolved).
- The P1 contract's I3 is amended: a host that is neither the authority nor a configured worker is `laptop`, always, with no derivation from the hostname and no `host-alias` file on the laptop. Workers keep I3's rule. `laptop` is also the address for `take`, `send` and heartbeats. The hostname flip noted in I3 stops mattering here.
- `--check-lfs` and the LFS snapshot under "Source generations" do not exist in v2 (D10).

### Phase changes

P2 adds: `mirror-ignore` parsing and the merged-rule command (D9); the cap and the resume notice (D10); nested submodule channels (D11); `never_mirror` (D12); the laptop client in shadow mode, limited to spool flush, heartbeat and the feed (D13, D14); `rw threads list`; picker remote rows with `v` only. Proof added to P2:

- a throwaway repo with `[*]`, a repo-identity section and a home-relative section yields the same merged rules on both hosts, and a worktree inherits its repo's section without any file in the worktree;
- excluded entries are absent from the generation and untouched on both sides, tracked and untracked files are never excluded, and the resume notice names exactly the absent excluded entries;
- a first generation over the cap is refused with its contributors, `--allow-size` passes, a later delta is uncapped;
- a root with a dirty nested submodule round-trips the superproject and the submodule, a missing module arrives as a full bundle, and the gitlink matches on both sides;
- a `never_mirror` root gets status only and `take` refuses it;
- the client flushes a spool left from an offline period on connect, heartbeats appear on the authority, `feed.json` reflects the journal within one event, and the picker shows a remote-thread row from the feed with no process spawned.

P3 adds: `take` and `cancel` (D15) with `/remote-handoff` and `rw request handback` as callers; attach-or-view on remote rows (D17). Proof added: a take issued from the authority host moves a laptop-controlled throwaway thread when the laptop client connects and leaves it pending while the laptop is off; a take issued by an agent over ssh to the authority works the same way; `cancel` withdraws a pending take; a take on a thread without a complete destination generation fails with the error on the record; with the laptop client stopped and its heartbeat aged past `absent_after_seconds`, a take to the authority of a laptop-controlled throwaway thread whose last status is `done` completes from the complete generations, the restarted laptop agent is refused its next turn by the stale epoch, and the same take with last status `working` stays pending without `--when now`; the `rw-*` attach path from a remote row reuses a visit endpoint.

P4 adds: `send` (D16). Proof added: a prompt sent from the authority and from a consumer over SSH lands in the controller's pane as one message, the following Working event carries its `prompt_id`, `--when idle` waits out a working turn, a prompt for an offline laptop is delivered on reconnect inside its TTL and expires outside it, and the hook and `watch` need no change for a consumer to observe delivery.

### Risks recorded

- R7 Manifest drift between hosts: the mini reads its own dotfiles checkout, so a rule added on the laptop takes effect there only after `git pull`. The generation's manifest fingerprint makes the mismatch visible; `rw doctor` should report differing fingerprints. Accepted for the prototype.
- R8 A pattern typo can exclude work product (a too-broad `out` rule, say). Excluded files are never deleted on either side, so the loss is "not mirrored", caught by the resume notice. The merged-rule command is the check before the first handoff of a root.
- R9 `send` is only as safe as the adapter's paste: a prompt that the agent's TUI interprets as keys would be a delivery bug, not a mirroring one. The adapter must use bracketed paste and a single Enter, and the test suite must include a multi-line prompt with leading slashes and control characters stripped.
- R11 An absent-controller take (D19) can freeze a turn the laptop was still finishing when it slept; the user sees the wake-up line and the authority's copy lacks that turn's tail. Bounded by D3 and visible, but it is the one place an agent's action can cost the user work. The `working` guard and the 120 s absence threshold are the mitigations; P5 should record how often it triggers.
- R10 The laptop client is a new long-lived process per tmux server. If it dies, nothing is lost (the spool, requests and prompts wait on the authority), but takes and sends for the laptop stall silently until the next tmux start. `rw doctor` and the status chip should show client liveness.

### Resolved decisions (2026-11-25)

- K1 Agent-initiated `take` is honored at once; `cancel` withdraws it. Revisit after the P4 consumer trial. (D15)
- K2 LFS objects are never mirrored; the controller runs `git lfs pull`. (D10)
- K3 The laptop's `~/Developer/decompilation` is the source of truth. No merge. Operator step S1 below.
- K4 The laptop's alias is the constant `laptop`; no config key, no hostname derivation. (D13, I3 amendment)

### Operator steps before P2's first generation

These are Kalem's, by hand, and rw never guesses at them.

- S1 decompilation: on the mini, clear `~/Developer/decompilation` (the first generation then arrives as a full bundle plus the included ignored set; its 2.5 GB of snapshots are excluded by the manifest and must be re-pulled there if that lane needs them), remove the `~/Developer/idol-app` and `~/Developer/rea` symlinks, and on the laptop retire the stale `idol-app` record (F8) with `rw forget ~/Developer/idol-app --force` or `rw reclaim --force`, whichever `rw doctor` recommends for a record with no live endpoints. Anything on the mini worth keeping (the 187 newer cutai files, F4) is copied to the laptop first.
- S2 (optional, enables attach and fresh `show` from the mini while the laptop is awake, D13 and D17): add the mini's `~/.ssh/id_ed25519.pub` to the laptop's `~/.ssh/authorized_keys` and a `Host laptop` entry with the MagicDNS name in the mini's `~/.ssh/config.local`. Without it everything in this revision still works; laptop-controlled threads are then view-only from elsewhere.

## P2 build outcomes (2026-11-25)

Built from `docs/tasks/remote-thread-mirroring-p2-plan.md` on branch `feat/remote-thread-mirroring`, shadow mode only, `mode: "off"` still the shipped default. Codes continue the P0/P1 contract (I17 on), the findings (F11 on) and the risks (R12 on). The automated proofs P2-P01 to P2-P14 pass in sandbox tests; P2-P06 and P2-P07 still need the real-host measurements and drills in `tmux/local-plugins/tmux-remote-workspaces/tests/p2-evidence/README.md`.

### Files

| Path (under `tmux/local-plugins/tmux-remote-workspaces/`) | Role |
|---|---|
| `libexec/threads/mirror_store.py` | Generation staging, hash checks, immutable promotion, epoch-checked registration, rejection, crash reconcile |
| `libexec/threads/mirror_transport.py` | Push (`receive-generation`), pull (`fetch-generation`, `mark-complete`) as safe tar streams over the authority's ssh alias |
| `libexec/threads/mirror_rules.py` | `mirror-ignore` parsing, section selection, git's own ignore engine, scan, size cap, notice, `never_mirror` eligibility, the future `take` refusal predicate |
| `libexec/threads/mirror_source.py` | Portable git/plain source capture, nested submodule units, validation by reconstruction, pull packer, sandbox materialization |
| `libexec/threads/mirror_conv.py` | Adapter enumeration, one-time neutral archive seed, hot conversation generations, sandbox materialization |
| `libexec/threads/mirror_loop.py` | The per-host mirror loop (event-driven since 2026-11-28, I34; originally 10/30 s deadlines and Watchman settle), pulls, archive chunks, retention |
| `libexec/threads/control_plane.py` | `rw threads list`, the control revision, `watch --control --host laptop`, the laptop client and `feed.json` |
| `scripts/threads-launch.sh` | Plugin launch of the client and the mirror loop, shadow only |
| `mirror-ignore` | D9 manifest |
| `libexec/adapters/{claude,pi}` | `enumerate`; atomic `install` |
| `../tmux-agent-sessions/picker/` and `scripts/rw-picker.sh` | Remote-thread rows from `feed.json`; the `prefix e` cap confirmation |

### Decisions

- I17 Sibling modules receive the rwthreads module injected as `rt` (`_bind_siblings`) instead of importing the script a second time. Every new command sits behind the I1 gate; the off/control gate test iterates `P2_COMMANDS`.
- I18 Promotion order: validate outside the lock, then under the authority lock re-check controller, epoch and (for a root) the worktree lock, rename staging to `generations/<gid>`, register the mirror-index entry and the thread's `latest_*_generation`, and only then replace `current.json`. `reconcile-mirrors` removes dead staging, removes a renamed but unregistered generation, and repairs a `current.json` that is behind the index. Refused payloads stay under `rejected/` with their reason and in the index's `rejected` list.
- I19 `complete_hosts` lists the hosts holding a promoted copy of a generation. A pushing controller does not keep its own copy (its live workspace is the owner state); a puller reports itself with `mark-complete`. Registration never touches the journal, its waiters or the hook; it bumps the control revision.
- I20 The laptop's alias is `laptop` whenever neither the short hostname nor `host-alias` names the authority or a configured worker; nothing is written on the laptop. `RW_THREADS_FAKE_HOSTNAME` is the test seam.
- I21 Source payload: `git/{bundle,state.json,staged.patch,unstaged.patch,untracked.list}`, `tree.json` (untracked and included ignored content, symlinks, modes) and new `objects/<sha256>`; a plain root has only `tree.json` and objects. Each initialized submodule is a unit under `submodules/<path>/.git/`. The destination object store is a bare repo per root (and per module) with `gc.auto=0`, refs under `refs/gen/<gid>/`, plus `files/<sha256>`. Conversation payload: the exact `session.jsonl` and neutral `meta.json`.
- I22 The source content fingerprint is semantic: file contents, modes and symlink targets of the materialized tree, HEAD and branch state, refs, the index, gitlinks, every unit's fingerprint and the manifest fingerprint; never mtimes. A capture whose fingerprint changes between the two reads is abandoned. "Unchanged" also requires the same epoch and source host, so a new controller gets its own generation.
- I23 `mirror-now <id> --allow-size` sets `mirror_allow_size` on the root's mirror-index record and clears a `first_generation_over_cap` error; it never calls handoff or changes ownership.
- I24 A submodule committed ahead of the superproject's gitlink is carried, not refused: the record keeps both `gitlink` and `head`, and validation checks each.
- I25 `Store.save_thread` bumps `authority/control-revision`, which wakes only `authority/control-waiters/`. A heartbeat writes `hosts/laptop.json` without a bump; the client refreshes `feed.json`'s `confirmed_at` on every heartbeat it sends, so the picker can mark a feed stale.
- I26 Retention: outside retention a conversation or root keeps only its current generation; a retained one (working, recent, pinned, or a root with a pinned thread) keeps its current generation and the one before it. A base generation is not a dependency (complete `tree.json`, objects kept while any kept tree lists them, commits reachable from the kept generation's own refs). Objects younger than 600 s are never pruned, since a promotion may be about to reference them.
- I27 Picker: `ctrl-v` (or `C-a v`) views a remote-thread row, because bare letters type into the picker's query (D104); `enter` and `C-a T` do nothing on such a row. The view popup opens after the picker exits, since tmux draws one popup per client. Duplicate suppression is recorded as D113 in `docs/tmux-agent-sessions.md`.
- I28 (superseded 2026-11-28 by I34: Watchman removed) Watchman: one persistent `watchman -j` subscription process per locally controlled root with `settle`; the periodic pass always remains and covers a missing or failing Watchman.
- I29 The archive seed reads each enumerated provider file directly with the stat/hash/copy/stat/hash check instead of `export`. A partial tail older than an hour is skipped rather than deferring the completion marker forever.
- I30 (superseded 2026-11-28 by I34) The mirror loop's default passes run every 8 s (conversations) and 25 s (sources). The sandbox lag run with 10 s and 30 s passes measured a conversation maximum of 10.37 s: a pass that starts at the deadline still needs its capture and push. D3's 10 s and 30 s are bounds on promotion lag, so the schedule leaves room under them.
- I31 Outside `shadow`, `scripts/threads-launch.sh` removes a `feed.json` left from an earlier shadow period (and nothing else), so a rollback to `off` does not leave stale remote-thread rows in the picker.

### Findings and outcomes

- F11 Fixed. Retention read only the superproject's `tree.json`, so a current generation's submodule unit objects counted as unreferenced and would have been deleted once older than the grace period, breaking that generation. Every `tree.json` of a kept generation is now read.
- F12 Fixed. Keeping every base of a kept generation kept a root's whole incremental chain forever.
- F13 Fixed. Retention removed nothing from a retained thread, so a working conversation stored a full transcript copy every 10 seconds. Retained mirrors are thinned to two generations (I26). This narrows the plan's "remove only outside retention" to "remove only superseded or out-of-retention generations".
- F14 Open. The client and mirror-loop tests rely on wait windows of a few seconds and failed occasionally while other heavy test files ran concurrently; alone they pass.

### Risks

- R12 Each conversation generation is a full transcript copy (up to two per retained thread on each host). Bounded, but a large transcript costs its size again per generation.
- R13 The archive seed opens one ssh connection per transcript, so the laptop's first seed is slow; it is resumable and runs in budgeted chunks.
- R14 (void 2026-11-28: Watchman removed, I34) The Watchman JSON protocol path is tested only against a fake; the real-host drills must confirm it, or the periodic pass is what runs.
- R15 The picker's view popup and the `prefix e` cap rows are untested against a live tmux.
- R16 The mirror loop and client start from the tmux plugin. The authority runs its loop only while its tmux server runs (F9: the mini's server was not running), so the archive seed and authority-side mirroring wait for it.

## Revision 2026-11-28: event-driven sync, `rw threads mode`, wake-up registrations

Goal (from the brief): merge and run shadow on both Macs, and let any Grok Bot agent drive focus work through the always-on mini with the laptop asleep, woken exactly when a thread reaches awaiting or done, with no polling and no token cost while waiting. Kalem's decisions, condensed: (1) sync when a turn ends, on laptop sleep (never delaying it), on handoff/take, plus a safety pass about every 2 minutes, replacing the 8 s / 25 s loop; conversations may sync more often if resume quality needs it, decided on evidence; (2) `rw threads mode off|shadow|control` turns mirroring on or off without editing tracked config; (3) agents register webhook wake-ups for a thread's or all threads' awaiting/done events, delivered by the one global hook, with the core storing only opaque registrations; (4) the focus-agents skill waits by `subscribe` or a background `watch`, never by polling.

### Decisions

- I32 Mode override. `rw threads mode` shows `mode`, `source` (`override` or `config`) and the `config.json` value (`--json` also gives both paths). `rw threads mode off|shadow` writes the host-local file `$STATE/mode` (0600, the state directory 0700), or removes it when `config.json` already names that mode, so the tracked default leaves nothing behind. It then runs `scripts/threads-launch.sh`, and `off` also sends SIGTERM to this host's client and mirror loop (a pid is signalled only when its command line names `rwthreads.py`). It prints a reminder to set the other host. `control` is refused with exit 7 (P3, not built), and so is any change away from a `control` mode, because leaving control needs the safe rollback first. The override wins in `rwthreads.py`, `scripts/threads-mode.sh` (used by the launcher and `rw-handoff.sh`), and both publisher taps; an invalid override word is ignored everywhere and the config decides. This replaces the runbook's skip-worktree edit: no git index state, it survives `git pull`, and removing the state directory returns the host to the tracked mode. Kalem asked to respect the skip-worktree approach; the override file does the same job (tracked config stays `off`, nothing to commit by accident) with less to undo, and a host-local `on_status` other than the shipped one is the only case that still needs skip-worktree.
- I33 A relative `on_status` argv[0] that contains a slash resolves beside `config.json` (so `hooks/on-status-webhook` works from any cwd); every argv entry must be a non-empty string.
- I34 Event-driven mirror loop (amends D3, I28, I30). The loop blocks in `select` on a kick FIFO and the power listener and runs one pass over the union of what asked, after a 1 s coalesce window measured from the oldest request. Triggers:
  - `status`: `process-spool` kicks the threads whose events the authority committed (turn start and turn end), on whichever host published them;
  - `feed`: the laptop client kicks a pull-only pass when it accepts a new control revision or the first snapshot of a connection;
  - `sleep` / `wake`: `libexec/threads/power-events.js` (JXA, NSWorkspace will-sleep and did-wake, which need no acknowledgement, so it cannot delay sleep; IOKit `IORegisterForSystemPower` was rejected because it must acknowledge and can hold sleep up to 30 s). A wall-clock jump against the monotonic clock also counts as a wake. A wake runs reconcile and a full pass; a second wake within 10 s is ignored;
  - `handoff`: `rw-handoff.sh` starts `mirror-kick --reason handoff` detached right after the agents stop, in shadow only. P3's `take` must do the same;
  - `safety`: a full pass every `safety_pass_seconds` (120);
  - `retry`: after the authority was unreachable, 15 s, 30 s, then every 60 s, and at once on a feed kick.
  A kick is a request file in `mirror-loop/kicks/` plus a FIFO poke, never a process; with no loop running the request waits for the next start. At 256 requests one overflow request asks for a full pass. `rw threads mirror-kick [--thread <id>]... [--reason <r>]` is the manual kick. `status.json` reports `triggers`, `last_trigger`, `power` and `last_pass`. The 8 s and 25 s cadences, their environment variables and Watchman are removed. Conversations and sources use the same triggers: resume happens at a turn boundary (D5, D19), which the status kick covers; a conversation generation is a full transcript copy (R12; transcripts of the last 14 days: n=341, median 1.2 MB, p90 3.8 MB, max 78 MB), so extra conversation passes would cost a full copy each for no resume gain; and the measured turn-end lag (below) left no reason for a faster conversation channel.
- I35 Wake-up registrations (D20) are matched and consumed inside the authority lock right after the commit (`subscriptions.claim_locked`, called from `ingest_one` only when a hook is configured), and handed to the hook in the payload. Storage: `authority/subscriptions/<id>.json` (0600), fields `schema, version, subscription_id, thread_id (null for --all), statuses, after, target, tag, created_at, expires_at`, plus `auth` (`bearer`|`hmac`) and `secret`, and `header` when the subscriber named one. A registration fires once (deleted when claimed) or expires (`--ttl`, default 86400 s, at most 30 days; expired ones are pruned at claim and subscribe time). At most 1000 live registrations.
- D20 Wake-up registrations. `rw threads subscribe <id>|--all --until <statuses> --url-file <file>|- [--tag <opaque>] [--ttl <s>] [--after <seq>]` and `rw threads unsubscribe <id>` (CLI section). The core stores and forwards an opaque target, tag and, when the subscriber supplied one, auth secret (`auth=bearer|hmac`, `header`, `secret` lines after the URL in the same file or stdin); it never opens, parses, prints or logs the target or the secret, and it knows nothing about Grok Bot (non-goals). A subscribe makes the same atomic check as a one-shot watch, so it either returns `matched` with the event or arms a registration that cannot miss an event committed after its `after` sequence. Delivery is the hook's: the shipped `hooks/on-status-webhook` (Python 3.9 stdlib plus curl) exits at once for an event without `subscriptions`, otherwise POSTs `{thread_id, status, message (2000 characters), message_truncated, caller_tag, tag, subscription_id, event_id, sequence, root, host, occurred_at}` as JSON to each http(s) target in parallel within the hook timeout less 1.5 s. The URL and any secret reach curl only as a config on its stdin (`curl -K -`), never in an argv, environment or log; the secret rests only in the 0600 registration. `auth=bearer` adds `Authorization: Bearer <secret>`; `auth=hmac` adds the subscriber-named header (default `Stripe-Signature`) holding `t=<unix>,v1=<hex HMAC-SHA256 of "<unix>.<body>">`. `authority/hooks/webhook.log` (0600, rotated at 256 KiB) records `{at, event_id, subscription_id, http_code|curl_exit|error}`. No retry: a failed delivery is a lost wake, and the consumer recovers with `rw threads watch --after`. The tracked `on_status` default changes from `null` to `["hooks/on-status-webhook"]`, which is inert outside shadow and costs one short process per committed event in shadow.

### Measured lag (sandbox, `tests/p2-evidence/sandbox-lag-2026-11-28-events.{md,jsonl}`)

Production settings (120 s safety pass, 1 s coalesce), 25 turns: conversation promoted after the turn's awaiting event at max 1.70 s, p95 1.69 s (bound 10 s); a source marker written inside the turn at max 2.52 s over 24 counted samples (bound 30 s; one sample was promoted by a safety pass before its event and is not counted). With a 20 s safety interval and 8 samples, out-of-turn changes were promoted at max 16.79 s (conversation) and 20.30 s (source), inside the interval plus one pass. Laptop pass bodies: a one-thread status pass median 0.58 s, max 1.02 s over 101 passes; an empty pull pass 0.01 s; an unchanged full pass 0.30 s. An idle loop used no measurable CPU over 4 s.

### Findings and outcomes

- F15 Open, cause unknown. On 2026-11-28 around 19:29 the whole plugin `tests/` directory vanished from the worktree while the baseline suite ran (inside `test_threads_submodules.sh`), with two agents working. Neither ran a destructive command against it; it was restored with `git restore tests` and did not recur in later full runs, each checked with `git status --short tests/ | grep '^ D'`. A lead from the U1 agent: `rm` on this machine goes through a `trash` wrapper, so a sandbox cleanup that resolves a path wrongly would move it to the Trash rather than fail loudly. Check the Trash for a `tests` folder from that time before the next long run.
- F16 Commit 18c6e12 (subscriptions) also carries the event-loop unit's Watchman-removal hunks in `tests/test_threads_core.sh` and `tests/threads_p2_lib.sh` (a pathspec commit takes the working-tree file, not a hand-staged partial). The final tree is right; only bisecting between 18c6e12 and d418c98 would see those tests without their loop.
- F17 Open. `Brewfile`, `Brewfile.headless` and `setup/tool-parity-exceptions.txt` still list `watchman`, which nothing uses now. Left for a separate cleanup.

### Risks

- R17 Real sleep delivery is unverified. `power-events.js` passes a self-posted notification test, but whether macOS delivers will-sleep to an `osascript` started from the tmux server, early enough for a pass, is drill b. Without it, the wake check and the safety pass still bound the loss to work since the last turn boundary.
- R18 A registration is consumed when claimed, so a failed or timed-out POST loses that wake. Consumers that must not miss one should pair `subscribe` with a later `watch --after`, or re-subscribe with `--after` on startup.
- R19 Registration targets and, when the subscriber supplied one, the auth secret are stored at rest on the authority in 0600 files under a 0700 directory, and in the hook payload file for the hook's lifetime (deleted by `run-hook`; a SIGKILLed supervisor would leave it).
- R20 The loop notices that its tmux server died only at its next wake-up, at most one safety interval later, so a replacement loop wakes the old one through its FIFO to take over.

## Revision 2026-12-04: peer hosts, uniform root mirrors and observer state

Status: accepted. This revision replaces the single always-on authority with equal peer hosts and incorporates the 2026-12-04 peer-host decisions. The P0-P2 build outcomes above remain an accurate record of the current shadow implementation. They are not proof of this topology.

### Supersession and retained decisions

The authority-specific parts of D1-D8 and D13-D20 are superseded as follows: D2, D5, D7, D13-D17 and D19 are replaced by D21-D28 below; D1, D3, D4, D6, D8 and D20 are amended by them. D12's status-only tracked-root exception is replaced by D24. D18 remains unchanged: all host traffic uses OpenSSH over the tailnet. D9-D11 remain unchanged except that every peer, rather than one authority, evaluates eligibility and stores takeable generations.

The topology-specific implementation contracts I2-I5, I8-I14, I16, I18-I20, I22, I25 and I31-I35 are superseded by I36-I44. The generation payload, validation and retention work in I17, I21, I23, I24 and I26 remains the implementation base. The first 2026-12-04 webhook revision remains part of the contract. Where older active prose names an authority, fixed laptop, global integer sequence or status-only tracked root, this revision controls; that prose describes the current shadow implementation and migration source, not the peer target.

### Decisions

#### D21 Peers, observers and clients have separate roles

A configured **peer** may own roots and threads, stores the replicated control plane and complete checkpoints, and may deliver hooks for work it owns. No peer is special because it is a laptop, mini or usually online. Every peer has an immutable host ID used for conflict ordering and a changeable alias used for display and SSH.

A configured **observer** receives the read-only light state from D25, full status journals and full raw transcripts of open threads (Kalem's correction of 2026-12-05, below). It never receives source file payloads, subscription targets or subscription secrets; never owns, takes, starts or runs a thread; never holds a root lock; and never runs a status hook. The Grok Bot host `grokbot-user-156026500` is an observer.

An unconfigured **client** stores no replica. It may call a reachable peer's public commands but can never become an owner. “Every host” in the peer rules means every configured peer, not observers or clients.

Peer configuration is an ordered list of `{alias, host_id, role}` records. Every peer must be mutually reachable over the existing SSH aliases and must use the same membership and order. A new peer may receive replicated state immediately but is not a take destination until it holds a complete checkpoint for that root and thread.

#### D22 Thread control and root locks are replicated claims

Each thread has one immutable control claim `(epoch, owner_host_id)`. Each tracked root has a separate lock claim `(root_epoch, owner_host_id, thread_id|null)`, so two different threads cannot use unrelated thread epochs to claim the same worktree. The lexicographically larger tuple wins; host IDs, not aliases, break equal-epoch ties.

The winning owner is in charge of its local thread journal, provider binding, checkpoints, worktree, hook delivery and pending prompt delivery. It alone may start another turn or publish current status. Local file locks serialize operations on one host. Replicated claims settle conflicts between hosts after they exchange state.

Two isolated peers may both write before learning of the other claim. The tuple rule converges deterministically but does not fence an isolated old owner. Preventing that would require a quorum or witness and would contradict the accepted rule that one reachable peer may force a take. The recovery rule in D26 contains the conflict without claiming that it prevented split brain.

#### D23 A checkpoint is the takeable unit

A complete checkpoint is one immutable record that pairs a validated source generation, a validated conversation generation when the root has a thread, the root tree hash, the source fingerprint covering Git refs, index, patches, untracked and included ignored state, the transcript fingerprint, the owner claim, the root-lock claim and the peers that hold both payloads. A root without an agent pairs its source generation with a null conversation generation. Independently selected “latest” source and conversation generations are never a take source.

A clean take asks the reachable owner to quiesce at a turn boundary, publish one checkpoint, increment and transfer the thread and root claims, and let the destination materialize and resume. The current user-facing `/remote-handoff` and `rw` handoff commands call this path in control mode.

For a forced take, the serving peer first exchanges state with every reachable peer. The destination uses its newest complete local checkpoint, or fetches the newest complete checkpoint from a reachable peer before claiming. It then increments both claims from the greatest values it has observed. A missing complete checkpoint refuses the take. When the last committed status is `working`, forced take remains pending unless the caller explicitly uses `--when now`.

Before confirmation, forced take shows the old owner's last status and its age, the selected checkpoint time, and whether the latest replicated file map from D25 is newer than that checkpoint. This reports known exposure; it does not pretend an unreachable owner's final writes are visible.

#### D24 Every rw root mirrors under one rule

Every root tracked by `rw` has a replicated root record and source generations, whether or not an agent thread exists. There are no handoff-only roots. In control mode, plain `rw handoff`, `handback` and `reclaim` fold into the same root-claim, checkpoint and recovery path as thread takes. Shadow mode continues to leave the legacy commands untouched.

Heavy file content mirrors to every peer on these triggers:

- within D3's bounds after each associated turn starts or ends;
- before a clean handoff or take changes control;
- best effort on sleep, without delaying sleep; and
- on the safety pass, about every two minutes, for changes made outside a turn.

A peer becomes takeable for a root only after it holds the latest complete checkpoint advertised for that root. D9-D11 exclusions, first-generation cap and submodule handling still apply. A `never_mirror` entry now means the root cannot enter the rw root registry at all: `handoff`, `take` and remote `start` refuse it, while a local thread may still publish status. This keeps host-bound toolchains and locked Ghidra data local without creating a handoff-only or status-only tracked root.

#### D25 Light state follows every change

For each tracked root, the owner maintains a file map containing path, type, mode, size, mtime and content hash. File hashes roll into directory hashes and one root tree hash. A changed-path cache rehashes only affected files; a full safety scan repairs missed notifications. Changes are coalesced for a few seconds, then the updated map and tree hash replicate to every peer and observer without waiting for a heavy source generation.

An open thread's provider transcript replicates to peers and to observers on the same debounced change path. That private transcript replica is recovery and inspection state; only a D23 paired checkpoint makes a destination takeable. Observers receive the full raw transcript, the full status journal (including messages and caller tags) and the thread and root records, so observer `show` returns the latest assistant text with its source and age.

The light path never carries root file contents, Git objects, patches, untracked archives, subscription targets or subscription secrets to an observer. A newer map or transcript hash tells a reader exactly what owner state was observed and that heavy content may still lag; neither is a resumable generation.

**Correction 2026-12-05 (Kalem, overrides the spec agent's pushback).** The observer (the Grok Bot box, tailnet host `grokbot-user-156026500`) must receive full raw open-thread transcripts, file maps, status and journals. Secrets that appear inside transcripts or messages reaching the observer are acceptable to Kalem. File contents still never go to the observer, and the observer still never owns, takes, starts or runs a thread. The earlier metadata-only observer schema (no caller tag, no message, no transcript text) is withdrawn.

#### D26 A returning losing owner keeps both states

Before a returning host starts another turn, it exchanges claims. If its claim loses, it stops the stale provider and freezes the local root. It compares the live root tree hash with the exact checkpoint tree hash from which the winning owner took control, and independently compares the full source/Git-state and transcript fingerprints recorded by D23.

Only equality of all applicable fingerprints means nothing unique remains. Any difference creates an immutable recovery generation before the stale workspace is made non-writable; a transcript-only or Git-state-only difference still counts. For a Git root, rw creates a deterministic recovery ref and preserves the refs, index, staged and unstaged patches, untracked and included ignored payloads, submodule state and conversation state. A Git branch alone is insufficient. For a plain root, rw materializes a sibling recovery directory. The recovery record names the losing and winning claims, the base checkpoint and which fingerprints differed.

Recovery data is surfaced by `rw threads show`, `rw status` and the picker. It is never auto-merged, overwritten, pruned or deleted. Cleanup requires an explicit later user action outside takeover.

#### D27 Journals, routing and commands are peer based

Status events are immutable and deduplicate by `event_id`. They carry the owner host ID, owner epoch and a per-origin sequence. Peers retain their union. Current status comes only from the winning claim's events; losing-branch events remain available for recovery and diagnosis.

A global authority-assigned integer sequence cannot survive a partition. The peer syntax is `rw threads watch ... [--after <cursor>]` and `rw threads subscribe ... [--after <cursor>]`. Each event and snapshot JSON object includes an opaque `cursor`; `matched` returns the matched event's cursor, `armed` returns its baseline cursor, and each webhook body includes the matched cursor. A consumer passes that token back unchanged and never parses or orders it. Migration also accepts a decimal legacy `--after` only for events imported from the old mini journal and emits an opaque cursor thereafter. The numeric `sequence` field remains during migration as the event origin's sequence, not a global ordering promise. Webhook payloads retain stable `event_id` and `subscription_id` values.

`rw` first tries the cached current owner, then reachable peers in configured order. The first reachable peer reconciles with all peers it can reach before mutating state. Host order chooses a route, never a winner. Reads may come from a replica and report its serving host and freshness. `send` is delivered only by the winning owner; another peer queues it or tells the caller to take, never pastes into a stale pane.

Any reachable peer accepts `start`; that peer is the default owner, and the existing `--worker <alias>` option may name another takeable peer. Any reachable peer also accepts `list`, `show`, `watch`, `subscribe`, `send` and `take`, then serves locally or routes by these rules. The Grok Bot uses the same interface as a human client.

#### D28 The observer is a read fallback, not another control plane

Configured observers receive D25 light-state revisions, full status events and raw transcripts over the tailnet. Because the Grok Bot box accepts no inbound SSH from the Macs while it can SSH into them (verified 2026-12-05), delivery is observer initiated: the observer keeps one blocking `observer-feed` SSH stream open to each reachable peer, and the peer writes each change to that stream as it commits. Any reconciled peer can serve the feed, which also repairs gaps. The observer merges immutable event metadata and replaces keyed light-state records, but originates no control record and participates in no winner decision.

The observer exposes only `list`, `show` and bounded journal reads from its local copy. It refuses `start`, `send`, `take`, `subscribe`, `unsubscribe`, blocking `watch`, generation transfer and hook commands. Bots use it only when no peer is reachable. Webhook subscription through a peer remains the only wake mechanism, so the observer adds no second hook runner, secret store or notification path.

#### D29 Subscriptions and authenticated hooks remain owner delivered

Subscription records, expiry records, unsubscribe tombstones, `(subscription_id, event_id)` claim tombstones and delivery-attempt records replicate to every peer, including each subscription's opaque target and optional `auth`, `header` and `secret`. They never replicate to observers or clients. Files remain 0600 under 0700 state directories.

A subscribe sent through a non-owner peer is forwarded to the winning owner. It returns `armed` only after that owner atomically checks its merged journal position and stores the registration; if the owner is unreachable, subscribe exits 6 rather than claim a wake it cannot guarantee. Only the winning owner claims a subscription while committing its matching event and starts the hook. Normal reconciliation therefore cannot redeliver it. During a partition, isolated owners may both deliver; this rare duplicate is accepted. Consumers deduplicate by the stable subscription and event IDs and recover missed wakes through the journal.

Commit `964c707` remains wire-compatible: the URL-file/stdin channel, limits, unauthenticated POST behavior, Bearer and Stripe-style HMAC fields, exact `"<unix>.<body>"` signing, private hook payload, and ban on URLs or secrets in argv, environment and logs do not change. Migration preserves each active subscription's ID, target, tag, expiry, auth fields and secret; it converts the old mini `after` integer to an opaque cursor and replicates the resulting record before peer control starts.

#### D30 Peer cutover imports the existing shadow state once

The current `authority/` store remains the only writer while peer shadow is proved. An idempotent importer takes one locked snapshot of the authority store and legacy rw ownership records. It preserves stable thread and subscription IDs, provider bindings, caller tags on peers, pins, journal event IDs, statuses, generation IDs and indexes, complete-host facts, pending/error records, root identities and current ownership. It maps each integer control epoch to `(epoch, configured_host_id)`, creates separate root claims from the worktree locks and ownership records, and converts journal positions to I39 cursors.

Existing independent source and conversation pointers become a D23 checkpoint only when both records name the same owner epoch, validate, and are complete on that peer. A root without a thread needs only its validated source. Anything else imports for history but remains non-takeable until the current owner publishes a fresh paired checkpoint.

Control cutover is one explicit operation: stop and quiesce the authority client, mirror loop and publisher flushers; take and import a final locked snapshot; compare record counts, IDs, event IDs, generation fingerprints and active subscriptions on every peer; then write one replicated cutover marker containing the snapshot hash and membership fingerprint before enabling peer writes and peer publisher taps. The old `authority/` tree becomes read-only migration evidence. No process may write both stores or relay to the old authority after the marker.

A failure before the marker leaves the authority path active and discards only peer staging. A failure after the marker leaves peer control active and requires the existing explicit safe rollback; it never silently re-enables the authority path. The importer is rerunnable against the same snapshot hash without creating a second claim, event, binding, generation or hook delivery.

### Implementation invariants

- **I36 Peer state.** Replace `authority/` with a local `peer/` store holding immutable claims, root and thread records, events, checkpoints, generation indexes, subscriptions and tombstones. One local flock protects each atomic mutation; anti-entropy merges immutable records and deterministic keyed winners.
- **I37 Identity and membership.** A peer's persisted immutable host ID must match the configured ID. Alias changes do not alter conflict order. Membership or order drift is a `rw doctor` error and blocks take, start and control transfer while reads remain available.
- **I38 Checkpoint promotion.** Existing staging, hash validation and atomic generation promotion stay. A checkpoint is advertised only after both referenced payloads validate locally. `complete_hosts` is derived from peer acknowledgements of that paired record.
- **I39 Journal cursors.** Events use `(origin_host_id, origin_sequence)` plus `event_id`; opaque cursors carry the observed position per origin. Every event, snapshot, matched/armed result and webhook exposes the cursor described by D27. A one-shot watch or subscribe checks merged current state and records its cursor atomically under the local peer lock.
- **I40 Replication loop.** Event and control changes kick immediate all-peer anti-entropy. D24 heavy triggers carry checkpoint payloads. D25 filesystem and transcript changes update the cached light projection after a short debounce. The safety pass reconciles claims, maps, events, tombstones and missing payloads.
- **I41 Owner gate and recovery.** Provider turn start, source capture, status commit, prompt paste and hook dispatch re-read the local winning thread and root claims. A host that learns it lost blocks those actions, stops the stale provider, hashes the frozen root and completes D26 before ordinary cleanup.
- **I42 Observer projection.** Observer records have a separate schema and transport command containing thread and root records, file maps, full status events and raw transcript bytes of open threads. The sender omits subscription records, tombstone secrets, generation and checkpoint payloads and root file contents. The receiver rejects subscription and source payload members; it has no dispatch path for owner or hook operations.
- **I43 Routing and launch.** Public commands share one resolver: cached owner, then configured peer order. A mutation reconciles reachable peers before applying its precondition. The launcher starts the replication and mirror loops on every peer, the projection receiver on observers, and neither on clients.
- **I44 Migration gate.** Peer control mode refuses to start without D30's replicated cutover marker matching the local membership fingerprint. The importer records its source snapshot hash and is idempotent. Launch and publisher gates select exactly one store generation, so authority and peer writers cannot overlap.

### Failure behavior

- **Owner unreachable:** reads use a peer replica. A mutation queues for the owner or requires an explicit forced take. No checkpoint means no take.
- **Peer partition:** both sides may temporarily write. On contact the greater claims win and D26 preserves a differing losing tree and conversation.
- **Light map newer than checkpoint:** report it before forced take. The newer map is evidence of possible loss, not materializable file content.
- **Observer unavailable or stale:** peer operation is unaffected. Observer reads mark their source and age; it never becomes an owner or wake path.
- **Subscription race:** duplicate partition delivery is accepted; missed delivery still recovers from the replicated journal.
- **New or lagging peer:** it may serve reads but is not a take destination until the paired checkpoint is complete locally.

### Risks

- **R21 Live split brain.** A forced take during a partition can leave two writers until claims meet. Recovery preserves both histories but cannot undo external side effects produced by two agents.
- **R22 Light-state cost.** Hashing changed large files and replicating active transcripts may consume CPU, bandwidth and observer disk. Debouncing, changed-path hashing and measured caps must keep it below the agent loop's latency budget.
- **R23 Wider secret storage.** Every peer stores subscription targets and secrets. Compromise of any peer exposes them; observers and clients must be proven unable to receive those fields.
- **R24 Duplicate wake.** Isolated owners can both POST one subscription event. Stable IDs make the duplicate detectable but do not force a consumer to implement deduplication correctly.
- **R25 Recovery growth.** Recovery generations are never automatically pruned, so repeated partitions can consume unbounded disk until the user resolves them.
- **R26 Membership drift.** Different host IDs, roles or order can produce stale routes or unsafe claims. I37 blocks mutations instead of guessing.
- **R27 Observer sensitivity and staleness.** The observer holds root names, file names, timestamps, hashes, status messages, caller tags and full raw transcripts of open threads, which can contain secrets the agents read or printed. Kalem accepted this on 2026-12-05. It still holds no source file contents and no subscription target or secret. Observer state needs private storage and must label stale reads.
- **R28 Peer fan-out.** Uniform roots and complete checkpoints multiply storage and first-sync traffic by the peer count. A lagging peer remains readable but non-takeable.
- **R29 Cutover split state.** A crash or stray legacy process around migration could create two writable stores. D30 and I44 require a final quiesce, verified snapshot and one-way marker; P2P must fault every boundary.

### Revised phases and proof

The existing P0-P2 tests continue to protect reusable payload and status behavior. Add a peer-shadow migration phase before control:

- **P2P Peer shadow.** Three sandbox peers and one observer replicate claims, journals, light maps, open transcripts, subscriptions, tombstones and paired checkpoints. Prove equal-epoch host-ID tie-breaks, different-thread root-lock conflicts, opaque cursor reconnect and legacy-cursor migration, membership-drift refusal, observer receipt of full transcripts and journals with no file contents or subscription data, `never_mirror` registry refusal, and that a new peer is not takeable before checkpoint completion. Prove every admitted rw root, including one with no thread, mirrors under D24. Run D30 twice against the same fixture and prove stable IDs/counts, no duplicate event or hook, invalid independent generation pairs remain non-takeable, pre-marker failure leaves authority active, and the cutover marker leaves only peer writers.
- **P3 Peer control.** Prove clean handoff and forced take, the `working`/`--when now` guard, simultaneous partition takes, owner-only prompt and hook delivery, returning-owner stand-down, separate tree, Git-state and transcript fingerprint comparisons, transcript-only recovery, Git recovery ref plus payload, plain-root sibling recovery, and no automatic deletion. Legacy `rw handoff`, handback and reclaim must use this path in control mode.
- **P4 Consumer and observer trial.** From the Grok Bot observer host, start a thread through each reachable peer, subscribe through that peer, receive awaiting/done without polling, continue with `send`, and read the observer copy with all peers unreachable. Prove the observer refuses ownership, blocking watch, subscription, subscription secrets and file payloads.
- **P5 Partition soak and cutover.** Add real three-peer partition/heal, stale routing, peer restart, membership change, every-root safety pass, light-before-heavy lag, duplicate webhook and recovery-retention drills. Cutover still requires no unresolved generation-integrity failure; accepted duplicate hooks and preserved recovery branches are recorded outcomes, not failures.

## Peer build contract (2026-12-05)

This section is the implementation contract for the peer-shadow build on branch `peer-hosts-build`. It binds the workers; where it narrows D21-D30 it says so. Brief: `~/.local/state/curator/briefs/peer-build.md` (priorities: bot start/subscribe/webhook wake; light-state replication including full transcripts to the observer; forced take of an unreachable owner; uniform folder sync for non-git roots; returning-owner recovery last).

### Switch and scope

- **B1 Topology switch.** `thread_mirroring.topology` is `"authority"` (default, also for a missing or unknown value) or `"peer"`. Authority topology is the current code path and must behave exactly as before; every existing `tests/test_threads_*.sh` stays green. Peer topology runs only in `shadow` mode. `control` stays refused (exit 7) in both topologies: D30 cutover and peer control are not built, and nothing here changes legacy `rw handoff`, `handback` or `reclaim`.
- **B2 Peer shadow scope.** In peer shadow, threads and roots in the peer store are fully peer managed: `start`, `send`, `take`, `subscribe` and the hooks act on them. These are threads created by `rw threads start` or by a local provider session whose taps publish into the peer namespace. Legacy rw ownership records, panes and handoffs are never read or written.
- **B3 Namespace.** The peer store lives in `$STATE/peer/` (I36). `$STATE` is still `THREAD_MIRROR_STATE_DIR` or `~/.local/state/thread-mirror-v2`. A live validation uses a separate state directory and config (B20) so the existing authority shadow on the laptop is untouched.

### Configuration and identity

- **B4 Roster.** `thread_mirroring.peers` is an ordered list of `{"alias", "host_id", "role"}` with role `peer` or `observer`. `alias` is the SSH destination and display name; `host_id` is a lowercase UUID. Order is routing order only. Duplicate aliases or IDs, a bad role or a bad ID make the roster invalid; an invalid roster in peer topology blocks every mutation (exit 7) while reads still run.
- **B5 Self identity.** A host is the roster entry whose `host_id` equals `$STATE/peer/host-id`. `rw threads peer-init <alias>` writes that file (0600) from the roster and refuses to change an existing different ID (I37). `RW_THREADS_HOST=<alias>` selects the entry in tests and sandboxes and must agree with an existing host-id file. A host that is in no roster entry is a client (D21): it stores nothing and relays public commands (B12).
- **B6 Membership fingerprint.** sha256 of the canonical JSON of the roster (alias, host_id, role, in order). Every peer-to-peer and peer-to-observer call carries it; a mismatch refuses the call with `membership_mismatch` and is a `peer-doctor` error (I37, R26).
- **B7 Reuse of the authority machinery.** In peer topology `Env.is_authority()` is true on a peer, `Env.host()` returns its alias, `Store` roots at `peer/`, and `ssh_argv` takes an explicit destination alias. Each peer is therefore its own local authority for what it owns: taps ingest locally (`send_local`), hooks run locally, and source/conversation capture promotes locally, all through the existing code. Peer-specific behavior is added in new modules (`peer_*.py`) with small hooks in the old ones.

### Records, claims and cursors

- **B8 Thread claim.** The thread record keeps `controller` (owner alias) and `control_epoch`, adds `owner_host_id` and `rev` (incremented by every local save). Winner order is `(control_epoch, owner_host_id)`; between equal claims the higher `rev` wins. Only the winning owner changes a thread record except for the claim fields during a take. A peer that receives a record with a lower order ignores it; a losing claim it held is appended to `peer/claim-history.jsonl`.
- **B9 Root claim.** `peer/root-claims/<root_id>.json` `{root_id, root, kind: git|plain, root_epoch, owner_host_id, owner, thread_id|null, updated_at}` replaces the worktree lock in peer topology. Winner order `(root_epoch, owner_host_id)`. A thread may write only while it is the winning thread owner and the winning root claim names this host (and the thread, or null for a thread-less root).
- **B10 Events and cursors.** Committed events gain `origin_host_id` and `origin_sequence` (the existing `sequence` becomes the origin's sequence and stays in the event). A cursor is `c1.` plus unpadded base64url of the canonical JSON `{origin_host_id: last_sequence}`; consumers treat it as opaque. Every event, snapshot, matched/armed result and webhook body includes `cursor`. The event's cursor is the serving peer's per-origin position at that event. `--after <cursor>` selects events whose `origin_sequence` exceeds the cursor's entry for their origin (absent origin means 0). A decimal `--after` is accepted only in authority topology.
- **B11 Replication.** `peer-digest` prints this peer's digest: thread `(epoch, owner, rev)` per thread, root-claim order per root, per-origin max event sequence, binding keys, subscription IDs, tombstone IDs, checkpoint IDs, light-state revisions. `peer-exchange` reads `{digest, records}` on stdin, imports the records, and returns the records the caller lacks or holds older. `peer-sync [--peer <alias>]` runs digest then exchange against each reachable peer. Import is idempotent: events dedupe by `event_id`, keyed records apply the order rules above, tombstones beat their records. Imported events wake local watches but never start hooks or claim subscriptions. A replication kick follows every local commit, claim change and subscription change; the peer loop (B19) also syncs on a safety interval.

### Commands

- **B12 Routing (I43).** On a peer, reads serve locally from the merged store and report `served_by` and `fresh`. A mutation for a thread (send, subscribe, unsubscribe, pin, take) runs on the winning owner: locally when this host owns it, else relayed over SSH to the owner; an unreachable owner gives exit 6 (subscribe, send) or the forced-take path (take). On a client, every public command relays to the cached owner, then to peers in roster order. On an observer, `start`, `send`, `take`, `subscribe`, `unsubscribe`, blocking `watch` and every transfer or hook command exit 7 with `observer is read-only`.
- **B13 `start`.** `rw threads start --root <dir> --provider claude|pi [--worker <alias>] [--caller-tag <s>] --prompt-file <f>|-`. The root resolves home-relative on the owner (default: the serving peer; `--worker` names another peer and the request relays there) and must exist and not be `never_mirror`. Under the peer lock it creates the thread (new UUID, `control_epoch` 1, owner this host), a provider session ID, the binding `<provider>--<session>`, the root record and root claim (refusing a root held by another live thread). The prompt goes to a 0600 file. It starts a detached tmux session `rwt-<first 8 of thread id>` in the root with `THREAD_MIRROR_STATE_DIR`, `TMUX_REMOTE_WORKSPACES_CONFIG`, `RW_THREADS_PLUGIN_DIR` and `RW_THREADS_THREAD_ID` in its environment, and types `claudef --session-id <sid> "$(cat <prompt-file>)"` (or `pif --session-id ...`) into its login shell. It prints `{"result":"started","thread_id","provider","session_id","owner","root","cursor"}` and exits 0. The taps' first SessionStart record resolves to the thread through the pre-written binding.
- **B14 `send`.** `rw threads send <id> --prompt-file <f>|-` on the owner loads the prompt into a tmux buffer and pastes it bracketed (`paste-buffer -p`) into the thread's recorded pane, then sends Enter; it refuses with exit 1 when the pane is gone. It prints `{"result":"sent","thread_id","cursor"}` where `cursor` is the position before the paste, so a later subscribe with `--after` cannot miss the turn.
- **B15 Subscriptions (D29).** Records and tombstones live in `peer/subscriptions/` and `peer/subscription-tombstones/` (0600) and replicate to peers only. Matching on the owner writes a claim tombstone `{subscription_id, event_id, at, owner_host_id}` instead of deleting, under the same lock as the commit, then hands the registration to the hook exactly as today. Unsubscribe and expiry write tombstones. Wire format, limits, auth fields, HMAC signing and the hook stay identical to commit 964c707; the webhook body adds `cursor`.

### Light state and observer

- **B16 File maps (D25).** `peer_light` keeps, per owned root, `peer/light/maps/<root_id>.json` `{root_id, owner_host_id, root_epoch, rev, scanned_at, tree_hash, entries: [[path, type, mode, size, mtime_ns, sha256|target]]}` built with the mirror-ignore rules (only files D9 lets travel). A stat cache rehashes only files whose size or mtime changed. Scans run on status kicks, on a debounced interval for roots with a `working` thread (`light_scan_seconds`, default 5), and on the safety pass. A changed tree hash bumps `rev` and replicates the map to peers and observers.
- **B17 Transcripts.** For each open (working, awaiting, or done within `recent_days`) owned thread, the provider transcript replicates as append deltas `{thread_id, provider, session_id, offset, size, sha256, bytes}` to peers (`peer/light/transcripts/<thread_id>.jsonl`) and observers. A shrink or rewrite resends the whole file.
- **B18 Observer feed.** `rw threads observer-feed [--cursor <c>]` on a peer writes one JSON line per record (thread records, root claims, events, file maps, transcript deltas), then blocks on the waiter FIFOs and writes each later change. It never writes subscriptions, tombstones, generation or checkpoint payloads, or root file contents. `rw threads observer-follow` on an observer keeps one feed per reachable peer, reconnecting with its last cursor; the receiver rejects records outside that allowlist. Observer `list` and `show` read `peer/` locally and label `served_by`, `observer: true` and age. Observer `show` returns the latest message from the journal or the replicated transcript.

### Heavy mirroring, checkpoints and take

- **B19 Peer loop.** `rw threads peer-loop [--once]` is the per-peer daemon: replication kicks, light scans, and heavy passes. A heavy pass reuses the mirror loop's local capture for owned threads and owned thread-less roots, then pushes each new generation to every other peer (`receive-generation`, authorized against the receiver's local winning claims instead of the authority record) and records the holders. `scripts/threads-launch.sh` starts it on peers in peer topology; `rw threads peer-up` starts it detached for a sandbox.
- **B20 Checkpoints (D23).** After a source generation (and, for a thread, a conversation generation) are promoted under the same claims, the owner writes `peer/checkpoints/<key>/<checkpoint_id>.json` `{checkpoint_id, key, thread_id|null, root_id, source_generation_id, conversation_generation_id|null, tree_hash, source_fingerprint, transcript_fingerprint, thread_claim, root_claim, created_at, holders}`. `key` is the thread ID, or `root-<root_id>` for a thread-less root. A peer adds itself to `holders` only after both payloads validate locally. Checkpoint records replicate through B11.
- **B21 Uniform roots (D24).** `rw threads roots add <dir>` admits a plain or git folder without a thread (owner: this host, root epoch 1); `rw threads roots [--json]` lists root records with owner, latest checkpoint, holders and map age. Thread-less roots mirror under B19 like thread roots. `never_mirror` roots are refused.
- **B22 Take.** `rw threads take <id>|--root <dir> --to <alias> [--when now] [--force]`. Clean take (owner reachable): the owner checks the thread is not `working` unless `--when now`, stops the provider, captures and fans out a checkpoint, bumps both claims to the destination and replicates; the destination materializes source and conversation and resumes the provider through its adapter in a `rwt-` tmux session. Forced take (owner unreachable): the serving peer syncs with every reachable peer, selects the newest checkpoint that the destination holds (or fetches it), and prints the report `{owner, owner_reachable: false, last_status, last_status_at, last_status_age_seconds, checkpoint_id, checkpoint_at, file_map_newer: bool, file_map_at, transcript_newer: bool}`. Without `--force` it exits 2 after the report. With `--force` it refuses a `working` last status unless `--when now`, then writes claims `(max seen epoch + 1, destination)` and materializes. No checkpoint means exit 1. Materialization never overwrites differing content at the destination root: existing content that matches no known checkpoint tree hash is first preserved by B23.
- **B23 Recovery (D26).** When a peer learns its claim lost (on sync, or at the I41 gates), it blocks turns, stops the stale provider, and compares its live root tree hash, source fingerprint and transcript fingerprint with the checkpoint the winner took. Any difference preserves an immutable recovery generation (a source generation under `peer/recovery/<recovery_id>/`, plus the transcript copy, plus for git roots the ref `refs/rw-recovery/<thread_id>/<recovery_id>` in the root's repository; for plain roots a sibling directory `<root>.rw-recovery-<recovery_id>`). The record names both claims, the base checkpoint and the differing fingerprints. `show` and `roots` surface recovery records. Nothing deletes them.

### Proof and sandboxes

- **B24 Simulated peers.** `tests/threads_peer_lib.sh` builds N fake hosts in one sandbox, each with its own HOME, state directory and alias, and a fake ssh that dispatches by alias and can mark single hosts or host pairs unreachable (partition). No real ssh, no tmux server (a fake tmux records calls), no network except the local webhook receiver.
- **B25 Tests.** New `tests/test_threads_peer_*.sh` prove: roster and identity rules; client and observer refusals; three-peer anti-entropy convergence; equal-epoch host-ID tie-break; cross-thread root-lock conflict; cursor reconnect across peers; subscription replication, owner-only claim, tombstones, and duplicate delivery during a partition (both isolated owners POST once each, stable IDs); start/send/subscribe to a real authenticated webhook (bearer and hmac); observer receipt of full transcripts and journals with no file contents or subscription data; plain-root mirroring without a thread; checkpoint completeness and non-takeable lagging peer; clean and forced take with the report; `working` guard; returning-owner recovery for tree-only, git-state-only and transcript-only differences, git recovery ref and plain sibling recovery, and no deletion.
- **B26 Live sandbox.** `rw threads peer-sandbox init --state <dir> --peers <alias>=<host_id>:<role>,...` writes `<dir>/config.json` (peer topology, shadow, the roster, `on_status` pointing at this checkout's hook) and `<dir>/rw`, a wrapper that exports `THREAD_MIRROR_STATE_DIR`, `TMUX_REMOTE_WORKSPACES_CONFIG`, `RW_THREADS_PLUGIN_DIR` and `RW_THREADS_REMOTE_RW` and execs this checkout's `scripts/rw`. Live validation runs every command through that wrapper, so the default `thread-mirror-v2` namespace and its running loops are never touched.

### Not built in this branch

D30 importer and cutover marker (I44), peer `control` mode, folding legacy `rw handoff`/`handback`/`reclaim` into the claim path, prompt queueing for an unreachable owner (send exits 6 instead), and observer push initiated by the owner.

### W1 build notes

Choices the peer foundation (B1-B12, B15, B24) made where the contract left room or where it was narrowed. Later units build on these.

- **Peer calls.** A peer-to-peer call is `<remote rw> threads --peer-call <membership fingerprint> <command> ...`. The callee verifies the fingerprint (`membership_mismatch`, exit 7) and runs the command locally without relaying again; at a host that is not the thread's owner a relayed mutation answers `{"result":"refused","reason":"not_owner","owner":<alias>}` (exit 1) and the relaying peer syncs and retries once. `peer-hello` (no fingerprint) is what `peer-doctor` probes with. `peer-exchange` refuses a call without the fingerprint.
- **Where code lives.** `peer_config.py` (roster, identity, fingerprint), `peer_store.py` (claims, origins, cursors, kicks, record kinds, digest/export/import), `peer_watch.py` (cursor watch), `peer_sync.py` (`sync_all`, `run_peer`, `relay_mutation`, `route_thread_mutation`, client relay), `peer_cli.py` (pre-dispatch, role refusals, peer-only commands; `register(name, fn, mutating)` adds a command). Later units add replicated record kinds with `peer_store.register_kind`; the digest already has `checkpoints` and `light` slots.
- **Event identity.** `sequence` and `origin_sequence` are equal; a thread record gains `status_event_origin` so `find_event(seq, origin)` is unambiguous. Imports dedupe by `event_id` through the same `seen/` markers as local commits, and a skipped duplicate still advances the origin position. The journal's per-origin first retained sequence is kept in `journal-meta.json` as `first_by_origin` so an expired cursor (exit 10, `cursor_expired`) is detectable per origin.
- **Cursors.** The cursor of a streamed event is the watch's running per-origin position after that event (the starting cursor, or the journal head for a watch without `--after`, merged with every event read). A `matched` answer from current state and an `armed` baseline use the journal head. Decimal `--after` is exit 64 in the peer topology.
- **Subscription records and tombstones.** Peer records carry `after: null`, `after_cursor` and `owner_host_id`. Every ending writes `peer/subscription-tombstones/<subscription_id>--claimed--<event_id>.json`, `--unsubscribed.json` or `--expired.json` (no target, no secret; pruned a day after the registration's own expiry) and then removes the record file. A claim tombstone id is `(subscription_id, event_id)`, so two isolated owners committing one event write one stable id. `subscribe --all` has no owner: every peer that commits a matching event may claim it. `unsubscribe` is relayed to the registration's owner; if that owner is unreachable the tombstone is written locally and replicates on contact. The hook payload (and each webhook body) carries `cursor` only in the peer topology; the webhook log and body files live under `peer/hooks/`.
- **Reads.** `served_by` is the host alias; `fresh` is true when the thread's owner is this host or this peer synced with the owner within `peer_fresh_seconds` (default 120, `peer/sync-state.json`); a list is fresh when every other peer qualifies. An observer reads its own `peer/` store and is never fresh (its feed is B18). All `watch` forms are refused on an observer.
- **Client routing.** The client cache holds the peer that last answered for a thread (`$STATE/peer-route-cache.json`), not the owner; peers resolve and relay to the owner themselves.
- **Replication kicks.** Local commits, thread saves, claim writes and subscription changes drop `peer/kicks/<ns>-<reason>.kick` (collapsing into `overflow-all.kick` at 256) and wake FIFOs in `peer/kick-waiters/`. Imports do not kick. `peer_store.pending_kicks` and `clear_kicks` are the loop's read side.
- **Known limit.** Import skips an origin event whose sequence is not above the held position, so an origin that loses its state and reuses its host ID would have its restarted sequences ignored until it passes the old position (the same property as any per-origin counter; `peer-init` refuses a changed ID but cannot detect a wiped store).

### W2 build notes

Choices the start/send/sandbox unit (B13, B14, B26; priority 1 of the brief) made where the contract left room. Code: `libexec/threads/peer_start.py`; test: `tests/test_threads_peer_start.sh`.

- **Refusals are data.** `start` and `send` refusals print `{"result":"refused","reason":...}` on stdout (plus a human line on stderr) and exit 1: `never_mirror` (with `entry`), `root_missing`, `root_outside_home`, `root_held` (with `thread_id` or `owner`), `tmux_failed`, `no_pane`, `pane_gone`, `not_owner`. Usage errors (bad flag, unknown provider, empty prompt, a `--worker` that is an observer or not in the roster) exit 64. A worker that cannot be reached exits 6.
- **Root resolution.** `--root` is home-relative on the owner (`~/` and an absolute path inside the home also work). The thread's root is `root_of(home, dir)`, the same derivation the taps use: the enclosing git worktree, else the directory. The provider starts in the directory given (`new-session -c`), so a subdirectory of a worktree starts there while the thread's root is the worktree and the first bind never moves it. The home directory itself and paths outside it are refused. `never_mirror` is checked with `mirror_rules.eligibility` for the root and the directory given.
- **"Live holder".** A root claim naming another thread refuses `start` unless that thread is `done` and the pane recorded in its `local` object no longer exists (a thread this host did not launch has no pane and is always live). A claim owned by another host always refuses. A dead holder's claim is released (`worktree_lock` null on it) and the new thread adopts the claim at the same root epoch.
- **Order inside `start`** (all under the peer lock): resolve and refuse, write the prompt file (`peer/prompts/<thread_id>.txt`, 0600), `tmux new-session -d -s rwt-<8> -c <dir> -P -F '#{pane_id}' -e ...`, then create the thread, binding and root claim, save the thread with `local = {tmux_session, pane, prompt_file, started_at}`, and only then type the launch line (`send-keys -l`, then `Enter`). A failure after the session exists kills the session and takes the thread, binding, claim and prompt file back. Environment passed with `-e`: `THREAD_MIRROR_STATE_DIR`, `TMUX_REMOTE_WORKSPACES_CONFIG`, `RW_THREADS_PLUGIN_DIR` (the process's own, else this checkout), `RW_THREADS_THREAD_ID`, plus `RW_THREADS_HOST` when set. The `started` output adds `tmux_session`. The launch line is `claudef --session-id <sid> "$(cat <prompt-file>)"` (`pif` for pi); the prompt is limited to 128 KiB because it rides one command line.
- **`send`.** The text is read before routing and relayed on stdin (`--prompt-file -`); a client reads its prompt file itself. On the owner: pane liveness (`tmux display-message -p -t <pane>`), then `load-buffer -b rwt-send-<pid>-<id8> -` from stdin, `paste-buffer -p -d -b <buf> -t <pane>`, a short settle (`RW_THREADS_SEND_SETTLE`, default 0.25 s, so the provider takes the paste before Enter), `send-keys -t <pane> Enter`. A named buffer (not the contract's anonymous one) keeps concurrent sends from swapping buffers; one paste at a time per thread under `peer/.send-<id>.lock`. The `cursor` is the head position read before the paste; it works as `--after` on any peer. A send to a thread this host did not start (no recorded pane) refuses `no_pane`; prompt queueing stays unbuilt.
- **tmux binary.** `$RW_TMUX_BIN`, else `tmux` on PATH, else `/opt/homebrew/bin`, `/usr/local/bin`, `/usr/bin`. The sandbox wrapper exports `RW_TMUX_BIN` (resolved when `init` ran) and a PATH with the Homebrew directories, because a non-interactive ssh session does not have them.
- **`peer-sandbox init`** runs before the mode gate, so it works under the tracked `mode: off` config. It writes `<dir>/config.json` (`mode` first, so the taps' regex finds it; topology peer; `on_status` the absolute `hooks/on-status-webhook` of this checkout; `on_status_timeout_seconds` 10; `never_mirror` copied from the tracked config), `<dir>/mode` (`shadow`, which the taps read first) and the 0700 wrapper `<dir>/rw`, then runs `peer-init` for `--self` through the wrapper (without `RW_THREADS_HOST`). It refuses the default `thread-mirror-v2` directory, bad aliases or IDs, duplicates, and a `--self` outside the roster (exit 64) before writing anything. `--peers` entries without `:<role>` are peers. The wrapper path is the same string on every host, so a sandbox spanning two hosts needs a state directory whose absolute path is valid on both (`RW_THREADS_REMOTE_RW` is that path). A host that is not in the roster (a bot, say) needs no sandbox at all: it is a client and reaches a peer with `ssh <peer> <wrapper> threads ...`.
- **Taps.** Both taps (`agent-state`, `agent-state.ts`) already honor `RW_THREADS_PLUGIN_DIR`, `THREAD_MIRROR_STATE_DIR` (and its `mode` file) and `TMUX_REMOTE_WORKSPACES_CONFIG`, then run `$RW_THREADS_PLUGIN_DIR/libexec/threads/rwthreads.py process-spool` with the inherited environment; no tap change was needed. The test drives the real `agent-state` with the `-e` environment recorded from `start` and shows the record landing in the sandbox store on the pre-written binding. The thread's `local` object is never replicated (`import_thread` and the export drop it), so a peer other than the owner never holds a pane.
- **Changed W1 test.** `test_threads_peer_core.sh` expected `start` to exit 7 as a stub; it now expects the empty-prompt usage error (64). `take` is still the unbuilt stub.
- **Known gaps.** A `claudef`/`pif` that fails to start (not on PATH of the login shell) leaves the thread `status: null` in a live tmux session; nothing watches for it. The provider's `--session-id` is trusted to equal the `session_id` its hook reports.
### W3 build notes

Light-state replication (B16-B18) is `libexec/threads/peer_light.py`; proof is `tests/test_threads_peer_light.sh`. Choices made where the contract left room, and deviations:

- **Seams for the peer loop (B19).** `peer_light.run_pass(env, reasons, roots=None)` returns a summary (`roots`, `transcripts`, `changed`, `ms`); `peer_light.light_due(env)` returns the seconds until the next debounced scan, 0 when due, or `None` when no owned thread is `working`. A reason of `safety` or `full` scans every owned root; any other reason scans only hot roots (a working thread, thread activity since the last scan, or no map yet); `roots` restricts the scan. Transcripts of open owned threads are re-checked on every pass (one stat each). A pass that changed anything drops a `light` replication kick and wakes the observer feeds. CLI: `rw threads light-pass [--root <dir>]... [--full] [--due] [--json]` (a mutation: refused on observers and clients).
- **Maps.** Entries are `[path, "f"|"l", mode, size, mtime_ns, sha256|symlink target]` for tracked, untracked and included-ignored files of a git root and every non-excluded file of a plain root (`mirror_rules.scan`). The stat cache `light/cache/<root_id>.json` keys on (size, mtime_ns, inode) and rehashes a file whose mtime is under two seconds old again (git's racy-timestamp rule). `tree_hash` rolls sorted (name, type, mode, hash) children up through directory hashes; mtime and size are left out, so a bare `touch` changes no hash and bumps no `rev`, while a mode change does. The map file is rewritten only when the tree hash, owner or root epoch changes, so `scanned_at` dates the revision, not the last scan. Roots under `never_mirror` and roots missing on disk are skipped. A map holds at most 200000 entries (`truncated: true` beyond). Submodule checkouts are not mapped (the superproject unit only); a heavy generation still carries them.
- **Transcript deltas (B17), superset of the contract.** A delta is `{thread_id, owner_host_id, provider, gen, session_id, offset, end, size, sha256, dsha256, bytes, reset, observed_at}`: `bytes` cover [offset, end), `size`/`sha256` describe the whole file, `dsha256` the delta. `gen` counts rewrites (it rises when the file shrank or changed below its old size, or another owner took over). The owner reads its provider file in place (no second copy, `source: provider`); receivers store `light/transcripts/<tid>.jsonl` plus an index `{owner_host_id, size, sha256, gen, anchors, source: replica, received_at}`. A receiver appends only at its own size, recomputes the whole replica hash on every apply and drops the replica when the final chunk does not match (the next exchange resends from zero). A sender resends from zero (`reset`) when it owns the thread and the receiver's bytes are not a prefix, or when its own copy has a higher `gen` than the receiver's, so a replica holder can repair a stale peer while the owner is cut off but can never override a fresher lineage. Per exchange direction at most 8 MiB of transcript bytes travel, in 4 MiB chunks (`more` makes `peer-sync` continue); the feed uses 1 MiB chunks.
- **Digest.** The `light` slot is `{maps: {root_id: [root_epoch, owner_host_id, rev]}, transcripts: {thread_id: [owner_host_id, size, sha256, gen]}}`; exported records are `{"k": "map", map}` and `{"k": "transcript", delta}`. A map replaces the held one only when `(root_epoch, owner_host_id, rev)` is higher and the local root claim does not outrank or contradict it.
- **Feed (B18).** `observer-feed [--cursor <c>] [--have-stdin] [--once]` is served by peers only (observers and clients are refused). The observer's description of what it holds (maps, transcript `[owner, size, sha256, gen]`) travels as the first stdin line (`--have-stdin`) because a long argv would hit the 128 KiB single-argument limit; with `--have-stdin` the feed ends when stdin reaches EOF, so a dead ssh connection never leaves a feed behind. The feed writes `hello`, then claims, threads, events (each with the running per-origin `cursor`), maps and transcript deltas, then `caught_up`, and blocks in `select()` on FIFOs in `waiters/`, `control-waiters/`, `kick-waiters/` and the new `light-waiters/` (journal commits and imports, thread saves, claim kicks, light changes; `peer_store.import_records` wakes `light-waiters` after any import). It serves everything its peer holds, so any reconciled peer repairs gaps. Thread records go through an allowlist (`THREAD_SPEC`: `local` and any field a later unit adds are dropped; extend it when observers should see a new thread field).
- **Strict receiver.** `peer_light.receive_record` rejects (and counts, with a reason) any record with a field outside the allowlist, naming `forbidden_field:` for subscription, secret, token, URL, payload, object, content, patch, bundle, tombstone and checkpoint style names, and rejects map entries whose hash slot is not 64 hex (no file contents). It imports through the same functions as peer-sync (`import_thread`, `import_claim`, events, maps, deltas) and has no path to hooks, start, take or subscriptions. `observer-ingest` (internal, observer only) runs it over stdin lines for tests.
- **observer-follow.** One worker thread per roster peer in roster order, each blocking in `readline()` on its own `ssh` feed. A feed reconnects with the observer's own head cursor (`origins.json`, valid on any peer) and its current light state; backoff is 15 s, 30 s, then 60 s, reset when a connection lasted a minute. A feed accepts nothing before a `hello` whose host ID and membership match the roster. Status lives in `peer/observer-feeds.json` (`observer-follow --status [--json]`); stderr of each ssh in `peer/observer-feed-<alias>.err`. `--once` catches each reachable peer up and exits (0 if any peer was served, 6 otherwise). Test seams: `RW_THREADS_FEED_BACKOFF` (comma list of seconds), `RW_THREADS_FEED_STABLE`, and `RW_THREADS_LIGHT_TRACE=<file>` (one JSON line per scan, delta sent, delta applied).
- **Reads.** `show` on a thread owned elsewhere (any peer, and the observer) uses the replicated transcript when the thread is `working`, or when its newest assistant record is newer than the journal event; the result adds `message_at`, `age_seconds` (age of the message: the transcript record or the journal event), and for a transcript `transcript_replicated_at` and `transcript_bytes`. `fresh` keeps its W1 meaning (a replicated transcript never makes a read fresher than the sync freshness).
- **Not done here.** Kicks do not carry a root, so the peer loop decides when to pass `roots=`; owner changes keep the old owner's map until the new owner's first pass (it outranks by root epoch); replicas and maps of closed threads and released roots are never pruned; no `peer-doctor` check of feed health yet; maps are not chunked (a 200000-entry map is one record).
- **Regression state at commit.** Run before the stop order: `test_threads_peer_light.sh` 106/0 (three runs), `test_threads_peer_core.sh` 289/0, and archive, client_launch, client, conversation_generations, core, generation_atomicity, generation_core, generation_size, mirror_faults, mirror_retention, mirror_rules, mode, never_mirror all passing. `test_threads_p2_e2e.sh` had one hook-timing failure ("watch: no on-status hook ran since it parked") while the machine was loaded by the run; it was not rerun. mirror_loop, source_generation, status, submodules, subscriptions, unit, watch, archive-adjacent remaining files and e2e_claude were not run to completion after the last change (peer_store.import_records gained one waiter notify; rwthreads gained peer-only branches in compose_show/cmd_show).
### W4 build notes

Heavy mirroring, checkpoints, roots and take (B19-B22). Code: `libexec/threads/peer_heavy.py` (loop, capture, fan-out, checkpoints, `roots`) and `peer_take.py` (take, materialization, report). Choices and narrowings:

- **Receiving a generation.** `mirror_store.authorize_locked` hands every peer-topology check to `peer_heavy.authorize`: a peer accepts a generation for a thread or root when the sender is the owner in the receiver's local winning claims (thread-less roots use the root claim), so a stale owner's payload is refused. Thread-less roots store their generations under a pseudo thread ID `uuid5(ROOTLESS_NS, "rw-root:<root_id>")`. Pulled historic payloads move no `current` pointer backwards (`promote_historic`).
- **Checkpoint record.** Extra fields beyond B20: `root` (home-relative path) and `root_kind`. `holders` are host IDs (not aliases). The record replicates as kind `checkpoints`; its digest is `{checkpoint_id: holders}`, apply merges by union, so holders are grow-only and a peer that validates later is learned by every other peer. A holder is added by the peer itself (`checkpoint-hold` is the peer call a pusher makes after `receive-generation`, and the loop's pull path calls the same code), only after both payloads re-verify locally. A peer that was down is therefore not takeable until its next pass.
- **`tree_hash`.** sha256 of the sorted `[path, type, mode, content sha256 or link target]` rows of the mirror-rule scan of the live tree (`peer_heavy.live_tree_hash`); it is the value the destination compares against and W3's map should adopt it so `file_map_newer` compares like with like. Until W3's map exists `file_map_newer`, `file_map_at` and `transcript_newer` are `null` (with a note on stderr); a map record at `peer/light/maps/<root_id>.json` with `scanned_at`/`tree_hash` and a transcript copy at `peer/light/transcripts/<thread_id>.jsonl` is what the report reads, and the test simulates them directly.
- **Peer loop.** One flock per state directory (`peer-loop/pid`, `status.json`, `log`). It reacts to the replication kick FIFOs and to `mirror-kick`, runs a safety pass every `safety_pass_seconds`, retries a failed push with 15/30/60 s backoff, and holds a heavy lock so a pass never overlaps a take. `peer_light.run_pass(env, reasons)` and `peer_light.light_due(env)` are called when W3 provides them (guarded). The launcher starts `peer-loop` on a peer, nothing on a client, and leaves `start_observer_follow` (a no-op) for W3's observer follower. Fan-out ships incremental root payloads against a per-peer `push-state.json` and retries full on `missing_base`. There is no peer-side retention or pruning of generations yet.
- **Roots.** `roots add` refuses `never_mirror` (exit 7), a path outside `$HOME` or `$HOME` itself, a root owned elsewhere, and a root nested in or around a registered root (exit 1). `roots` lists `{root, root_id, kind, thread_id, owner, root_epoch, latest_checkpoint, holders, takeable, map_age_seconds, recovery}`. Empty directories are not preserved by the source channel (existing behavior).
- **Take.** `take-release` is the peer call a clean take sends to the old owner (stop provider, capture, fan out, bump claims to the destination); the destination then materializes and resumes. `take` is relayed to `--to` when that is not this host (a `--root` path travels as `~/<relative>`). Exit codes: 0 taken, 2 pending (`working` guard, or the report of a forced take without `--force`), 1 refusal (no complete checkpoint, destination content differs), 44 unknown thread, 7 never_mirror. A clean take whose owner is unreachable is a forced take. Claims are `(max seen epoch + 1, destination)` for both the thread and its root. The provider pane, `rwt-<8>` session and environment follow W2's start; the tmux binary is `$RW_THREADS_TMUX_BIN`. The helper (`peer_take.run_tmux`) should be unified with W2's when the branches merge.
- **Materialization.** Reconstruct into a staging directory next to the root, verify the fingerprint, then swap. A destination directory is replaced only when its content equals a tree this host knows (any held generation of that root, or the checkpoint's); mirror-ignored paths of the destination are kept. Anything else calls the seam `peer_take.preserve_before_materialize(env, root_rel, reason)`, which raises and so exits 1 naming the recovery unit.
- **Seam for B23.** Recovery is not built. The unit that builds it replaces the body of `preserve_before_materialize` (preserve the differing content, then return so the take proceeds) and adds the loser-side hook where `peer_store` logs a lost claim (`log_lost`). `roots` already reads `peer/recovery/*.json` records for its `recovery` column.
- **Not done.** Observer follow (W3); recovery (B23); lagging-peer repair beyond the next loop pass; retention.
- **Tests and known issues.** `tests/test_threads_peer_roots.sh` and `tests/test_threads_peer_take.sh` are smoke versions (about a minute together): the plain-root round trip, then clean and forced take with the report. The git-root round trip, lagging-peer holders, working guard, equal-epoch competing takes, `take --root` and the unknown-content refusal were each run green in an earlier longer version during the build but are no longer in the suite. The existing `tests/test_threads_*.sh` set was not re-run after the W4 edits to `mirror_store.py`, `mirror_transport.py`, `mirror_conv.py` and `rwthreads.py` (the authority path is guarded by an early return on `topology == "peer"`); run it before merging. The directory-mismatch seen after a forced take during the build was a test artifact (the source's mirror-ignored `node_modules` is correctly not materialized), not a code defect.

### W5 build notes

- **Built.** B23 in `peer_take.py` (winner seam, loser `recover_lost`), a marker hook in `peer_store.log_lost`, `peer_heavy.recovery_records`, `show` listing. Test: `tests/test_threads_peer_recover.sh` (22 checks, about 40 s). `test_threads_peer_take.sh` re-run green.
- **Records.** `peer/recovery/<recovery_id>.json` `{recovery_id, side: winner|loser, reason, created_at, thread_id, root_id, root, root_kind, claims, base_checkpoint, fingerprints: {live, base, differing}, preserved, transcript_copy}`. `preserved` is `{mode: "git-ref", ref, commit[, bundle]}` or `{mode: "sibling", path}`. `roots` and `show` (`recovery` list, peer topology) read these files. Nothing deletes a record, ref, sibling, bundle or transcript copy.
- **Deviation: no recovery source generation (D26 asked for one).** A ref or a sibling copy is the whole preservation, as briefed. For git the commit is of the working tree made from a temporary index (`git add -A`, so tracked, staged-as-worktree and untracked files; git-ignored files, the real index, stashes and submodule contents are not captured). The loser also keeps a transcript copy at `peer/recovery/<id>/session.jsonl`. Plain-root copies include mirror-ignored paths.
- **Winner.** `preserve_before_materialize` finds the root claim by path, preserves, writes the record and returns. A take swaps in the checkpoint's `.git`, which would destroy the ref, so a git winner also writes `peer/recovery/<id>.bundle` and `commit_tree` re-fetches the ref from it after the swap. A non-directory destination is copied, then unlinked by `commit_tree`. `base_checkpoint` is the newest checkpoint held for the key (the checkpoint being taken is not passed to the seam).
- **When it runs.** The destination check now runs only for a take that will materialize: clean take after `take-release` answered (not before: an unreachable owner falls back to the forced path, which may only print its report), forced take after the report with `--force` and the working guard, and a forced re-materialize. Once per take (`check_destination_once`). A report-only forced take preserves nothing (one smoke check). Consequence: in a clean take the claims have already moved when preservation runs; a failure leaves the owner released and the take can be repeated with `--force`.
- **Loser.** `log_lost` (under the store lock) only drops a marker `peer/recovery/pending/<kind>-<id>-<epoch>.json` when the lost claim's owner is this host. `peer_take.recover_lost` handles markers at the start of every heavy pass and after `peer-sync`: stop the provider recorded in `local` (`stop_provider`), compare live tree hash, source fingerprint and transcript hash with the base checkpoint (the newest made under the lost claim that the winner holds, else the newest under it; none means everything present counts as differing), preserve any difference, write the record, remove the marker. A thread marker covers its root marker; an identical live fingerprint triple already recorded for the root is not recorded twice. A failure leaves the marker for the next pass.
- **Gaps.** The loser is handled at the next loop pass or `peer-sync`, not inside the lock where the claim is learned, so a provider can run until then (the I41 owner gate already refuses its status commits). The I41 gates do not call recovery themselves. A clean take's old owner bumps claims itself and never "learns" it lost, so tree changes after its release checkpoint are not detected. The source fingerprint compare is the live tree fingerprint, not a separate Git-state hash. Test covers git-root loser and plain-root winner; plain-root loser and transcript-only differences use the same code path and are not separately tested. Not cleaned: `peer/recovery/pending` markers of a thread that was deleted are dropped on the next pass.
