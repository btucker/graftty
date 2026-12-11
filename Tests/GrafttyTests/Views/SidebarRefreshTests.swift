import AppKit
import Combine
import SwiftUI
import Testing
import GrafttyKit
import GrafttyProtocol
@testable import Graftty

@MainActor
struct SidebarRefreshTests {
    private let owner = WorktreeOrigin(deviceID: .init(value: "sidebar-test"), deviceLabel: "Test", relayDepth: 0)

    @Test("@spec LAYOUT-2.146: When a periodic sidebar snapshot leaves application state unchanged, the application shall avoid writing back the state binding.")
    func unchangedSnapshotDoesNotPublishState() {
        var repo = RepoEntry(path: "/repo", displayName: "Project", worktrees: [WorktreeEntry(path: "/repo", branch: "main")])
        repo.iconOverride = .initials("PR")
        var state = AppState(repos: [repo])
        var writes = 0
        let binding = Binding(get: { state }, set: { state = $0; writes += 1 })
        let controller = SidebarHostController()
        let initial = controller.snapshot(state: binding, owner: owner, remote: [])
        #expect(writes == 1)
        writes = 0
        for _ in 0..<5 {
            #expect(controller.snapshot(state: binding, owner: owner, remote: []) == initial)
        }
        #expect(writes == 0)
    }

    @Test("@spec LAYOUT-2.147: While a project's icon bytes remain unchanged, the application shall reuse its derived sidebar color and revision across refreshes and recalculate them when the icon changes.")
    func iconMetadataIsReusedUntilBytesChange() async throws {
        var computations = 0
        let controller = SidebarHostController(resolveAccent: { data in
            computations += 1
            return ProjectIconDiscovery.accentHex(data)
        })
        var repo = RepoEntry(path: "/repo", displayName: "Project", worktrees: [])
        func png(_ color: NSColor) throws -> Data {
            let image = NSImage(size: NSSize(width: 16, height: 16))
            image.lockFocus()
            color.setFill()
            NSBezierPath(rect: NSRect(x: 0, y: 0, width: 16, height: 16)).fill()
            image.unlockFocus()
            let bitmap = try #require(image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
            return try #require(bitmap.representation(using: .png, properties: [:]))
        }
        func waitResolved(_ entry: RepoEntry) async throws {
            for _ in 0..<200 {
                if controller.hasResolvedIcon(for: entry) { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            Issue.record("Timed out waiting for icon resolution")
        }
        repo.iconOverride = .image(try png(.red))
        controller.refreshIcons([repo])
        try await waitResolved(repo)
        let first = controller.project(for: repo, owner: owner)
        for _ in 0..<5 { #expect(controller.project(for: repo, owner: owner) == first) }
        #expect(computations == 1)
        let currentOverride = repo.iconOverride
        repo.iconOverride = nil
        controller.refreshIcons([repo])
        repo.iconOverride = currentOverride
        controller.refreshIcons([repo])
        try await waitResolved(repo)
        #expect(controller.project(for: repo, owner: owner) == first,
                "Restoring the same custom icon must supersede the pending automatic discovery")
        repo.iconOverride = .image(try png(.blue))
        controller.refreshIcons([repo])
        try await waitResolved(repo)
        let changed = controller.project(for: repo, owner: owner)
        #expect(changed.iconRevision != first.iconRevision)
        #expect(changed.accentHex != first.accentHex)
        #expect(computations == 2)
        repo.iconOverride = .initials("PR")
        controller.refreshIcons([repo])
        #expect(controller.project(for: repo, owner: owner).accentHex == nil)
        #expect(controller.project(for: repo, owner: owner).iconRevision == nil)
    }

    @Test("@spec PERF-1.62: When a discovered project icon file changes, the Mac shall refresh that project's thumbnail without waiting for the discovery fallback.", .timeLimit(.minutes(1)))
    func changedIconFileRefreshes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("favicon.png")
        func write(_ color: NSColor) throws {
            let image = NSImage(size: .init(width: 4, height: 4))
            image.lockFocus()
            color.setFill()
            NSBezierPath(rect: NSRect(x: 0, y: 0, width: 4, height: 4)).fill()
            image.unlockFocus()
            let bitmap = try #require(image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
            try #require(bitmap.representation(using: .png, properties: [:])).write(to: file, options: .atomic)
        }
        let repo = RepoEntry(path: root.path, displayName: "Project", worktrees: [])
        let controller = SidebarHostController()
        var thumbnails = controller.$icons.compactMap { $0[repo.id.uuidString] }.values.makeAsyncIterator()
        try write(.red)
        controller.refreshIcons([repo])
        let initial = try #require(await thumbnails.next())
        try write(.blue)
        let updated = try #require(await thumbnails.next())
        #expect(updated != initial)
        #expect(controller.iconData(for: repo) == updated)
    }

    @Test("@spec PERF-1.20: When a sidebar refresh re-resolves a project icon that has not changed, the application shall not publish a project icon change.")
    func unchangedInitialsIconDoesNotPublish() {
        var repo = RepoEntry(path: "/repo", displayName: "Project", worktrees: [])
        repo.iconOverride = .initials("PR")
        let controller = SidebarHostController()
        controller.refreshIcons([repo])
        var published = 0
        let subscription = controller.objectWillChange.sink { published += 1 }
        defer { subscription.cancel() }
        controller.refreshIcons([repo], force: true)
        #expect(published == 0)
    }

    @Test func unchangedSnapshotPreservesPersistenceRevisionAndStillNormalizesInvalidOrder() {
        var pinned = WorktreeEntry(path: "/repo/wt-a", branch: "a")
        pinned.isPinned = true
        var repo = RepoEntry(path: "/repo", displayName: "Project", worktrees: [
            WorktreeEntry(path: "/repo", branch: "main"),
            pinned,
            WorktreeEntry(path: "/repo/wt-b", branch: "b"),
        ])
        repo.iconOverride = .initials("PR")
        var state = AppState(repos: [repo])
        let controller = SidebarHostController()
        let first = controller.snapshot(state: &state, owner: owner, remote: [])
        let seededRevision = state.persistenceRevision

        let second = controller.snapshot(state: &state, owner: owner, remote: [])
        #expect(second == first)
        #expect(state.persistenceRevision == seededRevision)

        // Out-of-order worktrees (unpinned before pinned) must still normalize.
        state.repos[0].worktrees.swapAt(1, 2)
        let disorderedRevision = state.persistenceRevision
        _ = controller.snapshot(state: &state, owner: owner, remote: [])
        #expect(state.repos[0].worktrees.map(\.path) == ["/repo", "/repo/wt-a", "/repo/wt-b"])
        #expect(state.persistenceRevision != disorderedRevision)

        // Legacy emoji without emojiSource must still migrate.
        state.repos[0].worktrees[1].emoji = "🚀"
        state.repos[0].worktrees[1].emojiSource = nil
        let emojiRevision = state.persistenceRevision
        _ = controller.snapshot(state: &state, owner: owner, remote: [])
        #expect(state.repos[0].worktrees[1].emojiSource == .manual || state.repos[0].worktrees[1].emoji == nil)
        #expect(state.persistenceRevision != emojiRevision)
    }

    @Test func paneTitleOnlyChangeDoesNotBumpHostDataRevision() async throws {
        var repo = RepoEntry(path: "/repo", displayName: "Project", worktrees: [
            WorktreeEntry(path: "/repo", branch: "main")
        ])
        repo.iconOverride = .initials("PR")
        var state = AppState(repos: [repo])
        let binding = Binding(get: { state }, set: { state = $0 })
        let controller = SidebarHostController()
        let storeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("sidebar-refresh-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: storeURL) }
        let remotes = RemoteMacsModel(store: RemoteMacStore(storeURL: storeURL))

        func makeRow(title: String, isBusy: Bool) -> WorktreePanes {
            WorktreePanes(
                path: "/repo", displayName: "main", repoDisplayName: "Project",
                repositoryID: "/repo", displayBranch: "main", state: .running,
                isMainCheckout: true, prBadge: nil, stats: nil, attentionText: nil,
                layout: .leaf(sessionName: "s1", title: title, attentionText: nil, isBusy: isBusy, attentionSource: nil),
                origin: controller.owner
            )
        }

        await controller.refreshHostData(state: binding, remoteMacsModel: remotes) {
            [makeRow(title: "bash", isBusy: false)]
        }
        let initialRevision = controller.hostDataRevision
        #expect(initialRevision == 1)

        await controller.refreshHostData(state: binding, remoteMacsModel: remotes) {
            [makeRow(title: "claude: thinking...", isBusy: false)]
        }
        #expect(controller.hostDataRevision == initialRevision)

        await controller.refreshHostData(state: binding, remoteMacsModel: remotes) {
            [makeRow(title: "claude: thinking...", isBusy: true)]
        }
        #expect(controller.hostDataRevision == initialRevision + 1)
    }

    @Test func bindingSnapshotCachesAlternatingRemoteSetsWithoutRewriting() {
        var repo = RepoEntry(path: "/repo", displayName: "Project", worktrees: [
            WorktreeEntry(path: "/repo", branch: "main")
        ])
        repo.iconOverride = .initials("PR")
        var state = AppState(repos: [repo])
        var writes = 0
        let binding = Binding(get: { state }, set: { state = $0; writes += 1 })
        let controller = SidebarHostController()
        let remoteID = RemoteDeviceID(value: "remote-a")
        let remoteA = [SidebarProject(id: "remote-a:repo", repositoryID: "/r", name: "Remote A",
                                      owner: WorktreeOrigin(deviceID: remoteID, deviceLabel: "A", relayDepth: 0))]

        let snapAll = controller.snapshot(state: binding, owner: owner, remote: remoteA,
                                          authoritativeRemoteOwners: [remoteID], savedRemoteOwners: [remoteID])
        let snapDirect = controller.snapshot(state: binding, owner: owner, remote: remoteA,
                                             authoritativeRemoteOwners: [], savedRemoteOwners: nil)
        writes = 0
        for _ in 0..<3 {
            #expect(controller.snapshot(state: binding, owner: owner, remote: remoteA,
                                        authoritativeRemoteOwners: [remoteID], savedRemoteOwners: [remoteID]) == snapAll)
            #expect(controller.snapshot(state: binding, owner: owner, remote: remoteA,
                                        authoritativeRemoteOwners: [], savedRemoteOwners: nil) == snapDirect)
        }
        #expect(writes == 0)
    }
}
