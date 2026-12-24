# Answer in the Preview Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A waiting question opens in the Mac preview window beside the document it is about, and every question has a document on Mac and mobile.

**Architecture:** When an agent stops with a question, the host picks its document (named files, else this turn's preview, else the agent's last message), stores it in the existing worktree preview library, and stamps that collection's ID on the question. Clients open that ID through the preview code they already have. On Mac, the preview window gains an answer panel and replaces the decision sheet.

**Tech Stack:** Swift 6, SwiftUI and AppKit, Swift Testing, SwiftPM through `scripts/swiftpm`.

**Spec:** `docs/superpowers/specs/2026-12-23-answer-in-preview-design.md` (mockup beside it)

## Global Constraints

- Follow RED/GREEN. Each behavior has an `@spec` title. Never put `\"` in a title. Run `scripts/generate-specs.py` and commit `SPECS.md` with each task.
- Use `scripts/swiftpm test --filter <Suite>`. Confirm the test's own "passed" line. Do not run the unfiltered suite locally.
- New wire and persisted fields are optional. Old hosts, clients and state files must keep decoding.
- The preview window never takes the keyboard when it opens by itself (`activate: false`).
- Side panel width: 300 points. Below 640 points of window width it moves under the document, at most 60% of the height.
- Last-message document: filename `Last message.md`, text up to 64 KB of UTF-8.
- This repository is public. Use invented names in fixtures and docs.
- Permission prompts, live provider questions, and notices keep their current behavior.
- Before using a new spec ID, `grep -rn "@spec <ID>"` to confirm it is still free.

## Review Focus

1. **The question is answered or superseded while the user is in another worktree.** The open panel updates or goes away and never sends to the wrong question. (Task 6)
2. **A named file is missing, outside the worktree, or too large.** The other files still open and the panel names the one that didn't. (Tasks 3 and 5)
3. **The final turn had no text.** An older turn's message must not appear as the document. (Tasks 2 and 3)
4. **The host is older and sends no document ID.** The question still opens, using today's name matching or a document made from the question. (Tasks 4 and 6)
5. **Many questions without files.** Last messages must not crowd real previews out of the library. (Task 3)

## File map

| File | Responsibility |
| --- | --- |
| `Sources/GrafttyKit/Teams/AgentResponseCapture.swift` | Return the turn's full final message |
| `Sources/GrafttyKit/Teams/AttentionFileHandoff.swift` | Carry that message on the stop event |
| `Sources/GrafttyKit/Files/QuestionPreview.swift` (new) | Choose and publish a question's document |
| `Sources/GrafttyProtocol/SidebarNavigation.swift` | `SidebarAgentStop.questionPreviewID` |
| `Sources/GrafttyCommandUI/QuestionDocument.swift` (new) | Find a question's collection among offers, on every client |
| `Sources/GrafttyCommandUI/WorktreeQuestionPanel.swift` (new) | The answer panel's contents |
| `Sources/Graftty/Views/FilePreviewWindow.swift` | Host the panel, track each window's question |
| `Sources/Graftty/Views/WorktreeQuestionPreview.swift` (new) | Replace the Mac sheet, open the window |

---

### Task 1: Tell agents to preview documents for review

**Files:**
- Modify: `Sources/GrafttyKit/Teams/TeamHookRenderer.swift` (`skillGuidance`)
- Modify: `Sources/GrafttyKit/AgentPlugins/codex/plugins/graftty/skills/graftty/SKILL.md` ("Explicit attention")
- Modify: `Sources/GrafttyKit/AgentPlugins/codex/plugins/graftty/skills/graftty-preview/SKILL.md` (intro). Claude's copy links to these files.
- Test: `Tests/GrafttyKitTests/Teams/TeamHookRendererTests.swift`, `Tests/GrafttyKitTests/Teams/AgentPluginInstallerTests.swift`

- [ ] **Step 1: Write the failing tests**

```swift
@Test("@spec PREVIEW-3.2: When an agent session starts, the application shall instruct agents to run graftty preview on every document they create for the user to review and to name it in the files of any question about it.")
func asksForDocumentPreviews() throws {
    for runtime in [TeamHookRuntime.codex, .claude] {
        let context = try additionalContext(from: TeamHookRenderer.sessionStart(runtime: runtime))
        #expect(context.contains("When you create a document for the user to review, always run `graftty preview` on it"))
        #expect(context.contains("name it in `attention.files`"))
    }
}
```

In `AgentPluginInstallerTests`, for each `preparedSkillTexts(named:)` of `graftty` and `graftty-preview`, expect the same first phrase.

- [ ] **Step 2: Run them.** `scripts/swiftpm test --filter "TeamHookRendererTests|AgentPluginInstallerTests"`. Expected: both new checks FAIL.
- [ ] **Step 3: Add this copy** to the guidance and both skills: "When you create a document for the user to review, always run `graftty preview` on it, including designs, plans and reports written in Markdown. If you are asking about it, also name it in `attention.files`; the user reads it beside the question." In the `graftty` skill, replace the "When the question is about specific files" sentence with this and keep the limits (four paths, 200 characters each).
- [ ] **Step 4: Rerun.** Expected: PASS.
- [ ] **Step 5: Regenerate specs and commit** `feat(agents): always preview documents for review (PREVIEW-3.2)`.

### Task 2: Carry the agent's full last message on a stop

**Files:**
- Modify: `AgentResponseCapture.swift`, `AttentionFileHandoff.swift` (`AttentionFileStopEvent`, `stop(...)`), `Sources/GrafttyCLI/Team.swift:265`
- Test: `Tests/GrafttyKitTests/Teams/AgentFinalMessageTests.swift` (new)

**Interfaces — Produces:**

```swift
public struct AgentFinalMessage: Codable, Sendable, Equatable {
    public static let maximumBytes = 64 * 1024
    public let text: String        // cut on a character boundary
    public let timestamp: Double   // timeIntervalSinceReferenceDate, from the transcript record
}
// AgentResponseCapture
@discardableResult public func capture(/* existing parameters */) throws -> AgentFinalMessage?
// AttentionFileStopEvent
public var finalMessage: AgentFinalMessage? = nil
// AttentionFileHandoff.stop gains: finalMessage: AgentFinalMessage? = nil
```

`capture` returns a value only when `turnCompleted` is true. `WorktreeHistory.AgentResponse` keeps its 4,000-character limit, so state files do not grow. `Cursor` needs an optional copy of the full last message, because Claude's final text can be read at an earlier tool boundary.

- [ ] **Step 1: Write failing tests** using a temporary JSONL transcript:
  - `finalMessageKeepsLongDesigns`: a 10,000-character reply returns with `text.count == 10_000`, while the queued history response has 4,000.
  - `finalMessageSurvivesAnEarlierCapture`: capture with `turnCompleted: false`, then `true`; the second call returns the text.
  - `finalMessageIsBounded`: a 100 KB reply of `é` returns at most 65,536 bytes of valid text.
  - `stopWithoutMessageDecodes`: a stop event JSON without `finalMessage` decodes with nil.
- [ ] **Step 2: Run** `scripts/swiftpm test --filter AgentFinalMessageTests`. Expected: compile failure, then FAIL.
- [ ] **Step 3: Implement.** In `Team.swift`, keep the captured value and pass it to the file handoff's `stop`.
- [ ] **Step 4: Rerun, plus** `--filter "AgentResponseCapture|AttentionFileHandoff"`. Expected: PASS.
- [ ] **Step 5: Commit** `feat(agents): keep the full final message with a stopped turn`.

### Task 3: Publish a document for every question

**Files:**
- Create: `Sources/GrafttyKit/Files/QuestionPreview.swift`
- Modify: `RemoteOpenStore.swift`, `WorktreePreviewCatalog.swift`, `SidebarNavigation.swift` (`SidebarAgentStop`), `WorktreeEntry.swift`
- Modify: `Sources/Graftty/GrafttyApp.swift:1027` and `Sources/GrafttyKit/Host/HostMaintenance.swift:252` (file handoff stops), and both hosts' socket-fallback callers of `recordStoppedTurn`
- Test: `Tests/GrafttyKitTests/Files/QuestionPreviewTests.swift` (new)

**Interfaces — Consumes:** `AgentFinalMessage` (Task 2). **Produces:**

```swift
// SidebarAgentStop. Not part of `occurrence`, so answers and dismissals are unaffected.
public var questionPreviewID: UUID?

public enum QuestionPreview {
    public struct Request: Sendable {
        public let worktree: String
        public let paneSessionName: String
        public let files: [String]          // as the agent wrote them
        public let turnStartedAt: Date?     // the asking agent's latest user input
        public let stoppedAt: Date
        public let finalMessage: AgentFinalMessage?
    }
    /// The collection to show, and the sources to live-reload when files were published.
    public struct Result: Sendable { public let id: UUID; public let followed: [(url: URL, snapshot: FilePreviewLoader.Snapshot)] }
    public static func publish(_ request: Request, scope: FilePreviewLoader.Scope, store: RemoteOpenStore) async throws -> Result?
}
// WorktreeEntry: stamps unseenAgentStop and lastAgentStop only when the occurrence matches.
@discardableResult public mutating func setQuestionPreview(_ id: UUID, for occurrence: SidebarAttentionOccurrence) -> Bool
```

Order used by `publish`:

1. Resolve `files` against the worktree and read each separately, so one bad path does not lose the rest. If the pane's newest collection was created between `turnStartedAt` and `stoppedAt` and contains the same names and bytes, reuse it. Otherwise publish the readable files.
2. If none are readable, use the pane's newest collection from that same window. Skip this when `turnStartedAt` is nil.
3. Otherwise publish `finalMessage` as `Last message.md`, unless it is older than `turnStartedAt`. Replace that pane's previous `Last message.md` collection.
4. Otherwise return nil.

Publish through the catalog without touching live delivery entries, so a question never cancels or creates an automatic mobile offer. Publishing runs after the stop is recorded and off the main actor. Then stamp the ID through the same state and save path as the stop. A failure is logged and leaves the ID nil.

- [ ] **Step 1: Write failing tests**

```swift
@Test("@spec CONTEXT-129: When an agent stops with a question that names files, the host shall publish the readable files as a worktree preview, reuse an identical preview from the same turn, and link that preview to the question.")
@Test("@spec CONTEXT-130: When an agent stops with a question and no named file is readable, the host shall link the preview opened during that turn, or else publish the agent's last message from that turn as the question's document.")
```

  Cover, in a temporary worktree with an in-memory `RemoteOpenStore()`:
  - two named files give one collection with those filenames in order;
  - `["design.md", "missing.md", "../outside.md"]` publishes only `design.md`;
  - an identical preview from this turn is reused, and `store.list` has one collection;
  - the same file with different bytes publishes a new collection;
  - with no files, a preview from this turn wins over the message, and one from before `turnStartedAt` does not;
  - a message older than `turnStartedAt` returns nil;
  - three message-only questions leave one `Last message.md` for the pane, and an earlier real preview is still listed;
  - `setQuestionPreview` returns false for another occurrence, and a `SidebarAgentStop` without the key decodes.
- [ ] **Step 2: Run** `scripts/swiftpm test --filter QuestionPreviewTests`. Expected: FAIL.
- [ ] **Step 3: Implement**, then call it from both hosts. The headless host passes its `excluding:` directories, as `HeadlessHostPreview.swift` does. Pass `followed` to each host's `FilePreviewLiveReload.follow`.
- [ ] **Step 4: Rerun, plus** `--filter "RemoteOpenStoreTests|WorktreePreviewCatalogTests|PreviewRevisionTests|HostMaintenance"`. Expected: PASS.
- [ ] **Step 5: Regenerate specs and commit** `feat(context): give every question a document (CONTEXT-129, CONTEXT-130)`.

### Task 4: Use the link on mobile, and share the lookup

**Files:**
- Create: `Sources/GrafttyCommandUI/QuestionDocument.swift`, moving `DecisionPreview` out of `Sources/GrafttyMobileKit/Session/RemoteImageOffers.swift`
- Modify: `SidebarWorktreeContext.swift`, `MobileHomeHub.swift`, `MobileWorktreeDecision.swift`, `MobileHomeHubView.swift`
- Test: `Tests/GrafttyCommandUITests/QuestionDocumentTests.swift` (new). Move the matching tests out of `RemoteImageOffersTests.swift`.

**Interfaces — Consumes:** `questionPreviewID` (Task 3). **Produces:**

```swift
// SidebarWorktreeContext
public let questionPreviewID: UUID?

public struct QuestionDocument: Equatable {
    public let collection: WorktreePreviewCollection
    public let index: Int          // first offer named in questionFiles, else 0
    public let opensFirst: Bool    // always true for a linked document
    public static func hasReference(in context: SidebarWorktreeContext) -> Bool   // true when an ID is present
    public static func match(in offers: [RemoteOpenOffer], context: SidebarWorktreeContext, device: RemoteDeviceID?) -> Self?
    /// Named files absent from `collection`, by filename.
    public static func missingFiles(in collection: WorktreePreviewCollection, context: SidebarWorktreeContext) -> [String]
}
```

`match` returns the collection with `questionPreviewID` when it is listed. Without an ID, it keeps today's rules exactly.

- [ ] **Step 1: Write failing tests:** an ID match ignores the pane alias, filename text and the `createdAt <= stoppedAt` limit; an ID that isn't listed falls back to name matching; the index selects the named file; `missingFiles` returns `["missing.md"]`; the moved legacy tests pass unchanged.
- [ ] **Step 2: Run** `scripts/swiftpm test --filter QuestionDocumentTests`. Expected: FAIL.
- [ ] **Step 3: Implement.** Mobile Home's `MobileHomePreviewReference.offer(in:for:)` checks the ID first. A linked `Last message.md` opens first in the decision view but does not add an attachment row on Home.
- [ ] **Step 4: Rerun, then build mobile** with `xcodebuild build-for-testing -project Apps/GrafttyMobile/GrafttyMobile.xcodeproj -scheme GrafttyMobile -destination 'generic/platform=iOS Simulator'`. `swift test` does not compile UIKit code. Expected: PASS and BUILD SUCCEEDED.
- [ ] **Step 5: Commit** `feat(mobile): open the document linked to a question`.

### Task 5: Answer panel in the Mac preview window

**Files:**
- Create: `Sources/GrafttyCommandUI/WorktreeQuestionPanel.swift`
- Modify: `Sources/Graftty/Views/FilePreviewWindow.swift`
- Test: `Tests/GrafttyTests/Views/FilePreviewQuestionTests.swift` (new)

**Interfaces — Consumes:** `QuestionDocument.missingFiles` (Task 4). **Produces:**

```swift
package struct WorktreeQuestionPanel: View {
    package init(context: SidebarWorktreeContext, missingFiles: [String])
}
@MainActor struct PreviewQuestion {
    let context: SidebarWorktreeContext
    let actions: WorktreeContextActions?
    let store: WorktreeDecisionStore      // shared drafts
    let onClose: () -> Void
}
// FilePreviewWindows; `path` is the window's worktree key, including "remote-preview:…" keys
func setQuestion(_ question: PreviewQuestion?, for path: String)
func question(for path: String) -> PreviewQuestion?
enum PreviewQuestionLayout { static func isSideBySide(width: CGFloat) -> Bool }   // width >= 640
```

The panel holds the scrolling `WorktreeContextAsk` with `files: []`, since the document is already beside it, then the launch evidence. When `missingFiles` is not empty, it starts with "Couldn't open missing.md." Keep `FilePreviewTray` at one stable position in the view tree when the layout flips, or Quick Look is torn down and the document reloads.

- [ ] **Step 1: Write failing tests**

```swift
@Test("@spec PREVIEW-1.36: While a worktree question is waiting, its Mac preview window shall show the question, choices, reply field and Send beside the document, or below it when the window is narrower than 640 points, and keep them in place while the user changes files.")
@Test("@spec PREVIEW-1.37: If a file named by a question cannot be previewed, then the Mac preview window shall name that file and keep the question answerable.")
```

  Assert: `isSideBySide` is false at 639 and true at 640; the question survives `model.entry` changing; resizing across 640 keeps the same `NativeFilePreviewTray` instance; `setQuestion(nil, …)` keeps the window and its entry; closing the window calls `onClose` once; a draft typed in the panel's store is the one the agent card reads.
- [ ] **Step 2: Run** `scripts/swiftpm test --filter FilePreviewQuestionTests`. Expected: FAIL.
- [ ] **Step 3: Implement**, using the window's Ghostty theme for the panel's background and text.
- [ ] **Step 4: Rerun, plus** `--filter "FilePreviewWindowTests|FilePreviewWindowConstraintTests|PreviewChromeTests"`. Expected: PASS.
- [ ] **Step 5: Regenerate specs and commit** `feat(preview): answer a question beside its document (PREVIEW-1.36, PREVIEW-1.37)`.

### Task 6: Replace the Mac sheet

**Files:**
- Create: `Sources/Graftty/Views/WorktreeQuestionPreview.swift`
- Modify: `WorkspaceContentView.swift:93`, `RemoteWorkspaceContentView.swift:94`, `MainWindow.swift`, `Sources/GrafttyCommandUI/WorktreeDecision.swift`
- Test: `FilePreviewQuestionTests.swift`, `Tests/GrafttyCommandUITests/WorktreeContextAskTests.swift`

**Interfaces — Consumes:** Tasks 4 and 5, and `WorktreeDecisionPresentation`. **Produces:**

```swift
extension View {
    func worktreeQuestionPreview(_ context: SidebarWorktreeContext?, previewPath: String,
        actions: WorktreeContextActions?,
        request: ((RemoteOpenRequest) async throws -> RemoteOpenResponse)?) -> some View
}
// FilePreviewWindows
func refreshQuestions(_ current: (String) -> SidebarWorktreeContext?)
```

- When `presentation.isPresented` becomes true, load the matched collection with `FilePreviewCollectionLoader`, record it in history, set the question, and call `show(entry, activate: false)`. A user's click on the banner or sidebar uses `activate: true`.
- If nothing matches within one second, or loading fails, open a local `Question.md` made from the catch-up text, or the question itself. Replace it if the linked document arrives.
- Closing the window calls `presentation.hide()`.
- A question that arrives during the visit does not open a window. If the worktree's window already shows its linked document, set the question on it.
- `MainWindow` calls `refreshQuestions` when its worktree rows change, for every worktree and not only the selected one. A different or missing occurrence removes the panel. After a successful Send, show "Sent" until that happens.
- Capture `actions` when the question is set, so a remote answer still goes to its own host after the user selects another worktree.
- Delete the public Mac `worktreeDecision` overload and the `#if os(macOS)` sizing in `WorktreeDecisionView`. Mobile keeps the sheet.

- [ ] **Step 1: Update CONTEXT-121 and write failing tests.** New text: "When a worktree opens with a pending agent question, the application shall show the question with its document, in the preview window on Mac without taking keyboard focus and in the decision view on mobile, unless closed for that question in this window, allow reopening from the sidebar question or terminal banner, and leave new arrivals in the banner during the same visit."

```swift
@Test("@spec CONTEXT-131: When a question is answered, superseded or dismissed while its Mac preview window is open, the application shall remove the answer panel and keep the document open, whichever worktree is selected.")
```

  Assert: entering opens one window and leaves the terminal window key; closing then re-entering doesn't reopen it, and the banner does; `refreshQuestions` with a newer occurrence removes the panel; an answer sent after another worktree is selected uses the original worktree and occurrence; no match opens `Question.md`; a load failure still shows the panel.
- [ ] **Step 2: Run** `scripts/swiftpm test --filter "FilePreviewQuestionTests|WorktreeContextAskTests"`. Expected: new checks FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Rerun, and build mobile** as in Task 4. Expected: PASS and BUILD SUCCEEDED.
- [ ] **Step 5: Regenerate specs and commit** `feat(preview): open waiting questions in the preview window (CONTEXT-121, CONTEXT-131)`.

### Task 7: Go to worktree button

**Files:**
- Modify: `FilePreviewTray.swift`, `FilePreviewNavigation.swift`, `FilePreviewWindow.swift`, `MainWindow.swift`
- Test: `Tests/GrafttyTests/Views/PreviewChromeTests.swift`

**Interfaces — Produces:**

```swift
// FilePreviewNavigation
var canGoToWorktree = false
var onGoToWorktree: () -> Void = {}
// NativeFilePreviewTray
let goToWorktree: FilePreviewButton      // "arrow.turn.up.left", label and tooltip "Go to worktree"
// FilePreviewWindows, observed by MainWindow like inlineTarget
struct WorktreeTarget: Equatable { let id = UUID(); let previewPath: String }
@Published private(set) var worktreeTarget: WorktreeTarget?
func goToWorktree(_ previewPath: String)
```

The button is windowed only and sits directly left of the worktree picker, or of the plain worktree label when there is one worktree. The active `MainWindow` resolves the path to a local worktree, or a `remote-preview:` key to its paired Mac and path. It selects the worktree through the existing functions, then activates Graftty and brings its window forward. The preview stays open.

- [ ] **Step 1: Write failing tests**

```swift
@Test("@spec PREVIEW-1.38: When the user clicks Go to worktree in a Mac preview window, the application shall bring Graftty forward on that preview's worktree, local or remote, and leave the preview open.")
```

  Assert: the button's `frame.maxX` is at most the picker's `minX`, at 480 and 900 points wide; it is hidden in the inline tray; clicking it publishes the entry's path once and keeps the window; it is disabled when the worktree no longer exists; "Show in Terminal" still calls only `onShowInTerminal`.
- [ ] **Step 2: Run** `scripts/swiftpm test --filter PreviewChromeTests`. Expected: FAIL.
- [ ] **Step 3: Implement**, including `sameMenuInputs` and theme tinting for the new control.
- [ ] **Step 4: Rerun, plus** `--filter "FilePreviewWindowTests|PreviewInteractionTests"`. Expected: PASS.
- [ ] **Step 5: Regenerate specs and commit** `feat(preview): go to a preview's worktree in Graftty (PREVIEW-1.38)`.

### Task 8: Check it in the app and open the PR

- [ ] **Step 1: Run** the suites named above together, `scripts/generate-specs.py --check`, and `scripts/check-linux-test-allowlist.py`. Expected: all pass.
- [ ] **Step 2: Use an isolated dev instance**, never the live app or its zmx sessions. Check: a question naming a Markdown file; one with no file; one naming a missing file; closing and reopening with a draft; answering after switching worktrees; resizing across 640 points; the new button; light and dark themes. Save screenshots.
- [ ] **Step 3: Run** `/code-review xhigh --fix`, then rerun Step 1.
- [ ] **Step 4: Push and open a draft PR** with the screenshots. Confirm CI, including iOS and Linux.
