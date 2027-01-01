# Worktree Arrow Shortcuts Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Command+Left/Right go Back and Forward through visited worktrees; Command+Up/Down move through the sidebar's rows, on Mac and iPad.

**Architecture:** One shared enum names the four commands and their chords. A pure stepper in `GrafttyCommandUI` decides which row a press lands on and whether it opens now or after a pause. Each platform's sidebar, which already owns the displayed order and knows how to open a row, runs the stepper; menus only send it a direction.

**Tech Stack:** Swift, SwiftUI, AppKit, UIKit, Swift Testing.

**Spec:** `docs/superpowers/specs/2026-12-30-worktree-arrow-shortcuts-design.md`

## Global Constraints

- Chords: Command+Left Back, Command+Right Forward, Command+Up Previous Worktree, Command+Down Next Worktree.
- Control+Option+Tab keeps its behavior; its labels become `Next Worktree Needing Attention` and `Previous Worktree Needing Attention`.
- Pause before a passed-over row opens: 0.3 seconds. No wrapping at either end.
- Rows that are passed over are not opened, woken, acknowledged, or added to history.
- Skip collapsed sections and projects, deleted records, in-flight worktrees, and rows whose host is not `.reachable` (stepping must not wake a host, matching `selectProject`).
- Build and test only through `scripts/swiftpm`, always with `--filter`: the unfiltered suite hangs locally. Confirm each named test's own passed line. Never pass `--skip-build`.
- `@spec` titles contain no literal double quotes. Never hand-edit `SPECS.md`; run `scripts/generate-specs.py`.
- Add mobile tests to existing files, so `xcodeproj` needs no regeneration.
- End commits with `Co-Authored-By: Claude Opus 5.6 <noreply@anthropic.com>`.

## Review Focus

1. Opening a Needs you row clears its attention and moves it to Recent. The next press must continue from where the row was. (Tasks 2 and 4)
2. The cursor is in a text field outside the main window, such as Settings or a sheet. The keys must move that cursor. (Task 3)
3. Focus is in a selectable but read-only transcript. There is no cursor to move, so the keys must navigate. (Task 3)
4. The user clicks a row or presses Back during the 0.3 second pause. The pending row must not open afterwards. (Tasks 2 and 4)
5. The Mac sidebar is hidden. Command+Up and Down must still work. (Task 4)

---

### Task 1: Shared commands and prompt-jump history

**Files:**
- Modify: `Sources/GrafttyProtocol/Keybinds/GrafttyNavigationShortcuts.swift`, `Sources/GrafttyProtocol/Keybinds/GhosttyKeybindBridge.swift`
- Test: `Tests/GrafttyProtocolTests/Keybinds/GrafttyNavigationShortcutsTests.swift`, `Tests/GrafttyProtocolTests/Keybinds/GhosttyKeybindBridgeTests.swift`

**Interfaces produced:**

```swift
public enum WorktreeArrowCommand: String, CaseIterable, Sendable, Hashable {
    case back, forward, previous, next
    public var label: String { get }        // Back, Forward, Previous Worktree, Next Worktree
    public var chord: ShortcutChord { get }  // arrowleft, arrowright, arrowup, arrowdown + [.command]
}
```

- [ ] **Step 1: Write failing tests**

```swift
@Test func arrowCommandsUseCommandArrows() {
    #expect(WorktreeArrowCommand.allCases.map(\.label) == ["Back", "Forward", "Previous Worktree", "Next Worktree"])
    #expect(WorktreeArrowCommand.allCases.map(\.chord) == ["arrowleft", "arrowright", "arrowup", "arrowdown"]
        .map { ShortcutChord(key: $0, modifiers: [.command]) })
}

@Test("@spec KBD-6.7: While Command+Up moves between worktrees, the application shall load older terminal history on Shift+Command+Up when Ghostty resolves its previous-prompt shortcut to Command+Up.")
func promptHistoryUsesRemainingChord() {
    let up = ShortcutChord(key: "arrowup", modifiers: [.command])
    let bridge = GhosttyKeybindBridge { $0 == "jump_to_prompt:-1" ? up : nil }
    #expect(bridge.historyChords["jump_to_prompt:-1"] == ShortcutChord(key: "arrowup", modifiers: [.command, .shift]))
    let custom = ShortcutChord(key: "p", modifiers: [.control])
    #expect(GhosttyKeybindBridge { $0 == "jump_to_prompt:-1" ? custom : nil }.historyChords["jump_to_prompt:-1"] == custom)
}
```

- [ ] **Step 2: Run** `scripts/swiftpm test --filter 'GrafttyNavigationShortcutsTests|GhosttyKeybindBridgeTests'`. Expected: compile failure, `WorktreeArrowCommand` not found.
- [ ] **Step 3: Implement** the enum, and the substitution in `GhosttyKeybindBridge.init(resolver:)`. Only `jump_to_prompt:-1` is substituted, only when it equals `WorktreeArrowCommand.previous.chord`.
- [ ] **Step 4: Confirm the bundled defaults.** Run `scripts/deps checkout ghostty <scratchpad>/ghostty`, then `grep -n "jump_to_prompt" -B4 <scratchpad>/ghostty/src/config/Config.zig`. Expected: macOS defaults bind both super+arrow and super+shift+arrow. If shift is absent, stop and report: the design promised that chord.
- [ ] **Step 5: Run Step 2 again.** Expected: PASS.
- [ ] **Step 6: Commit** `Add shared worktree arrow commands`.

### Task 2: Row order and stepping rules

**Files:**
- Create: `Sources/GrafttyCommandUI/WorktreeStepper.swift`
- Modify: `Sources/GrafttyCommandUI/WorktreeQueueSections.swift`
- Test: create `Tests/GrafttyCommandUITests/WorktreeStepperTests.swift`; keep `WorktreeQueueSectionTests` passing

**Interfaces produced:**

```swift
public struct WorktreeQueueDisclosure: Equatable, Sendable {
    public var blockedClosed = false
    public var archiveClosed = true
    public var filter = ArchiveFilter.all
}
// WorktreeQueueSections.init gains `disclosure: Binding<WorktreeQueueDisclosure>`, replacing its three @State values.

public struct WorktreeStepRow: Equatable { public let projectID: String; public let row: MergedWorktreeRow }

extension WorktreeActivitySections {
    /// Displayed order: pinned, needsYou, working, recent, blocked, archived. First occurrence of an id wins.
    public func stepRows(projectID: String, disclosure: WorktreeQueueDisclosure,
                         dirty: (MergedWorktreeRow) -> Bool) -> [WorktreeStepRow]
}

public struct WorktreeStepper {
    public enum Outcome: Equatable { case open(String), highlight(String), stay }
    public static let settleDelay: Duration = .milliseconds(300)
    public static let holdDelay: Duration = .seconds(2)
    public private(set) var pendingID: String?
    public init()
    public mutating func press(forward: Bool, ids: [String], selectedID: String?,
                               at now: ContinuousClock.Instant) -> Outcome
    public mutating func settle() -> String?  // returns and clears pendingID
    public mutating func cancel()             // clears pendingID and the last press time
}
```

Rules for `press`: start from `pendingID ?? selectedID`. With no start, or one not in `ids`, forward lands on the first id and backward on the last. A press less than `settleDelay` after the previous press returns `.highlight` and sets `pendingID`; otherwise `.open`. At an end, return `.stay` and keep `pendingID`. Every press, including `.stay`, updates the last press time.

- [ ] **Step 1: Write failing tests** in a `@MainActor struct WorktreeStepperTests`, reusing the row builders from `WorktreeActivitySectionsTests` by moving them to a shared helper in the same test target.

```swift
@Test("@spec KBD-6.3: When the user presses Command+Down or Command+Up, the application shall select the next or previous row in the order the sidebar shows, skipping collapsed sections and projects, worktrees being created or deleted, and worktrees on hosts that are not connected, and shall stop at the first and last row.")
func stepsInDisplayedOrder()
// rows: pinned P (also waiting), needsYou N, working W, recent R, blocked B, archived A, plus a .creating and a .wakeable row
// default disclosure      -> [P, N, W, R, B]
// blockedClosed = true    -> [P, N, W, R]
// archiveClosed = false   -> [P, N, W, R, B, A]
// archiveClosed = false, filter = .merged, A has no merged PR -> [P, N, W, R, B]
// press forward from the last id == .stay; press backward from the first id == .stay

@Test("@spec KBD-6.4: While the user presses Command+Down or Command+Up less than 0.3 seconds apart, the application shall move only the sidebar highlight, and shall open the highlighted worktree 0.3 seconds after the last press without acknowledging, waking, or recording the worktrees passed over.")
func quickPressesOnlyHighlight()
// ids a,b,c,d selected a: t=0 -> .open(b); t=0.1 with selected b -> .highlight(c); t=0.2 -> .highlight(d);
// t=0.25 -> .stay with pendingID d; settle() == d; settle() == nil
// t=0 then t=0.3 -> both .open

@Test func cancelDropsPendingRow()          // highlight(c), cancel(), settle() == nil, next press opens at once
@Test func missingSelectionStartsAtAnEdge() // selected nil and selected "gone": forward first, backward last
@Test func heldOrderSurvivesClearedAttention()
// waiting rows n1, n2 and recent r1; take sections.hold; rebuild with n1's stop cleared, holding that hold;
// stepRows ids stay [n1, n2, r1], and forward from n1 is n2
```

- [ ] **Step 2: Run** `scripts/swiftpm test --filter 'WorktreeStepperTests|WorktreeQueueSectionTests|WorktreeActivitySectionsTests'`. Expected: compile failure, `WorktreeStepper` not found.
- [ ] **Step 3: Implement.** Archive rows use the existing `ArchiveFilter.includes(_:dirty:)`. Filter with `!row.row.state.isInFlight` and `row.availability == .reachable`. Update the callers in `SidebarView` and `WorktreeListContent` to hold `@State private var queueDisclosure: [String: WorktreeQueueDisclosure] = [:]`, and drop entries for other projects when `navigation.selectedProjectID` changes so disclosure still resets as it does today.
- [ ] **Step 4: Run Step 2 again.** Expected: PASS.
- [ ] **Step 5: Commit** `Add sidebar stepping rules`.

### Task 3: Mac menu commands, Back and Forward, and text fields

**Files:**
- Modify: `Sources/Graftty/Views/WorktreeNavFocusedValues.swift`, `Sources/Graftty/Views/MainWindow.swift` (near line 407)
- Create: `Sources/Graftty/Views/CursorKeyHandback.swift`
- Test: `Tests/GrafttyTests/Views/NavigationCommandShortcutTests.swift`; create `Tests/GrafttyTests/Views/CursorKeyHandbackTests.swift`

**Interfaces:**
- Consumes: `WorktreeArrowCommand`.
- Produces:

```swift
extension FocusedValues {
    var worktreeHistoryAction: ((Bool) -> Void)? { get set }  // Bool is forward
    var worktreeStepAction: ((Bool) -> Void)? { get set }     // published in Task 4
}

@MainActor enum CursorKeyHandback {
    static func selector(for command: WorktreeArrowCommand) -> Selector
    // back moveToLeftEndOfLine:, forward moveToRightEndOfLine:,
    // previous moveToBeginningOfDocument:, next moveToEndOfDocument:
    /// True when a text editor or web page took the key.
    static func perform(_ command: WorktreeArrowCommand, in window: NSWindow?) -> Bool
}
```

`perform` handles two kinds of first responder: an `NSTextView` with `isEditable`, and a `WKWebView` or a descendant of one. It calls `doCommand(by:)` on the responder. The menu passes `NSApp.keyWindow`, so it covers every window.

- [ ] **Step 1: Write failing tests.** Use hosted windows and set the first responder directly. Do not use `performClick` or the NSApp event queue: both stop or hang the runner.

```swift
@Test("@spec KBD-6.5: While an editable text field or a web page has keyboard focus in any window, the application shall apply Command and the arrow keys to its cursor instead of moving between worktrees.")
func editableTextKeepsCursorKeys()
// NSTextView "one two", cursor at 7: .back returns true and moves the cursor to 0; .forward moves it to 7
// repeat with an NSTextField's field editor in a second window
@Test func readOnlyTextDoesNotTakeKeys()  // isEditable = false, isSelectable = true -> false
@Test func webPageTakesKeys()             // WKWebView as first responder -> true
@Test func otherResponderDoesNotTakeKeys() // plain NSView, and a nil window -> false

// NavigationCommandShortcutTests
@Test("@spec KBD-6.1: The application shall list Back, Forward, Previous Worktree and Next Worktree with Command+Left, Command+Right, Command+Up and Command+Down, and shall reserve those shortcuts over Ghostty bindings even when there is nowhere to go.")
func arrowCommandsAreReserved()
// each arrow chord bound to .nextTab gives hostShortcutWinners[.nextTab] == nil
@Test("@spec KBD-6.6: The application shall label the Control+Option+Tab commands Next Worktree Needing Attention and Previous Worktree Needing Attention.")
func attentionCommandLabels()
```

- [ ] **Step 2: Run** `scripts/swiftpm test --filter 'CursorKeyHandbackTests|NavigationCommandShortcutTests'`. Expected: compile failure, `CursorKeyHandback` not found.
- [ ] **Step 3: Implement.** Rename the two labels. Add the arrow chords to `hostShortcutWinners` as `.fixedWorktree` candidates. In `WorktreeNavCommandButtons`, add the four buttons above the attention pair with a `Divider()` between; each tries `CursorKeyHandback.perform` first, then its focused action. Never disable them, so the chords stay reserved.
- [ ] **Step 4: Publish history** in `MainWindow` with `.focusedSceneValue(\.worktreeHistoryAction, navigateWorktreeHistory)`. Add this title to the existing back-and-forward test in `WorktreeNavigationHistoryTests` that covers unavailable targets, or to a new one asserting `navigate(forward: false)` returns the previous visit and nil at the start: `@spec KBD-6.2: When the user presses Command+Left or Command+Right, the application shall go Back or Forward through visited worktrees, including those on paired Macs, and shall do nothing when no visited worktree is available in that direction.`
- [ ] **Step 5: Run** Step 2's filter plus `|WorktreeNavigationHistoryTests`. Expected: PASS.
- [ ] **Step 6: Commit** `Add Back and Forward shortcuts on Mac`.

### Task 4: Move through the Mac sidebar

**Files:**
- Modify: `Sources/Graftty/Views/SidebarView.swift`, `Sources/Graftty/Views/RemoteMacsSection.swift` (selection at line 706), `Sources/Graftty/Views/MainWindow.swift`
- Create: `Sources/GrafttyCommandUI/SidebarStepController.swift`
- Test: create `Tests/GrafttyCommandUITests/SidebarStepControllerTests.swift`

**Interfaces:**
- Consumes: Task 2's types, Task 3's `worktreeStepAction`.
- Produces, used again by Task 5:

```swift
@MainActor @Observable public final class SidebarStepController {
    public private(set) var highlightedID: String?              // the pending row, for drawing
    public private(set) var hold: WorktreeActivitySections.Hold?
    public struct Source {
        public var rows: () -> [WorktreeStepRow]
        public var selectedID: () -> String?
        public var currentHold: () -> WorktreeActivitySections.Hold
        public var highlight: (WorktreeStepRow) -> Void  // show its project and scroll to it
        public var open: (WorktreeStepRow) -> Void
    }
    @ObservationIgnored public var source: Source?
    public init(now: @escaping () -> ContinuousClock.Instant = { .now },
                sleep: @escaping (Duration) async throws -> Void = { try await Task.sleep(for: $0) })
    public func step(forward: Bool)
    public func cancel()  // the user opened something another way
}
```

`step` sets `hold` from `currentHold()` when it is nil, before reading `rows()`. The hold clears `holdDelay` after the last press. The pending row opens `settleDelay` after the last press, looked up again in `rows()` by id; if it is gone, nothing opens.

- [ ] **Step 1: Write failing controller tests** with an injected clock and a manually resumed sleep. Give every wait a bounded timeout so a failing run cannot hold the build lock.

```swift
@Test func firstPressOpensAtOnce()              // open == [b], highlightedID == nil
@Test func quickPressesOpenOnlyTheLastRow()     // open == [b, d]; highlight == [c, d]
@Test func cancelPreventsPendingOpen()          // open == [b] after the sleep resumes
@Test func removedPendingRowDoesNotOpen()
@Test func holdLastsUntilTwoSecondsAfterLastPress()
```

- [ ] **Step 2: Run** `scripts/swiftpm test --filter SidebarStepControllerTests`. Expected: compile failure, `SidebarStepController` not found.
- [ ] **Step 3: Implement the controller**, then rerun Step 2. Expected: PASS.
- [ ] **Step 4: Wire the Mac sidebar.**
  - `MainWindow` owns the controller as `@State`, passes it to `SidebarView`, and publishes `worktreeStepAction` as `{ controller.step(forward: $0) }`.
  - `SidebarView` sets `source`. `rows` concatenates `stepRows` for `merged.projects` in rail order. Without the rail, skip projects whose disclosure is closed (`repo.isCollapsed`, `collapsedMergedFolders`).
  - `open` calls `openMergedRow`. `highlight` calls `navigation.showProject` when the project differs, and scrolls to the row's id.
  - Replace reads of `rowHold` for drawing with `stepController.hold ?? rowHold`, so leaving the sidebar with the pointer cannot drop the hold mid-step.
  - While `highlightedID` is set, a row draws as selected only if its id matches. Apply this in `isSelectedPinnedRow`, both `isActive` values (lines 1466 and 2147), the cloud row (line 372) and `RemoteMacsSection` line 706.
  - Stepping clears a non-empty `navigation.query` first, because search results are not the worktree list.
  - Call `cancel()` from `onNavigationIntent`, row clicks and `navigateWorktreeHistory`.
- [ ] **Step 5: Handle the hidden sidebar.** Run the app from an isolated dev instance (see the project memory recipe), hide the sidebar, relaunch, and press Command+Down. If `SidebarView` is not mounted, `source` is nil: move the `source` setup into a zero-size view in `MainWindow`'s detail column so it is always mounted.
- [ ] **Step 6: Check by hand** in the same instance and record each result: single press; holding the key; crossing into the next project; both ends; stepping from a Needs you row to the next one; Command+Left in Chat, search and Settings; Command+Left in a terminal; a click during the pause. Agent shells cannot synthesize key presses, so ask the user to do any step the shell cannot drive, and never report it as checked.
- [ ] **Step 7: Commit** `Move through the Mac sidebar with Command+Up and Down`.

### Task 5: iPad

**Files:**
- Modify: `Sources/GrafttyMobileKit/App/MobileGhosttyCommandFocusedValues.swift`, `Sources/GrafttyMobileKit/App/IPadRootLayout.swift`, `Sources/GrafttyMobileKit/UI/WorktreeListContent.swift`
- Test: the existing mobile test file that covers `MobileGhosttyCommandButtons`; `Tests/GrafttyMobileKitTests/App/IPadRootLayoutSelectionTests.swift`

**Interfaces:**
- Consumes: `WorktreeArrowCommand`, `SidebarStepController`.
- Produces: `MobileGhosttyCommandSemantic.worktreeArrow(WorktreeArrowCommand)`; its `idComponent` is `worktree_` plus the raw value.

- [ ] **Step 1: Write failing tests.**

```swift
@Test("@spec KBD-6.8: While an iPad workspace is visible, the application shall offer Back, Forward, Previous Worktree and Next Worktree on a hardware keyboard with the same shortcuts and rules as the Mac.")
func iPadListsArrowCommands()
// listedCommands labels contain all four, each with its Command+arrow input and modifier
// a host binding on Command+Up is dropped by collisionWinners
@Test func attentionCommandsAreRenamed()
```

- [ ] **Step 2: Run the mobile tests** with the local simulator compile command from the project memory. `scripts/swiftpm test` skips UIKit code. Expected: compile failure, `worktreeArrow` not found.
- [ ] **Step 3: Implement.** Add four `.fixedWorktree` candidates and rename the attention pair. `performMobileCommand` sends back and forward to `navigateHistory` and previous and next to a `SidebarStepController` owned by `IPadRootLayout`. `WorktreeListContent` takes it as an optional parameter and sets `source` as in Task 4, using its own `rowHold`, `isSelected` and open path. `navigateHistory` and taps call `cancel()`.
- [ ] **Step 4: Check text fields in the simulator.** With the cursor in Chat and in search, Command+Left must move the cursor. If the menu command takes the key instead, leave `.keyboardShortcut` off the four menu buttons while a text input is first responder; `TerminalInputContainerView` still publishes them for terminals.
- [ ] **Step 5: Rerun Step 2.** Expected: PASS, with each test's own passed line shown.
- [ ] **Step 6: Commit** `Add worktree arrow shortcuts on iPad`.

### Task 6: Specs, review, and pull request

- [ ] **Step 1:** Run `scripts/generate-specs.py`, then `scripts/generate-specs.py --check`. Expected: KBD-6.1 through KBD-6.8 appear in full in `SPECS.md`. Commit.
- [ ] **Step 2:** Rerun every filter from Tasks 1 to 4. Expected: PASS.
- [ ] **Step 3:** Run `/simplify`, then `/code-review xhigh --fix`. Rerun Step 2 and commit.
- [ ] **Step 4:** Push and open a draft PR with `gh pr create --draft`. State that terminals lose Command+Left and Right line jumps, and list any hand check still open.
- [ ] **Step 5:** Confirm CI passes, including the iOS job, before reporting the work done.
