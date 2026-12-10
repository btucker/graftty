import Foundation
import Testing
@testable import Graftty
import GrafttyKit

@Suite("Control socket startup ordering")
struct SocketServerStartupTests {
    @Test("""
    @spec ATTN-2.22: When the application starts the control-socket listener, it shall install its notification and request handlers before accepting connections so a startup request cannot close without a response.
    """)
    func handlersAreConfiguredBeforeListenerStarts() throws {
        let root = URL(fileURLWithPath: "/tmp/graftty-startup-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let server = SocketServer(socketPath: root.appendingPathComponent("s").path)
        var events: [String] = []

        SocketServerStartup.start(
            server: server,
            onMessage: { _ in },
            onAsyncRequest: { _ in .ok },
            startListener: { configuredServer in
                #expect(configuredServer === server)
                #expect(configuredServer.onMessage != nil)
                #expect(configuredServer.onAsyncRequest != nil)
                events.append("started")
            },
        )

        #expect(events == ["started"])
    }
}
