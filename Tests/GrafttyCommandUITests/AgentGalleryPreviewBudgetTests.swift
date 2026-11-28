import Testing
@testable import GrafttyCommandUI

struct AgentGalleryPreviewBudgetTests {
    @Test("@spec IOS-13.33: While the phone gallery shows more agents than it can keep live, the application shall show live terminals only for visible tiles up to its limit, in tile order, and show the rest by caption and status alone.")
    func liveBudget() {
        let sessions = ["a", "b", "c", "d", "e", "f"]
        #expect(AgentGalleryPreviewBudget.live(sessions: sessions, visible: ["b", "c", "d", "e", "f"], limit: 4) == ["b", "c", "d", "e"])
        #expect(AgentGalleryPreviewBudget.live(sessions: sessions, visible: ["f", "a"], limit: 4) == ["a", "f"])
        #expect(AgentGalleryPreviewBudget.live(sessions: sessions, visible: [], limit: 4).isEmpty)
    }
}
