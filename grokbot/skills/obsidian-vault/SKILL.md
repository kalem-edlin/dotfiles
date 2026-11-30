---
name: obsidian-vault
description: Use when a bot needs to read or edit Kalem's PERSONAL Obsidian vault (daily plans, personal goals, Linear-linked task notes). Not for the content-engine org vault unless that section is filled in later. Covers vault paths, Obsidian CLI and file-tool usage, daily-note conventions, and the personal tasking directory.
---

# Personal Obsidian vault

This skill is for Kalem's personal vault only. Never copy vault content into Roll systems, shared files, or the dotfiles.

## Paths

- Box (Grok Bot computer): `/home/box/vaults/brain`
- Macs (MacBook now; Mac mini later, same path): `/Users/kalemedlin/Developer/brain`

Prefer the box path once Sync is running. If that folder is empty or stale and a Mac is online, use the Mac path instead (pass that machine's `machineId` to Read/Shell).

## Sync on the box

The live box copy is official Obsidian Sync through `obsidian-headless` (`ob` at `/home/box/.local/bin/ob`, v0.0.14). `ob` only syncs; it does not edit notes. After Kalem has logged in and run setup:

```
/home/box/.local/bin/ob sync --path /home/box/vaults/brain
/home/box/.local/bin/ob sync --path /home/box/vaults/brain --continuous
/home/box/.local/bin/ob sync-status --path /home/box/vaults/brain
```

Do not run the Obsidian desktop app with Sync on the box (one sync method per device). Do not run `ob login` or otherwise sign into Kalem's Obsidian account yourself.

## Read and write notes

On the box, use ordinary file tools on the markdown files. Create or append with those tools, then `ob sync` to push.

On a Mac, if the desktop app is running and the CLI is enabled, prefer the official CLI. Target the personal vault first. The binary is `/opt/homebrew/bin/obsidian` (it also may be symlinked at `/usr/local/bin/obsidian`).

```
obsidian vault=/Users/kalemedlin/Developer/brain search query="..."
obsidian vault=/Users/kalemedlin/Developer/brain search:context query="..." path=Daily
obsidian vault=/Users/kalemedlin/Developer/brain read path="Daily/Tue 03 Feb.md"
obsidian vault=/Users/kalemedlin/Developer/brain append path="Daily/Tue 03 Feb.md" content="..." heading="Goals"
obsidian vault=/Users/kalemedlin/Developer/brain create path="tasks/Note name.md" content="..."
obsidian vault=/Users/kalemedlin/Developer/brain daily:read
obsidian vault=/Users/kalemedlin/Developer/brain daily:append content="- [ ] ..." heading="Init"
```

If the CLI is not enabled or the app is not usable, fall back to file tools on the same path. On the MacBook the CLI is not enabled yet (Settings → General → Command line interface).

## Daily notes

- Folder: `Daily/`
- Filename format: `ddd DD MMM`, for example `Tue 03 Feb.md`
- Template: `Daily/template.md` (Drivers, Goals, Init, Report)
- Write each day's plan into that day's note. If the file does not exist, create it from the template.

## Personal tasking directory

Use `tasks/` (create it if needed) for larger context dumps that personal Linear tickets can reference. One file per topic, linked from the ticket.

Do not put personal task notes in `z-tasking/` or `roll/` — those are Roll product dumps. Do not write Roll Linear tickets.

## Org vault (placeholder)

Rules for the content-engine org vault are not defined here yet. Do not use this skill for that vault until they are.
