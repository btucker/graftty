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
    let root: URL
    private let executor: any CLIExecutor
    private var preparing: Set<String> = []

    init(root: URL, executor: any CLIExecutor = CLIRunner(terminatesOnCancellation: true)) {
        self.root = root
        self.executor = executor
    }

    nonisolated static func source(_ url: String) throws -> (origin: GitRepositoryOrigin, directory: String) {
        guard !url.contains(where: { $0.isWhitespace || $0.isNewline }),
              !url.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              let origin = GitRepositoryOrigin.parse(url), origin.host.utf8.first != 0x2D,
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

    private func checkout(for origin: GitRepositoryOrigin, name: String, repositories: [RepoEntry]) async throws
        -> (url: URL, needsClone: Bool) {
        @Sendable func readOrigin(_ path: String) async -> GitRepositoryOrigin? {
            // A host can rewrite the advertised URL to its own Git mirror. Both
            // the recorded and effective URLs identify this checkout for setup.
            if (try? await GitRepositoryOrigin.advertised(repoPath: path)) == origin { return origin }
            return try? await GitRepositoryOrigin.detect(repoPath: path)
        }

        let matches = try await origin.matchingCheckouts(in: repositories, using: readOrigin)
        guard matches.count <= 1 else {
            throw LinuxHostSetupError.invalidPlan("This host already has several checkouts. Choose the checkout in Add Worktree.")
        }
        let candidates: [URL]
        if let match = matches.first {
            candidates = [URL(fileURLWithPath: match.path)]
        } else {
            let suffix = SHA256.hash(data: Data(origin.identityKey.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
            candidates = [root.appendingPathComponent(name), root.appendingPathComponent(name + "-" + suffix)]
        }

        let fm = FileManager.default
        let reserved = Set(repositories.map { CanonicalPath.canonicalize($0.path) })
        var available: URL?
        for url in candidates {
            try Task.checkCancellation()
            guard (try? fm.destinationOfSymbolicLink(atPath: url.path)) == nil else { continue }
            let path = CanonicalPath.canonicalize(url.path)
            if fm.fileExists(atPath: url.path) {
                let top = try? await GitRunner.run(args: ["rev-parse", "--show-toplevel"], at: url.path, timeout: .seconds(2))
                if let top, CanonicalPath.canonicalize(top.trimmingCharacters(in: .whitespacesAndNewlines)) == path,
                   await readOrigin(url.path) == origin {
                    return (url, false)
                }
            } else if available == nil, !reserved.contains(path) {
                available = url
            }
        }
        // An interrupted, unregistered checkout may still occupy the alternate
        // path after the preferred path becomes free. Reuse it before cloning.
        guard let available else {
            throw LinuxHostSetupError.invalidPlan("Another checkout or directory already uses " + candidates.map(\.path).joined(separator: ", "))
        }
        return (available, true)
    }

    @discardableResult
    package static func validatedSource(_ setup: RemoteProjectSetup) throws -> (GitRepositoryOrigin, String) {
        let (origin, name) = try source(setup.origin)
        if let expected = setup.expectedOriginKey, origin.identityKey != expected {
            throw LinuxHostSetupError.invalidPlan("The Git URL identifies a different repository. Enter a clone URL for \(expected).")
        }
        return (origin, name)
    }

    func existingCheckout(_ setup: RemoteProjectSetup, repositories: [RepoEntry]) async throws -> Bool {
        let (origin, name) = try Self.validatedSource(setup)
        return try await !checkout(for: origin, name: name, repositories: repositories).needsClone
    }

    func prepare(_ setup: RemoteProjectSetup, repositories: [RepoEntry],
                 importCheckout: ((URL) async throws -> Void)? = nil,
                 install: (TeamHookRuntime) async throws -> Void = ensureAgent) async throws -> String {
        let (origin, name) = try Self.validatedSource(setup)
        guard preparing.insert(name).inserted else {
            throw LinuxHostSetupError.invalidPlan("Another setup is preparing this project. Retry when it finishes.")
        }
        defer { preparing.remove(name) }
        let (destination, needsClone) = try await checkout(for: origin, name: name, repositories: repositories)
        if needsClone {
            let fm = FileManager.default
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
            let stage = root.appendingPathComponent(".graftty-setup-" + UUID().uuidString)
            try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? fm.removeItem(at: stage) }
            let clone = stage.appendingPathComponent("repository")
            if let importCheckout {
                try await importCheckout(clone)
            } else {
                // Limit transports even if the host has a Git URL rewrite configured.
                _ = try await executor.run(command: "/usr/bin/env", args: [
                    "GIT_ALLOW_PROTOCOL=https:ssh", "GIT_TERMINAL_PROMPT=0",
                    "GIT_SSH_COMMAND=ssh -o BatchMode=yes -o StrictHostKeyChecking=yes",
                    "git", "-c", "core.hooksPath=/dev/null", "clone", "--", setup.origin, clone.path
                ], at: stage.path, timeout: .seconds(600))
            }
            try Task.checkCancellation()
            try fm.moveItem(at: clone, to: destination)
        }
        for agent in TeamHookRuntime.allCases where setup.agents.contains(agent) {
            try Task.checkCancellation()
            try await install(agent)
        }
        return destination.path
    }

    nonisolated static func ensureAgent(_ agent: TeamHookRuntime) async throws {
        let script = LinuxHostScripts.ensureAgentCLI(provider: agent, staging: FileManager.default.temporaryDirectory.path)
        try await ProjectSetupFailure.during(.agent, provider: agent) {
            _ = try await CLIRunner(terminatesOnCancellation: true).run(command: "/bin/bash", args: ["-c", script],
                                                                       at: NSHomeDirectory(), timeout: .seconds(450))
        }
    }

    public func run(_ setup: RemoteProjectSetup, repositories: [RepoEntry],
                    importCheckout: ((URL) async throws -> Void)? = nil,
                    register: @MainActor (String) async throws -> RemoteRepositoryInfo) async -> WorktreeManagementResponse {
        do {
            let path = try await prepare(setup, repositories: repositories, importCheckout: importCheckout)
            try Task.checkCancellation()
            return .repositories([try await register(path)])
        } catch let failure as ProjectSetupFailure {
            return failure.response
        } catch {
            return .error(code: "project-setup-failed", message: LinuxHostSetupError.message(for: error), forceAllowed: false, shortStatus: nil)
        }
    }
}

extension ProjectSetupFailure {
    static func during<T: Sendable>(_ stage: Stage, provider: TeamHookRuntime? = nil,
                                    _ operation: @Sendable () async throws -> T) async throws -> T {
        do { return try await operation() }
        catch is CancellationError { throw CancellationError() }
        catch let failure as ProjectSetupFailure { throw failure }
        catch CLIError.timedOut { throw Self(stage, provider: provider, timedOut: true) }
        catch { throw Self(stage, provider: provider) }
    }
}
