import GrafttyProtocol
import SwiftUI

extension SidebarWorktreeContext {
    func chatAsk(session: String?, snapshot: AgentChatSnapshot) -> Self? {
        guard let session, questionIsStoppedTurn, questionPaneID == session, snapshot.canStartTurn,
              snapshot.terminalDraft?.isEmpty != false else { return nil }
        // Claude can mirror the input box. Wait for a confirmed empty draft
        // before offering a stopped-turn reply that types into that box.
        if worktree.chatAgent(session: session)?.provider == "claude", snapshot.terminalDraft == nil { return nil }
        return self
    }
}

/// @spec AGENT-6.255: While Chat and the Needs Attention agent card show the same provider request, they shall share choices and typed replies, require every answer before sending, and keep subsequent requests separate.
/// One draft per live request, shared by the agent card and Chat. Keep the
/// binding and token, never a transcript or a connection from another view.
@MainActor @Observable
final class AgentQuestionForm {
    let request: AgentChatPendingRequest
    private let binding: AgentChatBinding
    private let token: String?
    private var choices: [String: Set<String>] = [:]
    private var drafts: [String: String] = [:]
    private(set) var state: WorktreeContextAskModel.State = .idle

    init(request: AgentChatPendingRequest, snapshot: AgentChatSnapshot) {
        self.request = request
        binding = snapshot.binding
        token = snapshot.sessionToken
    }

    func matches(_ request: AgentChatPendingRequest, in snapshot: AgentChatSnapshot) -> Bool {
        self.request == request && binding == snapshot.binding && token == snapshot.sessionToken
    }

    var editable: Bool { state != .sending && state != .sent }

    func selected(_ label: String, for question: AgentChatQuestion) -> Bool {
        choices[question.id]?.contains(label) == true
    }

    func toggle(_ label: String, for question: AgentChatQuestion) {
        guard editable else { return }
        state = .idle
        if selected(label, for: question) {
            choices[question.id]?.remove(label)
        } else if question.multiSelect {
            choices[question.id, default: []].insert(label)
        } else {
            choices[question.id] = [label]
        }
    }

    func draft(for question: AgentChatQuestion) -> String { drafts[question.id] ?? "" }

    func edit(_ text: String, for question: AgentChatQuestion) {
        guard editable, text != draft(for: question) else { return }
        drafts[question.id] = text
        chooseReply(for: question)
    }

    func chooseReply(for question: AgentChatQuestion) {
        guard editable else { return }
        state = .idle
        if !question.multiSelect { choices[question.id] = nil }
    }

    var decision: AgentChatDecision? {
        guard let questions = request.questions else { return nil }
        var answers: [String: [String]] = [:]
        for question in questions {
            var labels = question.options.map(\.label).filter { selected($0, for: question) }
            if question.allowsText, labels.isEmpty || question.multiSelect {
                let text = draft(for: question).trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty, !labels.contains(text) { labels.append(text) }
            }
            answers[question.id] = labels
        }
        return request.allows(.answers(answers)) ? .answers(answers) : nil
    }

    func send(using answer: @MainActor (AgentChatDecision) async -> Bool) async {
        guard editable, let decision else { return }
        state = .sending
        if await answer(decision) {
            state = .sent
            drafts = [:]
        } else {
            state = .failed("Couldn’t send. Check that the question is still open and the host is connected.")
        }
    }
}

struct AgentChatQuestionsView: View {
    let model: AgentChatModel
    let snapshot: AgentChatSnapshot
    let request: AgentChatPendingRequest
    /// Chat keeps Send on screen while the choices scroll (AGENT-6.422).
    var pinsSend = false
    @Environment(WorktreeDecisionStore.self) private var store: WorktreeDecisionStore?
    @Environment(\.worktreeContextActions) private var actions
    @State private var localStore = WorktreeDecisionStore()

    var body: some View {
        let form = (store ?? localStore).form(for: request, in: snapshot)
        AgentQuestionFormLayout(pinsFooter: pinsSend) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Waiting for you").font(.caption.weight(.semibold)).foregroundStyle(.orange)
                ForEach(request.questions ?? []) { question in
                    prompt(question, form: form)
                        .disabled(!form.editable)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } footer: {
            HStack {
                Group {
                    switch form.state {
                    case .idle: EmptyView()
                    case .sending: Text("Sending…")
                    case .sent: Text("Sent")
                    case .failed(let message): Text(message)
                    }
                }
                .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Send") {
                    if let key = actions?.departureKey { WorktreeDepartureStore.shared.acted(in: key) }
                    Task { await model.answer(form) }
                }
                    .buttonStyle(.borderedProminent)
                    .disabled(!form.editable || form.decision == nil)
                    .accessibilityIdentifier("agent.chat.questions.send")
            }
        }
        .accessibilityElement(children: .contain)
    }

    private func prompt(_ question: AgentChatQuestion, form: AgentQuestionForm) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let header = question.header, !header.isEmpty {
                Text(header).font(.caption.weight(.medium)).foregroundStyle(.secondary)
            }
            Text(question.text).font(.headline).fixedSize(horizontal: false, vertical: true)
            if question.multiSelect { Text("Select all that apply").font(.caption).foregroundStyle(.secondary) }
            QuestionChoices(options: question.options.map { .init(label: $0.label, cost: $0.description) },
                            allowsText: question.allowsText, multiple: question.multiSelect, secondary: .secondary,
                            identifier: "agent.chat.\(question.id)",
                            draft: Binding(get: { form.draft(for: question) }, set: { form.edit($0, for: question) }),
                            selected: { form.selected($0, for: question) }) { label in
                if let label {
                    form.toggle(label, for: question)
                } else {
                    form.chooseReply(for: question)
                }
            }
        }
    }
}
