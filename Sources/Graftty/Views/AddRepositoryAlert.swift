import AppKit
import GrafttyKit

/// UI-shaping helper for the three-button choice presented when the
/// user picks a folder that isn't a git repo (`GIT-1.5`). Keeps the
/// string table and the non-git-repo factory out of `MainWindow.swift`
/// so they can be unit-tested.
enum AddRepositoryAlert {
    static let buttons = [
        "Add Without Git",
        "Initialize Git Repository",
        "Cancel",
    ]

    enum Choice {
        case initializeGit
        case addWithoutGit
        case cancel
    }

    /// Maps the modal return code of an `NSAlert` constructed from
    /// `buttons` to a `Choice`. `.alertFirstButtonReturn` corresponds
    /// to the default (`buttons[0]`), and so on. Any other return is
    /// treated as Cancel so the user's Esc / window-close gestures
    /// don't add anything.
    static func choice(for response: NSApplication.ModalResponse) -> Choice {
        switch response {
        case .alertFirstButtonReturn: return .addWithoutGit
        case .alertSecondButtonReturn: return .initializeGit
        default: return .cancel
        }
    }

    static func makeNotARepositoryAlert(path: String) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = "\(URL(fileURLWithPath: path).lastPathComponent) isn't a git repository"
        alert.informativeText = "Add it as it is, or initialize Git in it. Initializing creates a repository with an empty first commit. Worktrees need Git."
        alert.alertStyle = .informational
        for title in buttons { alert.addButton(withTitle: title) }
        return alert
    }

    /// What to select and say when the picked folder belongs to a project in the sidebar (LAYOUT-3.5).
    struct AlreadyAdded {
        let worktreePath: String?
        let notice: SheetAlert.Configuration
    }

    static func alreadyAdded(pickedPath: String, projectPath: String, worktreePath: String? = nil,
                             in repos: [RepoEntry]) -> AlreadyAdded? {
        guard let repo = repos.first(where: { $0.path == projectPath }) else { return nil }
        let worktree = worktreePath.flatMap { path in repo.worktrees.first { $0.path == path } }
        let selected = worktree ?? repo.worktrees.first { $0.path == repo.path } ?? repo.worktrees.first
        func resolved(_ path: String) -> String { URL(fileURLWithPath: path).resolvingSymlinksInPath().path }
        let picked = "“\(URL(fileURLWithPath: pickedPath).lastPathComponent)”"
        let explanation: String
        if resolved(pickedPath) != resolved(worktreePath ?? projectPath) {
            explanation = "\(picked) is inside this project. Graftty adds a repository as one project."
        } else if worktree != nil {
            explanation = "\(picked) is a worktree of this project."
        } else if worktreePath != nil {
            // A submodule, or a worktree that is not listed yet.
            explanation = "\(picked) belongs to this project."
        } else {
            explanation = "It is selected in the sidebar."
        }
        return AlreadyAdded(worktreePath: selected?.path, notice: .init(
            messageText: "\(repo.displayName) is already in Graftty", informativeText: explanation,
            style: .informational, primaryButton: "OK"))
    }

    /// Constructs the non-git `RepoEntry` registered when the user
    /// chooses "Add Without Git" (`GIT-1.7`). The single synthetic
    /// worktree's path equals the repo path; its branch label is
    /// `WorktreeDiscovery.placeholderBranch`.
    static func makeNonGitRepoEntry(
        atPath path: String,
        displayName: String,
        bookmark: Data?
    ) -> RepoEntry {
        RepoEntry(
            path: path,
            displayName: displayName,
            worktrees: [WorktreeEntry(path: path, branch: WorktreeDiscovery.placeholderBranch)],
            bookmark: bookmark,
            isGitTracked: false
        )
    }

    /// Shows the standard "Could not initialize git repository" warning
    /// alert used by both the Add Project init branch and the
    /// promote-to-git context-menu action.
    static func presentGitInitFailure(path: String, error: Swift.Error) {
        let alert = NSAlert()
        alert.messageText = "Could not initialize git repository"
        alert.informativeText = "\(path)\n\n\(String(describing: error))"
        alert.alertStyle = .warning
        alert.runModal()
    }
}
