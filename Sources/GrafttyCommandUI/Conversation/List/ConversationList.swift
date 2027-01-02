import GrafttyProtocol
import SwiftUI

/// The rows of a conversation. It opens where the model says the reader was.
public struct ConversationList: View {
    typealias IsUsed = @MainActor (ConversationListView) -> Bool
    typealias Render = (ConversationPart, ConversationOpenRows) -> AnyView

    private let model: ConversationModel
    private let render: Render
    private let look: ConversationListLook?
    private let isUsed: IsUsed
    @State private var ownPlace = ConversationPlace()
    private let place: ConversationPlace?
    @State private var open = ConversationOpenRows()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.conversationBottomInset) private var bottomInset
    @Environment(ConversationReadBack.self) private var readBack: ConversationReadBack?

    public init(model: ConversationModel, row: @escaping (ConversationRow) -> AnyView) {
        self.init(model: model, look: nil) { part, _ in row(part.row) }
    }

    /// The conversation's own rows. Give `place` to the row of key moments too.
    public init(model: ConversationModel, theme: GhosttyThemeColors, agentName: String, place: ConversationPlace,
                openTerminal: @escaping @MainActor () -> Void) {
        let palette = ConversationPalette(theme: theme)
        self.init(model: model, look: .init(theme: theme, agentName: agentName), place: place) { part, open in
            AnyView(ConversationRowView(part: part, context: .init(model: model, open: open, agentName: agentName, theme: theme,
                                                                   palette: palette, openTerminal: openTerminal, place: place)))
        }
    }

    init(model: ConversationModel, open: ConversationOpenRows? = nil, look: ConversationListLook? = nil,
         place: ConversationPlace? = nil, isUsed: @escaping IsUsed = { ConversationDeviceUse.isUsed($0) }, render: @escaping Render) {
        self.model = model
        self.render = render
        self.look = look
        self.place = place
        self.isUsed = isUsed
        if let open { _open = State(initialValue: open) }
    }

    public var body: some View {
        ConversationListHost(model: model, requests: model.view.requests, render: render, look: look, open: open,
                             openIDs: open.ids, outputs: open.outputs, reduceMotion: reduceMotion, bottomInset: bottomInset, readBack: readBack,
                             isLive: model.connection == .live, hasEarlier: model.earlier != nil, place: place ?? ownPlace, isUsed: isUsed)
            .id(ObjectIdentifier(model))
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
    @ObservationIgnored private var lastLoaded: String?
    @ObservationIgnored private var loading: [String: Task<Void, Never>] = [:]
    /// Steps opened while they ran. Until they end, their records hold what they print.
    @ObservationIgnored private var running: [String: (partID: String, load: Detail)] = [:]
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
            running[record.id] = nil
            loading.removeValue(forKey: record.id)?.cancel()
            return
        }
        outputs[record.id] = .loading
        if step.state == .running { running[record.id] = (partID, load) } else { loadOutput(of: step, record.id, in: partID, load) }
    }

    fileprivate func loadWhatEnded(in group: ConversationStepGroup) {
        guard !running.isEmpty else { return }
        for record in group.steps {
            guard case .step(let step) = record.body, step.state != .running, let (partID, load) = running.removeValue(forKey: record.id) else { continue }
            loadOutput(of: step, record.id, in: partID, load)
        }
    }

    private func loadOutput(of step: ConversationStep, _ id: String, in partID: String, _ load: @escaping Detail) {
        loading[id] = Task {
            var whole = Data()
            while whole.count < Self.mostBytes {
                guard let part = await load(id, whole.count) else {
                    if whole.isEmpty { return finish(id, step.outputBytes == 0 ? .text([]) : .missing, in: partID) }
                    break
                }
                if part.isEmpty || Task.isCancelled { break }
                whole.append(part)
            }
            let output = await Task.detached { [whole] in ConversationStepOutput(whole, of: step) }.value
            finish(id, output, in: partID)
        }
    }

    private func finish(_ id: String, _ output: ConversationStepOutput, in partID: String) {
        guard !Task.isCancelled, outputs[id] != nil else { return }
        lastLoaded = partID
        outputs[id] = output
        loading[id] = nil
    }

    func hold(_ row: ConversationRow) { rows[row.id] = row }

    func wholeText(of rowID: String) -> String? {
        guard case .message(let record)? = rows[rowID]?.content, case .message(let message) = record.body else { return nil }
        return message.text
    }

    /// What stays where it is: the part someone just clicked in, also when its output comes later and they have not moved on.
    fileprivate func takeHeld(touchedID: String?) -> String? {
        defer { (lastToggled, lastLoaded) = (nil, nil) }
        return lastToggled ?? (lastLoaded == touchedID ? lastLoaded : nil)
    }
}

private struct ConversationListHost {
    let model: ConversationModel
    private(set) var requests: [ConversationRequest]
    let render: ConversationList.Render
    let look: ConversationListLook?
    let open: ConversationOpenRows
    let openIDs: Set<String>
    let outputs: [String: ConversationStepOutput]
    let reduceMotion: Bool
    let bottomInset: CGFloat
    let readBack: ConversationReadBack?
    let isLive: Bool
    let hasEarlier: Bool
    let place: ConversationPlace
    let isUsed: ConversationList.IsUsed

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
        private var hasOpened = false
        /// The connection was lost before the list knew what is new, so the reader began at the end.
        private var staysAtEnd = false
        private var newRowID: String?
        private var reading = ConversationReading()
        /// What the host knows from this view, also before it says so.
        private var readHere: Set<String> = []
        private var isTelling = false
        private var lastUsed: Date?
        private var looking: Task<Void, Never>?
        private var searching: Task<Void, Never>?
        /// What the user read last and the next part to load, when that part did not come or there was none.
        private var gaveUpAt: (readRowID: String?, earlier: String?)?
        private static let secondsBetweenLooks = 2.0
        private static let secondsUntilAway = 300.0

        deinit { looking?.cancel(); searching?.cancel() }

        fileprivate func show(_ host: ConversationListHost, in view: ConversationListView) {
            let engine = view.engine!
            self.host = host
            if !host.requests.isEmpty {
                if !knowsWhatWasRead(host.model) {
                    findWhatWasRead(host, view)
                } else if !hasOpened {
                    hasOpened = true
                    newRowID = firstNew(host)
                    if host.model.follow == .latest, !staysAtEnd, !engine.isJumping, let newRowID {
                        host.place.wentElsewhere()
                        engine.restore(rowID: newRowID, offset: 0)
                    }
                }
            }
            let requests = hold.requests(host.requests, isOnScreen: engine.isOnScreen)
            var next: [String: Split] = [:]
            var parts: [ConversationPart] = []
            for var request in requests {
                if let activity = ConversationActivity.row(for: request) { request.rows.append(activity) }
                for (row, setting) in zip(request.rows, ConversationRowSetting.all(in: request)) {
                    var setting = setting
                    setting.startsNew = row.id == newRowID
                    let split = split(row, setting, host)
                    next[row.id] = split
                    parts += split.parts
                }
                if let end = ConversationRequestEnd(of: request) { parts.append(.end(end, of: request.id)) }
            }
            split = next
            host.open.rows = next.mapValues(\.row)
            engine.show(parts, holding: host.open.takeHeld(touchedID: engine.touchedID))
        }

        // MARK: What the user has read

        private func knowsWhatWasRead(_ model: ConversationModel) -> Bool {
            model.hasLoadedWhatWasRead || gaveUpAt.map { $0 == (model.readRowID, model.earlier) } ?? false
        }

        /// The last row the user read can be in a part that is not loaded, also after a reconnection brought a new page.
        private func findWhatWasRead(_ host: ConversationListHost, _ view: ConversationListView) {
            guard host.isLive else {
                staysAtEnd = true
                searching?.cancel()
                return searching = nil
            }
            guard searching == nil else { return }
            searching = Task { [weak self, weak view, model = host.model] in
                while !Task.isCancelled, !model.hasLoadedWhatWasRead, await model.addsEarlier() {}
                guard !Task.isCancelled, let self, let view, let host = self.host?.withRequests(of: model) else { return }
                self.searching = nil
                if !model.hasLoadedWhatWasRead {
                    // Without a connection nothing comes, whether or not it is there.
                    guard model.connection == .live else { return }
                    self.gaveUpAt = (model.readRowID, model.earlier)
                }
                if self.hasOpened { self.newRowID = self.firstNew(host) }
                self.show(host, in: view)
            }
        }

        func isShownChanged(_ isShown: Bool, _ view: ConversationListView) {
            looking?.cancel()
            guard isShown else { return look(at: view) }
            looking = Task { [weak self, weak view] in
                while !Task.isCancelled, let view, let self {
                    self.look(at: view)
                    try? await Task.sleep(for: .seconds(Self.secondsBetweenLooks))
                }
            }
        }

        private func look(at view: ConversationListView) {
            guard let host, hasOpened, knowsWhatWasRead(host.model) else { return }
            let isUsed = host.isUsed(view)
            if isUsed {
                if let lastUsed, Date.now.timeIntervalSince(lastUsed) > Self.secondsUntilAway { cameBack(view) }
                lastUsed = .now
            }
            saw(view)
            let rows = reading.newlyRead(in: host.model.view.requests, neverRead: host.model.readRowID == nil || !host.model.hasLoadedWhatWasRead, isRead: isRead(in: host.model))
            guard !isTelling, let position = rows.last else { return }
            isTelling = true
            Task { [weak self, model = host.model] in
                let outcome = await model.perform(.read(rowID: position))
                guard let self else { return }
                self.isTelling = false
                if outcome == .accepted { self.readHere.formUnion(rows) }
            }
        }

        private func isRead(in model: ConversationModel) -> (String) -> Bool {
            let read = readHere.union(model.rowIDsUpToRead)
            return { read.contains($0) || !read.isEmpty && model.isRead($0) }
        }

        private func firstNew(_ host: ConversationListHost) -> String? {
            host.model.readRowID == nil || !host.model.hasLoadedWhatWasRead ? nil : ConversationOpening.firstNew(in: host.model.view.requests, isRead: isRead(in: host.model))
        }

        func saw(_ view: ConversationListView) {
            if let host { reading.saw(view.engine.seenRowIDs, isUsed: host.isUsed(view)) }
        }

        /// The conversation stayed open while nobody was here. The page does not move.
        private func cameBack(_ view: ConversationListView) {
            guard let host else { return }
            newRowID = firstNew(host)
            show(host, in: view)
        }

        func followedText() { if let host { host.place.followedText(in: host.model.view.moments) } }
        func jumpStopped() { if let host { host.place.jumpStopped(in: host.model.view.moments) } }
        func restored() { if let host { host.place.restored(in: host.model.view.moments) } }

        /// What was kept open under the reader's eyes folds once it is off screen.
        func placeChanged(in view: ConversationListView) {
            guard let host else { return }
            if hold.isHolding { show(host, in: view) }
            host.place.placeChanged(in: host.model.view.moments)
        }

        private func split(_ row: ConversationRow, _ setting: ConversationRowSetting, _ host: ConversationListHost) -> Split {
            let isOpen = host.openIDs.contains(row.id)
            var outputs: [String: ConversationStepOutput] = [:]
            if isOpen, !host.outputs.isEmpty, case .steps(let group) = row.content {
                host.open.loadWhatEnded(in: group)
                for step in group.steps { outputs[step.id] = host.outputs[step.id] }
            }
            if let known = split[row.id], known.isOpen == isOpen, known.setting == setting, known.outputs == outputs, known.row == row { return known }
            return .init(row: row, setting: setting, isOpen: isOpen, outputs: outputs,
                         parts: ConversationPart.parts(of: row, setting: setting, isOpen: isOpen, outputs: outputs))
        }
    }

    @MainActor private func withRequests(of model: ConversationModel) -> Self {
        var host = self
        host.requests = model.view.requests
        return host
    }

    @MainActor func makeCoordinator() -> Coordinator { Coordinator() }

    @MainActor private func make(_ coordinator: Coordinator) -> ConversationListView {
        let view = ConversationListView(motion: .init(duration: ConversationMotion.move, longJump: ConversationMotion.longJump))
        if case .reading(let rowID, let offset) = model.follow { view.engine.restore(rowID: rowID, offset: offset) }
        view.isShownChanged = { [weak coordinator, weak view] isShown in if let view { coordinator?.isShownChanged(isShown, view) } }
        view.engine.rowsShown = { [weak coordinator, weak view] in if let view { coordinator?.saw(view) } }
        view.engine.jumpStopped = { [weak coordinator] in coordinator?.jumpStopped() }
        view.engine.followedText = { [weak coordinator] in coordinator?.followedText() }
        view.engine.restored = { [weak coordinator] in coordinator?.restored() }
        view.engine.placeChanged = { [weak model, weak coordinator, weak view] in
            guard let model, let view else { return }
            let engine = view.engine!
            coordinator?.placeChanged(in: view)
            let follow = engine.isFollowing ? .latest : engine.readingLine.map { ConversationModel.Follow.reading(rowID: $0.rowID, offset: $0.offset) }
            if let follow, model.follow != follow { model.follow = follow }
        }
        return view
    }

    @MainActor private func update(_ view: ConversationListView, _ coordinator: Coordinator, _ environment: EnvironmentValues) {
        view.engine.reduceMotion = reduceMotion
        place.list = view.engine
        view.stepMoment = { [model, place] in if MomentsRow.isShown(model.view.moments) { place.step($0, in: model.view.moments) } }
        view.engine.loadEarlier = !hasEarlier ? nil : { [model, weak engine = view.engine] in
            Task { if await !model.addsEarlier() { engine?.earlierRowsFailed() } }
        }
        view.engine.readBack = readBack
        view.engine.setBottomInset(bottomInset)
        view.engine.spokenText = { [agentName = look?.agentName ?? ""] in ConversationSpokenText.text($0, agentName: agentName) }
        view.engine.render = { [render, open] part in AnyView(render(part, open).environment(\.self, environment)) }
        coordinator.show(self, in: view)
        let look = Look(own: look, scheme: environment.colorScheme, contrast: environment.colorSchemeContrast,
                        textSize: environment.dynamicTypeSize, weight: environment.legibilityWeight)
        if let known = coordinator.look, known != look { view.engine.redrawAll() }
        coordinator.look = look
    }
}

private extension ConversationModel {
    var hasLoadedWhatWasRead: Bool { readRowID.map { view.place(ofRow: $0) != nil } ?? true }

    /// `isRead` searches the whole conversation for each row, which takes seconds once a few thousand are loaded.
    var rowIDsUpToRead: Set<String> {
        guard let last = readRowID.flatMap(view.place(ofRow:)) else { return [] }
        return Set(view.requests[..<last.request].flatMap(\.rows).map(\.id) + view.requests[last.request].rows[...last.row].map(\.id))
    }

    /// False when nothing came.
    func addsEarlier() async -> Bool {
        guard let before = earlier else { return false }
        await loadEarlier()
        return earlier != before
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
