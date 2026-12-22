import Foundation

/// Host-owned provider choice shared by CLI and UI launch paths.
public enum AgentPreference {
    public static let key = "defaultAgentProvider"

    public enum Error: Swift.Error, Equatable, LocalizedError {
        case noDefault
        public var errorDescription: String? {
            "No default agent is set. Install Codex, Claude, or Antigravity, or choose a default agent in Settings → Agents."
        }
    }

    public static func resolve(explicit: TeamHookRuntime?, configured: TeamHookRuntime?) throws -> TeamHookRuntime {
        guard let provider = explicit ?? configured else { throw Error.noDefault }
        return provider
    }

    public static func provider(in defaults: UserDefaults = .standard) -> TeamHookRuntime? {
        defaults.string(forKey: key).flatMap(TeamHookRuntime.init(rawValue:))
    }

    static func provider(in defaults: UserDefaults, installed: Set<TeamHookRuntime>) -> TeamHookRuntime? {
        if let configured = provider(in: defaults) { return configured }
        return needsMigrationChoice(in: defaults) ? nil : TeamHookRuntime.allCases.first(where: installed.contains)
    }

    /// The agent this host starts when a launch names none. May wait for a
    /// search for installed agents.
    @MainActor public static func hostDefault() async -> TeamHookRuntime? {
        migrate()
        if let configured = provider() { return configured }
        await InstalledAgents.shared.refreshForLaunch()
        return provider(in: .standard, installed: InstalledAgents.shared.found)
    }

    /// The same choice from what is already known, for views and host listings.
    @MainActor public static func currentHostDefault() -> TeamHookRuntime? {
        migrate()
        _ = InstalledAgents.shared.current()
        return provider(in: .standard, installed: InstalledAgents.shared.found)
    }

    /// The host does not know which command asked, so each caller adds its own option.
    public static func explain(_ message: String, option: String) -> String {
        guard message == Error.noDefault.errorDescription else { return message }
        return message + " You can also pass \(option) with codex, claude, or antigravity."
    }

    public static func migrate(in defaults: UserDefaults = .standard) {
        guard defaults.object(forKey: key) == nil,
              let command = defaults.string(forKey: "defaultCommand")?.trimmingCharacters(in: .whitespacesAndNewlines),
              let provider = TeamHookRuntime.allCases.first(where: { $0.executable == command }) else { return }
        defaults.set(provider.rawValue, forKey: key)
    }

    public static func needsMigrationChoice(in defaults: UserDefaults = .standard) -> Bool {
        provider(in: defaults) == nil
            && !(defaults.string(forKey: "defaultCommand") ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
