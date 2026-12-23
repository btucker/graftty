import Foundation

/// The short name a terminal-drawer tab shows for a shell.
public enum TerminalTabTitle {
    /// Shell integration titles an idle shell with its directory: bash and
    /// fish send the whole path, zsh sends `~/a/b` or `…/a/b/c`. Only the
    /// worktree path is known on every device, so match the two by folder.
    public static func label(title: String, worktreePath: String?) -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let worktree = folders(worktreePath ?? "")
        guard !trimmed.isEmpty else { return worktree.last ?? "Terminal" }
        guard ["/", "~", "…/"].contains(where: trimmed.hasPrefix) else { return title }
        var path = folders(trimmed)
        if !trimmed.hasPrefix("/") { path.removeFirst() }
        guard let last = path.last else { return title }
        let longest = min(path.count, worktree.count)
        if longest > 0, let shared = (1...longest).last(where: { worktree.suffix($0) == path.prefix($0) }) {
            let inside = path.dropFirst(shared)
            return inside.isEmpty ? worktree.last ?? last : inside.joined(separator: "/")
        }
        // Outside the worktree, a space may separate a command from its arguments.
        return trimmed.contains(where: \.isWhitespace) ? title : last
    }

    private static func folders(_ path: String) -> [String] { path.split(separator: "/").map(String.init) }
}
