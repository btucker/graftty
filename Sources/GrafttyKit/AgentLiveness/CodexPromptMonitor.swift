import Foundation

/// Follows Codex's approval and input prompts. No hook reports an approval: Codex runs
/// its permission hook before it decides whether to ask the user, and a new hook makes
/// Codex ask every user to review the plugin again.
@MainActor
public final class CodexPromptMonitor {
    private struct Server: Equatable, Sendable {
        let pid: Int32
        let startTime: Int64
    }

    private struct Registrations: Sendable {
        let records: [CodexAppServerSessionRecord]
        let servers: [String: Server]
    }

    public var onSweep: (@MainActor (CodexPromptSweep) -> Void)?

    private let storage: CodexAppServerSessionStorage
    private let pollClient: any CodexAppServerClienting
    private let sendClient: any CodexAppServerClienting
    private let startTime: @Sendable (Int32) -> Int64?
    private let liveness = CodexSessionLiveness()
    private var servers: [String: Server] = [:]
    private var completeReadAt: [String: Date] = [:]

    /// The CLI gives a request two seconds, so the read before a send gets less than that.
    public convenience init(storage: CodexAppServerSessionStorage) {
        self.init(storage: storage, pollClient: CodexAppServerClient(timeout: 2), sendClient: CodexAppServerClient(timeout: 1),
                  startTime: { ProcessIdentityReader.startTimeMicroseconds(ofPID: $0) })
    }

    init(storage: CodexAppServerSessionStorage, pollClient: any CodexAppServerClienting,
         sendClient: any CodexAppServerClienting, startTime: @escaping @Sendable (Int32) -> Int64?) {
        self.storage = storage
        self.pollClient = pollClient
        self.sendClient = sendClient
        self.startTime = startTime
    }

    /// Reads every running app server and returns how busy its conversation is.
    public func poll() async -> [String: [String: AgentLiveness]] {
        let registrations = await registrations()
        let states = await liveness.sample(
            records: registrations.records, client: pollClient, processStartTime: startTime,
            onPrompts: { await self.report(CodexPromptSweep(panes: [$0], livePanes: nil)) })
        // `refresh` can find a new server while this poll reads the others.
        report(CodexPromptSweep(panes: [], livePanes: Set(servers.keys)))
        return states
    }

    /// Returns false when the pane's app server runs but its prompts could not all be read.
    public func refresh(_ paneSessionName: String) async -> Bool {
        let registrations = await registrations()
        guard registrations.servers[paneSessionName] != nil else { return true }
        guard let record = registrations.records.newestByPane()[paneSessionName] else { return false }
        let readAt = Date()
        let reading = await sendClient.prompts(socketPath: record.socketPath)
        report(CodexPromptSweep(panes: [CodexPanePrompts(record: record, reading: reading, readAt: readAt)], livePanes: nil))
        return reading.isComplete
    }

    /// A server whose record cannot be read still counts while its process runs.
    private func registrations() async -> Registrations {
        let (storage, startTime, known) = (storage, startTime, servers)
        let current = await OffMainIO.run {
            let records = ((try? storage.listAll()) ?? []).filter { record in
                record.appServerProcessStartTimeMicroseconds.map { startTime(record.appServerPID) == $0 } == true
            }
            var servers = known.filter { startTime($0.value.pid) == $0.value.startTime }
            for (pane, record) in records.newestByPane() {
                guard let start = record.appServerProcessStartTimeMicroseconds else { continue }
                servers[pane] = Server(pid: record.appServerPID, startTime: start)
            }
            return Registrations(records: records, servers: servers)
        }
        servers = current.servers
        return current
    }

    /// Two reads of one pane can finish out of order. An incomplete one cannot show that a prompt ended, so it replaces no other.
    private func report(_ sweep: CodexPromptSweep) {
        var sweep = sweep
        sweep.panes.removeAll { $0.readAt < completeReadAt[$0.paneSessionName] ?? .distantPast }
        for pane in sweep.panes where pane.reading.isComplete { completeReadAt[pane.paneSessionName] = pane.readAt }
        if let live = sweep.livePanes { completeReadAt = completeReadAt.filter { live.contains($0.key) } }
        onSweep?(sweep)
    }
}
