import AppKit
import GrafttyProtocol
import Testing
@testable import Graftty
@testable import GrafttyKit

@MainActor
struct CloudAgentSidebarTests {
    @Test("@spec CLOUD-1.27: The menu for a cloud agent shall offer only actions that work without local files.")
    func menu() {
        func items(pinned: Bool, session: String?) -> [CloudAgentMenu.Item] {
            CloudAgentMenu.items(for: .init(id: "sesn_a", name: "Demo", isPinned: pinned, sessionID: session))
        }
        #expect(items(pinned: false, session: "sesn_a") == [.pin, .rename, .copySessionID, .hide])
        #expect(items(pinned: true, session: "sesn_a") == [.unpin, .rename, .copySessionID, .hide])
        // A schedule that hasn't run has no session to copy.
        #expect(items(pinned: true, session: nil) == [.unpin, .rename, .hide])
        #expect(CloudAgentMenu.Item.allCases.map(\.title) == ["Pin Agent", "Unpin Agent", "Rename…", "Copy Session ID", "Hide"])
    }
}
