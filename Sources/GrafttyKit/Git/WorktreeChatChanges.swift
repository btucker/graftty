import Foundation
import GrafttyProtocol

/// Paths come from Git. No viewer-supplied path is used to read a file on the host.
public enum WorktreeChatChanges {
    public static func read(in path: String) async throws -> [String: String] {
        let runner = CLIRunner(terminatesOnCancellation: true)
        func git(_ args: [String], limit: Int, records: Bool = false) async throws -> String {
            let output = try await runner.capturePrefix(command: "git", args: GitRunner.arguments(args), at: path, limit: limit + 1)
            guard output.utf8.count > limit else { return output }
            let end = output.lastIndex(of: records ? "\0" : "\n") ?? output.startIndex
            return String(output[..<end]) + (records ? "" : "\nDiff truncated\n")
        }
        let status = try await git(["status", "--porcelain=v1", "-z", "--no-renames", "--untracked-files=normal"], limit: 8000, records: true)
        var files = [String: String]()
        for record in status.split(separator: "\0") where record.count > 3 && record[record.index(record.startIndex, offsetBy: 2)] == " " {
            files[String(record.dropFirst(3))] = ""
        }
        guard !files.isEmpty else { return [:] }
        let options = ["-c", "core.quotePath=false", "diff", "--no-ext-diff", "--no-textconv", "--no-renames",
                                   "--ignore-submodules=all", "--no-color", "--src-prefix=a/", "--dst-prefix=b/", "--"]
        var fromHead = options
        fromHead.insert("HEAD", at: fromHead.count - 1)
        let patch: String
        do {
            patch = try await git(fromHead, limit: 22000)
        } catch CLIError.nonZeroExit {
            // In a newly initialized repository there may be staged changes before the first commit.
            var staged = options
            staged.insert("--cached", at: staged.count - 1)
            patch = try await git(staged, limit: 11000) + git(options, limit: 11000)
        }
        var path: String?
        var inHunk = false
        for raw in patch.components(separatedBy: "\n") {
            if raw.hasPrefix("diff --git ") { path = nil; inHunk = false }
            else if !inHunk && (raw.hasPrefix("--- a/") || raw.hasPrefix("+++ b/")) {
                let name = String(raw.dropFirst(6)).trimmingCharacters(in: CharacterSet(charactersIn: "\t"))
                if files[name] != nil { path = name }
            } else if let path {
                if raw.hasPrefix("@@ ") { inHunk = true }
                if inHunk { files[path, default: ""] += raw + "\n" }
            }
        }
        return files
    }
}
