import Foundation
import GrafttyProtocol
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Owned by one authenticated SSH subsystem channel (or the local Mac's copy
/// operation). IDs from a different connection cannot address these files.
@MainActor
public final class ProjectSetupSessions {
    public static var macPluginDirectory: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Graftty/plugin-marketplaces", isDirectory: true)
    }

    private final class Stage {
        let directory: URL
        var bundle: URL { directory.appendingPathComponent("project.bundle") }
        var checkout: URL { directory.appendingPathComponent("repository") }
        var handle: FileHandle?
        var expiry: Task<Void, Never>?
        var info: ProjectBundleInfo?
        var setup: RemoteProjectSetup?
        var conversation: ConversationSnapshot?
        var branchRepository: String?
        var worktree: String?
        var generation: UUID?
        var worktreeID: UUID?
        var expectedCommit: String?
        var installed = false
        var profileInfo: ClaudeProfileInfo?
        var profileRepository: UUID?
        var environmentOrigin: String?
        var overwriteExistingSkills = false
        var size: Int? { profileInfo?.size ?? conversation?.size ?? info?.size }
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

    private let store: NativeConversationStore
    private let signingKey: Curve25519.Signing.PrivateKey?
    public nonisolated let peer: RemoteMacConnectionSummary.ID?
    private var destination: (id: UUID, branch: String, commit: String)?
    private var selection: (tree: UUID, generation: UUID?, commit: String, rows: [NativeConversation])?
    private var savedSelection: [String: SavedConversationCopies.Copy] = [:]

    public nonisolated init(peer: RemoteMacConnectionSummary.ID? = nil, signingKey: Curve25519.Signing.PrivateKey? = nil) {
        self.signingKey = signingKey
        self.peer = peer
        self.store = NativeConversationStore()
    }

    init(store: NativeConversationStore, peer: RemoteMacConnectionSummary.ID? = nil) { self.store = store; self.peer = peer; self.signingKey = .init() }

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
                       platform: (any ControlPlatform)? = nil, claudeProfileRoot: URL? = nil, pluginDirectory: URL? = nil,
                       containers: [String: PreparedDevContainer] = [:], generations: [String: UUID] = [:], admittedAt: [String: Date] = [:],
                       backupClientIdentity: (@Sendable () throws -> RemoteIdentityPublicKey)? = nil,
                       register: @MainActor (String) async throws -> RemoteRepositoryInfo) async -> WorktreeManagementResponse {
        let profileChunk = action.chunkID.flatMap { sessions[$0]?.profileInfo } != nil
        do {
            try Task.checkCancellation()
            if let id = action.chunkID, let stage = sessions[id], let path = stage.worktree,
               !repositories.contains(where: { repo in repo.worktrees.contains { tree in
                   guard tree.path == path, tree.id == stage.worktreeID else { return false }
                   guard let generation = stage.generation else { return true }
                   if generations[path] == generation { return true }
                   return generation == tree.id && stage.conversation.map { tree.conversationParents?[$0.conversation.id.lowercased()] == peer?.fingerprint && peer != nil } == true
               } }) {
                sessions[id] = nil
                throw LinuxHostSetupError.invalidPlan("This worktree is no longer available to this connection.")
            }
            switch action {
            case .claudeProfile, .exportEnvironment, .receiveEnvironment, .installEnvironment:
                let directory = pluginDirectory ?? claudeProfileRoot?.deletingLastPathComponent().appendingPathComponent("plugin-marketplaces")
                return try await projectProfile(action, repositories: repositories, root: claudeProfileRoot, pluginDirectory: directory)
            case .conversations(let operation):
                return try await conversations(operation, repositories: repositories, platform: platform, containers: containers, generations: generations, admittedAt: admittedAt, backupClientIdentity: backupClientIdentity)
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
                    let history = try await LinuxHostSetup.writeCommittedHistory(project: project, output: stage.bundle,
                                                                                  executor: LinuxHostSetupLocalRunner(localObjectsOnly: true))
                    let handle = try FileHandle(forReadingFrom: stage.bundle)
                    guard let size = Int(exactly: try handle.seekToEnd()), size > 0 else { throw invalidTransfer }
                    let info = ProjectBundleInfo(branch: branch, commit: history.commit, size: size,
                                                 shallowCommits: history.shallowCommits.isEmpty ? nil : history.shallowCommits)
                    stage.info = info
                    stage.handle = handle
                    touch(id, stage)
                    return .projectSetup(.exported(id, info))
                } catch { sessions[id] = nil; throw error }

            case let .read(id, offset):
                let stage = try get(id)
                guard stage.setup == nil, stage.branchRepository == nil, stage.expectedCommit == nil, stage.profileRepository == nil, let handle = stage.handle, let size = stage.size,
                      (0..<size).contains(offset) else { throw invalidTransfer }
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
                      LinuxHostSetup.validCommitOID(info.commit),
                      info.shallowCommits.map({ LinuxHostSetup.validShallowCommits($0, commitLength: info.commit.utf8.count) }) ?? true else {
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
                guard stage.setup != nil || stage.expectedCommit != nil || stage.branchRepository != nil || stage.profileRepository != nil, let size = stage.size, let file = stage.handle, offset == stage.received,
                      !bytes.isEmpty, bytes.count <= min(ProjectSetupAction.chunkSize, size - offset) else { throw invalidTransfer }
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
        } catch let failure as ProjectSetupFailure {
            return failure.response
        } catch {
            if profileChunk { return ProjectSetupFailure(.transfer).response }
            switch action {
            case .claudeProfile: return ProjectSetupFailure(.profile).response
            case .exportEnvironment(_, _, let provider): return ProjectSetupFailure(.export, provider: provider).response
            case .receiveEnvironment, .installEnvironment: return ProjectSetupFailure(.transfer).response
            default: break
            }
            return .error(code: "project-setup-failed", message: LinuxHostSetupError.message(for: error), forceAllowed: false, shortStatus: nil)
        }
    }

    private func projectProfile(_ operation: ProjectSetupAction, repositories: [RepoEntry], root: URL?, pluginDirectory: URL?) async throws -> WorktreeManagementResponse {
        func registered(_ path: String, _ origin: String) async throws -> RepoEntry {
            guard let repo = repositories.first(where: { $0.isGitTracked && $0.path == path }),
                  try await GitRepositoryOrigin.advertised(repoPath: path)?.identityKey == origin else { throw invalidTransfer }
            return repo
        }
        func export(_ bytes: Data, skipped: [ClaudeProfileSkippedSkill]?) throws -> WorktreeManagementResponse {
            let (id, stage) = try start(in: FileManager.default.temporaryDirectory)
            do {
                try bytes.write(to: stage.bundle, options: .withoutOverwriting)
                stage.handle = try FileHandle(forReadingFrom: stage.bundle)
                let info = ClaudeProfileInfo(size: bytes.count, sha256: RemoteSkillSnapshot.digest(bytes), skipped: skipped)
                stage.profileInfo = info
                touch(id, stage)
                if case .exportEnvironment = operation { return .projectSetup(.exportedEnvironment(id, info)) }
                return .projectSetup(.claudeProfile(id, info))
            } catch { sessions[id] = nil; throw error }
        }
        switch operation {
        case let .claudeProfile(.export(path, origin)):
            let repo = try await registered(path, origin)
            let claude = store.claude
            let caller = peer?.fingerprint
            let (bytes, skipped) = try await OffMainIO.run { () throws -> (Data, [ClaudeProfileSkippedSkill]?) in
                if let root, let selected = try RunnerClaudeProfile.selectedBytes(root: root, repository: repo.id, peer: caller) { return (selected, nil) }
                let captured = try RunnerClaudeProfile.capture(home: FileManager.default.homeDirectoryForCurrentUser, claude: claude,
                                                               workspace: URL(fileURLWithPath: path))
                return (try captured.profile.encoded(), captured.skipped.isEmpty ? nil : captured.skipped)
            }
            return try export(bytes, skipped: skipped)
        case let .exportEnvironment(path, origin, provider):
            _ = try await registered(path, origin)
            let (profile, skipped) = try await RemoteProjectEnvironment.capture(at: path, provider: provider)
            let bytes = try await OffMainIO.run { try JSONEncoder().encode(profile) }
            guard bytes.count <= RemoteProjectEnvironment.maximumBytes else { throw RemoteSkillError("The plugin profile exceeds the transfer limit.") }
            return try export(bytes, skipped: skipped)
        case let .claudeProfile(.receive(path, origin, info)), let .receiveEnvironment(path, origin, info):
            let maximum: Int
            if case .receiveEnvironment = operation {
                maximum = RemoteProjectEnvironment.maximumBytes
                guard pluginDirectory != nil, root == nil || peer != nil else { throw RemoteSkillError("This host does not accept project configuration on this connection.") }
            } else {
                maximum = RunnerClaudeProfile.maximumBytes
                guard root != nil, peer != nil else { throw RemoteSkillError("This host does not accept runner Claude profiles.") }
            }
            let repo = try await registered(path, origin)
            guard (1...maximum).contains(info.size), info.sha256.count == 64,
                  info.sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { throw invalidTransfer }
            let (id, stage) = try start(in: FileManager.default.temporaryDirectory)
            do {
                try Data().write(to: stage.bundle, options: .withoutOverwriting)
                stage.handle = try FileHandle(forWritingTo: stage.bundle)
                stage.profileInfo = info
                stage.profileRepository = repo.id
                if case .receiveEnvironment = operation {
                    stage.environmentOrigin = origin
                    stage.overwriteExistingSkills = info.overwriteExistingSkills == true
                }
                touch(id, stage)
                return .projectSetup(.started(id))
            } catch { sessions[id] = nil; throw error }
        case .installEnvironment(let id):
            guard let stage = sessions.removeValue(forKey: id), let info = stage.profileInfo,
                  let origin = stage.environmentOrigin, let destination = repositories.first(where: { $0.id == stage.profileRepository }),
                  stage.received == info.size, let pluginDirectory else { throw invalidTransfer }
            _ = try await registered(destination.path, origin)
            try stage.handle?.close()
            let file = stage.bundle
            let profile = try await OffMainIO.run {
                let bytes = try Data(contentsOf: file)
                guard bytes.count == info.size, RemoteSkillSnapshot.digest(bytes) == info.sha256 else {
                    throw RemoteSkillError("Project profile digest mismatch.")
                }
                return try JSONDecoder().decode(RemoteProjectEnvironment.self, from: bytes)
            }
            try await ProjectSetupFailure.during(.author) {
                try await RemoteProjectEnvironment.applyAuthor(profile.author, at: destination.path)
            }
            if let provider = profile.provider { try await PairedProjectSetup.ensureAgent(provider) }
            let overwrite = stage.overwriteExistingSkills || (profile.overwriteExistingSkills == true)
            var issues = try await ProjectSetupFailure.during(.skills, provider: profile.provider) {
                try await OffMainIO.run { try profile.installUserSkills(lockRoot: pluginDirectory, overwriteExistingSkills: overwrite) }
            }
            if !profile.plugins.isEmpty {
                issues += try await ProjectSetupFailure.during(.plugins, provider: profile.provider) {
                    try await profile.installPlugins(root: pluginDirectory, executor: RemoteProjectEnvironment.executor())
                }
            }
            return issues.isEmpty ? .ok : .projectSetup(.skippedPlugins(issues))
        case .claudeProfile(.install(let id)):
            guard let stage = sessions.removeValue(forKey: id), let info = stage.profileInfo,
                  stage.environmentOrigin == nil, let repo = stage.profileRepository, repositories.contains(where: { $0.id == repo }),
                  stage.received == info.size, let root, let peer else { throw invalidTransfer }
            try stage.handle?.close()
            let file = stage.bundle
            try await PairedProjectSetup.ensureAgent(.claude)
            try await OffMainIO.run {
                let bytes = try Data(contentsOf: file)
                guard bytes.count == info.size, RemoteSkillSnapshot.digest(bytes) == info.sha256 else {
                    throw RemoteSkillError("Claude profile digest mismatch.")
                }
                try RunnerClaudeProfile.decode(bytes).activate(root: root, repository: repo, peer: peer.fingerprint)
            }
            return .ok
        default: throw invalidTransfer
        }
    }

    private var invalidTransfer: LinuxHostSetupError { .invalidPlan("Invalid or incomplete project setup transfer. Retry setup.") }

    private static func importBundle(_ bundle: URL, info: ProjectBundleInfo, origin: String, into checkout: URL) async throws {
        let runner = CLIRunner(terminatesOnCancellation: true)
        try FileManager.default.createDirectory(at: checkout, withIntermediateDirectories: false)
        @discardableResult func git(_ args: [String]) async throws -> String {
            try Task.checkCancellation()
            return try await runner.run(command: "/usr/bin/env", args: ["GIT_ALLOW_PROTOCOL=file", "GIT_LFS_SKIP_SMUDGE=1", "git"]
                + GitRunner.arguments(args), at: checkout.path, timeout: .seconds(600)).stdout
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        try await git(["init", "--object-format=" + (info.commit.count == 64 ? "sha256" : "sha1")])
        if let shallow = info.shallowCommits, !shallow.isEmpty {
            try Data((shallow.joined(separator: "\n") + "\n").utf8).write(to: checkout.appendingPathComponent(".git/shallow"), options: .atomic)
        }
        try await git(["check-ref-format", "refs/heads/" + info.branch])
        try await git(["bundle", "verify", bundle.path])
        // A detached repack can still be rewriting packs when the staged
        // checkout is moved or its recipient starts verifying the objects.
        try await git(["fetch", "--no-auto-maintenance", "--update-head-ok", "--no-tags", "--no-recurse-submodules", "--", bundle.path,
                       "refs/heads/*:refs/heads/*", "refs/tags/*:refs/tags/*"])
        guard try await git(["rev-parse", "--verify", "refs/heads/" + info.branch]) == info.commit else {
            throw LinuxHostSetupError.invalidPlan("The Git bundle does not contain the selected branch at its expected commit.")
        }
        try await git(["symbolic-ref", "HEAD", "refs/heads/" + info.branch])
        try await git(["reset", "--hard", "HEAD"])
        try await git(["remote", "add", "origin", origin])
    }
}

extension ProjectSetupSessions {
    private func conversations(_ operation: ConversationTransferAction, repositories: [RepoEntry],
                               platform: (any ControlPlatform)?, containers: [String: PreparedDevContainer], generations: [String: UUID], admittedAt: [String: Date],
                               backupClientIdentity: (@Sendable () throws -> RemoteIdentityPublicKey)?) async throws -> WorktreeManagementResponse {
        func tree(_ path: String) throws -> WorktreeEntry {
            guard let tree = repositories.lazy.filter(\.isGitTracked).compactMap({ $0.worktrees.first { $0.path == path } }).first,
                  tree.state.hasOnDiskWorktree else { throw LinuxHostSetupError.invalidPlan("Select a registered worktree on this host.") }
            return tree
        }
        func head(_ path: String) async throws -> String {
            try await GitRunner.run(args: ["rev-parse", "--verify", "HEAD^{commit}"], at: path).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func requireHead(_ path: String, _ commit: String) async throws {
            guard try await head(path) == commit else { throw LinuxHostSetupError.invalidPlan("The checkout is at a different commit. Synchronize the selected branch and retry.") }
        }
        func reply(_ value: ConversationTransferReply) -> WorktreeManagementResponse { .projectSetup(.conversations(value)) }

        func nativeStore(_ path: String) throws -> NativeConversationStore {
            guard let environment = containers[path] else { return store }
            guard let profile = environment.agentSkillHome else {
                throw LinuxHostSetupError.invalidPlan("This Dev Container has no mounted native agent profile.")
            }
            let home = URL(fileURLWithPath: profile)
            return NativeConversationStore(codex: home.appendingPathComponent(".codex"), claude: home.appendingPathComponent(".claude"),
                                           replicas: store.replicas, mountedWorkspace: path)
        }
        func excludedRoots(_ path: String) -> [String] {
            // Independent container homes can expose the same /workspace path.
            if containers[path] != nil { return [] }
            return (platform?.state.repos ?? repositories).flatMap(\.worktrees).map(\.path).filter { $0 != path }
        }
        if case let .export(path, conversation, nil, fromOffset, prefixSHA256) = operation, let copy = savedSelection[conversation.lowercased()] {
            let current = try tree(path)
            guard let selection, selection.tree == current.id,
                  current.conversationDestinations?[conversation.lowercased()] == copy.receipt.source.sourceWorktreeID,
                  current.conversationWriterHosts?[conversation.lowercased()] == copy.receipt.peerFingerprint else { throw invalidTransfer }
            let (id, stage) = try start(in: FileManager.default.temporaryDirectory)
            do {
                let url = stage.bundle
                let (snapshot, matchedOffset) = try await OffMainIO.run { [store] in
                    let (snapshot, bytes) = try copy.capture()
                    try bytes.write(to: url)
                    let matched = Self.verifiedSuffixOffset(
                        fromOffset: fromOffset,
                        prefixSHA256: prefixSHA256,
                        in: bytes,
                        store: store
                    )
                    return (snapshot, matched)
                }
                stage.worktree = path
                stage.worktreeID = current.id
                stage.conversation = snapshot
                stage.handle = try FileHandle(forReadingFrom: url)
                touch(id, stage)
                if let matchedOffset {
                    return reply(.exportedSuffix(id, snapshot, fromOffset: matchedOffset))
                }
                return reply(.exported(id, snapshot))
            } catch { sessions[id] = nil; throw error }
        }
        func localPublicKey() throws -> RemoteIdentityPublicKey {
            guard let signingKey else { throw LinuxHostSetupError.invalidPlan("This host cannot authenticate a writer handoff. Check its pairing identity.") }
            return try RemoteIdentityPublicKey(rawRepresentation: signingKey.publicKey.rawRepresentation)
        }
        func capture(
            _ path: String,
            conversation: String,
            target: (id: UUID, key: RemoteIdentityPublicKey)?,
            fromOffset: Int? = nil,
            prefixSHA256: String? = nil
        ) async throws -> WorktreeManagementResponse {
            let worktree = try tree(path)
            guard let selection, selection.tree == worktree.id, selection.generation.map({ generations[path] == $0 || ($0 == worktree.id && worktree.conversationParents?[conversation.lowercased()] == peer?.fingerprint && peer != nil) }) ?? true, let row = selection.rows.first(where: { $0.id == conversation }) else {
                throw LinuxHostSetupError.invalidPlan("Refresh the conversations for this worktree.")
            }
            let backupKey: RemoteIdentityPublicKey?
            if let target {
                let localKey = try localPublicKey()
                guard selection.generation == nil, savedSelection.isEmpty, target.key != localKey else {
                    throw LinuxHostSetupError.invalidPlan("A writer handoff requires selecting two distinct hosts.")
                }
                if let backupClientIdentity {
                    backupKey = try await OffMainIO.run { try backupClientIdentity() }
                } else { backupKey = localKey }
            } else { backupKey = nil }
            try await requireHead(path, selection.commit)
            let adapter = try nativeStore(path)
            let nativePath = containers[path]?.remoteWorkspaceFolder ?? path
            let excluded = excludedRoots(path)
            var captured = try await OffMainIO.run { try adapter.snapshot(row, path: nativePath, resumeIssue: nil, excluding: excluded) }
            var grantedEpoch: UInt64?
            if let target, captured.0.resumeIssue == nil {
                do {
                    guard let platform else { throw LinuxHostSetupError.invalidPlan("Source writer control is unavailable.") }
                    try await ConversationHandoff.relinquish(row, path: path, destination: target.id, platform: platform, destinationKey: target.key, container: containers[path])
                    grantedEpoch = platform.state.worktree(forPath: path)?.conversationEpochs?[row.id.lowercased()]
                    try await requireHead(path, selection.commit)
                } catch {
                    let issue = error.localizedDescription
                    captured = try await OffMainIO.run { try adapter.snapshot(row, path: nativePath, resumeIssue: issue, excluding: excluded) }
                }
                if captured.0.resumeIssue == nil {
                    captured = try await OffMainIO.run { try adapter.snapshot(row, path: nativePath, destinationID: target.id, resumeIssue: nil, excluding: excluded) }
                }
            }
            let (id, stage) = try start(in: FileManager.default.temporaryDirectory)
            do {
                var snapshot = captured.0
                let data = captured.1
                let current = platform?.state.worktree(forPath: path) ?? worktree
                guard current.id == worktree.id else { throw invalidTransfer }
                snapshot.sourceWorktreeID = worktree.id
                snapshot.sourceCommit = selection.commit
                snapshot.destinationPublicKey = target?.key
                snapshot.backupClientKey = backupKey
                snapshot.containerConfigurationDigest = containers[path]?.configurationDigest
                if let target, snapshot.destinationID != nil {
                    let session = row.id.lowercased()
                    guard let grantedEpoch, current.conversationEpochs?[session] == grantedEpoch,
                          current.conversationDestinations?[session] == target.id,
                          current.conversationWriterHosts?[session] == .init(of: target.key),
                          !current.agents.contains(where: {
                              $0.provider == row.provider && $0.providerSessionID?.lowercased() == row.sessionID?.lowercased()
                                  && [.running, .starting, .waiting, .closing].contains($0.status)
                          }) else { throw invalidTransfer }
                    snapshot.writerActive = false
                    snapshot.handoffEpoch = grantedEpoch
                } else {
                    snapshot.writerActive = await ConversationHandoff.writerActivity(row, tree: current, platform: platform, container: containers[path])
                }
                if let signingKey { try snapshot.sign(using: signingKey) }
                let bundle = stage.bundle
                let matchedOffset = try await OffMainIO.run {
                    try data.write(to: bundle)
                    return Self.verifiedSuffixOffset(
                        fromOffset: fromOffset,
                        prefixSHA256: prefixSHA256,
                        in: data,
                        store: adapter
                    )
                }
                stage.conversation = snapshot
                stage.worktree = path
                stage.worktreeID = worktree.id
                stage.generation = selection.generation
                stage.handle = try FileHandle(forReadingFrom: bundle)
                touch(id, stage)
                if let matchedOffset {
                    return reply(.exportedSuffix(id, snapshot, fromOffset: matchedOffset))
                }
                return reply(.exported(id, snapshot))
            } catch { sessions[id] = nil; throw error }
        }
        switch operation {
        case .waitForBackup:
            try await Task.sleep(for: .seconds(60))
            return .ok
        case .delegations:
            guard let peer else { return reply(.delegations([])) }
            return reply(.delegations(repositories.flatMap(\.worktrees).filter { $0.conversationParents?.values.contains(peer.fingerprint) == true }
                .map { .init(generation: $0.id, path: $0.path) }))
        case let .worktrees(repository, origin):
            guard let repo = repositories.first(where: { $0.path == repository && $0.isGitTracked }),
                  try await GitRepositoryOrigin.advertised(repoPath: repo.path)?.identityKey == origin else {
                throw LinuxHostSetupError.invalidPlan("The selected source project changed.")
            }
            let choices = await OffMainIO.run {
                repo.worktrees.filter(\.state.hasOnDiskWorktree).flatMap { tree -> [ConversationWorktree] in
                    let live = ConversationWorktree(path: tree.path, branch: tree.branch, worktreeID: tree.id)
                    guard (try? SavedConversationCopies().copies(for: tree).isEmpty) == false else { return [live] }
                    return [live, .init(path: tree.path, branch: tree.branch, worktreeID: tree.id, isParentCopy: true)]
                }
            }
            return reply(.worktrees(choices))
        case .selectedInventory(let selected):
            let current = try tree(selected.path)
            let ref = try await GitRunner.run(args: ["symbolic-ref", "--quiet", "HEAD"], at: selected.path)
            guard current.id == selected.worktreeID, current.branch == selected.branch,
                  ref.trimmingCharacters(in: .whitespacesAndNewlines) == "refs/heads/" + selected.branch else {
                throw LinuxHostSetupError.invalidPlan("The selected worktree changed. Reopen the worktree picker.")
            }
            if selected.isParentCopy {
                let commit = try await head(current.path)
                savedSelection = try await OffMainIO.run { try SavedConversationCopies().copies(for: current) }
                guard !savedSelection.isEmpty else { throw LinuxHostSetupError.invalidPlan("No parent copies remain for this worktree.") }
                let rows = savedSelection.values.map(\.row).sorted { $0.id < $1.id }
                selection = (current.id, nil, commit, rows)
                return reply(.inventory(commit: commit, rows: rows))
            }
            return try await conversations(.inventory(path: current.path), repositories: repositories, platform: platform,
                                           containers: containers, generations: generations, admittedAt: admittedAt, backupClientIdentity: backupClientIdentity)
        case let .inventory(path, generation):
            savedSelection = [:]
            let worktree = try tree(path)
            var authorizedSessions: Set<String>?
            if let generation, generations[path] != generation {
                guard generation == worktree.id, let peer else { throw invalidTransfer }
                let parents = worktree.conversationParents ?? [:]
                let keys = Set(parents.filter { $0.value == peer.fingerprint }.keys)
                guard !keys.isEmpty else { throw invalidTransfer }
                authorizedSessions = keys
            }
            let commit = try await head(path)
            let rows: [NativeConversation]
            do {
                let adapter = try nativeStore(path)
                let providerPath = containers[path]?.remoteWorkspaceFolder ?? path
                let excluded = excludedRoots(path)
                let cutoff = admittedAt[path]
                let scan = authorizedSessions == nil && (generations[path] == nil || cutoff != nil)
                rows = try await OffMainIO.run { try adapter.discover(worktree, nativePath: providerPath, excluding: excluded, unboundSince: cutoff, allowUnbound: scan) }
            } catch {
                let retained = NativeConversationStore.inventory(worktree)
                rows = retained + [TeamHookRuntime.codex, .claude].map { runtime in
                    NativeConversation(provider: runtime, sessionID: nil, assignmentID: nil, name: runtime.displayName + " history discovery",
                                       issue: "Could not finish inspecting native histories. " + error.localizedDescription)
                }
            }
            let scoped = authorizedSessions.map { keys in rows.filter { keys.contains($0.id.lowercased()) } } ?? rows
            selection = (worktree.id, generation, commit, scoped)
            return reply(.inventory(commit: commit, rows: scoped))
        case let .branch(repository, name, commit):
            guard repositories.contains(where: { $0.isGitTracked && $0.path == repository }) else { throw invalidTransfer }
            _ = try await GitRunner.run(args: ["check-ref-format", "refs/heads/" + name], at: repository)
            let current = try await GitRunner.capture(args: ["rev-parse", "--verify", "refs/heads/" + name], at: repository)
            return current.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == commit ? .ok : reply(.pending("Copy branch"))
        case .exportBranch(let path):
            let worktree = try tree(path)
            guard selection?.tree == worktree.id else { throw invalidTransfer }
            let (id, stage) = try start(in: FileManager.default.temporaryDirectory)
            do {
                let history = try await LinuxHostSetup.writeCommittedHistory(
                    project: .init(localPath: path, branch: worktree.branch, directoryName: worktree.branch), output: stage.bundle,
                    executor: LinuxHostSetupLocalRunner(localObjectsOnly: true), selectedBranchOnly: true)
                guard history.commit == selection?.commit else { throw LinuxHostSetupError.invalidPlan("The source branch changed. Retry the migration.") }
                let file = try FileHandle(forReadingFrom: stage.bundle)
                guard let size = Int(exactly: try file.seekToEnd()), size > 0 else { throw invalidTransfer }
                let info = ProjectBundleInfo(branch: worktree.branch, commit: history.commit, size: size,
                                             shallowCommits: history.shallowCommits.isEmpty ? nil : history.shallowCommits)
                stage.handle = file
                stage.info = info
                stage.worktree = path
                stage.worktreeID = worktree.id
                touch(id, stage)
                return .projectSetup(.exported(id, info))
            } catch { sessions[id] = nil; throw error }
        case let .receiveBranch(repository, info):
            guard repositories.contains(where: { $0.isGitTracked && $0.path == repository }), info.size > 0,
                  LinuxHostSetup.validCommitOID(info.commit),
                  info.shallowCommits.map({ LinuxHostSetup.validShallowCommits($0, commitLength: info.commit.utf8.count) }) ?? true else { throw invalidTransfer }
            _ = try await GitRunner.run(args: ["check-ref-format", "refs/heads/" + info.branch], at: repository)
            let (id, stage) = try start(in: FileManager.default.temporaryDirectory)
            do {
                try Data().write(to: stage.bundle)
                stage.handle = try FileHandle(forWritingTo: stage.bundle)
                stage.info = info
                stage.branchRepository = repository
                touch(id, stage)
                return .projectSetup(.started(id))
            } catch { sessions[id] = nil; throw error }
        case .finishBranch(let id):
            let stage = try get(id)
            guard let repo = stage.branchRepository, repositories.contains(where: { $0.isGitTracked && $0.path == repo }),
                  let info = stage.info, stage.received == info.size else { throw invalidTransfer }
            try stage.handle?.close()
            stage.handle = nil
            let ref = "refs/heads/" + info.branch
            let listed = try await GitRunner.run(args: ["bundle", "list-heads", stage.bundle.path, ref], at: repo)
            guard listed.trimmingCharacters(in: .whitespacesAndNewlines) == info.commit + " " + ref else { throw invalidTransfer }
            let mounted = try await GitWorktreeDiscovery.discover(repoPath: repo).first { !$0.isPrunable && $0.branch == info.branch }
            let runner = CLIRunner(terminatesOnCancellation: true)
            @discardableResult func git(_ args: [String], at path: String) async throws -> String {
                try await GitRunner.isolatedRunner(runner, for: args, at: path).run(command: "/usr/bin/env", args: ["GIT_ALLOW_PROTOCOL=file", "GIT_NO_LAZY_FETCH=1",
                    "GIT_LFS_SKIP_SMUDGE=1", "GIT_TERMINAL_PROMPT=0", "git"]
                    + GitRunner.arguments(["-c", "submodule.recurse=false"] + GitIsolation.ignoringSubmoduleFiles(args, at: path)),
                    at: path, timeout: .seconds(600)).stdout
            }
            func fetchFromBundle(refspec: String) async throws {
                let fetch = ["fetch", "--no-auto-maintenance", "--no-tags", "--no-write-fetch-head", "--no-recurse-submodules", "--", stage.bundle.path, refspec]
                do {
                    try await git(fetch, at: repo)
                } catch {
                    guard let incoming = info.shallowCommits, !incoming.isEmpty else { throw error }
                    let commonDir = try await git(["rev-parse", "--path-format=absolute", "--git-common-dir"], at: repo)
                        .trimmingCharacters(in: .newlines)
                    let shallowPath = try await git(["rev-parse", "--path-format=absolute", "--git-path", "shallow"], at: repo)
                        .trimmingCharacters(in: .newlines)
                    let shallowURL = URL(fileURLWithPath: shallowPath)
                    let lock = try ExclusiveFileLock(url: URL(fileURLWithPath: commonDir).appendingPathComponent("graftty-shallow.lock"))
                    defer { withExtendedLifetime(lock) {} }
                    let previousData = try? Data(contentsOf: shallowURL)
                    let existing = previousData
                        .flatMap { String(data: $0, encoding: .utf8) }?
                        .split(whereSeparator: \.isNewline)
                        .map { $0.trimmingCharacters(in: .whitespaces) }
                        .filter { !$0.isEmpty } ?? []
                    var needed: [String] = []
                    for oid in incoming where !existing.contains(oid) {
                        let parentsProbe = try await GitRunner.capture(args: ["log", "-1", "--format=%P", oid], at: repo, timeout: .seconds(15), using: runner)
                        if parentsProbe.exitCode != 0 {
                            needed.append(oid)
                            continue
                        }
                        let parents = parentsProbe.stdout.split(whereSeparator: { $0.isWhitespace }).map(String.init)
                        var missingParent = false
                        for parent in parents {
                            let parentProbe = try await GitRunner.capture(args: ["cat-file", "-e", "\(parent)^{commit}"], at: repo, timeout: .seconds(15), using: runner)
                            if parentProbe.exitCode != 0 {
                                missingParent = true
                                break
                            }
                        }
                        if missingParent { needed.append(oid) }
                    }
                    guard !needed.isEmpty else { throw error }
                    let merged = Array(Set(existing + needed)).sorted()
                    try Data((merged.joined(separator: "\n") + "\n").utf8).write(to: shallowURL, options: .atomic)
                    do {
                        try await git(fetch, at: repo)
                    } catch {
                        if let previousData {
                            try? previousData.write(to: shallowURL, options: .atomic)
                        } else {
                            try? FileManager.default.removeItem(at: shallowURL)
                        }
                        throw error
                    }
                }
            }
            if let mounted {
                // Git returns the physical checkout path even when Graftty registered its filesystem alias.
                let physical = CanonicalPath.canonicalize(mounted.path)
                guard let registered = repositories.first(where: { $0.path == repo })?.worktrees.first(where: {
                    $0.state.hasOnDiskWorktree && $0.branch == info.branch && CanonicalPath.canonicalize($0.path) == physical
                }) else { throw LinuxHostSetupError.invalidPlan("The destination branch is mounted outside the selected project.") }
                // Download objects without updating a branch. The mounted checkout can then fast-forward normally.
                try await fetchFromBundle(refspec: ref)
                guard try await git(["status", "--porcelain=v1", "--untracked-files=normal"], at: registered.path).isEmpty,
                      try await git(["symbolic-ref", "--quiet", "HEAD"], at: registered.path).trimmingCharacters(in: .whitespacesAndNewlines) == ref else {
                    throw LinuxHostSetupError.invalidPlan("Commit or stash the destination worktree changes before moving this branch.")
                }
                try await git(["merge", "--ff-only", "--no-autostash", "--no-edit", info.commit], at: registered.path)
            } else {
                // Git rejects divergent updates and a branch concurrently checked out in another worktree.
                try await fetchFromBundle(refspec: ref + ":" + ref)
            }
            sessions[id] = nil
            return .ok
        case let .destination(path, branch, commit):
            let worktree = try tree(path)
            try await requireHead(path, commit)
            let ref = try await GitRunner.run(args: ["symbolic-ref", "--quiet", "HEAD"], at: path)
            guard ref.trimmingCharacters(in: .whitespacesAndNewlines) == "refs/heads/" + branch else {
                throw LinuxHostSetupError.invalidPlan("The destination changed branches. Select its checkout again.")
            }
            destination = (worktree.id, branch, commit)
            return reply(.target(worktree.id, try localPublicKey()))
        case let .export(path, conversation, destinationID, fromOffset, prefixSHA256):
            guard destinationID == nil else { throw LinuxHostSetupError.invalidPlan("Update the source and destination to use a signed writer handoff.") }
            return try await capture(path, conversation: conversation, target: nil, fromOffset: fromOffset, prefixSHA256: prefixSHA256)
        case let .handoff(path, conversation, destinationID, key, fromOffset, prefixSHA256):
            return try await capture(path, conversation: conversation, target: (destinationID, key), fromOffset: fromOffset, prefixSHA256: prefixSHA256)
        case let .receive(path, commit, snapshot, fromOffset, prefixSHA256):
            let worktree = try tree(path)
            guard destination?.id == worktree.id, destination?.commit == commit, (1...2).contains(snapshot.version), snapshot.size > 0, snapshot.size <= NativeConversationStore.limit else { throw invalidTransfer }
            try await requireHead(path, commit)
            let baseBytes: Data?
            if let fromOffset, let prefixSHA256, fromOffset > 0, fromOffset <= snapshot.size {
                baseBytes = try await OffMainIO.run { [store] in
                    try store.archiveByPrefix(conversation: snapshot.conversation, at: path, offset: fromOffset, prefixSHA256: prefixSHA256)
                }
            } else {
                baseBytes = nil
            }
            let (id, stage) = try start(in: FileManager.default.temporaryDirectory)
            do {
                if let baseBytes {
                    try baseBytes.write(to: stage.bundle)
                    let handle = try FileHandle(forUpdating: stage.bundle)
                    try handle.seekToEnd()
                    stage.handle = handle
                    stage.received = baseBytes.count
                } else {
                    try Data().write(to: stage.bundle)
                    stage.handle = try FileHandle(forWritingTo: stage.bundle)
                }
                stage.worktreeID = worktree.id
                stage.expectedCommit = commit
                stage.worktree = path
                stage.conversation = snapshot
                touch(id, stage)
                if let baseBytes {
                    return reply(.receivingSuffix(id, fromOffset: baseBytes.count))
                }
                return .projectSetup(.started(id))
            } catch { sessions[id] = nil; throw error }
        case .install(let id):
            let stage = try get(id)
            guard let snapshot = stage.conversation, let path = stage.worktree, stage.expectedCommit != nil,
                  stage.received == snapshot.size else { throw invalidTransfer }
            _ = try tree(path)
            try stage.handle?.close()
            stage.handle = nil
            let url = stage.bundle
            try await OffMainIO.run { [store] in try store.receive(Data(contentsOf: url), snapshot: snapshot, at: path) }
            stage.installed = true
            if let digest = snapshot.containerConfigurationDigest, digest != containers[path]?.configurationDigest {
                return reply(.pending("Prepare the matching Dev Container configuration before handing off this writer."))
            }
            return reply(.copied)
        case let .acceptHandoff(id, final):
            let stage = try get(id)
            let localKey = try localPublicKey()
            guard stage.installed, let initial = stage.conversation, let path = stage.worktree,
                  let destination, destination.id == (try tree(path)).id,
                  let signedBy = final.verifiedParent, signedBy == initial.verifiedParent,
                  final.resumeIssue != nil || final.writerGrant(to: localKey, worktree: destination.id, commit: destination.commit) != nil,
                  final.conversation == initial.conversation, final.size == initial.size, final.version == initial.version,
                  final.sourceWorktreeID == initial.sourceWorktreeID, final.sourcePath == initial.sourcePath,
                  final.sha256 == initial.sha256, final.containerConfigurationDigest == initial.containerConfigurationDigest else { throw invalidTransfer }
            stage.conversation = final
            return .ok
        case .resume(let id):
            let stage = try get(id)
            guard stage.installed, let snapshot = stage.conversation, let path = stage.worktree,
                  let commit = stage.expectedCommit, let platform else { throw invalidTransfer }
            guard let destination, destination.id == (try tree(path)).id, snapshot.destinationID == destination.id else { throw invalidTransfer }
            let ref = try await GitRunner.run(args: ["symbolic-ref", "--quiet", "HEAD"], at: path)
            guard ref.trimmingCharacters(in: .whitespacesAndNewlines) == "refs/heads/" + destination.branch,
                  snapshot.containerConfigurationDigest.map({ containers[path]?.configurationDigest == $0 }) ?? true else { throw invalidTransfer }
            try await requireHead(path, commit)
            let result = try await ConversationHandoff.resume(snapshot, path: path, platform: platform, store: nativeStore(path),
                nativePath: containers[path]?.remoteWorkspaceFolder ?? path, destinationKey: try localPublicKey(), commit: commit)
            return reply(result)
        }
    }

    private nonisolated static func verifiedSuffixOffset(
        fromOffset: Int?,
        prefixSHA256: String?,
        in data: Data,
        store: NativeConversationStore
    ) -> Int? {
        guard let offset = fromOffset,
              let expectedSHA = prefixSHA256,
              offset > 0,
              offset <= data.count else {
            return nil
        }
        let prefix = data.prefix(offset)
        guard NativeConversationStore.digest(prefix) == expectedSHA,
              (try? store.suffix(after: prefix, in: data)) != nil else {
            return nil
        }
        return offset
    }
}

private extension ProjectSetupAction {
    var chunkID: UUID? {
        switch self {
        case .read(let id, _), .append(let id, _, _), .conversations(.install(let id)), .conversations(.acceptHandoff(let id, _)), .conversations(.resume(let id)): id
        default: nil
        }
    }
}
