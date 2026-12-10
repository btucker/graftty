import Foundation
import Testing
@testable import GrafttyKit
import GrafttyProtocol

struct WorktreePreviewCatalogTests {
    @Test("@spec PREVIEW-2.16: When retaining preview history, the host shall expire collections after seven days, retain at most 32 per worktree and 128 globally within 256 MiB, and remove a deleted worktree's offers and files.")
    func boundsAndDeletesStoredPreviews() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = RemoteOpenStore(previewDirectory: dir)
        let start = Date()
        var first: UUID?
        for i in 0..<33 {
            let offers = try await store.publishPreviews([.init(filename: "one", bytes: Data([1]))],
                worktree: "/a", paneSessionName: "pane-\(i)", ownerDeviceID: .init(value: "phone"), now: start)
            if i == 0 { first = offers.first?.id }
        }
        let oldest = try #require(first)
        #expect(await store.list(worktree: "/a").count == 32)
        await #expect(throws: (any Error).self) { try await store.read(id: oldest, worktree: "/a", offset: 0) }
        _ = try await store.publishPreviews([.init(filename: "two", bytes: Data([2]))], worktree: "/b",
            paneSessionName: "b", ownerDeviceID: nil, now: start)
        try await store.removeWorktree("/a")
        #expect(await store.list(worktree: "/a").isEmpty)
        let restored = RemoteOpenStore(previewDirectory: dir)
        #expect(await restored.list(worktree: "/b").count == 1)
        #expect(await restored.list(worktree: "/b", now: start.addingTimeInterval(7 * 86400)).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["index.json"])
    }

    @Test func deletedWorktreeRevokesAnUnpublishedRequest() async throws {
        let store = RemoteOpenStore()
        let request = await store.beginPreviewRequest(worktree: "/a")
        try await store.removeWorktree("/a")
        await #expect(throws: RemoteOpenStore.Failure.superseded) {
            try await store.publishPreviews([.init(filename: "one", bytes: Data())], worktree: "/a",
                paneSessionName: "p", ownerDeviceID: nil, request: request)
        }
        #expect(await store.list(worktree: "/a").isEmpty)
    }

    @Test func enforcesGlobalByteAndCollectionLimits() async throws {
        let store = RemoteOpenStore()
        let payload = FilePreviewLoader.Snapshot(filename: "large", bytes: Data(count: 16 * 1024 * 1024))
        for i in 0..<17 {
            _ = try await store.publishPreviews([payload], worktree: "/tree-\(i)", paneSessionName: "p", ownerDeviceID: nil)
        }
        #expect(await store.list(worktree: "/tree-0").isEmpty)
        #expect(await store.list(worktree: "/tree-1").count == 1)
        for i in 17...129 {
            _ = try await store.publishPreviews([.init(filename: "empty", bytes: Data())],
                worktree: "/tree-\(i)", paneSessionName: "p", ownerDeviceID: nil)
        }
        #expect(await store.list(worktree: "/tree-1").isEmpty)
        #expect(await store.list(worktree: "/tree-2").count == 1)
    }

    @Test func storesSharingAnIndexSeeEvictions() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = RemoteOpenStore(previewDirectory: root), second = RemoteOpenStore(previewDirectory: root)
        let file = FilePreviewLoader.Snapshot(filename: "plan", bytes: Data([1]))
        _ = try await first.publishPreviews([file], worktree: "/a", paneSessionName: "pane", ownerDeviceID: nil)
        #expect(await second.list(worktree: "/a").count == 1)
        try await first.removeWorktree("/a")
        _ = try await second.publishPreviews([file], worktree: "/b", paneSessionName: "pane", ownerDeviceID: nil)
        #expect(await first.list(worktree: "/b").count == 1)
        #expect(await second.list(worktree: "/a").isEmpty)
    }

    @Test("@spec IMAGE-2.12: When files are previewed in a worktree, the host shall retain their collections for all authorized clients of that worktree, independently of the originating pane, display owner, and temporary delivery expiry.")
    func sharedCollectionsSurviveNewRequestsAndRestart() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = RemoteOpenStore(previewDirectory: root)
        let first = try await store.publishPreviews([.init(filename: "plan.html", bytes: Data("first".utf8))],
            worktree: "/a", paneSessionName: "agent-a", ownerDeviceID: nil)
        _ = try await store.publishPreviews([.init(filename: "plan.html", bytes: Data("second".utf8))],
            worktree: "/a", paneSessionName: "agent-b", ownerDeviceID: .init(value: "phone"))
        #expect(await store.list(worktree: "/a", now: Date().addingTimeInterval(901)).count == 2)
        #expect(await store.list(worktree: "/b").isEmpty)
        let restored = RemoteOpenStore(previewDirectory: root)
        #expect(await restored.list(worktree: "/a").count == 2)
        let id = try #require(first.first?.id)
        #expect(try await restored.read(id: id, worktree: "/a", offset: 0) == Data("first".utf8))
        await #expect(throws: (any Error).self) { try await restored.read(id: id, worktree: "/b", offset: 0) }
    }
    @Test("@spec IMAGE-2.13: When a preview's automatic delivery expires or is withdrawn, the host shall retain it in the worktree library without automatically reopening it on a device.")
    func deliveryIsTemporaryButLibraryIsDurable() async throws {
        let store = RemoteOpenStore()
        let offers = try await store.publishPreviews([.init(filename: "plan.html", bytes: Data("plan".utf8))],
            worktree: "/a", paneSessionName: "agent", ownerDeviceID: .init(value: "phone"))
        #expect(await store.list(worktree: "/a").first?.previewOwnerDeviceID != nil)
        await store.withdraw(id: try #require(offers.first?.id), worktree: "/a")
        #expect(await store.list(worktree: "/a").count == 1)
        #expect(await store.list(worktree: "/a").first?.previewOwnerDeviceID == nil)
        _ = try await store.publishPreviews([.init(filename: "next.html", bytes: Data())],
            worktree: "/a", paneSessionName: "agent", ownerDeviceID: .init(value: "phone"))
        #expect(await store.list(worktree: "/a", now: Date().addingTimeInterval(901)).allSatisfy { $0.previewOwnerDeviceID == nil })
    }
    @Test("Preview creation times survive delivery, withdrawal and catalog reload.")
    func timestampsSurviveCatalogReload() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = RemoteOpenStore(previewDirectory: root)
        let now = Date()
        let offers = try await store.publishPreviews([.init(filename: "plan.html", bytes: Data())],
            worktree: "/a", paneSessionName: "pane", ownerDeviceID: .init(value: "phone"), now: now)
        #expect(offers.first?.createdAt == now)
        await store.withdraw(id: try #require(offers.first?.id), worktree: "/a")
        let restored = RemoteOpenStore(previewDirectory: root)
        #expect(await restored.list(worktree: "/a").first?.createdAt == now)
    }

}
