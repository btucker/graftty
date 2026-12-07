import Foundation

/// Finds a Claude session's transcript, `<claude>/projects/<slug>/<id>.jsonl`.
enum ClaudeTranscriptLocator {
    /// Claude names a project directory after its working directory, with
    /// every character that is not a letter or digit replaced by `-`.
    static func slug(_ path: String) -> String {
        String(path.map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "-" })
    }

    /// Prefers the worktree's own project directory (as given, then with
    /// symlinks resolved), then any project directory holding the session.
    static func transcript(sessionID: String, worktreePath: String, projectsDirectory: URL) -> URL? {
        guard !sessionID.isEmpty, sessionID.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) else {
            return nil
        }
        let name = "\(sessionID).jsonl"
        let resolved = URL(fileURLWithPath: worktreePath).resolvingSymlinksInPath().path
        let preferred = [slug(worktreePath), slug(resolved)].map {
            projectsDirectory.appendingPathComponent($0).appendingPathComponent(name)
        }
        let others = ((try? FileManager.default.contentsOfDirectory(
            at: projectsDirectory, includingPropertiesForKeys: nil
        )) ?? []).map { projectsDirectory.appendingPathComponent($0.lastPathComponent).appendingPathComponent(name) }
        return (preferred + others).first { FileManager.default.fileExists(atPath: $0.path) }
    }
}
