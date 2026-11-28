# Worktree Sidebar Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Replace the gallery tile and the Context panel with one sidebar column: a purpose block, nested agent cards whose background is the agent's conversation map, requests on the asking card, forge marks on every map, and an iPad workspace that matches the Mac.

**Architecture:** The conversation map stays in `GrafttyCommandUI` and keeps reading `ScrollbackMapModel`; a new wide presentation of the same model becomes the card background. New facts (role, parent, purpose changes, forge events) are recorded on the host in `GrafttyKit`, carried in optional fields of `GrafttyProtocol` types, and read by Mac and mobile views alike. Removals come last, per platform, once that platform's cards answer all three wants.

**Tech Stack:** Swift 6, SwiftUI (AppKit and UIKit hosts), Swift Testing, `scripts/swiftpm`, `xcodebuild` for the iOS simulator.

**Spec:** `docs/superpowers/specs/2026-11-28-worktree-sidebar-design.md`

## Global Constraints

- Every new field on a wire or persisted type is optional and decodes when absent; phones and hosts run different versions.
- Each task writes its `@spec` requirement as a Swift Testing title in EARS form, with no literal double quotes in the title, sees it fail, then passes it. Run `scripts/generate-specs.py` after any `@spec` change.
- Run Mac tests with `scripts/swiftpm test --filter ...`; never `--skip-build`.
- Code under `#if canImport(UIKit)` is only checked by the iOS simulator run. New mobile test files must be added to `Apps/GrafttyMobile/GrafttyMobile.xcodeproj`, and each new test's own pass line must be confirmed.
- Mark colours come from `ScrollbackMapPalette` unchanged: `input` (orange), `peer` (blue, the agent's replies), `incomingPeer` (purple). Forge lines use the theme foreground at low opacity, and the palette's red only for a failed CI result.
- A spec is deleted with its test in the same task that removes the behaviour.
- No task deletes the Context panel, the mobile drawer or their specs for a platform before Tasks 4 to 6 are done on that platform.
- Commit only when the user has asked. Run `/code-review xhigh --fix` before the PR is updated.

## Review Focus

1. A worktree whose history predates this change: no role, no parent, no purpose-change kind, no forge events. Every card and the purpose block must still render (Tasks 2, 4, 5).
2. An agent with no located messages (new agent, fifth retained pane on iPhone, remote worktree not yet loaded): the card shows its text and no map, with no crash and no empty-height card (Task 4).
3. Two agents asking at once: only the worktree's question has background and options; the other shows its text alone on its own card (Task 6).
4. A host older than the phone, and a phone older than the host: decoding ignores unknown fields and missing ones (Task 2).
5. A message repeated out of order in a terminal, or belonging to another agent: older messages keep their marks (Task 1, done).

---

### Task 1: Prerequisite fixes (done in the working tree)

**Files:**
- Modify: `Sources/GrafttyProtocol/ScrollbackMap.swift` (`locate`, new `anchorRows`)
- Modify: `Sources/GrafttyKit/Teams/WorktreeUserPrompt.swift`
- Test: `Tests/GrafttyProtocolTests/ScrollbackMapTests.swift` (`ScrollbackMapOutOfOrderTests`, CONTEXT-87)
- Test: `Tests/GrafttyKitTests/Model/WorktreeHistoryPersistenceTests.swift` (CONTEXT-16)

- [x] Locate messages on the longest in-order run of latest rows, so a stray early match cannot hide older messages.
- [x] Exclude the startup prompt when launch appends the agent's identity to it.
- [x] **Step 3: Hide startup prompts already stored.** `ScrollbackMap.messages(in:)` and the timeline skip a `.user` event whose text starts with `WorktreeAgentLaunchCommand.bootstrapPrompt`. Because that constant lives in `GrafttyKit`, move the constant's text to `GrafttyProtocol` as `WorktreePromptContent.bootstrapPrompt` and have `WorktreeAgentLaunchCommand.bootstrapPrompt` return it. Test: a timeline built from a history holding such an input yields no message for it.

### Task 2: Record and carry the new facts

**Files:**
- Modify: `Sources/GrafttyProtocol/AgentSessionInfo.swift`
- Modify: `Sources/GrafttyProtocol/WorktreeHistory.swift`
- Create: `Sources/GrafttyProtocol/ForgeEvent.swift`
- Modify: `Sources/GrafttyKit/Teams/ManagedAgent.swift`, the projection that builds `AgentSessionInfo` from it
- Modify: the `context update` request type and its handler (find with `grep -rn "historyEntry" Sources/GrafttyKit Sources/GrafttyCLI`)
- Modify: `Sources/GrafttyKit/PRStatus/PRStatusStore.swift`
- Modify: the Graftty skill text that documents `context update` (find with `grep -rln "historyEntry" Sources/GrafttyKit/**/Resources`)

**Interfaces (Produces):**
- `AgentSessionInfo.parentAgentID: String?`, `.role: String?`, `.previousRoles: [AgentRole]?`, `.startedBy: String?`
- `public struct AgentRole: Codable, Sendable, Equatable { public let text: String; public let timestamp: Double }`
- `WorktreeHistory.purposeChanges: [PurposeChange]?` with `public struct PurposeChange: Codable, Sendable, Equatable, Identifiable { id: UUID; title: String; timestamp: Double }`, capped at 32, oldest dropped.
- `public struct ForgeEvent: Codable, Sendable, Equatable, Identifiable { public enum Kind: String, Codable, Sendable { case opened, pushed, merged, closed }; id: UUID; kind: Kind; timestamp: Double; commit: String?; title: String?; checks: String? }`
- `WorktreeHistory.forgeEvents: [ForgeEvent]?`, capped at 64, oldest dropped.
- `WorktreeHistory.mutating func record(forge:)`, `mutating func updateChecks(_:forCommit:)`, `mutating func record(purposeChange:)`

- [ ] **Step 1: Failing tests** for: decoding each type with the new fields absent; a role update for an agent replacing `role` and appending the old one to `previousRoles` with its time; `role` longer than 80 characters rejected with the existing bounds error style; a purpose change in a report appending one `PurposeChange` and an unchanged purpose appending none; `PRStatusStore` producing `opened` on the first PR sighting, `pushed` when `headSHA` changes, `merged`/`closed` on state change, and `updateChecks` when only `checks` changes; the caps.
- [ ] **Step 2:** Run and see them fail.
- [ ] **Step 3: Implement.** The role is attributed with the `agentID` the handoff already carries. `startedBy` is the parent agent's name when the parent is in this worktree, else the worktree origin's label. The role fallback (first sentence of `initialPrompt`, at most 80 characters, never the bootstrap prompt) is computed on the host when `role` is nil and sent as `role`, so the prompt itself never leaves the host.
- [ ] **Step 4:** Tests pass; update the skill text to describe `role`; regenerate specs.

### Task 3: Wide conversation map

**Files:**
- Create: `Sources/GrafttyCommandUI/ConversationMapCanvas.swift`
- Modify: `Sources/GrafttyCommandUI/ScrollbackMapOverlay.swift` (expose what the canvas needs; no behaviour change to the strip)
- Test: `Tests/GrafttyCommandUITests/ConversationMapCanvasTests.swift`

**Interfaces (Produces):**
- `public struct ConversationMapBlock: Equatable, Identifiable { id: String; kind: Kind; frame: CGRect; lines: [CGRect] }` with `enum Kind { case input, reply, incoming, forge(failed: Bool) }`
- `public enum ConversationMapLayout { public static func blocks(map: ScrollbackMap, entries: [String: ScrollbackMapEntry], forge: [ForgeEvent], viewport: ScrollbackViewport, size: CGSize, topInset: CGFloat) -> [ConversationMapBlock] }`
- `public static func forgeRow(for event: ForgeEvent, marks: [(row: Int, timestamp: Double)], totalRows: Int) -> Int?` (nil when the event precedes every timed mark)
- `public struct ConversationMapCanvas: View` taking a `ScrollbackMapModel`, `[ForgeEvent]`, a palette, `topInset`, and `onJump: (String) -> Void`.

- [ ] **Step 1: Failing tests** for layout: a block's `y` uses the tile rail's `.recent` scale; line count is `ceil(characters / 60)` clamped to 1...12, cut to what fits before the next block; lines are 2 points tall at a 3 point pitch, full lines 70 to 88 percent of the width and the last line shorter, chosen deterministically from the event id; `forgeRow` interpolates between the timed marks before and after by elapsed time and returns the last mark's row when the event is newest; a forge event yields one full-width hairline block; no blocks when the map is nil.
- [ ] **Step 2:** Run and see them fail.
- [ ] **Step 3: Implement** the layout as pure functions and the canvas with `Canvas`. Reply blocks draw at 0.42 opacity, the others at 0.9. The viewport is an outlined band.
- [ ] **Step 4: Pointer behaviour** (Mac and pointer iPad): hover outlines the block under the pointer and shows the existing preview card beside the card via `ScrollbackMapPreviews`; a click on a block calls `onJump` with its event id. Touch: a long press of 0.3 s starts the existing scrub (`mobileInputCard` behaviour) and release jumps. Test hit-testing with `ConversationMapLayout.block(at:in:)`.
- [ ] **Step 5:** Tests pass.

### Task 4: Agent card on the Mac

**Files:**
- Create: `Sources/GrafttyCommandUI/AgentCard.swift`
- Modify: `Sources/Graftty/Views/WorkspaceGallery.swift` (build cards, nesting, ordering)
- Modify: `Sources/GrafttyCommandUI/AgentGalleryTile.swift` (kept until Task 9 for mobile)
- Test: `Tests/GrafttyCommandUITests/AgentCardTests.swift`, `Tests/GrafttyTests/Views/WorkspaceContentViewTests.swift`

**Interfaces (Produces):**
- `public struct AgentCard<Map: View, Footer: View>: View` with `title`, `provider`, `status: AgentTileStatus`, `role: String?`, `startedBy: String?`, `isOnStage`, `depth: Int`, `chatSwitch: Binding<Bool>?`, `map`, `footer`.
- `public enum AgentCardTree { public static func ordered<ID: Hashable>(_ ids: [ID], parent: (ID) -> ID?, isFinished: (ID) -> Bool) -> [(id: ID, depth: Int, orphanedFrom: ID?)] }`

- [ ] **Step 1: Failing tests:** `ordered` places each child after its parent at depth 1 (deeper levels flatten to depth 2), keeps sibling order, and returns a running child of a finished parent at depth 0 with `orphanedFrom`; a card with no role shows no role line; a card with no map content has the text block's height; the state word comes from `AgentTileStatus`.
- [ ] **Step 2:** Run and see them fail.
- [ ] **Step 3: Implement** the card: text block at the top over a scrim, map behind, 12 points of indent per depth, the Chat / Terminal toggle at the top trailing corner when `chatSwitch` is non-nil. A click on a block stages and jumps; a click elsewhere stages; drag reorders among siblings and moves children with the parent (`moveTile` gains a sibling check).
- [ ] **Step 4:** Mac view tests pass. Remove the Mac's floating switch (`StagePaneTopControls.chatSwitch`) and update LAYOUT-2.257.

### Task 5: Purpose block

**Files:**
- Create: `Sources/GrafttyCommandUI/WorktreePurposeBlock.swift`
- Modify: `Sources/Graftty/Views/WorkspaceGallery.swift`
- Test: `Tests/GrafttyCommandUITests/WorktreePurposeBlockTests.swift`

- [ ] **Step 1: Failing tests:** the block shows the title, the `now` summary as one line, and one line per `PurposeChange` oldest first; more than three collapse the older ones behind a count; with no changes recorded only the title and `now` line show; with no brief the block is absent.
- [ ] **Step 2 to 4:** fail, implement, pass. The block sits above the cards in the column.

### Task 6: Requests on cards

**Files:**
- Modify: `Sources/GrafttyCommandUI/AgentCard.swift`, `Sources/GrafttyCommandUI/AttentionAskCard.swift`
- Modify: `Sources/Graftty/Views/WorkspaceGallery.swift`
- Test: `Tests/GrafttyCommandUITests/AgentCardTests.swift`

- [ ] **Step 1: Failing tests:** the card of the session that `context.question(session:)` answers for shows the question; background and options show only when that session is `questionPaneID`; a notice shows as one line with a dismiss control on its agent's card; an agent that is not asking has no footer.
- [ ] **Step 2 to 4:** fail, implement by reusing `AttentionAskCard`'s content in the card footer, pass.

### Task 7: Forge lines on the stage rail

**Files:**
- Modify: `Sources/GrafttyCommandUI/ScrollbackMapOverlay.swift`, `Sources/GrafttyCommandUI/ScrollbackMapPreviews.swift`
- Test: `Tests/GrafttyCommandUITests/ScrollbackMapOverlayTests.swift`

- [ ] **Step 1: Failing tests:** a forge event yields a hairline across the strip at `forgeRow`; scrubbing over it previews the PR title, short commit and checks; clicking jumps to its row; an event older than the agent's first timed mark draws nothing.
- [ ] **Step 2 to 4:** fail, implement, pass.

### Task 8: iPad matches the Mac

**Files:**
- Modify: `Sources/GrafttyMobileKit/UI/MultiPaneDetailView.swift`, `IPadWorktreeIdentityBar.swift`, `MobileAgentGallery.swift`
- Test: `Tests/GrafttyMobileKitTests/` (simulator)

- [ ] **Step 1: Audit.** Run the iPad simulator and the Mac build side by side for: lone pane, split stage, asking agent, empty worktree, remote worktree. Write the differences as a checklist at the end of this plan before changing code.
- [ ] **Step 2: Failing tests** for each difference that is a rule: a lone pane has no pane header (`stagePaneHeader` returns nothing unless split); the switch is on the card; the header is one bar and the stage and column share a top edge; the column has no toggle of its own; the request banner is gone when the asking agent has a card.
- [ ] **Step 3 to 4:** implement, simulator tests pass, confirm each new test's pass line.
- [ ] **Step 5:** Verify the Chat / Terminal switch changes the pane's view on iPad; fix if not, with a test first.

### Task 9: iPhone gallery

**Files:**
- Modify: `Sources/GrafttyMobileKit/UI/MobileAgentGallery.swift`, `CompactAgentBar.swift`
- Test: `Tests/GrafttyMobileKitTests/`

- [ ] **Step 1: Failing tests:** the gallery screen starts with the purpose block; a nested card follows its parent and carries a parent label; a tap stages; the toggle is in the agent's name bar when the staged agent offers Chat.
- [ ] **Step 2 to 4:** fail, implement with `AgentCard` and `ConversationMapCanvas` in place of `MobileTerminalPreview`, pass on the simulator.

### Task 10: Removals

**Files:**
- Delete: the Context panel and timeline views (`WorktreeContextPanel.swift`, `WorktreeHistoryContent.swift`, `WorktreeContextNow.swift`, `WorktreeContextNotices.swift`, `MobileWorktreeContextDrawer.swift`, `MobileContextDrawerGesture.swift`) where nothing else uses them; `AgentGalleryTile`, `TerminalTextThumbnail`, `MacTerminalThumbnail`.
- Modify: every call site and toggle; their tests.

- [ ] **Step 1:** List the `@spec` ids that describe removed behaviour with `grep -rn "@spec"` over the deleted files' tests, and delete those tests with the code. LAYOUT-2.259, -2.263, -2.267 and -2.268 go.
- [ ] **Step 2:** Build Mac and iOS; run the full Mac suite and the iOS simulator suite.
- [ ] **Step 3:** `scripts/generate-specs.py`; `scripts/check-linux-test-allowlist.py`.
- [ ] **Step 4:** `/code-review xhigh --fix`, then report to the user for commit and push.
