import SwiftUI
import GrafttyCommandUI
import GrafttyKit
import GrafttyProtocol
import GrafttyRemoteClient

/// The message sources for one terminal pane’s map.
struct AgentScrollbackMap {
    let timeline: WorktreeTimeline
    var recovery: ScrollbackMapRecovery? = nil
    /// The worktree's pull request landmarks, drawn on the rail and the card.
    var forge: [ForgeEvent] = []
}

/// Recursively renders a SplitTree into terminal surface views.
struct TerminalContentView: View {
    @ObservedObject private var previewHistory = FilePreviewHistory.shared
    @ObservedObject private var imagePreviews = ImagePreviewStore.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Nil outside the workspace window.
    @Environment(SidebarStepController.self) private var stepController: SidebarStepController?
    @ObservedObject var terminalManager: TerminalManager
    let splitTree: Binding<SplitTree>
    let focusedPaneSlotID: PaneSlotID?
    let theme: GhosttyTheme
    let onFocusTerminal: (PaneSlotID) -> Void
    var previewWorktreePath: String? = nil
    var agentScrollbackMaps: [PaneSlotID: AgentScrollbackMap] = [:]
    var paneHeader: ((PaneSlotID) -> AnyView)? = nil
    var paneBanner: ((PaneSlotID) -> AnyView?)? = nil
    var paneContent: ((PaneSlotID) -> AnyView?)? = nil
    typealias TerminalWhyAction = (String) -> TerminalWhyRequest?
    var terminalWhy: ((PaneSlotID) -> TerminalWhyAction?)? = nil
    @State private var whyRequest: TerminalWhyRequest?
    var paneDropTarget: ((PaneSlotID, AnyView) -> AnyView)? = nil
    /// Breathing room between leading-edge pane content and the sidebar
    /// divider. Pane headers stay flush so tab rows reach the window edge.
    var leadingContentInset: CGFloat = 0
    @State private var inputRequestHeights: [PaneSlotID: CGFloat] = [:]

    private var previewPane: PaneSlotID? {
        ImagePreviewLayout.visiblePane(tree: splitTree.wrappedValue, focused: focusedPaneSlotID)
    }

    var body: some View {
        terminalBody
            .sheet(item: $whyRequest) { TerminalWhyView(request: $0) }
            .overlay(alignment: .top) {
                ImagePreviewOverlay(pane: previewPane,
                                    preview: previewPane.flatMap { imagePreviews.previews[$0] },
                                    onDismiss: { if let pane = previewPane { imagePreviews.dismiss(pane) } },
                                    onPopOut: popOutPreview, theme: theme, navigation: previewNavigation)
            }
            .clipped()
            .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: previewPane.flatMap { imagePreviews.previews[$0]?.id })
    }

    var previewNavigation: FilePreviewNavigation? {
        guard let path = previewWorktreePath, let pane = previewPane,
              let preview = imagePreviews.previews[pane] else { return nil }
        let active = FilePreviewHistory.Entry(preview: preview, pane: pane, worktreePath: path)
        return FilePreviewNavigation(worktreePath: path,
            entries: previewHistory.entries(for: path, including: [active]),
            onSelectEntry: { entry in FilePreviewWindows.shared.showInline(entry, pane: pane, worktreePath: path) })
    }

    private var popOutPreview: (() -> Void)? {
        guard let path = previewWorktreePath, let pane = previewPane,
              let preview = imagePreviews.previews[pane] else { return nil }
        return { [weak terminalManager] in
            let entry = FilePreviewHistory.shared.entries(for: path).first { $0.id == preview.id }
                ?? FilePreviewHistory.Entry(preview: preview, pane: pane, worktreePath: path)
            FilePreviewWindows.shared.show(entry, inlinePane: pane,
                resolveInlineWorktree: { [weak terminalManager] pane in terminalManager?.worktreePath(for: pane) })
        }
    }

    @ViewBuilder
    private var terminalBody: some View {
        // Zoom fast-path: if one pane is zoomed, render only its leaf full-bleed.
        // All sibling surfaces remain alive in TerminalManager.surfaces — we're
        // only changing which views are mounted, not tearing down PTYs.
        if let zoomedID = splitTree.wrappedValue.zoomed, splitTree.wrappedValue.containsLeaf(zoomedID) {
            leafView(zoomedID, leading: true)
        } else {
            Group {
                if let root = splitTree.wrappedValue.root {
                    nodeView(root)
                } else {
                    Text("No terminal")
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
    }

    /// Floating capsule shown over a follower pane to reclaim display
    /// ownership — the Mac analogue of the iOS fullscreen Take Control button.
    private func takeControlButton(action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label("Take Control", systemImage: "hand.raised.fill")
                .font(.callout.weight(.semibold))
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(.separator.opacity(0.4), lineWidth: 0.5))
        .padding(.top, 12)
        .transition(.opacity.combined(with: .move(edge: .top)))
    }

    private func nodeView(_ node: SplitTree.Node, leading: Bool = true) -> AnyView {
        switch node {
        case .leaf(let terminalID):
            return leafView(terminalID, leading: leading)

        case .split(let split):
            return splitView(split, leading: leading)
        }
    }

    private func leafView(_ terminalID: PaneSlotID, leading: Bool) -> AnyView {
        let inset = leading ? leadingContentInset : 0
        let content = AnyView(VStack(spacing: 0) {
            if let paneHeader { paneHeader(terminalID) }
            Group {
                if let replacement = paneContent?(terminalID) {
                    replacement.padding(.top, inputRequestHeights[terminalID] ?? 0)
                } else {
                    surfaceView(terminalID)
                }
            }
            .padding(.leading, inset)
            .background(inset > 0 ? theme.background : .clear)
            .overlay(alignment: .top) { paneBanner?(terminalID) }
            .onPreferenceChange(WorkspaceInputRequestHeightKey.self) { inputRequestHeights[terminalID] = $0 }
            .clipped()
        })
        return paneDropTarget?(terminalID, content) ?? content
    }

    private func surfaceView(_ terminalID: PaneSlotID) -> AnyView {
        let isUnfocused = focusedPaneSlotID != nil && terminalID != focusedPaneSlotID
        let dimmingStyle = theme.paneFocusDimmingStyle(isUnfocused: isUnfocused)
        if let handle = terminalManager.handle(for: terminalID) {
            let tm = terminalManager
            let why = terminalWhy?(terminalID)
            let content = AnyView(
                SurfaceViewWrapper(handle: handle, theme: theme, onFocusTerminal: {
                    // Only the user's clicks and typing get here, not focus set by
                    // opening a worktree. They give up a row waiting to open.
                    if stepController?.highlightedID != nil { stepController?.cancel() }
                    // AppKit consumes terminal clicks inside the scroll view.
                    // Reconcile model focus directly, without re-focusing all
                    // surfaces on every keystroke in the already active pane.
                    if focusedPaneSlotID != terminalID || tm.focusedTerminalID != terminalID {
                        onFocusTerminal(terminalID)
                    }
                }, onExplainSelection: why.map { action in
                    { text in whyRequest = action(text) }
                })
                    .paneFocusDimming(fill: theme.unfocusedSplitFill, style: dimmingStyle)
                    .overlay(alignment: .top) {
                        Group {
                            if tm.attachmentFailures[terminalID] != nil {
                                attachmentRetryBanner(for: terminalID)
                            } else if handle.displayControlPresentation.canTakeControl {
                                takeControlButton { _ = tm.takeDisplayControl(for: terminalID) }
                            }
                        }
                        .padding(.top, inputRequestHeights[terminalID] ?? 0)
                    }
                    .overlay(alignment: .bottom) {
                        MacPagedHistoryBanner(presentation: handle.pagedHistory).padding(12)
                    }
                    .macScrollbackMapGutter(
                        timeline: agentScrollbackMaps[terminalID]?.timeline,
                        model: handle.scrollbackMapModel, background: theme.background,
                        topInset: inputRequestHeights[terminalID] ?? 0,
                        recovery: agentScrollbackMaps[terminalID]?.recovery,
                        forge: agentScrollbackMaps[terminalID]?.forge ?? []
                    )
                    // A retry replaces the native view while preserving the
                    // pane ID. Rebuild the wrapper for the new surface too.
                    .id(ObjectIdentifier(handle))
                    .onTapGesture {
                        onFocusTerminal(terminalID)
                    }
                    .onAppear { tm.setVisible(true, for: terminalID) }
                    .onDisappear { tm.setVisible(false, for: terminalID) }
            )
            return content
        } else {
            return AnyView(
                Color.black
                    .overlay(alignment: terminalManager.attachmentFailures[terminalID] == nil ? .center : .top) {
                        if terminalManager.attachmentFailures[terminalID] != nil {
                            attachmentRetryBanner(for: terminalID)
                        } else {
                            ProgressView().controlSize(.small)
                        }
                    }
                    .paneFocusDimming(fill: theme.unfocusedSplitFill, style: dimmingStyle)
                    .id(terminalID)
            )
        }
    }

    private func attachmentRetryBanner(for terminalID: PaneSlotID) -> some View {
        HStack(spacing: 12) {
            if let failure = terminalManager.attachmentFailures[terminalID] {
                Label(failure.message, systemImage: "exclamationmark.triangle")
                    .textSelection(.enabled)
                Button(failure.isShellFailure ? "Restart" : "Retry") {
                    Task { await terminalManager.retryAttachment(for: terminalID) }
                }
                if failure.isShellFailure {
                    Button("Close") { terminalManager.dispatchPaneCommand(.close, for: terminalID) }
                }
            }
        }
        .font(.callout)
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        .padding(12)
    }

    private func splitView(_ split: SplitTree.Node.Split, leading: Bool) -> AnyView {
        // Persist ratio drags back into the owning `SplitTree` binding so
        // layouts survive across restarts. Identify the target split by the
        // first leaf on each side — stable during a drag and unique.
        let anchors = (left: split.left.allLeaves.first, right: split.right.allLeaves.first)
        let direction = split.direction
        let treeBinding = splitTree
        return AnyView(
            SplitRatioContainer(
                direction: direction,
                initialRatio: split.ratio,
                left: { nodeView(split.left, leading: leading) },
                // Only a stacked split's second child shares the leading edge.
                right: { nodeView(split.right, leading: leading && direction == .vertical) },
                onRatioChange: { newRatio in
                    guard let left = anchors.left, let right = anchors.right else { return }
                    treeBinding.wrappedValue = treeBinding.wrappedValue.updatingRatio(
                        leftAnchor: left,
                        rightAnchor: right,
                        ratio: newRatio
                    )
                }
            )
        )
    }
}

/// Helper to give SplitContainerView a @State for the ratio binding.
private struct SplitRatioContainer<Left: View, Right: View>: View {
    let direction: SplitDirection
    let sourceRatio: Double
    @State var ratio: Double
    let left: () -> Left
    let right: () -> Right
    let onRatioChange: (Double) -> Void

    init(
        direction: SplitDirection,
        initialRatio: Double,
        @ViewBuilder left: @escaping () -> Left,
        @ViewBuilder right: @escaping () -> Right,
        onRatioChange: @escaping (Double) -> Void
    ) {
        self.direction = direction
        self.sourceRatio = initialRatio
        self._ratio = State(initialValue: initialRatio)
        self.left = left
        self.right = right
        self.onRatioChange = onRatioChange
    }

    var body: some View {
        // Persist only at drag end — intermediate mouse events update the
        // local `@State ratio` (which drives child frames directly), so
        // the tree-level SplitTree binding is written once per gesture.
        // Writing on every `.onChange` would re-render every sibling pane
        // and churn PTY winsize updates through zmx on every frame.
        SplitContainerView(
            direction: direction,
            ratio: $ratio,
            left: left(),
            right: right(),
            onDragEnd: { finalRatio in
                onRatioChange(finalRatio)
            }
        )
        .onChange(of: sourceRatio) { _, newRatio in
            ratio = newRatio
        }
    }
}

/// Failures concern older history; keep the live terminal available beneath it.
private struct MacPagedHistoryBanner: View {
    let presentation: MacPagedHistoryPresentation

    var body: some View {
        if let paging = presentation.coordinator {
            switch paging.status {
            case .requiresRecovery, .pageTooLarge:
                if paging.status == .pageTooLarge || paging.showsHistoryRecovery {
                    message("Older history needs a fresh snapshot", button: "Reload from live screen") {
                        await paging.recover()
                    }
                }
            case .unavailable:
                message("Couldn't load older history", button: "Retry") { await paging.retry() }
            case .limit:
                Text("History memory limit reached")
                    .padding(10).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
            default: EmptyView()
            }
        }
    }

    private func message(_ text: String, button: String, action: @escaping @MainActor () async -> Void) -> some View {
        HStack(spacing: 10) {
            Text(text)
            Button(button) { Task { await action() } }
        }
        .font(.callout)
        .padding(10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
    }
}
