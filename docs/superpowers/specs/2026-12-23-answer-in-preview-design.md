# Answer questions in the preview

Status: approved by the user on 2026-12-23

## Why

A "Waiting for you" question on Mac opens as a sheet over the terminal. The
sheet blocks the thing you need in order to answer: the design doc, or the
agent's explanation in the terminal. You have to close it, find the document,
then reopen the question. It should work like signing a document: read it, then
answer on the same page.

## How it works today

- **Mac:** the sheet lists the file names a question mentions. They can't be opened.
- **iPhone and iPad:** the linked document opens first, with the question docked
  under it. The link is a guess from file names, and only works if the agent also
  ran `graftty preview`.

## Design

1. **On Mac, the preview window replaces the sheet.** It shows the document, with
   the question, choices, reply field and Send in a panel on the right, so the
   document keeps its full height. In a narrow window the panel moves below the
   document. The terminal stays visible and usable. This covers local and remote
   worktrees.
2. **There is always something to read.** In order:
   1. the files the question names;
   2. a preview the agent opened in the same turn;
   3. the agent's last message, rendered as a document.
3. **Naming a file is enough.** When a question names files, Graftty publishes
   them as a preview and ties that preview to the question. If a file can't be
   read, the window says so and shows the next item in the list above.
4. **iPhone and iPad** keep their current layout. They gain the reliable link and
   the last-message fallback.
5. **A "Go to worktree" button** sits to the left of the worktree dropdown in every
   Mac preview window. It brings Graftty forward on that worktree and leaves the
   preview open. "Show in Terminal" still moves the preview into the terminal.
6. **Agents always preview documents.** The `graftty` and `graftty-preview` skills
   and the session guidance will say: when you create a document for the user to
   review, run `graftty preview` on it, and name it in `files` if you are asking
   about it.

## Behavior

- Entering a worktree with a waiting question opens the window once. It does not
  take the keyboard from the terminal.
- A question that arrives while you are already in the worktree stays in the
  banner, as it does now. If its document is already open, the answer area
  appears beside it.
- Closing the window leaves the question waiting. The banner or sidebar reopens it,
  with any draft reply intact.
- After Send, the answer area shows "Sent" and goes away. The document stays open.
- The agent's background text and any illustration sit above the choices.
- Switching to another file in the window keeps the answer area in place.

## Not changing

- Permission prompts and questions the agent's own tool shows in the terminal.
- Notices, which need no answer.
- Marking up the document, or a real signature.

## Approaches

- **Preview window with an answer panel (proposed).** The panel is on the side at the
  user's suggestion; the first draft had it at the bottom. Reuses the existing window,
  its rendering, history and zoom. Leaves the terminal visible.
- **Put the document inside the sheet.** Less work, but the sheet still blocks the
  terminal, which is half the complaint.
- **Dock everything beside the terminal.** Everything in one window, but it takes width
  from the terminal and resizes it.

## Builder's calls

- The last message is kept to 4,000 characters today. That limit needs to rise for
  the message shown with a question, or long designs would be cut off.
- Questions from older hosts have no link, so clients keep today's name matching
  for those.
- Each behavior gets an `@spec` test. CONTEXT-112 and CONTEXT-121 change.
