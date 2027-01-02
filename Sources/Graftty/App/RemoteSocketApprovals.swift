import Foundation
import GrafttyKit
import GrafttyProtocol
import Observation

/// Only the preference survives a restart. Never retain command or prompt text.
@MainActor @Observable
final class RemoteSocketApprovals {
    enum Operation: Hashable {
        case files(RemoteMacConnectionSummary.ID)
        case attention(RemoteMacConnectionSummary.ID)
        /// Covers any prompt: each delegated task has its own, so matching on it would never reuse a grant.
        case localAgents(project: UUID)
    }

    struct Grant: Hashable {
        let worktree: UUID
        let operation: Operation
    }

    let requests = HostApprovalRequests()
    private let defaults: UserDefaults?
    private(set) var generation = 0
    private(set) var grants = Set<Grant>()
    var rememberByDefault: Bool {
        didSet {
            defaults?.set(rememberByDefault, forKey: SettingsKeys.rememberRemoteApprovals)
            if !rememberByDefault { forgetAll() }
        }
    }

    init(defaults: UserDefaults? = .standard) {
        self.defaults = defaults
        let key = SettingsKeys.rememberRemoteApprovals
        // Only a missing value means no choice. `bool(forKey:)` also reads text such as "NO".
        rememberByDefault = defaults.map { $0.object(forKey: key) == nil || $0.bool(forKey: key) } ?? true
    }

    func remember(_ grant: Grant, generation: Int) {
        guard generation == self.generation else { return }
        grants.insert(grant)
        requests.close(coveredBy: grant)
    }

    func forgetAll() {
        generation += 1
        grants.removeAll()
        requests.forget()
    }
}
