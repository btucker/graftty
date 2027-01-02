#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation
import Testing
import GrafttyProtocol
@testable import GrafttyKit

@Suite("@spec IOS-12.1: When graftty open offers a regular file, the application shall retain a bounded temporary snapshot scoped to the caller's worktree and allow paired clients to retrieve only that offered snapshot in bounded chunks.")
struct RemoteOpenStoreTests {
    /// This test process stands in for the worktree's servers.
    private static func listeners(_ ports: UInt16...) -> WorktreeListeners {
        let running = WorktreeListeners.Running(worktreeID: UUID(), bindings: ports.map {
            PortBinding(port: $0, scope: .loopback, processName: "test", pid: getpid(), host: "127.0.0.1")
        })
        return WorktreeListeners(find: { _ in running })
    }

    @Test("@spec PORTS-5.130: If graftty open would send another device a localhost link whose port no program in the agent's worktree listens on, then the host shall open nothing and the command shall fail and name the port.")
    func openNeedsTheWorktreesServer() async throws {
        let store = RemoteOpenStore(), approvals = BrowserTunnelApprovalStore.shared
        let phone = RemoteDeviceID.generate()
        let client = DisplayClientID("ssh-\(phone.value)-\(UUID().uuidString)")
        defer { approvals.revoke(deviceID: phone) }
        func open(_ link: String, listeners: WorktreeListeners) async throws {
            _ = try await store.offer(OpenResourceTarget.prepare(link), to: client, fileRecipient: nil, worktree: "/repo",
                                      paneSessionName: "pane", listeners: listeners)
        }
        for listeners in [Self.listeners(3000), WorktreeListeners(find: { _ in nil })] {
            let refusal = await #expect(throws: RemoteOpenStore.Failure.outsideWorktree(5432)) {
                try await open("http://localhost:5432/", listeners: listeners)
            }
            #expect(refusal?.localizedDescription == "Port 5432 isn’t part of this worktree. Start the server in this worktree, then try again.")
        }
        #expect(await store.list(worktree: "/repo").isEmpty)
        #expect(!approvals.isApproved(deviceID: phone, host: "localhost", port: 5432))

        try await open("http://localhost:3000/docs", listeners: Self.listeners(3000))
        try await open("https://example.com/", listeners: WorktreeListeners(find: { _ in nil }))
        #expect(await store.list(worktree: "/repo").count == 2)
        #expect(approvals.isApproved(deviceID: phone, host: "localhost", port: 3000))
        // Nothing listens there now, so the host looks for the link's server again.
        let peer = TrustedPeer(id: phone, kind: .iphone, publicKey: try .init(rawRepresentation: Data(repeating: 1, count: 32)),
                               displayName: "phone", capabilities: .defaultsAfterPairing, pairedAt: .now, lastSeenAt: nil)
        let answer = await approvals.access(by: peer, host: "localhost", port: 3000, pageIsOpen: true) { request in
            #expect(request == .openResource(worktreeID: "/repo", request: .port(3000, host: "localhost", session: nil)))
            return PageAccess.serverStopped(3000)
        }
        #expect(answer == PageAccess.serverStopped(3000))
    }

    /// An older device connects to the address in the link, and the server answers on a numeric one.
    @Test func accessFromALinkFollowsTheServerAndNotThePort() async throws {
        let peer = TrustedPeer(id: .generate(), kind: .iphone, publicKey: try .init(rawRepresentation: Data(repeating: 1, count: 32)),
                               displayName: "phone", capabilities: .defaultsAfterPairing, pairedAt: .now, lastSeenAt: nil)
        func server(pid: Int32, command: String = "board.js") -> ListeningServer {
            .init(binding: .init(port: 3000, scope: .loopback, processName: "node", pid: pid, host: "127.0.0.1"),
                  startTime: Int64(pid), arguments: ["node", command], folder: "/repo")
        }
        for (next, isSameServer) in [(server(pid: 11), true), (server(pid: 12, command: "other.js"), false)] {
            let approvals = BrowserTunnelApprovalStore(servers: .init(read: { _ in next }, isListening: { $0.isSameProcess(as: next) }))
            approvals.approve(deviceID: peer.id, host: "localhost", port: 3000, until: .now.addingTimeInterval(900),
                              server: .init(link: BrowserDestination(host: "localhost", port: 3000)!, worktree: "/repo", listening: server(pid: 10)))
            let answer = await approvals.access(by: peer, host: "localhost", port: 3000, pageIsOpen: true) { request in
                guard case .openResource("/repo", .port(3000, "localhost", nil)) = request else { return PageAccess.serverStopped(3000) }
                let listener = WorktreePort(port: 3000, scope: .loopback, processName: "node", host: "127.0.0.1")
                _ = approvals.admits(listener, among: [next.binding])
                return .openResource(.url(listener.url!))
            }
            #expect((answer == .ok) == isSameServer)
        }
    }

    /// Only the host can give longer access to a server that accepts network connections.
    @Test(arguments: [(true, .askEachTime, false), (true, .allowedLoopback, true), (false, .askEachTime, true)]
          as [(Bool, PairedDeviceCapabilities.PortTunnel, Bool)])
    func openPageRenewsALinkUnlessTheHostMustAgree(onNetwork: Bool, permission: PairedDeviceCapabilities.PortTunnel, renews: Bool) async throws {
        var capabilities = PairedDeviceCapabilities.defaultsAfterPairing
        capabilities.portTunnel = permission
        let peer = TrustedPeer(id: .generate(), kind: .iphone, publicKey: try .init(rawRepresentation: Data(repeating: 1, count: 32)),
                               displayName: "phone", capabilities: capabilities, pairedAt: .now, lastSeenAt: nil)
        let server = ListeningServer(binding: .init(port: 3000, scope: onNetwork ? .lan : .loopback, processName: "node", pid: 10, host: "127.0.0.1"),
                                     startTime: 10, arguments: ["node"], folder: "/repo")
        let approvals = BrowserTunnelApprovalStore(servers: .init(read: { _ in server }, isListening: { _ in true }))
        let start = Date(timeIntervalSince1970: 1_000_000)
        approvals.approve(deviceID: peer.id, port: 3000, until: start.addingTimeInterval(900),
                          server: .init(link: try #require(BrowserDestination(host: "localhost", port: 3000)), worktree: "/repo", listening: server))
        func access(after seconds: TimeInterval) async -> WorktreeManagementResponse {
            await approvals.access(by: peer, host: "localhost", port: 3000, pageIsOpen: true, now: start.addingTimeInterval(seconds)) { _ in
                PageAccess.serverStopped(3000)
            }
        }
        #expect(await access(after: 800) == .ok)
        #expect(await access(after: 901) == (renews ? .ok : PageAccess.accessEnded(3000)))
    }

    /// A server on every address often starts again when a file changes.
    @Test(arguments: [("localhost", "127.0.0.1"), ("localhost", "::1"), ("127.0.0.1", "::1")])
    func accessFromALinkSurvivesARestartOfANetworkServer(linkHost: String, listeningHost: String) async throws {
        let peer = TrustedPeer(id: .generate(), kind: .iphone, publicKey: try .init(rawRepresentation: Data(repeating: 1, count: 32)),
                               displayName: "phone", capabilities: .defaultsAfterPairing, pairedAt: .now, lastSeenAt: nil)
        let link = try #require(BrowserDestination(host: linkHost, port: 3000))
        func server(pid: Int32, command: String = "board.js") -> ListeningServer {
            .init(binding: .init(port: 3000, scope: .lan, processName: "node", pid: pid, host: listeningHost),
                  startTime: Int64(pid), arguments: ["node", command], folder: "/repo")
        }
        for (next, expected) in [(server(pid: 11), .ok), (server(pid: 12, command: "other.js"), PageAccess.serverChanged(3000))] {
            let approvals = BrowserTunnelApprovalStore(servers: .init(read: { _ in next }, isListening: { $0.isSameProcess(as: next) }))
            approvals.approve(deviceID: peer.id, host: linkHost, port: 3000, until: .now.addingTimeInterval(900),
                              server: .init(link: link, worktree: "/repo", listening: server(pid: 10)))
            let answer = await approvals.access(by: peer, host: linkHost, port: 3000, pageIsOpen: true) { request in
                guard case .openResource("/repo", .port(3000, let host, nil)) = request,
                      let listener = PortBinding.worktreePorts(from: [next.binding], requestedHost: host).first else {
                    return PageAccess.serverStopped(3000)
                }
                guard approvals.admits(listener, among: [next.binding]) else {
                    return PageAccess.needsHostApproval(3000, hostHasSettings: true)
                }
                return .openResource(.url(listener.url!))
            }
            #expect(answer == expected)
        }
    }

    @Test("@spec REMOTE-13.83: When a preview names a recipient, the host shall disclose its offer and bytes only to that authenticated device or a local viewer.")
    func recipientLimitsListAndRead() async throws {
        let store = RemoteOpenStore()
        let owner = RemoteDeviceID.generate()
        let other = RemoteDeviceID.generate()
        let bytes = Data([42])
        let published = try await store.publishPreviews([.init(filename: "notes", bytes: bytes)], worktree: "/repo",
                                                       paneSessionName: "pane", ownerDeviceID: owner)
        let offer = try #require(published.first)
        #expect(await store.list(worktree: "/repo", deviceID: other).isEmpty)
        #expect(await store.list(worktree: "/repo", deviceID: owner) == [offer])
        #expect(try await store.read(id: offer.id, worktree: "/repo", offset: 0, deviceID: owner) == bytes)
        await #expect(throws: RemoteOpenStore.Failure.self) {
            try await store.read(id: offer.id, worktree: "/repo", offset: 0, deviceID: other)
        }
    }

    @Test("@spec IOS-12.11: When graftty open offers a resource to a controlling Mac, the host shall disclose its listing and bytes only to that Mac; a file offered to GrafttyMobile shall name no recipient.")
    func openedResourcesReachOnlyTheControllingMac() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".txt")
        let bytes = Data("Notes".utf8)
        try bytes.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let store = RemoteOpenStore()
        let mac = RemoteDeviceID.generate(), other = RemoteDeviceID.generate()
        let client = DisplayClientID("ssh-\(mac.value)-\(UUID().uuidString)")
        defer { BrowserTunnelApprovalStore.shared.revoke(deviceID: mac) }

        let document = try OpenResourceTarget.prepare(file.path)
        let addressed = try await store.offer(document, to: client, fileRecipient: mac, worktree: "/repo", paneSessionName: "pane",
                                              listeners: Self.listeners())
        #expect(addressed.browserOwnerDeviceID == mac)
        #expect(addressed.paneSessionName == "pane")
        #expect(!addressed.isNativePreview)
        let link = try await store.offer(OpenResourceTarget.prepare("http://localhost:43117/"), to: client, fileRecipient: mac,
                                         worktree: "/repo", paneSessionName: "pane", listeners: Self.listeners(43117))
        #expect(link.browserOwnerDeviceID == mac)
        let approvals = BrowserTunnelApprovalStore.shared
        #expect(approvals.isApproved(deviceID: mac, host: "localhost", port: 43117))
        #expect(!approvals.isApproved(deviceID: mac, host: "localhost", port: 43118))
        #expect(!approvals.isApproved(deviceID: other, host: "localhost", port: 43117))

        #expect(await store.list(worktree: "/repo", deviceID: mac) == [addressed, link])
        #expect(await store.list(worktree: "/repo", deviceID: other).isEmpty)
        #expect(try await store.read(id: addressed.id, worktree: "/repo", offset: 0, deviceID: mac) == bytes)
        await #expect(throws: RemoteOpenStore.Failure.self) {
            try await store.read(id: addressed.id, worktree: "/repo", offset: 0, deviceID: other)
        }
        #expect(await store.filesForBrowsers(worktree: "/repo").isEmpty)
        await #expect(throws: RemoteOpenStore.Failure.self) {
            try await store.fileForBrowsers(id: addressed.id, worktree: "/repo")
        }

        let shared = try await store.offer(OpenResourceTarget.prepare(file.path), to: DisplayClientID("phone"), fileRecipient: nil,
                                           worktree: "/phone", paneSessionName: "pane", listeners: Self.listeners())
        #expect(shared == RemoteOpenOffer(id: shared.id, filename: file.lastPathComponent, byteCount: bytes.count,
                                          paneSessionName: "pane", createdAt: shared.createdAt))
        #expect(await store.list(worktree: "/phone", deviceID: other) == [shared])
    }

    @Test("@spec IMAGE-2.7: When validated image snapshots are offered to mobile, the application shall attach explicit image intent and recipient metadata, preserve revision ordering and replace only older image snapshots in the same worktree and pane.")
    func imageSnapshotMetadataAndReplacement() async throws {
        let store = RemoteOpenStore()
        let bytes = Data([1, 2, 3])
        let phone = RemoteDeviceID(value: "phone")
        let file = try await store.offerSnapshot(bytes: bytes, filename: "file.png", worktree: "/a", paneSessionName: "pane")
        let old = try await store.offerSnapshot(bytes: bytes, filename: "old.png", worktree: "/a", paneSessionName: "pane", previewRevision: 1, previewKind: "image", previewOwnerDeviceID: phone)
        let other = try await store.offerSnapshot(bytes: bytes, filename: "other.png", worktree: "/b", paneSessionName: "pane", previewRevision: 1, previewKind: "image", previewOwnerDeviceID: phone)
        let latest = try await store.offerSnapshot(bytes: bytes, filename: "latest.png", worktree: "/a", paneSessionName: "pane", previewRevision: 2, previewKind: "image", previewOwnerDeviceID: phone)
        #expect(latest.previewKind == "image")
        #expect(latest.previewOwnerDeviceID == phone)
        #expect(latest.browserOwnerDeviceID == nil)
        #expect(file.previewKind == nil)
        #expect(await store.list(worktree: "/a") == [file, latest])
        #expect(await store.list(worktree: "/b") == [other])
        await #expect(throws: RemoteOpenStore.Failure.self) {
            try await store.read(id: old.id, worktree: "/a", offset: 0)
        }
        await #expect(throws: RemoteOpenStore.Failure.self) {
            try await store.offerSnapshot(bytes: bytes, filename: "stale.png", worktree: "/a", paneSessionName: "pane", previewRevision: 1, previewKind: "image", previewOwnerDeviceID: phone)
        }
    }
    @Test func snapshotsAndScopesFiles() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".html")
        defer { try? FileManager.default.removeItem(at: url) }
        let original = Data(repeating: 65, count: RemoteOpenOffer.chunkBytes + 3)
        try original.write(to: url)
        let store = RemoteOpenStore()
        let offer = try await store.offer(file: url, worktree: "/project", now: Date(timeIntervalSince1970: 0))
        try Data("changed".utf8).write(to: url)
        #expect(await store.list(worktree: "/other", now: Date(timeIntervalSince1970: 1)).isEmpty)
        #expect(await store.list(worktree: "/project", now: Date(timeIntervalSince1970: 1)) == [offer])
        let first = try await store.read(id: offer.id, worktree: "/project", offset: 0, now: Date(timeIntervalSince1970: 1))
        let last = try await store.read(id: offer.id, worktree: "/project", offset: first.count, now: Date(timeIntervalSince1970: 1))
        #expect(first + last == original)
        await #expect(throws: (any Error).self) {
            try await store.read(id: offer.id, worktree: "/other", offset: 0, now: Date(timeIntervalSince1970: 1))
        }
        await #expect(throws: (any Error).self) {
            try await store.read(id: offer.id, worktree: "/project", offset: -1, now: Date(timeIntervalSince1970: 1))
        }
        #expect(await store.list(worktree: "/project", now: Date(timeIntervalSince1970: 901)).isEmpty)
    }

    @Test func rejectsDirectoriesAndOversizedFiles() async throws {
        let store = RemoteOpenStore()
        await #expect(throws: (any Error).self) {
            try await store.offer(file: FileManager.default.temporaryDirectory, worktree: "/project")
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(repeating: 0, count: RemoteOpenOffer.maxBytes + 1).write(to: url)
        await #expect(throws: (any Error).self) {
            try await store.offer(file: url, worktree: "/project")
        }
    }

    @Test("@spec REMOTE-4.3: When graftty open offers a URL to a mobile pane, the application shall grant an expiring tunnel approval only for the offered loopback host and port and the paired device owning the pane.")
    func urlOfferCreatesDeviceScopedTunnelApproval() async throws {
        let store = RemoteOpenStore()
        let phone = RemoteDeviceID(value: UUID().uuidString)
        let other = RemoteDeviceID(value: UUID().uuidString)
        let owner = DisplayClientID("ssh-\(phone.value)-\(UUID().uuidString)")
        let approvals = BrowserTunnelApprovalStore.shared
        defer { approvals.revoke(deviceID: phone) }
        let now = Date()
        let localURL = URL(string: "http://localhost:3000/docs")!
        #expect(!RemoteOpenStore.Failure.invalidBrowserOwner.localizedDescription.contains("mobile"))
        await #expect(throws: RemoteOpenStore.Failure.self) {
            try await store.offer(file: localURL, worktree: "/project")
        }
        let binding = PortBinding(port: 3000, scope: .loopback, processName: "test", pid: getpid(), host: "127.0.0.1")
        let server = BrowserTunnelApprovalStore.KnownServer(
            link: try #require(BrowserDestination(url: localURL)), worktree: "/project",
            listening: .init(binding: binding, startTime: 1, arguments: [], folder: nil))
        let offer = try await store.offer(file: localURL, worktree: "/project", browserOwnerClientID: owner, server: server, now: now)
        #expect(await store.list(worktree: "/project", deviceID: phone) == [offer])
        #expect(await store.list(worktree: "/project", deviceID: other).isEmpty)
        await #expect(throws: RemoteOpenStore.Failure.self) {
            try await store.read(id: offer.id, worktree: "/project", offset: 0, deviceID: other)
        }
        #expect(approvals.isApproved(deviceID: phone, host: "localhost", port: 3000, now: now))
        #expect(!approvals.isApproved(deviceID: phone, host: "127.0.0.1", port: 3000, now: now))
        #expect(!approvals.isApproved(deviceID: phone, host: "localhost", port: 3001, now: now))
        #expect(!approvals.isApproved(deviceID: other, host: "localhost", port: 3000, now: now))
        #expect(!approvals.isApproved(deviceID: phone, host: "localhost", port: 3000, now: now.addingTimeInterval(900)))
        let lan = URL(string: "http://192.168.0.1:3000")!
        _ = try await store.offer(file: lan, worktree: "/project", browserOwnerClientID: owner, now: now)
        #expect(!approvals.isApproved(deviceID: phone, host: "192.168.0.1", port: 3000, now: now))
        approvals.revoke(deviceID: phone)
        #expect(!approvals.isApproved(deviceID: phone, host: "localhost", port: 3000, now: now))
    }
}
