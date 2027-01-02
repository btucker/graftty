import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyKit

@MainActor
struct ProjectSetupTransferTests {
    @Test("@spec REMOTE-13.78: When the user copies a project to a paired host, setup shall transfer committed local branches and tags over the paired connection and register the checkout without contacting its origin.")
    func copiesPrivateRepository() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("source")
        try fm.createDirectory(at: source, withIntermediateDirectories: true)
        func git(_ args: [String], at path: URL) async throws -> String {
            try await GitRunner.run(args: args, at: path.path).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let origin = "https://gitlab.example.invalid/team/private.git"
        _ = try await git(["init", "-b", "main"], at: source)
        _ = try await git(["remote", "add", "origin", "https://user:fixture@gitlab.example.invalid/team/private.git"], at: source)
        _ = try await git(["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "--allow-empty", "-m", "initial"], at: source)
        _ = try await git(["tag", "v1"], at: source)
        _ = try await git(["switch", "-c", "unpublished"], at: source)
        _ = try await git(["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "--allow-empty", "-m", "local"], at: source)
        try Data("local only".utf8).write(to: source.appendingPathComponent("untracked"))
        let expected = try await git(["rev-parse", "HEAD"], at: source)
        let sourceSessions = ProjectSetupSessions()
        let receiver = ProjectSetupSessions()
        let setup = PairedProjectSetup(root: root.appendingPathComponent("projects"), executor: FakeCLIExecutor())
        let entry = RepoEntry(path: source.path, displayName: "Private", worktrees: [])
        let request = RemoteProjectSetup(origin: origin, agents: [], expectedOriginKey: GitRepositoryOrigin.parse(origin)?.identityKey)
        let response = try await ProjectHistoryCopy.run(repositoryID: source.path, sourceName: "Mac", setup: request, openSource: {
            { request in
                guard case .projectSetup(let action) = request else { throw CancellationError() }
                return await sourceSessions.handle(action, setup: setup, repositories: [entry]) { _ in throw CancellationError() }
            }
        }, destination: { action in
            await receiver.handle(action, setup: setup, repositories: []) { path in
                .init(id: path, displayName: "Private", origin: nil, defaultBranchStatus: nil, branches: [])
            }
        })
        guard case .repositories(let repos) = response else { Issue.record("Copy failed: \(response)"); return }
        let checkout = URL(fileURLWithPath: try #require(repos.first?.id))
        #expect(try await git(["rev-parse", "HEAD"], at: checkout) == expected)
        #expect(try await git(["branch", "--show-current"], at: checkout) == "unpublished")
        #expect(try await git(["rev-parse", "main"], at: checkout) == git(["rev-parse", "v1"], at: source))
        #expect(try await git(["remote", "get-url", "origin"], at: checkout) == origin)
        #expect(!fm.fileExists(atPath: checkout.appendingPathComponent("untracked").path))
    }

    @Test("@spec REMOTE-13.86: When copying a shallow repository or moving a branch from a shallow repository, the application shall preserve its shallow history boundaries without contacting origin, keep non-shallow destinations non-shallow when ancestor commits already exist, and tolerate an empty shallow file.")
    func copiesShallowRepositoryAndMovesShallowBranch() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let upstream = root.appendingPathComponent("upstream")
        try fm.createDirectory(at: upstream, withIntermediateDirectories: true)
        @discardableResult func git(_ args: [String], at path: URL) async throws -> String {
            try await GitRunner.run(args: ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                                           "-c", "commit.gpgsign=false"] + args, at: path.path)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        try await git(["init", "-b", "main"], at: upstream)
        var commits: [String] = []
        for index in 0..<4 {
            try Data("commit-\(index)\n".utf8).write(to: upstream.appendingPathComponent("file.txt"))
            try await git(["add", "file.txt"], at: upstream)
            try await git(["commit", "-m", "c\(index)"], at: upstream)
            commits.append(try await git(["rev-parse", "HEAD"], at: upstream))
        }
        try await git(["tag", "v1"], at: upstream)

        // 1. Shallow clone with a local unpushed commit on a feature branch.
        let shallow = root.appendingPathComponent("shallow")
        try await git(["clone", "--depth=1", upstream.absoluteString, shallow.path], at: root)
        let origin = "https://gitlab.example.invalid/team/shallow.git"
        try await git(["remote", "set-url", "origin", origin], at: shallow)
        try await git(["switch", "-c", "feature"], at: shallow)
        try Data("local-feature\n".utf8).write(to: shallow.appendingPathComponent("file.txt"))
        try await git(["commit", "-am", "local feature"], at: shallow)
        let expected = try await git(["rev-parse", "HEAD"], at: shallow)
        let originKey = try #require(GitRepositoryOrigin.parse(origin)).identityKey

        let sourceSessions = ProjectSetupSessions()
        let receiver = ProjectSetupSessions()
        let setup = PairedProjectSetup(root: root.appendingPathComponent("copied"), executor: FakeCLIExecutor())
        let entry = RepoEntry(path: shallow.path, displayName: "Shallow", worktrees: [])
        let request = RemoteProjectSetup(origin: origin, agents: [], expectedOriginKey: originKey)
        let copyReply = try await ProjectHistoryCopy.run(repositoryID: shallow.path, sourceName: "Mac", setup: request, openSource: {
            { req in
                guard case .projectSetup(let action) = req else { throw CancellationError() }
                return await sourceSessions.handle(action, setup: setup, repositories: [entry]) { _ in throw CancellationError() }
            }
        }, destination: { action in
            await receiver.handle(action, setup: setup, repositories: []) { path in
                .init(id: path, displayName: "Shallow", origin: nil, defaultBranchStatus: nil, branches: [])
            }
        })
        guard case .repositories(let repos) = copyReply else { Issue.record("Shallow copy failed: \(copyReply)"); return }
        let copiedCheckout = URL(fileURLWithPath: try #require(repos.first?.id))
        #expect(try await git(["rev-parse", "HEAD"], at: copiedCheckout) == expected)
        #expect(try await git(["branch", "--show-current"], at: copiedCheckout) == "feature")
        #expect(try await git(["tag", "--list"], at: copiedCheckout).contains("v1"))
        _ = try await git(["fsck", "--full"], at: copiedCheckout)

        // 2. Empty `.git/shallow` file on a full repository should not fail import or mark destination shallow.
        let emptyShallow = root.appendingPathComponent("empty-shallow")
        try await git(["clone", upstream.absoluteString, emptyShallow.path], at: root)
        try await git(["remote", "set-url", "origin", origin], at: emptyShallow)
        try Data().write(to: emptyShallow.appendingPathComponent(".git/shallow"))
        let emptySourceSessions = ProjectSetupSessions()
        let emptyReceiver = ProjectSetupSessions()
        let emptySetup = PairedProjectSetup(root: root.appendingPathComponent("copied-empty"), executor: FakeCLIExecutor())
        let emptyEntry = RepoEntry(path: emptyShallow.path, displayName: "EmptyShallow", worktrees: [])
        let emptyReply = try await ProjectHistoryCopy.run(repositoryID: emptyShallow.path, sourceName: "Mac", setup: request, openSource: {
            { req in
                guard case .projectSetup(let action) = req else { throw CancellationError() }
                return await emptySourceSessions.handle(action, setup: emptySetup, repositories: [emptyEntry]) { _ in throw CancellationError() }
            }
        }, destination: { action in
            await emptyReceiver.handle(action, setup: emptySetup, repositories: []) { path in
                .init(id: path, displayName: "EmptyShallow", origin: nil, defaultBranchStatus: nil, branches: [])
            }
        })
        guard case .repositories(let emptyRepos) = emptyReply else { Issue.record("Empty shallow copy failed: \(emptyReply)"); return }
        let emptyCheckout = URL(fileURLWithPath: try #require(emptyRepos.first?.id))
        #expect(try await git(["rev-parse", "--is-shallow-repository"], at: emptyCheckout) == "false")

        // 3. Moving a branch from a shallow linked worktree into (a) a full destination (stays non-shallow)
        // and (b) an older destination missing the shallow boundary's parent (succeeds cleanly).
        let linked = root.appendingPathComponent("shallow-wt")
        try await git(["worktree", "add", "-b", "wt-branch", linked.path], at: shallow)
        try Data("wt-edit\n".utf8).write(to: linked.appendingPathComponent("file.txt"))
        try await git(["commit", "-am", "wt commit"], at: linked)
        let wtHead = try await git(["rev-parse", "HEAD"], at: linked)

        let fullDest = root.appendingPathComponent("full-dest")
        try await git(["clone", upstream.absoluteString, fullDest.path], at: root)
        // Force auto-GC to repack synchronously if the transfer permits it.
        // A detached repack can expose a half-written pack to the fsck below.
        try await git(["config", "fetch.unpackLimit", "1"], at: fullDest)
        try await git(["config", "gc.autoPackLimit", "1"], at: fullDest)
        try await git(["config", "gc.autoDetach", "false"], at: fullDest)
        try await git(["config", "maintenance.autoDetach", "false"], at: fullDest)
        let packDirectory = fullDest.appendingPathComponent(".git/objects/pack")
        let originalPacks = try fm.contentsOfDirectory(at: packDirectory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "pack" }
        #expect(!originalPacks.isEmpty)
        let staleDest = root.appendingPathComponent("stale-dest")
        try fm.createDirectory(at: staleDest, withIntermediateDirectories: true)
        try await git(["init", "-b", "main"], at: staleDest)
        try await git(["fetch", "--no-auto-maintenance", "--update-head-ok", upstream.absoluteString, "\(commits[1]):refs/heads/main"], at: staleDest)
        try await git(["reset", "--hard", "HEAD"], at: staleDest)

        for (destURL, expectShallow) in [(fullDest, "false"), (staleDest, "true")] {
            let srcTree = WorktreeEntry(path: linked.path, branch: "wt-branch", state: .running)
            let srcRepo = RepoEntry(path: shallow.path, displayName: "Shallow", worktrees: [srcTree])
            let dstRepo = RepoEntry(path: destURL.path, displayName: "Dest", worktrees: [WorktreeEntry(path: destURL.path, branch: "main", state: .running)])
            try await moveBranch(at: linked.path, from: srcRepo, to: dstRepo)
            #expect(try await git(["rev-parse", "refs/heads/wt-branch"], at: destURL) == wtHead)
            #expect(try await git(["rev-parse", "--is-shallow-repository"], at: destURL) == expectShallow)
            if destURL == fullDest {
                #expect(originalPacks.allSatisfy { fm.fileExists(atPath: $0.path) })
            }
            _ = try await git(["fsck", "--full"], at: destURL)
        }
    }

    private func moveBranch(at path: String, from source: RepoEntry, to destination: RepoEntry) async throws {
        let out = ProjectSetupSessions()
        let inc = ProjectSetupSessions()
        let dummySetup = PairedProjectSetup(root: FileManager.default.temporaryDirectory)
        let from: ProjectSetupSend = { req in
            guard case .projectSetup(let action) = req else { throw CancellationError() }
            return await out.handle(action, setup: dummySetup, repositories: [source]) { _ in throw CancellationError() }
        }
        let to: ProjectSetupSend = { req in
            guard case .projectSetup(let action) = req else { throw CancellationError() }
            return await inc.handle(action, setup: dummySetup, repositories: [destination]) { _ in throw CancellationError() }
        }
        _ = try await WorktreeConversationMigration.check(from(.projectSetup(.conversations(.inventory(path: path)))))
        let exported = try await WorktreeConversationMigration.check(from(.projectSetup(.conversations(.exportBranch(path: path)))))
        guard case .projectSetup(.exported(let exportID, let info)) = exported else {
            Issue.record("Unexpected exportBranch reply: \(exported)")
            return
        }
        let began = try await WorktreeConversationMigration.check(to(.projectSetup(.conversations(.receiveBranch(repository: destination.path, info: info)))))
        guard case .projectSetup(.started(let receiveID)) = began else {
            Issue.record("Unexpected receiveBranch reply: \(began)")
            return
        }
        var offset = 0
        while offset < info.size {
            let chunkReply = try await WorktreeConversationMigration.check(from(.projectSetup(.read(exportID, offset: offset))))
            guard case .projectSetup(.bytes(let bytes)) = chunkReply, !bytes.isEmpty else {
                Issue.record("Unexpected chunk reply: \(chunkReply)")
                return
            }
            _ = try await WorktreeConversationMigration.check(to(.projectSetup(.append(receiveID, offset: offset, bytes: bytes))))
            offset += bytes.count
        }
        _ = try await WorktreeConversationMigration.check(to(.projectSetup(.conversations(.finishBranch(receiveID)))))
    }

    @Test
    func movingBranchRunsNoProgramFromDestinationConfiguration() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("source")
        let destination = root.appendingPathComponent("destination")
        try fm.createDirectory(at: source, withIntermediateDirectories: true)
        @discardableResult func git(_ args: [String], at path: URL) async throws -> String {
            try await GitRunner.run(args: ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                                           "-c", "commit.gpgsign=false"] + args, at: path.path)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        try await git(["init", "-b", "main"], at: source)
        try await git(["commit", "--allow-empty", "-m", "initial"], at: source)
        try await git(["clone", source.path, destination.path], at: root)
        // Git runs its signing program only for a commit that carries a signature.
        try await git(["commit", "--allow-empty", "-m", "signed"], at: source)
        let signature = "gpgsig -----BEGIN PGP SIGNATURE-----\n \n abc\n -----END PGP SIGNATURE-----\n\nsigned"
        let signed = root.appendingPathComponent("signed")
        try Data((try await git(["cat-file", "commit", "HEAD"], at: source))
            .replacingOccurrences(of: "\n\nsigned", with: "\n" + signature + "\n").utf8).write(to: signed)
        try await git(["reset", "--hard", git(["hash-object", "-t", "commit", "-w", signed.path], at: source)], at: source)

        let marker = root.appendingPathComponent("ran")
        let program = root.appendingPathComponent("gpg")
        try Data("#!/bin/sh\ntouch '\(marker.path)'\nexit 1\n".utf8).write(to: program)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: program.path)
        try await git(["config", "gpg.program", program.path], at: destination)
        try await git(["config", "merge.verifySignatures", "true"], at: destination)
        func entry(_ url: URL) -> RepoEntry {
            RepoEntry(path: url.path, displayName: "Fixture", worktrees: [WorktreeEntry(path: url.path, branch: "main", state: .running)])
        }
        let error = await #expect(throws: (any Error).self) {
            try await moveBranch(at: source.path, from: entry(source), to: entry(destination))
        }
        #expect(String(describing: error).contains("signature"), "\(String(describing: error))")
        #expect(!fm.fileExists(atPath: marker.path))
    }

    @Test
    func movingBranchRunsNoSubmoduleFilterInContainerProject() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("source")
        let destination = root.appendingPathComponent("destination")
        let library = root.appendingPathComponent("library")
        for folder in [source, library] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
        @discardableResult func git(_ args: [String], at path: URL) async throws -> String {
            try await CLIRunner().run(command: "git", args: ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                "-c", "commit.gpgsign=false", "-c", "protocol.file.allow=always"] + args, at: path.path).stdout
        }
        try await git(["init", "-b", "main"], at: library)
        try Data("library".utf8).write(to: library.appendingPathComponent("file"))
        try await git(["add", "file"], at: library)
        try await git(["commit", "-m", "library"], at: library)
        try await git(["init", "-b", "main"], at: source)
        try await git(["submodule", "add", library.path, "library"], at: source)
        try await git(["commit", "-m", "initial"], at: source)
        try await git(["clone", "--recurse-submodules", source.path, destination.path], at: root)
        try await git(["commit", "--allow-empty", "-m", "next"], at: source)

        let marker = root.appendingPathComponent("ran")
        let submodule = destination.appendingPathComponent("library")
        try await git(["config", "filter.theirs.clean", "touch '\(marker.path)'; cat"], at: submodule)
        let information = destination.appendingPathComponent(".git/modules/library/info")
        try fm.createDirectory(at: information, withIntermediateDirectories: true)
        try Data("* filter=theirs\n".utf8).write(to: information.appendingPathComponent("attributes"))
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000_000)], ofItemAtPath: submodule.appendingPathComponent("file").path)
        DevContainerProjects.shared.insert(destination.path)
        func entry(_ url: URL) -> RepoEntry {
            RepoEntry(path: url.path, displayName: "Fixture", worktrees: [WorktreeEntry(path: url.path, branch: "main", state: .running)])
        }
        try await moveBranch(at: source.path, from: entry(source), to: entry(destination))
        #expect(try await git(["rev-parse", "HEAD"], at: destination) == git(["rev-parse", "HEAD"], at: source))
        #expect(!fm.fileExists(atPath: marker.path))
    }

    @Test
    func partialCloneWithMissingObjectsStaysOffline() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let upstream = root.appendingPathComponent("upstream")
        let checkout = root.appendingPathComponent("checkout")
        try FileManager.default.createDirectory(at: upstream, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        @discardableResult func git(_ args: [String], at url: URL) async throws -> String {
            try await GitRunner.run(args: args, at: url.path)
        }
        try await git(["init", "-b", "main"], at: upstream)
        try Data("promised blob".utf8).write(to: upstream.appendingPathComponent("file"))
        try await git(["add", "file"], at: upstream)
        try await git(["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "-m", "fixture"], at: upstream)
        try await git(["config", "uploadpack.allowFilter", "true"], at: upstream)
        try await git(["clone", "--filter=blob:none", "--no-checkout", upstream.absoluteString, checkout.path], at: root)
        let origin = "https://gitlab.example.invalid/team/partial.git"
        try await git(["remote", "set-url", "origin", origin], at: checkout)
        try await git(["config", "url." + upstream.absoluteString + ".insteadOf", origin], at: checkout)
        let missing = ["rev-list", "--objects", "--all", "--missing=print"]
        #expect(try await git(missing, at: checkout).contains("?"))
        let key = try #require(GitRepositoryOrigin.parse(origin)).identityKey
        let export = ProjectSetupAction.export(repositoryID: checkout.path, originKey: key)
        let source = RepoEntry(path: checkout.path, displayName: "Partial", worktrees: [])
        let reply = await ProjectSetupSessions().handle(export, setup: PairedProjectSetup(root: root), repositories: [source]) { _ in
            throw CancellationError()
        }
        guard case .error(_, let message, _, _) = reply else { Issue.record("Export downloaded a missing object"); return }
        #expect(message.contains("missing Git objects"))
        #expect(try await git(missing, at: checkout).contains("?"))
    }

    @Test("@spec REMOTE-13.79: When the user chooses an interactive origin clone, setup shall run Git on a host PTY and carry its prompts and the user's input over the authorized paired connection.")
    func answersTerminalPrompt() async throws {
        // Git reads the credential description on stdin and prompts for the
        // missing password on /dev/tty. Its helper output stays off that TTY.
        let script = #"""
        printf 'protocol=https\nhost=fixture.invalid\nusername=fixture\n\n' |
          GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 git -c credential.helper= credential fill |
          grep -qx 'password=terminal-answer' && printf accepted
        """#
        let terminal = try ProjectSetupTerminal(arguments: ["/bin/sh", "-c", script], directory: FileManager.default.temporaryDirectory)
        var output = Data()
        var reply = Data()
        var answered = false
        for _ in 0..<300 {
            let result = try terminal.exchange(input: reply, cols: 80, rows: 24)
            reply = Data()
            output.append(result.bytes)
            let transcript = String(decoding: output, as: UTF8.self)
            if !answered, transcript.contains("Password for"), transcript.contains(": ") {
                answered = true
                reply = Data("terminal-answer\n".utf8)
            }
            if let status = result.exitStatus {
                #expect(status == 0)
                #expect(transcript.contains("accepted"))
                #expect(!transcript.contains("terminal-answer"))
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        Issue.record("The terminal did not finish")
    }

    @Test("@spec REMOTE-36.28: While copying project history between paired hosts, the application shall read ahead one chunk while awaiting the previous append and report progress only for acknowledged bytes.", .timeLimit(.minutes(1)))
    func historyReadAhead() async throws {
        let (events, signal) = AsyncStream<Int>.makeStream()
        let setup = RemoteProjectSetup(origin: "https://example.invalid/repo", agents: [], expectedOriginKey: "repo")
        let export = UUID(), upload = UUID()
        var progress = [Int]()
        let reply = try await ProjectHistoryCopy.run(repositoryID: "/repo", sourceName: "source", setup: setup, openSource: {
            { request in
                switch request {
                case .projectSetup(.export): return .projectSetup(.exported(export, .init(branch: "main", commit: "abc", size: 2)))
                case .projectSetup(.read(export, let offset)):
                    if offset == 1 { signal.yield(offset) }
                    return .projectSetup(.bytes(Data([UInt8(offset)])))
                case .projectSetup(.close(export)): return .ok
                default: throw CancellationError()
                }
            }
        }, destination: { action in
            switch action {
            case .check, .close: return .ok
            case .receive: return .projectSetup(.started(upload))
            case .append(upload, let offset, let data):
                #expect(data == Data([UInt8(offset)]))
                if offset == 0 {
                    var iterator = events.makeAsyncIterator()
                    #expect(await iterator.next() == 1)
                }
                #expect(progress.last == offset)
                return .ok
            case .finish(upload): return .ok
            default: throw CancellationError()
            }
        }, progress: { n, _ in progress.append(n) })
        guard case .ok = reply else { Issue.record("Transfer failed"); return }
        #expect(progress == [0, 1, 2])
    }

    @Test("@spec REMOTE-36.31: If a destination rejects an append, then the transfer shall drain the outstanding read without cancelling the shared source channel.", .timeLimit(.minutes(1)))
    func rejectedAppendPreservesSource() async throws {
        enum Failure: Error { case rejected }
        let (started, signal) = AsyncStream<Void>.makeStream()
        await #expect(throws: Failure.rejected) {
            try await transferChunks(size: 2, limit: 1, invalidChunk: CancellationError()) { offset in
                if offset == 1 {
                    signal.yield()
                    try? await Task.sleep(for: .milliseconds(50))
                    #expect(!Task.isCancelled)
                }
                return Data([UInt8(offset)])
            } append: { offset, _ in
                #expect(offset == 0)
                var iterator = started.makeAsyncIterator()
                _ = await iterator.next()
                throw Failure.rejected
            }
        }
    }
}
