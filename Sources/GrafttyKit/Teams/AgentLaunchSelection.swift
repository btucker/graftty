import Foundation

/// Unresolved launch options travel to the execution host, where provider defaults
/// and delegation preferences are known. Retain the input for operation retries.
public struct AgentLaunchSelection: Codable, Equatable, Sendable {
    public let model: String?
    public let effort: String?
    public let role: String?

    public init?(model: String?, effort: String?, role: String?) {
        guard model != nil || effort != nil || role != nil else { return nil }
        self.model = model
        self.effort = effort
        self.role = role
    }
}

extension ManagedAgent {
    public mutating func apply(_ selection: AgentLaunchSelection, stateDirectory: URL) throws {
        let resolved = try AgentDelegationPreferences.resolve(provider: provider, role: selection.role,
            model: selection.model, effort: selection.effort, stateDirectory: stateDirectory)
        launchSelection = selection
        launchModel = resolved.model
        launchEffort = resolved.effort
    }
}
