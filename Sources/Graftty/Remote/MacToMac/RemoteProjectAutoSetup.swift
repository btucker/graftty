import Foundation
import GrafttyCommandUI
import GrafttyKit
import GrafttyProtocol
import os

/// First checkout on a connected host for the CLI and MCP. It makes the same
/// choices the setup sheet preselects: copy local history and agent configuration.
@MainActor
enum RemoteProjectAutoSetup {
    private static let logger = Logger(subsystem: "com.graftty.app", category: "remote-project-setup")

    /// Setup stopped after the host may have registered the checkout, so its Git
    /// author, skills or agent can be missing.
    struct IncompleteSetupError: LocalizedError {
        let errorDescription: String?
        init(_ reason: String) { errorDescription = reason }
    }

    /// Returns the registered repository path on the destination.
    static func run(sourcePath: String, agents: Set<TeamHookRuntime>,
                    openSource: @escaping OpenProjectSetupChannel,
                    destination: @escaping ProjectSetupSend) async throws -> String {
        guard let remote = try? await GitRepositoryOrigin.advertisedRemote(repoPath: sourcePath) else {
            throw RemoteWorktreeError("The project needs a network Git origin.")
        }
        let key = remote.origin.identityKey
        let suggested = RemoteProjectSetup.suggestedOrigin(key)
        var setup = RemoteProjectSetup(origin: suggested.isEmpty ? remote.url : suggested, agents: agents, expectedOriginKey: key)
        setup.copyClaudeProfile = agents.contains(.claude)
        setup.copyProviderPlugins = true
        // Rejects a URL containing credentials before it leaves this Mac.
        do { try PairedProjectSetup.validatedSource(setup) } catch {
            throw RemoteWorktreeError("Check that the project has an HTTPS or SSH Git origin without embedded credentials.")
        }
        let response: WorktreeManagementResponse
        do {
            response = try await ProjectHistoryCopy.run(repositoryID: sourcePath, sourceName: "this Mac", setup: setup,
                openSource: openSource, destination: { try await destination(.projectSetup($0)) })
        } catch {
            // The host finishes an import whose reply was lost.
            throw IncompleteSetupError("The checkout transfer was interrupted. Check the connection and retry setup to reuse any completed checkout.")
        }
        switch response {
        case .repositories(let repositories):
            guard repositories.count == 1, let repository = repositories.first else { break }
            let source = RemoteProjectSetupSheet.CopySource(name: "this Mac", repositoryID: sourcePath, open: openSource)
            let skipped: [ClaudeProfileSkippedSkill]
            do {
                skipped = try await RemoteProjectSetupSheet.configure(to: repository, from: source, origin: key,
                    providers: agents, copyClaude: setup.copyClaudeProfile == true, destination: destination)
            } catch {
                throw IncompleteSetupError(ProjectSetupFailure.configurationMessage(error)
                    + " To retry configuration, repeat the same graftty worktree add --remote command. Setup will reuse the checkout.")
            }
            if !skipped.isEmpty {
                logger.notice("Setup skipped \(skipped.count) configuration items.")
            }
            return repository.id
        case .error(let code, let message, _, _):
            throw RemoteWorktreeError(ProjectSetupFailure.checkoutMessage(code: code, message: message))
        default: break
        }
        throw RemoteWorktreeError("The host did not return the prepared checkout.")
    }
}
