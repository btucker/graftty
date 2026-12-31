import Foundation
import GrafttyProtocol

/// The host's half of Git access through the parent Mac.
public enum GitRelayCheckout {
    static let helper = "graftty"
    static let parentKey = "remote.origin.grafttyparent"
    static let originKey = "remote.origin.grafttyorigin"

    private static let addressPrefix = helper + "::"

    enum Access { case push, read, none }
    enum Route { case everything, pushes }

    /// Sends through the parent only what this host cannot do with its own Git access.
    public static func configure(repositoryPath: String, origin: String, parent: RemoteDeviceID, cliPath: String) async throws {
        switch try await access(repositoryPath, origin: origin) {
        case .push: try await connectDirectly(repositoryPath)
        case .read: try await useParent(parent, for: .pushes, origin: origin, repositoryPath: repositoryPath, cliPath: cliPath)
        case .none: try await useParent(parent, origin: origin, repositoryPath: repositoryPath, cliPath: cliPath)
        }
    }

    static func useParent(_ parent: RemoteDeviceID, for route: Route = .everything, origin: String,
                          repositoryPath: String, cliPath: String) async throws {
        try await connectDirectly(repositoryPath)
        var route = (key: "remote.origin.vcs", value: helper, pushes: route == .pushes)
        // A push address that the user chose stays in place, so all traffic takes the route instead.
        if route.pushes, try await config(["--get", "remote.origin.pushurl"], at: repositoryPath) == nil,
           let url = try await config(["--get", "remote.origin.url"], at: repositoryPath) {
            route = ("remote.origin.pushurl", addressPrefix + url, true)
        }
        for (key, value) in [
            (parentKey, parent.value), (originKey, origin),
            // Git runs `git remote-graftty` for this remote. An alias needs no installed program on PATH.
            ("alias.remote-" + helper, "!" + WorktreeAgentLaunchCommand.shellLiteral(cliPath) + " internal git-relay"),
            (route.key, route.value),
        ] {
            _ = try await GitRunner.run(args: ["config", "--local", "--replace-all", key, value], at: repositoryPath, timeout: .seconds(5))
        }
    }

    /// Removes only the settings that Graftty added.
    private static func connectDirectly(_ repositoryPath: String) async throws {
        guard let key = try await routeKey(repositoryPath) else { return }
        for key in [key, parentKey, originKey] {
            _ = try await config(["--unset-all", key], at: repositoryPath)
        }
    }

    private static func routeKey(_ repositoryPath: String) async throws -> String? {
        if try await config(["--get", "remote.origin.vcs"], at: repositoryPath) == helper { return "remote.origin.vcs" }
        let pushURL = try await config(["--get", "remote.origin.pushurl"], at: repositoryPath)
        return pushURL?.hasPrefix(addressPrefix) == true ? "remote.origin.pushurl" : nil
    }

    /// How a person on the host can stop using the Mac, such as after it was unpaired.
    public static func directConnectionHint(repositoryPath: String) async -> String? {
        guard let key = try? await routeKey(repositoryPath) else { return nil }
        return "To connect to origin directly instead, run: git config --unset-all " + key
    }

    /// Replies at once, because checking the host's own sign-in can take longer than a team request.
    public static func accept(_ origin: GitRepositoryOrigin, repos: [RepoEntry], parent: RemoteDeviceID, cliPath: String) -> RemoteTeamResponse {
        Task {
            do {
                for repo in try await origin.matchingCheckouts(in: repos, using: { try await GitRepositoryOrigin.detect(repoPath: $0) }) {
                    try await configure(repositoryPath: repo.path, origin: origin.identityKey, parent: parent, cliPath: cliPath)
                }
            } catch {
                NSLog("[Graftty] could not set up Git access through the parent Mac: %@", String(describing: type(of: error)))
            }
        }
        return .ok
    }

    /// Public repositories allow anonymous reads, so only a trial push shows that this host has its own sign-in.
    /// A Dev Container can write the checkout's configuration, and many settings there name a command to run.
    /// The trial therefore starts from an empty repository and contacts only the offered origin.
    /// Throws on a timeout, which says nothing about the host's sign-in.
    private static func access(_ repositoryPath: String, origin: String) async throws -> Access {
        var url = try await GitRunner.run(args: ["remote", "get-url", "--push", "origin"], at: repositoryPath, timeout: .seconds(5))
            .split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        if url.hasPrefix(addressPrefix) { url.removeFirst(addressPrefix.count) }
        guard identity(url) == origin else { return .none }
        let probe = FileManager.default.temporaryDirectory.appendingPathComponent("graftty-access-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: probe, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: probe) }
        func git(_ arguments: [String]) async throws -> CLIOutput {
            try await CLIRunner().capture(command: "/usr/bin/env", args: [
                "GIT_TERMINAL_PROMPT=0", "GIT_SSH_COMMAND=ssh -o BatchMode=yes", "git", "--git-dir=" + probe.path,
            ] + GitRunner.arguments(arguments, allowSSH: true), at: probe.path, timeout: .seconds(20))
        }
        func object(_ arguments: [String]) async throws -> String {
            try await git(arguments).stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        _ = try await git(["init", "--quiet", "--bare", "--template="])
        let tree = try await object(["hash-object", "-w", "-t", "tree", "/dev/null"])
        let commit = try await object(["-c", "user.name=Graftty", "-c", "user.email=graftty@localhost",
                                       "commit-tree", "-m", "Access check", tree])
        if try await git(["push", "--dry-run", "--quiet", "--", url, commit + ":refs/heads/graftty-access-check"]).exitCode == 0 {
            return .push
        }
        return try await git(["ls-remote", "--quiet", "--", url, "HEAD"]).exitCode == 0 ? .read : .none
    }

    private static func identity(_ url: String) -> String { GitRepositoryOrigin.parse(url)?.identityKey ?? url }

    private static func config(_ arguments: [String], at path: String) async throws -> String? {
        let result = try await GitRunner.capture(args: ["config", "--local"] + arguments, at: path, timeout: .seconds(5))
        let value = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return result.exitCode == 0 && !value.isEmpty ? value : nil
    }

    public static func destination(repositoryPath: String, remote: String, url: String?) async throws -> (parent: String, origin: String) {
        guard remote == "origin", let parent = try await config(["--get", parentKey], at: repositoryPath),
              let origin = try await config(["--get", originKey], at: repositoryPath) else {
            throw GitRelayHelper.Failure("This checkout is not set up to use a Mac's Git access.")
        }
        // The Mac always reaches the project it shared, so a remote changed since then must not go there.
        let current = try await GitRunner.run(args: ["remote", "get-url", "origin"], at: repositoryPath, timeout: .seconds(5))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url, identity(url) == origin, identity(current) == origin else {
            throw GitRelayHelper.Failure("The address of origin is no longer the project that the Mac shared.")
        }
        return (parent, origin)
    }
}

/// Speaks Git's remote-helper protocol on standard input and output.
/// https://git-scm.com/docs/gitremote-helpers
public enum GitRelayHelper {
    public struct Failure: Error, CustomStringConvertible {
        public let description: String
        init(_ description: String) { self.description = description }
    }
    public typealias Send = @Sendable (GitRelayRequest) throws -> GitRelayResponse

    public static func run(origin: String, input: FileHandle = .standardInput, output: FileHandle = .standardOutput,
                           retryDelay: TimeInterval = 0.25, send: @escaping Send) throws {
        while let line = readLine(input) {
            switch line {
            case "capabilities": try output.write(contentsOf: Data("connect\n\n".utf8))
            case "": return
            case _ where line.hasPrefix("connect "):
                guard let service = GitRelayService(rawValue: String(line.dropFirst("connect ".count))) else {
                    throw Failure("Git asked for an operation that the Mac does not offer.")
                }
                try transfer(service, origin: origin, input: input, output: output, retryDelay: retryDelay, send: send)
                return
            default: throw Failure("Unexpected Git request.")
            }
        }
    }

    private static func transfer(_ service: GitRelayService, origin: String, input: FileHandle, output: FileHandle,
                                 retryDelay: TimeInterval, send: @escaping Send) throws {
        let id = UUID()
        /// Every request can be repeated safely, so a busy or briefly unreachable service is retried.
        @Sendable func deliver(_ request: (_ attempt: Int) -> GitRelayRequest) throws -> GitRelayResponse {
            var failures = 0, attempt = 0
            while true {
                do {
                    let response = try send(request(attempt))
                    if case .error(let message) = response { throw Failure(message) }
                    guard response == .retry else { return response }
                } catch let error as Failure {
                    throw error
                } catch {
                    failures += 1
                    if failures == 20 { throw error }
                }
                attempt += 1
                Thread.sleep(forTimeInterval: retryDelay)
            }
        }
        _ = try deliver { _ in .open(id: id, service: service, origin: origin) }
        defer { _ = try? send(.close(id: id)) }
        var offset = 0
        var connected = false
        while true {
            guard case .data(let data, let end) = try deliver({ _ in .read(id: id, offset: offset) }) else {
                throw Failure("Unexpected Git reply from the Mac.")
            }
            if !connected, !data.isEmpty || end {
                // The service speaks first, so its first bytes prove that the Mac reached the repository.
                guard !data.isEmpty else { throw Failure("The Mac could not open this repository.") }
                connected = true
                try output.write(contentsOf: Data("\n".utf8))
                Thread.detachNewThread {
                    var sent = 0
                    var unsent = Data()
                    var limit = GitRelay.maximumChunkBytes
                    while true {
                        if unsent.isEmpty { unsent = readChunk(input) }
                        var chunk = Data()
                        do {
                            _ = try deliver { attempt in
                                // On a slow connection, the same size would miss the reply deadline every time.
                                if attempt > 0 { limit = max(limit / 2, GitRelay.minimumChunkBytes) }
                                chunk = Data(unsent.prefix(limit))
                                return .write(id: id, offset: sent, data: chunk, end: chunk.isEmpty)
                            }
                        } catch {
                            // Git on the Mac would wait for the rest forever, so end the transfer.
                            _ = try? send(.close(id: id))
                            return
                        }
                        if chunk.isEmpty { return }
                        limit = min(limit + GitRelay.minimumChunkBytes / 4, GitRelay.maximumChunkBytes)
                        sent += chunk.count
                        unsent = Data(unsent.dropFirst(chunk.count))
                    }
                }
            }
            try output.write(contentsOf: data)
            offset += data.count
            if end { return }
        }
    }

    /// Reads one byte at a time, because the bytes after a command belong to Git's own protocol.
    private static func readLine(_ input: FileHandle) -> String? {
        var line = Data()
        while let byte = try? input.read(upToCount: 1), let value = byte.first {
            if value == UInt8(ascii: "\n") { return String(decoding: line, as: UTF8.self) }
            line.append(value)
            if line.count > 4096 { return nil }
        }
        return nil
    }

    private static func readChunk(_ input: FileHandle) -> Data {
        var chunk = [UInt8](repeating: 0, count: GitRelay.maximumChunkBytes)
        while true {
            let count = read(input.fileDescriptor, &chunk, chunk.count)
            if count < 0, errno == EINTR { continue }
            return Data(chunk.prefix(max(0, count)))
        }
    }
}
