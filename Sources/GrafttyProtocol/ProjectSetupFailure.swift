import Foundation

package struct ProjectSetupFailure: LocalizedError {
    package enum Stage: String {
        case sourceAuthor, author, agent, skills, inventory, plugins, profile, export, transfer, configuration, incompatible
    }

    let stage: Stage
    let provider: TeamHookRuntime?
    let timedOut: Bool

    package init(_ stage: Stage, provider: TeamHookRuntime? = nil, timedOut: Bool = false) {
        self.stage = stage
        self.provider = provider
        self.timedOut = timedOut
    }

    package var response: WorktreeManagementResponse {
        let code = ["project-setup", stage.rawValue, provider?.rawValue ?? "none", timedOut ? "timeout" : "failed"].joined(separator: ".")
        return .error(code: code, message: localizedDescription, forceAllowed: false, shortStatus: nil)
    }

    // Only carry known stages and runtimes across the channel. Older peers
    // send arbitrary command output in the message.
    private init?(code: String) {
        let parts = code.components(separatedBy: ".")
        guard parts.count == 4, parts[0] == "project-setup", let stage = Stage(rawValue: parts[1]) else { return nil }
        self.init(stage, provider: TeamHookRuntime(rawValue: parts[2]), timedOut: parts[3] == "timeout")
    }

    static func configuration(code: String, message: String, fallback: ProjectSetupFailure) -> ProjectSetupFailure {
        if let failure = Self(code: code) { return failure }
        if code == "malformed-request" { return Self(.incompatible) }
        // Before stage codes, the only uncaught env timeout during environment
        // installation was the provider's installed-plugin query.
        if fallback.stage == .configuration, let provider = fallback.provider,
           message.hasPrefix("/usr/bin/env timed out.") {
            return Self(.inventory, provider: provider, timedOut: true)
        }
        return fallback
    }

    package static func checkoutMessage(code: String, message: String) -> String {
        if let failure = Self(code: code) { return failure.localizedDescription + " Retry setup to reuse the checkout." }
        if code == "malformed-request" { return "Update Graftty on the host to set up this project." }
        switch message {
        case "Update Graftty on the destination host to copy committed history.",
             "This checkout has missing Git objects. Fetch its full history on the source or choose Clone from origin.",
             "Check out a local branch on the source before copying this project.",
             "The host needs more free space to receive this Git bundle.",
             "This host already has several checkouts. Choose the checkout in Add Worktree.",
             "Another setup is preparing this project. Retry when it finishes.":
            return message
        default:
            return "Couldn’t prepare the checkout. Check the Git origin, access and available disk space, then retry setup."
        }
    }

    package static func configurationMessage(_ error: any Error) -> String {
        let failure = error as? Self ?? Self(.transfer)
        return "The checkout is ready. " + failure.localizedDescription
    }

    package var errorDescription: String? {
        let name = provider.map { $0.displayName + " " } ?? ""
        let result = timedOut ? "timed out" : "failed"
        switch stage {
        case .sourceAuthor:
            return "Reading the Git author \(result). Check the author name and email in the source Git configuration."
        case .author:
            return "Setting the Git author \(result). Check that the host can write the checkout’s Git configuration."
        case .agent:
            return "\(name)agent setup \(result). Check that the agent CLI is installed and runs on the host."
        case .skills:
            return "\(name)skill installation \(result). Check write access to the host’s user skills directory."
        case .inventory:
            let command = provider.map { "\($0.executable) plugin list --json" } ?? "the provider’s plugin list command"
            return "\(name)plugin inventory \(result). On the host, check that \(command) finishes without prompting."
        case .plugins:
            return "\(name)plugin installation \(result). Check marketplace access and sign-in on the host."
        case .profile:
            return "Claude profile setup \(result). Check Claude’s configuration and write access on the host."
        case .export:
            return "Reading \(name)configuration \(result). Check the source checkout and provider settings."
        case .transfer:
            return "\(name)configuration transfer \(result). Check the connection and that both checkouts still match."
        case .configuration:
            return "\(name)configuration \(result). Check the agent CLI and access to user skills and plugins on the host."
        case .incompatible:
            return "Update Graftty on both hosts to copy project configuration."
        }
    }
}
