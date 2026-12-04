import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyKit

struct RunnerClaudeProfileTests {
    @Test("@spec REMOTE-28.23: When a paired runner prepares Claude for a project, the application shall provide the source's portable Claude preferences, instructions, and user skills to new project panes while keeping authentication and native session storage on the runner.")
    func capturesOnlyPortableConfiguration() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let claude = root.appendingPathComponent(".claude")
        let skill = claude.appendingPathComponent("skills/fixture")
        try fm.createDirectory(at: skill, withIntermediateDirectories: true)
        try Data("fixture skill".utf8).write(to: skill.appendingPathComponent("SKILL.md"))
        try Data("fixture instructions".utf8).write(to: claude.appendingPathComponent("CLAUDE.md"))
        try Data(#"{"model":"sonnet","effortLevel":"high","env":{"TOKEN":"private-env"},"hooks":{},"permissions":{}}"#.utf8)
            .write(to: claude.appendingPathComponent("settings.json"))
        try Data("private-auth".utf8).write(to: claude.appendingPathComponent(".credentials.json"))
        let profile = try RunnerClaudeProfile.capture(home: root, claude: claude, workspace: root).profile
        let json = try #require(JSONSerialization.jsonObject(with: profile.settings) as? [String: String])
        #expect(json == ["model": "sonnet", "effortLevel": "high"])
        #expect(profile.instructions == Data("fixture instructions".utf8))
        #expect(profile.skills.files.map(\.path) == [".claude/skills/fixture/SKILL.md"])
        let encoded = try profile.encoded()
        let decoded = try RunnerClaudeProfile.decode(encoded)
        #expect(decoded == profile)
        #expect(decoded.skills.files.allSatisfy { !$0.contents.contains(Data("private-auth".utf8)) })
        let dangerous = RunnerClaudeProfile(settings: Data(#"{"env":{"TOKEN":"x"}}"#.utf8), instructions: nil, skills: profile.skills)
        #expect(throws: (any Error).self) { try dangerous.encoded() }

        let repo = UUID()
        let otherRepo = UUID()
        let projectProfiles = root.appendingPathComponent("profiles")
        let mac = try RemoteIdentityFingerprint(rawBytes: Data(repeating: 1, count: 32))
        let phone = try RemoteIdentityFingerprint(rawBytes: Data(repeating: 2, count: 32))
        try profile.activate(root: projectProfiles, repository: repo, peer: mac)
        #expect(try RunnerClaudeProfile.selectedBytes(root: projectProfiles, repository: repo, peer: mac) == encoded)
        #expect(try RunnerClaudeProfile.selectedBytes(root: projectProfiles, repository: repo, peer: phone) == nil)
        #expect(try RunnerClaudeProfile.selectedBytes(root: projectProfiles, repository: otherRepo, peer: mac) == nil)
        let alternate = RunnerClaudeProfile(settings: Data("{}".utf8), instructions: nil, skills: profile.skills)
        try alternate.activate(root: projectProfiles, repository: repo, peer: phone)
        #expect(try RunnerClaudeProfile.selectedBytes(root: projectProfiles, repository: repo, peer: mac) == encoded)

        try fm.removeItem(at: claude.appendingPathComponent("CLAUDE.md"))
        try fm.linkItem(at: claude.appendingPathComponent(".credentials.json"), to: claude.appendingPathComponent("CLAUDE.md"))
        #expect(throws: (any Error).self) { try RunnerClaudeProfile.capture(home: root, claude: claude, workspace: root) }
    }

    @Test("@spec REMOTE-28.25: If a Claude user skill cannot be copied to a runner, then the application shall leave that whole skill out of the profile and list its name with a short reason that names no source path, while copying every other skill.")
    func unportableSkillsAreSkippedAndListed() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let claude = root.appendingPathComponent(".claude")
        let skills = claude.appendingPathComponent("skills")
        func skill(_ name: String, _ files: [String: String]) throws {
            for (path, contents) in files {
                let url = skills.appendingPathComponent(name).appendingPathComponent(path)
                try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(contents.utf8).write(to: url)
            }
        }
        try skill("good", ["SKILL.md": "good"])
        // Files are visited in name order, so the bad file follows a captured one.
        try skill("credential", ["SKILL.md": "credential", "z/.env": "secret"])
        try skill("escaping", ["SKILL.md": "escaping"])
        try Data("private".utf8).write(to: root.appendingPathComponent("private.txt"))
        try fm.createSymbolicLink(at: skills.appendingPathComponent("escaping/z-link"), withDestinationURL: root.appendingPathComponent("private.txt"))
        try fm.createDirectory(at: root.appendingPathComponent("elsewhere/outside"), withIntermediateDirectories: true)
        try Data("outside".utf8).write(to: root.appendingPathComponent("elsewhere/outside/SKILL.md"))
        try fm.createSymbolicLink(at: skills.appendingPathComponent("outside"), withDestinationURL: root.appendingPathComponent("elsewhere/outside"))
        try fm.createSymbolicLink(at: skills.appendingPathComponent("dangling"), withDestinationURL: root.appendingPathComponent("missing"))
        // Snapshot rules on the whole destination path: a reserved skill name and a backslash in a file name.
        try skill("credentials", ["SKILL.md": "credentials"])
        try skill("backslash", ["SKILL.md": "backslash", "a\\b.md": "backslash"])

        let (profile, skipped) = try RunnerClaudeProfile.capture(home: root, claude: claude, workspace: root)
        #expect(profile.skills.files.map(\.path) == [".claude/skills/good/SKILL.md"])
        #expect(skipped.map(\.name) == ["backslash", "credential", "credentials", "dangling", "escaping", "outside"])
        #expect(skipped.allSatisfy { !$0.reason.isEmpty && !$0.reason.contains(root.path) && !$0.reason.contains("/private") })
        // Other exports stay strict.
        #expect(throws: RemoteSkillError.self) {
            try RemoteSkillSnapshot.capture(runtime: .claude, home: root, workspace: root, environment: ["CLAUDE_CONFIG_DIR": claude.path])
        }
    }
}
