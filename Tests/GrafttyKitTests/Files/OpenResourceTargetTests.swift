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
        let endpoint = try #require(BrowserDestination(url: url))
        let server = BrowserTunnelApprovalStore.KnownServer(link: endpoint, worktree: "/project", listening: .init(
            binding: .init(port: endpoint.port, scope: .loopback, processName: "test", pid: 1, host: "127.0.0.1"),
            startTime: 1, arguments: [], folder: nil))
        let offer = try await store.offer(file: url, worktree: "/project", browserOwnerClientID: owner, paneSessionName: "pane",
                                          server: endpoint.isLoopback ? server : nil, now: now)
        #expect(offer.url == url)
        #expect(offer.paneSessionName == "pane")
        #expect(offer.browserOwnerDeviceID == device)
        #expect(await store.list(worktree: "/project") == [offer])
        #expect(BrowserTunnelApprovalStore.shared.isApproved(
            deviceID: device, host: endpoint.host, port: Int(endpoint.port), now: now.addingTimeInterval(899)
        ) == endpoint.isLoopback)
    }

    @Test("@spec IOS-12.10: When a pane offers a local resource, the host shall accept regular non-executable documents and reject links, bundles, scripts, shortcuts and executable files before opening them.")
    func acceptsOnlyDocuments() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let document = directory.appendingPathComponent("notes.txt")
        try Data("Notes".utf8).write(to: document)
        #expect(try OpenResourceTarget.resolve(document.path).lastPathComponent == "notes.txt")
        for suffix in ["APP", "command", "tool", "workflow", "scpt", "terminal", "inetloc", "webloc", "pkg", "sh", "shortcut"] {
            let target = directory.appendingPathComponent("fixture." + suffix)
            try Data().write(to: target)
            #expect(throws: (any Error).self) { try OpenResourceTarget.resolve(target.path) }
        }
        let link = directory.appendingPathComponent("link.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: document)
        #expect(throws: (any Error).self) { try OpenResourceTarget.resolve(link.path) }
        #expect(throws: (any Error).self) { try OpenResourceTarget.resolve(directory.path) }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: document.path)
        #expect(throws: (any Error).self) { try OpenResourceTarget.resolve(document.path) }
    }

    @Test
    func openedDocumentSurvivesPathReplacement() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("notes.txt")
        let contents = Data("Original notes".utf8)
        try contents.write(to: path)
        guard case let .document(document) = try OpenResourceTarget.prepare(path.path) else {
            Issue.record("Expected a file document")
            return
        }
        try FileManager.default.moveItem(at: path, to: directory.appendingPathComponent("moved.txt"))
        try Data("Replacement notes".utf8).write(to: path)
        #expect(try document.snapshot().bytes == contents)
        #if os(macOS)
        #expect(try Data(contentsOf: document.referenceURL) == contents)
        #expect(document.contentType.identifier == "public.plain-text")
        #endif
    }

    @Test(arguments: ["ftp://example.com", "http://user:password@example.com", "https://"])
    func rejectsUnsupportedURLs(text: String) {
        #expect(throws: (any Error).self) { try OpenResourceTarget.resolve(text) }
    }
}
