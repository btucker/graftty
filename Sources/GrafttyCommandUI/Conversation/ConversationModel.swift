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
    public var panel: ConversationPanelItem?
    public var choice: ConversationPick?
    public var follow = Follow.latest
    /// The user chose to write a message while a question waits.
    public var isQuestionFolded = false

    @ObservationIgnored private let client: ConversationClient
    @ObservationIgnored private var cursor: ConversationCursor?
    @ObservationIgnored private var following: Task<Void, Never>?
    @ObservationIgnored private var opens = 0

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

    /// Attaches, or attaches again from the last update this device holds.
    public func open() async {
        following?.cancel()
        opens += 1
        let latest = opens
        if connection != .live { connection = .connecting }
        let feed = await client.open(cursor)
        guard latest == opens else { return }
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
                guard self.fold(update) else { return await self.reload() }
            }
            if !Task.isCancelled { self?.connection = .lost }
        }
    }

    public func perform(_ command: ConversationCommand) async -> ConversationOutcome {
        await client.perform(command)
    }

    private func fold(_ update: ConversationUpdate) -> Bool {
        guard let cursor, update.sequence > cursor.sequence else { return true }
        guard view.apply(update.change) else { return false }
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
