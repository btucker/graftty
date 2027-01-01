import GrafttyProtocol
import SwiftUI

/// The rows of a conversation. It opens where the model says the reader was.
public struct ConversationList: View {
    private let model: ConversationModel
    private let row: (ConversationRow) -> AnyView
    private let bottomInset: CGFloat
    private let loadEarlier: (@MainActor () async -> Void)?
    @State private var open = ConversationOpenRows()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// `bottomInset` is the height of what lies over the end of the list.
    public init(model: ConversationModel, bottomInset: CGFloat = 0, loadEarlier: (@MainActor () async -> Void)? = nil,
                row: @escaping (ConversationRow) -> AnyView) {
        self.init(model: model, open: .init(), bottomInset: bottomInset, loadEarlier: loadEarlier, row: row)
    }

    init(model: ConversationModel, open: ConversationOpenRows, bottomInset: CGFloat = 0,
         loadEarlier: (@MainActor () async -> Void)? = nil, row: @escaping (ConversationRow) -> AnyView) {
        self.model = model
        self.row = row
        self.bottomInset = bottomInset
        self.loadEarlier = loadEarlier
        _open = State(initialValue: open)
    }

    public var body: some View {
        let loadEarlier = model.earlier == nil ? nil : self.loadEarlier
        return ConversationListHost(model: model, rows: model.view.requests.flatMap(\.rows), row: row, open: open,
                             openIDs: open.ids, reduceMotion: reduceMotion, bottomInset: bottomInset,
                             loadEarlier: loadEarlier)
    }
}

/// The steps lines that are open. It outlives their views, which exist only near the screen.
@MainActor @Observable final class ConversationOpenRows {
    private(set) var ids: Set<String> = []
    @ObservationIgnored fileprivate var lastToggled: String?

    func toggle(_ rowID: String) {
        lastToggled = rowID
        if ids.remove(rowID) == nil { ids.insert(rowID) }
    }

    fileprivate func takeLastToggled() -> String? {
        defer { lastToggled = nil }
        return lastToggled
    }
}

extension EnvironmentValues {
    @Entry var conversationPart: ConversationPartPlace?
    @Entry var conversationOpenRows: ConversationOpenRows?
}

private struct ConversationListHost {
    let model: ConversationModel
    let rows: [ConversationRow]
    let row: (ConversationRow) -> AnyView
    let open: ConversationOpenRows
    let openIDs: Set<String>
    let reduceMotion: Bool
    let bottomInset: CGFloat
    let loadEarlier: (@MainActor () async -> Void)?

    /// What makes every row look different, and not only the changed ones.
    fileprivate struct Look: Equatable {
        let scheme: ColorScheme
        let contrast: ColorSchemeContrast
        let textSize: DynamicTypeSize
        let weight: LegibilityWeight?
    }

    @MainActor final class Coordinator {
        fileprivate var look: Look?
        fileprivate var split: [String: (row: ConversationRow, isOpen: Bool, parts: [ConversationPart])] = [:]
    }

    @MainActor func makeCoordinator() -> Coordinator { Coordinator() }

    @MainActor private func make() -> ConversationListView {
        let view = ConversationListView(motion: .init(duration: ConversationMotion.move, longJump: ConversationMotion.longJump))
        if case .reading(let rowID, let offset) = model.follow { view.engine.restore(rowID: rowID, offset: offset) }
        view.engine.placeChanged = { [weak model, weak engine = view.engine] in
            guard let model, let engine else { return }
            let follow = engine.isFollowing ? .latest : engine.readingLine.map { ConversationModel.Follow.reading(rowID: $0.rowID, offset: $0.offset) }
            if let follow, model.follow != follow { model.follow = follow }
        }
        return view
    }

    @MainActor private func update(_ view: ConversationListView, _ coordinator: Coordinator, _ environment: EnvironmentValues) {
        view.engine.reduceMotion = reduceMotion
        view.engine.loadEarlier = loadEarlier.map { load in { Task { await load() } } }
        view.engine.setBottomInset(bottomInset)
        view.engine.render = { [row, open] part in
            AnyView(row(part.row)
                .environment(\.self, environment)
                .environment(\.conversationPart, part.place)
                .environment(\.conversationOpenRows, open))
        }
        var split: [String: (row: ConversationRow, isOpen: Bool, parts: [ConversationPart])] = [:]
        let parts = rows.flatMap { row in
            let isOpen = openIDs.contains(row.id)
            let known = coordinator.split[row.id].flatMap { $0.row == row && $0.isOpen == isOpen ? $0.parts : nil }
            let parts = known ?? ConversationPart.parts(of: row, isOpen: isOpen)
            split[row.id] = (row, isOpen, parts)
            return parts
        }
        coordinator.split = split
        view.engine.show(parts, holding: open.takeLastToggled())
        let look = Look(scheme: environment.colorScheme, contrast: environment.colorSchemeContrast,
                        textSize: environment.dynamicTypeSize, weight: environment.legibilityWeight)
        if let known = coordinator.look, known != look { view.engine.redrawAll() }
        coordinator.look = look
    }
}

#if os(macOS)
extension ConversationListHost: NSViewRepresentable {
    func makeNSView(context: Context) -> ConversationListView { make() }
    func updateNSView(_ view: ConversationListView, context: Context) { update(view, context.coordinator, context.environment) }
}
#else
extension ConversationListHost: UIViewRepresentable {
    func makeUIView(context: Context) -> ConversationListView { make() }
    func updateUIView(_ view: ConversationListView, context: Context) { update(view, context.coordinator, context.environment) }
}
#endif
