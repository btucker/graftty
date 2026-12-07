# Agent Chat for Claude Code and Antigravity: design

Date: 2026-12-07. Research basis: `docs/research/agent-chat-claude-antigravity.md`. Every
mechanism this design relies on was verified there, on Claude Code 2.1.337 and `agy` 1.5.25.

## Intent

Agent Chat (PR #971) lets a user drive a Codex agent from a chat view on Mac and on mobile,
without touching the terminal. The user wants the same Chat for Claude Code and Antigravity
agents. It should be one Chat that works the same whichever provider is running the tab.

**Success:** on a Claude or Antigravity tab, a viewer on Mac, iPhone, or iPad can:

- open Chat;
- see the conversation, including live progress;
- send a message that the agent receives as *the user's* message;
- answer an approval;

all while the terminal stays live and usable in parallel.

## Goals

1. **Antigravity Chat.** History, live rows, real user turns, approvals, and busy/idle state,
   with no restart.
2. **Claude Chat, attach model (option A).** History and live rows from the transcript.
   Busy/idle/waiting from Claude's session file. Approvals answered from Chat with the first
   answer winning against the terminal. Sends delivered as real user turns by pasting into the
   pane.
3. **Draft mirroring (Claude).** Text half-typed in the Claude terminal's input box is mirrored
   into every Chat viewer's composer. Sending from Chat submits the merged text and leaves the
   terminal box empty. No keystrokes are lost.
4. A provider-neutral Chat backend, so the UI and wire protocol stay unaware of providers.

## Non-goals

- The stop/resume handoff (option B). Claude Chat has no text deltas and no command menu in this
  version.
- A slash-command menu for Claude or Antigravity. The menu stays empty for these providers.
- Answering `AskUserQuestion`, `ExitPlanMode`, or elicitation prompts from Chat. They show as
  "Answer in the terminal" (`canAnswerInChat: false`).
- Interrupt or cancel from Chat. Chat has no interrupt today for Codex either.
- The headless/Linux host. `AgentChatService` exists only in the Mac app's `AppServices`.
- Sending Chat input through Graftty messaging or Claude's peer socket. It arrives as a
  "teammate" message, not as the user's (verified).

## Anti-goals

These would count as failure even if Chat technically works:

- Chat mangles, duplicates, or silently discards text the user typed in the terminal.
- Chat types into the terminal while Claude is busy or showing a dialog, sending keystrokes into
  something other than the input box.
- Opening Chat changes what the terminal user sees or can do. For example, an approval that
  waits on Chat must not block the terminal's own dialog.
- A Chat message reaches the model with teammate trust instead of user trust.
- A stale provider (an older `agy` or a changed Claude transcript format) crashes Chat or
  shows wrong rows. It must degrade to "Use Terminal".

## Constraints

- Claude Code and Antigravity internals are undocumented. Decoders must tolerate unknown fields
  and row types. Antigravity Chat is gated on a probe that confirms the RPCs answer.
  Recorded-fixture tests pin the shapes, as `CodexChatDecoder` is pinned to codex-cli 0.171.0.
- **Version skew.** Mobile clients and the Mac host can run different Graftty versions. New wire
  fields must be optional, and a new `AgentChatEvent` case must not break an older decoder (see
  "Wire protocol").
- The control socket has a request timeout (`SocketServer.defaultRequestTimeoutSeconds`). A hook
  that waits minutes for a Chat decision cannot hold a control-socket request open.
- Hooks run with `GRAFTTY_DISABLE_AGENT_HOOKS` honored and must never break the provider: they
  must exit 0 and print valid output on every failure path.
- Every new behavior gets an `@spec` (EARS) in a Swift Testing test, following AGENTS.md. Run
  `scripts/generate-specs.py`, and run builds and tests through `scripts/swiftpm`.

## Approaches considered

| Approach | Trade-off | Decision |
|---|---|---|
| **A. Attach**: transcript + session file + waiting `PermissionRequest` hook + paste into pane | Terminal stays live; real user turns; approvals with first answer winning. No deltas or command menu. Sends share the terminal's input box, which draft mirroring addresses | **Chosen by the user** |
| B. Handoff: stop the TUI, drive `claude -p --resume` over stream-json, resume the TUI after | Full fidelity, but Chat and Terminal become exclusive. Each switch loses background shells, subagents, and loops, and possibly the cache. Needs a guard against two writers forking the conversation | Rejected |
| A', with Graftty messaging (peer socket) for sends | No draft clash, but the model treats Chat as a teammate | Rejected (trust) |

For Antigravity there is one sensible approach: join `agy`'s local Connect-RPC server as a
second client, the same way Codex Chat joins `codex app-server`.

## Design

### 1. Backend abstraction (no behavior change)

- Introduce `protocol AgentChatBackend: Actor` with `start()`, `subscribe()`,
  `submit(submissionID:text:expectedDraft:)`, `answer(requestID:decision:)`, and
  `stop(reason:)`.
- Extract the provider-neutral parts of `CodexChatSession` into a shared `AgentChatFeed`:
  - the subscriber fan-out;
  - `emit()` sequencing onto `AgentChatTranscript`;
  - the snapshot item limit;
  - the submission idempotency cache;
  - the end-of-session path.

  `CodexChatSession` keeps only the Codex JSON-RPC.
- `AgentChatHost` stores `any AgentChatBackend` per agent.
- `AgentChatEndpoint` becomes an enum: `.codex(socketPath, binaryPath)`,
  `.antigravity(port, conversationID, tokenPath)`, or
  `.claude(sessionID, transcriptPath, paneSessionName, cwd)`. Each carries the same
  `AgentChatBinding`.
- `offers()` accepts `.codex`, `.claude`, and `.antigravity`. `resolve()` becomes per-provider.
- All existing Codex Chat tests pass unchanged.

### 2. Antigravity backend (`AntigravityChatSession`)

- **Endpoint.** Comes from the agent's presence transport
  `.antigravity(port, conversationID, tokenPath)`, which `AntigravityServerBinder` already
  records. The token is read from `tokenPath`. If the conversation is not the agent's current
  `providerSessionID`, report "The agent switched conversations…", as Codex does.
- **Start.** Open `StreamAgentStateUpdates {conversationId, subscriberId: "graftty-chat-<uuid>",
  trajectoryVerbosity: PROD_UI}`. This is Connect server-streaming: content type
  `application/connect+json`, with a 1-byte flag and a 4-byte big-endian length before each
  message. Then call `GetCascadeTrajectorySteps` for history. Buffer stream updates that arrive
  before history loads, as `earlyItems` does today.
- **State.** Keep `[stepIndex: Step]` and the `trajectoryId`. Item ID is
  `"<trajectoryId>:<index>"`. Emit `.item` only when a step's decoded row changes. Ignore
  hook-only and heartbeat frames.
- **Step → row.**

  | Step | Row |
  |---|---|
  | `USER_INPUT` | `.user`, with text from `userInput.items[].text` or `userResponse` |
  | `PLANNER_RESPONSE` | `.agent` (`response`); incomplete while `GENERATING` |
  | `RUN_COMMAND` | `.command`, with the command line as text and its output tail as detail |
  | `CODE_ACTION` | `.fileChange`, listing the paths |
  | `MCP_TOOL`, `SEARCH_WEB`, `GREP_SEARCH`, `FIND`, `READ_URL_CONTENT`, … | `.tool` |
  | `ERROR_MESSAGE` | `.notice` |
  | anything else | dropped |

  The exact field paths come from the embedded descriptors, which the research extracted, and
  are pinned by fixtures.
- **Turn state.** `CASCADE_RUN_STATUS_IDLE` maps to `.idle`. `RUNNING` or `BUSY` maps to
  `.active`, or to `.waitingOnRequest` if any step is `WAITING` with a `requestedInteraction`.
- **Requests.** A `WAITING` step whose `requestedInteraction` is `permission`, `runCommand`, or
  `filePermission` becomes `.requestOpened(canAnswerInChat: true)`:
  - kind `.commandApproval` for a command action or `runCommand`; `.fileChangeApproval`
    otherwise;
  - summary from `actionDescription` or the target.

  Every other interaction kind gets `canAnswerInChat: false`. When the step leaves `WAITING`,
  emit `.requestResolved`.
- **Answer.** Call `HandleCascadeUserInteraction {cascadeId, interaction{trajectoryId,
  stepIndex, <kind>{…}}}`. The decision maps as follows:

  | Decision | `permission` / `filePermission` | `runCommand` |
  |---|---|---|
  | `accept` | `allow: true, scope: ONCE` | `confirm: true` |
  | `acceptForSession` | `allow: true, scope: CONVERSATION` | `confirm: true` |
  | `decline`, `cancel` | `allow: false` | `confirm: false` |

  Return false if the step is no longer waiting.
- **Submit.** Accept only when the turn state is `.idle`, matching Codex. Otherwise return
  `.rejected(.busy)`. Call `SendUserCascadeMessage {cascadeId, items:[{text}],
  clientMessageId: submissionID}`. HTTP 200 maps to `.accepted`. A transport failure after the
  request was written maps to `.uncertain`. The `USER_INPUT` row confirms the submission when it
  arrives; set `submissionID` on that row when its text matches the pending submission.
- **End.** If the stream ends or errors, emit `.ended("The agent exited.")`.
- **Gate.** If the start fails (connection refused, unimplemented, or decode failure), the
  service reports `.unavailable("Chat could not connect to this agent. The terminal is still
  available.")`.

### 3. Claude backend (`ClaudeChatSession`)

#### Endpoint resolution

- **Session ID:** `agent.providerSessionID`.
- **Transcript:** look for `~/.claude/projects/*/<sessionID>.jsonl`, preferring the directory
  whose name is the slug of the worktree path, where every non-alphanumeric character becomes
  `-`.
- **Process:** `~/.claude/sessions/<pid>.json` whose `sessionId` matches and whose pid is alive.
  Reuse `ClaudePeerSessionRegistry`'s reader where it fits.
- **Pane:** the session name comes from `agent.paneSlotID` → `worktree.paneSessions` →
  `ZmxLauncher.sessionName`.
- If the transcript or the live session file is missing, report "This Claude session is not
  connected to Graftty, so Chat cannot attach to it."

#### History and live rows

`ClaudeTranscriptDecoder` turns JSONL rows into `AgentChatItem`s.

- **Main thread only.** Skip `isSidechain: true` rows.

| JSONL row | Chat row |
|---|---|
| `user` whose `message.content` is a string, with `isMeta` not true | `.user` |
| `user` with `isMeta: true` that is a cross-session wrapper | `.notice` "Message from <sender>" with the body (team deliveries stay visible) |
| `user` with `isMeta: true`, any other kind | skipped |
| `user` whose content holds `tool_result` blocks | completes the matching tool row: `is_error` and an 8,000-character output tail as detail |
| `assistant` `text` block | `.agent` |
| `assistant` `tool_use` block | `Bash` → `.command` (`input.command`); `Edit`, `Write`, `NotebookEdit` → `.fileChange` (`input.file_path`); anything else → `.tool` (the tool name, plus a short input summary) |
| `assistant` `thinking` blocks | skipped (they carry no readable text) |
| `system` `compact_boundary` | `.notice` "Conversation compacted" |
| any other type (`attachment`, `api-request*`, `queue-operation`, `permission-mode`, …) | ignored |

- **IDs and turns.** Item ID is the row `uuid`, plus a block index for multi-block messages. A
  turn ID is assigned by grouping rows from one real user prompt to the next.
- **Tail.** Read the file once for history, then tail it by byte offset. Wake on a file-system
  event for the file, with a 1 s poll as fallback. Process only complete lines; carry a partial
  trailing line forward. The file can be large, so for the snapshot keep only the last
  `snapshotItemLimit` rows.

#### Turn state

Poll `~/.claude/sessions/<pid>.json` about once a second while subscribed:

| `status` | Turn state |
|---|---|
| `idle` | `.idle` |
| `busy` | `.active` |
| `waiting` | `.waitingOnRequest` |

If the pid dies or the file disappears, emit `.ended("The agent exited.")`. If the file's
`sessionId` changes (`/clear` or `/resume` in the terminal), emit
`.ended(conversationChanged)`.

#### Approvals: the Chat permission handoff

- **Hook.** Add a second `PermissionRequest` hook entry to the Claude plugin's `hooks.json`:
  `graftty team hook claude chat-permission --skill-managed`, with a long `timeout` (600 s). It
  is a separate entry because the existing attention entry keeps its 2 s timeout.
- **The hook process:**
  1. Reads its stdin payload (`session_id`, `tool_name`, `tool_input`,
     `permission_suggestions`, `cwd`).
  2. If the session is not a Graftty-managed agent, or hooks are disabled, exits 0 at once with
     no output.
  3. Writes a request file `<AppSupport>/Graftty/chat-permissions/<requestID>.json` atomically
     (mode 0600, directory 0700). The file holds `requestID` (a UUID), `sessionID`, `toolName`,
     `toolInput` (truncated), `suggestions`, `hookPID`, and `createdAt`.
  4. Polls for `<requestID>.decision` every 250 ms.
  5. On a decision, prints `{"hookSpecificOutput":{"hookEventName":"PermissionRequest",
     "decision":{"behavior":"allow"|"deny", "message"?}}}`. For `acceptForSession`, it adds
     `updatedPermissions` taken from `permission_suggestions` (session destination only), if
     the suggestions allow.
  6. On timeout, exits with no output, which leaves the terminal dialog in charge.
  7. Removes its request file on every exit path. It traps SIGTERM and SIGINT, because Claude
     cancels the hook when the terminal answers first (verified).
- **Host side.** While a Claude Chat session is open, `ClaudeChatSession` watches that
  directory for request files whose `sessionID` matches:
  - A live `hookPID` → `.requestOpened(id: requestID, kind: Bash → .commandApproval, file tools
    → .fileChangeApproval, else .other with canAnswerInChat: true, summary: command or path or
    tool name)`.
  - A file that disappears, or whose hook pid dies → `.requestResolved`.
  - Answering writes `<requestID>.decision` atomically. It fails, returning false, if the
    request file is already gone.
- **No Chat open.** A request file can exist with no Chat open. It is cheap: one sleeping
  process. This lets a mobile user who opens Chat later still approve.

#### Sends: paste into the pane, with draft mirroring

- **Draft reading.** The host reads the pane's current screen with
  `zmx history <session> --vt --screen`, off the main actor, using the existing launcher. A
  `ClaudeInputBoxParser` finds the input box:
  - It is the last pair of full-width `─` rules with a `❯` line directly below the top rule.
  - Its text is the `❯ ` line plus the following lines, each with the 2-column indent removed,
    up to the bottom rule.
  - Text drawn faint (SGR 2) is the placeholder and counts as empty.
  - A line that fills the full width joins the next line without a newline (a soft wrap).
  - Returns `nil` (unknown) if no box is found, for example while a dialog or selector replaces
    it.
- **Mirroring.** While at least one viewer is subscribed and the session is `.idle`, read the
  draft about once a second. Emit `.terminalDraft(String?)` when it changes; empty is `""` and
  unknown is `nil`.
- **Composer.** For each viewer, if its composer is untouched since the last mirrored value,
  its text follows the mirrored draft. Once the viewer edits, local text wins, and the composer
  shows a small hint, "Terminal draft changed", whenever the mirrored draft diverges from what
  the viewer started from. Submitting sends `expectedDraft`, the last mirrored value the
  composer started from.
- **Submit**, serialized per session:
  1. If the status is not `idle`, return `.rejected(.busy)`.
  2. Read the draft again. If it is unknown, reject `.unavailable`. If it differs from
     `expectedDraft`, emit the new `.terminalDraft` and reject with a new rejection
     `.draftChanged`; the viewer re-syncs.
  3. If the draft is non-empty, send Ctrl-C (`\u{03}`). Read again until the box is empty, or
     reject `.unavailable` after 1 s.
  4. Write `ESC[200~` + text + `ESC[201~`, then press Return, through the same pane-input path
     `sendPane` uses: `SurfaceHandle.writeText` + `pressReturn` with
     `claimEngagement: false` when a surface exists, otherwise zmx. The write goes through an
     injected `ClaudePaneInput` closure so the backend stays testable.
  5. Return `.accepted`. The next `.user` transcript row whose text equals the submitted text
     gets `submissionID`.
  6. Emit `.terminalDraft("")`.
- **Idempotency.** As for Codex, a repeated `submissionID` returns the earlier result.
- **Turn state after accept.** Emit `.turnState(.active)` optimistically, as Codex does.

### 4. Wire protocol (`GrafttyProtocol/AgentChat.swift`)

- `AgentChatSnapshot.terminalDraft: String?` (optional; absent for Codex and Antigravity).
- `AgentChatEvent.terminalDraft(String?)`, applied by the reducer.
- `AgentChatSubmission.expectedDraft: String?` (optional).
- `AgentChatRejection.draftChanged`.

**Skew.** A new enum case cannot be decoded by an older client, so the host must not send it to
one. The builder must check how #971's channel negotiates (a version or capabilities field) and
either use that or add one. Fallback: hosts emit `.terminalDraft` only to viewers that
advertised support, and older viewers simply never see draft mirroring.

`.draftChanged` also cannot be decoded by an old client. The host returns `.busy` instead to a
viewer that did not advertise support.

### 5. UI

- No new screens. The Chat/Terminal switch now appears on Claude and Antigravity tabs when
  `offers()` allows.
- The composer honors `terminalDraft` as described in "Sends", on both Mac
  (`GrafttyCommandUI/AgentChat`) and mobile (`MobileAgentChatView`, which shares the model).
- `draftChanged` shows inline, "The terminal draft changed. Review and send again.", with the
  refreshed draft.
- `.other` requests that cannot be answered in Chat keep today's "Answer in the terminal"
  treatment.

## Specs

New IDs extend `AGENT-6.2xx` from `AGENT-6.207`. One per behavior:

- Antigravity offer and resolve; history; live rows; submit; approvals; ended.
- Claude transcript decoding; turn state; ended/changed; permission handoff (host and hook,
  including first-answer-wins and cleanup on cancel).
- Input-box parsing (placeholder, wrap, missing box); mirroring; submit sequence; draft-changed
  rejection; skew behavior.

## Left to the builder

- Exact Antigravity step field paths beyond the verified ones. Read them from the descriptors,
  extracted with `tools/protodesc.py` from the research, and pin them with fixtures recorded
  from a sandbox `agy`.
- File watching mechanism: `DispatchSource` versus polling.
- Whether `ClaudePeerSessionRegistry` can be reused as is for the pid and status lookup.
- The capability negotiation details (see "Wire protocol").
- Test seams: inject clock, file system roots, pane input, and screen reader.
