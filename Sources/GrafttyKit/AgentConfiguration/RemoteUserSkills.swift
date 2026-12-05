import Foundation
import GrafttyProtocol

extension RemoteProjectEnvironment {
    static func captureUserSkills(
        _ provider: TeamHookRuntime,
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> (RemoteSkillSnapshot, [ClaudeProfileSkippedSkill]) {
        var skipped: [ClaudeProfileSkippedSkill] = []
        let snapshot = try RemoteSkillSnapshot.capture(runtime: provider, home: home, workspace: home,
            environment: durableSkillEnvironment(environment), userOnly: true, skip: { skipped.append(.init(name: $0, reason: $1)) })
        if provider == .antigravity,
           (try? SkillFileIO.attributesIfPresent(home.appendingPathComponent(".gemini/config/skills.json"))) != nil {
            skipped.append(.init(name: "Antigravity skills.json", reason: "Skills referenced only by a personal discovery manifest require setup on the destination."))
        }
        return (snapshot, skipped)
    }

    func installUserSkills(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        lockRoot: URL
    ) throws -> [ClaudeProfileSkippedSkill] {
        guard let skills else { return [] }
        guard skills.runtime == provider, skills.files.allSatisfy({ $0.scope == .user }) else {
            throw RemoteSkillError("Only user skills for the selected provider belong in this profile.")
        }
        try skills.validate()
        guard !skills.files.isEmpty else { return [] }
        let lock = try ExclusiveFileLock(url: lockRoot.appendingPathComponent(".skills.lock"))
        defer { withExtendedLifetime(lock) {} }
        let fm = FileManager.default
        let environment = Self.durableSkillEnvironment(environment)
        let groups = Dictionary(grouping: skills.files, by: RemoteSkillSnapshot.skillLocation)
        var skipped: [ClaudeProfileSkippedSkill] = []
        for location in groups.keys.sorted() {
            let name = URL(fileURLWithPath: location).lastPathComponent
            let files = groups[location, default: []]
            do {
                try installSkill(location: location, files: files, home: home, environment: environment, fm: fm)
            } catch {
                skipped.append(.init(name: name, reason: RemoteSkillSnapshot.skipReason(error)))
            }
        }
        return skipped
    }

    private static func durableSkillEnvironment(_ environment: [String: String]) -> [String: String] {
        guard let codexHome = environment["CODEX_HOME"],
              URL(fileURLWithPath: codexHome, isDirectory: true) == CodexHomeMirror.defaultMirrorDirectory() else { return environment }
        var result = environment
        result["CODEX_HOME"] = CodexHomeMirror.defaultSourceDirectory().path
        return result
    }

    private func installSkill(location: String, files: [RemoteSkillSnapshot.File], home: URL,
                              environment: [String: String], fm: FileManager) throws {
        var destination = home.appendingPathComponent(location)
        for (prefix, key) in [(".claude/", "CLAUDE_CONFIG_DIR"), (".codex/", "CODEX_HOME")] where location.hasPrefix(prefix) {
            if let configured = environment[key], configured.hasPrefix("/") {
                destination = URL(fileURLWithPath: configured).appendingPathComponent(String(location.dropFirst(prefix.count)))
            }
        }
        let parent = destination.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let physicalParent = try SkillFileIO.physical(parent)
        destination = physicalParent.appendingPathComponent(destination.lastPathComponent)
        if let attributes = try SkillFileIO.attributesIfPresent(destination) {
            let sameFiles: Bool
            if attributes[.type] as? FileAttributeType == .typeDirectory {
                let descriptor = try SkillFileIO.openDirectory(destination)
                defer { GrafttyPOSIX.close(descriptor) }
                sameFiles = files.allSatisfy { file in
                    let relative = String(file.path.dropFirst(location.count + 1))
                    guard let original = try? SkillFileIO.read(directory: descriptor, path: relative, maximum: file.contents.count) else { return false }
                    return original.bytes == file.contents && original.executable == file.executable
                }
            } else {
                sameFiles = false
            }
            guard sameFiles else { throw RemoteSkillError("A different skill already uses this name on the destination.") }
            return
        }
        let stage = physicalParent.appendingPathComponent(".graftty-skill-" + UUID().uuidString)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: stage) }
        for file in files {
            let relative = String(file.path.dropFirst(location.count + 1))
            let output = stage.appendingPathComponent(relative)
            try fm.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try file.contents.write(to: output, options: .withoutOverwriting)
            try fm.setAttributes([.posixPermissions: file.executable ? 0o700 : 0o600], ofItemAtPath: output.path)
        }
        try fm.moveItem(at: stage, to: destination)
    }
}
