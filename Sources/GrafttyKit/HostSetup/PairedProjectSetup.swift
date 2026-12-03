import Foundation
import GrafttyProtocol
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Runs on the owning host, regardless of the client's platform or the pairing transport.
@MainActor
public final class PairedProjectSetup {
    public static let shared = PairedProjectSetup(root: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("projects"))
    private let root: URL
    private let executor: any CLIExecutor
    private var preparing: Set<String> = []

    init(root: URL, executor: any CLIExecutor = CLIRunner(terminatesOnCancellation: true)) {
        self.root = root
        self.executor = executor
    }

    nonisolated static func source(_ url: String) throws -> (origin: GitRepositoryOrigin, directory: String) {
        guard !url.hasPrefix("-"), !url.contains(where: { $0.isWhitespace || $0.isNewline }),
              !url.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              let origin = GitRepositoryOrigin.parse(url), !origin.host.hasPrefix("-"),
              !url.contains("://") || url.hasPrefix("https://") || url.hasPrefix("ssh://") else {
            throw LinuxHostSetupError.invalidPlan("Enter an HTTPS or SSH Git origin that this host can access.")
        }
        try LinuxHostSetup.validateOrigin(url)
        var name = (origin.path as NSString).lastPathComponent
        if name.hasSuffix(".git") { name.removeLast(4) }
        guard !name.isEmpty, !name.hasPrefix("."), !name.contains("/") else {
            throw LinuxHostSetupError.invalidPlan("The Git origin needs a repository name.")
        }
        return (origin, name)
    }

    func prepare(_ setup: RemoteProjectSetup, repositories: [RepoEntry],
                 install: (TeamHookRuntime) async throws -> Void = ensureAgent) async throws -> String {
        let (origin, name) = try Self.source(setup.origin)
        guard preparing.insert(name).inserted else {
            throw LinuxHostSetupError.invalidPlan("Another setup is preparing this project. Retry when it finishes.")
        }
        defer { preparing.remove(name) }
        let matches = try await origin.matchingCheckouts(in: repositories) { try? await GitRepositoryOrigin.detect(repoPath: $0) }
        guard matches.count <= 1 else {
            throw LinuxHostSetupError.invalidPlan("This host already has several checkouts. Choose the checkout in Add Worktree.")
        }
        let preferred = root.appendingPathComponent(name)
        let destination: URL
        if let match = matches.first {
            destination = URL(fileURLWithPath: match.path)
        } else if repositories.contains(where: { CanonicalPath.canonicalize($0.path) == CanonicalPath.canonicalize(preferred.path) }) {
            // Two different projects may share a basename. Keep the alternate path stable across retries.
            let suffix = SHA256.hash(data: Data(origin.identityKey.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
            destination = root.appendingPathComponent(name + "-" + suffix)
        } else {
            destination = preferred
        }
        let fm = FileManager.default
        if (try? fm.destinationOfSymbolicLink(atPath: destination.path)) != nil {
            throw LinuxHostSetupError.invalidPlan("A symbolic link already uses " + destination.path)
        }
        if fm.fileExists(atPath: destination.path) {
            let gitRoot = try? await GitRunner.run(args: ["rev-parse", "--show-toplevel"], at: destination.path)
            guard gitRoot.map({ CanonicalPath.canonicalize($0.trimmingCharacters(in: .whitespacesAndNewlines)) }) == CanonicalPath.canonicalize(destination.path),
                  try await GitRepositoryOrigin.detect(repoPath: destination.path) == origin else {
                throw LinuxHostSetupError.invalidPlan("Another checkout or directory already uses " + destination.path)
            }
        } else {
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
            let stage = root.appendingPathComponent(".graftty-setup-" + UUID().uuidString)
            try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? fm.removeItem(at: stage) }
            let clone = stage.appendingPathComponent("repository")
            // Limit transports even if the host has a Git URL rewrite configured.
            _ = try await executor.run(command: "/usr/bin/env", args: [
                "GIT_ALLOW_PROTOCOL=https:ssh", "GIT_TERMINAL_PROMPT=0",
                "GIT_SSH_COMMAND=ssh -o BatchMode=yes -o StrictHostKeyChecking=yes",
                "git", "-c", "core.hooksPath=/dev/null", "clone", "--", setup.origin, clone.path
            ], at: stage.path, timeout: .seconds(600))
            try Task.checkCancellation()
            try fm.moveItem(at: clone, to: destination)
        }
        for agent in TeamHookRuntime.allCases where setup.agents.contains(agent) {
            try Task.checkCancellation()
            try await install(agent)
        }
        return destination.path
    }

    nonisolated private static func ensureAgent(_ agent: TeamHookRuntime) async throws {
        let script = LinuxHostScripts.ensureAgentCLI(provider: agent, staging: FileManager.default.temporaryDirectory.path)
        _ = try await CLIRunner(terminatesOnCancellation: true).run(command: "/bin/bash", args: ["-c", script],
                                                                   at: NSHomeDirectory(), timeout: .seconds(450))
    }

    public func run(_ setup: RemoteProjectSetup, repositories: [RepoEntry],
                    register: @MainActor (String) async throws -> RemoteRepositoryInfo) async -> WorktreeManagementResponse {
        do {
            let path = try await prepare(setup, repositories: repositories)
            return .repositories([try await register(path)])
        } catch {
            return .error(code: "project-setup-failed", message: LinuxHostSetupError.message(for: error), forceAllowed: false, shortStatus: nil)
        }
    }
}
