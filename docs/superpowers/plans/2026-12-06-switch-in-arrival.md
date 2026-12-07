# Arrival: verified origin, reported revisions, evidence beside the ask — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** When the user switches into a worktree, the asking agent's card shows file evidence and, when verified, the user's own words from the turn that launched it; the Purpose block lists agent-reported revisions under "Since you've been gone".

**Architecture:** Host records the agent and turn on captured user input and binds a launch to the launcher's active user-started turn; agents report revisions per agent (stored like milestones) and attach files to asks; clients keep a per-device "where you left" time and render revisions, lineage, quotes and chips in the existing Purpose block, agent card and iPhone request banner.

**Tech Stack:** Swift 6, SwiftUI, Swift Testing, SwiftPM via `scripts/swiftpm`.

**Spec:** `docs/superpowers/specs/2026-12-06-switch-in-arrival-design.md`

## Global Constraints

- Public open-source repo: commit no private data, keys or downloaded papers.
- Every requirement is an `@spec` Swift Testing title in EARS form; no literal `\"` quotes in titles. New IDs: CONTEXT-106 onward, IOS-13.36 onward. Run `scripts/generate-specs.py` and commit `SPECS.md`.
- Build and test only through `scripts/swiftpm`; always run filtered (`scripts/swiftpm test --filter <Suite>`); the unfiltered suite hangs locally.
- New Codable fields are optional so older saved state and older hosts decode.
- Only text from parts whose source is `.user` may be rendered in the user style.
- Labels: "Since you've been gone", "You, to <launcher> · <time>", "Started by <launcher>". No internal words in copy (no "turn", "reported", "revision", "hop").
- Styling: no new type face or palette. Your words use the orange that already marks user input in `WorktreeHistoryContent` and the scrollback map, as a leading rule, in the body font. No pills, tags or badges on entries; no chip for PR checks (the Purpose block's PR badge already shows it).
- Limits: revisions ≤ 3 per update, subject 1–60, now/was 1–200, ≤ 32 retained per agent; ask files ≤ 4, each ≤ 200; launch words ≤ 2,000 characters, answered proposal ≤ 300; viaChain ≤ 8; short reply < 8 words; visit counts after 10 s or an action; pending departure commits after 120 s.
- Apply to Mac and GrafttyMobile; iOS code guarded by UIKit is only checked by iOS CI.

## Review Focus

1. A launch whose turn was started by a peer message or generated delivery must record no words (Task 2 test `peerStartedTurnRecordsNoWords`).
2. A mixed input with no retained parts must record no words, not its combined text (Task 2 test `mixedInputWithoutPartsFailsClosed`).
3. A stop between the user's input and the launch must clear the binding (Task 1 test `stopClearsActiveTurn`).
4. A revision-only context update must pass validation and persist even when the reporter is not the context owner (Task 4 tests).
5. Leaving and returning within two minutes must not move "where you left" (Task 6 test `quickReturnKeepsEarlierLeftAt`).

---

### Task 1: Record agent and session on inputs; track active user-started turns

**Files:**
- Modify: `Sources/GrafttyProtocol/WorktreeHistory.swift` (UserInput)
- Modify: `Sources/GrafttyKit/Model/WorktreeEntry.swift` (activeTurnInputs, recordUserInput)
- Modify: `Sources/Graftty/GrafttyApp.swift:941-960` and `Sources/GrafttyKit/Host/HostMaintenance.swift:150-175` (both ingestion sites, progress and stop)
- Test: `Tests/GrafttyKitTests/Teams/ActiveTurnInputTests.swift`

**Interfaces:**
- Produces: `UserInput.agentID: String?`, `UserInput.sessionID: String?` (optional, Codable, set via `func attributed(agentID: String?, sessionID: String?) -> UserInput`).
- Produces: `WorktreeEntry.activeTurnInputs: [String: UUID]?` and
  `mutating func recordTurnProgress(input: WorktreeHistory.UserInput?, agentID: String?, sessionID: String?, hookEvent: TeamHookEvent?)`,
  `mutating func recordTurnStop(agentID: String?)`,
  `func activeTurnInput(for nativeAgentID: String) -> WorktreeHistory.UserInput?`.
  Both ingestion sites call `recordTurnProgress` instead of bare `recordUserInput` for progress events, and `recordTurnStop` on stop events.

- [ ] **Step 1: Write failing tests** in `ActiveTurnInputTests` (`@Suite("@spec CONTEXT-106: When a user-prompt hook records input from the user for an agent, the host shall record that input's agent and session and mark it as that agent's active turn input until the agent stops or starts a turn not from the user.")`):
  - `userPromptFromUserSetsActiveTurn`: progress with `.userPromptSubmit`, agentID "claude-aaa", user text "fix it" → `activeTurnInput(for: "claude-aaa")?.text == "fix it"` and its `agentID == "claude-aaa"`.
  - `stopClearsActiveTurn`: then `recordTurnStop(agentID: "claude-aaa")` → nil.
  - `peerTurnClearsActiveTurn`: then a `.userPromptSubmit` whose input is a peer envelope (not `isFromUser`) → nil.
  - `transcriptInputDoesNotSetActiveTurn`: agentID nil → no entry.
  - `oldInputDecodesWithoutAgent`: JSON of a UserInput without the new keys decodes with nil `agentID`.
- [ ] **Step 2:** `scripts/swiftpm test --filter ActiveTurnInputTests` → FAIL (members missing).
- [ ] **Step 3: Implement** the fields and methods; `recordTurnProgress` records the input (attributed) and updates the map; persist the map with the entry.
- [ ] **Step 4:** rerun filter → PASS; also `--filter AttentionFileHandoffTests` → PASS.
- [ ] **Step 5: Commit** `feat(context): record agent on inputs and track user-started turns (CONTEXT-106)`.

### Task 2: Bind a launch to the launcher's user-started turn; keep it across restart

**Files:**
- Modify: `Sources/GrafttyKit/Teams/ManagedAgent.swift` (LaunchSource, restart/retry keep it)
- Modify: `Sources/GrafttyKit/Notification/ControlPlatform.swift` (drain hook), `Sources/GrafttyKit/Notification/AgentControl.swift:329-380` (bind)
- Modify: Mac platform conformance (`Sources/Graftty/App/AttentionHandoffDrain.swift` + the ControlPlatform conformer) and headless conformer
- Modify: `Sources/GrafttyProtocol/AgentSessionInfo.swift`, `Sources/GrafttyKit/Model/WorktreePanes+Projection.swift` (project)
- Test: `Tests/GrafttyKitTests/Teams/LaunchSourceTests.swift`

**Interfaces:**
- Consumes: Task 1 `activeTurnInput(for:)`.
- Produces (in GrafttyProtocol, so clients can use it): `public struct AgentLaunchSource: Codable, Sendable, Hashable { launcherName: String; launcherWorktreePath: String; launcherWorktreeName: String; launchedAt: Date; inputID: UUID?; inputAt: Date?; words: String?; wordsTruncated: Bool?; answeredProposal: String?; viaChain: [Hop]? }` with `struct Hop: Codable, Sendable, Hashable { name: String; worktreeName: String }`, and
  `static func userWords(from input: WorktreeHistory.UserInput) -> (text: String, truncated: Bool)?` (user parts joined with "\n…\n" between non-adjacent parts; `text` when `source == .user`; nil when mixed with no parts).
- Produces: `ManagedAgent.launchSource: AgentLaunchSource?` (set once), `AgentSessionInfo.launchSource: AgentLaunchSource?`.
- Produces: `ControlPlatform.drainAttentionHandoff()` with a default empty implementation; Mac and headless conformers consume pending handoff files synchronously through their existing apply path.

- [ ] **Step 1: Write failing tests** in `LaunchSourceTests`:
  - `@Test("@spec CONTEXT-107: When an agent launches another agent, the host shall apply pending handoff events first and record the launch source, including the launching turn's user-typed words only when that turn's active input is from the user.")` covering: user-started turn → `words == "keep it small"`, `launcherName` is the caller's name; `peerStartedTurnRecordsNoWords` → words nil, launcherName set; `mixedInputWithoutPartsFailsClosed` → words nil; short reply "yes, do that" with a prior `AgentResponse` "I'll add an upload channel" → `answeredProposal == "I'll add an upload channel"`; launcher with its own launchSource → `viaChain` lists it.
  - `@Test("@spec CONTEXT-108: The application shall keep an agent's launch source unchanged across restart, retry and resume.")`: set launchSource, `restartConversation()` → equal.
  - `userWordsKeepsOnlyUserParts`: parts [user "a", agent "b", user "c"] → "a\n…\nc".
  Use the existing AgentControl test harness (find the fixture used by agent-add tests under `Tests/GrafttyKitTests/Notification` or `Teams` and reuse it).
- [ ] **Step 2:** `scripts/swiftpm test --filter LaunchSourceTests` → FAIL.
- [ ] **Step 3: Implement**: in `AgentControl.add`, call `platform.drainAttentionHandoff()` first; after resolving `owner`/caller tree, build `AgentLaunchSource` (caller name: owner's name else caller worktree branch) and assign before saving; bound text lengths per Global Constraints. Project into `AgentSessionInfo`.
- [ ] **Step 4:** rerun filter → PASS; `--filter AgentControl` → PASS.
- [ ] **Step 5: Commit** `feat(agents): bind launches to the launcher's user-started turn (CONTEXT-107, CONTEXT-108)`.

### Task 3: Ask files in the context update

**Files:**
- Modify: `Sources/GrafttyProtocol/WorktreeContextUpdate.swift` (Request.files, validation, mapping to recap)
- Modify: `Sources/GrafttyProtocol/SidebarNavigation.swift` (AttentionRecap.files)
- Modify: `Sources/GrafttyCommandUI/SidebarWorktreeContext.swift` (`questionFiles: [String]`)
- Test: `Tests/GrafttyProtocolTests/AskFilesTests.swift`

**Interfaces:**
- Produces: `Request.files: [String]?`, `AttentionRecap.files: [String]?`, `SidebarWorktreeContext.questionFiles: [String]`.

- [ ] **Step 1: Failing tests** `@Suite("@spec CONTEXT-109: When an ask names files, the application shall accept at most four paths of at most 200 characters each and carry them with the question.")`: 4 files valid; 5 invalid; 201-char path invalid; files on a notice invalid; mapped recap carries files.
- [ ] **Step 2:** `scripts/swiftpm test --filter AskFilesTests` → FAIL.
- [ ] **Step 3: Implement** fields, validation and the mapping at `WorktreeContextUpdate.swift:84,103`.
- [ ] **Step 4:** rerun → PASS.
- [ ] **Step 5: Commit** `feat(context): let an ask name files (CONTEXT-109)`.

### Task 4: Reported revisions (protocol, host, skill)

**Files:**
- Modify: `Sources/GrafttyProtocol/WorktreeContextUpdate.swift` (Revision, validation, hasChanges)
- Modify: `Sources/GrafttyKit/Teams/ManagedAgent.swift` (revisions list, `recordRevisions`)
- Modify: `Sources/GrafttyKit/Notification/AppState+ControlAttention.swift:99-121` (record for any reporting agent, before the owner guard)
- Modify: `Sources/GrafttyProtocol/AgentSessionInfo.swift` + projection (`revisions`)
- Modify: `Sources/GrafttyKit/AgentPlugins/codex/plugins/graftty/skills/graftty/SKILL.md` (short "Revisions" section)
- Test: `Tests/GrafttyProtocolTests/ContextRevisionValidationTests.swift`, `Tests/GrafttyKitTests/Teams/ReportedRevisionTests.swift`

**Interfaces:**
- Produces: `public struct ContextRevision: Codable, Sendable, Hashable { enum Kind: String { case revise, extend }; kind; subject: String; now: String; was: String? }`; `WorktreeContextUpdate.revisions: [ContextRevision]?`.
- Produces: `public struct ReportedRevision: Codable, Sendable, Hashable, Identifiable { id: UUID; receiptID: UUID?; timestamp: Double; kind: ContextRevision.Kind; subject: String; now: String; was: String? }` (GrafttyProtocol); `ManagedAgent.revisions: [ReportedRevision]?`; `mutating func recordRevisions(_ revisions: [ContextRevision], receiptID: UUID?, at: Date)`; `AgentSessionInfo.revisions: [ReportedRevision]?`.

- [ ] **Step 1: Failing tests**:
  - `@Suite("@spec CONTEXT-110: When a context update carries revisions, the application shall accept at most three, each with a 1 to 60 character subject and 1 to 200 character now, require was for a revision and forbid it for an extension, and treat a revisions-only update as a change.")`: valid revise; revise without was invalid; extend with was invalid; 4 entries invalid; 61-char subject invalid; revisions-only `hasChanges == true` and `isValid == true`.
  - `@Suite("@spec CONTEXT-111: When an agent reports revisions, the host shall retain them on that agent with their time, keep the newest 32, and ignore a repeat with the same receipt, subject and now.")`: non-owner agent's revisions are stored on that agent; same receipt repeated → one entry; 40 reported → 32 newest kept.
- [ ] **Step 2:** run both filters → FAIL.
- [ ] **Step 3: Implement**; in `recordAgentRecap`, call `recordRevisions` inside the `if let agentIndex` block (any agent). Add to SKILL.md: send a `revise` when you reverse or narrow the plan, scope or a decision the user may know (with `was`); an `extend` when you add one; never for routine progress; example JSON `{"revisions":[{"kind":"revise","subject":"Mac drops","now":"Route through the upload channel","was":"Leave as they are"}]}`.
- [ ] **Step 4:** rerun → PASS; `--filter WorktreeContextUpdate` → PASS.
- [ ] **Step 5: Commit** `feat(context): agents report revisions and extensions (CONTEXT-110, CONTEXT-111)`.

### Task 5: Ask card and iPhone banner show file names and verified words

**Files:**
- Create: `Sources/GrafttyCommandUI/AgentAskEvidence.swift` (chips + quote view, shared by Mac card and iPhone banner)
- Modify: `Sources/GrafttyCommandUI/AgentCardRequest.swift`, `Sources/GrafttyCommandUI/SidebarWorktreeReport.swift` (`WorkspaceInputRequest`)
- Test: `Tests/GrafttyCommandUITests/AgentAskEvidenceTests.swift`

**Interfaces:**
- Consumes: `questionFiles` (Task 3), `AgentSessionInfo.launchSource` (Task 2), worktree PR badge rollup.
- Produces: `struct AgentAskEvidence { static func fileNames(_ files: [String]) -> [(name: String, path: String)]; static func quote(_ source: AgentLaunchSource?, now: Date) -> Quote? }` where `Quote { attribution: String; proposal: String?; words: String }` (attribution: "You, to <launcherName> · <short time>"), and a SwiftUI `AgentAskEvidenceView`.

- [ ] **Step 1: Failing tests** `@Suite("@spec CONTEXT-112: While an agent asks with files, its card and the iPhone request banner shall list the file names beneath the question, and show the launch source words only when they were verified.")`: names are last path components with the full path kept; quote nil when `words` nil; attribution text exact ("You, to lead · 2:14 PM" for a fixed date and en_US_POSIX); proposal carried.
- [ ] **Step 2:** `scripts/swiftpm test --filter AgentAskEvidenceTests` → FAIL.
- [ ] **Step 3: Implement** model + view: file names as one line of secondary monospaced text separated by " · ", wrapping at 180–220 pt, full path as help/accessibility label; words in the body font with a 2 pt orange leading rule (the history list's user color), attribution above in secondary text; a short-reply proposal above the words in secondary text. Mount under the question in `AgentCardRequest` and in `WorkspaceInputRequest` (quote limited to two lines there). When words are nil and a launcher exists, show "Started by <launcher>".
- [ ] **Step 4:** rerun → PASS; `scripts/swiftpm build` → succeeds.
- [ ] **Step 5: Commit** `feat(ui): show ask evidence and verified words (CONTEXT-112)`.

### Task 6: Where you left (per device) and "Since you've been gone" in the Purpose block

**Files:**
- Create: `Sources/GrafttyCommandUI/WorktreeDepartureStore.swift`
- Create: `Sources/GrafttyCommandUI/SinceYouveBeenGone.swift` (model + view)
- Modify: `Sources/GrafttyCommandUI/WorktreePurposeBlock.swift` (mount section; lineage line)
- Modify: Mac selection handling (`Sources/Graftty/Views/MainWindow.swift` selection change) and iPhone (`MobileWorktreeContextDrawer` open, `WorkspaceInputRequest` action) to report visits
- Test: `Tests/GrafttyCommandUITests/WorktreeDepartureStoreTests.swift`, `Tests/GrafttyCommandUITests/SinceYouveBeenGoneTests.swift`

**Interfaces:**
- Consumes: `AgentSessionInfo.revisions`, `.launchSource`, `.name` (Tasks 2, 4).
- Produces: `final class WorktreeDepartureStore { init(defaults: UserDefaults, now: @escaping () -> Date); func arrived(at key: String); func acted(in key: String); func left(_ key: String); func leftAt(_ key: String) -> Date? }` (key = owning host + "\u{0}" + worktree path; arrival→left ≥ 10 s or an action counts; pending departure commits after 120 s unless `arrived` again for the same key).
- Produces: `struct SinceYouveBeenGone { static func entries(agents: [AgentSessionInfo], since: Date?) -> [Entry] }` (`Entry { kind; subject; now; was; author; timestamp }`, revisions first then extensions, each group newest first; empty when `since` is nil).

- [ ] **Step 1: Failing tests**:
  - `@Suite("@spec CONTEXT-113: When the user leaves a worktree after a counted visit and does not return within two minutes, the application shall record where the user left on that device.")`: 5 s visit → no record; 12 s visit then 121 s → record = leave time; 12 s visit, return at 60 s → earlier value stands (`quickReturnKeepsEarlierLeftAt`); 3 s visit with `acted` → counts.
  - `@Suite("@spec CONTEXT-114: While a worktree has reported revisions newer than where the user left on this device, the Purpose block shall show them under the label Since you've been gone, revisions before extensions, each with its author.")`: nil since → empty; entries older than since excluded; ordering; author name from agent.
- [ ] **Step 2:** run filters → FAIL.
- [ ] **Step 3: Implement**; Purpose block shows "Since you've been gone · <relative time>" in the existing secondary label style, then the first two entries as plain text: "subject: now", for a revision a dimmed struck-through previous value beneath, and the author name in secondary text. No tags or pills. "N more ›" expands in place. Lineage line "Started by <launcher> from <worktree>" (+ "via …") from the primary agent's launchSource. Wire visit reporting on Mac selection and iPhone drawer/banner.
- [ ] **Step 4:** rerun → PASS; `scripts/swiftpm build` → succeeds.
- [ ] **Step 5: Commit** `feat(ui): since you've been gone in the Purpose block (CONTEXT-113, CONTEXT-114)`.

### Task 7: Specs, review, PR

- [ ] **Step 1:** `scripts/generate-specs.py` then `scripts/generate-specs.py --check` → no diff.
- [ ] **Step 2:** `scripts/check-linux-test-allowlist.py` → passes; put any AppKit/UIKit-only test under `Apple/` or guard it.
- [ ] **Step 3:** Run `/code-review xhigh --fix`; rerun affected filters.
- [ ] **Step 4:** Commit `SPECS.md`, the spec doc, this plan, and the spikes under `docs/design-spikes/train-of-thought/`.
- [ ] **Step 5:** Push and open the PR; watch CI (macOS, iOS, Linux, verify-specs).
