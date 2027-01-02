import Foundation
import GrafttyProtocol
import Observation

/// What the user has written and not sent.
public struct ConversationDraft: Sendable, Equatable {
    public var text: String
    public var files: [AgentChatDocument]
    public var images: [Data]
    public var isEmpty: Bool { text.isEmpty && files.isEmpty && images.isEmpty }

    public init(text: String = "", files: [AgentChatDocument] = [], images: [Data] = []) {
        self.text = text
        self.files = files
        self.images = images
    }
}

/// What the user has picked and not sent, by question ID.
public struct ConversationPick: Sendable, Equatable {
    public let askID: String
    public var answers: [String: [String]]

    public init(askID: String, answers: [String: [String]]) {
        self.askID = askID
        self.answers = answers
    }
}

public enum ConversationPanelItem: Hashable, Sendable {
    case ask(String), plan(String), diff(String), file(String), image(String), preview(String), results
}

/// One device's view of one agent's conversation. The owner keeps it while
/// another agent shows, so the draft and the place are still here later.
@MainActor @Observable
public final class ConversationModel {
    public enum Connection: Sendable, Equatable {
        case connecting
        case live
        /// Updates stopped. What was loaded stays readable, and `open` continues from it.
        case lost
        /// The host serves only today's Chat.
        case olderHost
        case unavailable(String)
    }

    public enum Follow: Sendable, Equatable {
        case latest
        case reading(rowID: String, offset: CGFloat)
    }

    public private(set) var view = ConversationView()
    public private(set) var connection = Connection.connecting
    /// The first row the user has not read is after this one.
    public private(set) var readRowID: String?
    /// Loads the requests before the first one. Nil at the start of the conversation.
    public private(set) var earlier: String?
    public var draft = ConversationDraft()
    public var panel: ConversationPanelItem? {
        didSet {
            offeredPanel = nil
            if panel != nil { panelOpenings += 1 }
        }
    }
    /// Also counts when what already shows is opened again.
    public private(set) var panelOpenings = 0
    /// What shows because the agent offered it, and not because the user opened it.
    public private(set) var offeredPanel: ConversationPanelItem?
    public var choice: ConversationPick?
    public var follow = Follow.latest
    /// The user chose to write a message while a question waits.
    public var isQuestionFolded = false

    @ObservationIgnored private var offers: Set<ConversationPanelItem> = []
    @ObservationIgnored private let client: ConversationClient
    @ObservationIgnored private var cursor: ConversationCursor?
    @ObservationIgnored private var following: Task<Void, Never>?
    @ObservationIgnored private var opens = 0
    @ObservationIgnored private var loading = Loading.idle

    /// From when an earlier page is asked for until it is in the view, updates are held back:
    /// the host already sends changes to rows that are still on their way.
    private enum Loading {
        case idle
        case opening(waiting: [CheckedContinuation<Void, Never>])
        case asked(held: [ConversationUpdate], waiting: [CheckedContinuation<Void, Never>])
        /// The page is here, and an update that came before it is not.
        case received(ConversationPage, held: [ConversationUpdate], waiting: [CheckedContinuation<Void, Never>])
    }

    public init(client: ConversationClient) {
        self.client = client
    }

    deinit { following?.cancel() }

    /// The newest question, plan or approval that waits for the user.
    public var openAsk: ConversationRecord? {
        for request in view.requests.reversed() where request.state == .needsYou {
            for row in request.rows.reversed() {
                if case .ask(let record) = row.content, case .ask(let ask) = record.body, ask.state == .open { return record }
            }
        }
        return nil
    }

    /// Shows something of the agent's once, unless the user has something else open.
    public func offer(_ item: ConversationPanelItem) {
        guard offers.insert(item).inserted, panel == nil || panel == offeredPanel else { return }
        panel = item
        offeredPanel = item
    }

    /// Puts away what shows, so that it can be offered again where there is room.
    public func withdraw(_ item: ConversationPanelItem) {
        guard panel == item else { return }
        panel = nil
        offers.remove(item)
    }

    /// Attaches, or attaches again from the last update this device holds.
    public func open() async {
        following?.cancel()
        discardEarlier()
        if case .idle = loading { loading = .opening(waiting: []) }
        opens += 1
        let latest = opens
        if connection != .live { connection = .connecting }
        let feed = await client.open(cursor)
        guard latest == opens, case .opening(let waiting) = loading else { return }
        loading = .idle
        defer { waiting.forEach { $0.resume() } }
        switch feed {
        case .attached(let page, let updates):
            view = page.view
            cursor = page.cursor
            earlier = page.earlier
            readRowID = page.readRowID
            follow(updates)
        case .resumed(let updates): follow(updates)
        case .olderHost: connection = .olderHost
        case .unavailable(let reason): connection = .unavailable(reason)
        }
    }

    private func follow(_ updates: AsyncStream<ConversationUpdate>) {
        connection = .live
        following = Task { [weak self] in
            for await update in updates {
                guard !Task.isCancelled, let self else { return }
                guard self.receive(update) else { return await self.reload() }
            }
            guard !Task.isCancelled, let self else { return }
            self.discardEarlier()
            self.connection = .lost
        }
    }

    public func perform(_ command: ConversationCommand) async -> ConversationOutcome {
        await client.perform(command)
    }

    /// Whether the user has read this row, on any device.
    public func isRead(_ rowID: String) -> Bool {
        guard let row = view.place(ofRow: view.readingRowID(for: rowID) ?? rowID),
              let read = readRowID.flatMap(view.place(ofRow:)) else { return false }
        return row <= read
    }

    public func detail(_ recordID: String, offset: Int) async -> Data? {
        await client.detail(recordID, offset)
    }

    /// Puts the page before the first request into the view. Calls that overlap load one page.
    public func loadEarlier() async {
        switch loading {
        case .idle:
            guard connection == .live, let earlier else { return }
            let latest = opens
            loading = .asked(held: [], waiting: [])
            let page = await client.earlier(earlier)
            guard latest == opens, case .asked(let held, let waiting) = loading else { return }
            if let page {
                loading = .received(page, held: held, waiting: waiting)
                guard addEarlier() else { return await reloadWhileFollowing() }
                await loadingEnded()
            } else {
                loading = .idle
                let fits = held.allSatisfy(fold)
                waiting.forEach { $0.resume() }
                if !fits { await reloadWhileFollowing() }
            }
        case .opening:
            await loadingEnded()
            await loadEarlier()
        case .asked, .received: await loadingEnded()
        }
    }

    /// `reload` leaves the following task alone, because that task calls it.
    private func reloadWhileFollowing() async {
        following?.cancel()
        await reload()
    }

    private func loadingEnded() async {
        await withCheckedContinuation { continuation in
            switch loading {
            case .idle: continuation.resume()
            case .opening(let waiting): loading = .opening(waiting: waiting + [continuation])
            case .asked(let held, let waiting): loading = .asked(held: held, waiting: waiting + [continuation])
            case .received(let page, let held, let waiting): loading = .received(page, held: held, waiting: waiting + [continuation])
            }
        }
    }

    /// Adds the received page once every update from before it is here. False when the view no longer fits.
    private func addEarlier() -> Bool {
        guard case .received(let page, let held, let waiting) = loading,
              max(held.last?.sequence ?? 0, cursor?.sequence ?? 0) >= page.cursor.sequence else { return true }
        loading = .idle
        defer { waiting.forEach { $0.resume() } }
        guard held.prefix(while: { $0.sequence <= page.cursor.sequence }).allSatisfy(fold) else { return false }
        var requests = page.view.requests
        if let older = requests.last, older.id == view.requests.first?.id {
            view.requests[0].rows = older.rows + view.requests[0].rows
            requests.removeLast()
        }
        view.requests = requests + view.requests
        cursor = page.cursor
        earlier = page.earlier
        return held.allSatisfy(fold)
    }

    /// The host's next answer replaces or continues the view from `cursor`, so nothing held back is lost.
    private func discardEarlier() {
        switch loading {
        case .idle, .opening: return
        case .asked(_, let waiting), .received(_, _, let waiting):
            loading = .idle
            waiting.forEach { $0.resume() }
        }
    }

    private func receive(_ update: ConversationUpdate) -> Bool {
        switch loading {
        case .idle, .opening: return fold(update)
        case .asked(let held, let waiting):
            loading = .asked(held: held + [update], waiting: waiting)
            return true
        case .received(let page, let held, let waiting):
            loading = .received(page, held: held + [update], waiting: waiting)
            return addEarlier()
        }
    }

    private func moveRead(to rowID: String) {
        guard let place = view.place(ofRow: rowID) else {
            if readRowID.flatMap(view.place(ofRow:)) == nil { readRowID = rowID }
            return
        }
        if let current = readRowID.flatMap(view.place(ofRow:)), place <= current { return }
        readRowID = rowID
    }

    private func fold(_ update: ConversationUpdate) -> Bool {
        guard let cursor, update.sequence > cursor.sequence else { return true }
        guard view.apply(update.change) else { return false }
        if let rowID = update.change.readRowID { moveRead(to: rowID) }
        self.cursor = .init(binding: cursor.binding, sequence: update.sequence, token: cursor.token)
        return true
    }

    /// The view and the host no longer agree, so take the host's.
    private func reload() async {
        cursor = nil
        following = nil
        await open()
    }
}
