import Foundation
import Testing
@testable import GrafttyProtocol

@Suite("Host approvals")
struct HostApprovalTests {
    @Test func envelopesRoundTrip() throws {
        let id = UUID()
        for request in [HostApprovalRequest.list, .answer(id: id, decision: .remember), .answer(id: id, decision: .deny)] {
            let message = WorktreeManagementRequest.hostApproval(request)
            #expect(try JSONDecoder().decode(WorktreeManagementRequest.self, from: JSONEncoder().encode(message)) == message)
        }
        let card = HostApprovalCard(id: id, title: "Approve?", reason: "Launch", scope: nil, offersRemember: false,
                                    rememberByDefault: true, source: "app / fix", commandIsWaiting: false)
        let reply = WorktreeManagementResponse.hostApprovals([card])
        #expect(try JSONDecoder().decode(WorktreeManagementResponse.self, from: JSONEncoder().encode(reply)) == reply)
    }

    @Test("@spec ATTN-2.44: When a host's open approval cards change, its sidebar snapshot shall carry a new revision that describes no card, and clients shall decode a snapshot whose revision is missing or malformed as having none.")
    func snapshotRevisionIsOptional() throws {
        let revision = UUID()
        let snapshot = SidebarSnapshot(projects: [], approvalRevision: revision)
        let data = try JSONEncoder().encode(snapshot)
        #expect(try JSONDecoder().decode(SidebarSnapshot.self, from: data).approvalRevision == revision)
        for json in [#"{"projects":[],"supportsNavigationEditing":true}"#,
                     #"{"projects":[],"supportsNavigationEditing":true,"approvalRevision":7}"#] {
            #expect(try JSONDecoder().decode(SidebarSnapshot.self, from: Data(json.utf8)).approvalRevision == nil)
        }
    }
}
