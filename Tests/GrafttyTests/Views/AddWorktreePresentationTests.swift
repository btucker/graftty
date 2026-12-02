import Foundation
import GrafttyKit
import Testing
@testable import Graftty

@Suite("@spec REMOTE-13.68: When the user picks another host in Add Worktree, the application shall close the sheet and present that host's sheet once its branches load, without waiting out a dismissal, and a sheet that finishes or cancels after being replaced shall not close its replacement.")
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

@Suite("@spec REMOTE-13.69: If the user cancels, finishes, or replaces an Add Worktree sheet while another host loads its branches for it, then the application shall not present that host's sheet when the branches arrive.")
struct AddWorktreeLateHostTests {
    private let repo = RepoEntry(path: "/r", displayName: "r", worktrees: [])
    private let other = RepoEntry(path: "/o", displayName: "o", worktrees: [])
    private let late = RepoEntry(path: "/late", displayName: "late", worktrees: [])

    @Test func lateHostReplacesOnlyTheSheetThatAskedForIt() {
        let asking = AddWorktreeRequest(target: .local(repo))
        let next = AddWorktreeRequest(target: .local(late), prefill: "carried")
        var presented: AddWorktreeRequest? = asking
        presented.replace(asking.id, with: next)
        #expect(presented?.id == next.id)
    }

    @Test func lateHostDoesNotReopenACancelledSheet() {
        let asking = AddWorktreeRequest(target: .local(repo))
        var presented: AddWorktreeRequest? = nil
        presented.replace(asking.id, with: AddWorktreeRequest(target: .local(late)))
        #expect(presented == nil)
    }

    @Test func lateHostDoesNotReplaceANewerSheet() {
        let asking = AddWorktreeRequest(target: .local(repo))
        let newer = AddWorktreeRequest(target: .local(other))
        var presented: AddWorktreeRequest? = newer
        presented.replace(asking.id, with: AddWorktreeRequest(target: .local(late)))
        #expect(presented?.id == newer.id)
    }

    @Test func hostOpenedWithoutASheetPresentsUnlessOneOpenedMeanwhile() {
        var presented: AddWorktreeRequest? = nil
        presented.replace(nil, with: AddWorktreeRequest(target: .local(late)))
        #expect(presented?.id == AddWorktreeRequest(target: .local(late)).id)
        let meanwhile = AddWorktreeRequest(target: .local(other))
        presented = meanwhile
        presented.replace(nil, with: AddWorktreeRequest(target: .local(late)))
        #expect(presented?.id == meanwhile.id)
    }
}
