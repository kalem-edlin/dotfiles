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
- Pick any reachable peer in configured order and use `ssh <peer> rw threads ...`, never tmux. Start with `start --root <dir> --provider claude|pi --prompt-file -`; save the returned thread ID. Use `list`, `show <id>`, `send <id> --prompt-file -` and `take <id> --to <peer>` through any reachable peer.
- Immediately register the one-shot wake-up through a peer. Never poll: `printf '%s\nauth=bearer\nsecret=%s\n' "$WEBHOOK_URL" "$WEBHOOK_SECRET" | ssh <peer> rw threads subscribe <id> --until awaiting,done --url-file - --tag <tag>`. Act at once on either `"result":"matched"` or the later POST and save its opaque `cursor`. On wake, read the whole `message`: it is all the agent's text since your last prompt (the status synthesis first, then any trailing replies to background-task or subagent notices), not one final line; `show <id>` returns the same text. Before every follow-up `send`, arm the next subscription with `--after <cursor>` so a fast turn cannot finish between send and re-arming. `auth=hmac` with `header=<name>` is also supported.
- If no peer is reachable, use local `rw threads list` or `rw threads show <id>` only to read the `grokbot-user-156026500` observer copy. The observer cannot start, send, take, subscribe or wake the bot.
- Until peer control mode is live, use the existing manual tmux start/paste procedure. Read only the final message or report, never the transcript.

## 4. Clean up
Kalem works inside this tmux workspace, so anything a bot leaves behind is noise for him. Once a thread's output has been delivered or folded into a commit or spec:
- Close its tmux session.
- Remove the worktrees it created, plus any sub-worktrees its agents made, and delete merged or abandoned branches.
- Delete brief and report files.
Never close a pane or buffer that Kalem opened, or anything with unsaved work. Leave those and tell him.
