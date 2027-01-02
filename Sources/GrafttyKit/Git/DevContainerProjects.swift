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
        let containing = repositories.filter { Self.isInside(directory, $0) }.max { $0.count < $1.count }
        // A container can replace an outside worktree's folder in the Git directory with a link into the project.
        guard let project = containing ?? gitDirectory.flatMap({ linked in
            repositories.first { Self.isInside(linked, $0) || Self.isInside(linked, Self.commonDirectory(of: $0)) }
        }) else { return nil }
        let common = Self.commonDirectory(for: gitDirectory, in: project)
        return Checkout(commonDirectory: common, gitDirectory: gitDirectory ?? common)
    }

    private static func isInside(_ path: String, _ parent: String) -> Bool { path == parent || path.hasPrefix(parent + "/") }

    /// A submodule, or another repository inside the project, has its own branches and objects.
    private static func commonDirectory(for gitDirectory: String?, in project: String) -> String {
        let common = commonDirectory(of: project)
        guard let gitDirectory else { return common }
        let isLinkedWorktree = (gitDirectory as NSString).deletingLastPathComponent == common + "/worktrees"
        guard gitDirectory != common, !isLinkedWorktree, isInside(gitDirectory, common) || isInside(gitDirectory, project) else { return common }
        let shared = sharedDirectory(of: gitDirectory)
        // A container can write `commondir`, so it must not lead to another repository on this computer.
        return isInside(shared, common) || isInside(shared, project) ? shared : common
    }

    private static func commonDirectory(of repository: String) -> String {
        guard let gitDirectory = gitDirectory(above: repository) else { return repository }
        // Git writes `commondir` only for linked worktrees, but a container can write one here.
        return gitDirectory == CanonicalPath.canonicalize(repository + "/.git") ? gitDirectory : sharedDirectory(of: gitDirectory)
    }

    private static func sharedDirectory(of gitDirectory: String) -> String {
        text(gitDirectory + "/commondir").map { resolve($0, in: gitDirectory) } ?? gitDirectory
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
