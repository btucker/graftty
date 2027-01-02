import Foundation
import Testing
@testable import GrafttyProtocol

struct WorktreePageAccessTests {
    @Test("@spec PORTS-5.123: When a device opens a connection for a worktree page, the application shall name the page's access and the unchanged loopback address, in a form that an older host refuses.")
    func targetNamesTheAccess() throws {
        let access = WorktreePageAccess(id: UUID())
        for host in ["localhost", "app.localhost", "127.0.0.1", "::1"] {
            let target = access.target(host: host)
            let parsed = try #require(WorktreePageAccess.parse(target: target))
            #expect(parsed.access == access.id)
            #expect(parsed.host == host)
            #expect(BrowserDestination(host: target, port: 3000) == nil)
        }
    }

    @Test(arguments: ["localhost", "page:", "page:localhost", "page:not-an-id:localhost",
                      "page:0E0B7C9E-5C0C-4E4B-9F0B-2C7D1F0A5B11:example.com",
                      "page:0E0B7C9E-5C0C-4E4B-9F0B-2C7D1F0A5B11:192.0.2.1",
                      "page:0E0B7C9E-5C0C-4E4B-9F0B-2C7D1F0A5B11:"])
    func otherTargetsAreNotPages(target: String) {
        #expect(WorktreePageAccess.parse(target: target) == nil)
    }

    @Test func requestsAndRepliesRoundTrip() throws {
        let id = UUID()
        for request: RemoteOpenRequest in [.openPage(3000, host: "localhost", reusing: nil), .openPage(3000, host: "::1", reusing: id),
                                           .checkPage(access: id, port: 3001, host: "localhost"), .closePage(access: id)] {
            let sent = WorktreeManagementRequest.openResource(worktreeID: "/project", request: request)
            #expect(try JSONDecoder().decode(WorktreeManagementRequest.self, from: JSONEncoder().encode(sent)) == sent)
        }
        let reply = WorktreeManagementResponse.openResource(.pageAccess(.init(id: id)))
        #expect(try JSONDecoder().decode(WorktreeManagementResponse.self, from: JSONEncoder().encode(reply)) == reply)
    }

    @Test(arguments: PageRefusal.allCases)
    func refusalSurvivesTheWire(refusal: PageRefusal) throws {
        let sent = refusal.response(port: 3000)
        let received = try JSONDecoder().decode(WorktreeManagementResponse.self, from: JSONEncoder().encode(sent))
        #expect(PageRefusal(received) == refusal)
        #expect(PageRefusal(PageAccess.serverStopped(3000)) == nil)
    }
}
