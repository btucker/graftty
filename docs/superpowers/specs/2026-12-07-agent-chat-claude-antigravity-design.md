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
- **Requests.** A `WAITING` step whose `requestedInteraction` is `permission` becomes
  `.requestOpened(canAnswerInChat: true)`, because only `permission` was answered over RPC in the
  probe. `runCommand` and `filePermission` stay `canAnswerInChat: false` until a recorded fixture
  covers them:
  - kind `.commandApproval` for a command action or `runCommand`; `.fileChangeApproval`
    otherwise;
  - summary from `actionDescription` or the target.

  Every other interaction kind gets `canAnswerInChat: false`. When the step leaves `WAITING`,
  emit `.requestResolved`.
- **Answer.** Call `HandleCascadeUserInteraction {cascadeId, interaction{trajectoryId,
  stepIndex, <kind>{…}}}`. The decision maps as follows:

  | Decision | `permission` |
  |---|---|
  | `accept` | `allow: true, scope: ONCE` |
  | `acceptForSession` | `allow: true, scope: CONVERSATION` |
  | `decline`, `cancel` | `allow: false` |

  Return false if the step is no longer waiting.
- **Submit.** Accept only when the turn state is `.idle`, matching Codex. Otherwise return
  `.rejected(.busy)`. Call `SendUserCascadeMessage {cascadeId, items:[{text}],
  clientMessageId: submissionID}`. HTTP 200 maps to `.accepted`. A transport failure after the
  request was written maps to `.uncertain`. The `USER_INPUT` row confirms the submission when it
  arrives; set `submissionID` on that row when its text matches the pending submission.
- **End.** If the stream ends or errors, emit `.ended("The agent exited.")`.
- **Platform.** The streaming transport is macOS-only (`#if os(macOS)`). `URLSession.bytes` is
  unavailable in corelibs Foundation, and Chat is served only by the Mac app. GrafttyKit must still
  compile on Linux.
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

Verified: with `--permission-mode manual`, a `PermissionRequest` hook runs while the terminal's
dialog is already visible.

- The hook's `allow` closes the dialog and runs the tool.
- The hook's `deny` (with `message`) never shows the dialog, and the tool result reads the
  message.
- A terminal answer given first does not reliably cancel the hook process: a **Yes** in the terminal left it running (Claude 2.1.337, observed during implementation). The hook therefore watches the session status and withdraws once the dialog has been answered (AGENT-6.235).
- In auto mode, auto-approved calls did not fire the hook (2 cases). An auto-mode escalation
  dialog was not reproduced, so the host gates on the session file's `waiting` status (below).

**Plugin change.** Add a second `PermissionRequest` hook entry to the Claude plugin's
`hooks.json`, with `timeout: 600`:

```
graftty team hook claude chat-permission --skill-managed
```

It is a separate entry so the existing attention entry keeps its 2 s timeout.

**Decision channel.** Only the host may decide, so there is no decision file. Any process
running as the user can write a file, including a background shell the agent started, so a
file-based decision would let the agent approve itself.

- **Register.** The hook reads its stdin payload and creates a random 32-byte `secret` held only
  in memory. It sends `chatPermissionRegister {requestID, secret, sessionID, paneSessionName,
  toolName, toolInput (truncated to 4 KB), hookPID}` over the control socket.
- **Unsupported host.** The host answers `.unsupported` when this host has no Chat, for example
  the headless host or an older app. The hook then exits 0 at once with no output.
- **Poll.** Otherwise the hook polls `chatPermissionPoll {requestID, secret}` every 500 ms. Each
  poll is a short control-socket request, handled off the main actor. The answer is `pending`,
  `allow`, `deny(message)`, or `gone`.
- **Decision.** On `allow` or `deny`, the hook prints
  `{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":…,
  "message"?}}}` and exits.
- **Exit.** On `gone`, timeout, socket failure, SIGTERM, or SIGINT, the hook exits 0 with no
  output, which leaves the terminal dialog in charge. It best-effort sends
  `chatPermissionWithdraw {requestID, secret}` before exiting.
- **Pruning.** The host also drops requests whose `hookPID` is dead.

**Host registry.** `ClaudeChatPermissionRegistry` is an actor shared by all Claude Chat
sessions. It holds the pending requests by `requestID`, together with their secrets.

**Showing requests.** A `ClaudeChatSession` shows a registered request for its `sessionID` only
while the session file says `waiting`.

- **Fields:** `.requestOpened(id: requestID, kind, summary, canAnswerInChat: true)`.
  - Kind: `Bash` → `.commandApproval` with `input.command` as the summary. `Edit`, `Write`,
    `NotebookEdit` → `.fileChangeApproval` with the path. Anything else → `.other` with
    `canAnswerInChat: true` and the tool name.
- **Resolution.** When the status leaves `waiting`, or the request is withdrawn or answered,
  emit `.requestResolved`.
- **Answering.** `answer()` records the decision in the registry, where the next poll collects
  it. It returns false if the request is gone.
- **No Chat open.** A request can wait with no Chat open: one sleeping hook process per prompt.
  A mobile user who opens Chat later can still answer it.

**Waiting with no request.** This covers sessions started before the plugin update,
`AskUserQuestion`, `ExitPlanMode`, and auto-mode escalations. If the status is `waiting` with
no registered request, derive a request with `canAnswerInChat: false`, "Answer in the terminal",
from the last `tool_use` in the transcript that has no `tool_result`. Its ID is `tool_use.id`.

**Decisions offered.** Claude requests offer only `accept` and `decline`. Claude's
`permission_suggestions` are broad: verified ones were `addDirectories` and
`setMode: acceptEdits`, not "allow this command". So `acceptForSession` is not offered. Add an
optional `AgentChatPendingRequest.decisions: [AgentChatDecision]?`, where nil means all. An
older viewer that still sends `acceptForSession` gets accept-once; `cancel` maps to deny.

#### Sends: paste into the pane, with draft mirroring

Everything below was verified on Claude Code 2.1.337, through a PTY and through
`zmx history --vt --screen` and `zmx send` on a sandbox zmx session.

**Reading the screen.**

- **Source.** `zmx history <session> --vt --screen`, which keeps SGR 2, run off the main actor
  through the existing launcher. It encodes spaces as cursor-forward (`ESC[nC`), so the parser
  runs the output through a minimal VT row interpreter (SGR, CUF, CR/LF, cursor position)
  rather than stripping escapes.

**`ClaudeInputBoxParser`** returns one of:

| Result | When |
|---|---|
| `.empty` | The box shows only faint (SGR 2) text, the placeholder |
| `.draft(String)` | The box holds ordinary text |
| `.unreadable` | No box was found, for example while a dialog or selector replaces it |
| `.opaque` | The box contains a `[Pasted text #N …]` or `[Image #N]` token, whose content is not on screen |

How it reads the box:

- **Box location.** The last pair of rules made of `─` across the full rule width, with a `❯`
  line directly below the top rule. The width is inferred from the rule, so narrow panes work
  (tested at 60 columns).
- **Text.** The `❯ ` line plus each following line with its 2-column indent removed.
- **Line breaks.** Claude wraps at word boundaries. A line break is a *soft wrap*, joined with a
  single space, only when the next line's first word would not have fit on the previous line
  (`len(prev) + 1 + len(firstWord(next)) > width - 2`). Otherwise it is a real newline.
- **Mode.** The parser also reports whether `-- INSERT --` is in the status line. This is for
  diagnostics only: paste, clear, and Return all behave the same in vim INSERT and NORMAL mode.

**Mirroring.** While at least one viewer that supports drafts is subscribed, the session is
`.idle`, and no submit is in flight, read the screen about once a second. Emit
`.terminalDraft(String?)` when the value changes:

| Parser result | Mirrored value |
|---|---|
| `.empty` | `""` |
| `.draft(text)` | `text` |
| `.unreadable` | `nil` |
| `.opaque` | `nil` |

**Composer.** For each viewer:

- While its composer is untouched since the last mirrored value, the composer follows the
  mirrored draft.
- Once the viewer edits, the local text wins. A hint, "Terminal draft changed", shows if the
  mirror moves away from the value the viewer started from.
- A submit carries `expectedDraft`, the mirrored value the composer started from.

**Submit**, serialized per session, mirroring paused:

1. **Reject what Chat can't send safely.**
   - The status is not `idle` → `.rejected(.busy)`.
   - The text starts with `/` or `!` → `.rejected(.unavailable)`. The composer explains that
     slash commands and shell mode aren't supported from Chat.
2. **Prepare the text.** Strip ESC (U+001B) and other C0 controls except `\n` and `\t`, so the
   text cannot end the paste early.
3. **Check the draft.** Read the screen.
   - `.unreadable` or `.opaque` → `.rejected(.unavailable)` ("Clear the terminal's draft to send
     from Chat").
   - A draft not equal to `expectedDraft` (where nil counts as `""`) → emit `.terminalDraft` and
     return `.rejected(.draftChanged)`.
4. **Clear.** If the draft is non-empty, repeat {Ctrl-E, Ctrl-U, Backspace}, reading the screen
   back after each pass, until it reads `.empty`. Give up after 8 passes or 2 s →
   `.rejected(.unavailable)`. On an empty box these keys do nothing, which is why Ctrl-C is not
   used: it interrupts a turn, cancels a dialog, or arms exit. Deleted text stays recoverable
   with ctrl+y.
5. **Paste.** Write `ESC[200~` + text + `ESC[201~` with `ZmxLauncher.send`, always on the zmx
   path. A Mac-surface write with `claimEngagement: false` is dropped while a phone owns the
   display (`RemoteTerminalSurfaceBackend.writeWithDeliveryResult`), and that would break
   AGENT-6.205.
6. **Submit.** After about 150 ms, write `\r` as a separate `zmx send`.
7. **Confirm.** Poll for up to 3 s until the box reads `.empty` and the status leaves `idle`.
   Then return `.accepted` and emit `.turnState(.active)`. Otherwise return `.uncertain`.
8. **Attribute.** The first `.user` transcript row appended after the paste gets the
   `submissionID`. Matching on order, not text, survives Claude's trimming.

As with Codex, a repeated `submissionID` returns the earlier result.

**Transcript shapes.** Enumerated from a long real session: about 1,000 rows. Real prompts are
`user` rows with string content and `isMeta` false. Skill bodies and hook context are
`isMeta: true` text arrays and are skipped. `queued_command` attachments are skipped.
`server_tool_use` / `advisor_tool_result` blocks become `.tool`. Rows with `isSidechain: true`
are skipped. Unknown types are ignored, never fatal.

### 4. Wire protocol (`GrafttyProtocol/AgentChat.swift`)

All additions are optional and keep older peers working:

- `AgentChatSnapshot.terminalDraft: String?`.
- `AgentChatEvent.terminalDraft(String?)`, applied by the reducer.
- `AgentChatSubmission.expectedDraft: String?`.
- `AgentChatPendingRequest.decisions: [AgentChatDecision]?`.
- `AgentChatRejection.draftChanged`.

**Negotiation.** The channel `agent-chat-v1@graftty.dev` has no capability negotiation today. Add
an optional `features: [String]?` to `AgentChatClientMessage.open`; a synthesized optional
associated value decodes as nil from older viewers. A viewer that sends `"terminalDraft"`:

- receives `.terminalDraft` events and the snapshot field;
- may receive `.draftChanged`.

Other viewers never receive the new event, and get `.busy` in place of `.draftChanged`. The Mac
app's in-process Chat connection always supports drafts.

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

## Delivery order

Three slices, each independently shippable as its own PR:

1. Backend refactor (no behavior change).
2. Antigravity Chat.
3. Claude Chat: transcript, status, approvals, sends, draft mirroring, and the wire additions.

## Left to the builder

- Exact Antigravity step field paths beyond the verified ones. Read them from the descriptors,
  extracted with `tools/protodesc.py` from the research, and pin them with fixtures recorded
  from a sandbox `agy`.
- File watching mechanism: `DispatchSource` versus polling.
- Whether `ClaudePeerSessionRegistry` can be reused as is for the pid and status lookup.
- The capability negotiation details (see "Wire protocol").
- Test seams: inject clock, file system roots, pane input, and screen reader.
