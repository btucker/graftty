import Foundation
import GrafttyProtocol

/// What the provider itself shows about the prompts of one session.
public enum AgentPromptObservation: Equatable, Sendable {
    /// Claude has shown no dialog since this time.
    case dialogClosed(at: Date)
    case processEnded(at: Date)
}

/// Follows the agents that have an open prompt, because no hook reports a
/// prompt the user declined or an agent that exited (AGENT-3.72, AGENT-3.73).
@MainActor
public final class OpenPromptMonitor {
    typealias StartTime = @Sendable (Int32) -> Int64?

    private struct AgentProcess: Equatable, Sendable {
        let pid: Int32
        let startTime: Int64
    }

    private struct Sample: Sendable {
        var process: AgentProcess?
        var observation: AgentPromptObservation?
    }

    /// One dialog can close just before a queued one opens, so a new status must last this long.
    nonisolated static let settledAfter: TimeInterval = 1

    private let sessionsDirectory: URL
    private let presence: TeamPresenceStorage
    private let startTime: StartTime
    private var processes: [String: AgentProcess] = [:]

    public convenience init(presence: TeamPresenceStorage) {
        self.init(sessionsDirectory: ClaudePeerSessionRegistry.defaultDirectory(), presence: presence,
                  startTime: { ProcessIdentityReader.startTimeMicroseconds(ofPID: $0) })
    }

    init(sessionsDirectory: URL, presence: TeamPresenceStorage, startTime: @escaping StartTime) {
        self.sessionsDirectory = sessionsDirectory
        self.presence = presence
        self.startTime = startTime
    }

    /// Reads nothing while no prompt is open.
    public func observations(in state: AppState, now: Date = Date()) async -> [String: AgentPromptObservation] {
        let sessions = state.openPromptSessionKeys
        processes = processes.filter { sessions.contains($0.key) }
        guard !sessions.isEmpty else { return [:] }
        let (directory, presence, startTime, known) = (sessionsDirectory, presence, startTime, processes)
        let samples = await OffMainIO.run {
            Self.sample(sessions, known: known, directory: directory, presence: presence, startTime: startTime, now: now)
        }
        for (session, sample) in samples { processes[session] = sample.process }
        return samples.compactMapValues(\.observation)
    }

    private nonisolated static func sample(
        _ sessions: Set<String>, known: [String: AgentProcess], directory: URL,
        presence: TeamPresenceStorage, startTime: @escaping StartTime, now: Date
    ) -> [String: Sample] {
        let records = (try? presence.listAll(strict: true)) ?? []
        return Dictionary(uniqueKeysWithValues: sessions.map { session in
            if let sample = claudeSample(session, in: directory, startTime: startTime, now: now) { return (session, sample) }
            let registered = records.filter { $0.isSubagent != true && session == key(of: $0) }
            let running = registered.lazy.compactMap { record -> AgentProcess? in
                guard let current = startTime(record.pid),
                      record.processStartTimeMicroseconds.map({ $0 == current }) ?? true else { return nil }
                return AgentProcess(pid: record.pid, startTime: current)
            }.first
            if let running { return (session, Sample(process: running)) }
            if let process = known[session] {
                let hasEnded = startTime(process.pid) != process.startTime
                return (session, Sample(process: process, observation: hasEnded ? .processEnded(at: now) : nil))
            }
            return (session, Sample(observation: registered.isEmpty ? nil : .processEnded(at: now)))
        })
    }

    private nonisolated static func key(of record: TeamPresenceRecord) -> String? {
        AgentHookAttentionIdentity.key(runtime: record.runtime, sessionID: record.runtimeSessionID, callerAgentID: record.agentID)
    }

    /// Two processes can run one resumed session, and only one of them shows the prompt.
    private nonisolated static func claudeSample(
        _ session: String, in directory: URL, startTime: @escaping StartTime, now: Date
    ) -> Sample? {
        let prefix = "claude:session:"
        guard session.hasPrefix(prefix) else { return nil }
        let sessionID = String(session.dropFirst(prefix.count))
        let live = ClaudeSessionStatus.rows(in: directory).compactMap { row -> (process: AgentProcess, closedAt: Date?)? in
            // A later process that reused the ID started after Claude wrote this row.
            guard row.sessionID == sessionID, let writtenAt = row.startedAt, let current = startTime(row.pid),
                  Double(current) / 1_000_000 <= writtenAt.timeIntervalSince1970 else { return nil }
            let isClosed = row.status == .idle || row.status == .busy
            return (AgentProcess(pid: row.pid, startTime: current), isClosed ? row.changedAt : nil)
        }
        guard let first = live.first else { return nil }
        let closed = live.compactMap(\.closedAt)
        guard closed.count == live.count, let latest = closed.max(), now.timeIntervalSince(latest) >= settledAfter
        else { return Sample(process: first.process) }
        return Sample(process: first.process, observation: .dialogClosed(at: latest))
    }
}
