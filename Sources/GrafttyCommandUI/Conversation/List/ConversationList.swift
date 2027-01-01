import GrafttyProtocol
import SwiftUI

/// The rows of a conversation. It opens where the model says the reader was.
public struct ConversationList: View {
    typealias Render = (ConversationPart, ConversationOpenRows) -> AnyView

    private let model: ConversationModel
    private let render: Render
    private let look: ConversationListLook?
    private let bottomInset: CGFloat
    private let loadEarlier: (@MainActor () async -> Void)?
    @State private var open = ConversationOpenRows()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// `bottomInset` is the height of what lies over the end of the list.
    public init(model: ConversationModel, bottomInset: CGFloat = 0, loadEarlier: (@MainActor () async -> Void)? = nil,
                row: @escaping (ConversationRow) -> AnyView) {
        self.init(model: model, bottomInset: bottomInset, loadEarlier: loadEarlier, look: nil) { part, _ in row(part.row) }
    }

    /// The conversation's own rows.
    public init(model: ConversationModel, theme: GhosttyThemeColors, agentName: String, bottomInset: CGFloat = 0,
                loadEarlier: (@MainActor () async -> Void)? = nil,
                detail: @escaping @MainActor (_ recordID: String, _ offset: Int) async -> Data?,
                openTerminal: @escaping @MainActor () -> Void) {
        let palette = ConversationPalette(theme: theme)
        self.init(model: model, bottomInset: bottomInset, loadEarlier: loadEarlier, look: .init(theme: theme, agentName: agentName)) { part, open in
            AnyView(ConversationRowView(part: part, context: .init(model: model, open: open, agentName: agentName, theme: theme,
                                                                   palette: palette, detail: detail, openTerminal: openTerminal)))
        }
    }

    init(model: ConversationModel, open: ConversationOpenRows? = nil, bottomInset: CGFloat = 0,
         loadEarlier: (@MainActor () async -> Void)? = nil, look: ConversationListLook? = nil, render: @escaping Render) {
        self.model = model
        self.render = render
        self.look = look
        self.bottomInset = bottomInset
        self.loadEarlier = loadEarlier
        if let open { _open = State(initialValue: open) }
    }

    public var body: some View {
        let loadEarlier = model.earlier == nil ? nil : self.loadEarlier
        return ConversationListHost(model: model, requests: model.view.requests, render: render, look: look, open: open,
                                    openIDs: open.ids, outputs: open.outputs, reduceMotion: reduceMotion, bottomInset: bottomInset,
                                    loadEarlier: loadEarlier)
    }
}

/// What makes every row look different, and not only the changed ones.
struct ConversationListLook: Equatable {
    let theme: GhosttyThemeColors
    let agentName: String
}

/// What is open in the rows. It outlives their views, which exist only near the screen.
@MainActor @Observable final class ConversationOpenRows {
    typealias Detail = @MainActor (_ recordID: String, _ offset: Int) async -> Data?

    private(set) var ids: Set<String> = []
    /// The open steps.
    private(set) var outputs: [String: ConversationStepOutput] = [:]
    @ObservationIgnored fileprivate var rows: [String: ConversationRow] = [:]
    @ObservationIgnored private var lastToggled: String?
    @ObservationIgnored private var loading: [String: Task<Void, Never>] = [:]
    private static let mostBytes = 4_000_000

    /// The part that holds what was clicked stays where it is.
    func toggle(_ id: String, in partID: String) {
        lastToggled = partID
        if ids.remove(id) == nil { ids.insert(id) }
    }

    func toggleStep(_ record: ConversationRecord, in partID: String, load: @escaping Detail) {
        guard case .step(let step) = record.body else { return }
        lastToggled = partID
        if outputs.removeValue(forKey: record.id) != nil {
            loading.removeValue(forKey: record.id)?.cancel()
            return
        }
        outputs[record.id] = .loading
        loading[record.id] = Task {
            var whole = Data()
            while whole.count < Self.mostBytes {
                guard let part = await load(record.id, whole.count) else {
                    if whole.isEmpty { return finish(record.id, step.outputBytes == 0 ? .text([]) : .missing) }
                    break
                }
                if part.isEmpty || Task.isCancelled { break }
                whole.append(part)
            }
            finish(record.id, .init(whole, of: step))
        }
    }

    private func finish(_ id: String, _ output: ConversationStepOutput) {
        guard !Task.isCancelled, outputs[id] != nil else { return }
        outputs[id] = output
        loading[id] = nil
    }

    func wholeText(of rowID: String) -> String? {
        guard case .message(let record)? = rows[rowID]?.content, case .message(let message) = record.body else { return nil }
        return message.text
    }

    fileprivate func takeLastToggled() -> String? {
        defer { lastToggled = nil }
        return lastToggled
    }
}

private struct ConversationListHost {
    let model: ConversationModel
    let requests: [ConversationRequest]
    let render: ConversationList.Render
    let look: ConversationListLook?
    let open: ConversationOpenRows
    let openIDs: Set<String>
    let outputs: [String: ConversationStepOutput]
    let reduceMotion: Bool
    let bottomInset: CGFloat
    let loadEarlier: (@MainActor () async -> Void)?

    fileprivate struct Look: Equatable {
        let own: ConversationListLook?
        let scheme: ColorScheme
        let contrast: ColorSchemeContrast
        let textSize: DynamicTypeSize
        let weight: LegibilityWeight?
    }

    private struct Split {
        let row: ConversationRow
        let setting: ConversationRowSetting
        let isOpen: Bool
        let outputs: [String: ConversationStepOutput]
        let parts: [ConversationPart]
    }

    @MainActor final class Coordinator {
        fileprivate var look: Look?
        private var split: [String: Split] = [:]
        private var hold = ConversationFoldHold()
        private var host: ConversationListHost?

        fileprivate func show(_ host: ConversationListHost, in engine: ConversationListEngine) {
            self.host = host
            let requests = hold.requests(host.requests, isOnScreen: engine.isOnScreen)
            var next: [String: Split] = [:]
            var parts: [ConversationPart] = []
            for var request in requests {
                if let activity = ConversationActivity.row(for: request) { request.rows.append(activity) }
                for (row, setting) in zip(request.rows, ConversationRowSetting.all(in: request)) {
                    let split = split(row, setting, host)
                    next[row.id] = split
                    parts += split.parts
                }
            }
            split = next
            host.open.rows = next.mapValues(\.row)
            engine.show(parts, holding: host.open.takeLastToggled())
        }

        /// What was kept open under the reader's eyes folds once it is off screen.
        func placeChanged(in engine: ConversationListEngine) {
            if hold.isHolding, let host { show(host, in: engine) }
        }

        private func split(_ row: ConversationRow, _ setting: ConversationRowSetting, _ host: ConversationListHost) -> Split {
            let isOpen = host.openIDs.contains(row.id)
            var outputs: [String: ConversationStepOutput] = [:]
            if isOpen, !host.outputs.isEmpty, case .steps(let group) = row.content {
                for step in group.steps { outputs[step.id] = host.outputs[step.id] }
            }
            if let known = split[row.id], known.isOpen == isOpen, known.setting == setting, known.outputs == outputs, known.row == row { return known }
            return .init(row: row, setting: setting, isOpen: isOpen, outputs: outputs,
                         parts: ConversationPart.parts(of: row, setting: setting, isOpen: isOpen, outputs: outputs))
        }
    }

    @MainActor func makeCoordinator() -> Coordinator { Coordinator() }

    @MainActor private func make(_ coordinator: Coordinator) -> ConversationListView {
        let view = ConversationListView(motion: .init(duration: ConversationMotion.move, longJump: ConversationMotion.longJump))
        if case .reading(let rowID, let offset) = model.follow { view.engine.restore(rowID: rowID, offset: offset) }
        view.engine.placeChanged = { [weak model, weak coordinator, weak engine = view.engine] in
            guard let model, let engine else { return }
            coordinator?.placeChanged(in: engine)
            let follow = engine.isFollowing ? .latest : engine.readingLine.map { ConversationModel.Follow.reading(rowID: $0.rowID, offset: $0.offset) }
            if let follow, model.follow != follow { model.follow = follow }
        }
        return view
    }

    @MainActor private func update(_ view: ConversationListView, _ coordinator: Coordinator, _ environment: EnvironmentValues) {
        view.engine.reduceMotion = reduceMotion
        view.engine.loadEarlier = loadEarlier.map { load in { Task { await load() } } }
        view.engine.setBottomInset(bottomInset)
        view.engine.spokenText = { [agentName = look?.agentName ?? ""] in ConversationSpokenText.text($0, agentName: agentName) }
        view.engine.render = { [render, open] part in AnyView(render(part, open).environment(\.self, environment)) }
        coordinator.show(self, in: view.engine)
        let look = Look(own: look, scheme: environment.colorScheme, contrast: environment.colorSchemeContrast,
                        textSize: environment.dynamicTypeSize, weight: environment.legibilityWeight)
        if let known = coordinator.look, known != look { view.engine.redrawAll() }
        coordinator.look = look
    }
}

#if os(macOS)
extension ConversationListHost: NSViewRepresentable {
    func makeNSView(context: Context) -> ConversationListView { make(context.coordinator) }
    func updateNSView(_ view: ConversationListView, context: Context) { update(view, context.coordinator, context.environment) }
}
#else
extension ConversationListHost: UIViewRepresentable {
    func makeUIView(context: Context) -> ConversationListView { make(context.coordinator) }
    func updateUIView(_ view: ConversationListView, context: Context) { update(view, context.coordinator, context.environment) }
}
#endif
