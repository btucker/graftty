import GrafttyProtocol
import Observation
import SwiftUI

/// An answer picked or typed in Context, for the agent that asked.
public struct AttentionAnswer: Sendable {
    public let worktree: WorktreePanes
    /// The asking agent's pane session.
    public let paneID: String
    /// The question being answered, so the host can refuse a stale answer.
    public let occurrence: SidebarAttentionOccurrence
    public let text: String

    /// The management request that delivers this answer on the asking agent's host.
    public var request: WorktreeManagementRequest {
        .answerRequest(worktreeID: worktree.path, paneID: paneID, occurrence: occurrence, text: text)
    }

    /// nil when the host accepted the answer; otherwise what to tell the user.
    public static func failureMessage(for response: WorktreeManagementResponse) -> String? {
        switch response {
        case .ok: return nil
        case .error(let code, let message, _, _):
            // A host from before answer_request can't decode it.
            return code == "malformed-request" ? "Update Graftty on the host to answer from here." : message
        default: return "The host couldn't deliver this answer."
        }
    }
}

/// The question waiting for the user, at the end of the Context scroll (CONTEXT-61).
struct WorktreeContextAsk: View {
    /// The pane and question an answer goes to.
    struct Target {
        let worktree: WorktreePanes
        let paneID: String
        let occurrence: SidebarAttentionOccurrence
    }

    /// What the ask block offers for this kind of question.
    struct Affordances {
        let question: String?
        let options: [AttentionRecap.Option]
        let catchUp: String?
        /// Set only when this client can type an answer into a stopped agent.
        let target: Target?
        var showsReply: Bool { target != nil }
        var answerInTerminal: Bool { target == nil }

        init(_ context: SidebarWorktreeContext, canSend: Bool) {
            question = context.question
            options = context.questionOptions
            catchUp = context.questionCatchUp
            if canSend, context.questionIsStoppedTurn, let paneID = context.questionPaneID,
               let occurrence = context.questionOccurrence {
                target = Target(worktree: context.worktree, paneID: paneID, occurrence: occurrence)
            } else {
                target = nil
            }
        }
    }

    let context: SidebarWorktreeContext
    let secondary: Color
    /// The files the question names, directly beneath it (CONTEXT-112).
    var files: [String] = []
    /// What started the agent, after the answer controls: supporting context (CONTEXT-112).
    var evidence: AgentAskEvidenceView?
    var onAnswered: (() -> Void)? = nil
    /// Where to answer when this view cannot send. Nil while that is unknown.
    var answerPlace: AgentAnswerPlace? = .terminal
    /// Chat keeps Send on screen while the question scrolls (AGENT-6.422).
    var pinsSend = false
    @Environment(\.worktreeContextActions) private var actions
    @Environment(WorktreeDecisionStore.self) private var store: WorktreeDecisionStore?
    @State private var localStore = WorktreeDecisionStore()
    @State private var wide = false

    var body: some View {
        let ask = Affordances(context, canSend: actions?.answerQuestion != nil)
        let model = (store ?? localStore).model(for: context) ?? WorktreeContextAskModel()
        if let question = ask.question {
            AgentQuestionFormLayout(pinsFooter: pinsSend) {
                VStack(alignment: .leading, spacing: 12) {
                Text("Waiting for you").font(.caption.weight(.semibold)).foregroundStyle(.orange)
                if let illustration = context.questionItem?.agentStop?.recap?.illustration {
                    let sideBySide = wide && ask.catchUp != nil
                    let layout = sideBySide ? AnyLayout(HStackLayout(spacing: 18)) : AnyLayout(VStackLayout(spacing: 12))
                    layout {
                        DecisionIllustration(illustration: illustration)
                            .id(illustration)
                            .frame(maxWidth: sideBySide ? 288 : .infinity)
                        reason(ask.catchUp)
                    }
                } else {
                    reason(ask.catchUp)
                }
                Text(agentText: question).font(.title3.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
                if !files.isEmpty { AgentAskFilesLine(files: files, secondary: secondary) }
                QuestionChoices(options: ask.options, allowsText: ask.showsReply, secondary: secondary,
                                identifier: "worktree.context.ask", draft: Binding(get: { model.draft }, set: model.edit),
                                selected: { model.selection == $0 }, choose: model.select)
                    .disabled(!ask.showsReply || !model.acceptsAnswer)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } footer: {
                HStack {
                    status(ask, model: model)
                    if let target = ask.target, let answer = actions?.answerQuestion {
                        Spacer()
                        Button("Send") {
                            let text = model.answer
                            Task { await model.send(text, to: target, onAnswered: onAnswered, using: answer) }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(!model.acceptsAnswer || model.answer.isEmpty)
                        .accessibilityIdentifier("worktree.context.ask.send")
                    }
                }
                if let evidence { evidence.padding(.top, 2) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("worktree.context.ask")
            .onGeometryChange(for: Bool.self) { $0.size.width >= 500 } action: { wide = $0 }
        }
    }

    @ViewBuilder private func reason(_ text: String?) -> some View {
        if let text {
            Text(agentText: text).font(.body).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("worktree.context.ask.why")
        }
    }

    @ViewBuilder private func status(_ ask: Affordances, model: WorktreeContextAskModel) -> some View {
        Group {
            if ask.answerInTerminal {
                AgentAnswerPlaceHint(place: answerPlace, secondary: secondary)
            } else {
                switch model.state {
                case .idle: EmptyView()
                case .sending: Text("Sending…")
                case .sent: Text("Sent")
                case .failed(let message): Text(message)
                }
            }
        }
        .font(.caption).foregroundStyle(secondary).fixedSize(horizontal: false, vertical: true)
    }
}

private struct DecisionIllustration: View {
    let illustration: AttentionRecap.Illustration
    @State private var image: Image?

    var body: some View {
        Group {
            if let image {
                image.resizable().scaledToFit()
                    .frame(maxWidth: 384)
                    .padding(8)
                    .background(.white, in: RoundedRectangle(cornerRadius: 10))
                    .accessibilityLabel(illustration.description)
            } else {
                Text(illustration.description).font(.callout)
            }
        }
        .frame(maxWidth: .infinity)
        .task {
            let png = await Task.detached(priority: .userInitiated) { [illustration] in
                WorktreeDrawingLocalRenderer.renderPNG(svg: illustration.svg, hue: 235, pixels: 384)
            }.value
            guard !Task.isCancelled else { return }
            image = png.flatMap(DrawingImage.decode)
        }
    }
}

/// Sending state for one question: idle, sending, sent until the question changes,
/// or failed with the host's message and ready to try again (CONTEXT-62).
@MainActor @Observable
final class WorktreeContextAskModel {
    enum State: Equatable { case idle, sending, sent, failed(String) }

    private(set) var state: State = .idle

    private(set) var draft = ""
    private(set) var selection: String?
    var answer: String { selection ?? draft.trimmingCharacters(in: .whitespacesAndNewlines) }

    func edit(_ value: String) {
        // Losing focus can write the same reply back after an option was picked.
        guard value != draft else { return }
        draft = value
        select(nil)
    }

    func select(_ label: String?) {
        selection = label
        if case .failed = state { state = .idle }
    }

    var acceptsAnswer: Bool { state != .sending && state != .sent }

    // The store scopes state to the occurrence. Take the latest route only
    // at Send so drafts never retain a workspace or its terminal history.
    func send(_ text: String, to target: WorktreeContextAsk.Target,
              onAnswered: (() -> Void)? = nil, using send: @MainActor (AttentionAnswer) async -> String?) async {
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard acceptsAnswer, !line.isEmpty else { return }
        state = .sending
        let failure = await send(AttentionAnswer(worktree: target.worktree, paneID: target.paneID,
                                                 occurrence: target.occurrence, text: line))
        state = failure.map(State.failed) ?? .sent
        if failure == nil {
            draft = ""
            onAnswered?()
        }
    }
}

/// The same choices and growing reply editor for a stopped turn or a live tool.
struct QuestionChoices: View {
    let options: [AttentionRecap.Option]
    let allowsText: Bool
    var multiple = false
    let secondary: Color
    let identifier: String
    @Binding var draft: String
    let selected: (String) -> Bool
    /// Nil activates the user's own reply.
    let choose: (String?) -> Void
    @FocusState private var editing: Bool

    nonisolated static func replyLabel(for options: [AttentionRecap.Option]) -> String {
        let hasOther = options.contains { $0.label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "other" }
        return hasOther ? "Other reply" : "Other"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(options, id: \.label) { option in
                choice(option.label, cost: option.cost, suggested: option.suggested == true,
                       selected: selected(option.label), identifier: "\(identifier).option.\(option.label)") {
                    editing = false
                    choose(option.label)
                }
            }
            if allowsText {
                if options.isEmpty {
                    replyField
                } else {
                    let usingText = multiple || !options.contains { selected($0.label) }
                    choice(Self.replyLabel(for: options),
                           selected: usingText && (editing || !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty),
                           identifier: "\(identifier).other") {
                        choose(nil)
                        editing = true
                    } detail: {
                        replyField.padding([.horizontal, .bottom], 12)
                    }
                }
            }
        }
    }

    private var replyField: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        return TextField("Type a reply…", text: $draft, axis: .vertical)
            .textFieldStyle(.plain)
            .lineLimit(3...)
            .focused($editing)
            .padding(.horizontal, 10).padding(.vertical, 8)
            .background(.background, in: shape)
            .overlay(shape.strokeBorder(editing ? Color.accentColor.opacity(0.65) : secondary.opacity(0.35))
                .allowsHitTesting(false))
            .contentShape(shape)
            .simultaneousGesture(TapGesture().onEnded {
                choose(nil)
                editing = true
            })
            .accessibilityIdentifier("\(identifier).reply")
    }

    private func choice<Detail: View>(_ label: String, cost: String? = nil, suggested: Bool = false,
                                      selected: Bool, identifier: String, choose: @escaping () -> Void,
                                      @ViewBuilder detail: () -> Detail = { EmptyView() }) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: choose) {
                HStack(spacing: 10) {
                    Image(systemName: multiple ? (selected ? "checkmark.square.fill" : "square")
                                               : (selected ? "largecircle.fill.circle" : "circle"))
                        .foregroundStyle(selected ? Color.accentColor : secondary)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(label).font(.callout.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
                        if let cost {
                            Text(cost).font(.caption).foregroundStyle(secondary).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Spacer(minLength: 4)
                    if suggested { Text("Suggested").font(.caption).foregroundStyle(secondary) }
                }
                .padding(.horizontal, 12).padding(.vertical, 9)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(RoundedRectangle(cornerRadius: 8))
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityIdentifier(identifier)
            detail()
        }
        .background(Color.accentColor.opacity(selected ? 0.08 : 0), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8)
            .strokeBorder(selected ? Color.accentColor : secondary.opacity(0.3), lineWidth: 1)
            .allowsHitTesting(false))
    }
}
