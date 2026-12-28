import SwiftUI
import GrafttyProtocol

public struct SidebarWorktreeQuestion: View {
    public let context: SidebarWorktreeContext
    public init(context: SidebarWorktreeContext) { self.context = context }

    public var body: some View {
        if let question = context.question {
            Text(question).font(.caption).foregroundStyle(.orange)
                .lineLimit(2).help(question)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 3)
                .accessibilityLabel("Needs your input: " + question)
        }
    }
}

public struct SidebarWorktreeReport: View {
    public let context: SidebarWorktreeContext
    public let onOpen: () async -> Bool
    public let onDismiss: () -> Void
    public let onClose: () -> Void
    public let onOpenPort: ((WorktreePort) -> Void)?
    @State private var opening = false
    @State private var error = false

    public init(context: SidebarWorktreeContext, onOpen: @escaping () async -> Bool,
                onDismiss: @escaping () -> Void, onClose: @escaping () -> Void,
                onOpenPort: ((WorktreePort) -> Void)? = nil) {
        self.context = context; self.onOpen = onOpen; self.onDismiss = onDismiss; self.onClose = onClose
        self.onOpenPort = onOpenPort
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SidebarWorktreeReportContent(context: context, scrolls: true, onClose: onClose, onOpenPort: onOpenPort)
            if error { Text("Couldn't open this worktree. Its request may have changed.").font(.caption).foregroundStyle(.red) }
            Divider()
            HStack {
                if !context.pending.isEmpty {
                    Button("Dismiss request") { onDismiss(); onClose() }.font(.caption)
                }
                Spacer()
                Button(opening ? "Opening…" : "Open worktree") {
                    opening = true
                    Task { @MainActor in
                        let succeeded = await onOpen()
                        opening = false
                        error = !succeeded
                        if succeeded { onClose() }
                    }
                }.disabled(opening || !context.worktree.state.hasOnDiskWorktree)
            }
        }.padding(16)
    }
}

/// Report text shared by the Mac popover and the mobile report sheet.
/// @spec LAYOUT-2.135: While a worktree report is previewed, the application shall group compact identity metadata on a contrasting background and display the retained current brief, live waiting question, and expandable checkpoint history.
public struct SidebarWorktreeReportContent: View {
    public let context: SidebarWorktreeContext
    private let foreground: Color
    private let secondary: Color
    private let scrolls: Bool
    private let onClose: (() -> Void)?
    private let onOpenPort: ((WorktreePort) -> Void)?

    public init(context: SidebarWorktreeContext, foreground: Color = .primary,
                secondary: Color = .secondary, scrolls: Bool = false, onClose: (() -> Void)? = nil,
                onOpenPort: ((WorktreePort) -> Void)? = nil) {
        self.context = context
        self.foreground = foreground
        self.secondary = secondary
        self.scrolls = scrolls
        self.onClose = onClose
        self.onOpenPort = onOpenPort
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            reportIdentity
            if scrolls {
                ScrollView { sections }
            } else {
                sections
            }
        }.foregroundStyle(foreground)
    }

    private var reportIdentity: some View {
        let card = SidebarAttentionCardContent(item: context.item)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(card.headerName).font(.caption).fontWeight(.semibold)
                    .lineLimit(1).help(card.headerName)
                Spacer(minLength: 0)
                if let badge = context.item.prBadge { SidebarPRBadge(badge: badge).fixedSize() }
                if let onClose {
                    Button(action: onClose) { Image(systemName: "xmark") }
                        .buttonStyle(.plain).accessibilityLabel("Close report")
                }
            }
            if let branch = card.branchName {
                Text(branch).font(.caption2).fontWeight(.regular).foregroundStyle(secondary)
                    .lineLimit(1).help(branch)
            }
            if let pane = card.paneTitle {
                Text(pane).font(.caption2).fontWeight(.regular).foregroundStyle(secondary)
                    .lineLimit(1).help(pane)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { runningStatus.fixedSize(); Spacer(minLength: 0); reportAge.fixedSize() }
                VStack(alignment: .leading, spacing: 4) { runningStatus; reportAge }
            }
            .font(.caption2).fontWeight(.regular).foregroundStyle(secondary)
            .padding(.top, 2)
        }
        .padding(10)
        .background(foreground.opacity(0.07), in: RoundedRectangle(cornerRadius: 6))
    }

    @ViewBuilder private var runningStatus: some View {
        if context.isRunning {
            Label("Running", systemImage: "circle.fill")
        }
    }

    @ViewBuilder private var reportAge: some View {
        if let stop = context.item.agentStop {
            Text("\(context.isRunning ? "Previous report" : "Last report") · \(stop.elapsedDescription(at: .now))")
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var sections: some View {
        VStack(alignment: .leading, spacing: 22) {
            if !context.worktree.ports.isEmpty {
                SidebarWorktreePorts(ports: context.worktree.ports, onOpen: onOpenPort)
            }
            WorktreeBriefContent(context: context, foreground: foreground, secondary: secondary, compact: true)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

}

/// Port controls belong to the report, independently of terminal selection.
public struct SidebarWorktreePorts: View {
    public let ports: [WorktreePort]
    public let onOpen: ((WorktreePort) -> Void)?

    public init(ports: [WorktreePort], onOpen: ((WorktreePort) -> Void)? = nil) {
        self.ports = ports
        self.onOpen = onOpen
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Listening ports").font(.caption).fontWeight(.semibold).foregroundStyle(.secondary)
            ForEach(ports) { port in
                Button { onOpen?(port) } label: {
                    HStack(spacing: 8) {
                        Image(systemName: port.scope == .loopback ? "personalhotspot" : "globe")
                            .fixedSize().frame(width: 24)
                        Text(":\(String(port.port))").monospacedDigit().fontWeight(.medium).fixedSize()
                        Text(port.processName).foregroundStyle(.secondary).lineLimit(1).layoutPriority(-1)
                        Spacer(minLength: 0)
                        Image(systemName: "arrow.up.right").foregroundStyle(.secondary).fixedSize().frame(width: 24)
                    }
                    .font(.callout).padding(.vertical, 8).padding(.horizontal, 4).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(onOpen == nil || port.url == nil)
                .help(port.url.map { "Open \($0.absoluteString)" } ?? "This port has no browser address")
                .accessibilityLabel("Open port \(String(port.port)), \(port.processName)")
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Overlay hosts use the request row's height to keep floating controls below it.
/// In compact phone layouts the row reserves its space until the request clears.
public struct WorkspaceInputRequestHeightKey: PreferenceKey {
    public static let defaultValue: CGFloat = 0
    public static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// Keeps a banner hidden when the stage switches panes or worktrees. The request stays pending.
@Observable @MainActor
public final class WorkspaceInputRequestDismissals {
    struct Request: Hashable {
        let host: RemoteDeviceID?
        let worktree: SidebarActivityItem.WorktreeIdentity
        let itemID: String
        let occurrence: SidebarAttentionOccurrence

        init?(_ context: SidebarWorktreeContext) {
            guard let item = context.questionItem, let occurrence = item.occurrence else { return nil }
            host = context.worktree.origin?.deviceID
            worktree = item.worktreeIdentity
            itemID = item.id
            self.occurrence = occurrence
        }
    }

    private var hidden: Set<Request> = []

    public init() {}

    func contains(_ request: Request) -> Bool { hidden.contains(request) }

    func dismiss(_ request: Request) { hidden.insert(request) }
}

/// A request remains visible without changing the selected agent or terminal.
/// Mount over pane content, not in the tab row's vertical layout: inline agent
/// TUIs can reprint their transcript into scrollback after a grid change.
public struct WorkspaceInputRequest: View {
    public let context: SidebarWorktreeContext?
    public let selectedSession: String?
    public let onSelect: (String) -> Void
    private let reservesSpaceWhenDismissed: Bool
    @Environment(WorkspaceInputRequestDismissals.self) private var workspaceDismissals: WorkspaceInputRequestDismissals?
    @State private var locallyDismissedRequest: WorkspaceInputRequestDismissals.Request?
    @State private var reservedHeight: CGFloat = 0
    @Environment(WorktreeDecisionPresentation.self) private var decision: WorktreeDecisionPresentation?
    @State private var showsQuestion = false

    #if os(macOS)
    private static let dismissButtonSize: CGFloat = 24
    private static let verticalInset: CGFloat = 8
    #else
    private static let dismissButtonSize: CGFloat = 44
    private static let verticalInset: CGFloat = 0
    #endif

    public init(context: SidebarWorktreeContext?, selectedSession: String?, reservesSpaceWhenDismissed: Bool = false,
                onSelect: @escaping (String) -> Void) {
        self.context = context; self.selectedSession = selectedSession; self.onSelect = onSelect
        self.reservesSpaceWhenDismissed = reservesSpaceWhenDismissed
    }

    public var body: some View {
        let request = context.flatMap(WorkspaceInputRequestDismissals.Request.init)
        Group {
            if let context, let question = context.question, let request {
                // Older hosts can clear and repeat identical text without sending a timestamp.
                let retainedDismissals = request.occurrence.timestamp == nil ? nil : workspaceDismissals
                let dismissed = retainedDismissals?.contains(request) ?? (locallyDismissedRequest == request)
                if dismissed {
                    if reservesSpaceWhenDismissed {
                        Color.clear.frame(height: reservedHeight)
                            .preference(key: WorkspaceInputRequestHeightKey.self, value: reservedHeight)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                } else {
                    banner(question, paneID: context.questionPaneID, context: context) {
                        showsQuestion = false
                        if let retainedDismissals { retainedDismissals.dismiss(request) }
                        else { locallyDismissedRequest = request }
                    }
                    .onPreferenceChange(WorkspaceInputRequestHeightKey.self) { height in
                        if reservesSpaceWhenDismissed && height > 0 { reservedHeight = height }
                    }
                }
            }
        }
        .onChange(of: request) { _, _ in
            locallyDismissedRequest = nil
            showsQuestion = false
        }
        .onChange(of: context?.question) { _, _ in showsQuestion = false }
        .onDisappear { showsQuestion = false }
    }

    private func banner(_ question: String, paneID: String?, context: SidebarWorktreeContext,
                        dismiss: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "hand.raised").foregroundStyle(.orange).accessibilityHidden(true)
            Button(question) {
                if context.questionIsStoppedTurn, let decision { decision.show() }
                else { showsQuestion = true }
            }
                .font(.callout).lineLimit(1)
                .buttonStyle(.plain)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(question)
                .accessibilityIdentifier("worktree.decision.open")
                .popover(isPresented: $showsQuestion) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            ProviderQuestionCard(context: context, session: paneID) { place in
                                Text(question).font(.body.weight(.semibold)).textSelection(.enabled)
                                AgentAnswerPlaceHint(place: place)
                            }
                            // The banner stays one line; this view carries the files and words (CONTEXT-112).
                            if let evidence = AgentAskEvidenceView(files: context.questionFiles,
                                source: AgentAskEvidence.launchSource(context: context, session: paneID), secondary: .secondary) {
                                evidence
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading).padding(16)
                    }.frame(width: 300, height: 220)
                        .presentationCompactAdaptation(.popover)
                }
            if let paneID, paneID != selectedSession {
                Button("Go to question") { onSelect(paneID) }.font(.caption).lineLimit(1)
            }
            Button(action: dismiss) {
                Image(systemName: "xmark").font(.caption.weight(.semibold))
                    .frame(width: Self.dismissButtonSize, height: Self.dismissButtonSize)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .layoutPriority(1)
            .accessibilityLabel("Dismiss banner")
            .help("Dismiss banner")
        }
        .padding(.horizontal, 12).padding(.vertical, Self.verticalInset)
        .background(Color.orange.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .background {
            GeometryReader { geometry in
                Color.clear.preference(key: WorkspaceInputRequestHeightKey.self, value: geometry.size.height)
            }
        }
        .accessibilityElement(children: .contain)
    }
}
