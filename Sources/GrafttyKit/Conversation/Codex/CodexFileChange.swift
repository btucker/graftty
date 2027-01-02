import Foundation
import GrafttyProtocol

/// One changed file. Codex gives the whole text of a new or deleted file, and hunks for the others.
struct CodexFileChange: Equatable {
    let path: String
    let diff: String

    init?(_ change: [String: Any], folder: String?) {
        guard let path = change["path"] as? String else { return nil }
        let name = Self.relative(path, to: folder), kind = change["kind"] as? [String: Any], text = change["diff"] as? String ?? ""
        self.path = (kind?["move_path"] as? String).map { Self.relative($0, to: folder) } ?? name
        let old = "a/\(name)", new = "b/\(self.path)"
        switch kind?["type"] as? String {
        case "add" where !text.hasPrefix("@@"): diff = Self.whole(text, mark: "+", from: "/dev/null", to: new)
        case "delete" where !text.hasPrefix("@@"): diff = Self.whole(text, mark: "-", from: old, to: "/dev/null")
        default: diff = text.hasPrefix("--- ") || text.hasPrefix("diff ") ? text : "--- \(old)\n+++ \(new)\n\(text)"
        }
    }

    static func list(_ changes: Any?, folder: String?) -> [Self] {
        (changes as? [[String: Any]] ?? []).compactMap { Self($0, folder: folder) }
    }

    static func diff(of changes: [Self]) -> String {
        changes.map { $0.diff.hasSuffix("\n") ? $0.diff : $0.diff + "\n" }.joined()
    }

    static func relative(_ path: String, to folder: String?) -> String {
        guard let folder, path.hasPrefix(folder + "/") else { return path }
        return String(path.dropFirst(folder.count + 1))
    }

    /// The files of a diff that Git wrote.
    static func paths(in diff: String) -> [String] {
        var paths: [String] = [], isHeading = false
        for line in diff.split(whereSeparator: { $0 == "\n" || $0 == "\r\n" }) {
            if line.hasPrefix("diff --git ") {
                isHeading = true
                if let name = line.range(of: " b/", options: .backwards) { paths.append(String(line[name.upperBound...])) }
            } else if line.hasPrefix("@@") {
                isHeading = false
            } else if isHeading, !paths.isEmpty {
                for mark in ["--- a/", "+++ b/", "rename to "] where line.hasPrefix(mark) { paths[paths.count - 1] = String(line.dropFirst(mark.count)) }
            }
        }
        return paths
    }

    private static func whole(_ text: String, mark: String, from old: String, to new: String) -> String {
        var lines = text.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        let hunk = mark == "+" ? "@@ -0,0 +1,\(lines.count) @@" : "@@ -1,\(lines.count) +0,0 @@"
        return (["--- \(old)", "+++ \(new)"] + (lines.isEmpty ? [] : [hunk]) + lines.map { mark + $0 }).joined(separator: "\n") + "\n"
    }
}
