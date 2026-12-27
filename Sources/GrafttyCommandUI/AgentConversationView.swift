import SwiftUI
import Observation
import GrafttyProtocol

/// Keep the request alive when the card moves between the live and Finished sections.
@MainActor @Observable
public final class AgentSidebarCommands {
    private var pending = false
    private var failure: String?

    public init() {}

    public func buttons(for actions: [AgentConversationAction], agentID: String,
                        request: @escaping @MainActor (AgentConversationAction) async throws -> WorktreeManagementResponse,
                        onRelaunch: @escaping @MainActor (String) -> Void) -> some View {
        ForEach(actions, id: \.self) { action in
            self.button(for: action, agentID: agentID, request: { try await request(action) }, onRelaunch: onRelaunch)
        }
    }

    private func button(for action: AgentConversationAction, agentID: String,
                        request: @escaping @MainActor () async throws -> WorktreeManagementResponse,
                        onRelaunch: @escaping @MainActor (String) -> Void) -> some View {
        let terminate = { if case .terminate = action { return true }; return false }()
        return Button(role: terminate ? .destructive : nil) {
            guard !self.pending else { return }
            self.pending = true
            Task { @MainActor in
                defer { self.pending = false }
                do {
                    switch try await request() {
                    case .agentConversation(let detail) where detail.agentID == agentID:
                        if let session = detail.restartedSession { onRelaunch(session) }
                    case .error(_, let message, _, _): self.failure = message
                    default: self.failure = "The host returned an unexpected response."
                    }
                } catch { self.failure = error.localizedDescription }
            }
        } label: {
            if case .makeLead = action { Label("Make lead", systemImage: "crown") }
            else if terminate { Label("Terminate", systemImage: "stop.circle") }
            else { Label("Relaunch", systemImage: "arrow.clockwise") }
        }
        .disabled(pending)
    }

    public func reportingErrors<Content: View>(_ content: Content) -> some View {
        content.alert("Agent operation failed", isPresented: Binding(
            get: { self.failure != nil }, set: { if !$0 { self.failure = nil } }
        )) { Button("OK") { self.failure = nil } } message: { Text(failure ?? "") }
    }
}

/// A completed tab keeps its place while its retained content is fetched on demand.
public struct AgentConversationView: View {
    public let agent: AgentSessionInfo
    private let chooseAgent: AnyView?
    private let openTerminal: (() -> Void)?
    private let request: @MainActor (AgentConversationAction) async throws -> WorktreeManagementResponse
    @State private var content = AgentConversationContent()

    public init(agent: AgentSessionInfo, chooseAgent: AnyView? = nil, openTerminal: (() -> Void)? = nil,
                request: @escaping @MainActor (AgentConversationAction) async throws -> WorktreeManagementResponse) {
        self.agent = agent; self.request = request; self.chooseAgent = chooseAgent; self.openTerminal = openTerminal
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let recovery = agent.exitRecovery, let completion = agent.completionID.flatMap(UUID.init(uuidString:)) {
                AgentRecoveryControls(recovery: recovery, chooseAgent: chooseAgent, openTerminal: openTerminal, updating: content.resumed) { operation in
                    Task { await content.resume(agent: agent, action: .recover(completionID: completion, operation: operation), request: request) }
                }
                .disabled(content.resuming || content.resumed)
            } else {
                let status = AgentAssignmentStatus(agent: agent, needsInput: false)
                let canResume = content.detail?.canResume ?? agent.canResume
                AgentConversationHeader(content.resumed ? "Updating session…" : status.label, systemImage: status.systemImage,
                                        detail: canResume == false ? "Resume is currently unavailable." : nil) {
                    if agent.exitRecovery == nil {
                        Button("Resume session") { Task { await content.resume(agent: agent, request: request) } }
                            .buttonStyle(.borderedProminent)
                            .disabled(content.resuming || content.resumed || canResume != true)
                    }
                }
            }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let model = agent.requestedModel {
                        Text("Requested model  \(model)").font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    let result = content.detail?.result ?? agent.result
                    if let result { Text(agentText: result).textSelection(.enabled) }
                    if let transcript = content.detail?.transcript { Text(agentText: transcript).font(.system(.caption, design: .monospaced)).textSelection(.enabled) }
                    if let failure = content.failure {
                        Text(failure).foregroundStyle(.secondary)
                        Button("Retry loading") { Task { await content.read(agent: agent, request: request) } }
                    } else if let failure = content.detail?.failure ?? agent.failure, failure != result {
                        Text(failure).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(12)
            }
        }
        .task(id: "\(agent.assignmentID ?? agent.id)/\(agent.status)/\(agent.transcriptRevision ?? "")") {
            await content.read(agent: agent, request: request)
        }
    }

}

/// Give the transcript the remaining space, moving controls below the title in split panes.
public struct AgentConversationHeader<Actions: View>: View {
    let title: String
    let systemImage: String
    let detail: String?
    let actions: Actions

    public init(_ title: String, systemImage: String, detail: String? = nil, @ViewBuilder actions: () -> Actions) {
        self.title = title
        self.systemImage = systemImage
        self.detail = detail
        self.actions = actions()
    }

    public var body: some View {
        ConversationHeaderLayout {
            heading
            actions
        }
        #if os(iOS)
        .controlSize(.large)
        #endif
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(.primary.opacity(0.035))
    }

    private var heading: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: systemImage).foregroundStyle(.secondary).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.headline).accessibilityAddTraits(.isHeader)
                if let detail {
                    Text(detail).font(.subheadline).foregroundStyle(.secondary)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// Keep a single instance of the launch menu (including its pending request and alert)
/// when the controls move below the heading or wrap in a narrow pane.
private struct ConversationHeaderLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let frames = frames(width: proposal.width, subviews: subviews)
        return frames.reduce(CGRect.zero) { $0.union($1) }.size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, frame) in zip(subviews, frames(width: bounds.width, subviews: subviews)) {
            view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                       proposal: ProposedViewSize(frame.size))
        }
    }

    private func frames(width: CGFloat?, subviews: Subviews) -> [CGRect] {
        guard let heading = subviews.first else { return [] }
        let spacing: CGFloat = 8
        let title = heading.sizeThatFits(.unspecified)
        let buttons = subviews.dropFirst().map { $0.sizeThatFits(.unspecified) }
        let controlsWidth = buttons.reduce(0) { $0 + $1.width } + CGFloat(max(0, buttons.count - 1)) * spacing
        let ideal = title.width + (buttons.isEmpty ? 0 : 2 * spacing + controlsWidth)
        let available = width.flatMap { $0.isFinite ? $0 : nil } ?? ideal
        let inline = ideal <= available
        let headingSize = inline ? title : heading.sizeThatFits(.init(width: available, height: nil))
        let rowHeight = buttons.map(\.height).max() ?? 0
        let height = inline ? max(rowHeight, title.height) : headingSize.height
        var result = [CGRect(origin: CGPoint(x: 0, y: (height - headingSize.height) / 2), size: headingSize)]
        var x = inline ? available - controlsWidth : 0
        var y = inline ? (height - rowHeight) / 2 : height + spacing
        for button in buttons {
            if !inline && x > 0 && x + button.width > available {
                x = 0
                y += rowHeight + spacing
            }
            result.append(CGRect(x: x, y: y + (rowHeight - button.height) / 2, width: button.width, height: button.height))
            x += button.width + spacing
        }
        return result
    }
}

public struct AgentRecoveryControls: View {
    let recovery: AgentSessionInfo.ExitRecovery
    let chooseAgent: AnyView?
    let openTerminal: (() -> Void)?
    let updating: Bool
    let perform: (AgentConversationAction.RecoveryOperation) -> Void

    public init(recovery: AgentSessionInfo.ExitRecovery, chooseAgent: AnyView?, openTerminal: (() -> Void)? = nil,
                updating: Bool = false,
                perform: @escaping (AgentConversationAction.RecoveryOperation) -> Void) {
        self.recovery = recovery
        self.chooseAgent = chooseAgent
        self.openTerminal = openTerminal
        self.updating = updating
        self.perform = perform
    }

    private var detail: String {
        switch recovery {
        case .resumeConversation: "Continue the saved conversation without resending the task."
        case .retryTask: "Starts a new conversation and resends any original task."
        case .closeOnly: "This session can’t be resumed."
        }
    }

    public var body: some View {
        AgentConversationHeader(updating ? "Updating session…" : recovery == .retryTask ? "Launch failed" : "Session ended",
                                systemImage: recovery == .retryTask ? "exclamationmark.triangle" : "stop.circle",
                                detail: updating ? nil : detail) {
            if recovery != .closeOnly {
                Button(recovery == .retryTask ? "Retry launch" : "Resume") { perform(.restart) }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("agent.recovery.restart")
            }
            chooseAgent
                .buttonStyle(.bordered)
            // A shell is where the user installs a missing CLI or tries the command by hand.
            if recovery == .retryTask, let openTerminal {
                Button("Open terminal", action: openTerminal)
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("agent.recovery.terminal")
            }
            Button { perform(.close) } label: {
                Text("Close")
                    #if os(iOS)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
                    #endif
            }
            .buttonStyle(.borderless)
            .accessibilityIdentifier("agent.recovery.close")
        }
    }
}

/// Reads can be superseded by a newer archive revision without releasing a resume in flight.
@MainActor @Observable
final class AgentConversationContent {
    private(set) var detail: AgentConversationDetail?
    private(set) var failure: String?
    private(set) var resuming = false
    private(set) var resumed = false
    private var identity: String?
    private var readID: UUID?
    private var resumeID: UUID?

    private func select(_ agent: AgentSessionInfo) -> String {
        let key = "\(agent.id)/\(agent.assignmentID ?? "")/\(agent.status)"
        if identity != key {
            identity = key
            detail = nil; failure = nil; resumed = false; resuming = false
            readID = nil; resumeID = nil
        }
        return key
    }

    func read(agent: AgentSessionInfo,
              request: @MainActor (AgentConversationAction) async throws -> WorktreeManagementResponse) async {
        let key = select(agent), id = UUID()
        readID = id
        failure = nil
        do {
            let response = try await request(.read)
            guard !Task.isCancelled, identity == key, readID == id else { return }
            switch response {
            case .agentConversation(let value):
                guard value.agentID == agent.id, value.assignmentID == agent.assignmentID else {
                    failure = "The conversation changed. Reload to see its current result."; return
                }
                detail = value
            case .error(_, let message, _, _): failure = message
            default: failure = "This host does not support saved conversations yet."
            }
        } catch {
            if !Task.isCancelled, identity == key, readID == id { failure = error.localizedDescription }
        }
    }

    func resume(agent: AgentSessionInfo, action: AgentConversationAction = .resume,
                request: @MainActor (AgentConversationAction) async throws -> WorktreeManagementResponse) async {
        let key = select(agent)
        guard !resuming, !resumed else { return }
        let id = UUID()
        resumeID = id; resuming = true; failure = nil
        defer { if resumeID == id { resuming = false } }
        do {
            let response = try await request(action)
            guard identity == key, resumeID == id else { return }
            switch response {
            case .agentConversation(let value):
                guard value.agentID == agent.id else { failure = "The host returned another session."; return }
                resumed = true
            case .error(_, let message, _, _): failure = message
            default: failure = "This host does not support saved conversations yet."
            }
        } catch { if identity == key, resumeID == id { failure = error.localizedDescription } }
    }
}
