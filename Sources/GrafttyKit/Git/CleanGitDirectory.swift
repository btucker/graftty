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
    private let commonDirectory: String
    private let shared, worktree, newWorktree: [Setting]

    func remove() { try? FileManager.default.removeItem(at: url) }

    /// Git saves a new branch's upstream and the format of relative worktree links to the copy.
    /// It also gives a new worktree all settings of the one that it came from, which the copy leaves out or merges into its own.
    func saveNewSettings(to repository: String, worktree path: String) async throws {
        try nameProject(in: path + "/.git")
        let current = try await Self.settings(in: url.appendingPathComponent("config"), using: CLIRunner(), timeout: nil)
        for setting in current where !(shared + worktree).contains(setting) && Self.isAllowed(setting) {
            _ = try await GitRunner.run(args: ["config", "--local", "--replace-all", "--", setting.key, setting.value ?? "true"], at: repository)
        }
        if !newWorktree.isEmpty { try saveWorktreeSettings(at: path) }
    }

    /// `git config` would follow a link that a container puts here, which could lead to the user's own configuration.
    private func saveWorktreeSettings(at path: String) throws {
        let link = String(decoding: try Self.contents(of: path + "/.git") ?? Data(), as: UTF8.self)
        let name = (link.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).lastPathComponent
        var folder = try Self.openRefusingLinks(commonDirectory, O_RDONLY | O_DIRECTORY)
        for part in ["worktrees", name] { folder = try Self.openRefusingLinks(part, in: folder, O_RDONLY | O_DIRECTORY) }
        try Self.openRefusingLinks("config.worktree", in: folder, O_WRONLY | O_CREAT | O_EXCL)
            .write(contentsOf: Data(newWorktree.map(Self.line).joined().utf8))
    }

    private static func openRefusingLinks(_ name: String, in folder: FileHandle? = nil, _ flags: Int32) throws -> FileHandle {
        let descriptor = openat(folder?.fileDescriptor ?? AT_FDCWD, name, flags | O_NOFOLLOW | O_CLOEXEC, 0o644)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    /// Git before 2.48 links a new worktree to the copy, which is about to be deleted.
    private func nameProject(in link: String) throws {
        let text = try Self.contents(of: link).map { String(decoding: $0, as: UTF8.self) }
        guard let text, let copy = text.range(of: "/" + url.lastPathComponent + "/") else { return }
        // A container may replace the file meanwhile. Creating a new one never follows a link.
        try FileManager.default.removeItem(atPath: link)
        try Data("gitdir: \(commonDirectory)/\(text[copy.upperBound...])".utf8)
            .write(to: URL(fileURLWithPath: link), options: .withoutOverwriting)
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
                // `CLIRunner` returns nothing at all when any of the output is not UTF-8.
                try Data(String(decoding: data, as: UTF8.self).utf8).write(to: config)
                return try await Self.settings(in: config, using: runner, timeout: timeout)
            }
            let all = try await settings(source.shared)
            // Git 2.54 and later also accept an address here, and then write every branch to it.
            guard !all.contains(where: { $0.key == "extensions.refstorage" && $0.value?.contains(":") == true }) else {
                throw CocoaError(.fileReadUnknown, userInfo: [NSFilePathErrorKey: checkout.commonDirectory + "/config"])
            }
            let shared = all.filter(isAllowed)
            let readsWorktreeFile = all.last { $0.key == "extensions.worktreeconfig" }
                .map { ["true", "yes", "on", "1"].contains($0.value?.lowercased() ?? "true") } ?? false
            let worktreeFile = readsWorktreeFile ? try await settings(source.worktree) : []
            let worktree = worktreeFile.filter(isAllowedForWorktree)
            try Data((shared + worktree).map(line).joined().utf8).write(to: config)
            // Without this check, polling a deleted project would bring its folder back.
            if files.fileExists(atPath: checkout.commonDirectory + "/HEAD") {
                for name in ["info", "logs", "worktrees"] {
                    try files.createDirectory(atPath: checkout.commonDirectory + "/" + name, withIntermediateDirectories: true)
                }
            }
            // `shallow` and `packed-refs` may not exist yet. Git then creates them through the link.
            for name in ["HEAD", "info", "lfs", "logs", "objects", "packed-refs", "refs", "reftable", "shallow", "worktrees"] {
                try files.createSymbolicLink(atPath: url.appendingPathComponent(name).path,
                                             withDestinationPath: checkout.commonDirectory + "/" + name)
            }
            return Self(url: url, commonDirectory: checkout.commonDirectory, shared: shared, worktree: worktree,
                        newWorktree: worktreeFile.filter { !["core.bare", "core.worktree"].contains($0.key) })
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
                .replacingOccurrences(of: "\n", with: "\\n", options: .literal) + "\""
        }
        let subsection = parts.count > 2 ? " " + quoted(parts.dropFirst().dropLast().joined(separator: ".")) : ""
        return "[\(parts[0])\(subsection)]\n\t\(parts.last ?? "")" + (setting.value.map { " = " + quoted($0) } ?? "") + "\n"
    }

    private static let allowedKeys = Set([
        "branch.autosetupmerge", "branch.autosetuprebase", "commit.gpgsign", "core.attributesfile", "core.autocrlf", "core.bare",
        "core.bigfilethreshold", "core.eol", "core.excludesfile", "core.filemode", "core.ignorecase", "core.logallrefupdates",
        "core.longpaths", "core.precomposeunicode", "core.protecthfs", "core.protectntfs", "core.quotepath",
        "core.repositoryformatversion", "core.safecrlf", "core.sharedrepository", "core.sparsecheckout", "core.sparsecheckoutcone",
        "core.symlinks", "diff.algorithm", "diff.renames", "fetch.prune", "gpg.format", "http.extraheader",
        "http.postbuffer", "http.sslcert", "http.sslkey", "http.version",
        "index.sparse", "index.version", "merge.conflictstyle", "merge.ff", "merge.renames", "pull.ff", "pull.rebase",
        "push.autosetupremote", "push.default", "status.showuntrackedfiles", "user.email", "user.name", "user.signingkey",
    ]).union(lfsKeys)
    /// The settings that Git LFS accepts from a repository's `.lfsconfig` file.
    private static let lfsKeys: Set = [
        "lfs.allowincompletepush", "lfs.fetchexclude", "lfs.fetchinclude", "lfs.gitprotocol", "lfs.locksverify", "lfs.pushurl",
        "lfs.skipdownloaderrors", "lfs.url",
    ]
    private static let allowedNamedKeys: [String: Set<String>] = [
        "branch": ["description", "merge", "pushremote", "rebase", "remote"],
        "credential": ["usehttppath", "username"],
        // A proxy, a trusted authority or a redirect of its own choosing would let a container read the sign-in that Git sends.
        "http": ["extraheader", "postbuffer", "sslcert", "sslkey", "version"],
        "lfs": ["access"],
        // `GIT_ALLOW_PROTOCOL` limits `vcs`. The relay helper reads the names that start with `graftty`.
        "remote": ["fetch", "grafttyorigin", "grafttyparent", "lfspushurl", "lfsurl", "partialclonefilter", "promisor", "prune", "push",
                   "pushurl", "tagopt", "url", "vcs"],
        "url": ["insteadof", "pushinsteadof"],
    ]

    private static func isAllowed(_ setting: Setting) -> Bool {
        isAllowed(setting.key) && !canHideAnother(setting)
            // Git sends any other header along with the user's sign-in, and `Host` can take both to another site on the same server.
            && (!setting.key.hasSuffix(".extraheader") || setting.value?.lowercased().hasPrefix("authorization:") == true)
    }

    /// Git LFS before 3.8.1 starts a new setting at each line break and ends a setting's name at the first `=`.
    /// A line break in a header also starts a new request, which can carry the user's sign-in to an address in the header.
    private static func canHideAnother(_ setting: Setting) -> Bool {
        setting.value?.rangeOfCharacter(from: .newlines) != nil
            // Names of branches and remotes may contain `=`, and Git LFS finds nothing harmful under these two.
            || setting.key.contains("=") && !setting.key.hasPrefix("branch.") && !setting.key.hasPrefix("remote.")
    }

    private static func isAllowed(_ key: String) -> Bool {
        let parts = key.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard let section = parts.first, let name = parts.last, parts.count > 1 else { return false }
        switch section {
        // Git must see every extension so that it refuses a format it does not know.
        case "extensions": return name != "worktreeconfig"
        default: return parts.count == 2 ? allowedKeys.contains(key) : allowedNamedKeys[section]?.contains(name) == true
        }
    }

    /// The repository's format and whether it is bare concern every worktree, so Git does not copy them to a new one.
    private static func isAllowedForWorktree(_ setting: Setting) -> Bool {
        isAllowed(setting) && !setting.key.hasPrefix("extensions.") && !["core.bare", "core.repositoryformatversion"].contains(setting.key)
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
    private struct Entry { let source: CleanGitDirectory.Source; let copy: Task<CleanGitDirectory, Error> }
    private var entries: [DevContainerProjects.Checkout: Entry] = [:]

    func path(for checkout: DevContainerProjects.Checkout, using runner: CLIRunner, timeout: Duration?) async throws -> String {
        let source = try CleanGitDirectory.source(for: checkout)
        if let entry = entries[checkout], entry.source == source, let url = try? await entry.copy.value.url,
           FileManager.default.fileExists(atPath: url.appendingPathComponent("config").path) { return url.path }
        let copy = Task { try await CleanGitDirectory.make(for: checkout, from: source, using: runner, timeout: timeout) }
        if let last = entries.updateValue(Entry(source: source, copy: copy), forKey: checkout) {
            Task {
                // Commands that started before the change may still be using the last copy. The longest time limit is 10 minutes.
                try? await Task.sleep(for: .seconds(900))
                try? await last.copy.value.remove()
            }
        }
        return try await copy.value.url.path
    }
}
