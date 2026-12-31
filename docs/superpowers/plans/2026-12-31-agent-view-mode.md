# App-wide Chat or Terminal Mode Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** One Chat or Terminal choice per device that every agent follows, set by an icon switch in the header.

**Architecture:** A value type, `AgentViewState`, holds the mode and the current terminal visits and answers "does this tab show Chat?". One observable `AgentViewStore` per app owns it, saves the mode, and is the only writer. Every place that reads `chatSessions` or `MobileChatViewChoice` takes the state as a required argument, so the compiler finds each caller.

**Tech Stack:** Swift, SwiftUI, Observation, Swift Testing, XcodeGen project for mobile.

**Spec:** `docs/superpowers/specs/2026-12-31-agent-view-mode-and-previews-design.md`, Part 1 only. Part 2 (previews) gets its own plan.

## Global Constraints

- The mode is per device: every window, worktree and paired host. The default is Terminal. Old per-agent choices are ignored, and saved layouts that carry `chatSessions` must load.
- A flip sends nothing to an agent or host, keeps both drafts, and does not change terminal ownership.
- Shells are always terminals. Cloud agents are always Chat. Finished agents keep their finished page.
- The switch shows icons only: `bubble.left` and the terminal symbol, with a lit knob on the current mode. The whole control is one target: 72 × 44 pt on iPhone and iPad, 60 × 28 pt on Mac.
- Accessibility: label "Agent view", value "Chat" or "Terminal", identifier `workspace.agentView.switch`.
- Copy: "All agents now open in Chat", "All agents now open in Terminal", "This agent has no Chat. Others now open in Chat.", "Answering in Terminal. Other agents stay in Chat.", "Chat is ready. Other agents are in Chat.", "Back to Chat", "Show Agents as Chat", "Show Agents as Terminal".
- Shortcut: ⌃⌘T. A Ghostty binding on the same chord wins.
- The web client does not change.
- Every behavior test carries an `@spec`. No literal quotes in `@spec` titles. Update changed specs in place and commit `SPECS.md` from `scripts/generate-specs.py` with each task.
- Run SwiftPM only through `scripts/swiftpm`, always with `--filter`. Run mobile tests on the simulator with `xcodebuild`, and confirm each named test's own passed line. Add new mobile test files to the Xcode project by merging only that change.
- Never touch live zmx sessions, and never kill shared `swift-test` processes.

## Review Focus

- Typing in an agent's terminal just before its Chat becomes available: the terminal stays, with the strip (Task 1).
- Two windows show the same agent and one moves away: the visit in the other survives (Task 1).
- Flipping while a hidden worktree has agents: on return, no terminal takes keystrokes behind its Chat (Task 2).
- A flip while the drawer's shell has focus: the shell keeps the keyboard (Task 2).
- A prompt answered with one key, with no Return: the visit still ends (Task 1).

---

### Task 1: The mode, visits and their rules

**Files:**
- Create: `Sources/GrafttyProtocol/AgentViewState.swift`, `Sources/GrafttyCommandUI/AgentViewStore.swift`
- Test: `Tests/GrafttyProtocolTests/AgentViewStateTests.swift`, `Tests/GrafttyCommandUITests/AgentViewStoreTests.swift`

**Interfaces (produces):**

```swift
public enum AgentViewMode: String, Codable, Sendable { case terminal, chat }

/// One agent's tab on this device. `host` is nil on the Mac that runs it.
public struct AgentTabKey: Hashable, Sendable {
    public init(host: String?, worktreePath: String, session: String)
}

public struct AgentTerminalVisit: Equatable, Sendable {
    public enum Reason: Equatable, Sendable { case prompt, chosen, typing }
    public enum Phase: Equatable, Sendable { case beforePrompt, asking, cleared(since: Date), staying }
    public private(set) var reason: Reason
    public private(set) var phase: Phase
}

public struct AgentViewState: Equatable, Sendable {
    public private(set) var mode: AgentViewMode
    public private(set) var visits: [AgentTabKey: AgentTerminalVisit]
    public init(mode: AgentViewMode = .terminal)
    public func showsChat(_ tab: AgentTabKey, chatAvailable: Bool) -> Bool
    /// The visit whose strip is on screen: Chat mode, Chat available, visiting.
    public func shownVisit(_ tab: AgentTabKey, chatAvailable: Bool) -> AgentTerminalVisit?
    public mutating func setMode(_ mode: AgentViewMode)      // clears every visit
    public mutating func visit(_ tab: AgentTabKey, reason: AgentTerminalVisit.Reason)
    public mutating func endVisit(_ tab: AgentTabKey)
    public mutating func typed(in tab: AgentTabKey)
    public mutating func needsInput(_ value: Bool, in tab: AgentTabKey, now: Date)
    public mutating func endClearedVisits(now: Date)         // cleared for 2 seconds
    public mutating func keepVisits(onStage: Set<AgentTabKey>)
}

@MainActor @Observable public final class AgentViewStore {
    public static let shared: AgentViewStore
    public static let modeKey = "agents.viewMode"
    public init(defaults: UserDefaults = .standard)
    public private(set) var state: AgentViewState
    public struct Notice: Equatable, Identifiable { public let id: UUID; public let text: String }
    public private(set) var notice: Notice?
    public func setMode(_ mode: AgentViewMode, focusedAgentHasChat: Bool)
    public func flip(focusedAgentHasChat: Bool)
    public func dismissNotice(_ id: UUID)
    public func setStage(_ tabs: Set<AgentTabKey>?, owner: UUID)  // nil: the window closed
    // plus visit, endVisit, typed and needsInput, forwarding to the state
}
```

`typed(in:)` while the mode is Chat and no visit exists starts a `.typing` visit. It has no effect on screen until Chat becomes available, so nothing has to detect that moment. During a `.prompt` visit in phase `.cleared` it moves to `.staying`.

- [ ] **Step 1: Write failing state tests**, each with its own `@spec` (extend from AGENT-6.465):
  - Terminal mode shows no Chat; Chat mode shows it only when available; a visit shows the terminal for that tab alone.
  - `setMode` clears visits, also when set to the current mode.
  - Typing in Chat mode before Chat is available, then `chatAvailable: true`: `showsChat` is false and `shownVisit?.reason == .typing`. Without typing, `showsChat` is true. Typing in Terminal mode starts nothing.
  - A prompt visit with `needsInput` true at 0 s, false at 1 s: still visiting at 2.9 s, ended at 3 s. A new true at 2 s keeps it. `typed` before the prompt clears does not keep it; `typed` after does.
  - `needsInput(false)` before any true never ends a visit. `.chosen` and `.typing` visits ignore `needsInput`.
- [ ] **Step 2: Write failing store tests** with a scratch `UserDefaults` suite: the default is Terminal; a new store reads the saved mode; an unknown saved value gives Terminal; the first three flips set the exact notice text and the fourth sets none, including after a new store; `focusedAgentHasChat: false` changes the text only when flipping to Chat; two stage owners keep a visit until neither shows it.
- [ ] **Step 3: Run** `scripts/swiftpm test --filter 'AgentViewStateTests|AgentViewStoreTests'`. Expected: compile failure for the missing types.
- [ ] **Step 4: Implement both files.** The store schedules `endClearedVisits` two seconds after a visit clears, through an injected clock so tests don't sleep.
- [ ] **Step 5: Run the same filter.** Expected: PASS. Regenerate `SPECS.md` and commit.

### Task 2: Mac follows the mode

**Files:**
- Modify: `Sources/GrafttyKit/Model/WorkspacePresentation.swift`, `Sources/GrafttyKit/Model/WorktreeEntry.swift:324`, `Sources/Graftty/Views/{WorkspaceContentView,RemoteWorkspaceContentView,RemoteWorktreeViewerController,MainWindow}.swift`, `Sources/Graftty/App/{PaneCommands,GrafttyApp+LaunchRestore,GrafttyApp+MenuActions,GrafttyApp+WebRTCHostChannels}.swift`, `Sources/Graftty/GrafttyApp.swift`, `Sources/Graftty/Terminal/SurfaceHandle.swift`, `Sources/GrafttyCommandUI/AgentChat/AgentChatView.swift`
- Create: `Sources/GrafttyCommandUI/AgentTerminalVisitStrip.swift`
- Delete: `Sources/Graftty/Views/WorkspaceChatSwitch.swift`
- Test: rename `WorkspaceChatSwitchTests.swift` to `AgentViewModeTests.swift`; `WorkspaceContentViewTests`, `KeystrokeVisibilityTests`, `RemoteWorktreeViewerControllerTests`

**Interfaces:**
- Consumes: Task 1.
- Produces: `WorktreeEntry.agentTab(_ slot: PaneSlotID) -> AgentTabKey`; `showsChat(in:views:)`, `showsNonTerminalContent(in:views:)`, `chatSlotsOnStage(views:)` and `visibleTerminalSlots(views:)`, each with a required `views: AgentViewState`.
- Produces: `AgentChatView`'s `showTerminal: ((AgentTerminalVisit.Reason) -> Void)?`. "Answer in Terminal" passes `.prompt`; both "Show Terminal" buttons pass `.chosen`.
- Produces: `AgentTerminalVisitStrip(visit: AgentTerminalVisit, theme: GhosttyThemeColors, onBack: () -> Void)`.

- [ ] **Step 1: Write failing tests.** In `AgentViewModeTests`: a flip leaves `WorktreeEntry` equal to the original (AGENT-6.183) and keeps both drafts (AGENT-6.186); two agents in two worktrees both show Chat after one flip; a shell and a finished agent do not. In `KeystrokeVisibilityTests`: in Chat mode `visibleTerminalSlots` excludes offered agents and keeps the shell; a visited agent is included. In `RemoteWorktreeViewerControllerTests`: `attachableVisibleSessions` follows the mode for a worktree that is not selected.
- [ ] **Step 2: Run** `scripts/swiftpm test --filter 'AgentViewModeTests|KeystrokeVisibilityTests|WorkspaceContentViewTests|RemoteWorktreeViewerControllerTests'`. Expected: compile failure.
- [ ] **Step 3: Implement.** Pass `AgentViewStore.shared.state` at each caller. `MainWindow`'s visibility observer also watches the state. After a flip or a visit change, the selected worktree's focused agent takes focus in its new view, or terminal focus clears; focus in the drawer does not move. Connect `noteUserInput` to `typed(in:)`, `needsInput(_:)` to the store, and the stage to `setStage`. Show the strip above a visited terminal.
- [ ] **Step 4: Update** the text of LAYOUT-2.281 and LAYOUT-2.288 only if their behavior reads differently. Add specs for the strip and for focus after a flip.
- [ ] **Step 5: Run the filter, plus `AgentChat`.** Expected: PASS. Commit.

### Task 3: Mac switch, menu and shortcut

**Files:**
- Create: `Sources/GrafttyCommandUI/AgentViewSwitch.swift`, `Sources/GrafttyCommandUI/AgentViewNotice.swift`
- Modify: `Sources/Graftty/Views/{BreadcrumbBar,MainWindow,WorkspaceViewCommands,WorkspaceContentView,RemoteWorkspaceContentView}.swift`, `Sources/Graftty/GrafttyApp.swift`, `Sources/GrafttyCommandUI/AgentCard.swift`, the Mac drawer bar
- Test: `Tests/GrafttyCommandUITests/AgentViewSwitchTests.swift`, `BreadcrumbBarTests`, `AgentCardTests`, `WorkspaceViewCommandsTests`

**Interfaces:**
- Consumes: Tasks 1 and 2.
- Produces: `AgentViewSwitch(mode: AgentViewMode, size: CGSize, foreground: Color, onFlip: () -> Void)`, `AgentViewNotice(store: AgentViewStore)`, and `BreadcrumbBar.agentView: (mode: AgentViewMode, flip: () -> Void)?`.
- Removes: `AgentCardChatSwitch`, and `AgentCard`'s accessory if nothing else uses it.

- [ ] **Step 1: Write failing tests:** the switch has the fixed label, value and identifier, and a press anywhere in it calls `onFlip` once; the header keeps the whole switch at 480 pt wide with a long name, a PR and two ports; the switch stays while a shell or a cloud agent is on stage; `WorkspaceViewCommands` lists both items with a check on the current one, and gives no shortcut when Ghostty's map already uses ⌃⌘T; a card draws no switch and its name may use the full row.
- [ ] **Step 2: Run** `scripts/swiftpm test --filter 'AgentViewSwitchTests|BreadcrumbBarTests|AgentCardTests|WorkspaceViewCommandsTests|MainWindowDetailLayoutTests'`. Expected: FAIL.
- [ ] **Step 3: Implement.** The switch sits in its own `WorkspaceControlGlass` before the sidebar button's. A menu item sets its mode; only the shortcut flips. The drawer's icon becomes `rectangle.bottomthird.inset.filled`. Under 560 pt the project name goes before the worktree's name shortens. Remove the switch from cards and pane headers.
- [ ] **Step 4: Rewrite** LAYOUT-2.257 and LAYOUT-2.273 without the switch, and LAYOUT-2.278 so that picking a card stages its agent in the current mode.
- [ ] **Step 5: Run the filter.** Expected: PASS. Commit.

### Task 4: iPad

**Files:**
- Modify: `Sources/GrafttyMobileKit/UI/{MultiPaneDetailView,MobileWorkspaceStore,MobileAgentChatView,MobileAgentGallery,WorktreePreviewMenu}.swift`, `Sources/GrafttyMobileKit/App/IPadRootLayout.swift`, `Sources/GrafttyMobileKit/Terminal/{SingleSessionView,TerminalInputContainerView}.swift`
- Test: `MultiPaneDetailViewTests`, `IPadRootLayoutSelectionTests`, `BrowserControlInteractionTests`, `RemoteBrowserButtonTests`

**Interfaces:**
- Consumes: Tasks 1 to 3.
- Produces: `AgentTabKey(host: host.id.uuidString, worktreePath:session:)` as the mobile key; `MobileWorkspaceStore.select(_:hostID:worktree:views:)`.

- [ ] **Step 1: Write failing tests:** one flip changes agents on two hosts; `select` returns false for an agent in Chat and true for a visited one; the toolbar holds the switch in its own group before the sidebar button's group; Preview is absent with no previews and appears when one arrives, and its polling runs either way; ⌃⌘T flips while a terminal has the keyboard.
- [ ] **Step 2: Run the suites on the simulator.** Expected: FAIL.
- [ ] **Step 3: Implement.** Keep the preview watcher mounted when its button is hidden. The drawer's toolbar icon becomes `rectangle.bottomthird.inset.filled`. Under 600 pt the drawer button moves into "…". Report the stage per window with `setStage`, and nil when the window closes, but not when the app goes to the background.
- [ ] **Step 4: Update** IPAD-1.31, IPAD-2.30 and AGENT-6.187.
- [ ] **Step 5: Run the suites.** Confirm each named test's passed line. Commit.

### Task 5: iPhone, and removing the old choice

**Files:**
- Modify: `Sources/GrafttyMobileKit/Terminal/SingleSessionView.swift` (127, 305, 517–522, 642, 983, 1602), `SingleSessionView+Policy.swift`, `Sources/GrafttyMobileKit/UI/{RemoteOpenButton,MobileAgentGallery}.swift`, `Sources/GrafttyProtocol/WorkspaceLayout.swift`
- Delete: `Sources/GrafttyMobileKit/UI/MobileChatViewChoice.swift`
- Test: `AgentChatSwitchTests`, `RemoteBrowserButtonTests`; replace `WorkspaceLayoutChatTests`

**Interfaces:**
- Consumes: Tasks 1 to 4.
- Removes: `WorkspaceLayout.chatSessions`, `showsChat(_:)`, `setShowsChat(_:for:)`; `MobileChatViewChoice`; `compactShowsChat`.

- [ ] **Step 1: Write failing tests:** two agents opened one after the other both follow the mode; opening another agent ends a visit; the header holds the switch before the sidebar button at 375 pt, with and without Chat; Preview is absent with none to show; a flip does not raise the keyboard; a `WorkspaceLayout` saved with `chatSessions` loads with its groups intact and encodes without the key.
- [ ] **Step 2: Run them.** Expected: FAIL.
- [ ] **Step 3: Implement.** The switch replaces `compactChatToggleControl` and shows whether or not the agent has Chat. The sidebar's shell button takes the drawer icon.
- [ ] **Step 4: Update** IOS-4.58. `grep -rnE 'chatSessions\b|MobileChatViewChoice|WorkspaceChatSwitch|AgentCardChatSwitch' Sources Tests` must return nothing except the saved-layout test.
- [ ] **Step 5: Run the mobile suites and** `scripts/swiftpm test --filter 'WorkspaceLayout|AgentView'`. Expected: PASS. Commit.

### Task 6: Chat ignores terminal control

**Files:**
- Modify: `Sources/GrafttyMobileKit/Terminal/SingleSessionView.swift` (145-152, 802-812, 914-918, 1432), `SingleSessionView+Policy.swift`; Mac files only if a test fails
- Test: `Tests/GrafttyMobileKitTests/UI/AgentChatSwitchTests.swift`, the existing `SingleSessionView` policy tests, `AgentChatServiceTests`, `ClaudeChatSessionTests`, `AgentViewModeTests`

**Interfaces:**
- Consumes: Tasks 1 to 5.
- Produces: `SingleSessionView.shouldShowTakeControl(clientCanTakeControl: Bool, showsChat: Bool) -> Bool` and `shouldTakeControlOnOpen(requested: Bool, handled: Bool, isPaneFocused: Bool, isLive: Bool, isEligible: Bool, showsChat: Bool) -> Bool`.

Known leaks: the bottom overlay draws `terminalChrome`, with Take Control, over Chat; and a step with `takesControl` takes control even when it opens in Chat.

- [ ] **Step 1: Write failing tests:** Chat never shows Take Control for a follower, and the terminal still does; a step that asks for control doesn't take it in Chat and takes it once when a visit shows the terminal; opening Chat on a session with no owner leaves it with no owner; an ownership change while Chat is up changes neither its draft nor its focus.
- [ ] **Step 2: Write tests that should already pass,** and report any that don't: with another display as owner, `submit`, steering, `interrupt` and `answer` succeed for Codex, Claude and Antigravity, and the owner and grid are the same afterwards (extends AGENT-6.205); on Mac, sending from Chat while a phone owns the terminal takes no control.
- [ ] **Step 3: Run them.** Expected: Step 1 fails, Step 2 passes.
- [ ] **Step 4: Implement** the two fixes and anything Step 2 found.
- [ ] **Step 5: Run the suites.** Confirm each named test's passed line. Commit.

### Task 7: Check it in the app and open the PR

- [ ] **Step 1:** Run an isolated Mac instance and the iPhone SE, iPhone 17 and iPad mini simulators. Capture the header on each in both modes and at its narrowest. Check a flip across two worktrees, a plan review answered from Chat, and the notice. With the Mac controlling a terminal, send and answer from Chat on the phone, and the reverse.
- [ ] **Step 2:** Run `/code-review xhigh --fix` and `/simplify`, then rerun every suite above.
- [ ] **Step 3:** Run `scripts/generate-specs.py --check` and `scripts/check-linux-test-allowlist.py`. Push, open a draft PR with the captures, and confirm CI on macOS, iOS and Linux.
