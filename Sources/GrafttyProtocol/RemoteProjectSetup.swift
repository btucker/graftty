import Foundation

public enum TeamHookRuntime: String, Codable, Sendable, Equatable, CaseIterable {
    case codex
    case claude
    case antigravity

    public var executable: String { self == .antigravity ? "agy" : rawValue }

    public var displayName: String {
        switch self {
        case .codex: "Codex"
        case .claude: "Claude"
        case .antigravity: "Antigravity"
        }
    }
}

/// First checkout on a paired host. The host uses its own Git credentials.
public struct RemoteProjectSetup: Codable, Sendable, Equatable {
    public let origin: String
    public let agents: Set<TeamHookRuntime>
    public let expectedOriginKey: String?
    public var copyClaudeProfile: Bool?
    public var copyProviderPlugins: Bool?
    public var overwriteExistingSkills: Bool?

    public init(origin: String, agents: Set<TeamHookRuntime>, expectedOriginKey: String? = nil) {
        self.origin = origin
        self.agents = agents
        self.expectedOriginKey = expectedOriginKey
    }

    public static func suggestedOrigin(_ identity: String?) -> String {
        guard let identity else { return "" }
        // Generic SSH identities may denote an absolute or an scp-relative path.
        // Only prefill when the identity unambiguously identifies a clone URL.
        if identity.contains("://") { return identity.hasPrefix("https://") ? identity : "" }
        return "https://" + identity
    }
}
