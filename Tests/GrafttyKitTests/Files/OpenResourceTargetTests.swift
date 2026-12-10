import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyKit

struct OpenResourceTargetTests {
    @Test("@spec IOS-12.4: When graftty open receives an HTTP or HTTPS URL on a directly paired host, the application shall preserve its origin and offer it to mobile with tunnel approval limited to the offered loopback endpoint.", arguments: ["http://localhost:3000", "http://example.com", "https://example.com/path?q=test#part"])
    func preservesURLs(text: String) async throws {
        let url = try OpenResourceTarget.resolve(text)
        #expect(url.absoluteString == text)
        let store = RemoteOpenStore()
        let now = Date()
        let device = RemoteDeviceID(value: UUID().uuidString)
        let owner = DisplayClientID("ssh-\(device.value)-\(UUID().uuidString)")
        defer { BrowserTunnelApprovalStore.shared.revoke(deviceID: device) }
        let offer = try await store.offer(file: url, worktree: "/project", browserOwnerClientID: owner, paneSessionName: "pane", now: now)
        #expect(offer.url == url)
        #expect(offer.paneSessionName == "pane")
        #expect(offer.browserOwnerDeviceID == device)
        #expect(await store.list(worktree: "/project") == [offer])
        let endpoint = try #require(BrowserDestination(url: url))
        #expect(BrowserTunnelApprovalStore.shared.isApproved(
            deviceID: device, host: endpoint.host, port: Int(endpoint.port), now: now.addingTimeInterval(899)
        ) == endpoint.isLoopback)
    }

    @Test(arguments: ["ftp://example.com", "http://user:password@example.com", "https://"])
    func rejectsUnsupportedURLs(text: String) {
        #expect(throws: (any Error).self) { try OpenResourceTarget.resolve(text) }
    }
}
