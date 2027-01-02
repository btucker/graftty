import Foundation

/// Projects whose Git settings a Dev Container has been able to change.
final class DevContainerProjects: @unchecked Sendable {
    static let shared = DevContainerProjects()
    private let lock = NSLock()
    private var repositories: Set<String> = []

    func insert(_ repository: String) {
        lock.withLock { _ = repositories.insert(CanonicalPath.canonicalize(repository)) }
    }

    func contains(_ repository: String) -> Bool {
        lock.withLock { repositories.contains(CanonicalPath.canonicalize(repository)) }
    }

    struct Checkout: Hashable { let commonDirectory, gitDirectory: String }

    /// A container can replace its worktree's `.git` file, so a folder inside the project counts whatever that file says.
    func checkout(at directory: String) -> Checkout? {
        let repositories = lock.withLock { self.repositories }
        guard !repositories.isEmpty else { return nil }
        let directory = CanonicalPath.canonicalize(directory)
        let gitDirectory = Self.gitDirectory(above: directory)
        func isInside(_ path: String, _ parent: String) -> Bool { path == parent || path.hasPrefix(parent + "/") }
        let containing = repositories.filter { isInside(directory, $0) }.max { $0.count < $1.count }
        if let containing {
            let common = Self.commonDirectory(of: containing)
            return Checkout(commonDirectory: common, gitDirectory: gitDirectory ?? common)
        }
        guard let gitDirectory else { return nil }
        return repositories.lazy.map(Self.commonDirectory).first { isInside(gitDirectory, $0) }
            .map { Checkout(commonDirectory: $0, gitDirectory: gitDirectory) }
    }

    private static func commonDirectory(of repository: String) -> String {
        guard let gitDirectory = gitDirectory(above: repository) else { return repository }
        guard let common = text(gitDirectory + "/commondir") else { return gitDirectory }
        return resolve(common, in: gitDirectory)
    }

    private static func gitDirectory(above directory: String) -> String? {
        var folder = directory
        while true {
            let path = (folder as NSString).appendingPathComponent(".git")
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) {
                if isDirectory.boolValue { return CanonicalPath.canonicalize(path) }
                guard let link = text(path), link.hasPrefix("gitdir: ") else { return nil }
                return resolve(String(link.dropFirst("gitdir: ".count)), in: folder)
            }
            guard folder != "/", !folder.isEmpty else { return nil }
            folder = (folder as NSString).deletingLastPathComponent
        }
    }

    private static func text(_ path: String) -> String? {
        (try? CleanGitDirectory.contents(of: path)).flatMap { $0 }
            .map { String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    private static func resolve(_ path: String, in folder: String) -> String {
        CanonicalPath.canonicalize(path.hasPrefix("/") ? path : (folder as NSString).appendingPathComponent(path))
    }
}
