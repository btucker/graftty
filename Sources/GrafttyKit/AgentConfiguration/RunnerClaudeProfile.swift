import Foundation
import GrafttyProtocol

/// Personal Claude configuration for a single project. The native CLI keeps its
/// normal home for authentication, installed plugins and conversation history.
struct RunnerClaudeProfile: Codable, Equatable, Sendable {
    let settings: Data
    let instructions: Data?
    let skills: RemoteSkillSnapshot
    static let maximumBytes = RemoteSkillSnapshot.maximumEncodedBytes + 1024 * 1024
    private static let textLimit = 256 * 1024

    /// Skills that cannot be copied are left out and listed; settings and instructions problems still fail.
    static func capture(home: URL, claude: URL, workspace: URL) throws -> (profile: Self, skipped: [ClaudeProfileSkippedSkill]) {
        func read(_ name: String) throws -> Data? {
            guard try SkillFileIO.attributesIfPresent(claude.appendingPathComponent(name)) != nil else { return nil }
            let fd = try SkillFileIO.openDirectory(SkillFileIO.physical(claude))
            defer { GrafttyPOSIX.close(fd) }
            return try SkillFileIO.read(directory: fd, path: name, maximum: textLimit).bytes
        }
        var skipped: [ClaudeProfileSkippedSkill] = []
        let skills = try RemoteSkillSnapshot.capture(runtime: .claude, home: home, workspace: workspace,
            environment: ["CLAUDE_CONFIG_DIR": claude.path], userOnly: true,
            skip: { skipped.append(ClaudeProfileSkippedSkill(name: $0, reason: $1)) })
        let profile = try Self(settings: portableSettings(read("settings.json") ?? Data("{}".utf8), receiving: false),
                               instructions: read("CLAUDE.md"), skills: skills)
        try profile.validate()
        return (profile, skipped)
    }

    private static func portableSettings(_ bytes: Data, receiving: Bool) throws -> Data {
        guard bytes.count <= textLimit, let json = try JSONSerialization.jsonObject(with: bytes) as? [String: Any] else {
            throw RemoteSkillError("Claude settings must be a JSON object under 256 KiB.")
        }
        let booleanKeys: Set<String> = ["alwaysThinkingEnabled", "verbose", "showTurnDuration", "spinnerTipsEnabled"]
        let stringKeys: Set<String> = ["model", "effortLevel", "language"]
        var result: [String: Any] = [:]
        for (key, value) in json {
            if booleanKeys.contains(key), let number = value as? NSNumber, String(cString: number.objCType) == "c" {
                result[key] = number.boolValue
            } else if stringKeys.contains(key), let string = value as? String, !string.isEmpty, string.utf8.count <= 128,
                      string.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.union(CharacterSet(charactersIn: " ._-[]")).contains($0) }) {
                result[key] = string
            } else if receiving || booleanKeys.contains(key) || stringKeys.contains(key) {
                throw RemoteSkillError("Unsupported Claude preference value in the profile.")
            }
        }
        return try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    private func validate() throws {
        _ = try Self.portableSettings(settings, receiving: true)
        if let instructions {
            guard instructions.count <= Self.textLimit, String(data: instructions, encoding: .utf8) != nil else {
                throw RemoteSkillError("Claude instructions must be UTF-8 text under 256 KiB.")
            }
            try RemoteSkillSnapshot.checkContent(path: "CLAUDE.md", bytes: instructions)
        }
        guard skills.runtime == .claude, skills.files.allSatisfy({ $0.scope == .user }) else {
            throw RemoteSkillError("Only user-scoped Claude skills belong in this profile.")
        }
        try skills.validate()
    }

    func encoded() throws -> Data {
        try validate()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(self)
        guard data.count <= Self.maximumBytes else { throw RemoteSkillError("Claude profile exceeds the transfer limit.") }
        return data
    }

    static func decode(_ data: Data) throws -> Self {
        guard data.count <= maximumBytes else { throw RemoteSkillError("Claude profile exceeds the transfer limit.") }
        let value = try JSONDecoder().decode(Self.self, from: data)
        try value.validate()
        return value
    }

    /// Each published revision is immutable. Existing panes keep their launch path.
    func install(in folder: URL, revision: String) throws {
        let encoded = try encoded()
        guard RemoteSkillSnapshot.digest(encoded) == revision else { throw RemoteSkillError("Claude profile digest mismatch.") }
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let target = folder.appendingPathComponent(revision, isDirectory: true)
        let stage = folder.appendingPathComponent(".staging-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: stage) }
        var files = skills.files.map { ($0.path, $0.contents, $0.executable) }
        if let instructions { files.append(("CLAUDE.md", instructions, false)) }
        files.append((".graftty-profile.json", encoded, false))
        files.append(("settings.json", settings, false))
        files.append(("bin/claude", Data(Self.launcher.utf8), true))
        for (path, contents, executable) in files {
            let file = stage.appendingPathComponent(path)
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try contents.write(to: file, options: .withoutOverwriting)
            try fm.setAttributes([.posixPermissions: executable ? 0o500 : 0o400], ofItemAtPath: file.path)
        }
        if fm.fileExists(atPath: target.path) {
            guard fm.contentsEqual(atPath: stage.path, andPath: target.path),
                  files.allSatisfy({ fm.isExecutableFile(atPath: target.appendingPathComponent($0.0).path) == $0.2 }) else {
                throw RemoteSkillError("The installed Claude profile has changed. Restore the runner copy before retrying.")
            }
        } else {
            try fm.moveItem(at: stage, to: target)
        }
    }

    // Put the private profile on the native command line without replacing the
    // runner's Claude binary, home directory, login or sessions. End the variadic
    // --add-dir with another option before passing a user's prompt or subcommand.
    private static let launcher = """
    #!/bin/sh
    set -eu
    dir=${0%/*}
    profile=${dir%/*}
    remaining=:$PATH:
    while test "${remaining#*:"$dir":}" != "$remaining"; do
      remaining=${remaining%%:"$dir":*}:${remaining#*:"$dir":}
    done
    PATH=${remaining#:}; PATH=${PATH%:}; export PATH
    export CLAUDE_CODE_ADDITIONAL_DIRECTORIES_CLAUDE_MD=1
    exec claude --add-dir "$profile" --settings "$profile/settings.json" "$@"

    """
}

extension RunnerClaudeProfile {
    func activate(root: URL, repository: UUID, peer: RemoteIdentityFingerprint) throws {
        let directory = root.appendingPathComponent(repository.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let lock = try ExclusiveFileLock(url: directory.appendingPathComponent(".install.lock"))
        try withExtendedLifetime(lock) {
            let revision = try RemoteSkillSnapshot.digest(encoded())
            try install(in: directory, revision: revision)
            try Data(revision.utf8).write(to: Self.selection(root, repository, peer), options: .atomic)
        }
    }

    private static func selection(_ root: URL, _ repository: UUID, _ peer: RemoteIdentityFingerprint) -> URL {
        root.appendingPathComponent(repository.uuidString).appendingPathComponent(RemoteSkillSnapshot.digest(peer.rawBytes) + ".revision")
    }

    static func selectedRevision(root: URL, repository: UUID, peer: RemoteIdentityFingerprint) throws -> String? {
        let file = selection(root, repository, peer)
        guard try SkillFileIO.attributesIfPresent(file) != nil else { return nil }
        let revision = try String(contentsOf: file, encoding: .utf8)
        guard valid(revision) else { throw RemoteSkillError("Invalid active Claude profile.") }
        return revision
    }

    static func valid(_ revision: String) -> Bool {
        revision.count == 64 && revision.allSatisfy { "0123456789abcdef".contains($0) }
    }

    static func selectedBytes(root: URL, repository: UUID, peer: RemoteIdentityFingerprint?) throws -> Data? {
        guard let peer, let revision = try selectedRevision(root: root, repository: repository, peer: peer) else { return nil }
        let folder = try SkillFileIO.physical(root).appendingPathComponent(repository.uuidString).appendingPathComponent(revision)
        let fd = try SkillFileIO.openDirectory(folder)
        defer { GrafttyPOSIX.close(fd) }
        let bytes = try SkillFileIO.read(directory: fd, path: ".graftty-profile.json", maximum: maximumBytes).bytes
        guard RemoteSkillSnapshot.digest(bytes) == revision else { throw RemoteSkillError("The selected Claude profile has changed.") }
        return bytes
    }
}
