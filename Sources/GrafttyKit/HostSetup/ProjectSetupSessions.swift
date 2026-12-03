import Foundation
import GrafttyProtocol

/// Owned by one authenticated SSH subsystem channel (or the local Mac's copy
/// operation). IDs from a different connection cannot address these files.
@MainActor
public final class ProjectSetupSessions {
    private final class Stage {
        let directory: URL
        var bundle: URL { directory.appendingPathComponent("project.bundle") }
        var checkout: URL { directory.appendingPathComponent("repository") }
        var handle: FileHandle?
        var expiry: Task<Void, Never>?
        var info: ProjectBundleInfo?
        var setup: RemoteProjectSetup?
        var received = 0
        var terminal: ProjectSetupTerminal?

        init(parent: URL) throws {
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            directory = parent.appendingPathComponent(".graftty-project-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }

        deinit {
            terminal = nil
            expiry?.cancel()
            try? handle?.close()
            try? FileManager.default.removeItem(at: directory)
        }
    }

    private var sessions: [UUID: Stage] = [:]

    public nonisolated init() {}

    private func touch(_ id: UUID, _ stage: Stage) {
        stage.expiry?.cancel()
        stage.expiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(300)) } catch { return }
            self?.sessions.removeValue(forKey: id)
        }
    }

    private func start(in parent: URL) throws -> (UUID, Stage) {
        guard sessions.count < 2 else { throw LinuxHostSetupError.invalidPlan("Finish the active project transfers and retry.") }
        let id = UUID()
        let stage = try Stage(parent: parent)
        sessions[id] = stage
        return (id, stage)
    }

    private func get(_ id: UUID) throws -> Stage {
        guard let stage = sessions[id] else { throw LinuxHostSetupError.invalidPlan("This setup session expired. Start setup again.") }
        touch(id, stage)
        return stage
    }

    public func handle(_ action: ProjectSetupAction, setup host: PairedProjectSetup, repositories: [RepoEntry],
                       register: @MainActor (String) async throws -> RemoteRepositoryInfo) async -> WorktreeManagementResponse {
        do {
            try Task.checkCancellation()
            switch action {
            case let .export(repositoryID, key):
                guard let repo = repositories.first(where: { $0.isGitTracked && $0.path == repositoryID }),
                      try await GitRepositoryOrigin.advertised(repoPath: repo.path)?.identityKey == key else {
                    throw LinuxHostSetupError.invalidPlan("The source checkout no longer matches the selected project.")
                }
                let (id, stage) = try start(in: FileManager.default.temporaryDirectory)
                do {
                    let head = try await GitRunner.capture(args: ["symbolic-ref", "--quiet", "HEAD"], at: repo.path)
                    let ref = head.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard head.exitCode == 0, ref.hasPrefix("refs/heads/") else {
                        throw LinuxHostSetupError.invalidPlan("Check out a local branch on the source before copying this project.")
                    }
                    let branch = String(ref.dropFirst("refs/heads/".count))
                    let project = LinuxHostProject(localPath: repo.path, branch: branch, directoryName: repo.displayName)
                    let commit = try await LinuxHostSetup.writeCommittedHistory(project: project, output: stage.bundle,
                                                                                 executor: LinuxHostSetupLocalRunner(localObjectsOnly: true))
                    let handle = try FileHandle(forReadingFrom: stage.bundle)
                    guard let size = Int(exactly: try handle.seekToEnd()), size > 0 else { throw invalidTransfer }
                    let info = ProjectBundleInfo(branch: branch, commit: commit, size: size)
                    stage.info = info
                    stage.handle = handle
                    touch(id, stage)
                    return .projectSetup(.exported(id, info))
                } catch { sessions[id] = nil; throw error }

            case let .read(id, offset):
                let stage = try get(id)
                guard stage.setup == nil, let handle = stage.handle, let info = stage.info,
                      (0..<info.size).contains(offset) else { throw invalidTransfer }
                try handle.seek(toOffset: UInt64(offset))
                return .projectSetup(.bytes(try handle.read(upToCount: ProjectSetupAction.chunkSize) ?? Data()))

            case .check(let request):
                guard try await host.existingCheckout(request, repositories: repositories) else { return .ok }
                return await host.run(request, repositories: repositories, importCheckout: { _ in
                    throw LinuxHostSetupError.invalidPlan("The existing checkout moved during setup. Retry to copy it again.")
                }, register: register)

            case let .receive(request, info):
                _ = try PairedProjectSetup.validatedSource(request)
                guard info.size > 0, !info.branch.hasPrefix("-"), !info.branch.isEmpty,
                      !info.branch.contains("\0"), info.branch.utf8.count <= 1024,
                      [40, 64].contains(info.commit.utf8.count), info.commit.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                    throw invalidTransfer
                }
                let (id, stage) = try start(in: host.root)
                do {
                    let space = try FileManager.default.attributesOfFileSystem(forPath: stage.directory.path)
                    if let available = space[.systemFreeSize] as? NSNumber, available.uint64Value < UInt64(info.size) {
                        throw LinuxHostSetupError.invalidPlan("The host needs more free space to receive this Git bundle.")
                    }
                    try Data().write(to: stage.bundle)
                    stage.handle = try FileHandle(forWritingTo: stage.bundle)
                    stage.setup = request
                    stage.info = info
                    touch(id, stage)
                    return .projectSetup(.started(id))
                } catch { sessions[id] = nil; throw error }

            case let .append(id, offset, bytes):
                let stage = try get(id)
                guard stage.setup != nil, let info = stage.info, let file = stage.handle, offset == stage.received,
                      !bytes.isEmpty, bytes.count <= min(ProjectSetupAction.chunkSize, info.size - offset) else { throw invalidTransfer }
                do { try file.write(contentsOf: bytes) } catch { sessions[id] = nil; throw error }
                stage.received += bytes.count
                return .ok

            case .clone(let request):
                if try await host.existingCheckout(request, repositories: repositories) {
                    return await host.run(request, repositories: repositories, register: register)
                }
                let (id, stage) = try start(in: host.root)
                do {
                    stage.terminal = try ProjectSetupTerminal(arguments: ["/usr/bin/env", "GIT_ALLOW_PROTOCOL=https:ssh",
                        "GIT_SSH_COMMAND=ssh -o BatchMode=no -o StrictHostKeyChecking=ask", "git", "-c", "core.hooksPath=/dev/null",
                        "-c", "core.askPass=", "clone", "--no-recurse-submodules", "--", request.origin, stage.checkout.path], directory: stage.directory)
                    stage.setup = request
                    touch(id, stage)
                    return .projectSetup(.started(id))
                } catch { sessions[id] = nil; throw error }

            case let .terminal(id, input, cols, rows):
                guard let terminal = try get(id).terminal else { throw invalidTransfer }
                return .projectSetup(.terminal(try terminal.exchange(input: input, cols: cols, rows: rows)))

            case .finish(let id):
                guard let stage = sessions.removeValue(forKey: id), let request = stage.setup else { throw invalidTransfer }
                stage.expiry?.cancel()
                if let terminal = stage.terminal {
                    guard terminal.exitStatus == 0 else { throw LinuxHostSetupError.invalidPlan("The interactive clone did not finish successfully.") }
                } else {
                    guard let info = stage.info, stage.received == info.size else { throw invalidTransfer }
                    try stage.handle?.close()
                    stage.handle = nil
                }
                return await host.run(request, repositories: repositories, importCheckout: { checkout in
                    if let info = stage.info {
                        try await Self.importBundle(stage.bundle, info: info, origin: request.origin, into: checkout)
                    } else {
                        try FileManager.default.moveItem(at: stage.checkout, to: checkout)
                    }
                }, register: register)

            case .close(let id):
                sessions.removeValue(forKey: id)
                return .ok
            }
        } catch {
            return .error(code: "project-setup-failed", message: LinuxHostSetupError.message(for: error), forceAllowed: false, shortStatus: nil)
        }
    }

    private var invalidTransfer: LinuxHostSetupError { .invalidPlan("Invalid or incomplete project setup transfer. Retry setup.") }

    private static func importBundle(_ bundle: URL, info: ProjectBundleInfo, origin: String, into checkout: URL) async throws {
        let runner = CLIRunner(terminatesOnCancellation: true)
        try FileManager.default.createDirectory(at: checkout, withIntermediateDirectories: false)
        @discardableResult func git(_ args: [String]) async throws -> String {
            try Task.checkCancellation()
            return try await runner.run(command: "/usr/bin/env", args: ["GIT_ALLOW_PROTOCOL=file", "GIT_LFS_SKIP_SMUDGE=1",
                "git", "-c", "core.hooksPath=/dev/null"] + args, at: checkout.path, timeout: .seconds(600)).stdout
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        try await git(["init", "--object-format=" + (info.commit.count == 64 ? "sha256" : "sha1")])
        try await git(["check-ref-format", "refs/heads/" + info.branch])
        try await git(["bundle", "verify", bundle.path])
        try await git(["fetch", "--update-head-ok", "--no-tags", "--no-recurse-submodules", "--", bundle.path,
                       "refs/heads/*:refs/heads/*", "refs/tags/*:refs/tags/*"])
        guard try await git(["rev-parse", "--verify", "refs/heads/" + info.branch]) == info.commit else {
            throw LinuxHostSetupError.invalidPlan("The Git bundle does not contain the selected branch at its expected commit.")
        }
        try await git(["symbolic-ref", "HEAD", "refs/heads/" + info.branch])
        try await git(["reset", "--hard", "HEAD"])
        try await git(["remote", "add", "origin", origin])
    }
}
