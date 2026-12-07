# Agent Chat for Claude Code and Antigravity: Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Agent Chat works on Claude Code and Antigravity tabs, on Mac and mobile, with the terminal still live.

**Architecture:** First, extract a provider-neutral `AgentChatBackend` from `CodexChatSession`.
Then add two backends:

- **Antigravity** joins `agy`'s loopback Connect-RPC server as a second client.
- **Claude** attaches without a restart. It tails the transcript JSONL, reads the session
  status file, takes approvals through a `PermissionRequest` hook that polls the host over the
  control socket, and sends by pasting into the pane through `zmx send`, mirroring the
  terminal's draft into the Chat composer.

**Tech Stack:** Swift 6, Swift Testing, SwiftPM (`scripts/swiftpm`), zmx, Graftty control socket, Connect-RPC (JSON).

**Spec:** `docs/superpowers/specs/2026-12-07-agent-chat-claude-antigravity-design.md`. Evidence for it is in `docs/research/agent-chat-claude-antigravity.md`.

## Global Constraints

- Every behavior gets an EARS `@spec AGENT-6.2xx` in a Swift Testing title. IDs run from
  AGENT-6.207 in the order the tasks list them. Run `scripts/generate-specs.py` and commit
  `SPECS.md` with each task.
- No literal `"` inside `@spec` titles; it truncates `SPECS.md`.
- Build and test only through `scripts/swiftpm`. Run filtered tests (`--filter`); the
  unfiltered local suite hangs in the Ghostty tests.
- GrafttyKit must compile on Linux. Put the Connect streaming transport and the zmx process I/O
  behind `#if os(macOS)`, and keep decoders and parsers platform-neutral.
- Every new wire field is optional. A viewer receives `.terminalDraft` and `.draftChanged` only
  if it sent feature `"terminalDraft"` in `.open`. Other viewers get `.busy` in place of
  `.draftChanged`.
- Hooks must exit 0 on every failure path, honor `GRAFTTY_DISABLE_AGENT_HOOKS=1`, and print
  nothing unless they carry a decision.
- Pane writes for Chat go only through `ZmxLauncher.send`, never a Mac surface. Return is a
  separate write about 150 ms after the paste.
- Unknown provider rows, steps, and fields are ignored, never fatal.
- Bug fixes follow AGENTS.md: write the failing test first.

## Review Focus

1. **A transcript line written in two pieces.** A line split across two reads must not be lost
   or decoded twice. Test: `ClaudeTranscriptTail` partial-line test (Task 7).
2. **The terminal draft changes between mirror and send.** The send must refuse and
   resynchronize, never clear the user's new text. Test: `draftChangedRejectsWithoutTyping`
   (Task 11).
3. **The status turns busy while the clear loop runs.** Abort with nothing pasted. Test:
   `submitAbortsWhenStatusLeavesIdleMidClear` (Task 11).
4. **A hook outlives its request.** The terminal answered, the hook was killed, the host still
   holds the request. The request must resolve when `waiting` ends or the hook pid dies. Test:
   `requestResolvesWhenWaitingEnds` (Task 11).
5. **An older mobile viewer on a new host.** It never receives undecodable events. Test:
   `legacyViewerNeverReceivesTerminalDraft` (Task 6).

---

## Slice 1: backend refactor (no behavior change)

### Task 1: `AgentChatBackend` protocol and shared broadcaster

**Files:**
- Create: `Sources/GrafttyKit/AgentChat/AgentChatBackend.swift`
- Create: `Sources/GrafttyKit/AgentChat/AgentChatBroadcaster.swift`
- Modify: `Sources/GrafttyKit/AgentChat/CodexChatSession.swift`
- Modify: `Sources/GrafttyKit/AgentChat/AgentChatHost.swift`
- Test: `Tests/GrafttyKitTests/AgentChat/AgentChatBroadcasterTests.swift`, plus the existing
  `CodexChatSessionTests` and `AgentChatHostTests` unchanged

**Interfaces:**
- Produces:

```swift
protocol AgentChatBackend: Actor {
    var snapshot: AgentChatSnapshot { get }
    func start() async throws
    func subscribe(features: AgentChatFeatures) -> (AgentChatSnapshot, AsyncStream<AgentChatUpdate>)
    func submit(_ submission: AgentChatSubmission, features: AgentChatFeatures) async -> AgentChatSubmissionResult
    func answer(requestID: String, decision: AgentChatDecision) async -> Bool
    func stop(reason: String) async
}
```

  - `AgentChatFeatures` is defined in GrafttyProtocol in Task 6. For Task 1, define it there now
    as `public struct AgentChatFeatures: OptionSet, Sendable { public static let terminalDraft }`.
  - `struct AgentChatBroadcaster` is a value type owned by each backend actor. It provides
    `snapshot`, `emit(_ event: AgentChatEvent)`, `subscribe(features:)` (trimming to
    `snapshotItemLimit = 400`), `finish(reason:)`, and
    `rememberedResult(for submissionID:) / remember(_:for:)`.
  - Filtering: `subscribe` and `emit` withhold `.terminalDraft` from subscribers without
    `.terminalDraft`, and blank `snapshot.terminalDraft` for them.
- `AgentChatHost` stores `[String: (endpoint: AgentChatEndpoint, backend: any AgentChatBackend)]`.
  Its `Connect` becomes `@Sendable (AgentChatEndpoint) async throws -> any AgentChatBackend`.

Steps:

- [ ] Write `AgentChatBroadcasterTests`:
  - `subscribeTrimsToLimit`: 450 emitted items give a snapshot of 400.
  - `terminalDraftWithheldFromLegacySubscriber`: a subscriber with `[]` features receives no
    `.terminalDraft` update, and its snapshot has `terminalDraft == nil`.
  - `finishEndsEveryStream`.
- [ ] Run `scripts/swiftpm test --filter AgentChatBroadcasterTests`. Expect a compile failure.
- [ ] Implement `AgentChatBroadcaster` by moving `subscribers`, `emit`, `subscribe`, `end`, and
  `submissions` out of `CodexChatSession`. `CodexChatSession` conforms to `AgentChatBackend`.
  Its old `subscribe()` and `submit(submissionID:text:)` become the protocol methods.
- [ ] Change `AgentChatEndpoint` to

```swift
struct AgentChatEndpoint {
    let binding: AgentChatBinding
    let target: Target
}
enum Target {
    case codex(socketPath:, binaryPath:)
    case antigravity(port:, conversationID:, tokenPath:)
    case claude(ClaudeChatTarget)
}
```

  `ClaudeChatTarget` is defined in Task 11; stub it here as an empty struct. The default
  `Connect` switches on `target`, and only `.codex` is wired in this task.
- [ ] Run `scripts/swiftpm test --filter "AgentChat|CodexChat"`. Expect all to pass, including
  the existing tests.
- [ ] Commit: "Extract AgentChatBackend and shared broadcaster".

## Slice 2: Antigravity

### Task 2: Connect envelope codec and streaming client

**Files:**
- Create: `Sources/GrafttyKit/AgentChat/Antigravity/ConnectEnvelope.swift` (platform-neutral)
- Create: `Sources/GrafttyKit/AgentChat/Antigravity/AntigravityRPC.swift`
- Test: `Tests/GrafttyKitTests/AgentChat/ConnectEnvelopeTests.swift`

**Interfaces:**
- Produces:
  - `enum ConnectEnvelope`:
    - `static func encode(_ json: Data) -> Data` writes a flag byte `0x00`, a 4-byte big-endian
      length, then the body.
    - `struct Decoder { mutating func feed(_ bytes: Data) -> [Frame] }`, where
      `Frame = .message(Data) | .end(error: String?)`. Flag bit `0x02` means end-of-stream, and
      its JSON may contain `error.message`.
  - `protocol AntigravityRPC: Sendable`:
    - `call(_ method: String, _ body: [String: Any]) async throws -> [String: Any]`
    - `stream(_ method: String, _ body: [String: Any]) -> AsyncThrowingStream<[String: Any], Error>`
  - `struct AntigravityHTTPRPC: AntigravityRPC` (macOS-only), with
    `init(port: Int, token: String)`:
    - Uses URLSession with the same ephemeral, no-proxy configuration as
      `AntigravityAgentClient`.
    - Sends the token in the `x-codeium-csrf-token` header.
    - Unary calls use `application/json`.
    - Streams use `application/connect+json` with `Connect-Protocol-Version: 1`, read through
      `URLSession.bytes`.

Steps:

- [ ] Test `@spec AGENT-6.207: When an Antigravity stream frame arrives split across reads, the
  application shall decode it once, complete.` Feed a 2-frame buffer in 3 arbitrary slices;
  expect 2 `.message`s with the exact JSON. Also test an end frame carrying an error.
- [ ] Run the filter. Expect FAIL.
- [ ] Implement `ConnectEnvelope` and `AntigravityHTTPRPC`.
- [ ] Run the filter. Expect PASS.
- [ ] Commit.

### Task 3: Record Antigravity fixtures and write the decoder

**Files:**
- Create: `Tests/GrafttyKitTests/AgentChat/Fixtures/antigravity/{steps-history.json, stream-turn.jsonl, stream-permission.jsonl}`
- Create: `Sources/GrafttyKit/AgentChat/Antigravity/AntigravityChatDecoder.swift`
- Test: `Tests/GrafttyKitTests/AgentChat/AntigravityChatDecoderTests.swift`

**Interfaces:**
- Produces, in `enum AntigravityChatDecoder`:

```swift
static func row(step: [String: Any], index: Int, trajectoryID: String) -> AgentChatItem?
static func request(step: [String: Any], index: Int, trajectoryID: String) -> AgentChatPendingRequest?
static func turnState(runStatus: String?, steps: [Int: [String: Any]]) -> AgentChatTurnState
static func stepsUpdate(_ update: [String: Any]) -> (trajectoryID: String?, status: String?, steps: [(Int, [String: Any])])
static func interaction(for request: (index: Int, trajectoryID: String), decision: AgentChatDecision) -> [String: Any]
```

  - Item ID: `"\(trajectoryID):\(index)"`.
  - Request ID: `"\(trajectoryID):\(index)"`. Only `requestedInteraction.permission` gets
    `canAnswerInChat: true`.

Steps:

- [ ] Record fixtures from a sandbox `agy`, never a live session:
  - Use `ANTIGRAVITY_SERVER_CSRF_TOKEN` set to a fresh UUID, in a scratch directory, with
    `--settings={"trustedWorkspaces":[dir]}`.
  - Use the research probe tools (`tools/ptydrive.py`, `tools/agystream.py`) at full frame
    length.
  - Record one plain turn and one turn that waits on a command permission (`curl -s -o
    page.html https://example.com`).
  - Scrub tokens, emails, and machine paths before committing.
- [ ] Write the decoder tests, one each:
  - `@spec AGENT-6.208 … history steps become user, agent, command, and tool rows` (exact kinds
    and text from `steps-history.json`).
  - `@spec AGENT-6.209 … a generating planner step shows as an incomplete agent row and
    completes when DONE`.
  - `@spec AGENT-6.210 … a WAITING permission step opens an answerable request; runCommand and
    filePermission open with canAnswerInChat false`.
  - `@spec AGENT-6.211 … unknown step types and fields are ignored`.
  - Decision mapping per the spec table: `accept` → `allow: true, scope:
    PERMISSION_SCOPE_ONCE`; `acceptForSession` → `PERMISSION_SCOPE_CONVERSATION`;
    `decline`/`cancel` → `allow: false`.
- [ ] Run: FAIL. Implement. Run: PASS.
- [ ] Commit.

### Task 4: `AntigravityChatSession` backend

**Files:**
- Create: `Sources/GrafttyKit/AgentChat/Antigravity/AntigravityChatSession.swift`
- Test: `Tests/GrafttyKitTests/AgentChat/AntigravityChatSessionTests.swift`, with a
  `FakeAntigravityRPC` that replays the fixtures

**Interfaces:**
- Consumes: `AntigravityRPC` (Task 2), `AntigravityChatDecoder` (Task 3),
  `AgentChatBroadcaster` (Task 1).
- Produces: `actor AntigravityChatSession: AgentChatBackend`, with
  `init(binding: AgentChatBinding, conversationID: String, rpc: any AntigravityRPC)`.

Steps:

- [ ] Tests:
  - `@spec AGENT-6.212 … opening Chat loads history via GetCascadeTrajectorySteps and follows
    StreamAgentStateUpdates`. Updates that arrive before history loads are merged, not lost.
  - `@spec AGENT-6.213 … submit while idle calls SendUserCascadeMessage with
    clientMessageId = submissionID; busy rejects; a repeat ID returns the earlier result`.
  - `@spec AGENT-6.214 … answering a permission request calls HandleCascadeUserInteraction
    with the step index; a request already resolved returns false`.
  - `@spec AGENT-6.215 … when the stream ends the conversation ends with The agent exited.`
  - A `USER_INPUT` row that follows an accepted submit carries its `submissionID`.
- [ ] Run: FAIL. Implement. Run: PASS.
- [ ] Commit.

### Task 5: Offer and resolve Antigravity Chat

**Files:**
- Modify: `Sources/GrafttyKit/AgentChat/AgentChatHost.swift` (`offers`, `resolve`, the default
  `Connect` for `.antigravity`)
- Modify: `Sources/GrafttyKit/AgentChat/AgentChatService.swift` (read the presence record
  transport)
- Test: `AgentChatHostTests`, `AgentChatServiceTests`

**Interfaces:**
- Consumes: `TeamPresenceRecord.transport == .antigravity(port:conversationID:tokenPath:)`
  through the presence reader `AgentChatService` is given. Add an init parameter
  `presenceRecords: @Sendable () -> [TeamPresenceRecord]`, and wire it in
  `Sources/Graftty/App/AppServices.swift` the same way `NativeTeamDelivery` gets its records.
- Produces:
  - `AgentChatHost.resolve(agent:target:)`, which replaces the Codex-only resolver.
  - The `ProviderTarget` enum: `.codex(record:running:)`,
    `.antigravity(transport:matchesConversation:)`, `.claude(ClaudeChatTarget?)`.

Steps:

- [ ] Tests:
  - `@spec AGENT-6.216 … an Antigravity agent with a live server for its conversation offers
    Chat; one whose conversation differs reports that it switched conversations; one with no
    server reports not connected`.
  - Existing Codex resolve tests still pass.
- [ ] Run: FAIL. Implement. Run: PASS.
- [ ] Manual check: Graftty dev build (per memory `project_isolated_dev_instance_recipe`) with a
  sandbox `agy` tab. Open Chat, send, and approve a curl.
- [ ] Run `scripts/generate-specs.py`. Commit.

## Slice 3: Claude

### Task 6: Wire additions and feature negotiation

**Files:**
- Modify: `Sources/GrafttyProtocol/AgentChat.swift`
- Modify: `Sources/GrafttyHostAgent/SSH/Channels/AgentChatChannelHandler.swift`
- Modify: `Sources/GrafttyRemoteClient/Remote/SSH/Channels/AgentChatChannelClient.swift`
- Modify: `Sources/GrafttyKit/AgentChat/AgentChatService.swift` (thread `features` through)
- Test: `Tests/GrafttyProtocolTests/AgentChatTranscriptTests.swift`,
  `Tests/GrafttyTests/Remote/SSH/AgentChatChannelHandlerTests.swift`

**Interfaces:**
- Produces:
  - `AgentChatSnapshot.terminalDraft: String?`
  - `AgentChatEvent.terminalDraft(String?)`; the reducer sets the snapshot field.
  - `AgentChatSubmission.expectedDraft: String?`
  - `AgentChatPendingRequest.decisions: [AgentChatDecision]?`
  - `AgentChatRejection.draftChanged`
  - `AgentChatClientMessage.open(worktreePath:agentID:features:[String]?)`, where
    `"terminalDraft"` maps to `AgentChatFeatures.terminalDraft`.
  - `AgentChatConnection.open` gains a `features` parameter, and the in-process Mac connection
    always passes `.terminalDraft`.
  - The client sends `["terminalDraft"]`.

Steps:

- [ ] Tests:
  - `@spec AGENT-6.217 … a viewer that does not advertise terminalDraft never receives
    terminal draft events and receives busy in place of draftChanged`
    (`legacyViewerNeverReceivesTerminalDraft`).
  - Decode an old-format `open` (no `features`) and old snapshot/submission/request JSON.
  - The reducer applies `.terminalDraft`.
- [ ] Run: FAIL. Implement. Run: PASS, including the existing channel tests.
- [ ] Commit.

### Task 7: Claude transcript decoder and tail

**Files:**
- Create: `Sources/GrafttyKit/AgentChat/Claude/ClaudeTranscriptDecoder.swift`
- Create: `Sources/GrafttyKit/AgentChat/Claude/ClaudeTranscriptTail.swift`
- Create: `Tests/GrafttyKitTests/AgentChat/Fixtures/claude/transcript.jsonl` (synthetic, built
  from the shapes in the spec; no real transcript content)
- Test: `Tests/GrafttyKitTests/AgentChat/ClaudeTranscriptTests.swift`

**Interfaces:**
- Produces:
  - `struct ClaudeTranscriptDecoder` with `mutating func decode(line: Data) -> [AgentChatEvent]`.
    It is stateful: it tracks the current turn ID, and `tool_use.id` → item ID for result
    completion.
  - `var openToolUses: [(id: String, name: String, summary: String)]` (unanswered `tool_use`s,
    used by Task 11's derived requests).
  - `final class ClaudeTranscriptTail` with
    `init(url: URL, startOffset: UInt64 = 0)`,
    `func readAvailable() throws -> [Data]` (complete lines only; a partial trailing line is
    held), and `var offset: UInt64`.

Steps:

- [ ] Tests, using the row table from spec §3 "History and live rows":
  - `@spec AGENT-6.218 … a real user prompt becomes a user row, and meta, sidechain,
    attachment, and bookkeeping rows are skipped`.
  - `@spec AGENT-6.219 … Bash tool_use becomes a command row completed by its tool_result with
    the output tail`: is_error recorded, output capped at 8,000 characters.
  - `@spec AGENT-6.220 … Edit/Write become file-change rows and other tools become tool rows`.
  - `@spec AGENT-6.221 … a cross-session wrapper shows as a notice from the sender`.
  - `@spec AGENT-6.222 … a line written in two pieces is decoded once`: the tail test, with a
    partial-line append, then completion.
  - An unparseable line is skipped.
- [ ] Run: FAIL. Implement. Run: PASS.
- [ ] Commit.

### Task 8: Claude session status reader

**Files:**
- Create: `Sources/GrafttyKit/AgentChat/Claude/ClaudeSessionStatus.swift`
- Test: `Tests/GrafttyKitTests/AgentChat/ClaudeSessionStatusTests.swift`

**Interfaces:**
- Produces:

```swift
struct ClaudeSessionStatus: Equatable {
    let pid: Int32
    let sessionID: String
    let status: Status  // idle | busy | waiting | unknown
}
```

  - `static func find(sessionID: String, in directory: URL, isAlive: (Int32) -> Bool) -> ClaudeSessionStatus?`
    scans `*.json` (not `.key`).
  - `static func read(pid: Int32, in directory: URL) -> ClaudeSessionStatus?`.
  - The default directory is `~/.claude/sessions`. Reuse `ClaudePeerSessionRegistry`'s
    leading-object decoder if it fits; otherwise call it out in the commit.

Steps:

- [ ] Tests:
  - `@spec AGENT-6.223 … the Claude session file status maps idle, busy, and waiting to Chat
    turn states`.
  - A dead pid, or another session's file, is not found.
  - Extra fields are ignored.
- [ ] Run: FAIL. Implement. Run: PASS.
- [ ] Commit.

### Task 9: Claude input-box parser

**Files:**
- Create: `Sources/GrafttyKit/AgentChat/Claude/TerminalScreenRows.swift` (minimal VT row
  interpreter)
- Create: `Sources/GrafttyKit/AgentChat/Claude/ClaudeInputBoxParser.swift`
- Create: `Tests/GrafttyKitTests/AgentChat/Fixtures/claude/screens/*.vt`, captured with
  `zmx history --vt --screen` from a sandbox zmx session (`ZMX_DIR` under scratch):
  empty-placeholder, single-line, multi-line, word-wrapped-60col, hard-newline-short-lines,
  pasted-token, vim-normal, permission-dialog
- Test: `Tests/GrafttyKitTests/AgentChat/ClaudeInputBoxParserTests.swift`

**Interfaces:**
- Produces:
  - `struct TerminalScreenRows` with `init(vt: String)` and
    `rows: [[Cell]]`, where `Cell = (char: Character, faint: Bool)`. It handles SGR 0/2/22,
    CUF `ESC[nC`, CUP `ESC[r;cH`, CR, LF, and EL, and ignores other sequences.
  - `enum ClaudeInputBox: Equatable { case empty, draft(String), unreadable, opaque }`
  - `enum ClaudeInputBoxParser { static func parse(_ rows: TerminalScreenRows) -> (box: ClaudeInputBox, insertMode: Bool) }`
  - The soft-wrap rule (spec): join with one space if
    `prev.count + 1 + firstWord(next).count > ruleWidth - 2`, otherwise join with `"\n"`.

Steps:

- [ ] Capture the fixtures. Clean up with `zmx kill` on the scratch `ZMX_DIR`.
- [ ] Tests, one per fixture, under `@spec AGENT-6.224: When reading the Claude input box, the
  application shall treat faint placeholder text as empty, rejoin soft-wrapped lines, keep
  typed newlines, and report pasted-content tokens as opaque and missing boxes as unreadable.`
- [ ] Run: FAIL. Implement. Run: PASS.
- [ ] Commit.

### Task 10: Chat permission handoff (control socket, registry, hook)

**Files:**
- Modify: `Sources/GrafttyKit/Notification/NotificationMessage.swift` (3 messages, plus a
  response case)
- Create: `Sources/GrafttyKit/AgentChat/Claude/ClaudeChatPermissionRegistry.swift`
- Modify: `Sources/GrafttyKit/Notification/ControlRequestCore.swift` (route to the registry off
  the main actor; return `.unsupported` when no registry is installed)
- Modify: `Sources/GrafttyCLI/Team.swift` (event `chat-permission`)
- Modify: `Sources/GrafttyKit/Teams/TeamHookEvent` (wherever events are declared)
- Modify: `Sources/GrafttyKit/AgentPlugins/claude/plugins/graftty/hooks/hooks.json` (second
  `PermissionRequest` entry, `timeout: 600`)
- Test: `Tests/GrafttyKitTests/AgentChat/ClaudeChatPermissionRegistryTests.swift`, plus a CLI
  hook test beside the existing `TeamHook` tests

**Interfaces:**
- Produces:
  - Messages:
    - `NotificationMessage.chatPermissionRegister(ChatPermissionRequest)`, where the request
      holds `requestID`, `secret`, `sessionID`, `paneSessionName?`, `toolName`, `toolInput`,
      and `hookPID`.
    - `.chatPermissionPoll(requestID:secret:)`
    - `.chatPermissionWithdraw(requestID:secret:)`
    - `ResponseMessage.chatPermission(ChatPermissionState)`, with `ChatPermissionState`
      = `.unsupported | .pending | .allow | .deny(message: String) | .gone`.
  - `actor ClaudeChatPermissionRegistry`, methods:
    - `register(_:)`, `poll(requestID:secret:)`, `withdraw(requestID:secret:)`;
    - `pending(sessionID:) -> [ChatPermissionRequest]`;
    - `decide(requestID:decision:) -> Bool`;
    - `changes() -> AsyncStream<Void>`.
  - Behavior:
    - A wrong secret returns `.gone` and changes nothing.
    - Requests whose `hookPID` is dead are pruned (an injected `isAlive`).
  - Decisions map `accept` or `acceptForSession` → `.allow`, and `decline` or `cancel` →
    `.deny("Declined from Graftty Chat.")`.
  - CLI hook output on allow:
    `{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow"}}}`.
    On deny, the same with `"behavior":"deny","message":…`.

Steps:

- [ ] Tests:
  - `@spec AGENT-6.225: When a Claude permission request is registered, the host shall release
    a Chat decision only to a poll carrying the same secret.`
  - `@spec AGENT-6.226: When the Chat permission hook runs on a host without Chat, or with hooks
    disabled, the hook shall exit 0 at once with no output.`
  - `@spec AGENT-6.227: When the terminal answers first and the hook is cancelled, the host
    shall drop the request.` Withdraw and pid-death cases.
  - The hook prints the exact allow and deny JSON above, and nothing on `gone` or timeout.
- [ ] Run: FAIL. Implement. The CLI generates the secret with `SecRandomCopyBytes` (or
  `/dev/urandom` on Linux), installs SIGTERM/SIGINT handlers that withdraw and exit 0, and polls
  every 500 ms.
- [ ] Run: PASS.
- [ ] Commit.

### Task 11: `ClaudeChatSession` backend

**Files:**
- Create: `Sources/GrafttyKit/AgentChat/Claude/ClaudeChatSession.swift`
- Create: `Sources/GrafttyKit/AgentChat/Claude/ClaudePaneIO.swift`
- Test: `Tests/GrafttyKitTests/AgentChat/ClaudeChatSessionTests.swift`, with fakes for pane I/O,
  status, clock, and registry

**Interfaces:**
- Consumes: Tasks 1, 6, 7, 8, 9, and 10.
- Produces:
  - `struct ClaudeChatTarget: Equatable`, fields: `sessionID`, `transcriptURL`,
    `sessionsDirectory`, `paneSessionName`, `pid`.
  - `struct ClaudePaneIO: Sendable`:
    - `var readScreen: @Sendable () async throws -> String` (the VT text);
    - `var send: @Sendable (String) async throws -> Void`.
    - Production (macOS) runs `ZmxRunner` with `["history", name, "--vt", "--screen"]` and
      `ZmxLauncher.send(sessionName:text:)` off the main actor.
  - `actor ClaudeChatSession: AgentChatBackend`, with
    `init(binding:, target:, pane: ClaudePaneIO, registry: ClaudeChatPermissionRegistry, clock: any Clock<Duration> = .continuous, isAlive: …)`.
  - A 1 s tick drives the status, mirroring, and request reconciliation. Transcript appends are
    tailed each tick; a file-system event may wake it early.

Steps:

- [ ] Tests, one `@spec` each:
  - `AGENT-6.228 … history and appended transcript rows appear in Chat`.
  - `AGENT-6.229 … a pid exit ends Chat; a different sessionId in the status file ends it as
    switched conversations`.
  - `AGENT-6.230 … while waiting, a registered request shows as answerable with accept and
    decline only; without one, the last unanswered tool_use shows as Answer in the terminal`.
    Also `requestResolvesWhenWaitingEnds`.
  - `AGENT-6.231 … while idle with a draft-capable viewer, the terminal draft is mirrored,
    unreadable and opaque boxes mirror as nil`.
  - `AGENT-6.232: When a Chat message is submitted to an idle Claude tab, the application shall
    clear the terminal draft with Ctrl-E, Ctrl-U, Backspace passes, paste the text in one
    bracketed paste, then send Return as a separate write.` Assert the exact sends:
    `"\u{05}\u{15}\u{7F}"` × n, then `"\u{1B}[200~text\u{1B}[201~"`, then `"\r"`.
  - `draftChangedRejectsWithoutTyping`: no `send` calls.
  - `submitAbortsWhenStatusLeavesIdleMidClear`: no paste.
  - Rejects for a leading `/` or `!`.
  - ESC is stripped from the text.
  - `.accepted` only after the box is empty and the status leaves idle; otherwise
    `.uncertain`.
  - The first new user row gets the `submissionID`.
- [ ] Run: FAIL. Implement. Run: PASS.
- [ ] Commit.

### Task 12: Resolve Claude, wire the host, and mirror the draft in the composer

**Files:**
- Modify: `Sources/GrafttyKit/AgentChat/AgentChatHost.swift` (`offers` for `.claude`, Connect
  for `.claude`)
- Modify: `Sources/GrafttyKit/AgentChat/AgentChatService.swift` (resolve the transcript URL,
  status, and pane session name)
- Modify: `Sources/Graftty/App/AppServices.swift` (inject the registry, the zmx launcher, and
  the presence records)
- Modify: `Sources/Graftty/App/SocketRequestRouter.swift` (or wherever `ControlRequestCore`
  gets dependencies) to install the registry
- Modify: `Sources/GrafttyCommandUI/AgentChat/AgentChatModel.swift` and `AgentChatView.swift`
  (composer follows `terminalDraft`, the hint, `.draftChanged` copy). Mobile shares the model:
  check `Sources/GrafttyMobileKit/UI/MobileAgentChatView.swift`
- Test: `AgentChatServiceTests`, `Tests/GrafttyCommandUITests/AgentChatModelTests.swift`

**Interfaces:**
- Consumes: Task 11's `ClaudeChatTarget` and `ClaudeChatSession`; Task 6's wire fields.
- Produces:
  - `AgentChatModel` gains:
    - `private var mirroredBase: String?` (the mirrored value the draft started from);
    - `public private(set) var terminalDraftDiverged: Bool`.
  - The model sends `expectedDraft: mirroredBase`.
  - Rejection copy for `.draftChanged`: "The terminal draft changed. Review and send again."
  - Copy for a leading `/` or `!`: "Slash commands and shell mode aren't supported from Chat."
    This is a client-side check, before sending.

Steps:

- [ ] Tests:
  - `@spec AGENT-6.233 … an untouched composer follows the terminal draft; an edited one keeps
    its text and flags divergence`.
  - `@spec AGENT-6.234 … a Claude agent with a live session file and transcript offers Chat;
    without them Chat reports not connected` (AgentChatServiceTests, with a temporary
    directory).
  - `WorkspaceChatSwitchTests` / `AgentChatSwitchTests`: the switch shows for running Claude
    and Antigravity agents.
- [ ] Run: FAIL. Implement. Run: PASS.
- [ ] Manual check: dev Graftty instance, Claude tab. Run:
  1. Type a draft in the terminal and watch it appear in Chat.
  2. Send from Chat, and see the terminal box clear and the prompt submit.
  3. Trigger a Bash approval in manual mode and approve it from Chat.
  4. Approve another from the terminal first, and see Chat's request disappear.
  5. Repeat steps 2 and 3 from the iOS simulator.
- [ ] Run `scripts/generate-specs.py`. Commit.

### Task 13: Branch verification

- [ ] Run `scripts/swiftpm test --filter "AgentChat|CodexChat|Antigravity|Claude|ConnectEnvelope|TeamHook"`.
  All must pass. Grep each new spec test's own pass line (per memory
  `feedback_confirm_specific_test_pass_line`).
- [ ] Run `scripts/generate-specs.py --check` and `scripts/check-linux-test-allowlist.py`.
- [ ] Build iOS per memory `project_ci_swift_older_than_local` (the simulator compile command),
  because `swift test` doesn't compile UIKit-guarded mobile code.
- [ ] Run `/code-review xhigh --fix` before opening the PR (AGENTS.md).
