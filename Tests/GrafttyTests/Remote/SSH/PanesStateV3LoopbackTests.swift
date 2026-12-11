#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
@testable import Graftty
import GrafttyHostAgent
@testable import GrafttyKit
import GrafttyProtocol
@testable import GrafttyRemoteClient
import Testing

@Suite("PanesStateV3Loopback", .serialized)
struct PanesStateV3LoopbackTests {
    @Test("@spec REMOTE-37.9: When a viewer advertises peer IDs absent from host relay data, the broker shall omit them from shared snapshot fetch exclusions.")
    func unknownRelayIDsDoNotAffectFetch() async {
        let broker = PanesStateV3Broker { _ in .snapshot([], sidebar: nil) }
        let unknown = RemoteDeviceID(value: "unknown")
        let handle = await broker.subscribe(.init(directDeviceIDs: [unknown])) { _ in }
        #expect(await broker.commonExcludedDeviceIDs.isEmpty)
        await handle.updateHello(.init(lastRevision: "same", directDeviceIDs: [unknown]))
        #expect(await broker.commonExcludedDeviceIDs.isEmpty)
        handle.cancel()
    }

    @Test("@spec REMOTE-37.6: When updated peers connect over SSH, panes-state-v3 shall negotiate with automatic fallback to panes-state-v2z, stream single-worktree deltas, resume unchanged reconnects from HostSnapshotCache with zero worktree bytes, resync on unknown revisions, serve on-demand WorktreeDetail RPCs, and exclude directly-connected peer origins from relayed feeds.", .timeLimit(.minutes(1)))
    func v3EndToEndLoopbackAndFallback() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("graftty-v3-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let hostKey = Curve25519.Signing.PrivateKey()
        let clientKey = Curve25519.Signing.PrivateKey()
        let hostPub = try RemoteIdentityPublicKey(rawRepresentation: hostKey.publicKey.rawRepresentation)
        let clientPub = try RemoteIdentityPublicKey(rawRepresentation: clientKey.publicKey.rawRepresentation)
        let hostFP = RemoteIdentityFingerprint(of: hostPub)
        let store = TrustedPeerStore(directory: root)
        let now = Date()
        try store.add(TrustedPeer(
            id: RemoteDeviceID(value: "viewer-mobile"),
            kind: .iphone,
            publicKey: clientPub,
            displayName: "Viewer iPhone",
            capabilities: .init(terminalControl: .allowed, portTunnel: .disabled, screenView: .disabled, screenControl: .disabled, worktreeManagement: .allowed),
            pairedAt: now,
            lastSeenAt: now
        ))

        let localHostID = RemoteDeviceID(value: "mac-a")
        let peerBID = RemoteDeviceID(value: "mac-b")
        let peerCID = RemoteDeviceID(value: "linux-c")

        actor HostWorld {
            let localHostID: RemoteDeviceID
            let peerBID: RemoteDeviceID
            let peerCID: RemoteDeviceID
            let history: WorktreeHistory
            let brief: WorktreeBrief
            var localTitle = "codex"
            var localBusy = false

            init(localHostID: RemoteDeviceID, peerBID: RemoteDeviceID, peerCID: RemoteDeviceID) {
                self.localHostID = localHostID
                self.peerBID = peerBID
                self.peerCID = peerCID
                var history = WorktreeHistory(origin: .init(date: Date(timeIntervalSince1970: 1_750_000_000), source: .user))
                history.expectLaunchPrompt("secret launch prompt", runtime: "codex")
                history.record(WorktreeHistory.UserInput(text: "secret launch prompt", at: Date(timeIntervalSince1970: 1_750_000_005), runtime: "codex"))
                history.record(.init(id: "resp-1", text: "Full cold response body", at: Date(timeIntervalSince1970: 1_750_000_010), runtime: "codex", isFinal: true))
                var brief = WorktreeBrief(
                    recap: AttentionRecap(title: "Phase 3", completed: "Building", next: "Test", historyEntry: .init(headline: "Milestone 1")),
                    at: Date(timeIntervalSince1970: 1_750_000_020)
                )
                var sparse = WorktreeContextUpdate()
                sparse.receiptID = UUID()
                sparse.historyEntry = .init(headline: "Milestone 2")
                var recap = AttentionRecap(title: "Phase 3", completed: "Testing", next: "Ship")
                recap.contextUpdate = sparse
                brief.update(recap, at: Date(timeIntervalSince1970: 1_750_000_030))
                self.history = history
                self.brief = brief
            }

            func makeFullRows() -> [WorktreePanes] {
                let local1 = WorktreePanes(
                    path: "/repo/wt-1", displayName: "wt-1", repoDisplayName: "repo", repositoryID: "/repo",
                    displayBranch: "feat-1", state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil,
                    layout: .leaf(sessionName: "s-1", title: localTitle, attentionText: nil, isBusy: localBusy, attentionSource: nil),
                    origin: WorktreeOrigin(deviceID: localHostID, deviceLabel: "Mac A", relayDepth: 0),
                    sidebar: SidebarWorktreeMetadata(id: "mac-a:repo:/repo/wt-1", projectID: "mac-a:repo", brief: brief, history: history)
                )
                let local2 = WorktreePanes(
                    path: "/repo/wt-2", displayName: "wt-2", repoDisplayName: "repo", repositoryID: "/repo",
                    displayBranch: "feat-2", state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil,
                    layout: .leaf(sessionName: "s-2", title: "idle", attentionText: nil, isBusy: false, attentionSource: nil),
                    origin: WorktreeOrigin(deviceID: localHostID, deviceLabel: "Mac A", relayDepth: 0),
                    sidebar: SidebarWorktreeMetadata(id: "mac-a:repo:/repo/wt-2", projectID: "mac-a:repo")
                )
                let relayedB = WorktreePanes(
                    path: "relay-worktree-b", displayName: "b-wt", repoDisplayName: "repo-b", repositoryID: "relay-repo-b",
                    displayBranch: "main", state: .running, isMainCheckout: true, prBadge: nil, stats: nil, attentionText: nil, layout: nil,
                    origin: WorktreeOrigin(deviceID: peerBID, deviceLabel: "Mac B", relayDepth: 1),
                    sidebar: SidebarWorktreeMetadata(id: "mac-b:repo:/b", projectID: "mac-b:repo")
                )
                let relayedC = WorktreePanes(
                    path: "relay-worktree-c", displayName: "c-wt", repoDisplayName: "repo-c", repositoryID: "relay-repo-c",
                    displayBranch: "main", state: .running, isMainCheckout: true, prBadge: nil, stats: nil, attentionText: nil, layout: nil,
                    origin: WorktreeOrigin(deviceID: peerCID, deviceLabel: "Linux C", relayDepth: 1),
                    sidebar: SidebarWorktreeMetadata(id: "linux-c:repo:/c", projectID: "linux-c:repo")
                )
                return [local1, local2, relayedB, relayedC]
            }

            func makeSnapshot() -> PanesStateMessage {
                let sidebar = SidebarSnapshot(projects: [
                    SidebarProject(id: "mac-a:repo", repositoryID: "/repo", name: "Repo", owner: WorktreeOrigin(deviceID: localHostID, deviceLabel: "Mac A", relayDepth: 0)),
                    SidebarProject(id: "mac-b:repo", repositoryID: "relay-repo-b", name: "Repo B", owner: WorktreeOrigin(deviceID: peerBID, deviceLabel: "Mac B", relayDepth: 1)),
                    SidebarProject(id: "linux-c:repo", repositoryID: "relay-repo-c", name: "Repo C", owner: WorktreeOrigin(deviceID: peerCID, deviceLabel: "Linux C", relayDepth: 1)),
                ])
                return .snapshot(makeFullRows(), sidebar: sidebar)
            }

            func setLocalTitle(_ title: String, busy: Bool) {
                localTitle = title
                localBusy = busy
            }
        }

        actor WireRecorder {
            var outbound: [PanesStateMessage] = []
            func record(_ msg: PanesStateMessage) { outbound.append(msg) }
            func clear() { outbound.removeAll() }
            func snapshot() -> [PanesStateMessage] { outbound }
        }

        let world = HostWorld(localHostID: localHostID, peerBID: peerBID, peerCID: peerCID)
        let recorder = WireRecorder()
        let broker = PanesStateV3Broker(localDeviceID: localHostID) { _ in
            await world.makeSnapshot()
        }

        let server = DirectSSHHostServer(
            hostKey: hostKey,
            trustedPeerStore: store,
            streamFactory: { _, _ in LoopbackV3EchoStream() },
            panesStateSubscribe: { onChange in
                await onChange(PanesStatePublication(await world.makeSnapshot()))
                return .init {}
            },
            panesStateV3Subscribe: { hello, onChange in
                await broker.subscribe(hello) { pub in
                    await recorder.record(pub.message)
                    await onChange(pub)
                }
            },
            paneControlMutator: { _ in .ok },
            worktreeManagementMutator: { request in
                if case let .worktreeDetail(worktreeID, knownRevision) = request {
                    guard let row = await world.makeFullRows().first(where: { $0.path == worktreeID }) else {
                        return .error(code: "not-found", message: "unknown worktree", forceAllowed: false, shortStatus: nil)
                    }
                    return .worktreeDetail(row.worktreeDetailResult(knownRevision: knownRevision))
                }
                return .ok
            },
            displayOwnershipStore: .init()
        )

        let client = DirectSSHHostConnection(clientKey: clientKey, expectedHostFingerprint: hostFP)
        let cache = HostSnapshotCache(directory: root.appendingPathComponent("cache"))
        do {
            let port = try await server.start(host: "127.0.0.1", port: 0)
            try await client.connect(host: "127.0.0.1", port: port)

            // 1. Open panes-state-v3 advertising peerB as directly connected.
            let panesStore = try await PanesStateSubscription.open(
                on: client,
                directDeviceIDs: { [peerBID] }
            )
            #expect(try await panesStore.waitForFirstSnapshot(timeout: .seconds(5)) == .received)
            let rows1 = await panesStore.current
            // peerB excluded; local1, local2, and indirect relayedC included.
            #expect(rows1.map(\.path) == ["/repo/wt-1", "/repo/wt-2", "relay-worktree-c"])
            // Cold history stripped on wire, detailRevision set.
            let hotWt1 = try #require(rows1.first { $0.path == "/repo/wt-1" })
            #expect(hotWt1.sidebar?.history == nil)
            #expect(hotWt1.sidebar?.brief?.history.isEmpty == true)
            let detailRev = try #require(hotWt1.sidebar?.detailRevision)
            let rev1 = try #require(await panesStore.currentRevision)

            // 2. Fetch cold detail on demand via worktree-management-v2.
            let detailResp = try await client.sendWorktreeManagement(.worktreeDetail(worktreeID: "/repo/wt-1", knownRevision: nil))
            let detail: WorktreeDetail = try {
                guard case .worktreeDetail(.detail(let d)) = detailResp else {
                    throw NSError(domain: "PanesStateV3LoopbackTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "Expected WorktreeDetailResult.detail, got \(detailResp)"])
                }
                return d
            }()
            #expect(detail.revision == detailRev)
            #expect(detail.history?.responses.first?.text == "Full cold response body")
            #expect(detail.briefHistory?.count == 2)
            // Revision-cached check returns .unchanged.
            let unchangedResp = try await client.sendWorktreeManagement(.worktreeDetail(worktreeID: "/repo/wt-1", knownRevision: detailRev))
            #expect(unchangedResp == .worktreeDetail(.unchanged(revision: detailRev)))

            // 3. Single-worktree title/busy tick emits a 1-worktree .delta frame.
            await recorder.clear()
            await world.setLocalTitle("swift test", busy: true)
            await broker.publish(await world.makeSnapshot())
            let tickDeadline = ContinuousClock.now + .seconds(3)
            while await panesStore.current.first(where: { $0.path == "/repo/wt-1" })?.layout?.leaves.first?.title != "swift test",
                  ContinuousClock.now < tickDeadline {
                try await Task.sleep(for: .milliseconds(15))
            }
            #expect(await panesStore.current.first(where: { $0.path == "/repo/wt-1" })?.layout?.leaves.first?.isBusy == true)
            let tickFrames = await recorder.snapshot()
            let deltaFrame = try #require(tickFrames.first { if case .delta = $0 { return true }; return false })
            if case let .delta(base, rev2, upserted, removed, sidebar, _) = deltaFrame {
                #expect(base == rev1)
                #expect(rev2 != rev1)
                #expect(upserted.map(\.path) == ["/repo/wt-1"])
                #expect(removed.isEmpty)
                #expect(sidebar == nil)
            }

            // 4. Live directDeviceIDs update (dropping direct link to peerB) sends a .delta restoring peerB.
            await recorder.clear()
            await panesStore.updateDirectDeviceIDs([])
            let restoreDeadline = ContinuousClock.now + .seconds(3)
            while await !panesStore.current.contains(where: { $0.path == "relay-worktree-b" }),
                  ContinuousClock.now < restoreDeadline {
                try await Task.sleep(for: .milliseconds(15))
            }
            #expect(await panesStore.current.map(\.path) == ["/repo/wt-1", "/repo/wt-2", "relay-worktree-b", "relay-worktree-c"])

            // 5. Save resume seed to HostSnapshotCache, close subscription, and reconnect -> 0-worktree delta resume!
            let seed = try #require(await panesStore.currentResumeSeed)
            try cache.saveResumeState(seed, for: localHostID)
            await panesStore.unsubscribe()

            await recorder.clear()
            let resumedStore = try await PanesStateSubscription.open(
                on: client,
                resumeSeed: { cache.loadResumeState(for: localHostID) },
                directDeviceIDs: { [] }
            )
            #expect(try await resumedStore.waitForFirstSnapshot(timeout: .seconds(5)) == .received)
            #expect(await resumedStore.current.map(\.path) == ["/repo/wt-1", "/repo/wt-2", "relay-worktree-b", "relay-worktree-c"])
            let resumeFrames = await recorder.snapshot()
            let (rBase, rNew, rUpserted, rRemoved): (String, String, [WorktreePanes], [String]) = try {
                guard case let .delta(b, n, u, r, _, _) = resumeFrames.first else {
                    throw NSError(domain: "PanesStateV3LoopbackTests", code: 2, userInfo: [NSLocalizedDescriptionKey: "Expected 0-worktree delta on unchanged resume, got \(resumeFrames)"])
                }
                return (b, n, u, r)
            }()
            #expect(rBase == seed.revision && rNew == seed.revision)
            #expect(rUpserted.isEmpty && rRemoved.isEmpty)

            // 5b. Ring-buffer incremental delta resume: while disconnected (another viewer keeps
            // broker warm or host advances while cached at `seed.revision`), reconnecting with
            // the older cached `seed` receives a 1-worktree delta instead of a full snapshot.
            await world.setLocalTitle("after-sleep", busy: false)
            await broker.publish(await world.makeSnapshot())
            await resumedStore.unsubscribe()

            await recorder.clear()
            let deltaResumedStore = try await PanesStateSubscription.open(
                on: client,
                resumeSeed: { seed },
                directDeviceIDs: { [] }
            )
            #expect(try await deltaResumedStore.waitForFirstSnapshot(timeout: .seconds(5)) == .received)
            #expect(await deltaResumedStore.current.first(where: { $0.path == "/repo/wt-1" })?.layout?.leaves.first?.title == "after-sleep")
            let deltaResumeFrames = await recorder.snapshot()
            if case let .delta(drBase, drNew, drUpserted, drRemoved, _, _) = deltaResumeFrames.first {
                #expect(drBase == seed.revision)
                #expect(drNew != seed.revision)
                #expect(drUpserted.map(\.path) == ["/repo/wt-1"])
                #expect(drRemoved.isEmpty)
            } else {
                Issue.record("Expected incremental ring-buffer delta on stale-but-buffered resume, got \(deltaResumeFrames)")
            }
            await deltaResumedStore.unsubscribe()

            // 6. Reconnect with unknown/evicted lastRevision -> server sends .resyncRequired + .snapshot.
            await recorder.clear()
            let resyncStore = try await PanesStateSubscription.open(
                on: client,
                resumeSeed: { PanesStateResumeSeed(revision: "v3-evicted-rev", rows: [], sidebar: nil) },
                directDeviceIDs: { [] }
            )
            #expect(try await resyncStore.waitForFirstSnapshot(timeout: .seconds(5)) == .received)
            #expect(await resyncStore.current.count == 4)
            let resyncFrames = await recorder.snapshot()
            #expect(resyncFrames.first == .resyncRequired)
            if case .snapshot(let snapRows, _, _) = resyncFrames.dropFirst().first {
                #expect(snapRows.count == 4)
            } else {
                Issue.record("Expected snapshot after resyncRequired, got \(resyncFrames)")
            }
            await resyncStore.unsubscribe()
        } catch {
            await client.close()
            await server.close()
            throw error
        }
        await client.close()
        await server.close()

        // 7. Automatic fallback to panes-state-v2z when server omits panesStateV3Subscribe.
        let v2zHit = LockedFlag()
        let v2zServer = DirectSSHHostServer(
            hostKey: hostKey,
            trustedPeerStore: store,
            streamFactory: { _, _ in LoopbackV3EchoStream() },
            panesStateSubscribe: { _ in .init {} },
            panesStateV2CompressedSubscribe: { onChange in
                v2zHit.set()
                await onChange(PanesStatePublication(await world.makeSnapshot()))
                return .init {}
            },
            paneControlMutator: { _ in .ok },
            displayOwnershipStore: .init()
        )
        let fallbackClient = DirectSSHHostConnection(clientKey: clientKey, expectedHostFingerprint: hostFP)
        do {
            let port = try await v2zServer.start(host: "127.0.0.1", port: 0)
            try await fallbackClient.connect(host: "127.0.0.1", port: port)
            let storeV2Z = try await PanesStateSubscription.open(on: fallbackClient)
            #expect(try await storeV2Z.waitForFirstSnapshot(timeout: .seconds(5)) == .received)
            #expect(v2zHit.value == true)
            #expect(await storeV2Z.currentRevision == nil)
            #expect(await storeV2Z.current.count == 4)
            await storeV2Z.unsubscribe()
        } catch {
            await fallbackClient.close()
            await v2zServer.close()
            throw error
        }
        await fallbackClient.close()
        await v2zServer.close()
    }

    @MainActor
    @Test("@spec REMOTE-37.7: When RemoteWorktreeRelayRouter promotes snapshots with excludingDeviceIDs and updateRoutes disabled, it shall omit excluded remote Macs without clobbering existing alias routes, and MultiHostFeedState shall report live directly-connected device IDs.")
    func relayRouterExclusionPreservesRoutesAndMultiHostDirectIDs() throws {
        let fpB = try RemoteIdentityFingerprint(rawBytes: Data(repeating: 0x11, count: 32))
        let fpC = try RemoteIdentityFingerprint(rawBytes: Data(repeating: 0x22, count: 32))
        let macB = RemoteMac(id: RemoteDeviceID(value: "mac-b"), label: "Mac B", fingerprint: fpB)
        let macC = RemoteMac(id: RemoteDeviceID(value: "linux-c"), label: "Linux C", fingerprint: fpC)
        let idB = RemoteMacIdentity(macB)
        let idC = RemoteMacIdentity(macC)

        let rowB = WorktreePanes(
            path: "/b/wt", displayName: "wt", repoDisplayName: "repoB", repositoryID: "/b", displayBranch: "main",
            state: .running, isMainCheckout: true, prBadge: nil, stats: nil, attentionText: nil,
            layout: .leaf(sessionName: "s-b", title: "shell", attentionText: nil, isBusy: false, attentionSource: nil),
            origin: WorktreeOrigin(deviceID: macB.id, deviceLabel: "Mac B", relayDepth: 0)
        )
        let rowC = WorktreePanes(
            path: "/c/wt", displayName: "wt", repoDisplayName: "repoC", repositoryID: "/c", displayBranch: "main",
            state: .running, isMainCheckout: true, prBadge: nil, stats: nil, attentionText: nil,
            layout: .leaf(sessionName: "s-c", title: "shell", attentionText: nil, isBusy: false, attentionSource: nil),
            origin: WorktreeOrigin(deviceID: macC.id, deviceLabel: "Linux C", relayDepth: 0)
        )

        let router = RemoteWorktreeRelayRouter()
        let fullPromoted = router.promotedWorktrees(
            snapshots: [idB: [rowB], idC: [rowC]],
            remoteMacs: [macB, macC]
        )
        #expect(fullPromoted.count == 2)
        let aliasB = fullPromoted[0].path
        #expect(router.resolveWorktree(aliasB)?.path == "/b/wt")

        // Filtered read-only promotion skips Mac B without deleting Mac B's alias route.
        let filteredPromoted = router.promotedWorktrees(
            snapshots: [idB: [rowB], idC: [rowC]],
            remoteMacs: [macB, macC],
            excludingDeviceIDs: [macB.id],
            updateRoutes: false
        )
        #expect(filteredPromoted.count == 1)
        #expect(filteredPromoted[0].origin?.deviceID == macC.id)
        #expect(router.resolveWorktree(aliasB)?.path == "/b/wt")

        // Filtered promotion with updateRoutes enabled still preserves excluded Mac B's alias route
        // while registering any fresh alias for non-excluded Mac C.
        let rowC2 = WorktreePanes(
            path: "/c/wt-new", displayName: "wt-new", repoDisplayName: "repoC", repositoryID: "/c", displayBranch: "feat",
            state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil,
            layout: .leaf(sessionName: "s-c2", title: "codex", attentionText: nil, isBusy: true, attentionSource: nil),
            origin: WorktreeOrigin(deviceID: macC.id, deviceLabel: "Linux C", relayDepth: 0)
        )
        let updatedFiltered = router.promotedWorktrees(
            snapshots: [idB: [rowB], idC: [rowC, rowC2]],
            remoteMacs: [macB, macC],
            excludingDeviceIDs: [macB.id],
            updateRoutes: true
        )
        #expect(updatedFiltered.count == 2)
        #expect(router.resolveWorktree(aliasB)?.path == "/b/wt")
        #expect(router.resolveWorktree(updatedFiltered[1].path)?.path == "/c/wt-new")

        // MultiHostFeedState.liveDirectDeviceIDs reports only live hosts.
        var feedState = MultiHostFeedState()
        let hostA = UUID()
        let hostB = UUID()
        feedState.setHosts([
            .init(id: hostA, label: "Mac A", deviceID: RemoteDeviceID(value: "mac-a"), isWakeable: false),
            .init(id: hostB, label: "Mac B", deviceID: macB.id, isWakeable: true),
        ])
        #expect(feedState.liveDirectDeviceIDs.isEmpty)
        feedState.apply(rows: [rowB], projects: [], from: hostB)
        #expect(feedState.liveDirectDeviceIDs == [macB.id])
        feedState.markUnavailable(hostB)
        #expect(feedState.liveDirectDeviceIDs.isEmpty)
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var value: Bool { lock.withLock { flag } }
    func set() { lock.withLock { flag = true } }
}

private final class LoopbackV3EchoStream: GrafttyKit.TerminalByteStream, @unchecked Sendable {
    let inboundBytes: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation
    init() {
        let (stream, cont) = AsyncStream<Data>.makeStream()
        self.inboundBytes = stream
        self.continuation = cont
    }
    func send(_ bytes: Data) async throws { continuation.yield(bytes) }
    func resize(cols: Int, rows: Int) async {}
    func close() { continuation.finish() }
}
