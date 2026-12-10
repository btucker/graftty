import Foundation
import GrafttyProtocol

/// Retain the ID, deadline and whether a reply needs tool filtering. Never retain params or results.
struct MCPMessageBudget {
    enum Direction { case worker, parent }
    private struct WorkerRequest {
        let started: ContinuousClock.Instant
        let listsTools: Bool
    }
    private var workerRequests: [Data: WorkerRequest] = [:]
    private var parentRequests: [Data: ContinuousClock.Instant] = [:]

    /// Returns the list-filter flag only for a reply to an outstanding worker request.
    @discardableResult
    mutating func record(_ value: [String: Any], from direction: Direction, now: ContinuousClock.Instant = .now) throws -> Bool? {
        guard let id = value["id"], !(id is NSNull) else { return nil }
        let key = try JSONSerialization.data(withJSONObject: id, options: [.fragmentsAllowed, .sortedKeys])
        if value["method"] != nil {
            switch direction {
            case .worker:
                guard workerRequests[key] == nil else { throw MCPProxyError.invalidRequest }
                guard workerRequests.count < 64 else { throw MCPProxyError.overloaded }
                workerRequests[key] = WorkerRequest(started: now, listsTools: value["method"] as? String == "tools/list")
            case .parent:
                guard parentRequests[key] == nil else { throw MCPProxyError.invalidRequest }
                guard parentRequests.count < 64 else { throw MCPProxyError.overloaded }
                parentRequests[key] = now
            }
        } else {
            switch direction {
            case .worker: parentRequests[key] = nil
            case .parent:
                return workerRequests.removeValue(forKey: key)?.listsTools
            }
        }
        return nil
    }

    func hasExpired(at now: ContinuousClock.Instant = .now) -> Bool {
        workerRequests.values.contains { $0.started.duration(to: now) >= .seconds(120) }
            || parentRequests.values.contains { $0.duration(to: now) >= .seconds(120) }
    }
}
