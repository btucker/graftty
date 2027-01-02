import GrafttyProtocol
import SwiftUI

/// The open question, plan or approval, in the place of the message box. The app puts a
/// `WorktreeDecisionStore` and an `AskHost` in the environment.
public struct AskView: View {
    private let model: ConversationModel
    private let theme: GhosttyThemeColors
    @Environment(WorktreeDecisionStore.self) private var store: WorktreeDecisionStore?
    @Environment(\.askHost) private var host
    @State private var localStore = WorktreeDecisionStore()

    public init(model: ConversationModel, theme: GhosttyThemeColors) {
        self.model = model
        self.theme = theme
    }

    public var body: some View {
        if let record = model.openAsk, case .ask(let ask) = record.body {
            let content = AskContent(ask, actor: record.actor, settings: model.view.settings, agentName: host.agentName)
            let asks = (store ?? localStore).asks(in: model)
            AskPresenter(actions: .init(content: content, answer: asks.answer(to: record.id, content), asks: asks, model: model, host: host),
                         theme: theme)
                .id(record.id)
        }
    }
}

/// What the buttons of one ask do.
@MainActor
struct AskActions {
    let content: AskContent
    let answer: AskAnswer
    let asks: AskAnswers
    let model: ConversationModel
    let host: AskHost

    var offersRestart: Bool { host.restart != nil && answer.offersRestart(content) }
    var offersTerminal: Bool { host.openTerminal != nil && answer.offersTerminal(content) }
    var canSend: Bool { answer.canEdit && answer.submission(content) != nil }
    var notePrompt: String { answer.notePrompt(content) ?? "Add a note" }
    var panel: ConversationPanelItem { .plan(answer.askID) }

    var sendTitle: String {
        switch answer.phase.open {
        case .sending: answer.isRestarting ? "Restarting \(host.agentName)…" : "Sending…"
        case .sent: answer.answeredElsewhere == nil ? "Sent" : "Already answered"
        default: offersRestart ? "Restart and send as a message" : answer.sendTitle(content)
        }
    }

    func send() {
        guard let submission = answer.submission(content) else { return }
        if offersRestart, let restart = host.restart {
            deliver { await answer.restartAndSend(content, next: host.next?.name, using: restart) }
        } else {
            send(submission)
        }
    }

    /// Someone who presses Return may only be on the way to the next question.
    func sendOnReturn() { if !answer.leavesOptionalQuestions(content) { send() } }

    func send(approving decision: AgentChatDecision) { send(answer.submission(approving: decision)) }

    private func send(_ submission: AskSubmission) {
        deliver { await answer.send(submission, to: model, next: host.next?.name) }
    }

    private func deliver(_ send: @escaping () async -> Void) {
        Task {
            await send()
            asks.offerNext(after: answer, in: model)
        }
    }

    func approvalTitle(_ decision: AgentChatDecision, _ name: String) -> String {
        guard answer.lastDecision == decision else { return name }
        switch answer.phase.open {
        case .sending: return "Sending…"
        case .failed: return "\(name) again"
        default: return name
        }
    }

    func writeMessage() { model.isQuestionFolded = true }
    func openQuestion() {
        model.isQuestionFolded = false
        host.goToNow?()
    }
}

/// Keeps the answer and the conversation in step, and draws the arrangement that fits.
private struct AskPresenter: View {
    let actions: AskActions
    let theme: GhosttyThemeColors
    @Environment(\.conversationArrangement) private var arrangement
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var answer: AskAnswer { actions.answer }
    private var model: ConversationModel { actions.model }

    private var isFolded: Bool { actions.host.folds(model) }

    var body: some View {
        let style = AskStyle(metrics: arrangement == .stacked ? .phone : .mac, theme: theme)
        ZStack(alignment: .bottom) {
            if isFolded {
                AskBar(title: actions.content.title, style: style, open: actions.openQuestion)
                    .transition(.opacity.combined(with: .offset(y: -8)))
            } else if arrangement == .stacked {
                AskSheet(actions: actions, style: style)
            } else {
                AskCard(actions: actions, style: style)
                    .transition(.opacity.combined(with: .offset(y: 24)))
            }
        }
        .animation(ConversationMotion.animation(ConversationMotion.move, reduceMotion: reduceMotion), value: isFolded)
        .onAppear(perform: appear)
        .onDisappear { if !model.view.isOpen(answer.askID) { answer.hasClosed = true } }
        .onChange(of: model.isQuestionFolded) { answer.fold(model.isQuestionFolded) }
        .onChange(of: answer.picks, initial: true) { model.choice = .init(askID: answer.askID, answers: answer.picks) }
        .onChange(of: arrangement, placePlan)
    }

    private func appear() {
        placePlan()
        answer.reopen(actions.content)
        guard answer.isNew else {
            model.isQuestionFolded = answer.phase.isFolded
            return
        }
        answer.isNew = false
        model.isQuestionFolded = false
        AccessibilityNotification.Announcement("\(actions.host.agentName) needs you. \(actions.content.title)").post()
    }

    /// The sheet shows the plan itself.
    private func placePlan() {
        if arrangement == .stacked, model.panel == actions.panel {
            model.panel = nil
            answer.hasOpenedPlan = false
        }
        guard actions.content.plan != nil, arrangement == .sideBySide, !answer.hasOpenedPlan else { return }
        answer.hasOpenedPlan = true
        guard model.panel == nil || model.panel == actions.asks.panelOpenedByApp else { return }
        model.panel = actions.panel
        actions.asks.panelOpenedByApp = actions.panel
    }
}

private extension ConversationView {
    func isOpen(_ askID: String) -> Bool {
        requests.contains { $0.rows.contains { row in
            guard case .ask(let record) = row.content, record.id == askID, case .ask(let ask) = record.body else { return false }
            return ask.state == .open
        } }
    }
}

/// The question in one line, while the user does something else.
struct AskBar: View {
    let title: String
    let style: AskStyle
    let open: () -> Void

    var body: some View {
        let metrics = style.metrics, shape = RoundedRectangle(cornerRadius: metrics.shared.questionRadius)
        HStack(spacing: metrics.buttonInset) {
            VStack(alignment: .leading, spacing: 0) {
                Text("Needs you").askText(metrics.shared.detail).foregroundStyle(style.palette.needsYou)
                Text(title).askText(metrics.shared.body).foregroundStyle(style.palette.text).lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            AskButton(title: "Answer", look: .main, style: style, action: open)
                .accessibilityIdentifier("conversation.ask.open")
        }
        .padding(metrics.barInsets)
        .background(style.palette.raised, in: shape)
        .overlay(shape.strokeBorder(style.palette.needsYou, lineWidth: metrics.shared.questionOutline).allowsHitTesting(false))
        .contentShape(shape)
        .onTapGesture(perform: open)
        .padding(metrics.outerInsets)
        .frame(maxWidth: ConversationMetrics.maximumBoxWidth)
    }
}

/// After an answer: the next agent that needs the user. It goes above the message box.
public struct AskOffer: View {
    private let model: ConversationModel
    private let theme: GhosttyThemeColors
    @Environment(WorktreeDecisionStore.self) private var store: WorktreeDecisionStore?
    @Environment(\.askHost) private var host
    @Environment(\.conversationArrangement) private var arrangement

    public init(model: ConversationModel, theme: GhosttyThemeColors) {
        self.model = model
        self.theme = theme
    }

    public var body: some View {
        if let asks = store?.asks(in: model), asks.offer(in: model) != nil {
            let style = AskStyle(metrics: arrangement == .stacked ? .phone : .mac, theme: theme), shared = style.metrics.shared
            HStack(spacing: style.metrics.buttonInset) {
                if let next = host.next {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(next.name).askText(shared.body, ConversationMetrics.strong).foregroundStyle(style.palette.text)
                        Text(next.question).askText(shared.small).foregroundStyle(style.palette.needsYou).lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityElement(children: .combine)
                    if let openNext = host.openNext {
                        AskButton(title: arrangement == .stacked ? "Open" : "Open \(next.name)", look: .outlined, style: style) {
                            asks.dismissOffer()
                            openNext()
                        }
                        .accessibilityIdentifier("conversation.ask.next")
                    }
                } else {
                    Text("No other agent needs you.").askText(shared.small).foregroundStyle(style.palette.quiet)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                Button { asks.dismissOffer() } label: {
                    Image(systemName: "xmark").foregroundStyle(style.palette.quiet)
                        .frame(width: shared.mainButtonTarget, height: shared.mainButtonTarget).contentShape(Rectangle())
                }
                .buttonStyle(AskPressStyle())
                .accessibilityLabel("Dismiss")
                .accessibilityIdentifier("conversation.ask.next.dismiss")
            }
            .padding(.leading, style.metrics.outerInsets.leading + style.metrics.textInset)
            .padding(.trailing, style.metrics.outerInsets.trailing)
            .frame(maxWidth: ConversationMetrics.maximumBoxWidth)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
