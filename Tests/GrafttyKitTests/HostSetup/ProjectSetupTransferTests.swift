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
