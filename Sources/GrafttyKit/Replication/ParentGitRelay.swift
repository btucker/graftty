import Foundation
import GrafttyProtocol
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Lets a host fetch and push a project through this Mac's own Git sign-in.
///
/// The host names only a project this Mac already launched work for. Addresses and
/// credentials come from this Mac's checkout and never reach the host. Fetches read
/// a mirror of the upstream repository, so local unpushed branches stay private.
/// A push is accepted only after the upstream repository accepts it.
public actor ParentGitRelay {
    public typealias Peer = RemoteMacConnectionSummary.ID

    struct Grant: Codable, Equatable, Sendable {
        let host: Peer
        let origin: String
        var repositoryPath: String
        var branches: [String]
    }

    private struct Session {
        let peer: Peer
        let connection: UUID
        let origin: String
        let output = GitRelayBuffer()
        let input = GitRelayBuffer()
        var process: DuplexSubprocess?
        var serving: Task<Void, Never>?
        var failure: String?
        var lastUsed = ContinuousClock.now
    }

    private struct Failure: Error { let message: String }

    static let maximumSessions = 32
    private let directory: URL
    private let processes: DuplexSubprocessScope
    private let allowedProtocols: String
    /// Variables for Git commands that contact the upstream repository, as `NAME=value`.
    private let gitEnvironment: [String]
    private let readWait: Duration
    private let idleLimit: Duration
    private var sessions: [UUID: Session] = [:]
    private var refreshes: [String: Task<String?, any Error>] = [:]
    private var grantFile: JSONFileStore<[Grant]> {
        .init(fileURL: directory.appendingPathComponent("grants.json"), posixPermissions: 0o600)
    }

    public init(directory: URL, processes: DuplexSubprocessScope) {
        self.init(directory: directory, processes: processes, allowedProtocols: "https:ssh")
    }

    init(directory: URL, processes: DuplexSubprocessScope, allowedProtocols: String, gitEnvironment: [String] = [],
         readWait: Duration = .seconds(1), idleLimit: Duration = .seconds(60)) {
        self.directory = directory
        self.processes = processes
        self.allowedProtocols = allowedProtocols
        self.gitEnvironment = gitEnvironment
        self.readWait = readWait
        self.idleLimit = idleLimit
    }

    // MARK: Permission

    /// Records a launch that the user approved. Fetching covers the project, pushing only this branch.
    /// Returns whether the branch is newly allowed.
    @discardableResult
    public func allow(branch: String, origin: String, repositoryPath: String, host: Peer) throws -> Bool {
        guard !branch.isEmpty, !branch.unicodeScalars.contains(where: { $0.value <= 32 || $0.value == 127 }) else { return false }
        var grants = try loadGrants()
        var added = true
        if let index = grants.firstIndex(where: { $0.host == host && $0.origin == origin }) {
            grants[index].repositoryPath = repositoryPath
            added = !grants[index].branches.contains(branch)
            if added { grants[index].branches.append(branch) }
        } else {
            grants.append(Grant(host: host, origin: origin, repositoryPath: repositoryPath, branches: [branch]))
        }
        try saveGrants(grants)
        return added
    }

    /// Takes back one branch after its launch failed. The last branch takes the project's access with it.
    public func withdraw(branch: String, origin: String, host: Peer) throws {
        // A running push keeps the branch list it started with.
        for (id, session) in sessions where session.peer == host && session.origin == origin { end(id) }
        var grants = try loadGrants()
        guard let index = grants.firstIndex(where: { $0.host == host && $0.origin == origin }) else { return }
        grants[index].branches.removeAll { $0 == branch }
        if grants[index].branches.isEmpty { grants.remove(at: index) }
        try saveGrants(grants)
    }

    public func revoke(host: Peer) throws {
        for (id, session) in sessions where session.peer == host { end(id) }
        let grants = try loadGrants()
        let kept = grants.filter { $0.host != host }
        if kept != grants { try saveGrants(kept) }
    }

    private func grant(for peer: Peer, origin: String) -> Grant? {
        (try? loadGrants())?.first { $0.host == peer && $0.origin == origin }
    }

    /// A damaged file grants nothing, and must not keep its host from being removed.
    private func loadGrants() throws -> [Grant] { try grantFile.loadMovingAsideCorruptFile() ?? [] }

    private func saveGrants(_ grants: [Grant]) throws {
        try Self.privateDirectory(directory)
        try grantFile.save(grants)
    }

    // MARK: Requests

    public func handle(_ request: GitRelayRequest, from peer: Peer, connection: UUID) async -> GitRelayResponse {
        switch request {
        case .open(let id, let service, let origin):
            if let session = sessions[id] {
                return session.peer == peer && session.connection == connection ? .ok : .error("Invalid Git transfer.")
            }
            guard grant(for: peer, origin: origin) != nil else {
                return .error("This Mac has not shared that project with this host. Launch a worktree for it from the Mac first.")
            }
            guard sessions.count < Self.maximumSessions else { return .error("This Mac is handling too many Git transfers. Retry shortly.") }
            sessions[id] = Session(peer: peer, connection: connection, origin: origin)
            sessions[id]?.serving = Task { await serve(id, service: service) }
            Task { await expireWhenIdle(id) }
            return .ok
        case .read(let id, let offset):
            let deadline = ContinuousClock.now + readWait
            while true {
                guard let session = authorized(id, peer: peer, connection: connection) else { return Self.ended }
                sessions[id]?.lastUsed = .now
                if let failure = session.failure { return .error(failure) }
                let response = session.output.read(offset: offset)
                guard case .data(let data, end: false) = response, data.isEmpty, ContinuousClock.now < deadline else { return response }
                do { try await Task.sleep(for: .milliseconds(10)) } catch { return .retry }
            }
        case .write(let id, let offset, let data, let end):
            guard let session = authorized(id, peer: peer, connection: connection) else { return Self.ended }
            sessions[id]?.lastUsed = .now
            return session.input.write(data, offset: offset, end: end)
        case .close(let id):
            if authorized(id, peer: peer, connection: connection) != nil { end(id) }
            return .ok
        }
    }

    public func closeConnection(_ connection: UUID) {
        for (id, session) in sessions where session.connection == connection { end(id) }
    }

    private static let ended = GitRelayResponse.error("The Git transfer ended.")

    /// Permission can be removed while a transfer runs, so every request checks it.
    private func authorized(_ id: UUID, peer: Peer, connection: UUID) -> Session? {
        guard let session = sessions[id], session.peer == peer, session.connection == connection else { return nil }
        guard grant(for: peer, origin: session.origin) != nil else { end(id); return nil }
        return session
    }

    private func end(_ id: UUID) {
        guard let session = sessions.removeValue(forKey: id) else { return }
        session.serving?.cancel()
        session.output.close()
        session.input.close()
        let process = session.process
        let hooks = hooksDirectory(id)
        Task {
            await process?.stop()
            // Git treats a missing hook as permission, so its process must be gone first.
            try? FileManager.default.removeItem(at: hooks)
        }
    }

    private func expireWhenIdle(_ id: UUID) async {
        while let session = sessions[id] {
            let idle = session.lastUsed.duration(to: .now)
            if idle >= idleLimit { end(id); return }
            try? await Task.sleep(for: idleLimit - idle)
        }
    }

    // MARK: Git

    private func serve(_ id: UUID, service: GitRelayService) async {
        do {
            guard let session = sessions[id], let grant = grant(for: session.peer, origin: session.origin) else { return }
            let mirror = try mirrorDirectory(origin: grant.origin)
            let environment = try await environment(for: grant)
            let defaultBranch = try await refresh(mirror, from: address(of: grant, push: false), environment: environment, for: id)
            var arguments = ["-u", "GIT_PROTOCOL"] + environment + ["git"]
            switch service {
            case .fetch:
                // Without GIT_PROTOCOL, Git serves only commits that a mirrored branch or tag reaches.
                arguments += ["-c", "core.hooksPath=/dev/null", "upload-pack", "--strict", mirror.path]
            case .push:
                // Not every server names its default branch, but the Mac's checkout can know it.
                let known = (try? await GitRunner.run(args: ["symbolic-ref", "--short", "refs/remotes/origin/HEAD"],
                                                      at: grant.repositoryPath, timeout: .seconds(5)))?
                    .trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "/", maxSplits: 1).last.map(String.init)
                let protected = Set(["main", "master", defaultBranch, known].compactMap { $0 })
                let branches = grant.branches.filter { !protected.contains($0) }
                let hooks = try await installHook(id, branches: branches, destination: address(of: grant, push: true))
                arguments += ["-c", "core.hooksPath=" + hooks.path, "-c", "receive.denyDeletes=true",
                              "-c", "receive.denyNonFastForwards=true", "-c", "receive.autogc=false", "receive-pack", mirror.path]
            }
            guard sessions[id] != nil, !Task.isCancelled else {
                try? FileManager.default.removeItem(at: hooksDirectory(id))
                return
            }
            let process = try processes.launch {
                try DuplexSubprocess(executable: URL(fileURLWithPath: "/usr/bin/env"), arguments: arguments,
                                     environment: CLIRunner.enrichedEnvironment())
            }
            sessions[id]?.process = process
            try Self.connect(process, input: session.input, output: session.output)
        } catch {
            sessions[id]?.failure = (error as? Failure)?.message
                ?? "The Mac could not reach this repository. Check that Git works for this project on the Mac."
        }
    }

    /// Reads the address from this Mac's checkout, and only if it is still the shared project.
    private func address(of grant: Grant, push: Bool) async throws -> String {
        let url = try await GitRunner.run(args: ["remote", "get-url"] + (push ? ["--push"] : []) + ["origin"],
                                          at: grant.repositoryPath, timeout: .seconds(5))
            .split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        guard identity(url) == grant.origin else {
            throw Failure(message: "The project's Git address on the Mac has changed. Launch a worktree from the Mac again.")
        }
        return url
    }

    private func identity(_ url: String) -> String? {
        if let origin = GitRepositoryOrigin.parse(url) { return origin.identityKey }
        return allowedProtocols.contains("file") ? url : nil
    }

    /// The Mac's user can choose a sign-in by a checkout's location, such as an SSH key for work projects.
    /// The mirror lies elsewhere, so Git would miss that choice there. The checkout's own configuration
    /// is not read, because a Dev Container can write it.
    private func environment(for grant: Grant) async throws -> [String] {
        let settings = try await CLIRunner().capture(command: "/usr/bin/env", args: gitEnvironment + [
            "git", "config", "--global", "--includes", "--null", "--get-regexp", #"^(core\.sshcommand|credential\..*)$"#,
        ], at: grant.repositoryPath, timeout: .seconds(5)).stdout.split(separator: "\0")
            .map { $0.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false) }.filter { $0.count == 2 }
        return gitEnvironment + ["GIT_ALLOW_PROTOCOL=" + allowedProtocols, "GIT_TERMINAL_PROMPT=0", "GIT_CONFIG_COUNT=\(settings.count)"]
            + settings.enumerated().flatMap { ["GIT_CONFIG_KEY_\($0)=" + $1[0], "GIT_CONFIG_VALUE_\($0)=" + $1[1]] }
    }

    /// Updates the mirror and returns the upstream default branch. Transfers of one project take turns.
    private func refresh(_ mirror: URL, from url: String, environment: [String], for id: UUID) async throws -> String? {
        let previous = refreshes[mirror.path]
        let task = Task { () throws -> String? in
            _ = await previous?.result
            // An unreachable server can hold the queue for minutes, so skip a transfer that ended while it waited.
            guard self.sessions[id] != nil else { throw CancellationError() }
            func git(_ arguments: [String]) async throws -> String {
                try await CLIRunner().run(command: "/usr/bin/env", args: environment + [
                    // Loose refs on a Mac's disk merge branch names that differ only in case.
                    "GIT_DEFAULT_REF_FORMAT=reftable",
                    // Git can be set to refuse a bare repository that it was not told about.
                    "git", "--git-dir=" + mirror.path, "-c", "core.hooksPath=/dev/null",
                ] + arguments, at: mirror.path, timeout: .seconds(900)).stdout
            }
            try Self.privateDirectory(mirror)
            _ = try await git(["init", "--quiet", "--bare", "--template="])
            _ = try await git(["fetch", "--quiet", "--prune", "--no-write-fetch-head", "--", url,
                               "+refs/heads/*:refs/heads/*", "+refs/tags/*:refs/tags/*"])
            let prefix = "ref: refs/heads/"
            let head = try await git(["ls-remote", "--symref", "--", url, "HEAD"])
                .split(whereSeparator: \.isNewline).first { $0.hasPrefix(prefix) }
            guard let branch = head?.dropFirst(prefix.count).split(separator: "\t").first.map(String.init) else { return nil }
            _ = try await git(["symbolic-ref", "HEAD", "refs/heads/" + branch])
            return branch
        }
        refreshes[mirror.path] = task
        return try await task.value
    }

    /// Publishes from Git's receive check, so the host sees success only when the upstream repository accepts the push.
    private func installHook(_ id: UUID, branches: [String], destination: String) throws -> URL {
        let hooks = hooksDirectory(id)
        try Self.privateDirectory(directory)
        try Self.privateDirectory(hooks.deletingLastPathComponent())
        try Self.privateDirectory(hooks)
        let allowed = hooks.appendingPathComponent("branches")
        try Data(branches.map { "refs/heads/" + $0 + "\n" }.joined().utf8).write(to: allowed)
        let quote = WorktreeAgentLaunchCommand.shellLiteral
        let script = """
        #!/bin/sh
        export LC_ALL=C
        set --
        while read -r old new ref; do
          case "$new" in
            *[!0]*) ;;
            *) echo "Graftty: hosts cannot delete branches through the Mac." >&2; exit 1 ;;
          esac
          if ! grep -Fxq -e "$ref" \(quote(allowed.path)); then
            echo "Graftty: this host can push only the branches of worktrees launched from the Mac, and never the default branch." >&2
            exit 1
          fi
          set -- "$@" "$new:$ref"
        done
        [ $# -gt 0 ] || exit 1
        atomic=
        [ $# -eq 1 ] || atomic=--atomic
        # The push updates no refs in this repository.
        unset GIT_QUARANTINE_PATH
        exec git push --quiet $atomic -- \(quote(destination)) "$@"

        """
        let hook = hooks.appendingPathComponent("pre-receive")
        try Data(script.utf8).write(to: hook)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: hook.path)
        return hooks
    }

    private func hooksDirectory(_ id: UUID) -> URL {
        directory.appendingPathComponent("hooks", isDirectory: true).appendingPathComponent(id.uuidString, isDirectory: true)
    }

    private func mirrorDirectory(origin: String) throws -> URL {
        guard let name = origin.addingPercentEncoding(withAllowedCharacters: .alphanumerics), name.utf8.count <= 250 else {
            throw Failure(message: "The project's Git address is too long.")
        }
        try Self.privateDirectory(directory)
        let mirrors = directory.appendingPathComponent("mirrors", isDirectory: true)
        try Self.privateDirectory(mirrors)
        return mirrors.appendingPathComponent(name, isDirectory: true)
    }

    private static func privateDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    /// Each thread owns its own descriptor, so stopping the process cannot redirect a blocked read or write.
    private static func connect(_ process: DuplexSubprocess, input: GitRelayBuffer, output: GitRelayBuffer) throws {
        let reader = fcntl(process.output.fileDescriptor, F_DUPFD_CLOEXEC, 0)
        let writer = fcntl(process.input.fileDescriptor, F_DUPFD_CLOEXEC, 0)
        guard reader >= 0, writer >= 0 else {
            if reader >= 0 { close(reader) }
            if writer >= 0 { close(writer) }
            throw POSIXError(.EMFILE)
        }
        #if canImport(Darwin)
        _ = fcntl(writer, F_SETNOSIGPIPE, 1)
        #endif
        // The writer's copy must be the last one, so closing it ends Git's input.
        try? process.input.close()
        Thread.detachNewThread {
            var chunk = [UInt8](repeating: 0, count: 65536)
            while true {
                let count = read(reader, &chunk, chunk.count)
                if count < 0, errno == EINTR { continue }
                guard count > 0, output.append(Data(chunk[0..<count])) else { break }
            }
            output.finish()
            close(reader)
        }
        Thread.detachNewThread {
            let handle = FileHandle(fileDescriptor: writer, closeOnDealloc: false)
            while let data = input.next() {
                do { try handle.write(contentsOf: data) } catch { input.close(); break }
            }
            close(writer)
        }
    }
}
