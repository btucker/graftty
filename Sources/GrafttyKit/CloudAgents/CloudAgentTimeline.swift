#if os(macOS)
import Foundation
import GrafttyProtocol

/// Joins a schedule's runs into one event feed. Each run is its own session,
/// so every event carries the run it came from and answers go back to it.
actor CloudAgentTimeline {
    static let runKey = "graftty_run"
    static let runStarted = "graftty.run_started"
    static let notice = "graftty.notice"

    private struct Run {
        let session: CloudAgentSession
        /// What this run is doing now, and how far it has been read.
        var log = CloudHistory()
    }

    private struct Page: @unchecked Sendable {
        let session: CloudAgentSession
        let events: Result<[[String: Any]], any Error>
    }

    private let latestRuns: @Sendable () async -> [CloudAgentSession]
    private let firstRun: @Sendable () async -> Date?
    private let read: @Sendable (_ session: String, _ after: String?) async throws -> [[String: Any]]
    private let post: @Sendable (_ event: [String: Any], _ session: String) async throws -> Void
    /// Oldest first.
    private var runs: [Run] = []
    /// The run behind each event, by event ID.
    private var owners: [String: String] = [:]
    private var saidNotRunYet = false

    /// `runs` returns the known runs, newest first. `firstRun` is when a schedule without any starts.
    init(runs: @escaping @Sendable () async -> [CloudAgentSession],
         firstRun: @escaping @Sendable () async -> Date? = { nil },
         read: @escaping @Sendable (_ session: String, _ after: String?) async throws -> [[String: Any]],
         send: @escaping @Sendable (_ event: [String: Any], _ session: String) async throws -> Void) {
        latestRuns = runs
        self.firstRun = firstRun
        self.read = read
        post = send
    }

    func run(ofEvent id: String) -> String? { owners[id] }

    /// What happened since the last call, in conversation order.
    func events() async throws -> [[String: Any]] {
        let isFirstLoad = runs.isEmpty
        let known = Set(runs.map(\.session.id)), newest = runs.last?.session.createdAt ?? .distantPast
        let added = await latestRuns().reversed().filter { !known.contains($0.id) && (isFirstLoad || $0.createdAt > newest) }
        guard let current = added.last?.id ?? runs.last?.session.id else { return await notRunYet() }

        // A finished run never changes. The previous newest one may have just finished.
        let active = runs.enumerated().filter { $0.offset == runs.count - 1 || $0.element.log.running || !$0.element.log.pending.isEmpty }
            .map(\.element)
        let cursors = Dictionary(active.map { ($0.session.id, $0.log.cursor) }, uniquingKeysWith: { first, _ in first })
        let pages = try await (active.map(\.session) + added).concurrentCompactMap(limit: 4) { [read] session in
            do { return Page(session: session, events: .success(try await read(session.id, cursors[session.id] ?? nil))) }
            catch { return Page(session: session, events: .failure(error)) }
        }
        try Task.checkCancellation()
        let results = Dictionary(pages.map { ($0.session.id, $0.events) }, uniquingKeysWith: { first, _ in first })
        // Fail before recording anything, so the next call starts from the same place.
        if case .failure(let error)? = results[current] { throw error }

        var output: [[String: Any]] = []
        if isFirstLoad, added.count >= CloudAgentFolding.keptRuns {
            output.append(["id": "earlier-runs", "type": Self.notice, "text": "Showing the newest runs. Any earlier runs are in Claude Console."])
        }
        runs += added.map { Run(session: $0) }
        let addedIDs = Set(added.map(\.id))
        for index in runs.indices {
            let session = runs[index].session
            guard let result = results[session.id] else { continue }
            if addedIDs.contains(session.id) {
                output.append(["id": "run-" + session.id, "type": Self.runStarted, Self.runKey: session.id,
                               "created_at": ISO8601DateFormatter().string(from: session.createdAt)])
            }
            switch result {
            case .success(let events):
                for var event in events {
                    _ = runs[index].log.apply(event)
                    if let id = event["id"] as? String { owners[id] = session.id }
                    event[Self.runKey] = session.id
                    output.append(event)
                }
            case .failure where addedIDs.contains(session.id):
                // One deleted run mustn't hide the others.
                output.append(["id": "unread-" + session.id, "type": Self.notice, "text": "Couldn’t load this run. Check it in Claude Console."])
            case .failure: break
            }
        }
        return output
    }

    /// A message goes to the newest run. An answer goes to the run that asked.
    func send(_ event: [String: Any]) async throws {
        let asked = (event["tool_use_id"] as? String).flatMap { owners[$0] }
        guard let run = asked ?? runs.last?.session.id else {
            throw CloudClient.EventRejected(cause: ProviderError("This schedule hasn’t run yet. You can message it after its first run."))
        }
        try await post(event, run)
    }

    private func notRunYet() async -> [[String: Any]] {
        guard !saidNotRunYet else { return [] }
        saidNotRunYet = true
        let text = await firstRun().map { "This schedule first runs " + $0.formatted(date: .abbreviated, time: .shortened) + "." }
        return [["id": "not-run-yet", "type": Self.notice, "text": text ?? "This schedule hasn’t run yet."]]
    }
}
#endif
