import Foundation
import GrafttyKit
import Testing
@testable import Graftty

@Suite("@spec REMOTE-13.68: When the user picks another host in Add Worktree, the application shall replace the sheet with that host's sheet in one presentation, and a sheet that finishes or cancels after being replaced shall not close its replacement.")
struct AddWorktreePresentationTests {
    private let repo = RepoEntry(path: "/r", displayName: "r", worktrees: [])
    private let other = RepoEntry(path: "/o", displayName: "o", worktrees: [])

    @Test func finishingSheetClosesOnlyItself() {
        let first = AddWorktreeRequest(target: .local(repo))
        let second = AddWorktreeRequest(target: .local(other), prefill: "next")
        var presented: AddWorktreeRequest? = second
        presented.dismiss(first.id)
        #expect(presented?.id == second.id)
        presented.dismiss(second.id)
        #expect(presented == nil)
    }

    @Test func eachHostIsItsOwnPresentation() {
        // A new id swaps the sheet; the same target keeps it, so a repeated
        // command doesn't reset a sheet that is already open.
        #expect(AddWorktreeRequest(target: .local(repo)).id != AddWorktreeRequest(target: .local(other)).id)
        #expect(AddWorktreeRequest(target: .local(repo)).id == AddWorktreeRequest(target: .local(repo), prefill: "x").id)
    }
}
