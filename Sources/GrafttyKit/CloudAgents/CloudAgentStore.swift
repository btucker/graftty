#if os(macOS)
import Combine
import Foundation
import GrafttyProtocol
import os

/// Cloud agents from every connection, with the user's names, pins and hidden
/// choices. It knows no provider: each connection supplies a `CloudAgentSource`.
@MainActor
public final class CloudAgentStore: ObservableObject {
    public static let shared = CloudAgentStore(
        file: AppState.defaultDirectory.appendingPathComponent("cloud-agents.json"),
        source: CloudAgentSources.source(for:), now: Date.init)

    private static let fullScanInterval: TimeInterval = 10 * 60
    private static let concurrentReads = 4
    /// Providers limit requests per organization, and the user's own programs share that limit.
    private static let readsPerPoll = 200

    @Published private(set) var records: [CloudAgentRecord] = []
    /// Why a connection's last read failed, by connection ID.
    @Published public private(set) var failures: [UUID: String] = [:]
    @Published private var hiddenAgents: [UUID: Set<String>] = [:]
    @Published private(set) var connections: [CloudConnection] = []

    private struct Poll {
        let generation = UUID()
        let connection: CloudConnection
        let source: any CloudAgentSource
        var lastAttempt: Date?
        var lastFullScan: Date?
        var failureCount = 0
    }

    /// A phase stays valid until its session changes.
    private struct ReadPhase: Codable, Sendable {
        let phase: CloudAgentPhase
        let updatedAt: Date
        let status: CloudAgentSession.Status

        func isCurrent(for session: CloudAgentSession) -> Bool {
            updatedAt == session.updatedAt && status == session.status
        }
    }

    private struct Saved: Codable, Sendable {
        var records: [CloudAgentRecord]
        var phases: [String: ReadPhase]
        var hiddenAgents: [UUID: Set<String>]
    }

    private actor Writer {
        let file: JSONFileStore<Saved>
        init(_ file: JSONFileStore<Saved>) { self.file = file }
        func write(_ saved: Saved) { try? file.save(saved) }
    }

    private let source: @Sendable (CloudConnection) -> (any CloudAgentSource)?
    private let now: () -> Date
    /// Nil when the saved file exists but can't be read, so it is never overwritten.
    private let writer: Writer?
    private var polls: [UUID: Poll] = [:]
    private var phases: [String: ReadPhase] = [:]
    /// Reads in progress, by poll generation. A replaced poll's read stays here until it ends.
    private var reads: [UUID: Task<Void, Never>] = [:]
    private var pendingSave: Task<Void, Never>?
    private var ticker: (any PollingTickerLike)?
    private var connectionChanges: AnyCancellable?

    init(file: URL, source: @escaping @Sendable (CloudConnection) -> (any CloudAgentSource)?, now: @escaping () -> Date) {
        self.source = source
        self.now = now
        let store = JSONFileStore<Saved>(fileURL: file, posixPermissions: 0o600)
        do {
            if let saved = try store.loadMovingAsideCorruptFile() {
                records = saved.records
                phases = saved.phases
                hiddenAgents = saved.hiddenAgents
            }
            writer = Writer(store)
        } catch {
            writer = nil
        }
    }

    // MARK: Reading

    /// Follows the saved connections and reads them at the ticker's pace.
    public func start(ticker: any PollingTickerLike, connections: AnyPublisher<[CloudConnection], Never>) {
        self.ticker = ticker
        connectionChanges = connections.removeDuplicates().sink { [weak self] connections in
            MainActor.assumeIsolated { self?.update(connections: connections) }
        }
        ticker.start { [weak self] in self?.tick() }
    }

    /// Starts reading new or changed connections and forgets removed ones.
    public func update(connections: [CloudConnection]) {
        self.connections = connections
        let kept = Set(connections.map(\.id))
        for (id, poll) in polls where !connections.contains(poll.connection) {
            reads[poll.generation]?.cancel()
            polls[id] = nil
        }
        for connection in connections where polls[connection.id] == nil {
            polls[connection.id] = source(connection).map { Poll(connection: connection, source: $0) }
        }
        if records.contains(where: { !kept.contains($0.connectionID) }) { records.removeAll { !kept.contains($0.connectionID) } }
        if failures.keys.contains(where: { !kept.contains($0) }) { failures = failures.filter { kept.contains($0.key) } }
        if hiddenAgents.keys.contains(where: { !kept.contains($0) }) {
            let removed = Set(hiddenAgents.filter { !kept.contains($0.key) }.values.joined())
            var updated = hiddenAgents.filter { kept.contains($0.key) }
            // An unchecked agent stays unchecked if another connection reaches it.
            for record in records {
                if let agent = record.agentID, removed.contains(agent) { updated[record.connectionID, default: []].insert(agent) }
            }
            hiddenAgents = updated
        }
        save()
        tick()
    }

    /// Reads every connection that is due. A slow one never delays the others.
    public func tick() {
        for (id, poll) in polls {
            if let last = poll.lastAttempt, now().timeIntervalSince(last) < Self.retryDelay(poll.failureCount) { continue }
            startReading(id)
        }
    }

    /// Reads one connection now, or waits for the read already in progress.
    public func refresh(_ connectionID: UUID) async {
        await startReading(connectionID)?.value
    }

    /// Extra wait after consecutive failures. The caller's timer sets the normal pace.
    nonisolated static func retryDelay(_ failures: Int) -> TimeInterval {
        failures == 0 ? 0 : min(600, 30 * pow(2, Double(min(failures, 10))))
    }

    @discardableResult
    private func startReading(_ id: UUID) -> Task<Void, Never>? {
        guard let poll = polls[id] else { return nil }
        if let reading = reads[poll.generation] { return reading }
        let task = Task {
            await read(id, poll)
            reads[poll.generation] = nil
        }
        reads[poll.generation] = task
        return task
    }

    private func read(_ id: UUID, _ poll: Poll) async {
        let started = now()
        let isFull = poll.lastFullScan.map { started.timeIntervalSince($0) >= Self.fullScanInterval } ?? true
        polls[id]?.lastAttempt = started
        do {
            let snapshot = try await poll.source.snapshot(full: isFull, refreshing: sessionsToRefresh(id, isFull: isFull))
            guard isCurrent(poll, id) else { return }
            // Show rows first. Reading each one's events can take a while.
            fold(snapshot, isFull: isFull, into: id)
            let (changed, isLimited) = await readPhases(sessionsToRead(id), from: poll.source)
            guard isCurrent(poll, id) else { return }
            if !changed.isEmpty {
                phases.merge(changed) { $1 }
                fold(snapshot, isFull: isFull, into: id)
            }
            // The list was read, so the connection works. A limit only slows the next checks.
            if isLimited { polls[id]?.failureCount += 1 } else { polls[id]?.failureCount = 0 }
            if isFull { polls[id]?.lastFullScan = started }
            if failures[id] != nil { failures[id] = nil }
            save()
        } catch {
            guard isCurrent(poll, id) else { return }
            polls[id]?.failureCount += 1
            let reason = error.localizedDescription
            if failures[id] != reason { failures[id] = reason }
        }
    }

    private func isCurrent(_ poll: Poll, _ id: UUID) -> Bool { polls[id]?.generation == poll.generation }

    private func fold(_ snapshot: CloudAgentSnapshot, isFull: Bool, into id: UUID) {
        let previous = records.filter { $0.connectionID == id }
        var folded = CloudAgentFolding.records(from: snapshot, isFull: isFull, previous: previous,
                                               phases: phases.mapValues(\.phase), connectionID: id)
        // An agent that is new here may already have the user's choices from another connection.
        let known = Set(previous.map(\.id))
        let choices = Dictionary(records.filter { $0.connectionID != id }.map { ($0.id, $0.preferences) }, uniquingKeysWith: { first, _ in first })
        for index in folded.indices where !known.contains(folded[index].id) {
            folded[index].preferences = choices[folded[index].id] ?? folded[index].preferences
        }
        let updated = connections.flatMap { other in other.id == id ? folded : records.filter { $0.connectionID == other.id } }
        if updated != records { records = updated }
    }

    /// Sessions to look up when the newest page lacks them. The rest wait for the next full scan.
    private func sessionsToRefresh(_ id: UUID, isFull: Bool) -> Set<String> {
        Set(visibleRecords(id).flatMap { record in
            record.runs.enumerated().filter { index, run in
                let isKept = index == 0 && (record.isPinned || record.preferences.isAdopted)
                // An ended session can't change, but it can be deleted.
                guard run.status != .terminated else { return isKept && isFull }
                return isKept || run.status != .idle || phases[run.id]?.phase == .needsApproval
            }.map(\.element.id)
        })
    }

    /// The most recently active agents come first. The rest wait for the next read.
    private func sessionsToRead(_ id: UUID) -> [CloudAgentSession] {
        Array(visibleRecords(id).flatMap { record in
            record.runs.filter { $0.status != .terminated && phases[$0.id]?.isCurrent(for: $0) != true }
        }.prefix(Self.readsPerPoll))
    }

    /// A session whose events can't be read is left out, so the next read tries it again.
    /// Reading stops once the provider limits requests.
    private func readPhases(_ sessions: [CloudAgentSession],
                            from source: any CloudAgentSource) async -> (phases: [String: ReadPhase], isLimited: Bool) {
        let limited = OSAllocatedUnfairLock(initialState: false)
        let read = try? await sessions.concurrentCompactMap(limit: Self.concurrentReads) { session -> (String, ReadPhase)? in
            guard !limited.withLock({ $0 }) else { return nil }
            do {
                let phase = try await source.phase(of: session)
                return (session.id, ReadPhase(phase: phase, updatedAt: session.updatedAt, status: session.status))
            } catch {
                if (error as? ProviderError)?.isRateLimit == true { limited.withLock { $0 = true } }
                return nil
            }
        }
        return (Dictionary(read ?? [], uniquingKeysWith: { $1 }), limited.withLock { $0 })
    }

    func record(_ id: String) -> CloudAgentRecord? { records.first { $0.id == id } }

    func visibleRecords(_ connectionID: UUID) -> [CloudAgentRecord] {
        let hidden = uncheckedAgents
        return records.filter { $0.connectionID == connectionID && $0.isVisible(now: now(), hiddenAgents: hidden) }
    }

    // MARK: The user's choices

    /// Pinning also adopts the agent.
    public func setPinned(_ pinned: Bool, id: String) {
        edit(id) {
            $0.isPinned = pinned
            if pinned { $0.isAdopted = true }
        }
    }

    /// A blank name restores the title.
    public func rename(_ name: String?, id: String) {
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        edit(id) { $0.name = trimmed.isEmpty ? nil : trimmed }
    }

    public func setHidden(_ hidden: Bool, id: String) { edit(id) { $0.isHidden = hidden } }

    public func adopt(_ id: String) { edit(id) { $0.isAdopted = true } }

    /// Unchecking an agent on one connection omits it from every connection that reaches it.
    public func setAgent(_ agentID: String, shown: Bool, connectionID: UUID) {
        if shown { hiddenAgents = hiddenAgents.mapValues { $0.subtracting([agentID]) } }
        else { hiddenAgents[connectionID, default: []].insert(agentID) }
        save()
    }

    public func isAgentShown(_ agentID: String) -> Bool { !uncheckedAgents.contains(agentID) }

    private var uncheckedAgents: Set<String> { Set(hiddenAgents.values.joined()) }

    /// Every agent seen on a connection, including unchecked ones, by name.
    public func agents(connectionID: UUID) -> [(id: String, name: String)] {
        var names = Dictionary((hiddenAgents[connectionID] ?? []).map { ($0, $0) }, uniquingKeysWith: { first, _ in first })
        for record in records where record.connectionID == connectionID {
            guard let id = record.agentID else { continue }
            names[id] = record.runs.lazy.compactMap(\.agentName).first ?? names[id] ?? id
        }
        return names.map { (id: $0.key, name: $0.value) }.sorted { ($0.name, $0.id) < ($1.name, $1.id) }
    }

    public func hiddenRows(connectionID: UUID) -> [(id: String, name: String)] {
        records.filter { $0.connectionID == connectionID && $0.preferences.isHidden }.map { ($0.id, $0.displayName) }
    }

    /// Two connections can reach the same agent. A choice applies to both.
    private func edit(_ id: String, _ change: (inout CloudAgentPreferences) -> Void) {
        var updated = records
        for index in updated.indices where updated[index].id == id { change(&updated[index].preferences) }
        guard updated != records else { return }
        records = updated
        save()
    }

    // MARK: Saving

    private func save() {
        guard writer != nil, pendingSave == nil else { return }
        pendingSave = Task {
            try? await Task.sleep(for: .seconds(1))
            pendingSave = nil
            await writeNow()
        }
    }

    private func writeNow() async {
        let sessions = Set(records.flatMap(\.runs).map(\.id))
        phases = phases.filter { sessions.contains($0.key) }
        await writer?.write(Saved(records: records, phases: phases, hiddenAgents: hiddenAgents))
    }

    /// Waits for reads in progress and any pending save.
    func settle() async {
        while let read = reads.values.first { await read.value }
        guard let pendingSave else { return }
        pendingSave.cancel()
        await pendingSave.value
    }
}
#endif
