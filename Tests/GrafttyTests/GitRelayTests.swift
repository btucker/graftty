import Foundation
import Testing
@testable import Graftty
@testable import GrafttyKit
import GrafttyProtocol

@Suite("Git access through the parent Mac", .serialized)
struct GitRelayTests {
    private static let host = RemoteMacConnectionSummary.ID(deviceID: .init(value: "runner"), fingerprint: try! .init(rawBytes: Data(repeating: 1, count: 32)))

    /// An upstream repository, the Mac's checkout, and a host checkout that cannot connect to origin by itself.
    private final class Fixture: @unchecked Sendable {
        let root = URL(fileURLWithPath: "/tmp/gr-" + UUID().uuidString.prefix(8))
        var upstream: String { root.appendingPathComponent("upstream.git").path }
        var mac: String { root.appendingPathComponent("mac").path }
        var hostCheckout: String { root.appendingPathComponent("host").path }
        var origin: String { "file://" + upstream }
        /// The Mac user's own Git configuration.
        var macConfiguration: URL { root.appendingPathComponent("mac.gitconfig") }
        let relay: ParentGitRelay
        let processes = DuplexSubprocessScope()
        let socket: SocketServer
        let connection = UUID()

        init() async throws {
            relay = ParentGitRelay(directory: root.appendingPathComponent("relay"), processes: processes, allowedProtocols: "file:ssh",
                                   gitEnvironment: ["GIT_CONFIG_GLOBAL=" + root.appendingPathComponent("mac.gitconfig").path])
            socket = SocketServer(socketPath: root.appendingPathComponent("s").path)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try Data().write(to: macConfiguration)
            try await git(["init", "-q", "--bare", "-b", "main", upstream], at: root.path)
            try await git(["clone", "-q", origin, mac], at: root.path)
            try await git(["checkout", "-q", "-B", "main"], at: mac)
            try await commit("first", at: mac)
            try await git(["push", "-q", "origin", "main"], at: mac)
            try await git(["clone", "-q", origin, hostCheckout], at: root.path)
            let relay = relay, connection = connection
            socket.onAsyncRequest = { message in
                guard case .gitRelay("mac", let request) = message else { return .error("Unexpected request") }
                return .gitRelay(await relay.handle(request, from: GitRelayTests.host, connection: connection))
            }
            try socket.start()
        }

        func share(_ branch: String, origin: String? = nil) async throws {
            let origin = origin ?? self.origin
            try await relay.allow(branch: branch, origin: origin, repositoryPath: mac, host: GitRelayTests.host)
            try await useParent(at: hostCheckout, origin: origin)
        }

        func useParent(at path: String, origin: String) async throws {
            try await GitRelayCheckout.useParent(.init(value: "mac"), origin: origin, repositoryPath: path,
                                                 cliPath: GitRelayTests.executable().path)
        }

        /// Prepares the host checkout as an offer from the Mac does.
        func offer(_ origin: String) async throws {
            try await GitRelayCheckout.configure(repositoryPath: hostCheckout, origin: origin, parent: .init(value: "mac"),
                                                 cliPath: GitRelayTests.executable().path)
        }

        func hostUsesParent() async throws -> Bool {
            try await attempt(["config", "--local", "--get", "remote.origin.vcs"], at: hostCheckout).stdout == "graftty\n"
        }

        func commit(_ message: String, at path: String, contents: Data? = nil) async throws {
            try (contents ?? Data(message.utf8)).write(to: URL(fileURLWithPath: path).appendingPathComponent(message))
            try await git(["add", "."], at: path)
            try await git(["commit", "-q", "-m", message], at: path)
        }

        @discardableResult
        func attempt(_ arguments: [String], at path: String, environment: [String] = []) async throws -> CLIOutput {
            try await CLIRunner().capture(command: "/usr/bin/env", args: environment + [
                "GRAFTTY_SOCK=" + root.appendingPathComponent("s").path, "GIT_CONFIG_GLOBAL=/dev/null", "GIT_TERMINAL_PROMPT=0",
                // The host can reach origin only through the Mac.
                "GIT_ALLOW_PROTOCOL=" + (path == hostCheckout ? "graftty" : "file:graftty"),
                "git", "-c", "user.name=Test", "-c", "user.email=test@example.org", "-c", "commit.gpgsign=false",
            ] + arguments, at: path, timeout: .seconds(60))
        }

        @discardableResult
        func git(_ arguments: [String], at path: String) async throws -> String {
            let result = try await attempt(arguments, at: path)
            guard result.exitCode == 0 else {
                throw NSError(domain: "GitRelayTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "\(arguments): \(result.stderr)"])
            }
            return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        func stop() {
            socket.stop()
            processes.close()
            try? FileManager.default.removeItem(at: root)
        }
    }

    @Test("@spec REMOTE-26.31: When a host without its own Git sign-in fetches or pushes a project launched from a Mac, the application shall carry the Git connection to that Mac, which shall reach the upstream repository with its own sign-in and report a push as successful only after the upstream repository accepts it.", .timeLimit(.minutes(2)))
    func fetchesAndPushesThroughTheMac() async throws {
        let fixture = try await Fixture()
        defer { fixture.stop() }
        try await fixture.share("work")

        try await fixture.commit("second", at: fixture.mac)
        try await fixture.git(["push", "-q", "origin", "main"], at: fixture.mac)
        try await fixture.git(["fetch", "-q", "origin"], at: fixture.hostCheckout)
        #expect(try await fixture.git(["rev-parse", "origin/main"], at: fixture.hostCheckout)
            == fixture.git(["rev-parse", "main"], at: fixture.mac))

        // Several chunks in each direction, with bytes that do not compress.
        var random = SystemRandomNumberGenerator()
        let blob = Data((0..<(3 * 1024 * 1024)).map { _ in UInt8.random(in: .min ... .max, using: &random) })
        try await fixture.git(["checkout", "-q", "-b", "work"], at: fixture.hostCheckout)
        try await fixture.commit("blob", at: fixture.hostCheckout, contents: blob)
        try await fixture.git(["push", "-q", "-u", "origin", "work"], at: fixture.hostCheckout)
        let pushed = try await fixture.git(["rev-parse", "work"], at: fixture.hostCheckout)
        #expect(try await fixture.git(["rev-parse", "work"], at: fixture.upstream) == pushed)
        try await fixture.git(["fsck", "--strict"], at: fixture.upstream)

        let copy = fixture.root.appendingPathComponent("copy").path
        try await fixture.git(["init", "-q", copy], at: fixture.root.path)
        try await fixture.git(["remote", "add", "origin", fixture.origin], at: copy)
        try await fixture.useParent(at: copy, origin: fixture.origin)
        try await fixture.git(["fetch", "-q", "origin", "work"], at: copy)
        #expect(try await fixture.git(["rev-parse", "FETCH_HEAD"], at: copy) == pushed)
    }

    @Test(.timeLimit(.minutes(1)))
    func containerProjectFetchesThroughTheMac() async throws {
        let fixture = try await Fixture()
        defer { fixture.stop() }
        try await fixture.share("work")
        try await fixture.commit("second", at: fixture.mac)
        try await fixture.git(["push", "-q", "origin", "main"], at: fixture.mac)
        let projects = DevContainerProjects()
        projects.insert(fixture.hostCheckout)
        let checkout = try #require(projects.checkout(at: fixture.hostCheckout))
        let copy = try await CleanGitDirectory.make(for: checkout, using: CLIRunner(), timeout: nil)
        defer { copy.remove() }
        // The application supplies this command itself, and the copy leaves out the repository's.
        let helper = "alias.remote-graftty=!" + WorktreeAgentLaunchCommand.shellLiteral(Self.executable().path) + " internal git-relay"
        let fetch = try await fixture.attempt(["-c", helper, "fetch", "-q", "origin"], at: fixture.hostCheckout,
                                              environment: ["GIT_COMMON_DIR=" + copy.url.path])
        #expect(fetch.exitCode == 0, "\(fetch.stderr)")
        #expect(try await fixture.git(["rev-parse", "origin/main"], at: fixture.hostCheckout)
            == fixture.git(["rev-parse", "main"], at: fixture.mac))
    }

    @Test(.timeLimit(.minutes(1)))
    func keepsBranchNamesThatDifferOnlyInCase() async throws {
        let fixture = try await Fixture()
        defer { fixture.stop() }
        try await fixture.share("work")
        try await fixture.git(["refs", "migrate", "--ref-format=reftable"], at: fixture.upstream)
        try await fixture.git(["push", "-q", "origin", "main:refs/heads/Feature/x", "main:refs/heads/feature/y"], at: fixture.mac)
        let heads = try await fixture.git(["ls-remote", "--heads", "origin"], at: fixture.hostCheckout)
            .split(separator: "\n").compactMap { $0.split(separator: "\t").last.map(String.init) }
        #expect(Set(heads) == ["refs/heads/Feature/x", "refs/heads/feature/y", "refs/heads/main"])
    }

    @Test("@spec REMOTE-26.32: If a host pushes through a Mac to the default branch, to a branch the Mac did not launch there, or with a deletion or non-fast-forward update, then the Mac shall reject the whole push before contacting the upstream repository or shall leave its refs unchanged.", .timeLimit(.minutes(2)))
    func refusesPushesOutsideTheLaunch() async throws {
        let fixture = try await Fixture()
        defer { fixture.stop() }
        try await fixture.share("work")
        try await fixture.share("main")
        try await fixture.git(["checkout", "-q", "-b", "work"], at: fixture.hostCheckout)
        try await fixture.commit("one", at: fixture.hostCheckout)
        try await fixture.git(["push", "-q", "origin", "work"], at: fixture.hostCheckout)
        try await fixture.git(["commit", "-q", "--amend", "-m", "rewritten"], at: fixture.hostCheckout)
        let before = try await fixture.git(["for-each-ref"], at: fixture.upstream)
        for refspecs in [["work:main"], ["work:other"], ["work:refs/tags/v1"], [":work"], ["+work:work"], ["HEAD~1:work2", "work:main"]] {
            let result = try await fixture.attempt(["push", "origin"] + refspecs, at: fixture.hostCheckout)
            #expect(result.exitCode != 0, "\(refspecs)")
        }
        #expect(try await fixture.git(["for-each-ref"], at: fixture.upstream) == before)
    }

    @Test(.timeLimit(.minutes(1)))
    func refusesADefaultBranchThatTheServerDoesNotName() async throws {
        let fixture = try await Fixture()
        defer { fixture.stop() }
        try await fixture.git(["push", "-q", "origin", "main:trunk"], at: fixture.mac)
        try await fixture.git(["fetch", "-q", "origin"], at: fixture.mac)
        try await fixture.git(["remote", "set-head", "origin", "trunk"], at: fixture.mac)
        // A detached HEAD has no symbolic reference to advertise.
        try await fixture.git(["update-ref", "--no-deref", "HEAD", "refs/heads/trunk"], at: fixture.upstream)
        try await fixture.share("trunk")
        try await fixture.commit("one", at: fixture.hostCheckout)
        let before = try await fixture.git(["for-each-ref"], at: fixture.upstream)
        #expect(try await fixture.attempt(["push", "origin", "HEAD:trunk"], at: fixture.hostCheckout).exitCode != 0)
        #expect(try await fixture.git(["for-each-ref"], at: fixture.upstream) == before)
    }

    @Test("@spec REMOTE-26.33: If a host requests Git access for a project that the Mac did not launch there, or its access was revoked, then the Mac shall refuse the transfer and end any that is running, and shall never offer commits that exist only in the Mac's checkout.", .timeLimit(.minutes(2)))
    func sharesOnlyLaunchedProjects() async throws {
        let fixture = try await Fixture()
        defer { fixture.stop() }
        let relay = fixture.relay
        func open(_ id: UUID, from peer: RemoteMacConnectionSummary.ID = Self.host, origin: String? = nil) async -> GitRelayResponse {
            await relay.handle(.open(id: id, service: .fetch, origin: origin ?? fixture.origin), from: peer, connection: fixture.connection)
        }
        func refused(_ response: GitRelayResponse) -> Bool { if case .error = response { true } else { false } }
        #expect(refused(await open(UUID())))
        try await fixture.share("work")
        let impostor = RemoteMacConnectionSummary.ID(deviceID: Self.host.deviceID, fingerprint: try .init(rawBytes: Data(repeating: 2, count: 32)))
        #expect(refused(await open(UUID(), from: impostor)))
        #expect(refused(await open(UUID(), origin: "github.com/other/app")))

        try await fixture.commit("private", at: fixture.mac)
        let unpushed = try await fixture.git(["rev-parse", "HEAD"], at: fixture.mac)
        #expect(try await fixture.attempt(["fetch", "origin", unpushed], at: fixture.hostCheckout).exitCode != 0)

        let id = UUID()
        #expect(await open(id) == .ok)
        #expect(refused(await relay.handle(.read(id: id, offset: 0), from: Self.host, connection: UUID())))
        try await relay.revoke(host: Self.host)
        #expect(refused(await relay.handle(.read(id: id, offset: 0), from: Self.host, connection: fixture.connection)))
        #expect(try await fixture.attempt(["fetch", "origin"], at: fixture.hostCheckout).exitCode != 0)
    }

    @Test(.timeLimit(.minutes(1)))
    func damagedGrantsShareNothingAndDoNotBlockChanges() async throws {
        let fixture = try await Fixture()
        defer { fixture.stop() }
        try await fixture.share("work")
        try Data("{".utf8).write(to: fixture.root.appendingPathComponent("relay/grants.json"))
        let response = await fixture.relay.handle(.open(id: UUID(), service: .fetch, origin: fixture.origin),
                                                  from: Self.host, connection: fixture.connection)
        guard case .error = response else { Issue.record("Expected refusal"); return }
        try await fixture.relay.revoke(host: Self.host)
        try await fixture.share("work")
        try await fixture.git(["fetch", "-q", "origin"], at: fixture.hostCheckout)
    }

    @Test("@spec REMOTE-26.34: When a relayed Git request is repeated because its reply was lost, the application shall return or accept the same bytes once, and shall hold further input while its bounded queue is full.")
    func repeatsAreHarmless() {
        let output = GitRelayBuffer()
        #expect(output.append(Data("hello".utf8)))
        #expect(output.read(offset: 0) == .data(Data("hello".utf8), end: false))
        #expect(output.read(offset: 0) == .data(Data("hello".utf8), end: false))
        output.finish()
        #expect(output.read(offset: 5) == .data(Data(), end: true))
        #expect(output.read(offset: 5) == .data(Data(), end: true))
        guard case .error = output.read(offset: 0) else { Issue.record("Acknowledged bytes are gone"); return }

        let input = GitRelayBuffer(capacity: 3)
        #expect(input.write(Data("abc".utf8), offset: 0, end: false) == .ok)
        #expect(input.write(Data("abc".utf8), offset: 0, end: false) == .ok)
        #expect(input.write(Data("d".utf8), offset: 3, end: false) == .retry)
        #expect(input.next() == Data("abc".utf8))
        #expect(input.write(Data("d".utf8), offset: 3, end: false) == .ok)
        #expect(input.write(Data(), offset: 4, end: true) == .ok)
        #expect(input.write(Data(), offset: 4, end: true) == .ok)
        #expect(input.next() == Data("d".utf8))
        #expect(input.next() == nil)
    }

    @Test func hostChosenOffsetsCannotOverflow() {
        let input = GitRelayBuffer()
        guard case .error = input.write(Data("a".utf8), offset: .max, end: false) else { Issue.record("Expected refusal"); return }
        guard case .error = input.read(offset: .max) else { Issue.record("Expected refusal"); return }
        #expect(input.write(Data("a".utf8), offset: 0, end: false) == .ok)
    }

    @Test func repeatsShrinkForSlowConnections() {
        let output = GitRelayBuffer()
        let bytes = Data((0..<GitRelay.maximumChunkBytes).map { UInt8(truncatingIfNeeded: $0) })
        #expect(output.append(bytes))
        #expect(output.read(offset: 0) == .data(bytes, end: false))
        let half = bytes.count / 2
        #expect(output.read(offset: 0) == .data(bytes.prefix(half), end: false))
        guard case .data(let next, end: false) = output.read(offset: half) else { Issue.record("Expected data"); return }
        #expect(next.count >= half && next == bytes.dropFirst(half).prefix(next.count))

        // The smaller repeat arrived first, and the late original overlaps it.
        let input = GitRelayBuffer()
        #expect(input.write(bytes.prefix(half), offset: 0, end: false) == .ok)
        #expect(input.write(bytes, offset: 0, end: false) == .ok)
        #expect(input.write(bytes.suffix(half), offset: half, end: false) == .ok)
        #expect(input.next() == bytes)
    }

    /// Answers a helper's requests without a Mac.
    private final class Parent: @unchecked Sendable {
        let lock = NSLock()
        var received = Data()
        var reads = 0, writes = 0
        var ended = false, closed = false
        /// Writes with more bytes than this miss their deadline.
        let largestWrite: Int
        let refusesWrites: Bool
        init(largestWrite: Int = .max, refusesWrites: Bool = false) {
            self.largestWrite = largestWrite
            self.refusesWrites = refusesWrites
        }

        func answer(_ request: GitRelayRequest) -> GitRelayResponse {
            if case .read = request { usleep(1000) }
            lock.lock()
            defer { lock.unlock() }
            switch request {
            case .open: return .ok
            case .close: closed = true; return .ok
            case .read(_, let offset):
                if closed { return .error("The Git transfer ended.") }
                if offset == 0 { return .data(Data("x".utf8), end: false) }
                reads += 1
                // Ends a transfer that makes no progress and would otherwise poll forever.
                return .data(Data(), end: ended || reads == 1000)
            case .write(_, let offset, let data, let end):
                writes += 1
                if refusesWrites || writes == 200 { return .error("Refused.") }
                if data.count > largestWrite { return .retry }
                guard offset == received.count else { return .error("Lost its place.") }
                received.append(data)
                reads = 0
                ended = end
                return .ok
            }
        }

        func push(_ bytes: Data) throws {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try (Data("connect git-receive-pack\n".utf8) + bytes).write(to: file)
            defer { try? FileManager.default.removeItem(at: file) }
            // `.nullDevice` is shared by the whole test process, so other suites can affect it.
            let output = try FileHandle(forWritingTo: URL(fileURLWithPath: "/dev/null"))
            try GitRelayHelper.run(origin: "o", input: FileHandle(forReadingFrom: file), output: output,
                                   retryDelay: 0.001) { self.answer($0) }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func aFailedWriteEndsTheTransfer() {
        let parent = Parent(refusesWrites: true)
        #expect(throws: GitRelayHelper.Failure.self) { try parent.push(Data("pack".utf8)) }
    }

    @Test(.timeLimit(.minutes(1)))
    func writesShrinkForSlowConnections() throws {
        let bytes = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 / 7) })
        let parent = Parent(largestWrite: 40 * 1024)
        try parent.push(bytes)
        #expect(parent.received == bytes)
    }

    @Test("@spec REMOTE-26.35: When a Mac offers Git access to a host, the host shall send only pushes through the Mac if it can read origin by itself, all origin traffic if it cannot, and nothing if a trial push shows that its own sign-in works, and shall leave the user's own push address in place.", .timeLimit(.minutes(1)))
    func prefersTheHostsOwnSignIn() async throws {
        let fixture = try await Fixture()
        defer { fixture.stop() }
        let missing = "file:///nonexistent/app.git"
        try await fixture.git(["remote", "set-url", "origin", missing], at: fixture.hostCheckout)
        try await fixture.offer(missing)
        #expect(try await fixture.hostUsesParent())
        try await fixture.git(["remote", "set-url", "origin", fixture.origin], at: fixture.hostCheckout)
        try await fixture.offer(fixture.origin)
        #expect(try await !fixture.hostUsesParent())
        #expect(try await fixture.git(["for-each-ref", "--format=%(refname)"], at: fixture.upstream) == "refs/heads/main")
    }

    @Test(.timeLimit(.minutes(1)))
    func readableOriginsKeepFetchingDirectly() async throws {
        let fixture = try await Fixture()
        defer { fixture.stop() }
        try await fixture.share("work")
        try await GitRelayCheckout.useParent(.init(value: "mac"), for: .pushes, origin: fixture.origin,
            repositoryPath: fixture.hostCheckout, cliPath: Self.executable().path)
        #expect(try await !fixture.hostUsesParent())
        #expect(try await fixture.git(["remote", "get-url", "origin"], at: fixture.hostCheckout) == fixture.origin)
        #expect(try await fixture.git(["remote", "get-url", "--push", "origin"], at: fixture.hostCheckout) == "graftty::" + fixture.origin)
        try await fixture.git(["checkout", "-q", "-b", "work"], at: fixture.hostCheckout)
        try await fixture.commit("change", at: fixture.hostCheckout)
        try await fixture.git(["push", "-q", "origin", "work"], at: fixture.hostCheckout)
        #expect(try await fixture.git(["rev-parse", "work"], at: fixture.upstream)
            == fixture.git(["rev-parse", "work"], at: fixture.hostCheckout))
        try await fixture.git(["remote", "set-url", "origin", "file:///other/app.git"], at: fixture.hostCheckout)
        #expect(try await fixture.attempt(["push", "origin", "work"], at: fixture.hostCheckout).exitCode != 0)

        try await fixture.git(["remote", "set-url", "origin", fixture.origin], at: fixture.hostCheckout)
        try await fixture.offer(fixture.origin)
        #expect(try await fixture.attempt(["config", "--get", "remote.origin.pushurl"], at: fixture.hostCheckout).exitCode != 0)

        // A push address that the user chose is kept, so all traffic takes the route.
        try await fixture.git(["config", "remote.origin.pushurl", fixture.origin], at: fixture.hostCheckout)
        try await GitRelayCheckout.useParent(.init(value: "mac"), for: .pushes, origin: fixture.origin,
            repositoryPath: fixture.hostCheckout, cliPath: Self.executable().path)
        #expect(try await fixture.hostUsesParent())
        #expect(try await fixture.git(["config", "--get", "remote.origin.pushurl"], at: fixture.hostCheckout) == fixture.origin)
    }

    @Test(.timeLimit(.minutes(1)))
    func trialPushRunsNoCommandFromRepositoryConfiguration() async throws {
        let fixture = try await Fixture()
        defer { fixture.stop() }
        let marker = fixture.root.appendingPathComponent("ran").path
        func offerRunsCommand() async throws -> Bool {
            try await fixture.offer(fixture.origin)
            defer { try? FileManager.default.removeItem(atPath: marker) }
            return FileManager.default.fileExists(atPath: marker)
        }
        // Git reads settings for a plain address as if it were the name of a remote.
        try await fixture.git(["config", "remote." + fixture.origin + ".vcs", "other"], at: fixture.hostCheckout)
        try await fixture.git(["config", "alias.remote-other", "!touch " + marker + "; false"], at: fixture.hostCheckout)
        #expect(try await !offerRunsCommand())
        #expect(try await !fixture.hostUsesParent())

        try await fixture.git(["config", "protocol.ext.allow", "always"], at: fixture.hostCheckout)
        try await fixture.git(["config", "url.ext::sh -c touch% \(marker) #.pushInsteadOf", fixture.origin], at: fixture.hostCheckout)
        #expect(try await !offerRunsCommand())

        // A repository on this host's own disk can name a command that its Git server runs.
        let other = fixture.root.appendingPathComponent("other.git").path
        try await fixture.git(["clone", "-q", "--bare", "--shared", fixture.upstream, other], at: fixture.root.path)
        try await fixture.git(["config", "core.alternateRefsCommand", "touch " + marker + "; true"], at: other)
        try await fixture.git(["remote", "set-url", "origin", other], at: fixture.hostCheckout)
        #expect(try await !offerRunsCommand())
    }

    @Test(.timeLimit(.minutes(1)))
    func refusesAnOriginChangedAfterSetup() async throws {
        let fixture = try await Fixture()
        defer { fixture.stop() }
        try await fixture.share("work")
        try await fixture.git(["checkout", "-q", "-b", "work"], at: fixture.hostCheckout)
        try await fixture.commit("one", at: fixture.hostCheckout)
        try await fixture.git(["remote", "set-url", "origin", "file:///nonexistent/fork.git"], at: fixture.hostCheckout)
        let before = try await fixture.git(["for-each-ref"], at: fixture.upstream)
        let result = try await fixture.attempt(["push", "origin", "work"], at: fixture.hostCheckout)
        #expect(result.exitCode != 0 && result.stderr.contains("remote.origin.vcs"))
        #expect(try await fixture.git(["for-each-ref"], at: fixture.upstream) == before)
    }

    @Test(.timeLimit(.minutes(1)))
    func worksWhenTheMacRefusesUnnamedBareRepositories() async throws {
        let fixture = try await Fixture()
        defer { fixture.stop() }
        try Data("[safe]\n\tbareRepository = explicit\n".utf8).write(to: fixture.macConfiguration)
        try await fixture.share("work")
        try await fixture.git(["fetch", "-q", "origin"], at: fixture.hostCheckout)
        try await fixture.git(["checkout", "-q", "-b", "work"], at: fixture.hostCheckout)
        try await fixture.commit("one", at: fixture.hostCheckout)
        try await fixture.git(["push", "-q", "origin", "work"], at: fixture.hostCheckout)
    }

    @Test(.timeLimit(.minutes(1)))
    func usesTheIdentityThatTheMacChoosesForTheCheckout() async throws {
        let fixture = try await Fixture()
        defer { fixture.stop() }
        // Stands in for ssh. Git first asks an unknown program for its options.
        let ssh = fixture.root.appendingPathComponent("work-ssh")
        try Data("#!/bin/sh\n[ \"$1\" = -G ] && exit 1\nfor last; do :; done\nexec git shell -c \"$last\"\n".utf8).write(to: ssh)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: ssh.path)
        let work = fixture.root.appendingPathComponent("work.gitconfig")
        try Data("[core]\n\tsshCommand = \(ssh.path)\n".utf8).write(to: work)
        try Data("[includeIf \"gitdir:\(fixture.root.lastPathComponent)/mac/\"]\n\tpath = \(work.path)\n".utf8).write(to: fixture.macConfiguration)
        let url = "ssh://git@relay.invalid" + fixture.upstream
        for checkout in [fixture.mac, fixture.hostCheckout] { try await fixture.git(["remote", "set-url", "origin", url], at: checkout) }

        try await fixture.share("work", origin: #require(GitRepositoryOrigin.parse(url)).identityKey)
        try await fixture.git(["fetch", "-q", "origin"], at: fixture.hostCheckout)
        try await fixture.git(["checkout", "-q", "-b", "work"], at: fixture.hostCheckout)
        try await fixture.commit("one", at: fixture.hostCheckout)
        try await fixture.git(["push", "-q", "origin", "work"], at: fixture.hostCheckout)
        #expect(try await fixture.git(["rev-parse", "work"], at: fixture.upstream)
            == fixture.git(["rev-parse", "work"], at: fixture.hostCheckout))
    }

    @MainActor
    @Test("@spec REMOTE-26.36: When a remote launch matches the caller's Git origin and the host creates the worktree, the Mac shall share Git access for that project and branch and offer it to the host, but shall share nothing for an explicit project or a failed creation, and hosts shall send Git requests only to a Mac that connected to them.")
    func sharesAccessWithTheLaunch() async throws {
        let device = RemoteDeviceID(value: "studio")
        let router = RemoteTeamRouter()
        let sent = Requests()
        router.register(deviceID: device, connectionID: UUID(), label: "Studio") { data in
            let request = try JSONDecoder().decode(RemoteTeamRequest.self, from: data)
            await sent.append(request)
            guard case .worktree(let operation) = request else { return try JSONEncoder().encode(RemoteTeamResponse.ok) }
            if operation.operationID == "bad" { return try JSONEncoder().encode(RemoteTeamResponse.error("No space")) }
            return try JSONEncoder().encode(RemoteTeamResponse.worktreeCreate(.init(operationID: operation.operationID,
                state: .pending, worktreePath: "/host/app/.worktrees/work", messageAddress: "")))
        }
        var allowed: [String] = []
        router.allowGitRelay = { _, source, creation in allowed.append(source + ":" + creation.branchName); return .added }
        let origin = try #require(GitRepositoryOrigin.parse("git@github.com:team/app.git"))
        let repo = RepoEntry(path: "/local", displayName: "app", worktrees: [WorktreeEntry(path: "/local", branch: "main")])
        for (id, project) in [("bad", nil), ("explicit", "app"), ("good", nil)] as [(String, String?)] {
            let creation = RemoteWorktreeCreation(callerWorktree: "/local", project: project, worktreeName: "work", branchName: "work",
                existing: false, base: nil, command: nil, agentRuntime: .codex, agentPrompt: nil, operationID: id)
            _ = await router.worktree(target: "Studio", request: .create(creation), repos: [repo], readOrigin: { _ in origin })
        }
        #expect(allowed == ["/local:work"])
        for _ in 0..<200 where await !sent.values.contains(.offerGitRelay(origin)) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await sent.values.filter { $0 == .offerGitRelay(origin) }.count == 1)

        // This Mac dialed Studio, so Studio did not launch anything here.
        guard case .error = await router.relayGit(.close(id: UUID()), to: device) else { Issue.record("Expected refusal"); return }
    }

    @MainActor
    @Test("@spec REMOTE-26.37: If a launch that added Git access for a branch later fails on the host, then the Mac shall withdraw that branch's access without waiting for the caller to check the launch.", .timeLimit(.minutes(1)))
    func withdrawsAccessAfterAFailedLaunch() async throws {
        let router = RemoteTeamRouter()
        router.launchPollInterval = .milliseconds(5)
        router.register(deviceID: .init(value: "studio"), connectionID: UUID(), label: "Studio") { data in
            guard case .worktree(let operation) = try JSONDecoder().decode(RemoteTeamRequest.self, from: data) else {
                return try JSONEncoder().encode(RemoteTeamResponse.ok)
            }
            return try JSONEncoder().encode(RemoteTeamResponse.worktreeCreate(.init(operationID: operation.operationID,
                state: operation.creation == nil ? .failed : .pending, worktreePath: "/host/app/.worktrees/work", messageAddress: "")))
        }
        let origin = try #require(GitRepositoryOrigin.parse("git@github.com:team/app.git"))
        let repo = RepoEntry(path: "/local", displayName: "app", worktrees: [WorktreeEntry(path: "/local", branch: "main")])
        var share = RemoteTeamRouter.GitRelayShare.existing
        var withdrawn: [String] = []
        router.allowGitRelay = { _, _, _ in share }
        router.withdrawGitRelay = { _, creation in withdrawn.append(creation.operationID) }
        for id in ["kept", "failed"] {
            let creation = RemoteWorktreeCreation(callerWorktree: "/local", project: nil, worktreeName: "work", branchName: "work",
                existing: false, base: nil, command: nil, agentRuntime: .codex, agentPrompt: nil, operationID: id)
            _ = await router.worktree(target: "Studio", request: .create(creation), repos: [repo], readOrigin: { _ in origin })
            share = .added
        }
        for _ in 0..<500 where withdrawn.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(withdrawn == ["failed"])

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let relay = ParentGitRelay(directory: directory, processes: DuplexSubprocessScope())
        #expect(try await relay.allow(branch: "work", origin: "github.com/team/app", repositoryPath: "/local", host: Self.host))
        #expect(try await !relay.allow(branch: "work", origin: "github.com/team/app", repositoryPath: "/local", host: Self.host))
        try await relay.withdraw(branch: "work", origin: "github.com/team/app", host: Self.host)
        guard case .error = await relay.handle(.open(id: UUID(), service: .push, origin: "github.com/team/app"), from: Self.host, connection: UUID()) else {
            Issue.record("Access remained"); return
        }
    }

    private actor Requests {
        var values: [RemoteTeamRequest] = []
        func append(_ request: RemoteTeamRequest) { values.append(request) }
    }

    private static func executable() -> URL {
        for bundle in Bundle.allBundles + Bundle.allFrameworks {
            var directory = bundle.bundleURL
            for _ in 0..<6 {
                directory.deleteLastPathComponent()
                let candidate = directory.appendingPathComponent("graftty-cli")
                if FileManager.default.isExecutableFile(atPath: candidate.path) { return candidate }
            }
        }
        preconditionFailure("The package's graftty-cli executable must be built beside its test bundle.")
    }
}
