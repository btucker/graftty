---
name: graftty-open
description: Open HTTP(S) URLs or files explicitly requested in their default app on the device controlling the pane. Use graftty-preview for visual explanations, file previews, and finished review artifacts.
---

# Graftty open

Use [graftty-preview](../graftty-preview/SKILL.md) for finished artifacts made for review, including self-contained HTML explanations. Use `graftty open` for HTTP(S) URLs, including local development sites, or when the user explicitly asks to open a file in its default app. Source edits and internal files need no preview.

Run from your tracked worktree and pane. Quote paths and URLs:

```sh
graftty open './output/report.pdf'
graftty open 'http://localhost:3000'
```

Links and files open on the device controlling the pane: a phone, a tablet, or a Mac, including a Mac controlling the pane from another Mac. Otherwise, or if that Mac's Graftty is older, they open on the host where you run the command. A remote runner can't open anything itself, so there the command fails until a device controls the pane.

- **Mac:** opens links and files on arrival, with the default browser or app. A localhost page from another Mac opens in Chrome. That Mac asks its user first if an item may have waited over a minute.
- **Phone or tablet:** opens a link by itself while its pane is in front and unlocked. Links that couldn't open yet, and all files, wait under **Browser** for that pane. Files open in Quick Look or the share sheet.

`localhost` always means your host, whichever device opens the link. To reach another device, the port must belong to a program that runs in your worktree, so start the server there first. Keep it running under your pane, for example as a background task of your own shell tool. Graftty can't find a server that was detached with `nohup` or whose shell has exited, and the command then says that the port isn't part of this worktree. Other devices can't open addresses such as `0.0.0.0`; use `localhost`. URLs must not contain embedded credentials.

If the user reaches this worktree through another Mac, `graftty open` opens links and files on your host, not on their device. Links they tap in the terminal or Chat still open for them.

**Open on <host>** is the viewer's explicit choice to open a link on the host. Don't rely on it or tell the user a page is there unless they chose it.

A file for another device must be a readable regular file up to 20 MB. Linked HTML assets are not included; serve multi-file sites and open their HTTP URL. A file opened on another Mac is a temporary copy, so edits don't reach the original.

Success means sent, not opened. Another device has 15 minutes to open it; run the command again after that. Tell the user it was sent, and mention **Browser** if they are on a phone or tablet. Report command errors without claiming anything opened.

Use the CLI matching the running app. If absent from PATH, use its bundled helper, such as `/Applications/Graftty.app/Contents/Helpers/graftty`, and check `graftty help open`. An unknown subcommand requires an app update.

For restricted Codex socket access, follow [graftty-team](../graftty-team/SKILL.md) before running the command.
