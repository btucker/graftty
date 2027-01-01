import Foundation

public struct CodexSessionSample: Equatable, Sendable {
    public var liveness: [String: [String: AgentLiveness]] = [:]
    public var prompts: [CodexPanePrompts] = []
}

public actor CodexSessionLiveness {
    private struct ThreadEndpoint: Hashable, Sendable {
        let path: String
        let socket: String
        let pid: Int32
        let start: Int64
        let thread: String?
    }

    private struct Reading: Sendable {
        let activity: AgentLiveness?
        let prompts: CodexPromptReading
        let readAt: Date
    }

    private var retries: [ThreadEndpoint: (failures: Int, after: ContinuousClock.Instant)] = [:]
    private var generation = 0

    public init() {}

    public static func poll(
        records: [CodexAppServerSessionRecord],
        client: any CodexAppServerClienting,
        processStartTime: @escaping @Sendable (Int32) -> Int64? = { ProcessIdentityReader.startTimeMicroseconds(ofPID: $0) }
    ) async -> [String: [String: AgentLiveness]] {
        await CodexSessionLiveness().sample(records: records, client: client, processStartTime: processStartTime).liveness
    }

    public func sample(
        records: [CodexAppServerSessionRecord],
        client: any CodexAppServerClienting,
        processStartTime: @escaping @Sendable (Int32) -> Int64? = { ProcessIdentityReader.startTimeMicroseconds(ofPID: $0) },
        now: @Sendable () -> ContinuousClock.Instant = { .now }
    ) async -> CodexSessionSample {
        generation &+= 1
        let sweep = generation
        var panes: [ThreadEndpoint: [CodexAppServerSessionRecord]] = [:]
        for record in records {
            guard let start = record.appServerProcessStartTimeMicroseconds else { continue }
            let key = ThreadEndpoint(path: record.worktree, socket: record.socketPath,
                                     pid: record.appServerPID,
                                     start: start, thread: record.threadID.flatMap { $0.isEmpty ? nil : $0 })
            panes[key, default: []].append(record)
        }
        retries = retries.filter { panes[$0.key] != nil }
        let started = now()
        let due = panes.keys.filter { key in retries[key].map { $0.after <= started } ?? true }
        return await withTaskGroup(of: (ThreadEndpoint, Reading?).self) { group in
            var endpoints = due.makeIterator()
            func enqueue() {
                guard let key = endpoints.next(), !Task.isCancelled else { return }
                group.addTask {
                    guard processStartTime(key.pid) == key.start else { return (key, nil) }
                    let activity: AgentLiveness? = if let thread = key.thread {
                        await client.turnLiveness(socketPath: key.socket, expectedCWD: key.path,
                                                  target: .init(threadID: thread, activeTurnID: nil))
                    } else { nil }
                    let readAt = Date()
                    let prompts = await client.prompts(socketPath: key.socket)
                    guard processStartTime(key.pid) == key.start else { return (key, nil) }
                    return (key, Reading(activity: activity, prompts: prompts, readAt: readAt))
                }
            }
            for _ in 0..<min(4, due.count) { enqueue() }
            var result = CodexSessionSample()
            for await (key, reading) in group {
                guard generation == sweep, !Task.isCancelled else {
                    group.cancelAll()
                    break
                }
                for record in panes[key] ?? [] {
                    guard let reading else { continue }
                    if let thread = key.thread, let activity = reading.activity {
                        result.liveness[record.paneSessionName, default: [:]]["codex:" + thread] = activity
                    }
                    result.prompts.append(CodexPanePrompts(record: record, reading: reading.prompts, readAt: reading.readAt))
                }
                if let reading, reading.activity != nil || reading.prompts.isComplete {
                    retries.removeValue(forKey: key)
                } else {
                    let failures = min(4, (retries[key]?.failures ?? 0) + 1)
                    let delay = ExponentialBackoff.scale(base: .seconds(2), streak: failures, cap: .seconds(30))
                    retries[key] = (failures, now().advanced(by: delay))
                }
                enqueue()
            }
            return result
        }
    }
}
