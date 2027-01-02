#if os(macOS)
import Foundation
import GrafttyProtocol

/// A Claude that runs in Chat, through its helper.
public actor ClaudeDirectConnection: ConversationConnection {
    static let wasReplaced = "Graftty was replaced while it ran. Reopen it to continue. Claude keeps working."

    private enum Phase {
        case connecting
        case connected(HelperLink)
        /// The helper doesn't accept this Graftty, and never will.
        case refused
        case stopped
    }

    private struct Place {
        let log: String
        var number: Int?
    }

    private static let waits: [Duration] = [.zero, .milliseconds(100), .milliseconds(500)] + Array(repeating: .seconds(2), count: 10)

    /// For the answer to a command. A Claude that hangs never gives one.
    private let patience: Duration
    private let open: HelperLink.Open
    private let transcript: @Sendable () -> URL?
    private var phase = Phase.connecting
    private var events: AsyncStream<ConversationEvent>.Continuation?
    private var place: Place?
    /// The helper's history, until all of it is there.
    private var history: [ConversationEvent]? = []
    /// Claude can have a message under another ID.
    private var names: [String: String] = [:]
    private var commands: [UUID: CheckedContinuation<ConversationOutcome, Never>] = [:]
    /// A long detail is asked for in parts.
    private var lastDetail: (id: String, content: Data)?

    public init(sessionID: String, stateDirectory: URL = AppState.defaultDirectory, transcript: @escaping @Sendable () -> URL?) {
        self.init(open: { try await HelperLink.open(sessionID: sessionID, stateDirectory: stateDirectory) }, transcript: transcript)
    }

    init(patience: Duration = .seconds(30), open: @escaping HelperLink.Open, transcript: @escaping @Sendable () -> URL?) {
        self.patience = patience
        self.open = open
        self.transcript = transcript
    }

    public func start() async throws -> AsyncStream<ConversationEvent> {
        let (stream, continuation) = AsyncStream<ConversationEvent>.makeStream()
        events = continuation
        do {
            let link = try await connect()
            if case .stopped = phase {
                link.close()
                throw CancellationError()
            }
            Task { await follow(link) }
        } catch HelperSocketError.refusedByHelper {
            await refuse()
        }
        return stream
    }

    public func stop() {
        if case .connected(let link) = phase { link.close() }
        finish()
        forgetCommands()
    }

    private func finish() {
        phase = .stopped
        events?.finish()
        events = nil
    }

    // MARK: Following

    private func follow(_ first: HelperLink) async {
        var next: HelperLink? = first
        while let link = next {
            if case .stopped = phase { return link.close() }
            phase = .connected(link)
            send(ChatHelperRequest(follow: .init(log: place?.log, after: place?.number)), on: link)
            for await line in link.lines { await hear(line) }
            link.close()
            forgetCommands()
            guard case .connected = phase else { return }
            phase = .connecting
            next = await connectAgain()
        }
    }

    private func connectAgain() async -> HelperLink? {
        for wait in Self.waits {
            try? await Task.sleep(for: wait)
            guard case .connecting = phase else { return nil }
            do {
                return try await connect()
            } catch HelperSocketError.refusedByHelper {
                await refuse()
                return nil
            } catch let error as POSIXError where [.ENOENT, .ECONNREFUSED].contains(error.code) {
                events?.yield(.ended(reason: "Claude ended."))
                break
            } catch {}
        }
        finish()
        return nil
    }

    /// A helper that ends closes a new connection like one that refuses it, but only one that refuses answers again.
    private func connect() async throws -> HelperLink {
        do { return try await open() } catch HelperSocketError.refusedByHelper {
            try? await Task.sleep(for: .milliseconds(100))
            return try await open()
        }
    }

    private func refuse() async {
        if case .stopped = phase { return }
        phase = .refused
        await load()
        events?.yield(.record(.init(id: UUID().uuidString, actor: .graftty, at: Date(), body: .notice(.init(text: Self.wasReplaced)))))
    }

    private func hear(_ line: Data) async {
        guard case .connected(let link) = phase, let reply = try? JSONDecoder().decode(ChatHelperReply.self, from: line) else { return }
        if let following = reply.following {
            if let place, !following.isResumed, place.number != nil || place.log != following.log {
                // The devices hold the history of another helper, so they have to open the conversation again.
                finish()
                return link.close()
            }
            place = place ?? .init(log: following.log)
            names = following.names ?? [:]
        }
        if let entry = reply.event {
            place?.number = entry.number
            if history != nil { history?.append(entry.event) } else { events?.yield(entry.event) }
        }
        if reply.isCaughtUp == true { await load() }
        if let performed = reply.performed { commands.removeValue(forKey: performed.id)?.resume(returning: performed.outcome) }
        // It doesn't say which request it means.
        if reply.isUnsupported == true { forgetCommands() }
    }

    /// Only the first history counts. The helper sends the rest after a break as it sends news.
    private func load() async {
        guard let logged = history else { return }
        history = nil
        let transcript = transcript, names = names
        let saved = await Task.detached { transcript().flatMap { try? ClaudeTranscriptImport.events(at: $0, names: names) } ?? [] }.value
        for event in Self.older(saved, than: logged) + logged { events?.yield(event) }
        events?.yield(.historyLoaded)
    }

    /// What Claude saved and the log no longer has.
    private static func older(_ saved: [ConversationEvent], than logged: [ConversationEvent]) -> [ConversationEvent] {
        let latest = logged.reduce(into: [String: ConversationRecord]()) { if case .record(let record) = $1 { $0[record.id] = record } }
        func inLog(_ event: ConversationEvent) -> ConversationRecord? { event.recordID.flatMap { latest[$0] } }
        let end = saved.firstIndex { inLog($0)?.marksPlace == true } ?? saved.firstIndex { inLog($0) != nil } ?? saved.endIndex
        let older = saved[..<end], ids = Set(older.compactMap(\.recordID)).subtracting(latest.keys)
        // The end of a task can be saved much later.
        return older + saved[end...].filter { event in
            if case .record(let record) = event, case .task = record.body { ids.contains(record.id) } else { false }
        }
    }

    // MARK: Commands

    public func perform(_ command: ConversationCommand) async -> ConversationOutcome {
        switch phase {
        case .connected(let link):
            let id = UUID()
            let deadline = Task { [patience] in
                guard (try? await Task.sleep(for: patience, clock: .suspending)) != nil else { return }
                commands.removeValue(forKey: id)?.resume(returning: .uncertain)
            }
            defer { deadline.cancel() }
            return await withCheckedContinuation { continuation in
                commands[id] = continuation
                send(ChatHelperRequest(perform: .init(id: id, command: command)), on: link)
            }
        case .connecting: return .refused("Graftty is connecting to Claude again. Try again in a moment.")
        case .refused: return .refused(Self.wasReplaced)
        case .stopped: return .refused("Chat is no longer connected to this agent.")
        }
    }

    private func send(_ request: ChatHelperRequest, on link: HelperLink) {
        if let line = try? JSONEncoder().encode(request) { link.send(line) }
    }

    private func forgetCommands() {
        let open = commands.values
        commands = [:]
        for command in open { command.resume(returning: .uncertain) }
    }

    // MARK: Details

    public func detail(_ recordID: String, offset: Int) async -> Data? {
        if offset > 0, let lastDetail, lastDetail.id == recordID { return Data(lastDetail.content.dropFirst(offset)) }
        let transcript = transcript
        let text = await Task.detached { transcript().flatMap { try? ClaudeTranscriptImport.detail(of: recordID, at: $0) } }.value
        guard let content = text.map({ Data($0.utf8) }) else { return nil }
        lastDetail = (recordID, content)
        return Data(content.dropFirst(offset))
    }
}

extension ConversationEvent {
    var recordID: String? {
        switch self {
        case .record(let record): record.id
        case .removed(let id), .textDelta(let id, _): id
        case .settings, .ended, .historyLoaded, .unknown: nil
        }
    }
}
#endif
