import Foundation
import GrafttyProtocol

/// A directory-only plugin has no registry URL the runner can install. Copy the
/// native package under its manifest root, never its enclosing marketplace or home.
enum RemotePluginPackage {
    struct File: Codable, Sendable {
        let path: String
        let bytes: Data
        let executable: Bool
    }

    static func manifest(_ provider: TeamHookRuntime) -> String {
        switch provider {
        case .claude: ".claude-plugin/plugin.json"
        case .codex: ".codex-plugin/plugin.json"
        case .antigravity: "plugin.json"
        }
    }

    private static func manifests(_ provider: TeamHookRuntime) -> [String] {
        if provider == .antigravity { return [manifest(provider), ".antigravity-plugin/plugin.json", ".gemini-plugin/plugin.json"] }
        return [manifest(provider)]
    }

    static func capture(path: String?, provider: TeamHookRuntime, name: String, budget: Int) throws -> [File] {
        guard let path, path.hasPrefix("/") else { throw invalidPackage }
        let fm = FileManager.default
        let root = try SkillFileIO.physical(URL(fileURLWithPath: path))
        let fd = try SkillFileIO.openDirectory(root)
        defer { GrafttyPOSIX.close(fd) }
        let manifestPath = try manifests(provider).first { try SkillFileIO.attributesIfPresent(root.appendingPathComponent($0)) != nil }
        if let manifestPath {
            let bytes = try SkillFileIO.read(directory: fd, path: manifestPath, maximum: 256 * 1024).bytes
            try validateManifest(bytes, name: name)
        } else if provider != .claude {
            throw invalidPackage
        }
        var failed = false
        guard let entries = fm.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                                          errorHandler: { _, _ in failed = true; return false }) else { throw invalidPackage }
        var files: [File] = []
        var remaining = budget
        var nodes = 0
        for case let file as URL in entries {
            nodes += 1
            guard nodes <= 8192 else { throw invalidPackage }
            if file.lastPathComponent == ".git" || file.lastPathComponent == ".DS_Store" { entries.skipDescendants(); continue }
            let relative = String(file.path.dropFirst(root.path.count + 1))
            try validatePath(relative)
            let attributes = try file.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard attributes.isSymbolicLink != true else { throw invalidPackage }
            if attributes.isDirectory == true { continue }
            guard files.count < RemoteSkillSnapshot.Limits().maxFiles else { throw invalidPackage }
            let data = try SkillFileIO.read(directory: fd, path: relative, maximum: min(remaining, RemoteSkillSnapshot.Limits().maxFileBytes))
            try RemoteSkillSnapshot.checkContent(path: relative, bytes: data.bytes)
            remaining -= data.bytes.count
            files.append(File(path: relative, bytes: data.bytes, executable: data.executable))
        }
        guard !failed, !files.isEmpty else { throw invalidPackage }
        return files.sorted { $0.path < $1.path }
    }

    private static let invalidPackage = RemoteSkillError("Invalid or unsupported local plugin package.")

    private static func validatePath(_ path: String) throws {
        let parts = path.components(separatedBy: "/")
        guard path.utf8.count <= 1024, parts.count <= 32, !path.contains("\\"),
              !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }),
              !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { throw invalidPackage }
        let privateNames = [".netrc", ".npmrc", ".pypirc", ".git-credentials", ".claude", ".codex", ".gemini", ".gnupg"]
        guard !parts.contains(where: { privateNames.contains($0.lowercased()) }) else { throw invalidPackage }
        try RemoteSkillSnapshot.checkContent(path: path, bytes: Data())
    }

    private static func validateManifest(_ data: Data?, name: String) throws {
        guard let data, let json = try JSONSerialization.jsonObject(with: data) as? [String: Any], json["name"] as? String == name else {
            throw invalidPackage
        }
    }

    /// Publish an immutable plugin revision before referencing it in a native catalog.
    static func materialize(_ files: [File], provider: TeamHookRuntime, name: String, in parent: URL) throws -> URL {
        let limits = RemoteSkillSnapshot.Limits()
        guard !files.isEmpty, files.count <= limits.maxFiles, RemoteProjectEnvironment.validName(name) else { throw invalidPackage }
        let manifestBytes = manifests(provider).lazy.compactMap { path in files.first { $0.path == path }?.bytes }.first
        if provider != .claude || manifestBytes != nil {
            try validateManifest(manifestBytes, name: name)
        }
        let fm = FileManager.default
        try fm.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let stage = parent.appendingPathComponent(".stage-" + UUID().uuidString)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: stage) }
        var remaining = limits.maxTotalBytes
        var paths = Set<String>()
        for file in files {
            try validatePath(file.path)
            guard paths.insert(file.path.lowercased()).inserted, file.bytes.count <= min(remaining, limits.maxFileBytes) else { throw invalidPackage }
            try RemoteSkillSnapshot.checkContent(path: file.path, bytes: file.bytes)
            remaining -= file.bytes.count
            let url = stage.appendingPathComponent(file.path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try file.bytes.write(to: url, options: .withoutOverwriting)
            try fm.setAttributes([.posixPermissions: file.executable ? 0o700 : 0o600], ofItemAtPath: url.path)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let revision = try RemoteSkillSnapshot.digest(encoder.encode(files))
        let destination = parent.appendingPathComponent(revision)
        if !fm.fileExists(atPath: destination.path) { try fm.moveItem(at: stage, to: destination) }
        return destination
    }

    static func addToCatalog(package: URL, name: String, market: String, provider: TeamHookRuntime, root: URL) throws {
        let codex = provider == .codex
        let file = root.appendingPathComponent(codex ? ".agents/plugins/marketplace.json" : ".claude-plugin/marketplace.json")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        var plugins: [[String: Any]] = []
        if FileManager.default.fileExists(atPath: file.path) {
            guard let catalog = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any],
                  let prior = catalog["plugins"] as? [[String: Any]] else { throw invalidPackage }
            plugins = prior.filter { $0["name"] as? String != name }
        }
        let path = "./packages/" + package.lastPathComponent
        let source: Any = codex ? ["source": "local", "path": path] as Any : path
        plugins.append(["name": name, "source": source])
        let catalog: [String: Any] = ["name": market, "owner": ["name": market], "plugins": plugins]
        try JSONSerialization.data(withJSONObject: catalog, options: [.sortedKeys]).write(to: file, options: .atomic)
    }
}
