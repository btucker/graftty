# Agent Chat Mid-Turn Steering, Host Queue, Interrupt, and Live Visual Progress Skill

Date: 2026-12-08. Worktree: `UX-of-chat-UI`. Milestone: **M2** (shipped first ahead of M1 density/speed and M3 docked Preview/Changes split).

## Intent

Today, Agent Chat locks the composer whenever an agent turn is active (`turnState == .active`) and rejects mid-turn messages across Codex, Antigravity, and Claude. Users cannot redirect an agent that starts heading down the wrong path, cannot queue a follow-up thought without waiting for the turn to finish, and cannot stop a runaway turn without leaving Chat for Terminal.

At the same time, Graftty's native `graftty preview` already live-reloads HTML files in place. Updating Graftty's bundled preview skill so agents maintain a live visual progress board tailored to the task lets the user follow the architecture and build coming to life visually instead of reading raw tool logs.

**Success:** on Mac, iPhone, and iPad (local and paired remote hosts), while a Codex, Antigravity, or Claude turn is active:

1. The composer stays open and responsive — never disabled while working.
2. Pressing `Enter` (or tapping **Send now**) immediately redirects the active turn (`Sent while working`) across providers without waiting for turn completion.
3. Pressing `⌥Enter` (or tapping **Queue**) appends a follow-up to a **host-synced queue** visible on Mac and Mobile; items can be edited (`↑`), promoted to **Send now**, or cancelled (`×`), and auto-drain when the turn returns to `.idle`.
4. Pressing `Esc` (when composer is empty) or tapping **Stop** soft-interrupts the active turn without tearing down the conversation.
5. Bundled Graftty skills instruct agents building non-trivial features or architectures to create and live-update a task-appropriate visual progress HTML via `graftty preview`.

## Scope & Architecture

### 1. Wire Protocol & Version Skew (`Sources/GrafttyProtocol/AgentChat.swift`)

Preserve full backward compatibility with older Mac hosts and Mobile clients via feature negotiation (`AgentChatFeatures`):

- Add `AgentChatFeatures.midTurnSteering = AgentChatFeatures(rawValue: 1 << 1)` with wire name `"midTurnSteering"`.
- Add `public enum AgentChatSubmissionMode: String, Codable, Sendable { case steer, queue }`.
- Add optional `public let mode: AgentChatSubmissionMode?` to `AgentChatSubmission` (defaults to `nil`).
  - `nil` preserves legacy idle-only semantics for older viewers.
  - `.steer` starts a turn when `.idle` or steers the active turn when `.active`.
  - `.queue` appends to the host-owned queue when `.active` (or submits immediately when `.idle` and the queue is empty).
- Add optional `public var isSteer: Bool?` to `AgentChatItem` (set `true` on user items injected mid-turn so Chat renders the `Sent while working` cue; omitted/nil for normal user prompts).
- Add `public struct AgentChatQueuedMessage: Codable, Sendable, Equatable, Identifiable`:
  - `public var id: String { submissionID }`
  - `public let submissionID: String`
  - `public var text: String`
  - `public let createdAt: Date`
- Add optional `public var queuedMessages: [AgentChatQueuedMessage]?` to `AgentChatSnapshot` (set only for subscribers advertising `.midTurnSteering`; omitted/nil for older viewers).
- Add `AgentChatEvent.queuedMessages([AgentChatQueuedMessage])` — emitted ONLY to subscribers with `.midTurnSteering` (same gating pattern as `.terminalDraft`).
- Add `AgentChatClientMessage` cases:
  - `.cancelQueued(binding: AgentChatBinding, submissionID: String)`
  - `.promoteQueued(binding: AgentChatBinding, submissionID: String)`
  - `.editQueued(binding: AgentChatBinding, submissionID: String, text: String)`
  - `.interrupt(binding: AgentChatBinding)`
- Add `AgentChatServerMessage` cases:
  - `.queueUpdated(submissionID: String, accepted: Bool)`
  - `.interrupted(accepted: Bool)`
- Extend `AgentChatConnection` with closures (with safe defaults returning `false` so existing test/unavailable initializers stay clean):
  - `cancelQueued: @Sendable (AgentChatBinding, String) async -> Bool`
  - `promoteQueued: @Sendable (AgentChatBinding, String) async -> AgentChatSubmissionResult` (or `Bool` — prefer returning `AgentChatSubmissionResult` or `Bool` cleanly; if `Bool`, emit failure via notice or return `Bool` and let the updated snapshot reflect removal/acceptance. Using `Bool` on wire `.queueUpdated(submissionID:, accepted:)` keeps SSH framing symmetric with `.answer`!)
  - `editQueued: @Sendable (AgentChatBinding, String, String) async -> Bool`
  - `interrupt: @Sendable (AgentChatBinding) async -> Bool`
- Update `AgentChatTranscript.apply(_ event:)` to apply `.queuedMessages(let list)` by storing `snapshot.queuedMessages = list`, and on `.ended` clearing `snapshot.queuedMessages = nil` (or `[]`).

### 2. Host-Synced Queue & Auto-Drain (`Sources/GrafttyKit/AgentChat/`)

- Extend `AgentChatBroadcaster`:
  - Hold `private(set) var queuedMessages: [AgentChatQueuedMessage] = []` (mirrored into `transcript.snapshot.queuedMessages` for `.midTurnSteering` viewers; stripped to `nil` in `subscribe(features:)` when `!features.contains(.midTurnSteering)`).
  - Filter `.queuedMessages` in `delivers(_:to:)` behind `features.contains(.midTurnSteering)`.
  - Helpers: `enqueue(submissionID:text:)`, `cancelQueued(submissionID:)`, `editQueued(submissionID:text:)`, `popFirstQueued()`, `removeQueued(submissionID:)`, `clearQueue()` (on `finish`).
  - Track `steeredSubmissionIDs: Set<String>` so when the echoed `.user` item arrives for a steered submission, its `isSteer` is marked `true`.
- Extend `protocol AgentChatBackend: Actor`:
  - `func cancelQueued(submissionID: String) async -> Bool`
  - `func promoteQueued(submissionID: String, features: AgentChatFeatures) async -> Bool`
  - `func editQueued(submissionID: String, text: String) async -> Bool`
  - `func interrupt() async -> Bool`
- Auto-drain rule (shared across all three backends):
  - Whenever `turnState` transitions to `.idle`, `requests.isEmpty`, `!feed.isEnded`, and a queued message exists, pop the head queued message and submit it once (idempotent via its `submissionID`). Never drain while `.waitingOnRequest` or while another submission is in flight.
  - If a drained message is rejected with `.draftChanged` (Claude), keep it at the head of the queue (do not silently drop it!) until the user acts or retries.

### 3. Provider Backends (Codex, Antigravity, Claude)

#### A. Codex (`Sources/GrafttyKit/AgentChat/CodexChatSession.swift` & `CodexChatDecoder.swift`)
- Track `activeTurnID: String?`:
  - Populate from `thread/resume` (`turns.last` where `status == "inProgress"` → `id`).
  - Update on `turn/started` (`params["turn"]["id"]` or `params["turnId"]`) and clear on `turn/completed`.
  - Also capture `turn.id` from `turn/start` RPC result if present.
- `submit(_ submission:, features:)`:
  - If `submission.mode == .queue`: if `turnState == .active` (or `!queuedMessages.isEmpty` or `turnState == .waitingOnRequest`), enqueue into `feed` and return `.accepted`. If `.idle` and queue empty, run `turn/start`.
  - If `submission.mode == .steer` and `turnState == .active`:
    - If `activeTurnID` is known, call `turn/steer` with `["threadId": threadID, "expectedTurnId": activeTurnID, "input": CodexChatDecoder.input(text: text, skills: skills)]` (marking `submissionID` as steered).
    - If `turn/steer` returns a JSON-RPC error (e.g., turn completed between state observation and RPC), re-check state and retry once with `turn/start` if now idle (or enqueue if still transitioning).
    - If `activeTurnID == nil` while `.active`, enqueue into host queue so the message is never lost, and drain immediately on `.idle`.
  - Legacy `submission.mode == nil`: preserve existing `.rejected(.busy)` when `turnState != .idle`.
- `interrupt()`:
  - Require `turnState == .active` and `activeTurnID != nil`.
  - Call `turn/interrupt` with `["threadId": threadID, "turnId": activeTurnID]`; return `true` on RPC success, `false` otherwise.

#### B. Antigravity (`Sources/GrafttyKit/AgentChat/Antigravity/AntigravityChatSession.swift`)
- `submit(_ submission:, features:)`:
  - If `submission.mode == .queue`: when `turnState != .idle` or queue non-empty, enqueue in `feed` and return `.accepted`; otherwise call `SendUserCascadeMessage`.
  - If `submission.mode == .steer` and `turnState == .active`:
    - Call `SendUserCascadeMessage` with `["cascadeId": conversationID, "items": [["text": submission.text]], "clientMessageId": submission.submissionID]` (marking `submissionID` as steered).
    - If `AntigravityAgentClientError.http` refuses the mid-run call (server busy / conflict), fall back cleanly to enqueueing in `feed` and return `.accepted` so the user's redirect is preserved and delivered automatically as soon as the cascade settles.
  - Legacy `submission.mode == nil`: preserve existing `AGENT-6.213` behavior (reject `.busy` when active) — update `AGENT-6.213` if needed or add new spec `AGENT-6.251` for explicit `.steer`/`.queue` modes so backward compatibility is explicit!
- `interrupt()`:
  - Require `turnState == .active` (or `.waitingOnRequest`).
  - Call `CancelCascadeInvocation` with `["cascadeId": conversationID]`; return `true` on success, `false` on error.

#### C. Claude Code (`Sources/GrafttyKit/AgentChat/Claude/ClaudeChatSession.swift`)
- Preserve the hard safety invariant: **never type into a Claude permission dialog (`status == .waiting`) or an unreadable input box**.
- `submit(_ submission:, features:)`:
  - Reject slash (`/`) and shell (`!`) commands as `.unavailable` (existing invariant).
  - If `submission.mode == .queue`: when `status != .idle` or queue non-empty, enqueue in `feed` and return `.accepted`.
  - If `submission.mode == .steer` and `status == .busy`:
    - Inspect the pane screen via `readDraft()` (`ClaudeInputBoxParser.parse(vt:)`).
    - If `readDraft()` returns `nil` (box is `.unreadable` or `.opaque` — e.g. a modal or overlay is active), do **not** type into the pane; fall back cleanly to enqueueing in `feed` and return `.accepted` so it drains as soon as Claude goes `.idle`!
    - If `readDraft()` succeeds and matches `submission.expectedDraft ?? ""`: run the verified safe paste sequence (clear if non-empty, bracketed paste, `pasteLanded(text)`, `\r`, confirm `readDraft() == ""` or new user transcript row), mark `submissionID` as steered, and return `.accepted`.
    - If `readDraft()` diverged from `expectedDraft`, emit `.terminalDraft(draft)` and return `.rejected(.draftChanged)`.
  - If `submission.mode == .steer` and `status == .waiting`: do **not** type into the dialog; enqueue in `feed` so it delivers once the dialog resolves and turn completes (or returns `.accepted` as queued).
  - Legacy `submission.mode == nil`: keep `.rejected(.busy)` while not `.idle`.
- `interrupt()`:
  - Only when `currentStatus()?.status == .busy` (NEVER when `.waiting` on a permission dialog, where ESC might decline/interact unexpectedly without intent, or when `.idle`).
  - Send `\u{1B}` (ESC) to the pane via `pane.send("\u{1B}")`; return `true` on write success.
- Auto-drain in `tick()` / `apply(_:)`: when `status` becomes `.idle` and `requests.isEmpty` and `!isSubmitting`, drain the first queued message via the normal safe idle paste flow.

### 4. Host & Remote SSH Plumbing

- `AgentChatHost` (`Sources/GrafttyKit/AgentChat/AgentChatHost.swift`):
  - Add `cancelQueued`, `promoteQueued`, `editQueued`, `interrupt` methods gated by `session(for: binding, current: current)`.
- `AgentChatService` (`Sources/GrafttyKit/AgentChat/AgentChatService.swift`) & Mac `WorkspaceContentView` / `RemoteWorkspaceContentView`:
  - Wire the 4 new `AgentChatConnection` closures and advertise `[.terminalDraft, .midTurnSteering]` on local and remote open!
- `AgentChatChannelHandler` (`Sources/GrafttyHostAgent/SSH/Channels/AgentChatChannelHandler.swift`):
  - Handle `.cancelQueued`, `.promoteQueued`, `.editQueued`, `.interrupt` and reply with `.queueUpdated` / `.interrupted`.
- `AgentChatChannelClient` (`Sources/GrafttyRemoteClient/Remote/SSH/Channels/AgentChatChannelClient.swift`):
  - Advertise `AgentChatFeatures([.terminalDraft, .midTurnSteering]).names` in `.open(...)`.
  - Add `cancelQueued`, `promoteQueued`, `editQueued`, `interrupt` request/reply methods and wire them into `AgentChatConnection.following(...)`.

### 5. UI & Model (`Sources/GrafttyCommandUI/AgentChat/` — Shared Mac & GrafttyMobile)

- `AgentChatModel`:
  - Update `canSend`: allow sending whenever `snapshot.endedReason == nil && !isSending && !trimmedDraft.isEmpty` (no longer gated on `snapshot.turnState == .idle`!).
  - Add `var isTurnActive: Bool { snapshot?.turnState == .active }`.
  - Add `var queuedMessages: [AgentChatQueuedMessage] { snapshot?.queuedMessages ?? [] }`.
  - Add `var isInterrupting = false`.
  - Add `func send(mode: AgentChatSubmissionMode? = nil) async`:
    - Default mode when `mode == nil`: `.steer` (so `Enter` sends when idle OR steers when active).
    - **Optimistic clearing:** Clear the sent prefix from `draft` immediately (0ms UI responsiveness) while holding a rollback copy if `.rejected(...)` occurs (restoring draft cleanly if user hasn't typed new text!).
  - Add `func queue() async` (calls `send(mode: .queue)`).
  - Add `func cancelQueued(_ id: String) async`.
  - Add `func promoteQueued(_ id: String) async`.
  - Add `func editQueued(_ id: String) async` (pulls `message.text` into `draft` and cancels it from the host queue — or if `draft` is empty and user presses Up Arrow, pulls the **last** queued message into `draft` and removes it from the queue!).
  - Add `func interrupt() async`.
- `AgentChatView`:
  - Remove the `"Working — you can send once this turn finishes."` lock message!
  - While `turnState == .active`:
    - Show a compact **Live Status Strip** directly above the composer: subtle active pulse + current step label (or `"Working…"`) + **`Stop`** button (`accessibilityLabel("Stop turn")`).
    - Show the **Pending Queue Tray** when `!model.queuedMessages.isEmpty`: compact 1-line rows showing each queued message with **`Send now`** (promote), **`Edit`** (`↑`), and **`×`** (cancel).
    - Composer primary action adapts cleanly (never using the word `"steer"` in user-facing UI):
      - When `turnState == .idle`: standard Send button (`↑`).
      - When `turnState == .active`: amber/accent **`Send now`** button (`↵`) + compact **`Queue`** button (`⌥↵`).
    - Hardware keyboard handling in `handle(_ press:)`:
      - `Enter` (no Shift, no Option): `send(mode: .steer)`.
      - `Option+Enter` (`⌥↵`): `queue()`.
      - `Up Arrow` when `draft.isEmpty` and `!model.queuedMessages.isEmpty` and slash menu closed: pull last queued message into `draft` for editing (preserving any existing draft on button recall)!
      - `Escape` when slash menu closed, `draft.isEmpty`, and `turnState == .active`: `interrupt()`.
- `AgentChatTranscriptView`:
  - When `item.kind == .user` and `item.isSteer == true`, render a subtle warm-accent left border and quiet `"Sent while working"` label above the message so mid-turn redirects stand out cleanly in history.

### 6. Live Visual Progress Skill Guidance

Update the single-source `graftty-preview` skill (`Sources/GrafttyKit/AgentPlugins/codex/plugins/graftty/skills/graftty-preview/SKILL.md`, symlinked by `claude/.../graftty-preview/SKILL.md`) and `Sources/GrafttyKit/Teams/TeamHookRenderer.swift`:

- Add a dedicated **"Live visual progress while building"** section to `graftty-preview/SKILL.md`:
  - When building a multi-step feature, architecture, refactor, or UI, create a self-contained HTML **visual progress view** early and open it with `graftty preview` so the user can follow along visually as the system comes to life.
  - Tailor the visual representation to the task (for example: an architecture/data-flow diagram whose modules transition from planned → building → verified, a state-machine or protocol coverage view, or live UI component previews — focusing on what is being built rather than raw tool-call lists).
  - Save updates to the **same HTML file** at meaningful milestones; Graftty's in-place live reload refreshes the preview automatically without creating duplicate snapshots.
- Add a brief sentence in `TeamHookRenderer.swift` reinforcing live visual progress previews during multi-step builds.
- Keep `AgentPluginInstallerTests` passing and add an `@spec` test verifying the new visual-progress guidance is bundled for both providers.

---

## EARS `@spec` Requirements to Implement (TDD)

Promote/write each `@spec` as a Swift Testing `@Test` (Linux-compatible in `GrafttyKitTests` / `GrafttyProtocolTests` / `GrafttyCommandUITests` — never add to `linuxPendingKitTests`!), implement, and regenerate `SPECS.md` via `scripts/generate-specs.py`:

- **AGENT-6.247** When a viewer without the `midTurnSteering` feature attaches to Agent Chat, the application shall omit queued messages from snapshots and skip queued-message update events.
- **AGENT-6.248** When a viewer submits a queued message while a turn is active, the host shall store it in the shared session queue, broadcast the updated queue to every `midTurnSteering` viewer, and automatically submit the head queued message once the turn returns to idle with no pending requests.
- **AGENT-6.249** When a viewer cancels, edits, or promotes a queued Chat message, the host shall update the shared queue for all viewers and, on promotion, immediately submit that message as a mid-turn steer.
- **AGENT-6.250** When a viewer sends a mid-turn steer to an active Codex Chat tab, the application shall send `turn/steer` with the active turn's `expectedTurnId`, retry once with `turn/start` if the turn completed in flight, and send `turn/interrupt` on Stop.
- **AGENT-6.251** When a viewer sends a mid-turn steer to an active Antigravity Chat tab, the application shall call `SendUserCascadeMessage` (falling back to the host queue if refused while busy), and call `CancelCascadeInvocation` on Stop.
- **AGENT-6.252** When a viewer sends a mid-turn steer to a busy Claude Chat tab, the application shall paste and submit only if the session is busy (never waiting on a dialog) and the terminal input box is readable and matches the expected draft, otherwise enqueueing safely until idle; Stop shall send Escape only while busy.
- **AGENT-6.253** While a Chat turn is active, `AgentChatModel` shall keep sending enabled, clear the draft optimistically on Send now or Queue (restoring it on rejection), pull the last queued message into an empty draft on edit, and mark echoed mid-turn steers for inline display.
- **AGENT-6.254** When Graftty prepares provider plugins, the bundled `graftty-preview` skill for both providers shall instruct agents to maintain a task-tailored, live-reloading HTML visual progress view during multi-step builds by updating the same previewed file as milestones land and showing how the architecture and plan evolved.

---

## Verification Plan

1. Write failing Swift Testing `@spec` tests first (RED) for `AGENT-6.247`–`AGENT-6.254` across:
   - `Tests/GrafttyProtocolTests/AgentChatTranscriptTests.swift`
   - `Tests/GrafttyKitTests/AgentChat/AgentChatBroadcasterTests.swift`
   - `Tests/GrafttyKitTests/AgentChat/AgentChatHostTests.swift`
   - `Tests/GrafttyKitTests/AgentChat/CodexChatSessionTests.swift`
   - `Tests/GrafttyKitTests/AgentChat/AntigravityChatSessionTests.swift`
   - `Tests/GrafttyKitTests/AgentChat/ClaudeChatSessionTests.swift`
   - `Tests/GrafttyTests/Remote/SSH/AgentChatChannelHandlerTests.swift`
   - `Tests/GrafttyRemoteClientTests/Remote/SSH/AgentChatChannelClientTests.swift`
   - `Tests/GrafttyCommandUITests/AgentChatModelTests.swift`
   - `Tests/GrafttyKitTests/Teams/AgentPluginInstallerTests.swift`
2. Implement minimum clean code to turn every test GREEN.
3. Run `scripts/swiftpm test` (must pass with zero regressions).
4. Run `scripts/generate-specs.py` and verify `scripts/generate-specs.py --check`.
5. Run `scripts/check-linux-test-allowlist.py`.
6. Update the live visual progress board (`docs/design-spikes/chat-mid-turn-steering/progress.html`) at each milestone so the user can watch the architecture come to life.
7. Run a final self-review / code-review pass before handing results back.
