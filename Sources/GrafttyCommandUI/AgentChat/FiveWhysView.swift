import GrafttyProtocol
import SwiftUI

struct FiveWhysContext: Equatable, Sendable {
    let replyID: String
    let passage: String
    let evidence: [AgentChatItem]

    init?(reply: AgentChatItem, passage: String?, items: [AgentChatItem]) {
        guard reply.kind != .user, reply.kind != .notice, reply.isComplete else { return nil }
        replyID = reply.id
        self.passage = Self.bounded(passage ?? reply.text)
        let candidates: ArraySlice<AgentChatItem>
        if let turn = reply.turnID {
            candidates = items.filter { $0.turnID == turn }[...]
        } else if let end = items.firstIndex(where: { $0.id == reply.id }) {
            let before = items[...end]
            candidates = before.suffix(from: before.lastIndex(where: { $0.kind == .user }).map { $0 + 1 } ?? 0)
        } else { candidates = [] }
        evidence = candidates.filter { [.command, .fileChange, .reasoning, .tool].contains($0.kind) }
    }

    init?(selection: String) {
        guard !selection.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        replyID = "terminal"
        passage = Self.bounded(selection)
        evidence = []
    }

    private static func bounded(_ text: String) -> String {
        guard text.prefix(8193).count > 8192 else { return text }
        return String(text.prefix(4080)) + "\n… middle omitted …\n" + String(text.suffix(4080))
    }

    static func excerpt(_ item: AgentChatItem) -> String {
        [item.text, item.detail].compactMap { $0 }.joined(separator: "\n")
    }

    func question(binding: AgentChatBinding, previous: [String], question: String = "Why?") -> AgentChatWhy {
        AgentChatWhy(binding: binding, passage: passage,
                     evidence: evidence.suffix(12).map { String(Self.excerpt($0).prefix(900)) },
                     previous: previous, question: question)
    }
}

/// Keep requested answers across sheet dismissal and Terminal switches.
@MainActor
final class FiveWhysHistory {
    private var recent: [Trail] = []
    typealias Request = @MainActor (AgentChatWhy) async -> AgentChatWhy.Result
    private let request: Request

    init(request: @escaping Request) {
        self.request = request
    }

    func open(_ context: FiveWhysContext, binding: AgentChatBinding) -> Trail {
        let trail: Trail
        // Later tool output can add evidence to the same completed passage.
        // Keep the answer and draft the user already saw for that passage.
        if let index = recent.firstIndex(where: {
            $0.binding == binding && $0.context.replyID == context.replyID && $0.context.passage == context.passage
        }) {
            trail = recent.remove(at: index)
        } else {
            trail = Trail(context: context, binding: binding, request: request)
        }
        recent.insert(trail, at: 0)
        if recent.count > 12 { recent.removeLast() }
        return trail
    }

    @MainActor @Observable
    final class Trail: Identifiable {
        let context: FiveWhysContext
        let binding: AgentChatBinding
        private(set) var answers: [String] = []
        private(set) var questions: [String] = []
        var draftQuestion = ""
        private(set) var querying = false
        private(set) var error: String?

        private let request: Request
        private(set) var depth = 0
        var lastDepth: Int { answers.count + (querying || error != nil ? 1 : 0) }

        init(context: FiveWhysContext, binding: AgentChatBinding, request: @escaping Request) {
            self.context = context
            self.binding = binding
            self.request = request
        }

        func select(_ level: Int) {
            guard (0...lastDepth).contains(level) else { return }
            depth = level
        }

        func askIfNew() async {
            guard lastDepth == 0 else { return }
            await advance()
        }

        var questionTooLong: Bool { draftQuestion.utf8.count > 1024 }

        func advance() async {
            if depth < lastDepth { select(depth + 1); return }
            guard !querying, !questionTooLong else { return }
            let edited = draftQuestion.trimmingCharacters(in: .whitespacesAndNewlines)
            let prompt = edited.isEmpty ? "Why?" : edited
            error = nil
            querying = true
            depth = answers.count + 1
            defer { querying = false }
            switch await request(context.question(binding: binding, previous: answers, question: prompt)) {
            case .answer(let text, let nextQuestion):
                answers.append(text)
                questions.append(prompt)
                draftQuestion = nextQuestion ?? ""
            case .busy: error = "The agent is busy or has a draft in Terminal. Try again when the session is idle."
            case .unsupported: error = "Update Graftty on the host Mac to ask this agent."
            case .timedOut: error = "The agent didn’t return an explanation in time. Check the session for a pending request."
            case .unavailable: error = "Couldn’t reach this conversation. Check the connection and try again."
            }
        }
    }
}

struct FiveWhysView: View {
    @Bindable var trail: FiveWhysHistory.Trail
    let needsApproval: Bool
    let close: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @GestureState private var dragOrigin: Int?
    private let tickHeight: CGFloat = 44

    var body: some View {
        let firstTick = dragOrigin ?? max(0, min(trail.depth - 2, trail.lastDepth - 4))
        VStack(spacing: 16) {
            HStack {
                Text("Why?").font(.headline)
                Spacer()
                Button("Done", action: close).keyboardShortcut(.cancelAction)
            }
            HStack(spacing: 0) {
                deck
                VStack(spacing: 0) {
                    ForEach(firstTick...min(trail.lastDepth, firstTick + 4), id: \.self) { level in
                        Button { trail.select(level) } label: {
                            HStack(spacing: 4) {
                                Capsule().frame(width: level == trail.depth ? 14 : 7, height: 2)
                                Text("\(level)").font(.caption.monospacedDigit())
                            }
                            .frame(width: 44, height: tickHeight, alignment: .trailing).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(level == trail.depth ? Color.accentColor : .secondary)
                        .accessibilityLabel(label(level))
                        .accessibilityAddTraits(level == trail.depth ? .isSelected : [])
                    }
                }
                .simultaneousGesture(DragGesture(minimumDistance: 4)
                    .updating($dragOrigin) { _, origin, _ in origin = origin ?? firstTick }
                    .onChanged { value in
                        let index = firstTick + Int(value.location.y / tickHeight)
                        trail.select(min(trail.lastDepth, max(0, index)))
                    })
            }
            if trail.depth == trail.lastDepth, !trail.answers.isEmpty, !trail.querying {
                TextField("Ask a follow-up", text: $trail.draftQuestion, axis: .vertical)
                    .lineLimit(1...3)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Follow-up question")
                if trail.questionTooLong {
                    Text("Shorten your question to continue.").font(.caption).foregroundStyle(.secondary)
                }
            }
            HStack {
                Button { trail.select(trail.depth - 1) } label: {
                    Label("Back", systemImage: "chevron.left")
                }.disabled(trail.depth == 0).keyboardShortcut(.upArrow, modifiers: [])
                Spacer()
                if trail.depth < trail.lastDepth {
                    Button("Next") { trail.select(trail.depth + 1) }
                        .keyboardShortcut(.downArrow, modifiers: [])
                } else if trail.querying {
                    Text("Level \(trail.lastDepth)").font(.caption).foregroundStyle(.secondary)
                } else {
                    Button(trail.error == nil ? "Go deeper" : "Try again") { Task { await trail.advance() } }
                        .buttonStyle(.borderedProminent)
                        .disabled(trail.questionTooLong)
                }
            }
        }
        .padding(20)
        .background(.primary.opacity(0.045))
        .background(.background)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.26), value: trail.depth)
        #if os(macOS)
        .frame(minWidth: 430, idealWidth: 560, minHeight: 420, idealHeight: 540)
        #else
        .presentationDetents([.large])
        #endif
    }

    private func label(_ level: Int) -> String { level == 0 ? "Passage" : "Why \(level)" }

    private var deck: some View {
        let first = max(trail.depth - 3, 0)
        return ZStack(alignment: .top) {
            ForEach(first...trail.depth, id: \.self) { level in
                let distance = trail.depth - level
                VStack(alignment: .leading, spacing: 10) {
                    if distance > 0 {
                        Button { trail.select(level) } label: {
                            HStack {
                                Text(label(level)).font(.subheadline.weight(.semibold)).fixedSize()
                                Text(level == 0 ? trail.context.passage : trail.answers[level - 1])
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                Spacer(minLength: 0)
                            }.contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    } else {
                        Text(label(level)).font(.subheadline.weight(.semibold)).foregroundStyle(.tint)
                            .accessibilityAddTraits(.isHeader)
                        ScrollView {
                            card(level).frame(maxWidth: .infinity, alignment: .leading)
                        }.id(level)
                    }
                }
                .padding(.horizontal, 16).padding(.vertical, 12)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(.background, in: RoundedRectangle(cornerRadius: 16))
                .overlay { RoundedRectangle(cornerRadius: 16).stroke(.secondary.opacity(0.23)) }
                .shadow(color: .black.opacity(0.12), radius: 8, y: 2)
                .scaleEffect(1 - CGFloat(distance) * 0.055, anchor: .top)
                .opacity(1 - Double(distance) * 0.08)
                .padding(.top, CGFloat(level - first) * 36)
                .zIndex(Double(level))
            }
        }
        .simultaneousGesture(DragGesture(minimumDistance: 30).onEnded { drag in
            let delta = drag.translation
            guard abs(delta.width) > 55, abs(delta.width) > 2 * abs(delta.height) else { return }
            trail.select(trail.depth + (delta.width > 0 ? -1 : 1))
        })
    }

    @ViewBuilder private func card(_ level: Int) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            if level == 0 {
                Text(trail.context.passage).textSelection(.enabled)
            } else if level <= trail.answers.count {
                if level > 1 { Text(trail.questions[level - 1]).font(.headline) }
                Text(trail.answers[level - 1]).lineSpacing(4).textSelection(.enabled)
            } else if let error = trail.error {
                Label(error, systemImage: "exclamationmark.circle")
            } else if needsApproval {
                Text("The agent needs your approval before it can continue.")
                Button("Review in session", action: close)
            } else {
                ProgressView("Asking the agent…").frame(maxWidth: .infinity).padding(.vertical, 30)
            }
            if !trail.context.evidence.isEmpty {
                DisclosureGroup("Evidence from this turn") {
                    ForEach(trail.context.evidence) { item in
                        Text(FiveWhysContext.excerpt(item)).font(.callout.monospaced()).textSelection(.enabled)
                    }
                }.font(.callout)
            }
        }
    }
}

/// Created only by the selection menu. Reattaching a channel must never
/// issue another skill invocation or redirect the selection to a new task.
@MainActor @Observable
public final class TerminalWhyRequest: Identifiable {
    private let context: FiveWhysContext
    private let agentID: String
    private let assignmentID: String?
    private let conversationID: String?
    private let connection: AgentChatConnection
    let model: AgentChatModel
    private(set) var trail: FiveWhysHistory.Trail?
    private(set) var failed = false

    public init?(selection: String, agentID: String, assignmentID: String?,
                 conversationID: String? = nil, model: AgentChatModel, connection: AgentChatConnection) {
        guard let context = FiveWhysContext(selection: selection) else { return nil }
        self.context = context
        self.agentID = agentID
        self.assignmentID = assignmentID
        self.conversationID = conversationID
        self.model = model
        self.connection = connection
    }

    func run() async {
        await model.run(connection) { snapshot in
            guard self.trail == nil, !self.failed else { return }
            guard snapshot.binding.agentID == self.agentID, snapshot.endedReason == nil,
                  self.assignmentID == nil || snapshot.binding.assignmentID == self.assignmentID,
                  self.conversationID == nil || snapshot.binding.conversationID == self.conversationID else {
                self.failed = true
                return
            }
            let trail = self.model.explanations.open(self.context, binding: snapshot.binding)
            self.trail = trail
            Task { await trail.askIfNew() }
        }
    }
}

public struct TerminalWhyView: View {
    let request: TerminalWhyRequest
    @Environment(\.dismiss) private var dismiss

    public init(request: TerminalWhyRequest) { self.request = request }

    public var body: some View {
        Group {
            if let trail = request.trail {
                let snapshot = request.model.snapshot
                FiveWhysView(trail: trail, needsApproval: snapshot?.turnState == .waitingOnRequest
                             || snapshot?.requests.isEmpty == false, close: { dismiss() })
            } else {
                VStack(spacing: 16) {
                    if request.failed || request.model.unavailable != nil {
                        Text("Couldn’t reach the selected agent session.")
                    } else {
                        ProgressView("Connecting to the agent…")
                    }
                    Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                }.padding(32)
            }
        }
        .task { await request.run() }
    }
}
