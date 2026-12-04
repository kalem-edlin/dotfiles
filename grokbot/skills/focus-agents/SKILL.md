---
name: focus-agents
description: Use when a bot that builds systems (dotfiles, content-engine and so on) is about to start or steer coding, investigation or spec work through Kalem's tmux claudef/pif focus agents. It covers picking the work tier, asking Kalem first, and splitting roles between the bot and the focus agent.
---
# Focus agents

Focus agents are `claudef` (Claude Code) or `pif` (pi) chats running in tmux worktrees on Kalem's Macs. Only bots responsible for building systems use this skill. Most bots never touch code.

## 1. Ask for the tier first
Before you start any focus-agent work, recommend a tier and ask Kalem to confirm. Use tiers 1 and 2 by default. Use tier 3 when the scope sounds large or Kalem asks for it.

| Tier | When | Planning / spec | Execution |
|---|---|---|---|
| 1 | Tedious, low risk, no planning or decision rounds | pif `deepseek-v4-flash-0731 (high)` for every stage | same |
| 2 | Not a major pivot, but needs critical thinking, research and correct answers | pif `GPT-5.6-SOL (high)` driver with pif `GPT-5.6-TERRA (medium)` subagents | claudef `Opus 5.5 (high)` driver with `Sonnet 5.5 (high)` workers |
| 3 | Intense work that needs heavy intelligence | claudef `Fable 5.1 (high)` driver with `Sonnet 5.5 (high)` workers | claudef `Opus 5.5 (high)` driver with `Opus 5.5 (high)` workers |

## 2. Split the roles
- The bot owns intent. The focus agent owns grounding and writing.
- The focus agent conversation that investigated writes the spec, task file or Linear ticket. The bot never writes them.
- The bot confirms intent with the focus agent before it writes. Intent means Kalem's decisions plus the bot's own knowledge.
- The bot answers the focus agent's questions itself when its intent context covers them, and passes only real decisions to Kalem.
- Prototype first. Build behind a flag or in isolation, validate, and then propose integration.

## 3. Mechanics
- Read and wait through the mini over ssh (`ssh mini rw threads ...`, `docs/tasks/remote-thread-mirroring.md`), never by reading tmux: `list` and `show <id>` to read. This works with the laptop asleep. Once control mode is live, also `start --worker mini --root <dir> --provider claude|pi --prompt-file -` to start a thread (it prints the thread id), `send <id> --prompt-file -` to follow up, and `take <id> --to mini` to keep a laptop thread moving while the laptop is off.
- To wait for a thread, never poll. Register a wake-up: `printf '%s\nauth=bearer\nsecret=%s\n' "$WEBHOOK_URL" "$WEBHOOK_SECRET" | ssh mini rw threads subscribe <id> --until awaiting,done --url-file - --tag <your tag>` (it prints JSON: `"result":"armed"`, then the mini POSTs the event once with an `Authorization: Bearer` header, or `"result":"matched"` with the event when the thread is already there: act at once). `auth=hmac` with `header=<name>` sends a Stripe-style `t=<unix>,v1=<hmac>` signature header instead; omit the extra lines for an unauthenticated POST.
- Until control mode is live, start and steer threads by hand: start a thread in its own tmux session named after the work, give it a brief file (intent, rules, where to write output), and send a follow-up as a single line that points to a file (`Read and act on <file>`) or with `tmux paste-buffer -p` (bracketed paste; a plain paste sends every line as a separate message). Aim at an explicit pane (`session:window.pane`) and check the pane after each send.
- Read only the final message or the report, never the full transcript.

## 4. Clean up
Kalem works inside this tmux workspace, so anything a bot leaves behind is noise for him. Once a thread's output has been delivered or folded into a commit or spec:
- Close its tmux session.
- Remove the worktrees it created, plus any sub-worktrees its agents made, and delete merged or abandoned branches.
- Delete brief and report files.
Never close a pane or buffer that Kalem opened, or anything with unsaved work. Leave those and tell him.
