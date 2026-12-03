import Foundation
import GrafttyKit
import Testing
@testable import Graftty

@Suite("@spec REMOTE-13.68: When the user picks another host in Add Worktree, the application shall replace the sheet with that host's sheet once its branches load, without waiting out a dismissal, and a sheet that finishes or cancels after being replaced shall not close its replacement.")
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

@Suite("@spec REMOTE-13.69: While another host loads its branches for an Add Worktree sheet, the application shall show that host as loading and disable the sheet's fields and Create, then present that host's sheet only if the loading sheet is still open, and if loading fails, keep the sheet with its input and show the failure in the sheet.")
struct AddWorktreeLateHostTests {
    private let repo = RepoEntry(path: "/r", displayName: "r", worktrees: [])
    private let other = RepoEntry(path: "/o", displayName: "o", worktrees: [])
    private let late = RepoEntry(path: "/late", displayName: "late", worktrees: [])

    @Test func loadedHostReplacesTheSheetThatAskedForIt() {
        var presented: AddWorktreeRequest? = AddWorktreeRequest(target: .local(repo), prefill: "typed")
        let asking = presented!.id
        presented.beginLoading(host: "b")
        #expect(presented?.loadingHostID == "b")
        presented.finishLoading(asking, host: "b", with: AddWorktreeRequest(target: .local(late), prefill: "typed"))
        #expect(presented?.id == AddWorktreeRequest(target: .local(late)).id)
        #expect(presented?.loadingHostID == nil)
    }

    @Test func loadedHostDoesNotReopenACancelledSheet() {
        var presented: AddWorktreeRequest? = AddWorktreeRequest(target: .local(repo))
        let asking = presented!.id
        presented.beginLoading(host: "b")
        presented.dismiss(asking)
        presented.finishLoading(asking, host: "b", with: AddWorktreeRequest(target: .local(late)))
        #expect(presented == nil)
    }

    @Test func loadedHostDoesNotReplaceANewerSheetForTheSameRepository() {
        var presented: AddWorktreeRequest? = AddWorktreeRequest(target: .local(repo))
        let asking = presented!.id
        presented.beginLoading(host: "b")
        // Cancelled and reopened for the same repository: the same id, not loading.
        presented = AddWorktreeRequest(target: .local(repo), prefill: "fresh")
        presented.finishLoading(asking, host: "b", with: AddWorktreeRequest(target: .local(late)))
        #expect(presented?.prefill == "fresh")
        presented = AddWorktreeRequest(target: .local(other))
        presented.finishLoading(asking, host: "b", with: AddWorktreeRequest(target: .local(late)))
        #expect(presented?.id == AddWorktreeRequest(target: .local(other)).id)
    }

    @Test func failedLoadKeepsTheSheet() {
        var presented: AddWorktreeRequest? = AddWorktreeRequest(target: .local(repo), prefill: "typed")
        let asking = presented!.id
        presented.beginLoading(host: "b")
        presented.failLoading(asking, host: "b", message: "Host B is unreachable.")
        #expect(presented?.id == asking)
        #expect(presented?.prefill == "typed")
        #expect(presented?.loadingHostID == nil)
        // The sheet covers the sidebar, so the failure shows in the sheet.
        #expect(presented?.hostLoadError == "Host B is unreachable.")
        presented.beginLoading(host: "b")
        #expect(presented?.hostLoadError == nil)
    }

    @Test func hostOpenedWithoutASheetPresentsUnlessOneOpenedMeanwhile() {
        var presented: AddWorktreeRequest? = nil
        presented.finishLoading(nil, host: "b", with: AddWorktreeRequest(target: .local(late)))
        #expect(presented?.id == AddWorktreeRequest(target: .local(late)).id)
        let meanwhile = AddWorktreeRequest(target: .local(other))
        presented = meanwhile
        presented.finishLoading(nil, host: "b", with: AddWorktreeRequest(target: .local(late)))
        #expect(presented?.id == meanwhile.id)
    }
}

@Suite("@spec REMOTE-13.71: While an Add Worktree sheet is open, the application shall leave it open when the user chooses Add Worktree from the menu or presses Command-T, rather than replace it and discard its input.")
struct AddWorktreeCommandTests {
    @Test func commandLeavesAnOpenSheetAlone() {
        let remote = RepoEntry(path: "/remote", displayName: "remote", worktrees: [])
        let local = RepoEntry(path: "/local", displayName: "local", worktrees: [])
        var presented: AddWorktreeRequest? = AddWorktreeRequest(target: .local(remote), prefill: "typed")
        presented.open(AddWorktreeRequest(target: .local(local)))
        #expect(presented?.prefill == "typed")
        presented = nil
        presented.open(AddWorktreeRequest(target: .local(local)))
        #expect(presented?.id == AddWorktreeRequest(target: .local(local)).id)
    }
}
