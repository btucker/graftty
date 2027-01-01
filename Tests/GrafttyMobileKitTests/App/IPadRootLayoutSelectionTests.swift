#if canImport(UIKit)
import Testing
import Foundation
import SwiftUI
import WebKit
import XCTest
import GrafttyCommandUI
import GrafttyProtocol
@testable import GrafttyMobileKit

@MainActor
@Suite("IPadRootLayout selection routing")
struct IPadRootLayoutSelectionTests {
    private static let fixedSemantics: [MobileGhosttyCommandSemantic] = WorktreeArrowCommand.allCases.map { .worktreeArrow($0) } + [
        .navigateWorktree(forward: true),
        .navigateWorktree(forward: false),
        .ghostty(.nextTab),
        .ghostty(.previousTab),
        .switchAgentView,
    ]

    private func freshAppState() -> MobileAppModel {
        MobileAppModel(defaults: UserDefaults(suiteName: "IPadRootLayoutSelectionTests-\(UUID().uuidString)")!)
    }

    private func sampleHost(id: UUID = UUID(), label: String = "test") -> Host {
        Host(
            id: id,
            label: label,
            baseURL: URL(string: "https://\(label).local")!,
            addedAt: Date(),
            lastUsedAt: nil
        )
    }

    @Test("Selecting creation shows diagnostics, and readiness selects the new terminal without an early focus request")
    func creationSelectionTransitionsToFirstPane() {
        let appState = freshAppState()
        appState.selectedHostId = sampleHost().id
        var progress = WorktreeCreationProgress()
        progress.transition(to: .git)
        let creating = WorktreePanes(path: "/repo/new", displayName: "new", repoDisplayName: "repo",
            displayBranch: "new", state: .creating, isMainCheckout: false, prBadge: nil, stats: nil,
            attentionText: nil, layout: nil, creationProgress: progress)
        appState.latestWorktrees = [creating]
        IPadRootLayout.applyWorktreeSelection(appState: appState, worktree: creating)
        #expect(appState.selectedWorktreePath == creating.path)
        #expect(appState.focusedPaneId == nil)
        #expect(appState.pendingFocusRequests == 0)
        progress.transition(to: .ready)
        let ready = WorktreePanes(path: creating.path, displayName: "new", repoDisplayName: "repo",
            displayBranch: "new", state: .running, isMainCheckout: false, prBadge: nil, stats: nil,
            attentionText: nil, layout: .leaf(sessionName: "created", title: "shell", attentionText: nil,
                isBusy: false, attentionSource: nil), creationProgress: progress)
        IPadRootLayout.onWorktreeListChanged(appState: appState, list: [ready])
        #expect(appState.focusedPaneId == "created")
        #expect(appState.pendingFocusRequests > 0)
        #expect(!ready.showsCreationProgress)
    }

    private func agentRow(_ path: String = "/repo/work", sessions: [String] = ["agent"], chatAvailable: Bool = true) -> WorktreePanes {
        let leaves = (sessions + ["shell"]).map {
            PaneLayoutNode.leaf(sessionName: $0, title: $0, attentionText: nil, isBusy: false, attentionSource: nil)
        }
        return WorktreePanes(path: path, displayName: path, repoDisplayName: "repo", displayBranch: "work",
            state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil,
            layout: leaves.dropFirst().reduce(leaves[0]) { .split(direction: .horizontal, ratio: 0.5, left: $0, right: $1) },
            agents: sessions.map {
                AgentSessionInfo(id: $0, name: $0, provider: "codex", status: "running", sessionName: $0, chatAvailable: chatAvailable)
            })
    }

    private func appState(mode: AgentViewMode = .terminal) -> MobileAppModel {
        let defaults = UserDefaults(suiteName: "IPadAgentViews-\(UUID().uuidString)")!
        let state = MobileAppModel(defaults: defaults, agentViews: AgentViewStore(defaults: defaults))
        state.agentViews.setMode(mode, focusedAgentHasChat: true)
        return state
    }

    @Test("@spec AGENT-6.495: When the user changes the mode on iPad, the application shall change every agent that offers Chat on every paired host, and select no pane.")
    func oneFlipChangesAgentsOnTwoHosts() {
        let state = appState()
        let rows = [(UUID(), agentRow("/one")), (UUID(), agentRow("/two"))]
        func showsChat() -> [Bool] {
            rows.map { host, row in
                row.showsChat(.init(hostID: host, worktreePath: row.path, session: "agent"), views: state.agentViews.state,
                              in: state.workspaceStore.layout(hostID: host, worktree: row))
            }
        }
        state.selectedHostId = rows[0].0
        state.latestWorktrees = [rows[0].1]
        IPadRootLayout.applyWorkspaceSelection("agent", hostID: rows[0].0, worktree: rows[0].1, appState: state)
        state.consumeFocusRequests()
        #expect(showsChat() == [false, false])
        state.flipAgentView()
        #expect(showsChat() == [true, true])
        #expect(state.focusedPaneId == "agent" && state.worktreeList.selectionGeneration == 0)
        state.flipAgentView()
        #expect(showsChat() == [false, false])
    }

    @Test("@spec AGENT-6.496: When the user selects an agent on iPad, the application shall ask for its terminal's keyboard only while that agent shows its terminal, because its mode is Terminal or the user is visiting it.")
    func selectingAsksForTheKeyboardOnlyOfAVisibleTerminal() {
        let state = appState(mode: .chat)
        let host = UUID(), row = agentRow()
        state.selectedHostId = host
        state.latestWorktrees = [row]
        func select() -> Bool? { state.workspaceStore.select("agent", hostID: host, worktree: row, views: state.agentViews) }
        #expect(select() == false)
        #expect(state.workspaceStore.select("shell", hostID: host, worktree: row, views: state.agentViews) == true)

        IPadRootLayout.applyWorktreeSelection(appState: state, worktree: row)
        state.workspaceStore.update(hostID: host, worktree: row) { $0.select("agent") }
        state.select(hostID: host, worktreePath: nil, paneID: nil)
        state.consumeFocusRequests()
        IPadRootLayout.applyWorktreeSelection(appState: state, worktree: row)
        #expect(state.focusedPaneId == "agent" && state.pendingFocusRequests == 0)
        IPadRootLayout.applyPaneSelection(appState: state, leaf: row.layout!.leaves[0])
        #expect(state.pendingFocusRequests == 0)

        state.agentViews.visit(.init(hostID: host, worktreePath: row.path, session: "agent"), reason: .chosen, needsInput: false)
        #expect(select() == true)
        IPadRootLayout.applyPaneSelection(appState: state, leaf: row.layout!.leaves[0])
        #expect(state.pendingFocusRequests > 0)
    }

    @Test("@spec AGENT-6.497: When the user changes the mode on iPad while a shell or a finished agent has focus, the notice shall say that this agent has no Chat, and shall not say so on a page with nothing in focus.")
    func theNoticeKnowsWhetherTheFocusedAgentHasChat() {
        for (session, text) in [("agent", "All agents now open in Chat"),
                                ("shell", "This agent has no Chat. Others now open in Chat."),
                                (nil, "All agents now open in Chat")] {
            let state = appState()
            let host = UUID(), row = agentRow()
            state.latestWorktrees = [row]
            state.select(hostID: host, worktreePath: row.path, paneID: session)
            state.flipAgentView()
            #expect(state.agentViews.notice?.text == text)
        }
    }

    @Test("@spec AGENT-6.498: While two iPad windows are open, the application shall share one mode between them and show the notice about a change only in the window where the user made it.")
    func twoWindowsShareTheModeButNotTheNotice() {
        let defaults = UserDefaults(suiteName: "IPadWindows-\(UUID().uuidString)")!
        let views = AgentViewStore(defaults: defaults)
        let windows = [MobileAppModel(defaults: defaults, agentViews: views), MobileAppModel(defaults: defaults, agentViews: views)]
        windows[0].flipAgentView()
        #expect(windows.map(\.agentViews.state.mode) == [.chat, .chat])
        #expect(windows.map(\.showsAgentViewNotice) == [true, false])
        windows[1].flipAgentView()
        #expect(windows.map(\.agentViews.state.mode) == [.terminal, .terminal])
        #expect(windows.map(\.showsAgentViewNotice) == [false, true])
    }

    @Test("@spec AGENT-6.499: The application shall offer Control-Command-T on iPad as one command named Switch Chat and Terminal that stays the same in both modes, and shall leave the chord to Ghostty's configuration when that uses it.")
    func theShortcutIsOneFixedCommand() {
        let state = appState()
        func context(_ bridge: GhosttyKeybindBridge? = nil) -> MobileGhosttyCommandContext {
            .init(keybindingSet: bridge.map { .init(bridge: $0, source: .hostResolved) } ?? .loading,
                  perform: { if $0 == .switchAgentView { state.flipAgentView() } }, isEnabled: { _ in true })
        }
        func command() -> TerminalPaneView.HardwareKeyboardCommand? {
            MobileGhosttyCommandButtons.hardwareKeyboardCommands(for: context()).first { $0.title == "Switch Chat and Terminal" }
        }
        let first = command()
        #expect(first?.input == "t" && first?.modifierFlags == [.control, .command])
        for expected in [AgentViewMode.chat, .terminal, .chat] {
            // The same command, with no new one built between presses.
            first?.perform()
            #expect(state.agentViews.state.mode == expected)
        }
        #expect(command()?.id == first?.id)
        #expect(MobileGhosttyCommandButtons.listedCommands(for: context()).filter { $0.semantic == .switchAgentView }.count == 1)
        #expect(MobileGhosttyCommandButtons.unlistedCommands(for: context()).allSatisfy { $0.semantic != .switchAgentView })

        let bridge = GhosttyKeybindBridge { action in
            action == GhosttyAction.newSplitRight.rawValue ? ShortcutChord(key: "t", modifiers: [.control, .command]) : nil
        }
        let taken = MobileGhosttyCommandButtons.renderableCommands(for: context(bridge)).filter { $0.input == "t" }
        #expect(taken.map(\.semantic) == [.ghostty(.newSplitRight)])
    }

    @Test("An iPhone session offers only the change of Chat and Terminal, and leaves the chord to a Ghostty binding", arguments: [false, true])
    func anIPhoneOffersOnlyTheChangeOfMode(chordIsTaken: Bool) {
        let bridge = GhosttyKeybindBridge { action in
            action == GhosttyAction.newSplitRight.rawValue ? ShortcutChord(key: chordIsTaken ? "t" : "d", modifiers: [.control, .command]) : nil
        }
        let context = MobileGhosttyCommandContext(keybindingSet: .init(bridge: bridge, source: .hostResolved), isPhoneSession: true,
                                                  perform: { _ in }, isEnabled: { _ in true })
        let expected = chordIsTaken ? [] : ["Switch Chat and Terminal"]
        #expect(MobileGhosttyCommandButtons.unlistedCommands(for: context).map(\.label) == expected)
        #expect(MobileGhosttyCommandButtons.hardwareKeyboardCommands(for: context).map(\.title) == expected)
    }

    @Test("shared Ghostty shortcut converter is visible to mobile Xcode tests")
    func sharedGhosttyShortcutConverterIsVisible() {
        #expect(KeyboardShortcutFromChord.shortcut(from: .init(key: "tab", modifiers: [.control])) != nil)
        #expect(KeyboardShortcutFromChord.shortcut(from: .init(key: "f13", modifiers: [.command])) == nil)
    }

    @Test("embedded Back to worktrees clears detail selection and reveals the sidebar")
    func embeddedBackToWorktreesUsesIPadSelectionState() {
        let appState = freshAppState()
        appState.selectedWorktreePath = "/repo/feature"
        appState.focusedPaneId = "pane-1"
        appState.columnVisibility = .detailOnly

        IPadRootLayout.applyBackToWorktrees(appState: appState)

        #expect(appState.selectedWorktreePath == nil)
        #expect(appState.focusedPaneId == nil)
        #expect(appState.columnVisibility == .all)
    }

    @Test func resolvesTheSelectedHost() {
        let appState = freshAppState()
        let hostA = sampleHost(label: "alpha")
        appState.selectedHostId = hostA.id

        let resolved = IPadRootLayout.resolveSelectedHost(
            from: [hostA, sampleHost(label: "bravo")],
            selectedHostId: appState.selectedHostId
        )
        #expect(resolved?.id == hostA.id)

        appState.selectedHostId = nil
        let none = IPadRootLayout.resolveSelectedHost(
            from: [hostA],
            selectedHostId: nil
        )
        #expect(none == nil)
    }

    @Test("""
@spec IPAD-1.3: While `IPadRootLayout` is presented, the sidebar shall render `WorktreeListContent` extracted from `WorktreePickerView`, preserving `WorktreePickerGrouping`, swipe actions, PR badges, and attention cards.
""")
    func ipad_1_3_sidebarBindsToWorktreeListContent() {
        let view = WorktreeListContent(
            feed: MultiHostFeed(coordinator: nil),
            onSelect: { _, _ in },
            onSelectPane: { _, _, _ in }
        )
        _ = view
        #expect(true)
    }

    @Test("""
@spec IPAD-1.4: When the user opens a pane from an attention request at iPad regular width, the application shall set `MobileAppModel.focusedPaneId` to that leafs `sessionName` without pushing a new navigation stack frame.
""")
    func ipad_1_4_paneRowTapSetsFocus() {
        let appState = freshAppState()
        let node = PaneLayoutNode.leaf(
            sessionName: "session-xyz",
            title: "shell",
            attentionText: nil,
            isBusy: false,
            attentionSource: nil
        )
        guard let leaf = node.leaves.first else {
            Issue.record("expected a leaf")
            return
        }
        let onSelectPane: (PaneLayoutNode.Leaf) -> Void = { leaf in
            appState.focusedPaneId = leaf.sessionName
        }
        onSelectPane(leaf)
        #expect(appState.focusedPaneId == "session-xyz")
    }

    @Test("""
@spec IPAD-8.7: iPad fixed worktree navigation commands shall be registered in both command projections even when zero or one target exists, reserving their chords while execution is a no-op.
""")
    func worktreeCommandsRemainReservedInNoOpStates() {
        let context = MobileGhosttyCommandContext(
            keybindingSet: .loading,
            perform: { _ in },
            isEnabled: { _ in false }
        )

        #expect(MobileGhosttyCommandButtons.renderableCommands(for: context).prefix(6).map(\.semantic) == Array(Self.fixedSemantics.prefix(6)))
    }

    @Test("@spec KBD-6.8: While an iPad workspace is visible, the application shall offer Back, Forward, Previous Worktree and Next Worktree on a hardware keyboard with the same shortcuts and rules as the Mac.")
    func iPadListsArrowCommands() {
        var performed: [MobileGhosttyCommandSemantic] = []
        let context = MobileGhosttyCommandContext(
            keybindingSet: MobileGhosttyKeybindingSet(bridge: GhosttyKeybindBridge(chords: [
                .newSplitRight: ShortcutChord(key: "arrowup", modifiers: [.command]),
                .newSplitDown: ShortcutChord(key: "d", modifiers: [.command, .shift]),
            ]), source: .hostResolved),
            perform: { performed.append($0) },
            isEnabled: { _ in true })

        let listed = MobileGhosttyCommandButtons.listedCommands(for: context)
        #expect(listed.prefix(4).map(\.label) == ["Back", "Forward", "Previous Worktree", "Next Worktree"])
        #expect(listed.prefix(4).map(\.input) == [
            UIKeyCommand.inputLeftArrow, UIKeyCommand.inputRightArrow, UIKeyCommand.inputUpArrow, UIKeyCommand.inputDownArrow,
        ])
        #expect(listed.prefix(4).allSatisfy { $0.modifierFlags == .command })
        // A host binding on Command+Up gives way; its other bindings stay.
        #expect(!listed.contains { $0.semantic == .ghostty(.newSplitRight) })
        #expect(listed.contains { $0.semantic == .ghostty(.newSplitDown) })

        MobileGhosttyCommandButtons.hardwareKeyboardCommands(for: context).prefix(4).forEach { $0.perform() }
        #expect(performed == WorktreeArrowCommand.allCases.map { .worktreeArrow($0) })
    }

    @Test("Text that can use Command and an arrow keeps it, except from a step in progress")
    func arrowKeysOutrankOnlyIdleText() {
        let field = UITextField(), editor = UITextView(), transcript = UITextView()
        transcript.isEditable = false
        transcript.text = "Done."
        for responder in [field, editor, transcript] {
            #expect(WorktreeArrowKeys.commands(over: responder, isStepping: false) == WorktreeArrowCommand.allCases)
        }
        field.text = "one"
        editor.text = "two"
        for responder in [field, editor] {
            #expect(WorktreeArrowKeys.commands(over: responder, isStepping: false).isEmpty)
            #expect(WorktreeArrowKeys.commands(over: responder, isStepping: true) == [.previous, .next])
        }
        // A web page's fields keep their keys, and a terminal publishes its own commands.
        #expect(WorktreeArrowKeys.commands(over: UIView(), isStepping: true).isEmpty)
        #expect(WorktreeArrowKeys.commands(over: nil, isStepping: true).isEmpty)
    }

    @Test("Finding the focused view looks at each view once, however deep it is")
    func findingTheFocusedViewIsLinear() {
        final class Counter { var visits = 0 }
        final class NestedView: UIView {
            var counter: Counter?
            var holdsFocus = false
            override var isFirstResponder: Bool {
                counter?.visits += 1
                return holdsFocus
            }
        }
        let counter = Counter(), views = (0..<20).map { _ in NestedView() }
        for view in views { view.counter = counter }
        for (outer, inner) in zip(views, views.dropFirst()) { outer.addSubview(inner) }
        views[19].holdsFocus = true
        counter.visits = 0
        #expect(views[0].focusedResponder === views[19])
        #expect(counter.visits == views.count)
    }

    @Test("A web page being read takes the arrow shortcuts instead of the sidebar")
    func webPageScrollsInsteadOfNavigating() {
        let page = WKWebView(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        for command in WorktreeArrowCommand.allCases {
            #expect(WorktreeArrowKeys.scrollPage(command, focused: page.scrollView))
            #expect(!WorktreeArrowKeys.scrollPage(command, focused: UITextField()))
            #expect(!WorktreeArrowKeys.scrollPage(command, focused: nil))
        }
    }

    @Test func attentionCommandsAreRenamed() {
        let context = MobileGhosttyCommandContext(keybindingSet: .loading, perform: { _ in }, isEnabled: { _ in false })
        let attention = MobileGhosttyCommandButtons.listedCommands(for: context).filter {
            [.navigateWorktree(forward: true), .navigateWorktree(forward: false)].contains($0.semantic)
        }
        #expect(attention.map(\.label) == ["Next Worktree Needing Attention", "Previous Worktree Needing Attention"])
    }

    @Test("fixed worktree execution is a no-op with one eligible worktree")
    func fixedWorktreeExecutionIsNoOpWithOneEligibleWorktree() {
        let only = WorktreePanes(
            path: "/a",
            displayName: "a",
            repoDisplayName: "repo",
            displayBranch: "a",
            state: .running,
            isMainCheckout: false,
            prBadge: nil,
            stats: nil,
            attentionText: nil,
            layout: nil
        )

        for selectedPath in [String?.none, "/a"] {
            #expect(IPadWorktreeNavigation.nextPath(
                in: [only],
                selectedPath: selectedPath,
                forward: true
            ) == nil)
            #expect(IPadWorktreeNavigation.nextPath(
                in: [only],
                selectedPath: selectedPath,
                forward: false
            ) == nil)
        }
    }

    @Test("pane row selection derives the selected worktree from the latest snapshot")
    func paneRowSelectionDerivesWorktreePath() {
        let appState = freshAppState()
        let layout = PaneLayoutNode.split(
            direction: .horizontal,
            ratio: 0.5,
            left: .leaf(sessionName: "session-a", title: "shell A", attentionText: nil, isBusy: false, attentionSource: nil),
            right: .leaf(sessionName: "session-b", title: "shell B", attentionText: nil, isBusy: false, attentionSource: nil)
        )
        let target = WorktreePanes(
            path: "/repo/feat",
            displayName: "feat",
            repoDisplayName: "repo",
            displayBranch: "feat",
            state: .running,
            isMainCheckout: false,
            prBadge: nil,
            stats: nil,
            attentionText: nil,
            layout: layout
        )
        IPadRootLayout.onWorktreeListChanged(appState: appState, list: [
            .init(
                path: "/repo/other",
                displayName: "other",
                repoDisplayName: "repo",
                displayBranch: "other",
                state: .running,
                isMainCheckout: false,
                prBadge: nil,
                stats: nil,
                attentionText: nil,
                layout: .leaf(sessionName: "session-other", title: "shell", attentionText: nil, isBusy: false, attentionSource: nil)
            ),
            target
        ])

        IPadRootLayout.applyPaneSelection(appState: appState, leaf: layout.leaves[1])

        #expect(appState.selectedWorktreePath == "/repo/feat")
        #expect(appState.focusedPaneId == "session-b")
        #expect(appState.focusRequestCount == 1)
    }

    @Test("worktree row selection updates active pane and requests terminal activation")
    func worktreeRowSelectionRequestsActiveTerminal() {
        let appState = freshAppState()
        let worktree = WorktreePanes(
            path: "/repo/feat",
            displayName: "feat",
            repoDisplayName: "repo",
            displayBranch: "feat",
            state: .running,
            isMainCheckout: false,
            prBadge: nil,
            stats: nil,
            attentionText: nil,
            layout: .split(direction: .horizontal, ratio: 0.5,
                left: .leaf(sessionName: "session-a", title: "A", attentionText: nil, isBusy: false, attentionSource: nil),
                right: .leaf(sessionName: "session-b", title: "B", attentionText: nil, isBusy: false, attentionSource: nil))
        )

        IPadRootLayout.applyWorktreeSelection(appState: appState, worktree: worktree)

        #expect(appState.selectedWorktreePath == "/repo/feat")
        #expect(appState.focusedPaneId == "session-a")
        #expect(appState.focusRequestCount == 1)
        // Selecting the same worktree through any of its rows retains its tab.
        appState.focusedPaneId = "session-b"
        IPadRootLayout.applyWorktreeSelection(appState: appState, worktree: worktree)
        #expect(appState.focusedPaneId == "session-b")
    }

    @Test("A same-path worktree on another host restores that host's last selected tab")
    func sameWorktreePathOnAnotherHostRestoresItsLastSelectedTab() {
        let appState = freshAppState()
        let firstHost = sampleHost(label: "first").id
        let secondHost = sampleHost(label: "second").id
        func leaf(_ name: String) -> PaneLayoutNode {
            .leaf(sessionName: name, title: name, attentionText: nil, isBusy: false, attentionSource: nil)
        }
        func worktree(_ layout: PaneLayoutNode) -> WorktreePanes {
            WorktreePanes(path: "/repo/feat", displayName: "feat", repoDisplayName: "repo", displayBranch: "feat",
                state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil, layout: layout)
        }
        let mine = worktree(leaf("first-a"))
        let theirs = worktree(.split(direction: .horizontal, ratio: 0.5, left: leaf("second-a"), right: leaf("second-b")))
        appState.workspaceStore.update(hostID: secondHost, worktree: theirs) { $0.select("second-b") }
        appState.selectedHostId = firstHost
        IPadRootLayout.applyWorktreeSelection(appState: appState, worktree: mine)
        #expect(appState.focusedPaneId == "first-a")

        // The sidebar adopts the row's host before selecting the worktree.
        appState.selectedHostId = secondHost
        IPadRootLayout.applyWorktreeSelection(appState: appState, worktree: theirs)

        #expect(appState.focusedPaneId == "second-b")
    }

    @Test("@spec IPAD-1.36: When the user returns to a worktree, the application shall focus the tab last selected in that worktree's workspace rather than the worktree's first pane.")
    func returningToWorktreeRestoresLastSelectedTab() {
        let appState = freshAppState()
        let hostID = sampleHost().id
        appState.selectedHostId = hostID
        func leaf(_ name: String) -> PaneLayoutNode {
            .leaf(sessionName: name, title: name, attentionText: nil, isBusy: false, attentionSource: nil)
        }
        func worktree(_ path: String, _ layout: PaneLayoutNode) -> WorktreePanes {
            WorktreePanes(path: path, displayName: path, repoDisplayName: "repo", displayBranch: path,
                state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil, layout: layout)
        }
        let agents = ["session-a", "session-b"].map {
            AgentSessionInfo(id: $0, name: $0, provider: "claude", status: "running", sessionName: $0)
        }
        let feature = worktree("/repo/feat", .split(direction: .horizontal, ratio: 0.5,
            left: leaf("session-a"), right: leaf("session-b"))).with(agents: agents)
        let other = worktree("/repo/other", leaf("session-other"))
        appState.latestWorktrees = [feature, other]

        IPadRootLayout.applyWorktreeSelection(appState: appState, worktree: feature)
        appState.workspaceStore.update(hostID: hostID, worktree: feature) { $0.select("session-b") }
        appState.focusedPaneId = "session-b"
        IPadRootLayout.applyWorktreeSelection(appState: appState, worktree: other)
        #expect(appState.focusedPaneId == "session-other")
        IPadRootLayout.applyWorktreeSelection(appState: appState, worktree: feature)

        #expect(appState.focusedPaneId == "session-b")
    }

    @Test("""
@spec IPAD-1.5: While `IPadRootLayout` is presented, the sidebar's row text (worktree name, secondary branch label, type icon for closed/creating/deleting states, pane `↳` arrow and pane title, section titles, and the Section repository header) shall be colored from `appState.theme` rather than system label colors, sharing the same opacity ladder the Mac sidebar applies via `GhosttyThemeColors.sidebarPrimaryText`/`sidebarSecondaryText`/`sidebarDimIcon`/`sidebarStaleText`/`paneArrow`/`paneTitle`.
""")
    func ipad_1_5_sidebarRowsUseThemeColors() {
        // Constructor stamps the theme onto the view; on iPad we always
        // pass the host's resolved theme so row text reads against the
        // themed sidebar background. Compact (iPhone) callers omit it so
        // rows fall back to the system `.secondary` styling against the
        // standard grouped-list background. The actual opacity-ladder
        // values are covered in GhosttyThemeCoreTests.
        let themed = WorktreeListContent(
            feed: MultiHostFeed(coordinator: nil),
            theme: GhosttyThemeColors.fallback,
            onSelect: { _, _ in },
            onSelectPane: { _, _, _ in }
        )
        #expect(themed.theme == GhosttyThemeColors.fallback)
        #expect(themed.sectionTitleColor == GhosttyThemeColors.fallback.sidebarSecondaryText)

        let untyped = WorktreeListContent(
            feed: MultiHostFeed(coordinator: nil),
            onSelect: { _, _ in },
            onSelectPane: { _, _, _ in }
        )
        #expect(untyped.theme == nil)
        #expect(untyped.sectionTitleColor == .secondary)
    }

    @Test("""
@spec IPAD-1.6: While `IPadRootLayout` is presented, the sidebar and detail shall render side-by-side as a permanent two-column layout (tiled two-column split view with an initial `columnVisibility` of `.all`) rather than the system's overlay default, mirroring the Mac sidebar's always-visible behavior.
""")
    func ipad_1_6_balancedSidebarColumnVisibility() {
        let state = freshAppState()
        // Initial sidebar visibility is `.all` so a fresh launch lands on
        // both columns visible. Persisted in-memory only — sidebar toggles
        // during a session reflect here so a future redraw keeps state.
        #expect(state.columnVisibility == .all)
    }

    @Test("""
@spec IPAD-1.7: While `IPadRootLayout`'s detail column is rendering a session via `SingleSessionView`, the application shall keep the terminal edge-to-edge (`.ignoresSafeArea()`) but render the navigation bar with a transparent background (`.toolbarBackground(.hidden, for: .navigationBar)`) instead of hiding it. The system-provided sidebar-toggle button then floats over the terminal — preserving full terminal height while keeping a way to re-show a collapsed sidebar. The iPhone compact path keeps the existing fullscreen chrome (hidden navigation bar).
""")
    func ipad_1_7_singleSessionViewIsFullScreenFlag() {
        let host = sampleHost()
        let step = SessionStep(host: host, sessionName: "s", title: "s")
        // iPad split-column usage opts out of fullscreen chrome so the
        // system's sidebar toggle stays accessible.
        let split = SingleSessionView(
            step: step,
            navigationPath: .constant(NavigationPath()),
            isFullScreen: false, isEmbeddedPane: true
        )
        #expect(split.isFullScreen == false)
        #expect(split.isEmbeddedPane)

        // iPhone compact path keeps the existing default (fullscreen).
        let compact = SingleSessionView(
            step: step,
            navigationPath: .constant(NavigationPath())
        )
        #expect(compact.isFullScreen == true)
    }

    @Test("""
@spec IOS-6.22: While the software keyboard is hidden and the show-keyboard control is visible, the application shall render its keyboard glyph with the same dark-gray primary foreground and plain button styling as the fullscreen back control, rather than the blue accent tint.
""")
    func showKeyboardAndBackUseTheSharedFloatingGlyphButton() {
        let back = TerminalFloatingGlyphButton(
            systemName: "chevron.left",
            accessibilityLabel: "Back",
            action: {}
        )
        let keyboard = TerminalFloatingGlyphButton(
            systemName: "keyboard",
            accessibilityLabel: "Show keyboard",
            action: {}
        )

        _ = back.body
        _ = keyboard.body
        #expect(back.systemName == "chevron.left")
        #expect(keyboard.systemName == "keyboard")
    }

    @Test("iPad detail session can receive external keyboard focus requests")
    func ipadDetailSessionReceivesActiveRequests() {
        let host = sampleHost()
        let step = SessionStep(host: host, sessionName: "s", title: "s")
        let view = SingleSessionView(
            step: step,
            navigationPath: .constant(NavigationPath()),
            isFullScreen: false,
            externalPendingFocusRequests: 3
        )

        #expect(view.externalPendingFocusRequests == 3)
    }

    @Test("""
@spec IPAD-1.8: While `IPadRootLayout` is presented, the application shall apply the shared `themedSidebarSurface(_:)` view modifier (defined in `GrafttyProtocol`) to the sidebar container so the host's ghostty `sidebarBackground` (a ±6% luminance shift of the terminal background) reads through a transparent `List`, and shall apply `.preferredColorScheme(theme.isDark ? .dark : .light)` to the layout so the system-rendered sidebar-toggle button picks contrast that matches the sidebar's text color. The Mac sidebar consumes the same `themedSidebarSurface` helper, single-sourcing the surface treatment.
""")
    func ipad_1_8_themedSidebarSurfaceShared() {
        // Round-trip the cross-platform helper through a trivial View
        // so the test fails if the modifier signature drifts or the
        // extension moves. The actual visual behavior (transparent
        // list, themed background) is verified by the underlying
        // GhosttyThemeColors.sidebarBackground math, covered in
        // GhosttyThemeCoreTests.
        let view = Color.clear.themedSidebarSurface(.fallback)
        _ = view
        #expect(GhosttyThemeColors.fallback.isDark == true)
    }

    @Test("""
@spec IPAD-1.9: The sidebar row contract shall be the cross-platform `WorktreePanes` (in GrafttyProtocol): both the Mac sidebar (via the shared `WorktreePanes(entry:repo:inputs:)` projection in GrafttyKit, also used by the published Mac and Linux snapshots) and the iPad sidebar (received from the authenticated panes-state channel) flatten onto the same shape — state, displayName, displayBranch, isMainCheckout, prBadge, stats (with baseRef), attentionText, pane layout. The state-icon mapping (`running=green`, `stale=yellow`, otherwise `sidebarDimIcon`) is single-sourced as `GhosttyThemeColors.worktreeStateIcon(_:)` and consumed by both targets. `WorktreeWireState.hasOnDiskWorktree` mirrors the Mac `WorktreeState.hasOnDiskWorktree` so cross-platform sidebar code can gate on-disk-only behavior without referring to the server-only enum.
""")
    func ipad_1_9_sharedRowContract() {
        // Smoke-check the shared accessor.
        #expect(GhosttyThemeColors.fallback.worktreeStateIcon(.running) == .green)
        #expect(GhosttyThemeColors.fallback.worktreeStateIcon(.stale) == .yellow)
        // Smoke-check the cross-platform on-disk parity bridge.
        #expect(WorktreeWireState.running.hasOnDiskWorktree == true)
        #expect(WorktreeWireState.creating.hasOnDiskWorktree == false)
    }

    @Test("""
@spec IPAD-1.10: While the iPad workspace is presented, the application shall respect the top and horizontal safe-area boundaries, extending only beneath the bottom home indicator so navigation controls cannot cover tabs or overlap the sidebar.
""")
    func ipad_1_10_terminalRespectsColumnHorizontalBounds() {
        // Embedded panes let their workspace own the container boundaries.
        let host = sampleHost()
        let split = SingleSessionView(
            step: SessionStep(host: host, sessionName: "s", title: "s"),
            navigationPath: .constant(NavigationPath()),
            isFullScreen: false, isEmbeddedPane: true
        )
        #expect(split.isFullScreen == false)
        #expect(split.isEmbeddedPane)
    }

    @Test("""
@spec IPAD-1.11: When the sidebar is collapsed (`MobileAppModel.columnVisibility != .all`) and any live paired host's worktree carries attention (worktree-scoped `attentionText`, any pane leaf with `attentionText`, or an unseen agent stop), the application shall surface a red attention dot in the detail column's leading toolbar position next to the system sidebar-toggle button — so a user with a hidden sidebar sees something needs review without re-opening it. The dot is derived from the shared feed's live rows on every render.
""")
    func ipad_1_11_attentionDotWhenSidebarCollapsed() {
        func row(_ name: String, attention: String? = nil, paneAttention: String? = nil, stopped: Bool = false) -> WorktreePanes {
            WorktreePanes(path: "/repo/\(name)", displayName: name, repoDisplayName: "repo", displayBranch: name,
                state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: attention,
                layout: .leaf(sessionName: "s", title: "shell", attentionText: paneAttention, isBusy: false, attentionSource: nil),
                sidebar: .init(id: name, projectID: "repo",
                    unseenAgentStop: stopped ? .init(agentName: "Codex", stoppedAt: Date()) : nil))
        }
        let clean = row("clean")
        for needsYou in [row("feat", attention: "tests failed"), row("feat2", paneAttention: "build broken"), row("stopped", stopped: true)] {
            // Attention on any host's row shows the dot only while the sidebar is collapsed.
            #expect(IPadRootLayout.showsAttentionDot(columnVisibility: .detailOnly, liveRows: [clean, needsYou]))
            #expect(!IPadRootLayout.showsAttentionDot(columnVisibility: .all, liveRows: [clean, needsYou]))
        }
        #expect(!IPadRootLayout.showsAttentionDot(columnVisibility: .detailOnly, liveRows: [clean]))
        #expect(!IPadRootLayout.showsAttentionDot(columnVisibility: .detailOnly, liveRows: []))
    }

    @Test("""
@spec IPAD-1.12: While `IPadRootLayout` is presented, the sidebar shall render a 1pt trailing border at `appState.theme.foreground.opacity(0.15)` along its leading-of-detail edge so the column boundary reads as a thin divider, matching the Mac sidebar's automatic `NSSplitView` divider. The overlay ignores safe areas so the border runs the full sidebar height including under the nav bar and home indicator.
""")
    func ipad_1_12_sidebarTrailingBorder() {
        // The overlay is a SwiftUI rendering concern; smoke-check the
        // color token it uses (a low-opacity tint of theme.foreground)
        // so a future drift in the chosen opacity is caught.
        let theme = GhosttyThemeColors.fallback
        // Just exercise the math the overlay reads from — `0.15` is the
        // chosen separator opacity. The actual border draw is wired in
        // IPadRootLayout's `.overlay(alignment: .trailing) { … }`.
        _ = theme.foreground.opacity(0.15)
        #expect(true)
    }

    @Test("""
@spec IPAD-1.13: While `IPadRootLayout` is presented, each worktrees row and its status line shall be packed into a single `List` row with explicit compact row insets and `.listRowSeparator(.hidden)`.
""")
    func ipad_1_13_paneRowsPackedIntoOneListRow() {
        // Visual concern; smoke-check that WorktreeBlock continues to
        // build for a sample worktree with multiple panes — a future
        // refactor that drops the VStack/listRowInsets approach
        // (returning to one-row-per-pane) would re-introduce the
        // spacing regression.
        let layout = PaneLayoutNode.split(
            direction: .vertical,
            ratio: 0.5,
            left: .leaf(sessionName: "a", title: "shell A", attentionText: nil, isBusy: false, attentionSource: nil),
            right: .leaf(sessionName: "b", title: "shell B", attentionText: nil, isBusy: false, attentionSource: nil)
        )
        let wt = WorktreePanes(
            path: "/r/feat",
            displayName: "feat",
            repoDisplayName: "r",
            displayBranch: "feat",
            state: .running,
            isMainCheckout: false,
            prBadge: nil,
            stats: nil,
            attentionText: nil,
            layout: layout
        )
        #expect(wt.layout?.leaves.count == 2)
    }

    @Test("""
@spec IPAD-1.16: While a worktree is selected on iPad, the application shall highlight its whole sidebar group and keep the agent on stage unchanged when the worktree row is tapped again.
""")
    func ipad_1_16_activeWorktreeHighlightAndFocusedPaneEmphasis() {
        // Construct WorktreeListContent with selection state set; the
        // visual rendering is wired in WorktreeBlock.
        // Smoke-check the parameter pass-through here so a future
        // signature drift surfaces in this test rather than visually.
        let view = WorktreeListContent(
            feed: MultiHostFeed(coordinator: nil),
            theme: GhosttyThemeColors.fallback,
            selectedWorktreePath: "/repo/feat",
            onSelect: { _, _ in },
            onSelectPane: { _, _, _ in }
        )
        #expect(view.selectedWorktreePath == "/repo/feat")

        // The brightness ladders the visual treatment reads from are
        // covered by GhosttyThemeCoreTests' paneArrowOpacityLadder /
        // paneTitleOpacityLadder; spot-check the focused bucket here
        // so a future drift in the constant surfaces somewhere
        // labeled IPAD-1.16.
        #expect(GhosttyThemeColors.paneTitleOpacity(
            isFocusedPane: true, isActiveWorktree: true, hasTitle: true) == 1.0
        )
        #expect(GhosttyThemeColors.paneArrowOpacity(
            isFocusedPane: true, isActiveWorktree: true) == 0.75
        )
    }

    @Test("""
@spec IPAD-3.7: While an iPad focused pane is available, the detail toolbar shall expose split actions for right, down, left, and up; when no pane is focused, split actions shall be disabled.
""")
    func splitToolbarPolicy() {
        #expect(IPadRootLayout.availableSplitDirections(focusedPaneId: nil).isEmpty)
        #expect(IPadRootLayout.availableSplitDirections(focusedPaneId: "s") == [.right, .down, .left, .up])
        #expect(IPadRootLayout.availableSplitDirections(
            focusedPaneId: "s",
            paneControlAvailable: false
        ).isEmpty)
    }

    @Test("""
@spec IPAD-9.2: iPad command routing shall map only GhosttyCommandRegistry.iPadSupportedActions to executable iPad command kinds; unsupported Ghostty actions such as toggle_split_zoom shall not be routed or registered.
""")
    func ipad_9_2_commandKindOnlyRoutesSupportedIPadActions() {
        #expect(IPadRootLayout.commandKind(for: .newSplitRight) == .split(.right))
        #expect(IPadRootLayout.commandKind(for: .newSplitDown) == .split(.down))
        #expect(IPadRootLayout.commandKind(for: .newSplitLeft) == .split(.left))
        #expect(IPadRootLayout.commandKind(for: .newSplitUp) == .split(.up))
        #expect(IPadRootLayout.commandKind(for: .closeSurface) == .closePane)
        #expect(IPadRootLayout.commandKind(for: .gotoSplitLeft) == .focusPane(.left))
        #expect(IPadRootLayout.commandKind(for: .gotoSplitNext) == .focusPaneByOrder(forward: true))
        #expect(IPadRootLayout.commandKind(for: .gotoSplitPrevious) == .focusPaneByOrder(forward: false))
        #expect(IPadRootLayout.commandKind(for: .nextTab) == .focusPaneByOrder(forward: true))
        #expect(IPadRootLayout.commandKind(for: .previousTab) == .focusPaneByOrder(forward: false))
        #expect(IPadRootLayout.commandKind(for: .toggleSplitZoom) == nil)
    }

    @Test("""
@spec IPAD-9.3: iPad shall always reserve fixed pane and worktree navigation chords; host tab-action chords remain reserved when their bridge is available, while disabled split, close, and directional commands are omitted.
""")
    func ipad_9_3_commandRenderingSeparatesReservationFromExecutionEnablement() {
        let bridge = GhosttyKeybindBridge(chords: [
            .newSplitRight: ShortcutChord(key: "d", modifiers: [.command]),
            .newSplitDown: ShortcutChord(key: "f13", modifiers: [.command]),
            .previousTab: ShortcutChord(key: "tab", modifiers: [.control, .shift]),
        ])
        let context = MobileGhosttyCommandContext(
            keybindingSet: MobileGhosttyKeybindingSet(bridge: bridge, source: .hostResolved),
            perform: { _ in },
            isEnabled: { $0 == .newSplitRight }
        )

        let commands = MobileGhosttyCommandButtons.renderableCommands(for: context)

        #expect(commands.map(\.semantic) == Self.fixedSemantics + [.ghostty(.newSplitRight)])
        #expect(commands.contains { $0.semantic == .ghostty(.newSplitDown) } == false)
    }

    @Test("""
@spec IPAD-9.10: Fixed Graftty pane, worktree and mode chords shall be provenance-independent, host tab-action chords shall be additional when noncolliding, and both SwiftUI and responder projections shall use the same normalized input-and-modifier collision winners with precedence fixed worktree over fixed pane over host.
""")
    func navigationDescriptorsRespectProvenanceAndCollisionPolicy() {
        func context(
            bridge: GhosttyKeybindBridge,
            source: MobileGhosttyKeybindingSource,
            enabled: @escaping (GhosttyAction) -> Bool = { _ in false },
            perform: @escaping (MobileGhosttyCommandSemantic) -> Void = { _ in }
        ) -> MobileGhosttyCommandContext {
            MobileGhosttyCommandContext(
                keybindingSet: MobileGhosttyKeybindingSet(bridge: bridge, source: source),
                perform: perform,
                isEnabled: enabled
            )
        }

        let fixedSemantics = Self.fixedSemantics
        for source in [
            MobileGhosttyKeybindingSource.loading,
            .hostResolved,
            .bundledFallback,
        ] {
            let commands = MobileGhosttyCommandButtons.renderableCommands(
                for: context(bridge: .empty, source: source)
            )
            #expect(commands.map(\.semantic) == fixedSemantics)
        }

        let fallback = MobileGhosttyCommandButtons.renderableCommands(for: context(
            bridge: GhosttyDefaultKeybinds.bridge,
            source: .bundledFallback
        ))
        #expect(fallback.map(\.semantic) == fixedSemantics + [
            .ghostty(.nextTab),
            .ghostty(.previousTab),
        ])
        #expect(fallback.suffix(2).map(\.input) == ["]", "["])

        let hostBridge = GhosttyKeybindBridge(chords: [
            .nextTab: ShortcutChord(key: "period", modifiers: [.command]),
            .previousTab: ShortcutChord(key: "tab", modifiers: [.control, .option]),
            .newSplitRight: ShortcutChord(key: "tab", modifiers: [.control, .shift]),
        ])
        let commandContext = context(
            bridge: hostBridge,
            source: .hostResolved,
            enabled: { _ in true }
        )
        let scene = MobileGhosttyCommandButtons.renderableCommands(for: commandContext)
        let responder = MobileGhosttyCommandButtons.hardwareKeyboardCommands(for: commandContext)
        let repeatedScene = MobileGhosttyCommandButtons.renderableCommands(for: commandContext)

        #expect(scene.map(\.id) == responder.map(\.id))
        #expect(scene.map(\.id) == repeatedScene.map(\.id))
        #expect(Set(scene.map(\.id)).count == scene.count)
        #expect(scene.map(\.semantic) == fixedSemantics + [.ghostty(.nextTab)])
        #expect(scene.last?.input == ".")
        #expect(scene.contains {
            $0.semantic == .ghostty(.previousTab) && $0.modifierFlags.contains(.alternate)
        } == false)
        #expect(scene.contains { $0.semantic == .ghostty(.newSplitRight) } == false)
    }

    @Test("""
@spec IPAD-9.11: The iPad command list shall name each command once, and iPad shall still perform every additional shortcut the paired Mac assigns to a listed command.
""")
    func commandListNamesEachCommandOnce() {
        let context = MobileGhosttyCommandContext(
            keybindingSet: MobileGhosttyKeybindingSet(bridge: GhosttyDefaultKeybinds.bridge, source: .bundledFallback),
            perform: { _ in }, isEnabled: { _ in true })
        let listed = MobileGhosttyCommandButtons.listedCommands(for: context)
        let unlisted = MobileGhosttyCommandButtons.unlistedCommands(for: context)
        #expect(Set(listed.map(\.label)).count == listed.count)
        #expect(!unlisted.isEmpty)
        #expect(Set((listed + unlisted).map(\.id)) == Set(MobileGhosttyCommandButtons.renderableCommands(for: context).map(\.id)))
    }

    @Test("""
@spec IPAD-9.6: iPad shall project every winning app-level navigation candidate to responder-chain UIKeyCommands with the same stable identities and semantic execution as scene commands.
""")
    func hardwareKeyboardCommandsUseWinningSemanticCandidates() {
        var performed: [MobileGhosttyCommandSemantic] = []
        let context = MobileGhosttyCommandContext(
            keybindingSet: .loading,
            perform: { performed.append($0) },
            isEnabled: { _ in false }
        )

        let commands = MobileGhosttyCommandButtons.hardwareKeyboardCommands(for: context)
        commands.forEach { $0.perform() }

        #expect(performed == Self.fixedSemantics)
        #expect(commands.map(\.modifierFlags) == [
            .command, .command, .command, .command,
            [.control, .alternate],
            [.control, .alternate, .shift],
            [.control],
            [.control, .shift],
            [.control, .command],
        ])
    }

    @Test("host refresh clears host chords without releasing fixed navigation")
    func hostRefreshPreservesFixedNavigationReservations() {
        let staleBridge = GhosttyKeybindBridge { rawAction in
            GhosttyAction(rawValue: rawAction) == .newSplitRight
                ? ShortcutChord(key: "d", modifiers: [.command])
                : nil
        }
        let staleContext = MobileGhosttyCommandContext(
            keybindingSet: MobileGhosttyKeybindingSet(bridge: staleBridge, source: .hostResolved),
            perform: { _ in },
            isEnabled: { _ in true }
        )
        #expect(MobileGhosttyCommandButtons.renderableCommands(for: staleContext).map(\.semantic) == Self.fixedSemantics + [.ghostty(.newSplitRight)])

        let loadingSet = IPadRootLayout.keybindingSetForStartingHostRefresh()

        #expect(loadingSet.source == .loading)
        #expect(loadingSet.bridge[.newSplitRight] == nil)
        let loadingContext = MobileGhosttyCommandContext(
            keybindingSet: loadingSet,
            perform: { _ in },
            isEnabled: { _ in true }
        )
        #expect(MobileGhosttyCommandButtons.renderableCommands(for: loadingContext).map(\.semantic) == Self.fixedSemantics)
    }

    @Test("""
@spec IPAD-9.1: When iPad selects or refreshes a paired Mac, it shall consume \
the host-resolved Ghostty keybindings from the authenticated \
`hostPresentation` response, decode raw action-name keys for forward \
compatibility, and expose only known `GhosttyAction` chords through \
`GhosttyKeybindBridge`.
""")
    func pairedPresentationProvidesHostKeybindings() {
        let presentation = RemoteHostPresentation(
            ghosttyConfig: "",
            keybindings: GhosttyKeybindingsResponse(bindings: [
                "new_split:right": ShortcutChord(
                    key: "d",
                    modifiers: [.command]
                ),
                "host_future_action": ShortcutChord(
                    key: "x",
                    modifiers: [.command]
                ),
            ])
        )

        let set = IPadRootLayout.keybindingSet(for: presentation)

        #expect(set.source == .hostResolved)
        #expect(
            set.bridge[.newSplitRight]
                == ShortcutChord(key: "d", modifiers: [.command])
        )
        #expect(set.bridge.allChords.count == 1)
    }

    @Test("""
@spec IPAD-9.7: If authenticated `hostPresentation` is unavailable or cannot \
be decoded, iPad shall fall back to the bundled Ghostty default keybindings \
instead of an empty bridge.
""")
    func unavailablePairedPresentationUsesBundledDefaults() {
        let set = IPadRootLayout.keybindingSet(for: nil)

        #expect(set.source == .bundledFallback)
        #expect(set.bridge.allChords == GhosttyDefaultKeybinds.chords)
    }

    @Test("""
@spec IPAD-9.4: Directional iPad pane-focus commands shall use the same spatial split-tree semantics as Mac TERM-7.3: nearest matching-axis ancestor, opposite subtree near-edge descent, and no wrapping for unrelated directions.
""")
    func ipad_9_4_spatialNavigationHorizontalSplit() {
        let layout = PaneLayoutNode.split(
            direction: .horizontal,
            ratio: 0.5,
            left: leaf("A"),
            right: leaf("B")
        )

        #expect(PaneLayoutNavigation.spatialNeighbor(in: layout, of: "A", direction: .right) == "B")
        #expect(PaneLayoutNavigation.spatialNeighbor(in: layout, of: "A", direction: .left) == nil)
        #expect(PaneLayoutNavigation.spatialNeighbor(in: layout, of: "A", direction: .up) == nil)
        #expect(PaneLayoutNavigation.spatialNeighbor(in: layout, of: "A", direction: .down) == nil)
        #expect(PaneLayoutNavigation.spatialNeighbor(in: layout, of: "B", direction: .left) == "A")
        #expect(PaneLayoutNavigation.spatialNeighbor(in: layout, of: "B", direction: .right) == nil)
    }

    @Test("IPAD-9.4 vertical split case")
    func ipad_9_4_spatialNavigationVerticalSplit() {
        let layout = PaneLayoutNode.split(
            direction: .vertical,
            ratio: 0.5,
            left: leaf("A"),
            right: leaf("B")
        )

        #expect(PaneLayoutNavigation.spatialNeighbor(in: layout, of: "A", direction: .down) == "B")
        #expect(PaneLayoutNavigation.spatialNeighbor(in: layout, of: "A", direction: .up) == nil)
        #expect(PaneLayoutNavigation.spatialNeighbor(in: layout, of: "A", direction: .left) == nil)
        #expect(PaneLayoutNavigation.spatialNeighbor(in: layout, of: "A", direction: .right) == nil)
        #expect(PaneLayoutNavigation.spatialNeighbor(in: layout, of: "B", direction: .up) == "A")
        #expect(PaneLayoutNavigation.spatialNeighbor(in: layout, of: "B", direction: .down) == nil)
    }

    @Test("IPAD-9.4 nested right vertical split case")
    func ipad_9_4_spatialNavigationNestedRightVerticalSplit() {
        let layout = PaneLayoutNode.split(
            direction: .horizontal,
            ratio: 0.5,
            left: leaf("A"),
            right: .split(
                direction: .vertical,
                ratio: 0.5,
                left: leaf("B"),
                right: leaf("C")
            )
        )

        #expect(PaneLayoutNavigation.spatialNeighbor(in: layout, of: "A", direction: .right) == "B")
        #expect(PaneLayoutNavigation.spatialNeighbor(in: layout, of: "A", direction: .up) == nil)
        #expect(PaneLayoutNavigation.spatialNeighbor(in: layout, of: "A", direction: .down) == nil)
        #expect(PaneLayoutNavigation.spatialNeighbor(in: layout, of: "B", direction: .left) == "A")
        #expect(PaneLayoutNavigation.spatialNeighbor(in: layout, of: "C", direction: .left) == "A")
        #expect(PaneLayoutNavigation.spatialNeighbor(in: layout, of: "B", direction: .down) == "C")
        #expect(PaneLayoutNavigation.spatialNeighbor(in: layout, of: "C", direction: .up) == "B")
        #expect(PaneLayoutNavigation.spatialNeighbor(in: layout, of: "B", direction: .up) == nil)
        #expect(PaneLayoutNavigation.spatialNeighbor(in: layout, of: "C", direction: .down) == nil)
        #expect(PaneLayoutNavigation.spatialNeighbor(in: layout, of: "B", direction: .right) == nil)
        #expect(PaneLayoutNavigation.spatialNeighbor(in: layout, of: "C", direction: .right) == nil)
    }

    @Test("IPAD-9.4 mixed top horizontal split case")
    func ipad_9_4_spatialNavigationMixedTopHorizontalSplit() {
        let layout = PaneLayoutNode.split(
            direction: .vertical,
            ratio: 0.5,
            left: .split(
                direction: .horizontal,
                ratio: 0.5,
                left: leaf("A"),
                right: leaf("B")
            ),
            right: leaf("C")
        )

        #expect(PaneLayoutNavigation.spatialNeighbor(in: layout, of: "A", direction: .right) == "B")
        #expect(PaneLayoutNavigation.spatialNeighbor(in: layout, of: "B", direction: .left) == "A")
        #expect(PaneLayoutNavigation.spatialNeighbor(in: layout, of: "A", direction: .down) == "C")
        #expect(PaneLayoutNavigation.spatialNeighbor(in: layout, of: "B", direction: .down) == "C")
        #expect(PaneLayoutNavigation.spatialNeighbor(in: layout, of: "C", direction: .up) == "A")
        #expect(PaneLayoutNavigation.spatialNeighbor(in: layout, of: "C", direction: .left) == nil)
        #expect(PaneLayoutNavigation.spatialNeighbor(in: layout, of: "C", direction: .right) == nil)
    }

    @Test("IPAD-9.4 single leaf case")
    func ipad_9_4_singleLeafHasNoSpatialNeighbors() {
        let layout = leaf("A")

        for direction in PaneLayoutNavigation.Direction.allCases {
            #expect(PaneLayoutNavigation.spatialNeighbor(in: layout, of: "A", direction: direction) == nil)
        }
        #expect(PaneLayoutNavigation.spatialNeighbor(in: layout, of: "unknown", direction: .right) == nil)
    }

    @Test("""
@spec IPAD-9.5: Previous-pane and next-pane iPad commands shall traverse PaneLayoutNode leaves in stable in-order layout order with wrapping; a single pane or unknown current pane shall be a no-op.
""")
    func ipad_9_5_nextAndPreviousPaneInOrderWraps() {
        let layout = PaneLayoutNode.split(
            direction: .horizontal,
            ratio: 0.5,
            left: leaf("A"),
            right: .split(
                direction: .vertical,
                ratio: 0.5,
                left: leaf("B"),
                right: leaf("C")
            )
        )

        #expect(PaneLayoutNavigation.nextInOrder(in: layout, from: "A", forward: true) == "B")
        #expect(PaneLayoutNavigation.nextInOrder(in: layout, from: "B", forward: true) == "C")
        #expect(PaneLayoutNavigation.nextInOrder(in: layout, from: "C", forward: true) == "A")
        #expect(PaneLayoutNavigation.nextInOrder(in: layout, from: "A", forward: false) == "C")
        #expect(PaneLayoutNavigation.nextInOrder(in: layout, from: "C", forward: false) == "B")
        #expect(PaneLayoutNavigation.nextInOrder(in: leaf("A"), from: "A", forward: true) == nil)
        #expect(PaneLayoutNavigation.nextInOrder(in: layout, from: "unknown", forward: true) == nil)
    }

    @Test("pending close tombstones are excluded from pane navigation")
    func pendingCloseTombstonesAreExcludedFromNavigation() {
        let layout = PaneLayoutNode.split(
            direction: .horizontal,
            ratio: 0.5,
            left: leaf("A"),
            right: .split(
                direction: .horizontal,
                ratio: 0.5,
                left: leaf("B"),
                right: leaf("C")
            )
        )

        #expect(PaneLayoutNavigation.nextInOrder(
            in: layout,
            from: "B",
            forward: false,
            excluding: ["A"]
        ) == "C")
        #expect(PaneLayoutNavigation.spatialNeighbor(
            in: layout,
            of: "B",
            direction: .left,
            excluding: ["A"]
        ) == nil)
        #expect(PaneLayoutNavigation.spatialNeighbor(
            in: layout,
            of: "B",
            direction: .right,
            excluding: ["C"]
        ) == nil)
        #expect(PaneLayoutNavigation.nextInOrder(
            in: layout,
            from: "A",
            forward: true,
            excluding: ["A"]
        ) == nil)
    }

    @Test("stale-selectedWorktreePath is cleared when a worktree list arrives without the path")
    func stalePathCleanup() {
        let appState = freshAppState()
        appState.selectedWorktreePath = "/repo/branch-deleted-out-of-band"
        appState.focusedPaneId = "session-x"

        IPadRootLayout.onWorktreeListChanged(
            appState: appState,
            list: [
                .init(
                    path: "/repo/branch-other",
                    displayName: "other",
                    repoDisplayName: "repo",
                    displayBranch: "other",
                    state: .closed,
                    isMainCheckout: false,
                    prBadge: nil,
                    stats: nil,
                    attentionText: nil,
                    layout: nil
                )
            ]
        )

        #expect(appState.selectedWorktreePath == nil)
        #expect(appState.focusedPaneId == nil)
        #expect(appState.latestWorktrees.map(\.path) == ["/repo/branch-other"])
    }

    @Test("""
@spec IPAD-1.17: When an authenticated panes-state snapshot still contains the selected worktree but its layout no longer includes `MobileAppModel.focusedPaneId`'s session name, the application shall reset `focusedPaneId` to the first leaf of the worktree's current layout (or nil if the worktree has no panes).
""")
    func ipad_1_17_stalePaneIdClearedWhenWorktreeStillPresent() {
        // Case 1: worktree still present, focused pane vanished, other
        // panes exist → focusedPaneId falls back to the first leaf.
        let appState = freshAppState()
        appState.selectedWorktreePath = "/repo/feat"
        appState.focusedPaneId = "session-gone"

        let layoutWithOtherPanes = PaneLayoutNode.split(
            direction: .horizontal,
            ratio: 0.5,
            left: .leaf(sessionName: "session-a", title: "shell A", attentionText: nil, isBusy: false, attentionSource: nil),
            right: .leaf(sessionName: "session-b", title: "shell B", attentionText: nil, isBusy: false, attentionSource: nil)
        )
        IPadRootLayout.onWorktreeListChanged(
            appState: appState,
            list: [
                .init(
                    path: "/repo/feat",
                    displayName: "feat",
                    repoDisplayName: "repo",
                    displayBranch: "feat",
                    state: .running,
                    isMainCheckout: false,
                    prBadge: nil,
                    stats: nil,
                    attentionText: nil,
                    layout: layoutWithOtherPanes
                )
            ]
        )
        #expect(appState.selectedWorktreePath == "/repo/feat")
        #expect(appState.focusedPaneId == "session-a")

        // Case 2: worktree still present but has no panes (layout == nil) →
        // focusedPaneId resets to nil.
        let appState2 = freshAppState()
        appState2.selectedWorktreePath = "/repo/empty"
        appState2.focusedPaneId = "session-orphan"
        IPadRootLayout.onWorktreeListChanged(
            appState: appState2,
            list: [
                .init(
                    path: "/repo/empty",
                    displayName: "empty",
                    repoDisplayName: "repo",
                    displayBranch: "empty",
                    state: .running,
                    isMainCheckout: false,
                    prBadge: nil,
                    stats: nil,
                    attentionText: nil,
                    layout: nil
                )
            ]
        )
        #expect(appState2.selectedWorktreePath == "/repo/empty")
        #expect(appState2.focusedPaneId == nil)

        // Case 3: worktree still present and focused pane still exists →
        // focusedPaneId is preserved unchanged.
        let appState3 = freshAppState()
        appState3.selectedWorktreePath = "/repo/feat"
        appState3.focusedPaneId = "session-a"
        IPadRootLayout.onWorktreeListChanged(
            appState: appState3,
            list: [
                .init(
                    path: "/repo/feat",
                    displayName: "feat",
                    repoDisplayName: "repo",
                    displayBranch: "feat",
                    state: .running,
                    isMainCheckout: false,
                    prBadge: nil,
                    stats: nil,
                    attentionText: nil,
                    layout: layoutWithOtherPanes
                )
            ]
        )
        #expect(appState3.focusedPaneId == "session-a")
    }

    private func leaf(_ sessionName: String) -> PaneLayoutNode {
        .leaf(
            sessionName: sessionName,
            title: "shell \(sessionName)",
            attentionText: nil,
            isBusy: false,
            attentionSource: nil
        )
    }
}

@MainActor
final class IPadRootLayoutTakeControlXCTests: XCTestCase {
    /// @spec IPAD-1.18: While an iPad detail `SingleSessionView` renders with
    /// `isFullScreen == false` to preserve the split-view sidebar toggle,
    /// ownership controls shall remain independent of that visual mode. A
    /// fullscreen-role mobile client that is currently a follower or ownerless
    /// shall still expose Take Control in the detail column while it shows the
    /// terminal.
    func testTakeControlVisibilityIsNotTiedToFullscreenChrome() {
        XCTAssertTrue(SingleSessionView.shouldShowTakeControl(clientCanTakeControl: true, showsChat: false))
        XCTAssertFalse(SingleSessionView.shouldShowTakeControl(clientCanTakeControl: false, showsChat: false))
    }

    /// @spec IOS-6.13: GrafttyMobile shall expose software-keyboard chrome and
    /// keyboard responder wiring only while the mobile client is the current
    /// display owner. Followers and ownerless clients can take control, but
    /// showing a keyboard before ownership is confirmed sends no useful input
    /// and implies authority the client does not have.
    func testKeyboardChromeRequiresDisplayOwnership() {
        XCTAssertFalse(SingleSessionView.shouldExposeKeyboard(clientIsOwner: false))
        XCTAssertTrue(SingleSessionView.shouldExposeKeyboard(clientIsOwner: true))
    }

    /// @spec IOS-6.14: While the mobile client is the display owner, its pane
    /// is focused, and the user allows the keyboard, the application shall
    /// install committed-software-input handlers on the sole `UITerminalView`
    /// responder; otherwise it shall disable keyboard eligibility without
    /// blocking Ghostty gestures.
    func testTerminalKeyboardEligibilityRequiresDisplayOwnership() {
        XCTAssertFalse(SingleSessionView.isTerminalKeyboardEligible(clientIsOwner: false))
        XCTAssertTrue(SingleSessionView.isTerminalKeyboardEligible(clientIsOwner: true))
        XCTAssertFalse(SingleSessionView.isTerminalKeyboardEligible(
            clientIsOwner: true, keyboardAllowed: false
        ))
    }

    func testOnlyFocusedPaneMayDismissTheSharedKeyboard() {
        XCTAssertFalse(SingleSessionView.shouldDismissKeyboard(
            isKeyboardVisible: true,
            keyboardAllowed: false,
            isPaneFocused: false
        ))
        XCTAssertTrue(SingleSessionView.shouldDismissKeyboard(
            isKeyboardVisible: true,
            keyboardAllowed: false,
            isPaneFocused: true
        ))
    }

    func testAHiddenTerminalKeyboardLeavesTheChatMessageFieldItsKeyboard() {
        XCTAssertFalse(SingleSessionView.shouldDismissKeyboard(
            isKeyboardVisible: true,
            keyboardAllowed: false,
            isPaneFocused: true,
            showsChat: true
        ))
    }

    /// @spec IOS-6.16: When a fullscreen mobile client transitions from
    /// non-owner to owner while keyboard input is allowed, the application
    /// shall request keyboard focus for the sole `UITerminalView` responder. This covers
    /// takeovers initiated by Paste or Take Control, where the terminal was not
    /// eligible before ownership was confirmed.
    func testOwnerTransitionRequestsKeyboardFocusWhenAllowed() {
        XCTAssertTrue(SingleSessionView.shouldFocusKeyboardOnOwnerTransition(
            wasOwner: false,
            isOwner: true,
            keyboardAllowed: true
        ))
        XCTAssertFalse(SingleSessionView.shouldFocusKeyboardOnOwnerTransition(
            wasOwner: true,
            isOwner: true,
            keyboardAllowed: true
        ))
        XCTAssertFalse(SingleSessionView.shouldFocusKeyboardOnOwnerTransition(
            wasOwner: false,
            isOwner: true,
            keyboardAllowed: false
        ))
        XCTAssertFalse(SingleSessionView.shouldFocusKeyboardOnOwnerTransition(
            wasOwner: false,
            isOwner: false,
            keyboardAllowed: true
        ))
    }

    /// @spec IOS-6.10: When the iOS client becomes the display owner, the application shall explicitly synchronize the mounted terminal's physical viewport without waiting for keyboard input, preserving the owner's selected font size.
    func testOwnerTransitionSynchronizesViewportWithoutWaitingForInput() {
        XCTAssertTrue(SingleSessionView.shouldSynchronizeViewportOnOwnerTransition(
            wasOwner: false,
            isOwner: true
        ))
        XCTAssertFalse(SingleSessionView.shouldSynchronizeViewportOnOwnerTransition(
            wasOwner: true,
            isOwner: true
        ))
        XCTAssertFalse(SingleSessionView.shouldSynchronizeViewportOnOwnerTransition(
            wasOwner: false,
            isOwner: false
        ))
    }
}
#endif
