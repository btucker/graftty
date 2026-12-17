import Foundation
import Testing
@testable import GrafttyProtocol

struct WorktreeQueueWireTests {
    @Test func identifiesTheOriginalEntryThroughARelay() {
        let id = UUID()
        let project = "host:repo"
        #expect(SidebarWorktreeMetadata(id: "\(project):\(id)", projectID: project).entryID == id)
        #expect(SidebarWorktreeMetadata(id: "\(project):/path", projectID: project).entryID == nil)
    }

    @Test func checkoutNameAlwaysHasSafeComponents() {
        #expect(WorktreeNameSanitizer.restoreName("feature/中文") == "feature")
        #expect(WorktreeNameSanitizer.restoreName("中文") == "restored")
        #expect(WorktreeNameSanitizer.restoreName("topic", occupied: ["topic", "topic-2"]) == "topic-3")
    }

    @Test func pairedQueueActionsRoundTrip() throws {
        for action in WorktreeQueueAction.menu(for: nil) + [.restore, .unblock(id: nil, reason: nil)] {
            let request = WorktreeManagementRequest.setWorktreeQueue(repositoryID: "/r", worktreeID: "/r/topic", entryID: UUID(), action: action)
            let data = try JSONEncoder().encode(request)
            #expect(try JSONDecoder().decode(WorktreeManagementRequest.self, from: data) == request)
        }
    }
}
