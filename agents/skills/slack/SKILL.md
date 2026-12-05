---
name: slack
description: Send Slack messages as the user in the UGC CLUB workspace (amplify-ydt4485.slack.com) - DM people, post in channels, reply in threads (channel or DM), add emoji reactions. Use when the user asks to message, DM, post, reply to, or react to something on Slack.
---

Everything here goes out as the user, with their name and face, so it only happens when they ask for it.

## Draft, then send

Show the message before sending it: where it goes (person, channel, or thread) and the exact text, formatted the way Slack will show it. Then wait.

- "Send it" sends as shown.
- "Send it, but change X" means apply the change and send. Don't show it again.
- Reactions the user asked for need no draft.

Use judgement beyond that. Don't post anything the user didn't ask for, and don't turn a request into a ceremony.

Write in the user's voice: short, plain, casual, the way a person types in Slack. No headings, no em dashes, no AI sign-offs.

## Commands

The script `slack` sits beside this file. Run it by its full path.

```sh
slack dm    <user>[,<user>...] <text|->         # DM; several users = group DM
slack post  <channel> <text|->                  # new channel message
slack reply <permalink> <text|-> [--broadcast]  # thread reply, channel or DM
slack reply <channel> <ts> <text|-> [--broadcast]
slack react <permalink> <emoji>                 # emoji name, colons optional
slack react <channel> <ts> <emoji>
slack user  [<user>]                            # ID and names; no argument = the user
```

- `<user>`: `@handle`, display name, full name, email, or a `U...` ID. If several people match, it lists them and stops; ask which one.
- `<channel>`: `#name` or an ID. The user must already be in the channel.
- Pass text with `-` and a heredoc for anything multi-line or with quotes.
- Every send prints the new message's permalink. Give it to the user. `reply` and `react` take any permalink, including one the user pastes; a link to a reply inside a thread replies to that thread.
- `--broadcast` also shows a thread reply in the channel. Only when asked.
- `--dry-run` resolves names and prints what would be sent, without sending.

## Formatting (Slack mrkdwn, not Markdown)

`*bold*`, `_italic_`, `~strike~`, `` `code` ``, triple-backtick blocks, `> quote`, `<https://url|label>`. Mention someone with `<@U...>`; get the ID from `slack user <name>`. Channel link: `<#C...>`.

## Setup (once, by the user)

1. Go to https://api.slack.com/apps?new_app=1, choose "From a manifest", pick UGC CLUB, paste `manifest.json` from this folder, and create.
2. Install to Workspace and allow.
3. Copy the User OAuth Token (`xoxp-...`) from OAuth & Permissions into the dotfiles root `.env` as `SLACK_USER_TOKEN=xoxp-...`.
4. `slack user` prints the user's own ID and name when it works.

The script reads `SLACK_USER_TOKEN` from the environment, or else from the dotfiles root `.env` itself, so it works under bare `claude`, `pi` and a plain shell too. Errors print `slack: <method>: <slack error>`. `missing_scope` names the scope to add under User Token Scopes before reinstalling.
