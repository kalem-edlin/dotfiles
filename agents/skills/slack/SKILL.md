---
name: slack
description: Read and act on Slack as the user in the UGC CLUB workspace (amplify-ydt4485.slack.com) - read DMs, channels and threads, search messages, download attached files, DM people, post in channels, reply in threads, react, attach files, schedule messages, edit or delete their own messages. Use when the user asks to check, read, find, message, DM, post, reply to, or react to something on Slack.
---

Everything here runs as the user, with their name and face. Reading and searching are free: do them whenever they help answer the user. Sending happens only when they ask.

## Draft, then send

Show the message before sending it: where it goes (person, channel, or thread) and the exact text, formatted the way Slack will show it. Then wait.

- "Send it" sends as shown.
- "Send it, but change X" means apply the change and send. Don't show it again.
- Reactions the user asked for need no draft. Edit and delete only when asked.

Use judgement beyond that. Don't post anything the user didn't ask for, and don't turn a request into a ceremony. Before replying in a conversation, read it so the message picks up where it left off.

Write in the user's voice: short, plain, casual, the way a person types in Slack. No headings, no em dashes, no AI sign-offs.

## Commands

The script `slack` sits beside this file. Run it by its full path.

```sh
slack read   <#channel|user|permalink> [-n N]   # last N (20) messages, oldest first
slack read   <#channel|user> <ts>               # a whole thread
slack search "<query>" [-n N]                   # Slack search: from:@x in:#y after:2026-12-01 "phrase"
slack file   <url_private> [<dest>]             # download an attachment
slack dm     <user>[,<user>...] <text|->        # DM; several users = group DM
slack post   <#channel> <text|->                # new channel message
slack reply  <permalink> <text|-> [--broadcast] # thread reply, channel or DM
slack reply  <#channel|user> <ts> <text|->
slack react  <permalink> <emoji>                # emoji name, colons optional
slack react  <#channel|user> <ts> <emoji>
slack edit   <permalink> <text|->               # own messages only; replaces the whole text
slack delete <permalink>
slack user   [<user>]                           # ID and names; no argument = the user
slack scheduled [<#channel|user>]               # pending scheduled messages, with ids
slack unschedule <id>
```

- `<user>`: `@handle`, display name, full name, email, or a `U...` ID. In `read`, `#name` is a channel and anything else is the DM with that person. If several people match, it lists them and stops; ask which one.
- `read` lines are `MM-DD HH:MM <ts> @name: text`, with `[N replies]` on thread roots (read the thread with `<target> <ts>`) and `[files: name url]` for attachments. Start with the default `-n` and widen only if needed.
- Pass text with `-` and a heredoc for anything multi-line or with quotes.
- `--file <path>` (repeatable) attaches a file to `dm`, `post`, `reply` or `edit`; the text becomes the message under it. Send docs, logs and long output as a file, not a pasted code block.
- Every send prints the new message's permalink. Give it to the user. Commands that take a permalink accept any Slack link, including one the user pastes; a link to a reply inside a thread targets that thread.
- `--at <when>` schedules a `dm`, `post` or `reply` for later instead of sending now: `+30m`, `+2h`, `+1d`, `17:30` (the next one), `2026-12-08 09:00` (local), or an epoch. Slack sends it then. No files. Say the send time in the draft.
- `--broadcast` also shows a thread reply in the channel. Only when asked. `--dry-run` resolves names and prints what would be sent.
- Downloaded files can hold secrets. Don't paste their contents anywhere the user didn't ask for.

## Formatting (Slack mrkdwn, not Markdown)

`*bold*`, `_italic_`, `~strike~`, `` `code` ``, triple-backtick blocks, `> quote`, `<https://url|label>`. Mention someone with `<@U...>`; get the ID from `slack user <name>`. Channel link: `<#C...>`.

## Setup (once, by the user)

1. At https://api.slack.com/apps?new_app=1 choose "From a manifest", pick UGC CLUB, paste `manifest.json` from this folder, create.
2. Install to Workspace and allow.
3. Copy the User OAuth Token (`xoxp-...`) from OAuth & Permissions into the dotfiles root `.env` as `SLACK_USER_TOKEN=xoxp-...`.
4. `slack user` prints the user's own ID and name when it works.

After the manifest's scopes change, paste it again under App Manifest, save, and reinstall. The script reads `SLACK_USER_TOKEN` from the environment or else from the dotfiles root `.env`. Errors print `slack: <method>: <slack error>`. `missing_scope` names the scopes the token lacks.
