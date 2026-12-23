import CryptoKit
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
        case launch(RemoteDeviceID, connection: UUID, parameters: [SHA256.Digest?])

        /// Hash the full UTF-8 request fields, never the truncated dialog preview.
        /// Each new worktree has its own name, branch and operation ID.
        static func launch(device: RemoteDeviceID, connection: UUID, creation: RemoteWorktreeCreation,
                           defaultAgent: Bool, selection: AgentLaunchSelection? = nil) -> Self {
            // The display key collapses home-relative and absolute SSH paths.
            // Compare the same individual fields as destinationRepository.
            let origin = creation.project == nil ? creation.origin : nil
            let fields: [String?] = [
                creation.project, origin?.host, origin?.path, origin?.port.map(String.init),
                origin?.transport, origin?.sshUser,
                creation.command, creation.agentRuntime?.rawValue, creation.agentPrompt,
                selection?.model, selection?.effort, selection?.role,
                String(defaultAgent), creation.base, String(creation.existing),
                creation.existing ? creation.branchName : nil
            ]
            let digests = fields.map { field in field.map { SHA256.hash(data: Data($0.utf8)) } }
            return .launch(device, connection: connection, parameters: digests)
        }
    }

    struct Grant: Hashable {
        let worktree: UUID
        let operation: Operation
    }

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
    }

    func forgetAll() {
        generation += 1
        grants.removeAll()
    }
}
