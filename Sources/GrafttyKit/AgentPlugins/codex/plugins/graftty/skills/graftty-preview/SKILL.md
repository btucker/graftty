---
name: graftty-preview
description: >-
  Use whenever an explanation would be clearer visually, even when no artifact
  exists yet. Create self-contained HTML and show it with graftty preview.
  Also use when the user asks to see a file, asks to see it again, or you produce
  a finished artifact for review. Use graftty-open for URLs or explicit requests
  to open files in their default app.
---

# Graftty preview

When a visual would explain something better, create self-contained HTML and preview it. Use this for diagrams, comparisons, flows, timelines, layouts, and other explanations that benefit from a visual. Keep short factual answers in chat when a visual adds nothing.

Before responding with a finished artifact for review, run `graftty preview` on its saved file. Do this without waiting for a separate viewing request. A tool image, `view_image`, Markdown embed, or file link alone does not open Graftty's native preview. Ordinary source edits and intermediate files used only for internal inspection do not need a preview.

```sh
graftty preview './output/explanation.html'
graftty preview './output/before.png' './output/after.png' './output/report.pdf'
```

The skill is named `graftty-preview`; the CLI command is `graftty preview`, with a space. `graftty image` remains a compatibility alias. For "show them again", use the existing files rather than regenerating them.

## HTML explanations

Save one HTML file with inline CSS, inline SVG for diagrams, and embedded images when needed. Include a viewport meta tag and use a layout readable on both Mac and phone. Use descriptive labels, enough contrast, and text that explains the visual. Keep labels and code as selectable text. Each preview receives one file at a time, so embed the assets it needs.

Make the explanation readable without JavaScript, remote fonts, libraries, or network requests. For a site that needs JavaScript, navigation, or external assets, serve it and publish the live page with `graftty preview 'http://localhost:3000'`. Use the task's authoring tools for existing images, documents, or scientific plots; do not convert every artifact to HTML.

## Live visual progress while building

When building a multi-step feature, architecture, refactor, or UI, create a self-contained HTML progress view early and open it with `graftty preview`. Choose a visual that fits the work. Use an architecture diagram to show which components are planned, in progress, or verified, a state diagram to show which transitions work, or a component preview to show a UI as it takes shape. Show what changed and what the checks confirmed.

Also capture how the architecture and plan evolved as you build: call out what was originally planned, what changed when real constraints or surprises appeared, and why — not just green checkmarks.

Save updates to the same HTML file as milestones land. Graftty reloads the preview in place when you save, so one open preview follows the build.

## Native preview

In the macOS preview window or native tray, drag across HTML or plain text and press Command-C to copy it. Drag the header to move it, the bottom edge to change height, or the corner grip to resize. Use the previous and next controls or the file picker to move through a collection. Quick Look provides pages, zoom, and media controls for other document types. Open… opens the selected original file in its default app and reports errors in the tray. Close dismisses the tray; Escape dismisses only while the preview owns focus. Arrival preserves terminal focus and does not resize the terminal grid.

In a tracked pane on a Linux runner, run the same command with files saved inside the worktree. On a paired Mac, select that worktree and open the collection from the Preview control.

On Graftty Mobile, a new preview automatically opens once for the focused owning pane when presentation is available. Another open resource defers it. Closing it does not reopen the same offer. The Preview control reopens the latest collection. Touch and hold a word in HTML or plain text and adjust the selection. If Copy is hidden, tap the selected text to show the menu. Swipe or use the file picker to change files. Collections without HTML use Quick Look with zoom and sharing. On iPad, Enter Full Screen expands the selected file. Open in Browser opens HTML in the default browser. Open In… offers compatible apps for other files. Done closes the preview. Without a supported display leader, the preview is saved for manual worktree browsing. An unrecognized mobile recipient returns an error without publishing the request.

The command accepts 1 to 20 HTTP(S) URLs or readable regular files, up to 20 MB per file and 50 MB total. Support for other file types depends on Quick Look on the receiving device. Every published collection is retained in the host-owned worktree library and is available from the preview menu on local Mac, paired Mac, iPhone, and iPad clients. Each client chooses what to open. New requests do not change other clients' selections. Automatic mobile delivery expires after 15 minutes; the saved library survives that expiry and host restarts. The latest preview from each pane updates in place when its source files change, so saving a file is enough to refresh it; earlier requests stay as snapshots. Legacy `--width` and `--pad` options are accepted and ignored.

A quiet zero exit status acknowledges the request. It does not prove that the user saw the files. Keep an artifact link in the response. For images, also use a Markdown image embed:

```markdown
![Chart](./output/chart.png)
![Refined sidebar](</absolute/path with spaces/sidebar.png>)
```

For a Markdown image reference, extract its destination and remove angle brackets or an optional title. Resolve relative paths against the containing Markdown file's directory, or the current worktree for a chat reference. Pass the local path as a quoted argument, not the Markdown expression. Pass HTTP(S) URLs directly to `graftty preview` to display a live web item.

If `graftty preview` fails, report its actual error and try `graftty open <path>` when a separate native file viewer would help. Do not claim delivery after a failure or a missing preview. If an older CLI lacks the `preview` command, use `graftty image` for images or `graftty open` for other files. If the running app rejects the new preview request, use `graftty open`; the new CLI's `image` alias sends the same request and cannot downgrade it. Locate the bundled CLI as described in [graftty-open](../graftty-open/SKILL.md).

Do not use `imgcat`, `kitten icat`, `chafa`, hand-written graphics escapes, or padding newlines. Never write directly to `/dev/tty*` or send a terminal query from a tool shell.

For restricted Codex socket access, follow [graftty-team](../graftty-team/SKILL.md) before running the command.
