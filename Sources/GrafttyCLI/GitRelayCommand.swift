import ArgumentParser
import Foundation
import GrafttyKit

struct GitRelayCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "git-relay",
        abstract: "Git remote helper that reaches origin through the Mac that launched this worktree")
    @Argument var remote: String
    @Argument var url: String?

    func run() async throws {
        do {
            let target = try await GitRelayCheckout.destination(
                repositoryPath: FileManager.default.currentDirectoryPath, remote: remote, url: url)
            try GitRelayHelper.run(origin: target.origin) { request in
                switch try CLIEnv.sendRequest(.gitRelay(parent: target.parent, request: request)) {
                case .gitRelay(let response): return response
                case .serverBusy: return .retry
                case .error(let message): return .error(message)
                default: return .error("Update Graftty on this host.")
                }
            }
        } catch let error as GitRelayHelper.Failure {
            // Standard output belongs to Git.
            CLIEnv.printError("graftty: " + error.description)
            if let hint = await GitRelayCheckout.directConnectionHint(repositoryPath: FileManager.default.currentDirectoryPath) {
                CLIEnv.printError("graftty: " + hint)
            }
            throw ExitCode(128)
        }
    }
}
