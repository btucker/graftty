import GrafttyProtocol
import SwiftUI

struct FiveWhysContext: Equatable, Sendable {
    let replyID: String
    let passage: String
    let evidence: [AgentChatItem]

    init?(reply: AgentChatItem, passage: String?, items: [AgentChatItem]) {
        guard reply.kind != .user, reply.kind != .notice, reply.isComplete else { return nil }
        replyID = reply.id
        self.passage = passage ?? reply.text
        let candidates: ArraySlice<AgentChatItem>
        if let turn = reply.turnID {
            candidates = items.filter { $0.turnID == turn }[...]
        } else if let end = items.firstIndex(where: { $0.id == reply.id }) {
            let before = items[...end]
            candidates = before.suffix(from: before.lastIndex(where: { $0.kind == .user }).map { $0 + 1 } ?? 0)
        } else { candidates = [] }
        evidence = candidates.filter { [.command, .fileChange, .reasoning, .tool].contains($0.kind) }
    }

    static func excerpt(_ item: AgentChatItem) -> String {
        let patches = (item.fileDiffs ?? [:]).sorted { $0.key < $1.key }.map { $0.key + "\n" + $0.value }
        return ([item.text] + [item.detail].compactMap { $0 } + patches).joined(separator: "\n")
    }

    func question(binding: AgentChatBinding, previous: [String]) -> AgentChatWhy {
        AgentChatWhy(binding: binding, passage: String(passage.prefix(8192)),
                     evidence: evidence.suffix(12).map { String(Self.excerpt($0).prefix(900)) },
                     previous: previous)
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
        if let index = recent.firstIndex(where: { $0.binding == binding && $0.context == context }) {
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

        func advance() async {
            if depth < lastDepth { select(depth + 1); return }
            guard !querying, answers.count < 5 else { return }
            error = nil
            querying = true
            depth = answers.count + 1
            defer { querying = false }
            switch await request(context.question(binding: binding, previous: answers)) {
            case .answer(let text): answers.append(text)
            case .busy: error = "The agent is busy or has a draft in Terminal. Try again when the session is idle."
            case .unsupported: error = "Update Graftty on the host Mac to ask this agent."
            case .timedOut: error = "The agent didn’t return an explanation in time. Check the session for a pending request."
            case .unavailable: error = "Couldn’t reach this conversation. Check the connection and try again."
            }
        }
    }
}

struct FiveWhysView: View {
    let trail: FiveWhysHistory.Trail
    let needsApproval: Bool
    let close: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let tickHeight: CGFloat = 44

    var body: some View {
        VStack(spacing: 16) {
            HStack {
                Text("Why?").font(.headline)
                Spacer()
                Button("Done", action: close).keyboardShortcut(.cancelAction)
            }
            HStack(spacing: 0) {
                deck
                VStack(spacing: 0) {
                    ForEach(0...trail.lastDepth, id: \.self) { level in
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
                .simultaneousGesture(DragGesture(minimumDistance: 4).onChanged { value in
                    let index = Int(value.location.y / tickHeight)
                    trail.select(min(trail.lastDepth, max(0, index)))
                })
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
                } else if trail.error != nil || trail.answers.count < 5 {
                    Button(trail.error == nil ? "Go deeper" : "Try again") { Task { await trail.advance() } }
                        .buttonStyle(.borderedProminent)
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
                Text(trail.answers[level - 1]).lineSpacing(4).textSelection(.enabled)
            } else if let error = trail.error {
                Label(error, systemImage: "exclamationmark.circle")
            } else if needsApproval {
                Text("The agent needs your approval before it can continue.")
                Button("Review in Chat", action: close)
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
