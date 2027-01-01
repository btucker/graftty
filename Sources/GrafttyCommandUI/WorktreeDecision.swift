import GrafttyProtocol
import SwiftUI

/// Only entering a worktree opens its question automatically. A refresh or a
/// new stop while the person is working must not take the keyboard away.
@MainActor @Observable
package final class WorktreeDecisionPresentation {
    package init() {}

    struct Visit: Equatable {
        let host: RemoteDeviceID?
        let worktree: SidebarActivityItem.WorktreeIdentity

        init(_ context: SidebarWorktreeContext) {
            host = context.worktree.origin?.deviceID
            worktree = context.item.worktreeIdentity
        }
    }

    private var visit: Visit?
    private var store = WorktreeDecisionStore()
    private var request: WorkspaceInputRequestDismissals.Request?

    /// One showing of the question. Asking for a question already on screen makes a new
    /// one, so its window can come forward.
    package struct Opening: Equatable {
        let id: Int
        package let byUser: Bool
    }
    package private(set) var opening: Opening?
    private var openings = 0
    package var isPresented: Bool { opening != nil }

    private func open(byUser: Bool) {
        openings += 1
        opening = Opening(id: openings, byUser: byUser)
    }

    func update(_ context: SidebarWorktreeContext?, automaticallyPresent: Bool = true,
                store: WorktreeDecisionStore? = nil) {
        if let store { self.store = store }
        let nextVisit = context.map(Visit.init)
        let nextRequest = context.flatMap { $0.questionIsStoppedTurn ? WorkspaceInputRequestDismissals.Request($0) : nil }
        if let nextRequest, self.store.consumeSidebarOpen(for: nextRequest) {
            open(byUser: true)
        } else if visit != nextVisit || request != nextRequest {
            opening = nil
            if automaticallyPresent, visit != nextVisit, let nextRequest, !self.store.isClosed(nextRequest) { open(byUser: false) }
        }
        visit = nextVisit
        request = nextRequest
    }

    func hide() {
        if isPresented, let request { store.close(request) }
        opening = nil
    }
    func show() { if request != nil { open(byUser: true) } }

    /// Closes one question, which may no longer be the one this visit shows.
    package func close(_ context: SidebarWorktreeContext) {
        guard let closed = WorkspaceInputRequestDismissals.Request(context) else { return }
        store.close(closed)
        if closed == request { opening = nil }
    }
}

/// The gallery and decision sheet share one answer per live occurrence.
/// Only keep a bounded set of recent questions in this window, never on disk.
@MainActor @Observable
public final class WorktreeDecisionStore {
    fileprivate typealias Request = WorkspaceInputRequestDismissals.Request
    @ObservationIgnored private var recent: [(Request, WorktreeContextAskModel)] = []

    @ObservationIgnored private var closed: [SidebarActivityItem.WorktreeIdentity: Request] = [:]
    fileprivate private(set) var sidebarOpen: SidebarActivityItem?

    public init() {}

    fileprivate func close(_ request: Request) { closed[request.worktree] = request }
    fileprivate func isClosed(_ request: Request) -> Bool { closed[request.worktree] == request }

    /// A sidebar click can precede the destination mounting or target the current worktree.
    public func openFromSidebar(_ item: SidebarActivityItem) {
        guard item.agentStop?.question != nil else { return }
        sidebarOpen = item
    }

    fileprivate func consumeSidebarOpen(for request: Request) -> Bool {
        guard let item = sidebarOpen, item.worktreeIdentity == request.worktree,
              item.occurrence == request.occurrence else { return false }
        sidebarOpen = nil
        return true
    }

    @ObservationIgnored private var forms: [AgentQuestionForm] = []

    func form(for request: AgentChatPendingRequest, in snapshot: AgentChatSnapshot) -> AgentQuestionForm {
        if let index = forms.firstIndex(where: { $0.matches(request, in: snapshot) }) {
            let form = forms.remove(at: index)
            forms.append(form)
            return form
        }
        let form = AgentQuestionForm(request: request, snapshot: snapshot)
        forms.append(form)
        if forms.count > 32 { forms.removeFirst() }
        return form
    }

    @ObservationIgnored private let asks = NSMapTable<ConversationModel, AskAnswers>.weakToStrongObjects()

    func asks(in model: ConversationModel) -> AskAnswers {
        if let answers = asks.object(forKey: model) { return answers }
        let answers = AskAnswers()
        asks.setObject(answers, forKey: model)
        return answers
    }

    package func hasUnsentReply(to context: SidebarWorktreeContext) -> Bool {
        model(for: context).map { $0.acceptsAnswer && !$0.draft.isEmpty } ?? false
    }

    func model(for context: SidebarWorktreeContext) -> WorktreeContextAskModel? {
        guard context.questionIsStoppedTurn, let key = Request(context) else { return nil }
        if let index = recent.firstIndex(where: { $0.0 == key }) {
            let entry = recent.remove(at: index)
            recent.append(entry)
            return entry.1
        }
        let model = WorktreeContextAskModel()
        recent.append((key, model))
        if recent.count > 32 { recent.removeFirst() }
        return model
    }
}

@MainActor
extension View {
    /// Keeps `presentation` on the worktree's question and lets its banner reopen it.
    package func worktreeDecisionTracking(_ context: SidebarWorktreeContext?, automaticallyPresent: Bool = true,
                                          presentation: WorktreeDecisionPresentation) -> some View {
        modifier(WorktreeDecisionTracking(boxed: .context(context), automaticallyPresent: automaticallyPresent, presentation: presentation))
    }

    /// A sheet gives the decision its own keyboard focus while keeping every
    /// terminal attached at its current grid size.
    /// The phone terminal shares this presentation state to yield keyboard
    /// input even when the user reopens a question.
    package func worktreeDecision<Sheet: View>(_ context: SidebarWorktreeContext?, automaticallyPresent: Bool = true,
        presentation: WorktreeDecisionPresentation? = nil,
        @ViewBuilder sheet: @escaping (SidebarWorktreeContext, @escaping () -> Void) -> Sheet) -> some View {
        modifier(WorktreeDecisionModifier(boxed: .context(context), automaticallyPresent: automaticallyPresent,
                                         sheet: sheet, presentation: presentation ?? WorktreeDecisionPresentation()))
    }
}

/// A context takes over 4 KB. Stored inline, it grows every view that shows a question,
/// and a large terminal view can exhaust an iPhone's main stack.
private indirect enum BoxedWorktreeContext {
    case context(SidebarWorktreeContext?)

    var value: SidebarWorktreeContext? {
        switch self { case .context(let context): context }
    }
}

private struct WorktreeDecisionTracking: ViewModifier {
    let boxed: BoxedWorktreeContext
    let automaticallyPresent: Bool
    let presentation: WorktreeDecisionPresentation
    @Environment(WorktreeDecisionStore.self) private var store: WorktreeDecisionStore?
    @Environment(WorktreeDecisionPresentation.self) private var inherited: WorktreeDecisionPresentation?

    private var context: SidebarWorktreeContext? { boxed.value }

    func body(content: Content) -> some View {
        let request = context.flatMap(WorkspaceInputRequestDismissals.Request.init)
        let update = { presentation.update(context, automaticallyPresent: automaticallyPresent, store: store) }
        content
            .environment(context == nil ? inherited : presentation)
            .onChange(of: context.map(WorktreeDecisionPresentation.Visit.init), initial: true) { update() }
            .onChange(of: request) { update() }
            .onChange(of: store?.sidebarOpen) { update() }
    }
}

private struct WorktreeDecisionModifier<Sheet: View>: ViewModifier {
    let boxed: BoxedWorktreeContext
    let automaticallyPresent: Bool
    let sheet: (SidebarWorktreeContext, @escaping () -> Void) -> Sheet
    @State var presentation: WorktreeDecisionPresentation

    private var context: SidebarWorktreeContext? { boxed.value }

    func body(content: Content) -> some View {
        content
            .worktreeDecisionTracking(context, automaticallyPresent: automaticallyPresent, presentation: presentation)
            .sheet(isPresented: Binding(get: { presentation.isPresented }, set: { if !$0 { presentation.hide() } })) {
                if let context, context.questionIsStoppedTurn {
                    sheet(context, presentation.hide)
                        .id(WorkspaceInputRequestDismissals.Request(context))
                }
            }
    }
}

package struct WorktreeDecisionView: View {
    let context: SidebarWorktreeContext
    let hide: () -> Void
    let showPreview: (() -> Void)?
    let onAnswered: (() -> Void)?
    @State private var showsContext = false

    package init(context: SidebarWorktreeContext, hide: @escaping () -> Void,
                 showPreview: (() -> Void)? = nil, onAnswered: (() -> Void)? = nil) {
        self.context = context
        self.hide = hide
        self.showPreview = showPreview
        self.onAnswered = onAnswered
    }

    package var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(context.worktree.displayName).font(.headline).lineLimit(1)
                Spacer(minLength: 8)
                if let showPreview {
                    Button("Preview", systemImage: "doc.richtext", action: showPreview)
                        .fixedSize()
                        .frame(minHeight: 44)
                        .accessibilityIdentifier("worktree.decision.preview")
                }
                if context.brief != nil {
                    Button(showsContext ? "Hide context" : "Context", systemImage: "clock.arrow.circlepath") {
                        showsContext.toggle()
                    }
                    #if os(iOS)
                    .labelStyle(.iconOnly)
                    .frame(minWidth: 44, minHeight: 44)
                    #endif
                    .help("Worktree context")
                }
                Button(action: hide) {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                        .frame(width: 24, height: 24)
                        .background(.secondary.opacity(0.12), in: Circle())
                        #if os(iOS)
                        .frame(width: 44, height: 44)
                        #endif
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel("Close decision")
                .help("Close and show terminal")
                .accessibilityIdentifier("worktree.decision.hide")
            }
            .padding(.horizontal, 20).padding(.vertical, 12)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if showsContext, let brief = context.brief {
                        Text(brief.title).font(.title3.bold())
                        if let purpose = brief.context { Text(purpose) }
                        Text(agentText: brief.completed)
                        ForEach(brief.decisions.indices, id: \.self) { index in
                            Label(brief.decisions[index], systemImage: "checkmark")
                        }
                        Divider()
                    }
                    WorktreeContextAsk(context: context, secondary: .secondary, files: context.questionFiles,
                        evidence: AgentAskEvidenceView(files: [],
                            source: AgentAskEvidence.launchSource(context: context, session: context.questionPaneID),
                            secondary: .secondary), onAnswered: onAnswered)
                }
                .padding(20)
                .frame(maxWidth: 600, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
        }
    }
}
