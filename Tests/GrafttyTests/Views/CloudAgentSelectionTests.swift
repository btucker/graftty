import Testing
@testable import Graftty

struct CloudAgentSelectionTests {
    @Test("@spec CLOUD-1.34: When the user selects a cloud agent, the Mac shall show its chat and clear any local or paired selection.")
    func selecting() {
        var selection = CloudAgentSelection(), cleared = 0
        selection.select("a") { cleared += 1 }
        #expect(selection.rowID == "a" && cleared == 1)
        selection.select("b") { cleared += 1 }
        #expect(selection.rowID == "b" && cleared == 2)
    }

    @Test("@spec CLOUD-1.35: When the user selects a local or paired worktree, the Mac shall clear the cloud selection.")
    func leaving() {
        var selection = CloudAgentSelection()
        selection.select("a") {}
        selection.clear()
        #expect(selection.rowID == nil)
    }

    @Test("@spec CLOUD-1.36: If the selected cloud agent is hidden or its connection is removed, then the Mac shall clear the selection.")
    func disappearing() {
        var selection = CloudAgentSelection()
        selection.select("a") {}
        selection.reconcile(rowIDs: ["a", "b"])
        #expect(selection.rowID == "a")
        selection.reconcile(rowIDs: ["b"])
        #expect(selection.rowID == nil)
    }
}
