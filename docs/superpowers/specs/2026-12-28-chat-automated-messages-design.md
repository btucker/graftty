# Automated messages in Chat

**Status:** approved 2026-12-28.

## Why

Graftty, forges and Claude Code put text into an agent's input that no person
typed. Chat showed it as raw XML in the person's bubble (Codex and Antigravity
system and forge messages, Claude task notifications), as a notice without its
text (messages sent to an idle Claude), or not at all (messages sent to a
working Claude).

## Goal

Each automated message is one quiet line with an icon and its source, on Mac,
mobile and web. A message with more to say expands. The person's own bubble
holds only what the person wrote.

## Approaches

1. **Quiet expandable line (picked).** Low noise, and nothing is hidden.
2. A card for each message. Forge updates arrive often and would crowd the conversation.
3. Hide routine messages. Some agent turns would have no visible cause.

## Design

- `WorktreePromptContent.chatParts(in:)` is the shared parser for native Chat.
  It returns the same user and agent parts as history does, plus a `ChatNotice`
  for `graftty-system-message`, `graftty-forge-message` and `task-notification`.
  History keeps leaving those out (CONTEXT-16). Text without any of these
  envelopes is returned unchanged, and quoted examples stay the person's text.
- A notice has a source ("Graftty", "GitHub", "Background task"), a first line,
  and optional detail. A task notification uses its summary, and its event and
  result as detail. IDs, file paths and usage numbers are not shown.
- `ClaudeTranscriptDecoder` removes Claude's cross-session frame and emits what
  is inside as an ordinary row, so every provider gives viewers the same text.
  Mid-turn messages from peers and tasks are emitted too, as part of the
  running turn. A message from a session outside Graftty becomes an agent note.
- `web-client/src/chat/prompt.ts` mirrors the parser. The shared fixture
  `chat-user-prompts.json` pins both.
- The scroll rail still marks only people and agents.

## Tasks

1. Parser, fixture and web mirror. 2. Claude decoder. 3. Native and web views.
4. Specs, web bundle, rendered check, review, draft PR.
