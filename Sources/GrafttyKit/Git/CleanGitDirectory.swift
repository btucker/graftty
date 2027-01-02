import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Stands in for a project's shared Git directory. Its configuration holds only settings that cannot make
/// Git run a program or write elsewhere, and everything else links to the project. Git never opens the project's own configuration,
/// so a container gains nothing by changing it while a command starts.
struct CleanGitDirectory: Sendable {
    struct Setting: Hashable, Sendable {
        let key: String
        /// Git reads a key without a value as true.
        let value: String?
    }

    let url: URL
    private let original: [Setting]

    func remove() { try? FileManager.default.removeItem(at: url) }

    /// Git saves a new branch's upstream and the format of relative worktree links to the copy.
    func saveNewSettings(to repository: String) async throws {
        let current = try await Self.settings(in: url.appendingPathComponent("config"), using: CLIRunner(), timeout: nil)
        for setting in current where !original.contains(setting) && Self.isAllowed(setting.key) {
            _ = try await GitRunner.run(args: ["config", "--local", "--replace-all", "--", setting.key, setting.value ?? "true"], at: repository)
        }
    }

    fileprivate struct Source: Equatable { let shared, worktree: Data? }

    fileprivate static func source(for checkout: DevContainerProjects.Checkout) throws -> Source {
        Source(shared: try contents(of: checkout.commonDirectory + "/config"),
               worktree: try contents(of: checkout.gitDirectory + "/config.worktree"))
    }

    static func make(for checkout: DevContainerProjects.Checkout, using runner: CLIRunner, timeout: Duration?) async throws -> Self {
        try await make(for: checkout, from: source(for: checkout), using: runner, timeout: timeout)
    }

    fileprivate static func make(
        for checkout: DevContainerProjects.Checkout, from source: Source, using runner: CLIRunner, timeout: Duration?
    ) async throws -> Self {
        let files = FileManager.default
        let url = files.temporaryDirectory.appendingPathComponent("graftty-git-" + UUID().uuidString)
        try files.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            let config = url.appendingPathComponent("config")
            func settings(_ data: Data?) async throws -> [Setting] {
                guard let data else { return [] }
                try data.write(to: config)
                return try await Self.settings(in: config, using: runner, timeout: timeout)
            }
            let shared = try await settings(source.shared).filter { isAllowed($0.key) }
            let worktree = try await settings(source.worktree).filter { sparseKeys.contains($0.key) }
            try Data((shared + worktree).map(line).joined().utf8).write(to: config)
            for name in ["info", "logs", "worktrees"] {
                try files.createDirectory(atPath: checkout.commonDirectory + "/" + name, withIntermediateDirectories: true)
            }
            // `shallow` and `packed-refs` may not exist yet. Git then creates them through the link.
            for name in ["HEAD", "info", "lfs", "logs", "objects", "packed-refs", "refs", "reftable", "shallow", "worktrees"] {
                try files.createSymbolicLink(atPath: url.appendingPathComponent(name).path,
                                             withDestinationPath: checkout.commonDirectory + "/" + name)
            }
            return Self(url: url, original: shared + worktree)
        } catch {
            try? files.removeItem(at: url)
            throw error
        }
    }

    private static func settings(in file: URL, using runner: CLIRunner, timeout: Duration?) async throws -> [Setting] {
        let output = try await runner.run(command: "git", args: ["config", "--file", file.path, "--no-includes", "--null", "--list"],
                                          at: file.deletingLastPathComponent().path, timeout: timeout)
        return output.stdout.split(separator: "\0").map {
            let parts = $0.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
            return Setting(key: String(parts[0]), value: parts.count == 2 ? String(parts[1]) : nil)
        }
    }

    private static func line(_ setting: Setting) -> String {
        let parts = setting.key.split(separator: ".", omittingEmptySubsequences: false)
        func quoted(_ text: String) -> String {
            "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
                .replacingOccurrences(of: "\n", with: "\\n") + "\""
        }
        let subsection = parts.count > 2 ? " " + quoted(parts.dropFirst().dropLast().joined(separator: ".")) : ""
        return "[\(parts[0])\(subsection)]\n\t\(parts.last ?? "")" + (setting.value.map { " = " + quoted($0) } ?? "") + "\n"
    }

    private static let sparseKeys: Set = ["core.sparsecheckout", "core.sparsecheckoutcone", "index.sparse"]
    private static let allowedKeys = sparseKeys.union([
        "branch.autosetupmerge", "branch.autosetuprebase", "commit.gpgsign", "core.autocrlf", "core.bare", "core.bigfilethreshold",
        "core.eol", "core.filemode", "core.ignorecase", "core.logallrefupdates", "core.longpaths", "core.precomposeunicode",
        "core.protecthfs", "core.protectntfs", "core.quotepath", "core.repositoryformatversion", "core.safecrlf",
        "core.sharedrepository", "core.symlinks", "diff.algorithm", "diff.renames", "fetch.prune", "gpg.format", "http.extraheader",
        "http.followredirects", "http.postbuffer", "http.proxy", "http.sslverify", "http.version", "index.version",
        "merge.conflictstyle", "merge.ff", "merge.renames", "pull.ff", "pull.rebase", "push.autosetupremote", "push.default",
        "status.showuntrackedfiles", "user.email", "user.name", "user.signingkey",
    ])
    private static let allowedNamedKeys: [String: Set<String>] = [
        "branch": ["description", "merge", "pushremote", "rebase", "remote"],
        "credential": ["usehttppath", "username"],
        "http": ["extraheader", "followredirects", "postbuffer", "proxy", "sslverify", "version"],
        "remote": ["fetch", "partialclonefilter", "promisor", "prune", "push", "pushurl", "tagopt", "url"],
        "url": ["insteadof", "pushinsteadof"],
    ]

    static func isAllowed(_ key: String) -> Bool {
        let parts = key.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard let section = parts.first, let name = parts.last, parts.count > 1 else { return false }
        switch section {
        // Git must see every extension so that it refuses a format it does not know.
        case "extensions": return name != "worktreeconfig"
        default: return parts.count == 2 ? allowedKeys.contains(key) : allowedNamedKeys[section]?.contains(name) == true
        }
    }

    /// Reads a file that a container may replace with a link, a pipe or something very large.
    static func contents(of path: String) throws -> Data? {
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else {
            if errno == ENOENT || errno == ENOTDIR { return nil }
            throw CocoaError(.fileReadUnknown, userInfo: [NSFilePathErrorKey: path])
        }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var status = stat()
        guard fstat(descriptor, &status) == 0, status.st_mode & S_IFMT == S_IFREG, status.st_size <= 1 << 20 else {
            throw CocoaError(.fileReadUnknown, userInfo: [NSFilePathErrorKey: path])
        }
        return try file.read(upToCount: 1 << 20) ?? Data()
    }
}

/// Reuses a copy until the settings that it came from change.
actor CleanGitDirectories {
    static let shared = CleanGitDirectories()
    private struct Entry { let source: CleanGitDirectory.Source; let copy: CleanGitDirectory; let previous: CleanGitDirectory? }
    private var entries: [DevContainerProjects.Checkout: Entry] = [:]

    func path(for checkout: DevContainerProjects.Checkout, using runner: CLIRunner, timeout: Duration?) async throws -> String {
        let source = try CleanGitDirectory.source(for: checkout)
        if let entry = entries[checkout], entry.source == source,
           FileManager.default.fileExists(atPath: entry.copy.url.appendingPathComponent("config").path) { return entry.copy.url.path }
        let copy = try await CleanGitDirectory.make(for: checkout, from: source, using: runner, timeout: timeout)
        // A command that started before the change may still be using the last copy.
        let last = entries[checkout]
        last?.previous?.remove()
        entries[checkout] = Entry(source: source, copy: copy, previous: last?.copy)
        return copy.url.path
    }
}
