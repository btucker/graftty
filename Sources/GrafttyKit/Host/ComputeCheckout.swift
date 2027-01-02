import Foundation
import GrafttyProtocol
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// @spec REMOTE-13.91
/// When an agent offers independent work, the application shall use a private verified working copy, preserve the relative directory and arguments, exclude ignored files, and leave subsequent edits untouched.
public enum ComputeCheckout {
    enum Failure: Error { case incompatible, unstable, large, sensitive }
    static let limit = 2 * 1024 * 1024
    private static let environment = [
        "PATH": CLIRunner.enrichedEnvironment()["PATH"] ?? "/usr/bin:/bin",
        "HOME": FileManager.default.homeDirectoryForCurrentUser.path,
        "LANG": "en_US.UTF-8", "GIT_TERMINAL_PROMPT": "0", "GIT_NO_LAZY_FETCH": "1"
    ]

    private static func temporaryDirectory() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("compute-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                              attributes: [.posixPermissions: 0o700])
        return folder
    }

    private struct Index {
        let folder: URL
        let objects: String
    }

    private static func git(_ args: [String], at directory: String, index: Index? = nil) async throws -> Data {
        let args = GitIsolation.containerCheckout(for: args, at: directory) == nil ? args : GitIsolation.ignoringSubmoduleFiles(args)
        var env = try await GitIsolation.environment(for: args, at: directory, using: CLIRunner(terminatesOnCancellation: true), timeout: .seconds(20))
            .merging(environment) { $1 }
        if let index {
            env["GIT_INDEX_FILE"] = index.folder.appendingPathComponent("index").path
            env["GIT_OBJECT_DIRECTORY"] = index.folder.appendingPathComponent("objects").path
            env["GIT_ALTERNATE_OBJECT_DIRECTORIES"] = index.objects
        }
        let out = try await Subprocess.run(.init(executable: "/usr/bin/env",
            arguments: ["git"] + GitRunner.arguments(args), directory: directory, environment: env,
            standardInput: URL(fileURLWithPath: "/dev/null"), captureLimit: limit + 1,
            timeout: .seconds(20), timeoutLabel: "git", terminatesOnCancellation: true))
        guard out.status == 0 else { throw Failure.incompatible }
        guard out.stdout.count <= limit else { throw Failure.large }
        return out.stdout
    }

    static func validID(_ id: String) -> Bool {
        (id.utf8.count == 40 || id.utf8.count == 64) && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static func objectID(_ args: [String], at path: String, index: Index? = nil) async throws -> String {
        let data = try await git(args, at: path, index: index)
        let id = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines)
        guard validID(id) else { throw Failure.incompatible }
        return id
    }

    public static func base(at path: String) async throws -> String {
        try await objectID(["rev-parse", "--verify", "HEAD"], at: path)
    }

    public static func capture(at path: String) async throws -> ComputeSnapshot {
        let folder = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        // Keep even temporary blobs for new files out of the user's object store.
        let objects = try await git(["rev-parse", "--path-format=absolute", "--git-path", "objects"], at: path)
        guard let objectPath = String(data: objects.dropLast(), encoding: .utf8),
              objectPath.hasPrefix("/"), !objectPath.contains(":") else { throw Failure.incompatible }
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("objects"), withIntermediateDirectories: false)
        let index = Index(folder: folder, objects: objectPath)
        let base = try await base(at: path)
        guard try await git(["rev-parse", "--show-prefix"], at: path) == Data([10]) else { throw Failure.incompatible }
        // Ask the user's index which paths differ, then read just those paths
        // into a private index. Avoid hashing an entire repository under load.
        func readTree() async throws -> String {
            let tracked = try await git(["diff", "--no-ext-diff", "--no-textconv", "--name-only",
                                         "--no-renames", "-z", base, "--"], at: path)
            let added = try await git(["ls-files", "--others", "--exclude-standard", "-z"], at: path)
            let paths = tracked + added
            let names = paths.split(separator: 0)
            guard names.count <= 2048 else { throw Failure.large }
            var budget = 16 * 1024 * 1024
            for bytes in names {
                guard let name = String(data: bytes, encoding: .utf8) else { throw Failure.incompatible }
                let components = name.lowercased().split(separator: "/")
                guard let file = components.last, !file.hasPrefix(".env"), !file.hasSuffix(".pem"),
                      !file.hasSuffix(".key"), !["id_rsa", "id_ed25519", ".netrc", ".npmrc", "credentials"].contains(file),
                      Set(components).isDisjoint(with: [".graftty", ".ssh", ".aws", ".codex", ".claude"])
                else { throw Failure.sensitive }
                let url = URL(fileURLWithPath: path).appendingPathComponent(name)
                var info = stat()
                guard lstat(url.path, &info) == 0 else {
                    if errno == ENOENT { continue }
                    throw Failure.incompatible
                }
                let kind = info.st_mode & S_IFMT
                guard kind == S_IFREG || kind == S_IFLNK, info.st_size >= 0, info.st_size <= budget
                else { throw Failure.large }
                budget -= Int(info.st_size)
            }
            _ = try await git(["read-tree", base], at: path, index: index)
            if !paths.isEmpty {
                let file = folder.appendingPathComponent("paths")
                try paths.write(to: file)
                _ = try await git(["--literal-pathspecs", "add", "-A", "--pathspec-file-nul",
                                   "--pathspec-from-file=" + file.path], at: path, index: index)
            }
            return try await objectID(["write-tree"], at: path, index: index)
        }
        let tree = try await readTree()
        let patch = try await git(["diff", "--binary", "--full-index", "--no-renames", "--no-ext-diff",
                                   "--no-textconv", "--src-prefix=a/", "--dst-prefix=b/", base, tree], at: path, index: index)
        guard try await readTree() == tree,
              try await self.base(at: path) == base else { throw Failure.unstable }
        return .init(base: base, tree: tree, patch: patch)
    }

    static func execute(repository: String, snapshot: ComputeSnapshot, directory: String,
                        arguments: [String], authorized: @Sendable () async -> Bool = { true }) async throws -> ComputeResult {
        guard validID(snapshot.base), validID(snapshot.tree), snapshot.patch.count <= limit,
              !directory.hasPrefix("/"), !directory.contains("\0"), !directory.split(separator: "/").contains(".."),
              let first = arguments.first, !first.isEmpty, !first.hasPrefix("-"), !first.contains("="),
              arguments.allSatisfy({ !$0.contains("\0") }), arguments.reduce(0, { $0 + $1.utf8.count + 1 }) <= 32768
        else { throw Failure.incompatible }
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let checkout = root.appendingPathComponent("source")
        _ = try await git(["clone", "--local", "--shared", "--no-checkout", "--", repository, checkout.path], at: root.path)
        _ = try await git(["checkout", "--detach", snapshot.base], at: checkout.path)
        if !snapshot.patch.isEmpty {
            let patch = root.appendingPathComponent("changes")
            try snapshot.patch.write(to: patch, options: .withoutOverwriting)
            _ = try await git(["apply", "--index", "--binary", "--whitespace=nowarn", patch.path], at: checkout.path)
        }
        guard try await objectID(["write-tree"], at: checkout.path) == snapshot.tree else { throw Failure.incompatible }
        let cwd = checkout.appendingPathComponent(directory).resolvingSymlinksInPath().path
        let base = checkout.resolvingSymlinksInPath().path
        guard cwd == base || cwd.hasPrefix(base + "/"), await authorized() else { throw Failure.incompatible }
        let out = try await Subprocess.run(.init(executable: "/usr/bin/env", arguments: arguments, directory: cwd,
            environment: environment, standardInput: URL(fileURLWithPath: "/dev/null"),
            captureLimit: 64 * 1024, timeout: .seconds(3600), timeoutLabel: "compute", terminatesOnCancellation: true))
        return .init(exitCode: out.status, stdout: out.stdout, stderr: out.stderr)
    }
}
