# Remote thread mirroring P2 execution plan

Status: ready for implementation. This plan implements only P2, "Mirror prototype in shadow mode", from `docs/tasks/remote-thread-mirroring.md`. It implements D9-D14 and D18, preserves the later seams required by D15-D17 and D19, and includes the 2026-11-25 amendment and operator steps S1/S2. P0/P1 remain the implementation contract.

The implementation driver is Opus. Each work unit below is sized for one Sonnet worker. The driver owns integration, resolves shared-file conflicts, and does not start P3 control work.

## Outcome and phase boundary

P2 continuously builds complete source and conversation generations for active, recent, and pinned threads without changing who controls a thread. It also adds the read-only shared-control-plane pieces needed now: `rw threads list`, the laptop client heartbeat/feed, and inspection-only remote-thread rows in the laptop picker.

The phone-driven Grok Bot path must stay cheap:

- `rw threads list`, `show`, and `watch` run against the always-on authority over the existing tailnet SSH boundary.
- `rw threads watch <id> --until awaiting,done` remains the blocking FIFO/journal path. Source reconciliation, feed updates, and generation commits must not wake it or invoke `on-status`.
- Bots never need a timed loop. P2 does not add `send`, `take`, or `start`; those remain P3/P4 work.
- With the laptop asleep, authority-controlled threads remain listable, showable, and watchable. Laptop-controlled threads remain listable and show the last committed text with `fresh: false`.

### Shadow isolation

All P2 state lives under `${THREAD_MIRROR_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/thread-mirror-v2}`. In `off`, no P2 process starts and no v2 path is created. In `shadow`:

- current `rw handoff`, `handback`, `request handback`, `/remote-handoff`, ownership records, endpoints, and pane behavior remain unchanged;
- source materialization targets only private validation directories or explicit sandbox/test destinations, never a live user worktree;
- conversation snapshots do not write provider stores; only an explicit sandbox/test materialization invokes an adapter install;
- the picker may read `feed.json` and run `rw threads show`, but may not attach, take control, inject a prompt, resume a provider, or create a pane; and
- `control` continues to exit 7 until P3. P2 startup code runs only in `shadow`.

## Implementation shape

These are implementation choices for P2, not changes to the accepted product decisions.

### State layout and generation records

Keep the authority's small records under `authority/` and mirror payloads outside it so laptop and authority use the same local layout:

```text
thread-mirror-v2/
  feed.json
  client/                         # pid/lock/cursor for the laptop control client
  mirror-loop/                    # pid/lock and scheduler state
  mirrors/
    roots/<root_id>/
      object-store/               # portable Git objects, never a raw linked-worktree .git
      generations/<generation_id>/
      current.json                # atomic pointer to a complete generation
      rejected/                   # old-epoch or failed payloads retained for diagnosis
    conversations/<thread_id>/
      generations/<generation_id>/
      current.json
      rejected/
    staging/                      # inert incoming data; never resumable
  conversation-archive/           # authority-host payloads; separate from the hot set
    payloads/<provider>/<session_id>/<fingerprint>/
  authority/
    archive-seeds/<host>.json     # survives manual removal of the initial archive
    hosts/laptop.json
    mirror-index/                 # availability and retention metadata
    ...                           # existing P0/P1 store
```

A source generation records: schema/version, generation ID, root/root ID, root kind, source host, thread ID, control epoch, worktree lock ID, created time, content fingerprint, manifest fingerprint, byte count, base generation when incremental, submodule units, excluded entries present on the source, LFS-pointer state, payload hashes, and complete hosts.

A conversation generation records: schema/version, generation ID, thread ID, provider binding, source host, control epoch, created time, content fingerprint, payload hash, and complete hosts.

Extend the existing `latest_source_generation` and `latest_conversation_generation` thread fields with generation metadata and `complete_hosts`; do not replace the P0/P1 thread schema. P3 must be able to ask whether the requested destination has a complete generation. Promotion updates these fields only after payload validation and while the authority lock confirms the source host is still controller, the epoch is current, and the thread still holds the root lock. A stale payload is retained under `rejected/` and never becomes current.

Every generation directory is immutable after promotion. Receive into a unique sibling staging directory, validate all declared hashes and reconstruct in a disposable validation root, rename staging to the final generation name on the same filesystem, then atomically replace `current.json`. A crash at any earlier point leaves the previous pointer unchanged.

### Runtime split

Do not turn the legacy `libexec/sync/handoff` path into the P2 promotion path. It stages ingress but then mutates a live destination, and its rsync phase is not atomic. Keep its current behavior and submodule refusal unchanged.

Use these seams:

- `libexec/threads/rwthreads.py`: mode/config, authority metadata, epoch-checked generation registration, list/control feed, client, scheduling entry points, archive index, retention, and CLI.
- New `libexec/threads/mirror_rules.py`: manifest parser, Git's own gitignore matching, safe candidate walking, rule diagnostics, size accounting, and fingerprints. Python 3.9 stdlib only, with Git invoked for gitignore semantics.
- New `libexec/threads/mirror_source.py`: portable source capture, transfer validation, immutable promotion, validation materialization, nested submodule units, and resume notices. Python 3.9 stdlib plus existing system `git`, `tar`, `rsync`, and `ssh`.
- Existing provider adapters: add transcript enumeration and atomic install behavior while preserving the five existing commands.

Workers may choose different module names, but source generation code must remain independent of legacy live handoff and independently testable with local and fake-SSH transports.

### Source representation

For a Git root, store portable state rather than copying `.git`:

- full history on the first generation, then only objects missing from the destination object store;
- HEAD/branch/detached state and required refs;
- separate binary staged and unstaged patches;
- NUL-delimited untracked list and archive with content hashes;
- included ignored/environment files as a content-addressed tree;
- mode and symlink metadata; and
- one nested unit per initialized submodule, recursively.

The destination validates by reconstructing the exact state in a disposable root and comparing a semantic fingerprint that includes file contents, modes, symlinks, Git/index state, included ignored content, submodule state, and the manifest fingerprint. The legacy name-only untracked fingerprint and mtime manifest are insufficient for P2.

For a plain root, the full tree is the ignored channel. Apply the merged mirror rules while walking, store a content-addressed tree, validate into a disposable root, and use hard links or equivalent local deduplication so later transfers carry deltas while each promoted generation remains reconstructable.

Never copy LFS object storage and never run `git lfs pull`, `git submodule update`, provisioning, or rebuild commands. Tracked LFS pointer files travel as tracked files. Materialization reports unsmudged LFS pointers and absent excluded entries.

### Rule evaluation

`mirror-ignore` uses the accepted D9 format and file order. Resolve matching sections with the existing shell helpers `rw_git_remote_identity` and `rw_root_rel`; do not reimplement remote normalization.

Use Git's ignore engine rather than Python `fnmatch` or translated rsync rules. Build the merged pattern file in order and evaluate it through a private scratch repository whose only ignore source is that file. The walker may prune an excluded directory because standard gitignore semantics cannot re-include a child while its parent remains excluded. For Git roots, run this only over Git-ignored candidates; tracked and non-ignored untracked paths use the Git channel and cannot be excluded. For plain roots, run it over the whole tree.

`rw threads mirror-rules <root>` prints JSON containing the selected section keys, merged ordered rules, manifest fingerprint, root kind/identity, and matched entries. It is internal/read-only and relays nowhere.

### Scheduling and client protocol

Use two guarded long-lived processes in shadow mode:

- `rwthreads.py client`: one per laptop tmux server. It owns the single outbound control stream, flushes the publisher spool on every connect, sends heartbeats, and atomically maintains `feed.json`. It does not mirror files and does not process P3 take/send records.
- `rwthreads.py mirror-loop`: one per host state namespace. It snapshots eligible locally controlled conversations at least every 10 seconds and roots at least every 30 seconds. It uses Watchman, already installed on both Macs, to coalesce an idle file-change burst into an earlier source pass. The 30-second reconcile remains mandatory and recovers missed watcher events.

Both use pid/lock records and exit when their owning tmux server PID is gone. A config reload must not duplicate them. The plugin starts neither in `off` nor `control` during P2.

Add a separate authority control revision, incremented for thread-record changes including binds, pins, statuses, and generation pointers. `watch --control --host laptop` atomically sends a full list snapshot and revision, then sends a replacement snapshot after each later revision. It is a private duplex protocol: only this mode reads heartbeat frames from stdin. Ordinary public `watch` must continue to ignore stdin, block in `select` on journal FIFOs, and preserve P1's sshd-EOF fix.

The client stores the last revision beside `feed.json`, sends `{client_pid, tmux_server_pid}` heartbeat data no more often than `client_heartbeat_seconds`, uses I16 SSH keepalives, and reconnects with capped backoff. On reconnect it flushes the spool before accepting the initial snapshot. The authority writes `hosts/laptop.json` privately and atomically.

The mirror loop reads authority state locally on the authority and the local feed on the laptop. Laptop-owned generations push over the existing OpenSSH alias to the authority. Authority-owned generations are pulled by the awake laptop's mirror loop. No authority-to-laptop connection is needed for correctness.

### One-time archive and hot conversations

Extend each provider adapter with an internal transcript-enumeration command that emits exact session ID, provider path, project/root path when recoverable, and modification time. Reuse `export` to create neutral `session.jsonl` plus metadata.

The mirror loop performs one resumable seed per host into the authority's neutral archive. The laptop uploads neutral exports over the existing SSH path; the authority imports its own locally. The authority records individual payload fingerprints as they arrive and writes `authority/archive-seeds/<host>.json` only after that host's enumeration completes. A restart resumes missing entries. Once the completed marker exists, it never scans that host's historical transcripts again, even if the initial archive is manually removed. Seeding does not create thread records, locks, bindings, or status events.

For the hot set, snapshot only active (`working`), recent, or pinned thread bindings. Double-check size/mtime and content hash around export, require a complete JSONL tail, and retry later if the provider is appending. Materialization uses the adapter's existing host-specific rewrite rules. Adapter install must write a private same-directory temporary transcript, validate it, rename atomically, and only then perform Claude trust seeding. Live shadow operation never calls install.

### Eligibility, cap, notices, and retention

A root under any `thread_mirroring.never_mirror` entry, including a repository nested below it, remains status-only. `rw threads list` reports that fact. P2 adds the future `take` refusal predicate and tests it through an internal eligibility command; it does not add public `take`.

Before a root's first generation, count the logical materialized bytes of tracked, untracked, and included ignored content, excluding LFS objects and mirror-excluded paths. If it exceeds `first_generation_cap_bytes`, do not transfer it. Store an explicit thread/root error with the ten largest file or directory contributors. `rw threads mirror-now <id> --allow-size` is the internal confirmation seam, and `prefix e` shows a confirmation row that invokes it. This row only permits a shadow generation; it must not call legacy handoff or change ownership. Later generations transfer deltas and are uncapped.

Materialization emits at most one notice line. It lists excluded entries that existed on the source but are absent on the destination, plus `git lfs objects` when tracked pointer files remain unsmudged, in stable byte order. Excluded paths already present on either host are never copied, overwritten, or deleted.

Retention runs after successful reconcile and through an internal forced test command. A thread is retained while working, within `recent_days`, or pinned. A root is pinned when any associated thread is pinned. Pruning may remove only non-owner hot mirror payloads that are outside retention. It preserves:

- every pinned root and conversation;
- the only complete resumable source/conversation generation for a host;
- every base/object dependency of a retained incremental generation;
- owner live workspaces, provider stores, and the neutral archive; and
- rejected old-epoch payloads until a later explicit diagnostic-retention policy exists.

## Work units

### W1. P2 contracts, config, host identity, and fixtures

Paths: `tmux/local-plugins/tmux-remote-workspaces/config.json`, `libexec/threads/rwthreads.py`, `tests/threads_lib.sh`, new P2 test helpers, `mirror-ignore`.

Owner: one Sonnet worker. This unit lands before all others.

Tasks:

- Add defaults for `first_generation_cap_bytes`, `never_mirror`, `client_heartbeat_seconds`, and `absent_after_seconds` without changing default mode `off`.
- Amend I3: a host that is neither the authority nor a configured worker is exactly `laptop`; it neither reads nor writes `host-alias`. Workers retain the persisted alias behavior.
- Add the accepted tracked `mirror-ignore`, including the global and decompilation sections from D9.
- Define source/conversation generation schemas, authority mirror-index records, and test builders for two sandbox hosts, dropped SSH, killed transfer, fake time, and no live tmux server.
- Extend the off/control gate tests to every new command and daemon. Assert no v2 file, process, Watchman command, or SSH command in `off`; P2 still refuses `control`.

Proof owned: isolation prerequisite for every proof; fixed laptop alias; configuration acceptance.

Checks:

```text
tests/test_threads_core.sh
tests/test_threads_unit.sh
```

### W2. Mirror-ignore, eligibility, size cap, and notices

Paths: new `libexec/threads/mirror_rules.py`, `rwthreads.py` command dispatch, `mirror-ignore`, new `tests/test_threads_mirror_rules.sh`, `test_threads_generation_size.sh`, and `test_threads_never_mirror.sh`.

Owner: one Sonnet worker after W1. Keep all pattern semantics in this unit.

Tasks:

- Implement section parsing, root/remote identity selection, ordered Git matching, manifest fingerprinting, safe traversal, and `rw threads mirror-rules`.
- Prove `[*]`, repository identity, and home-relative sections compose in file order on both fake hosts. Prove linked worktrees inherit the repository section without a file in the worktree.
- Separate tracked/untracked Git-channel paths from ignored candidates before applying rules. Cover negation, nested paths, symlinks, spaces, and NUL-safe internal path lists.
- Implement `never_mirror` root and nested-repository matching.
- Implement first-generation logical size accounting, stable top-ten contributors, `--allow-size`, and exact notice calculation including LFS pointers.
- Add the read-only error/eligibility fields consumed later by list/feed. Do not add `take`.

Proof owned:

- P2-P09 rule parity and worktree inheritance;
- P2-P10 excluded entries absent/untouched, tracked and untracked immunity, exact notice;
- P2-P11 first-generation cap, override, and uncapped later delta predicate; and
- P2-P13 `never_mirror` status-only and future-take refusal predicate. P2 tests the shared refusal predicate because the public `take` command does not exist until P3; P3 must add the command-level assertion without changing this predicate.

### W3. Atomic source generations and round-trip materialization

Paths: new `libexec/threads/mirror_source.py`, generation registration in `rwthreads.py`, new `tests/test_threads_source_generation.sh` and `test_threads_generation_atomicity.sh`.

Owner: one Sonnet worker after W2. Do not edit legacy handoff behavior.

Tasks:

- Capture Git and plain roots into the portable representation above.
- Transfer through local and fake-SSH transports into private staging. Validate payload hashes and reconstruct a disposable destination before promotion.
- Register complete-host availability and update pointers under the authority lock only after controller/epoch/worktree-lock validation.
- Detect source mutation across capture and abandon the candidate rather than promoting a torn generation.
- Materialize an explicit sandbox destination while preserving excluded host-local paths. This command is an internal P2 proof seam, not a live resume path.
- Inject kills during capture, transfer, validation, rename, and pointer replacement. In every case, the previous complete pointer remains materializable and staging never counts as complete.
- Keep all source, staging, generation, and metadata paths private (directories 0700, files 0600).

Proof owned:

- P2-P02 committed/staged/unstaged/untracked/included-ignored/environment round trip;
- P2-P03 dependencies, outputs, DerivedData, caches, and v2 staging absent; and
- P2-P04 killed mirror leaves the previous complete generation resumable.

Regression constraint: existing `tests/test_sync_roundtrip.sh`, `test_sync_safety.sh`, and `test_manifest.sh` must remain unchanged in behavior.

### W4. Nested submodule generations

Paths: `mirror_source.py`, `mirror_rules.py` only if needed for superproject-relative rules, new `tests/test_threads_submodules.sh`.

Owner: one Sonnet worker after W3.

Tasks:

- Discover gitlinks recursively from the index.
- Capture each initialized checkout as a nested portable unit, including its commits, staged/unstaged/untracked/included-ignored state. Record an uninitialized checkout as gitlink-only.
- Materialize Git administrative state under the destination superproject's `.git/modules/<path>` and attach the checkout without network access.
- Apply manifest patterns to nested content using superproject-relative paths.
- Verify the superproject gitlink and every initialized nested unit fingerprint after reconstruction.

Proof owned: P2-P12 dirty nested submodule round trip, missing destination module from a full bundle, matching gitlink, recursive coverage, and no `git submodule update`.

Regression constraint: legacy `libexec/sync/handoff` must still refuse roots with submodules until P3 replaces that path under `control`.

### W5. Neutral archive and hot conversation generations

Paths: `libexec/adapters/claude`, `libexec/adapters/pi`, `libexec/adapters/common-adapter.sh`, conversation/archive code in `rwthreads.py` or a focused sibling module, new `tests/test_threads_conversation_generations.sh` and `test_threads_archive.sh`.

Owner: one Sonnet worker. It may run in parallel with W2-W4 after W1 because it owns provider files, but the driver integrates generation registration after W3.

Tasks:

- Add deterministic transcript enumeration and resumable one-time seed markers per host.
- Keep archive payloads neutral and separate from hot conversation generations. Do not create thread/control records for historical sessions.
- Snapshot only active/recent/pinned bound conversations, preserving exact provider payload and adding neutral metadata.
- Reject/retry a transcript changing during capture or ending in a partial JSON record.
- Make provider install atomic and retain Claude/Pi destination path rewrites. Pi must install the exact recorded session, not another branch/file found by recency.
- Test materialization only inside sandbox provider homes. Assert no credentials are read/copied and live shadow capture never invokes install or Claude trust mutation.

Proof owned:

- P2-P01 one-time neutral archive, resumable interruption, and no repeated historical scan; and
- P2-P05 Claude and Pi materialize on the other fake host with correct cwd/provider paths.

Checks also include the existing adapter smoke test and P1 `show` tests.

### W6. Mirror scheduler, reconciliation, retention, and pins

Paths: mirror-loop and generation code in `rwthreads.py`, plugin launch seam in `tmux-remote-workspaces.tmux`, new `tests/test_threads_mirror_loop.sh` and `test_threads_mirror_retention.sh`.

Owner: one Sonnet worker after W3 and W5.

Tasks:

- Add the one-per-host `mirror-loop` guard and plugin launch in shadow only.
- Schedule conversation/source deadlines at 10/30 seconds without blocking provider hooks or status ingest. Add Watchman subscriptions and idle-burst coalescing; a Watchman restart or recrawl falls back to the periodic pass.
- Mirror only the current controller with the current epoch and worktree lock. Deduplicate one root shared by several thread records.
- Push laptop-owned generations to the authority and pull authority-owned generations from the laptop. On SSH failure, keep complete generations/current pointers and retry after reconnect.
- Reconcile stale staging after process death and authority reboot. Record old-epoch payload rejection without promotion.
- Implement retention and root-level pin aggregation exactly as described above.
- Ensure generation/control metadata changes wake only the private control feed, never public journal watchers or hooks.

Proof owned:

- P2-P06 normal-connectivity lag foundation;
- P2-P07 automated SSH loss, process restart, authority-store restart, stale epoch, and no split-brain promotion cases; and
- P2-P08 eligible-only retention and pins survive.

### W7. `list`, private control stream, laptop client, heartbeat, and feed

Paths: `rwthreads.py`, `tmux-remote-workspaces.tmux`, `config.json`, new `tests/test_threads_client.sh` and `test_threads_client_launch.sh`.

Owner: one Sonnet worker after W1; coordinate the generation fields with W3/W6. Keep ordinary watch code behavior intact.

Tasks:

- Implement authority-local and laptop-relayed `rw threads list [--json] [--host] [--root] [--status]` with all D14 fields, generation availability/ages, pane binding when known, and status-only/never-mirror facts.
- Add authority control revision and private `watch --control --host laptop` atomic snapshot stream. It must cover bind-only, pin, status, error, pending, and generation mutations.
- Implement the single laptop client: initial spool flush, duplex heartbeat, atomic feed replacement, persisted revision, I16 keepalives, capped reconnect, and tmux-server lifetime guard.
- The plugin starts exactly one client in shadow. It starts none in off/control, and reload does not duplicate it.
- Test an offline `.evt` spool draining on connect without a later provider event, closing R2.

Proof owned: P2-P14 spool flush, authority heartbeat, feed reflects one committed event, reconnect continuity, and no duplicate client.

Critical regression: rerun all P1 watch tests, including sshd stdin EOF and no-polling CPU/select instrumentation. The phone/Bot one-shot watch path must remain byte-for-byte journal output with the existing exit codes.

### W8. Laptop picker inspection rows and size confirmation

Paths: `tmux/local-plugins/tmux-agent-sessions/picker/state/state.go`, new `picker/tmuxio/feed.go`, `picker/tmuxio/snapshot.go`, `picker/tmuxio/actions.go`, relevant `picker/ui/*`, `scripts/rw-picker.sh`, and focused Go/shell tests.

Owner: one Sonnet worker after W2 and W7. It owns picker files; no other unit should edit them.

Tasks:

- Read `feed.json` once during picker snapshot load. Missing, malformed, or partially replaced files mean no thread rows, never a picker failure.
- Add a remote-thread model with stable ID, provider, resolved home-relative root, controller, canonical status/age, pin/pending/generation facts, and feed age.
- Place a remote thread under its local worktree when available, otherwise show a bare row. Suppress a duplicate when the thread already has a pane on this server.
- Mark the feed stale in grey after two heartbeat intervals.
- Bind only `v` in P2. It opens `rw threads show <id>` in a popup. `enter` and `T` do nothing for a remote-thread row; they must not fall through to session creation, attach, or take.
- Add the `prefix e` first-generation-cap refusal/confirmation row. Its only action is `rw threads mirror-now <id> --allow-size`; it cannot run handoff.
- Preserve the picker's startup budget: no `rw`, SSH, Watchman, or other process while loading rows. The view action runs only after a keypress.

Proof owned: P2-P14 picker remote row comes from the feed with no process spawned; P2-P11 operator confirmation surface.

Checks:

```text
cd tmux/local-plugins/tmux-agent-sessions/picker && go test ./...
tmux/local-plugins/tmux-remote-workspaces/tests/test_picker_menu.sh
```

### W9. Integration, real-host drills, and P2 evidence

Paths: test runners/evidence under `tmux/local-plugins/tmux-remote-workspaces/tests/`; no production redesign in this unit.

Owner: Opus driver with one Sonnet worker for test harness work. Start only after W1-W8 pass independently.

Tasks:

- Run the full remote-workspaces and picker suites, adapter smoke test, Claude/Pi status tap suites, and any shell lint already used by this repository.
- Add one fake-two-host end-to-end case: bind thread, append provider transcript, mutate every source class, promote both generations, update feed/list, materialize into sandboxes, prune, and prove public one-shot watch still blocks and returns on Awaiting/Done without polling.
- Add a real-host drill script/runbook that records timestamps, generation IDs/fingerprints, controllers/epochs, complete hosts, and recovery errors without reading secrets or transcript bodies.
- Measure at least 20 normal-connectivity changes for each channel. Conversation promotion lag must be at most 10 seconds and source promotion lag at most 30 seconds. Record max and p95.
- With Kalem, run sleep/wake, abrupt SSH loss/recovery, authority process restart/reboot, and laptop-offline drills. Verify no generation from a stale epoch is promoted and no live destination/provider store is touched.
- Run retention with old unpinned, recent, active, and pinned fixtures. Verify exact deletions and disk use before/after.

Proof owned: final evidence for P2-P06 and P2-P07, plus integrated confirmation of all proofs.

The driver fixes failures in the unit that owns the behavior. Do not weaken proof assertions or move a failure into P3.

## Proof matrix

| Proof | Accepted requirement | Primary unit | Evidence |
|---|---|---|---|
| P2-P01 | Seed the neutral conversation archive once | W5 | `test_threads_archive.sh` |
| P2-P02 | Round-trip committed, staged, unstaged, untracked, ignored source, env | W3 | `test_threads_source_generation.sh` |
| P2-P03 | Dependencies, outputs, DerivedData, caches, staging absent | W2/W3 | rules and source-generation tests |
| P2-P04 | Kill mid-write; prior generation remains resumable | W3 | atomicity kill matrix |
| P2-P05 | Claude and Pi materialize with correct cwd/provider paths | W5 | conversation generation test and adapter smoke |
| P2-P06 | Normal lag within 10/30 seconds | W6/W9 | fake-clock scheduler tests and real measurements |
| P2-P07 | Sleep, wake, SSH loss, authority reboot, laptop offline reconcile without split brain | W6/W9 | fake failure tests and real-host drill log |
| P2-P08 | Retention removes only eligible mirror data; pins survive | W6 | retention test |
| P2-P09 | Same merged rules on both hosts; worktree inherits repo section | W2 | mirror-rules test |
| P2-P10 | Exclusions untouched; tracked/untracked immune; exact absent notice | W2/W3 | rule, notice, and materialization tests |
| P2-P11 | First cap refusal/contributors, override, later delta uncapped | W2/W8 | size test and picker confirmation test |
| P2-P12 | Dirty/missing nested submodules round-trip, gitlink matches | W4 | submodule test |
| P2-P13 | `never_mirror` means status-only and take predicate refuses | W2 | never-mirror test |
| P2-P14 | Client flush, heartbeat, feed, list, picker file-only row | W7/W8 | client/launch and picker tests |

## Operator work

### S1. Required before the first decompilation generation

Kalem performs this by hand after the automated P2 suite passes and before enabling that root:

1. Copy mini-only material worth keeping, including the 187 newer cutai files identified in F4, to the laptop.
2. Confirm the laptop `~/Developer/decompilation` is the source of truth.
3. On the mini, clear `~/Developer/decompilation`.
4. On the mini, remove `~/Developer/idol-app` and `~/Developer/rea` symlinks.
5. On the laptop, run `rw doctor`, then retire the stale `idol-app` ownership record with the command it recommends: `rw forget ~/Developer/idol-app --force` or `rw reclaim --force`.
6. Run `rw threads mirror-rules ~/Developer/decompilation` on both hosts and compare the manifest fingerprints before allowing the first generation.

The excluded 2.5 GB snapshot/Ghidra material does not return to the mini. It is rebuilt or fetched there only if needed.

### S2. Optional inbound laptop SSH

To enable fresh `show` and attach from the mini while the laptop is awake:

1. Add the mini's `~/.ssh/id_ed25519.pub` to the laptop's `~/.ssh/authorized_keys`.
2. Add `Host laptop` with the laptop MagicDNS name to the mini's untracked `~/.ssh/config.local`.
3. Verify plain OpenSSH over the tailnet. Do not configure Tailscale SSH.

P2's client, mirrors, list, feed, journal, and stale fallback do not depend on S2. The laptop is unreachable while asleep by design.

### Shadow enablement and drills

Kalem is also needed to:

- pull the implementation commit on the mini so both hosts have the same `mirror-ignore`;
- set `thread_mirroring.mode` to `shadow` on both hosts and verify `rw threads whoami --json` reports `laptop` and the authority alias correctly;
- approve any intentional first generation over 1 GiB through the `prefix e` confirmation row;
- close/wake the laptop and reboot the authority during W9's real-host drills; and
- return both configs to `off` if P2 fails. Because P2 never controls a live workspace, this rollback stops v2 processes and leaves legacy handoff state authoritative.

S1 must not be automated. S2 remains optional.

## Driver sequence and completion gate

1. Land W1.
2. Run W2, W3, and W5 with separate workers where their file ownership does not overlap; W3 starts after W2.
3. Run W4 after W3.
4. Integrate W6 and W7, then rerun every P0/P1 test before picker work.
5. Run W8.
6. Run W9 and the operator drills.
7. Commit implementation and evidence only after every proof row passes. Do not enable `control`, change legacy handoff dispatch, or start P3 work in the same change.

Completion requires:

- all automated suites green;
- recorded real-host lag and recovery evidence;
- no unresolved generation-integrity, stale-epoch-promotion, or live-state-mutation failure;
- public `watch --until awaiting,done` still demonstrably blocks without polling and returns from the authority while the laptop is offline; and
- `off` still produces no v2 files, processes, SSH connections, or picker rows.
