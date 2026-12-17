import Foundation
import Testing
@testable import GrafttyProtocol

struct WorktreeQueueWireTests {
    @Test func pairedQueueActionsRoundTrip() throws {
        for action in WorktreeQueueAction.menu(for: nil) + [.restore, .unblock(id: nil, reason: nil)] {
            let request = WorktreeManagementRequest.setWorktreeQueue(repositoryID: "/r", worktreeID: "/r/topic", action: action)
            let data = try JSONEncoder().encode(request)
            #expect(try JSONDecoder().decode(WorktreeManagementRequest.self, from: data) == request)
        }
    }
}
