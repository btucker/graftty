import Foundation
import GrafttyProtocol

/// @spec AGENT-5.41
/// When a delegation specifies implementation, review, research, or lightweight, the host shall resolve model and effort independently for that provider and role, giving explicit choices including provider defaults precedence.
public enum AgentDelegationPreferences {
    public static let roles = ["implementation", "review", "research", "lightweight"]

    private struct Selection: Codable {
        let model: String?
        let effort: String?
    }

    private struct InvalidSelection: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// Only the execution host reads the file. An omitted field inherits the role's preference,
    /// while an explicit "default" leaves that field to the provider.
    public static func resolve(
        provider: TeamHookRuntime, role: String?, model: String?, effort: String?,
        stateDirectory: URL = AppState.defaultDirectory
    ) throws -> (model: String?, effort: String?) {
        var preference: Selection?
        if let role {
            guard roles.contains(role) else {
                throw InvalidSelection(message: "--role must be one of \(roles.joined(separator: ", "))")
            }
            if model == nil || effort == nil {
                let url = stateDirectory.appendingPathComponent("agent-delegation-preferences.json")
                let file = JSONFileStore<[String: [String: Selection]]>(fileURL: url)
                do {
                    preference = try file.load()?[provider.rawValue]?[role]
                } catch {
                    throw InvalidSelection(message: "Could not read \(url.lastPathComponent) on this host. \(error.localizedDescription)")
                }
            }
        }
        func override(_ value: String?) -> String? { value == "default" ? nil : value }
        let selectedModel = override(model ?? preference?.model)
        let selectedEffort = override(effort ?? preference?.effort)
        if let error = WorktreeAgentLaunchCommand.modelError(selectedModel) {
            throw InvalidSelection(message: error)
        }
        if let selectedEffort {
            _ = try effortArguments(provider: provider, effort: selectedEffort)
        }
        return (selectedModel, selectedEffort)
    }

    /// Raw argv elements. The caller quotes them once with the other launch options.
    public static func effortArguments(provider: TeamHookRuntime, effort: String) throws -> [String] {
        let levels = switch provider {
        case .codex: ["none", "minimal", "low", "medium", "high", "xhigh", "max"]
        case .claude: ["low", "medium", "high", "xhigh", "max"]
        case .antigravity: ["none", "low", "medium", "high", "xhigh", "max"]
        }
        guard levels.contains(effort) else {
            throw InvalidSelection(message: "--effort for \(provider.rawValue) must be one of \(levels.joined(separator: ", ")) or default")
        }
        if provider == .codex {
            return ["-c", "model_reasoning_effort=\"\(effort)\""]
        }
        return ["--effort", effort]
    }
}
