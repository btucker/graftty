import Foundation

public actor CodexSessionLiveness {
    private struct ThreadEndpoint: Hashable, Sendable {
        let path: String
        let socket: String
        let binary: String
        let pid: Int32
        let start: Int64
        let thread: String
    }

    private var retries: [ThreadEndpoint: (failures: Int, after: ContinuousClock.Instant)] = [:]
    private var generation = 0

    public init() {}

    public static func poll(
        records: [CodexAppServerSessionRecord],
        client: any CodexAppServerClienting,
        processStartTime: @escaping @Sendable (Int32) -> Int64? = { ProcessIdentityReader.startTimeMicroseconds(ofPID: $0) }
    ) async -> [String: [String: AgentLiveness]] {
        await CodexSessionLiveness().sample(records: records, client: client, processStartTime: processStartTime)
    }

    public func sample(
        records: [CodexAppServerSessionRecord],
        client: any CodexAppServerClienting,
        processStartTime: @escaping @Sendable (Int32) -> Int64? = { ProcessIdentityReader.startTimeMicroseconds(ofPID: $0) },
        now: @Sendable () -> ContinuousClock.Instant = { .now }
    ) async -> [String: [String: AgentLiveness]] {
        generation &+= 1
        let sweep = generation
        var panes: [ThreadEndpoint: [String]] = [:]
        for record in records {
            guard let thread = record.threadID, !thread.isEmpty,
                  let start = record.appServerProcessStartTimeMicroseconds else { continue }
            let key = ThreadEndpoint(path: record.worktree, socket: record.socketPath,
                                     binary: record.realBinaryPath, pid: record.appServerPID,
                                     start: start, thread: thread)
            panes[key, default: []].append(record.paneSessionName)
        }
        retries = retries.filter { panes[$0.key] != nil }
        let started = now()
        let due = panes.keys.filter { key in retries[key].map { $0.after <= started } ?? true }
        return await withTaskGroup(of: (ThreadEndpoint, AgentLiveness?).self) { group in
            var endpoints = due.makeIterator()
            func enqueue() {
                guard let key = endpoints.next(), !Task.isCancelled else { return }
                group.addTask {
                    guard processStartTime(key.pid) == key.start else { return (key, nil) }
                    let activity = await client.turnLiveness(binaryPath: key.binary, socketPath: key.socket,
                        expectedCWD: key.path, target: .init(threadID: key.thread, activeTurnID: nil))
                    return (key, processStartTime(key.pid) == key.start ? activity : nil)
                }
            }
            for _ in 0..<min(4, due.count) { enqueue() }
            var result: [String: [String: AgentLiveness]] = [:]
            for await (key, activity) in group {
                guard generation == sweep, !Task.isCancelled else {
                    group.cancelAll()
                    break
                }
                if let activity {
                    retries.removeValue(forKey: key)
                    for pane in panes[key] ?? [] { result[pane, default: [:]]["codex:" + key.thread] = activity }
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
