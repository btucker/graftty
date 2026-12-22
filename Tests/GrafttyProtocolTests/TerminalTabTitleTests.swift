import Testing
@testable import GrafttyProtocol

@Suite("@spec LAYOUT-2.360: When a terminal-drawer tab's title is a directory path, the application shall name the tab by that directory relative to its worktree, by the worktree folder at the worktree root, or by the last folder outside the worktree, and shall keep command titles unchanged.")
struct TerminalTabTitleTests {
    private let worktree = "/Users/dev/projects/shop/.worktrees/checkout"

    @Test("Shell prompt paths are shortened", arguments: [
        // bash and fish report the whole path; zsh keeps the last three folders.
        ("/Users/dev/projects/shop/.worktrees/checkout", "checkout"),
        ("~/projects/shop/.worktrees/checkout", "checkout"),
        ("…/shop/.worktrees/checkout", "checkout"),
        ("/Users/dev/projects/shop/.worktrees/checkout/", "checkout"),
        ("~/projects/shop/.worktrees/checkout/web/src", "web/src"),
        ("…/checkout/web/src", "web/src"),
        ("…/web/src/components", "components"),
        ("~/Downloads", "Downloads"),
        ("/usr/local/etc", "etc"),
        ("~", "~"),
        ("/", "/"),
    ])
    func shortensPaths(title: String, expected: String) {
        #expect(TerminalTabTitle.label(title: title, worktreePath: worktree) == expected)
    }

    @Test("Commands keep their title", arguments: ["pnpm dev", "vim README.md", "/usr/bin/env node server.js", "make -C ~/x"])
    func keepsCommands(title: String) {
        #expect(TerminalTabTitle.label(title: title, worktreePath: worktree) == title)
    }

    @Test("A shell with no title yet is named after its worktree folder")
    func blankTitle() {
        #expect(TerminalTabTitle.label(title: "  ", worktreePath: worktree) == "checkout")
        #expect(TerminalTabTitle.label(title: "", worktreePath: nil) == "Terminal")
    }

    @Test("A worktree folder with spaces still matches")
    func spacesInWorktree() {
        #expect(TerminalTabTitle.label(title: "~/My Shop/web", worktreePath: "/Users/dev/My Shop") == "web")
    }
}
