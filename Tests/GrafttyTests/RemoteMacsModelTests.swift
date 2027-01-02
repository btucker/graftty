import AppKit
import CryptoKit
import Foundation
import os
import GrafttyCommandUI
import GrafttyProtocol
@testable import GrafttyRemoteClient
import Testing

@testable import Graftty
@testable import GrafttyKit

@Suite("RemoteMacsModel")
@MainActor
struct RemoteMacsModelTests {
    @Test("@spec WATCH-3.6: When terminal text is requested through a paired relay, the application shall translate both worktree and pane aliases to the owning host and refuse a pane from another worktree.")
    func terminalTextRelaysOnlyWithinItsWorktree() async throws {
        let remote = try remoteMac()
        let recorder = RemoteMacsModelManagementRecorder(response: .terminalText("$ make\ndone"))
        let (model, _) = try await projectControlModel(remotes: [remote], recorder: recorder)
        defer { model.disconnect(identity: RemoteMacIdentity(remote)) }
        let target = model.relayRouter.registerCreatedWorktree(identity: RemoteMacIdentity(remote), path: "/repo/watch", paneSessionName: "agent")
        let other = model.relayRouter.registerCreatedWorktree(identity: RemoteMacIdentity(remote), path: "/repo/other", paneSessionName: "shell")
        #expect(await model.sendRelayedWorktreeManagement(.terminalText(worktreeID: target.worktreeID, paneID: target.paneID, lines: 200))
            == .terminalText("$ make\ndone"))
        #expect(await model.sendRelayedWorktreeManagement(.terminalText(worktreeID: target.worktreeID, paneID: other.paneID, lines: 200)) == nil)
        #expect(await recorder.requests() == [.terminalText(worktreeID: "/repo/watch", paneID: "agent", lines: 200)])
    }

    @Test("Direct project and row deliveries win over a relay of the same host")
    func downstreamProjectDoesNotOverrideDirectMetadata() async throws {
        let intermediary = try remoteMac()
        let worker = try remoteMac(id: .init(value: "worker"), fingerprintByte: 0x44)
        let (model, registry) = try await projectControlModel(remotes: [intermediary, worker], recorder: .init())
        defer { model.disconnect(identity: RemoteMacIdentity(intermediary)); model.disconnect(identity: RemoteMacIdentity(worker)) }
        func row(_ path: String, depth: Int, label: String) -> WorktreePanes {
            WorktreePanes(path: path, displayName: "feature", repoDisplayName: label, repositoryID: path, displayBranch: "feature", state: .running,
                isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil, layout: nil,
                origin: .init(deviceID: worker.id, deviceLabel: worker.label, relayDepth: depth),
                sidebar: .init(id: "worker:feature", projectID: "worker:project", isPinned: false))
        }
        registry.onPaneSnapshot(RemoteMacIdentity(intermediary), [row("alias", depth: 1, label: "Stale metadata")])
        registry.onPaneSnapshot(RemoteMacIdentity(worker), [row("/repo", depth: 0, label: "Current metadata")])
        let snapshot = await model.sidebarRelaySnapshot(includeRelayed: true)
        #expect(snapshot.projects.count == 1)
        #expect(snapshot.projects.first?.name == "Current metadata")
        #expect(snapshot.projects.first?.owner?.relayDepth == 1)
        #expect(snapshot.worktrees.count == 1)
        #expect(snapshot.worktrees.first?.origin?.relayDepth == 1)
        #expect(model.promotedWorktreesForRelay(includeRelayed: true).count == 1)
    }

    @Test("@spec REMOTE-13.52: When a Mac opens a downstream worktree, the application shall route terminal and management identifiers through the paired intermediary, retain the downstream owner, and keep its aliases out of paired-client snapshots and request handlers.")
    func downstreamWorktreeKeepsOwnerAndIntermediary() async throws {
        let remote = try remoteMac()
        let recorder = RemoteMacsModelManagementRecorder(response: .ok)
        let (model, registry) = try await projectControlModel(remotes: [remote], recorder: recorder)
        let identity = RemoteMacIdentity(remote)
        defer { model.disconnect(identity: identity) }
        let downstream = WorktreeOrigin(deviceID: .init(value: "worker"), deviceLabel: "Worker", relayDepth: 1)
        let row = WorktreePanes(path: "worker-alias", displayName: "feature", repoDisplayName: "Project", repositoryID: "repository-alias", displayBranch: "feature", state: .running,
            isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil,
            layout: .leaf(sessionName: "pane-alias", title: "Worker pane", attentionText: nil, isBusy: false, attentionSource: nil),
            origin: downstream, sidebar: .init(id: "worker:feature", projectID: "worker:project", isPinned: false))
        registry.onPaneSnapshot(identity, [row])
        #expect(model.remoteMac(delivering: row) == remote)
        let local = await model.sidebarRelaySnapshot(includeRelayed: true)
        let promoted = try #require(local.worktrees.first)
        #expect(promoted.origin?.deviceID == downstream.deviceID)
        #expect(promoted.origin?.relayDepth == 2)
        #expect(local.projects.first?.owner?.deviceID == downstream.deviceID)
        #expect(await model.sidebarRelaySnapshot().worktrees.isEmpty)
        #expect(await model.sidebarRelaySnapshot().projects.isEmpty)
        #expect(await model.sendPairedClientWorktreeManagement(.open(worktreeID: promoted.path)) == nil)
        // An outward snapshot must not invalidate the local viewer's aliases.
        #expect(model.relayRouter.resolveWorktree(promoted.path)?.path == row.path)
        let pane = try #require(promoted.layout?.leaves.first?.sessionName)
        #expect(await model.sendRelayedPaneControl(.close(target: pane)) == nil)
        if let project = local.projects.first {
            #expect(await model.sendPairedClientWorktreeManagement(.pullDefaultBranch(repositoryID: project.repositoryID)) == nil)
        }
        #expect(model.relayRouter.resolvePane(pane)?.sessionName == "pane-alias")
        #expect(model.relayRouter.resolvePane(pane)?.identity == identity)
        #expect(await model.sendRelayedWorktreeManagement(.open(worktreeID: promoted.path)) == .ok)
        #expect(await recorder.requests() == [.open(worktreeID: row.path)])
    }

    @Test("@spec REMOTE-13.101: When a Mac relays a worktree's files, it shall omit and refuse to read every file that the owning host addressed to one device to open.", arguments: [true, false])
    func relayHidesFilesAddressedToOneDevice(pairedClient: Bool) async throws {
        let remote = try remoteMac()
        let shared = RemoteOpenOffer(id: UUID(), filename: "shared.txt", byteCount: 1)
        let preview = RemoteOpenOffer(id: UUID(), filename: "preview.md", byteCount: 1, previewKind: "file",
                                      previewOwnerDeviceID: .init(value: "phone"))
        let addressed = RemoteOpenOffer(id: UUID(), filename: "addressed.txt", byteCount: 1,
                                        browserOwnerDeviceID: .init(value: "this-mac"))
        let recorder = RemoteMacsModelManagementRecorder(response: .openResource(.offers([shared, preview, addressed])))
        let (model, registry) = try await projectControlModel(remotes: [remote], recorder: recorder)
        let identity = RemoteMacIdentity(remote)
        defer { model.disconnect(identity: identity) }
        registry.onPaneSnapshot(identity, [WorktreePanes(
            path: "/repo", displayName: "feature", repoDisplayName: "Project", repositoryID: "/repo", displayBranch: "feature",
            state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil, layout: nil
        )])
        let alias = try #require(model.promotedWorktreesForRelay(includeRelayed: !pairedClient).first?.path)
        func send(_ request: RemoteOpenRequest) async -> WorktreeManagementResponse? {
            let request = WorktreeManagementRequest.openResource(worktreeID: alias, request: request)
            return pairedClient ? await model.sendPairedClientWorktreeManagement(request)
                : await model.sendRelayedWorktreeManagement(request)
        }
        guard case .openResource(.offers(let offers)) = await send(.list) else { Issue.record("Expected offers"); return }
        #expect(offers.map(\.id) == (pairedClient ? [shared.id] : [shared.id, preview.id]))
        #expect(await send(.read(id: addressed.id, offset: 0)) == nil)
        #expect(!(await recorder.requests()).contains(.openResource(worktreeID: "/repo", request: .read(id: addressed.id, offset: 0))))
        #expect(await send(.read(id: shared.id, offset: 0)) != nil)
    }

    @Test("Relayed agent creation forwards the provider and operation and returns promoted worktree and pane identities.")
    func relayedAgentLaunchUsesOwningHost() async throws {
        let remote = try remoteMac()
        let recorder = RemoteMacsModelManagementRecorder(response: .created(worktreeID: "/repo", paneID: "new-agent"))
        let (model, _) = try await projectControlModel(remotes: [remote], recorder: recorder)
        defer { model.disconnect(identity: RemoteMacIdentity(remote)) }
        let promoted = model.relayRouter.registerCreatedWorktree(identity: RemoteMacIdentity(remote), path: "/repo", paneSessionName: "existing")
        let id = UUID()

        let response = await model.sendRelayedWorktreeManagement(.addAgent(worktreeID: promoted.worktreeID, provider: "claude", operationID: id))

        #expect(await recorder.requests() == [.addAgent(worktreeID: "/repo", provider: "claude", operationID: id)])
        guard case .created(let path, let pane) = response else { Issue.record("Expected promoted launch response"); return }
        #expect(path == promoted.worktreeID)
        #expect(model.relayRouter.resolvePane(pane)?.sessionName == "new-agent")
        #expect(model.relayRouter.resolvePane(pane)?.identity == RemoteMacIdentity(remote))
    }

    @Test("@spec LAYOUT-2.154: While an editable remote project is connected, the application shall expose Add worktree before repository details are cached, resolve the promoted repository alias to its owning identity, and fetch the captured repository on action or report its error.")
    func remoteProjectAddResolvesColdCacheAndOwner() async throws {
        let remote = try remoteMac()
        let other = try remoteMac(id: .init(value: "other-mac"), fingerprintByte: 0x33)
        let repository = RemoteRepositoryInfo(id: "/repo", displayName: "Repo", origin: nil, defaultBranchStatus: nil, branches: [])
        let recorder = RemoteMacsModelManagementRecorder(response: .repositories([repository]))
        let (model, _) = try await projectControlModel(remotes: [remote, other], recorder: recorder)
        defer { model.disconnect(identity: RemoteMacIdentity(remote)); model.disconnect(identity: RemoteMacIdentity(other)) }
        let raw = SidebarProject(id: "project", repositoryID: repository.id, name: "Repo", supportsWorktreeEditing: true)
        let project = try #require(model.relayRouter.promoteProjects([raw], from: remote).first)
        #expect(project.repositoryID != repository.id)
        #expect(model.repositoriesByRemote.isEmpty)
        #expect(model.editableRepositoryTarget(for: project) == .init(identity: RemoteMacIdentity(remote), repositoryID: repository.id))
        var wrongOwner = project
        wrongOwner.owner = .init(deviceID: other.id, deviceLabel: other.label, relayDepth: 1)
        #expect(model.editableRepositoryTarget(for: wrongOwner) == nil)
        let replacedMac = try remoteMac(id: remote.id, fingerprintByte: 0x44)
        let replacementProject = try #require(model.relayRouter.promoteProjects([raw], from: replacedMac).first)
        #expect(model.editableRepositoryTarget(for: replacementProject) == nil)
        var offline = project; offline.isAvailable = false
        #expect(model.editableRepositoryTarget(for: offline) == nil)
        var readOnly = project; readOnly.supportsWorktreeEditing = nil
        #expect(model.editableRepositoryTarget(for: readOnly) == nil)
        let resolved = try await model.addWorktreeRepository(for: project)
        #expect(RemoteMacIdentity(resolved.0) == RemoteMacIdentity(remote))
        #expect(resolved.1 == repository)
        #expect(await recorder.requests() == [.listRepositories])
        model.disconnect(identity: RemoteMacIdentity(remote))
        #expect(model.editableRepositoryTarget(for: project) == nil)
        await #expect(throws: (any Error).self) { try await model.addWorktreeRepository(for: project) }
    }

    @Test("@spec REMOTE-13.44: When a client sets a rank on a relayed project or pinned worktree, the relaying Mac shall forward the write to the owning host using that host's identifiers.")
    func relayForwardsRankRequestsToOwner() async throws {
        let remote = try remoteMac()
        let recorder = RemoteMacsModelManagementRecorder(response: .ok)
        let (model, _) = try await projectControlModel(remotes: [remote], recorder: recorder)
        let raw = SidebarProject(id: "project", repositoryID: "/repo", name: "Repo", originKey: "k/repo", rank: "b", rankChangedAt: 3)
        let project = try #require(model.relayRouter.promoteProjects([raw], from: remote).first)
        #expect(project.originKey == "k/repo")
        #expect(project.rank == "b")
        #expect(project.rankChangedAt == 3)
        _ = await model.sendRelayedWorktreeManagement(.setProjectRank(repositoryID: project.repositoryID, rank: "c", changedAt: 9))
        let worktree = model.relayRouter.registerCreatedWorktree(identity: RemoteMacIdentity(remote), path: "/repo/w", paneSessionName: "pane")
        _ = await model.sendRelayedWorktreeManagement(.setPinnedRank(repositoryID: project.repositoryID, worktreeID: worktree.worktreeID, rank: "d"))
        _ = await model.sendRelayedWorktreeManagement(.setWorktreePinned(repositoryID: project.repositoryID, worktreeID: worktree.worktreeID, isPinned: true, rank: "e"))
        _ = await model.sendRelayedWorktreeManagement(.setWorktreePinned(repositoryID: project.repositoryID, worktreeID: worktree.worktreeID, isPinned: false, rank: nil))
        _ = await model.sendRelayedWorktreeManagement(.setWorktreeAutoTrack(repositoryID: project.repositoryID, worktreeID: worktree.worktreeID, isEnabled: true))
        #expect(await recorder.requests() == [
            .setProjectRank(repositoryID: "/repo", rank: "c", changedAt: 9),
            .setPinnedRank(repositoryID: "/repo", worktreeID: "/repo/w", rank: "d"),
            .setWorktreePinned(repositoryID: "/repo", worktreeID: "/repo/w", isPinned: true, rank: "e"),
            .setWorktreePinned(repositoryID: "/repo", worktreeID: "/repo/w", isPinned: false, rank: nil),
            .setWorktreeAutoTrack(repositoryID: "/repo", worktreeID: "/repo/w", isEnabled: true),
        ])
    }

    private func wakeRecordingModel(
        gate: AsyncStream<Void>? = nil,
        reconnectSleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) async throws -> (RemoteMacsModel, RemoteMac, RemoteMacsModelWakeRecorder) {
        let store = RemoteMacStore(storeURL: try tempStoreURL())
        let remote = try remoteMac()
        try store.add(remote)
        let recorder = RemoteMacsModelWakeRecorder()
        let registry = RemoteMacConnectionRegistry(wakeAwareFactory: { remoteMac, identity, _, allowsWake in
            recorder.dials.append(allowsWake)
            if let failure = recorder.failures.first {
                recorder.failures.removeFirst()
                throw failure
            }
            if !allowsWake, let gate { for await _ in gate { break } }
            try Task.checkCancellation()
            return RemoteMacConnectionRegistry.Entry(id: UUID(), identity: identity, remoteMac: remoteMac, createdAt: Date(),
                connection: RemoteMacsModelTestConnection(), paneEnvironment: .empty)
        })
        let model = RemoteMacsModel(store: store, connectionRegistry: registry, reconnectSleep: reconnectSleep)
        await model.loadSavedRemotes()
        return (model, remote, recorder)
    }

    @Test("@spec REMOTE-12.23: When the Mac launches, a saved remote host disconnects unexpectedly or a connection attempt fails, the application shall connect to each affected host independently without waking it, doubling the delay from one second up to two minutes until connected, explicitly disconnected, removed or needing pairing.", .timeLimit(.minutes(3)))
    func retriesDroppedHostsIndependently() async throws {
        let store = RemoteMacStore(storeURL: try tempStoreURL())
        let first = try remoteMac()
        let second = try remoteMac(id: .init(value: "runner"), fingerprintByte: 0x44)
        for host in [first, second] { try store.add(host) }
        var dials: [RemoteMacIdentity: Int] = [:]
        let registry = RemoteMacConnectionRegistry(wakeAwareFactory: { remote, identity, replaces, allowsWake in
            #expect(!replaces && !allowsWake)
            dials[identity, default: 0] += 1
            return .init(id: UUID(), identity: identity, remoteMac: remote, createdAt: Date(),
                         connection: RemoteMacsModelTestConnection(), paneEnvironment: .empty)
        })
        let model = RemoteMacsModel(store: store, connectionRegistry: registry, reconnectSleep: { _ in })
        let a = RemoteMacIdentity(first)
        let b = RemoteMacIdentity(second)
        await model.connectSavedHostsAtLaunch()
        try await waitForConnection(model, to: [a, b])
        registry.disconnect(identity: a)
        registry.disconnect(identity: b)
        registry.onConnectionStateChange(a, .closed)
        registry.onConnectionStateChange(b, .failed(reason: "lost network"))
        try await waitForConnection(model, to: [a, b])
        #expect(dials == [a: 2, b: 2])
    }

    @Test("Failed attempts back off to two minutes and recovery resets the next delay", .timeLimit(.minutes(3)))
    func reconnectBackoffAndReset() async throws {
        let store = RemoteMacStore(storeURL: try tempStoreURL())
        let remote = try remoteMac()
        try store.add(remote)
        let identity = RemoteMacIdentity(remote)
        let delays = AsyncStream<Duration>.makeStream()
        let retries = AsyncStream<Void>.makeStream()
        var waits = delays.stream.makeAsyncIterator()
        var failures = 9
        let registry = RemoteMacConnectionRegistry(wakeAwareFactory: { remote, identity, replaces, allowsWake in
            #expect(!replaces && !allowsWake)
            if failures > 0 {
                failures -= 1
                throw URLError(.cannotConnectToHost)
            }
            return .init(id: UUID(), identity: identity, remoteMac: remote, createdAt: Date(),
                         connection: RemoteMacsModelTestConnection(), paneEnvironment: .empty)
        })
        let model = RemoteMacsModel(store: store, connectionRegistry: registry, reconnectSleep: { delay in
            delays.continuation.yield(delay)
            for await _ in retries.stream { break }
        })
        await model.loadSavedRemotes()
        _ = try? await model.connect(to: remote)
        for seconds in [1, 2, 4, 8, 16, 32, 64, 120, 120] {
            try #require(await waits.next() == .seconds(seconds))
            retries.continuation.yield()
        }
        try await waitForConnection(model, to: [identity])
        registry.disconnect(identity: identity)
        registry.onConnectionStateChange(identity, .closed)
        try #require(await waits.next() == .seconds(1))
        model.disconnect(identity: identity)
        #expect(model.connectionState(for: identity) == .offline)
    }

    @Test("Manual connect and explicit disconnect cancel pending retries", .timeLimit(.minutes(3)), arguments: [true, false])
    func cancelsPendingReconnect(manualConnect: Bool) async throws {
        let started = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let cancelled = AsyncStream<Bool>.makeStream()
        let (model, remote, recorder) = try await wakeRecordingModel(reconnectSleep: { _ in
            started.continuation.yield()
            for await _ in release.stream { break }
            cancelled.continuation.yield(Task.isCancelled)
        })
        recorder.failures = [URLError(.cannotConnectToHost)]
        let identity = RemoteMacIdentity(remote)
        _ = try? await model.connect(to: remote)
        var pending = started.stream.makeAsyncIterator()
        try #require(await pending.next() != nil)
        if manualConnect {
            try await model.connectFromUserSelection(to: remote)
        } else {
            model.disconnect(identity: identity)
        }
        release.continuation.finish()
        var result = cancelled.stream.makeAsyncIterator()
        #expect(await result.next() == true)
        #expect(recorder.dials == (manualConnect ? [false, true] : [false]))
        #expect(model.connectionState(for: identity) == (manualConnect ? .connected : .offline))
    }

    private func waitForConnection(_ model: RemoteMacsModel, to hosts: [RemoteMacIdentity]) async throws {
        let changes = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let subscription = model.objectWillChange.sink { changes.continuation.yield() }
        defer { subscription.cancel() }
        var events = changes.stream.makeAsyncIterator()
        while hosts.contains(where: { model.connectionState(for: $0) != .connected }) {
            try #require(await events.next() != nil)
        }
    }

    @Test func launchReconnectDoesNotWake() async throws {
        let (model, remote, recorder) = try await wakeRecordingModel()
        _ = try await model.connect(to: remote)
        #expect(recorder.dials == [false])
    }

    @Test func userSelectionWakes() async throws {
        let (model, remote, recorder) = try await wakeRecordingModel()
        _ = try await model.connectFromUserSelection(to: remote)
        #expect(recorder.dials == [true])
    }

    @Test func interactionWakesWithoutReplacingConnection() async throws {
        let (model, remote, recorder) = try await wakeRecordingModel()
        _ = try await model.connect(to: remote, allowsWake: true)
        #expect(recorder.dials == [true])
    }

    @Test("@spec REMOTE-13.55: When a Mac opens a remote worktree or its viewer terminal on demand, the application shall make a user-selection connection attempt that may wake the saved host.", arguments: [false, true])
    func openingRemoteContentRequestsAnImmediateConnection(viewer: Bool) async throws {
        let (model, remote, recorder) = try await wakeRecordingModel()
        if viewer { try await model.connectViewer(to: remote) }
        else { _ = await model.openWorktree(on: remote, worktreePath: "/repo/worktree") }
        #expect(recorder.dials == [true])
    }

    @Test(.timeLimit(.minutes(3))) func wakeRequestDuringQuietAttemptDialsAgainWithWake() async throws {
        let (gate, open) = AsyncStream<Void>.makeStream()
        let (model, remote, recorder) = try await wakeRecordingModel(gate: gate)
        await model.connectSavedHostsAtLaunch()
        while recorder.dials.isEmpty {
            try Task.checkCancellation()
            await Task.yield()
        }
        #expect(model.connectionState(for: RemoteMacIdentity(remote)).connectionActionTitle == "Connect")
        try await model.connectHost(remote)
        open.finish()
        #expect(recorder.dials == [false, true])
    }

    @Test("@spec REMOTE-2.35: When removing a worktree needs a sleeping host, the application shall wake that host before sending the removal.")
    func removingAWorktreeOnASleepingHostWakesIt() async throws {
        let (model, remote, recorder) = try await wakeRecordingModel()
        _ = await model.deleteWorktree(on: remote, worktreePath: "/repo/w", force: false)
        #expect(recorder.dials == [true])
    }

    @Test func wakeDetailsLearnedFromAConnectionApplyWithoutRelaunch() async throws {
        let store = RemoteMacStore(storeURL: try tempStoreURL())
        let remote = try remoteMac()
        try store.add(remote)
        let pins = OSAllocatedUnfairLock(initialState: Set<RemoteDeviceID>())
        let registry = RemoteMacConnectionRegistry(wakeAwareFactory: { remoteMac, identity, _, _ in
            // The host signs its wake details during the dial, and the pin keeps them.
            pins.withLock { $0 = [remoteMac.id] }
            return RemoteMacConnectionRegistry.Entry(id: UUID(), identity: identity, remoteMac: remoteMac, createdAt: Date(),
                connection: RemoteMacsModelTestConnection(), paneEnvironment: .empty)
        })
        let cache = HostSnapshotCache(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let model = RemoteMacsModel(store: store, connectionRegistry: registry, hostSnapshotCache: cache,
                                    wakeableHostIDs: { pins.withLock { $0 } })
        await model.loadSavedRemotes()
        _ = try await model.connect(to: remote)
        _ = await model.sidebarRelaySnapshot()
        model.disconnect(identity: RemoteMacIdentity(remote))
        #expect(model.sleepingSnapshot().hostIDs == [remote.id])
    }

    private func sleepingModel(wakeAddresses: Bool) async throws -> (RemoteMacsModel, RemoteMac, HostSnapshotCache) {
        let store = RemoteMacStore(storeURL: try tempStoreURL())
        let remote = try remoteMac()
        try store.add(remote)
        let cache = HostSnapshotCache(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let row = WorktreePanes(path: "/repo/w", displayName: "w", repoDisplayName: "Repo", displayBranch: "w", state: .running,
                                isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil, layout: nil)
        try cache.save(hostID: remote.id, projects: [SidebarProject(id: "project", repositoryID: "/repo", name: "Repo")], rows: [row])
        let model = RemoteMacsModel(store: store, connectionRegistry: RemoteMacConnectionRegistry(factory: { _, _ in throw URLError(.cannotConnectToHost) }),
                                    hostSnapshotCache: cache, wakeableHostIDs: { wakeAddresses ? [remote.id] : [] })
        await model.loadSavedRemotes()
        return (model, remote, cache)
    }

    @Test func sleepingRowsKeptOnlyWithWakeAddresses() async throws {
        let (awake, remote, _) = try await sleepingModel(wakeAddresses: true)
        #expect(awake.sleepingSnapshot().rows.map(\.path) == ["/repo/w"])
        #expect(awake.sleepingSnapshot().rows.first?.origin?.deviceID == remote.id)
        #expect(awake.sleepingSnapshot().hostIDs == [remote.id])
        let (plain, _, _) = try await sleepingModel(wakeAddresses: false)
        #expect(plain.sleepingSnapshot().rows.isEmpty)
    }

    @Test func cachedRowsNotRelayed() async throws {
        let (model, _, _) = try await sleepingModel(wakeAddresses: true)
        #expect(!model.sleepingSnapshot().rows.isEmpty)
        #expect(await model.sidebarRelaySnapshot().worktrees.isEmpty)
        #expect(model.promotedWorktreesForRelay().isEmpty)
    }

    @Test func liveRelayPreservesSleepingSnapshotOfDirectlySavedHost() async throws {
        let store = RemoteMacStore(storeURL: try tempStoreURL())
        let worker = try remoteMac(id: RemoteDeviceID(value: "worker-mac"), label: "Worker", fingerprintByte: 1)
        let gateway = try remoteMac(id: RemoteDeviceID(value: "gateway-mac"), label: "Gateway", fingerprintByte: 2)
        try store.add(worker)
        try store.add(gateway)
        let cache = HostSnapshotCache(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let cachedRow = WorktreePanes(path: "/repo/w", displayName: "w", repoDisplayName: "Repo", displayBranch: "w", state: .running,
                                      isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil, layout: nil,
                                      sidebar: .init(id: "worker:w", projectID: "worker:repo"))
        try cache.save(hostID: worker.id, projects: [SidebarProject(id: "worker:repo", repositoryID: "/repo", name: "Repo")], rows: [cachedRow])
        let relayedRow = cachedRow.with(path: "relay-worktree-w",
                                        origin: .init(deviceID: worker.id, deviceLabel: worker.label, relayDepth: 1))
        let paneStore = WorktreePanesStore(driver: RemoteMacsModelTestPanesStateDriver())
        let registry = RemoteMacConnectionRegistry(factory: { remoteMac, identity in
            guard remoteMac.id == gateway.id else { throw URLError(.cannotConnectToHost) }
            return RemoteMacConnectionRegistry.Entry(id: UUID(), identity: identity, remoteMac: remoteMac, createdAt: Date(),
                connection: RemoteMacsModelTestConnection(), paneEnvironment: .init(worktreePanesStore: paneStore, paneControlClient: nil))
        })
        let model = RemoteMacsModel(store: store, connectionRegistry: registry, hostSnapshotCache: cache,
                                    wakeableHostIDs: { [worker.id] })
        await model.loadSavedRemotes()
        #expect(model.sleepingSnapshot().rows.map(\.path) == ["/repo/w"])

        _ = try await model.connect(to: gateway)
        await paneStore.applySnapshot([relayedRow])
        registry.onPaneSnapshot(RemoteMacIdentity(gateway), [relayedRow])
        #expect(model.sleepingSnapshot().rows.map(\.path) == ["/repo/w"])
        #expect(model.sleepingSnapshot().hostIDs.contains(worker.id))
    }

    @Test func wakeReportsFailure() async throws {
        let (model, remote, _) = try await sleepingModel(wakeAddresses: true)
        await #expect(throws: (any Error).self) { try await model.wake(remote) }
    }

    @Test func removingAHostDeletesItsSnapshot() async throws {
        let store = RemoteMacStore(storeURL: try tempStoreURL())
        let remote = try remoteMac()
        try store.add(remote)
        let cache = HostSnapshotCache(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        try cache.save(hostID: remote.id, projects: [], rows: [])
        let model = RemoteMacsModel(store: store, connectionRegistry: RemoteMacConnectionRegistry(factory: { _, _ in throw URLError(.cannotConnectToHost) }),
                                    hostSnapshotCache: cache, wakeableHostIDs: { [remote.id] })
        await model.loadSavedRemotes()
        #expect(model.sleepingSnapshot().hostIDs == [remote.id])
        try store.delete(id: remote.id, fingerprint: remote.fingerprint)
        await model.loadSavedRemotes()
        #expect(cache.load(hostID: remote.id) == nil)
        #expect(model.sleepingSnapshot().hostIDs.isEmpty)
    }

    @Test func addRepositoryReportsHostErrorsAndMissingRepository() async throws {
        let remote = try remoteMac()
        for response in [WorktreeManagementResponse.repositories([]), .error(code: "denied", message: "Details denied", forceAllowed: false, shortStatus: nil)] {
            let recorder = RemoteMacsModelManagementRecorder(response: response)
            let (model, _) = try await projectControlModel(remotes: [remote], recorder: recorder)
            let raw = SidebarProject(id: "project", repositoryID: "/repo", name: "Repo", supportsWorktreeEditing: true)
            let project = try #require(model.relayRouter.promoteProjects([raw], from: remote).first)
            do {
                _ = try await model.addWorktreeRepository(for: project)
                Issue.record("Expected repository lookup error")
            } catch {
                if case .error(_, let message, _, _) = response { #expect(error.localizedDescription == message) }
                else { #expect(error.localizedDescription.contains("repository")) }
            }
            model.disconnect(identity: RemoteMacIdentity(remote))
        }
    }

    @Test func addActionKeepsCapturedRepositoryAcrossProjectChanges() async throws {
        let remote = try remoteMac()
        let repository = RemoteRepositoryInfo(id: "/repo", displayName: "Repo", origin: nil, defaultBranchStatus: nil, branches: [])
        let otherRepository = RemoteRepositoryInfo(id: "/other", displayName: "Other", origin: nil, defaultBranchStatus: nil, branches: [])
        let gate = RemoteMacsModelConnectGate()
        let recorder = RemoteMacsModelManagementRecorder(response: .repositories([repository, otherRepository]), gate: gate)
        let (model, _) = try await projectControlModel(remotes: [remote], recorder: recorder)
        defer { model.disconnect(identity: RemoteMacIdentity(remote)) }
        let raw = SidebarProject(id: "project", repositoryID: repository.id, name: "Repo", supportsWorktreeEditing: true)
        let project = try #require(model.relayRouter.promoteProjects([raw], from: remote).first)
        let action = Task { try await model.addWorktreeRepository(for: project) }
        await gate.waitUntilStarted()
        let other = SidebarProject(id: "other", repositoryID: otherRepository.id, name: "Other", supportsWorktreeEditing: true)
        _ = model.relayRouter.promoteProjects([other], from: remote)
        await gate.release()
        let result = try await action.value
        #expect(result.1.id == repository.id)
        #expect(RemoteMacIdentity(result.0) == RemoteMacIdentity(remote))
    }

    @Test("Dismissing a merged-sidebar row's request retires it under the owning Mac's own worktree path, not this Mac's relay alias.")
    func dismissalOfPromotedRowReachesOwningMac() async throws {
        let remote = try remoteMac()
        let identity = RemoteMacIdentity(remote)
        let recorder = RemoteMacsModelManagementRecorder()
        let (model, registry) = try await projectControlModel(remotes: [remote], recorder: recorder)
        defer { model.disconnect(identity: identity) }
        let stop = SidebarAgentStop(agentName: "Codex", stoppedAt: Date(timeIntervalSinceReferenceDate: 100),
            recap: .init(title: "Deploy", completed: "Built it", next: "Ship", need: "Ship it?"))
        registry.onPaneSnapshot(identity, [
            WorktreePanes(path: "/repo/wt", displayName: "wt", repoDisplayName: "repo", repositoryID: "/repo",
                displayBranch: "wt", state: .running, isMainCheckout: false, prBadge: nil, stats: nil,
                attentionText: nil, layout: nil,
                origin: WorktreeOrigin(deviceID: remote.id, deviceLabel: remote.label, relayDepth: 0),
                sidebar: .init(id: "studio:/repo/wt", projectID: "studio:/repo", unseenAgentStop: stop))
        ])
        // The merged sidebar reads the relay-promoted row's context.
        let promoted = try #require(model.promotedWorktreesForRelay().first)
        #expect(promoted.path != "/repo/wt")
        let item = try #require(SidebarProjection.activity([promoted]).first)
        let request = try #require(SidebarInteractionPolicy.acknowledgement(for: item, supportsExactAcknowledgement: true))

        #expect(try await model.retireRequest(request, on: remote) == .ok)
        // A raw row's ID already names the owning Mac's worktree.
        _ = try await model.retireRequest(.acknowledgeOccurrence(worktreeID: "/repo/wt", paneID: nil, occurrence: stop.occurrence), on: remote)
        #expect(await recorder.requests() == [
            .acknowledgeOccurrence(worktreeID: "/repo/wt", paneID: nil, occurrence: stop.occurrence),
            .acknowledgeOccurrence(worktreeID: "/repo/wt", paneID: nil, occurrence: stop.occurrence),
        ])
    }

    @Test("@spec WEB-12.9: While Macs are connected, the web client's worktrees shall match those the Mac sidebar lists from other Macs, and shall offer Chat for each agent whose Mac this Mac can reach directly.")
    func browserListsOtherMacsWorktrees() async throws {
        let remote = try remoteMac()
        let recorder = RemoteMacsModelManagementRecorder()
        let (model, registry) = try await projectControlModel(remotes: [remote], recorder: recorder)
        let identity = RemoteMacIdentity(remote)
        defer { model.disconnect(identity: identity) }
        let here = RemoteDeviceID(value: "here")
        func row(_ name: String, from device: String, depth: Int, chat: Bool?) -> WorktreePanes {
            var agent = AgentSessionInfo(id: "agent", name: "Builder", provider: "claude", status: "running", sessionName: "pane-\(name)")
            agent.chatAvailable = chat
            return WorktreePanes(path: "/repo/\(name)", displayName: name, repoDisplayName: "repo", repositoryID: "/repo", displayBranch: name,
                state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil,
                layout: .leaf(sessionName: "pane-\(name)", title: "", attentionText: nil, isBusy: false, attentionSource: nil),
                origin: .init(deviceID: .init(value: device), deviceLabel: device, relayDepth: depth),
                sidebar: .init(id: "\(device):\(name)", projectID: "\(device):repo", isPinned: false), agents: [agent])
        }
        registry.onPaneSnapshot(identity, [
            row("direct", from: remote.id.value, depth: 0, chat: true), row("worker", from: "worker", depth: 1, chat: nil),
            row("mine", from: here.value, depth: 1, chat: nil),
        ])
        _ = await model.sidebarRelaySnapshot(includeRelayed: true)
        let browser = BrowserRemoteWorktrees(model: model, localDeviceID: here, cloudInputs: { .init() })

        let rows = browser.rows()
        #expect(rows.map(\.displayName) == ["direct", "worker"])
        #expect(rows.map { $0.agents?.first?.chatAvailable } == [true, nil])
        let direct = try #require(rows.first), pane = try #require(direct.layout?.leaves.first?.sessionName)
        #expect(await browser.webServer.rows() == rows)
        #expect(await browser.webServer.hasTerminal(pane))
        #expect(await !browser.webServer.hasTerminal("pane-direct"))
        #expect(browser.chat(worktreePath: direct.path, agentID: "agent", features: .fullChat) != nil)
        #expect(browser.chat(worktreePath: "/repo/direct", agentID: "agent", features: .fullChat) == nil)
        await #expect(throws: (any Error).self) { _ = try await browser.webServer.openTerminal("relay-pane-gone", nil) }
    }

    @Test("@spec WEB-12.10: When a browser sends a worktree or pane command for a worktree on another Mac, the application shall run it on that Mac, including one reached through a second Mac.")
    func browserCommandsReachTheOwningMac() async throws {
        let panes = RemoteMacsModelPaneControlRecorder(splitCreatedSessionName: "created")
        let client = PaneControlClient(driver: panes)
        try await client.open()
        let management = RemoteMacsModelManagementRecorder()
        let registry = RemoteMacConnectionRegistry { remoteMac, identity in
            .init(id: UUID(), identity: identity, remoteMac: remoteMac, createdAt: Date(),
                  connection: RemoteMacsModelRecordingConnection(managementRecorder: management),
                  paneEnvironment: .init(worktreePanesStore: nil, paneControlClient: client))
        }
        let remote = try remoteMac(), store = RemoteMacStore(storeURL: try tempStoreURL())
        try store.add(remote)
        let model = RemoteMacsModel(store: store, connectionRegistry: registry)
        await model.loadSavedRemotes()
        _ = try await model.connect(to: remote)
        defer { model.disconnect(identity: RemoteMacIdentity(remote)) }
        registry.onPaneSnapshot(RemoteMacIdentity(remote), [WorktreePanes(
            path: "worker-alias", displayName: "feature", repoDisplayName: "repo", repositoryID: "repository-alias", displayBranch: "feature",
            state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil,
            layout: .leaf(sessionName: "pane-alias", title: "", attentionText: nil, isBusy: false, attentionSource: nil),
            origin: .init(deviceID: .init(value: "worker"), deviceLabel: "Worker", relayDepth: 1))])
        let browser = BrowserRemoteWorktrees(model: model, localDeviceID: .init(value: "here"), cloudInputs: { .init() })
        let row = try #require(browser.rows().first), pane = try #require(row.layout?.leaves.first?.sessionName)

        #expect(await browser.manage(.rename(worktreeID: row.path, name: "New")) == .ok)
        #expect(await management.requests() == [.rename(worktreeID: "worker-alias", name: "New")])
        guard case .splitCreated(let created) = await browser.control(.split(target: pane, direction: .down)) else {
            Issue.record("expected a new pane"); return
        }
        #expect(await panes.requests() == [.split(target: "pane-alias", direction: .down)])
        #expect(await browser.webServer.hasTerminal(created))
        // The next snapshot gives the new pane the name the browser already opened.
        registry.onPaneSnapshot(RemoteMacIdentity(remote), [WorktreePanes(
            path: "worker-alias", displayName: "feature", repoDisplayName: "repo", repositoryID: "repository-alias", displayBranch: "feature",
            state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil,
            layout: .leaf(sessionName: "created", title: "", attentionText: nil, isBusy: false, attentionSource: nil),
            origin: .init(deviceID: .init(value: "worker"), deviceLabel: "Worker", relayDepth: 1))])
        #expect(browser.rows().first?.layout?.leaves.first?.sessionName == created)

        // This Mac's own worktrees keep their handlers, and a stale route says why it failed.
        #expect(await browser.manage(.rename(worktreeID: "/repo", name: "New")) == nil)
        #expect(await browser.control(.close(target: "local")) == nil)
        guard case .error(code: "not-found", _, _, _) = await browser.manage(.open(worktreeID: "relay-worktree-gone")) else {
            Issue.record("expected not-found"); return
        }
        #expect(await browser.control(.close(target: "relay-pane-gone")) != nil)
    }

    @Test func connectedParentChecksForDelegatedConversationBackups() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let remote = try remoteMac()
        let recorder = RemoteMacsModelManagementRecorder(response: .projectSetup(.conversations(.delegations([]))))
        let (model, _) = try await projectControlModel(remotes: [remote], recorder: recorder, backup: .init(root: directory))
        defer { model.disconnect(identity: RemoteMacIdentity(remote)) }
        let deadline = ContinuousClock.now + .seconds(5)
        while await recorder.requests().count < 2 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(await recorder.requests().prefix(2) == [.projectSetup(.conversations(.delegations)), .projectSetup(.conversations(.waitForBackup))])
    }

    private func projectControlModel(remotes: [RemoteMac], recorder: RemoteMacsModelManagementRecorder,
                                     backup: DelegatedConversationBackup? = nil) async throws -> (RemoteMacsModel, RemoteMacConnectionRegistry) {
        let store = RemoteMacStore(storeURL: try tempStoreURL())
        for remote in remotes { try store.add(remote) }
        let registry = RemoteMacConnectionRegistry { remoteMac, identity in
            .init(id: UUID(), identity: identity, remoteMac: remoteMac, createdAt: Date(),
                  connection: RemoteMacsModelRecordingConnection(managementRecorder: recorder), paneEnvironment: .empty)
        }
        let model = RemoteMacsModel(store: store, connectionRegistry: registry, conversationBackup: backup)
        await model.loadSavedRemotes()
        for remote in remotes { _ = try await model.connect(to: remote) }
        return (model, registry)
    }

    @Test("@spec REMOTE-6.21: If a connected Mac's worktree feed becomes unhealthy, then the application shall expose that feed failure separately from transport status and exclude its cached rows from live relay snapshots while preserving the connected session.")
    func paneFeedFailureHasSeparateStatusAndNoRelayAuthority() async throws {
        let remote = try remoteMac()
        let identity = RemoteMacIdentity(remote)
        let recorder = RemoteMacsModelManagementRecorder(response: .repositories([]))
        let (model, registry) = try await projectControlModel(remotes: [remote], recorder: recorder)
        defer { model.disconnect(identity: identity) }
        let row = WorktreePanes(path: "/repo/worktree", displayName: "branch", repoDisplayName: "Project", repositoryID: "/repo", displayBranch: "branch", state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil, layout: nil)
        registry.onPaneSnapshot(identity, [row])
        #expect(!(await model.sidebarRelaySnapshot()).worktrees.isEmpty)
        registry.onPaneFeedFailure(identity, "snapshot timed out")
        #expect(model.paneFeedFailure(for: identity) == "snapshot timed out")
        #expect(model.connectionState(for: identity) == .connected)
        #expect(registry.activeConnectionCount == 1)
        #expect(model.worktreePanesByRemote[identity]?.map(\.path) == [row.path])
        let relay = await model.sidebarRelaySnapshot()
        #expect(relay.worktrees.isEmpty)
        #expect(relay.projects.isEmpty)
        #expect(relay.authoritativeOwnerIDs.isEmpty)
        #expect(model.promotedWorktreesForRelay().isEmpty)
        registry.onPaneSnapshot(identity, [row])
        #expect(model.paneFeedFailure(for: identity) == nil)
        #expect(!(await model.sidebarRelaySnapshot()).worktrees.isEmpty)
    }

    @Test func identicalPaneSnapshotDoesNotPublishObjectWillChange() async throws {
        let remote = try remoteMac()
        let identity = RemoteMacIdentity(remote)
        let recorder = RemoteMacsModelManagementRecorder(response: .repositories([]))
        let (model, registry) = try await projectControlModel(remotes: [remote], recorder: recorder)
        defer { model.disconnect(identity: identity) }
        let row = WorktreePanes(
            path: "/repo/worktree", displayName: "branch", repoDisplayName: "Project",
            repositoryID: "/repo", displayBranch: "branch", state: .running,
            isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil, layout: nil
        )
        registry.onPaneSnapshot(identity, [row])
        var notifications = 0
        var paneChanges = 0
        let subscription = model.objectWillChange.sink { notifications += 1 }
        let changeSubscription = model.worktreePanesDidChange.sink { _ in paneChanges += 1 }
        defer {
            subscription.cancel()
            changeSubscription.cancel()
        }

        for _ in 0..<5 {
            registry.onPaneSnapshot(identity, [row])
        }
        #expect(notifications == 0)
        #expect(paneChanges == 0)

        let updated = WorktreePanes(
            path: "/repo/worktree", displayName: "branch", repoDisplayName: "Project",
            repositoryID: "/repo", displayBranch: "branch-2", state: .running,
            isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil, layout: nil
        )
        registry.onPaneSnapshot(identity, [updated])
        #expect(notifications == 1)
        #expect(paneChanges == 1)

        // Recovering a failed pane feed with the same snapshot clears the failure and restores relay authority.
        registry.onPaneFeedFailure(identity, "snapshot timed out")
        #expect((await model.sidebarRelaySnapshot()).worktrees.isEmpty)
        let paneChangesBeforeRecovery = paneChanges
        registry.onPaneSnapshot(identity, [updated])
        #expect(model.paneFeedFailure(for: identity) == nil)
        #expect(!(await model.sidebarRelaySnapshot()).worktrees.isEmpty)
        #expect(paneChanges == paneChangesBeforeRecovery)

        // Disconnecting clears cached rows and emits once; a repeated disconnect emits nothing.
        let paneChangesBeforeDisconnect = paneChanges
        model.disconnect(identity: identity)
        #expect(paneChanges == paneChangesBeforeDisconnect + 1)
        #expect(model.worktreePanesByRemote[identity] == nil)

        let notificationsBeforeRepeatDisconnect = notifications
        model.disconnect(identity: identity)
        #expect(paneChanges == paneChangesBeforeDisconnect + 1)
        #expect(notifications == notificationsBeforeRepeatDisconnect)
    }

    @Test("pane-only recovery restores health and relay authority, and manual disconnect cancels its retries", .timeLimit(.minutes(1)))
    func paneFeedRecoversWithoutRedialAndStopsAfterDisconnect() async throws {
        let remote = try remoteMac()
        let identity = RemoteMacIdentity(remote)
        let row = WorktreePanes(path: "/repo/recovered", displayName: "recovered", repoDisplayName: "Project", repositoryID: "/repo", displayBranch: "branch", state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil, layout: nil)
        let driver = ModelRecoveryPanesDriver(rows: [row])
        let (closed, didClose) = AsyncStream<Void>.makeStream()
        let connection = ModelRecoveryConnection(driver: driver, didClose: { didClose.yield(()) })
        var dials = 0
        let registry = RemoteMacConnectionRegistry { remoteMac, identity in
            dials += 1
            return .init(id: UUID(), identity: identity, remoteMac: remoteMac, createdAt: Date(),
                         connection: connection, paneEnvironment: .empty)
        }
        let saved = RemoteMacStore(storeURL: try tempStoreURL())
        try saved.add(remote)
        let (retry, permitRetry) = AsyncStream<Void>.makeStream()
        let (waiting, didWait) = AsyncStream<Void>.makeStream()
        let model = RemoteMacsModel(store: saved, connectionRegistry: registry, paneFeedRetryDelay: {
            didWait.yield(())
            var iterator = retry.makeAsyncIterator()
            _ = await iterator.next()
            try Task.checkCancellation()
        })
        await model.loadSavedRemotes()
        let original = try await model.connect(to: remote)
        registry.onPaneSnapshot(identity, [row])
        let (updates, didUpdate) = AsyncStream<Void>.makeStream()
        let apply = registry.onPaneSnapshot
        registry.onPaneSnapshot = { identity, rows in apply(identity, rows); didUpdate.yield(()) }
        registry.onPaneFeedFailure(identity, "test failure")
        var wait = waiting.makeAsyncIterator()
        _ = await wait.next()
        #expect(model.paneFeedFailure(for: identity) != nil)
        #expect((await model.sidebarRelaySnapshot()).authoritativeOwnerIDs.isEmpty)
        permitRetry.yield(())
        var updated = updates.makeAsyncIterator()
        _ = await updated.next() // The first recovered frame.
        _ = await updated.next() // The new store is installed in the registry.
        #expect(model.paneFeedFailure(for: identity) == nil)
        #expect(model.connectionState(for: identity) == .connected)
        #expect((await model.sidebarRelaySnapshot()).authoritativeOwnerIDs == [remote.id])
        #expect(try await registry.connect(to: remote).id == original.id)
        #expect(dials == 1)
        #expect(driver.openCount == 1)

        registry.onPaneFeedFailure(identity, "second test failure")
        _ = await wait.next()
        model.disconnect(identity: identity)
        var closedIterator = closed.makeAsyncIterator()
        _ = await closedIterator.next()
        permitRetry.yield(())
        #expect(model.connectionState(for: identity) == .offline)
        #expect(model.paneFeedFailure(for: identity) == nil)
        #expect(registry.activeConnectionCount == 0)
        #expect(driver.openCount == 1)
        #expect(dials == 1)
    }

    @Test("@spec REMOTE-6.24: If a connected host never answers the attempt to reopen its failed worktree feed, then the application shall close that connection and dial the host again. Other feed failures shall keep the connection.", .timeLimit(.minutes(1)), arguments: [true, false])
    func unansweredFeedRecoveryRedialsTheHost(hostIsSilent: Bool) async throws {
        let remote = try remoteMac()
        let identity = RemoteMacIdentity(remote)
        let driver = ModelRecoveryPanesDriver(rows: [])
        driver.failOpens(with: PanesStateChannelClient.ClientError.openFailed(
            hostIsSilent ? SSHChildChannelOpenError.timedOut : PanesStateChannelClient.ClientError.channelClosed))
        let (closed, didClose) = AsyncStream<Void>.makeStream()
        let (dialed, didDial) = AsyncStream<Void>.makeStream()
        let connection = ModelRecoveryConnection(driver: driver, didClose: { didClose.yield(()) })
        var dials = 0
        let registry = RemoteMacConnectionRegistry { remoteMac, identity in
            dials += 1
            didDial.yield(())
            return .init(id: UUID(), identity: identity, remoteMac: remoteMac, createdAt: Date(),
                         connection: connection, paneEnvironment: .empty)
        }
        let saved = RemoteMacStore(storeURL: try tempStoreURL())
        try saved.add(remote)
        let (retry, permitRetry) = AsyncStream<Void>.makeStream()
        let (waiting, didWait) = AsyncStream<Void>.makeStream()
        let model = RemoteMacsModel(store: saved, connectionRegistry: registry, paneFeedRetryDelay: {
            didWait.yield(())
            var iterator = retry.makeAsyncIterator()
            _ = await iterator.next()
            try Task.checkCancellation()
        }, reconnectSleep: { _ in })
        defer { model.disconnect(identity: identity) }
        await model.loadSavedRemotes()
        _ = try await model.connect(to: remote)
        var dialEvents = dialed.makeAsyncIterator()
        _ = await dialEvents.next()

        registry.onPaneFeedFailure(identity, "test failure")
        var waits = waiting.makeAsyncIterator()
        _ = await waits.next()
        permitRetry.yield(())

        if hostIsSilent {
            // A second retry wait means recovery stayed on the dead connection.
            let redialed = await withTaskGroup(of: Bool.self) { group in
                group.addTask { for await _ in dialed { return true }; return false }
                group.addTask { for await _ in waiting { return false }; return false }
                defer { group.cancelAll() }
                return await group.next() ?? false
            }
            #expect(redialed)
            guard redialed else { return }
            var closes = closed.makeAsyncIterator()
            _ = await closes.next()
            #expect(dials == 2)
            #expect(model.paneFeedFailure(for: identity) == nil)
        } else {
            _ = await waits.next()
            #expect(dials == 1)
            #expect(model.connectionState(for: identity) == .connected)
            #expect(model.paneFeedFailure(for: identity) != nil)
        }
    }

    @Test("an unanswered feed renewal closes the connection unless the host answered a newer one", .timeLimit(.minutes(1)), arguments: [true, false])
    func overlappingRenewalsStillCloseASilentConnection(newerIsAnswered: Bool) async throws {
        let remote = try remoteMac()
        let identity = RemoteMacIdentity(remote)
        let driver = ModelRecoveryPanesDriver(rows: [], holdsOpens: true)
        let registry = RemoteMacConnectionRegistry { remoteMac, identity in
            .init(id: UUID(), identity: identity, remoteMac: remoteMac, createdAt: Date(),
                  connection: ModelRecoveryConnection(driver: driver, didClose: {}), paneEnvironment: .empty)
        }
        defer { registry.disconnect(identity: identity) }
        _ = try await registry.connect(to: remote)
        let unanswered = PanesStateChannelClient.ClientError.openFailed(SSHChildChannelOpenError.timedOut)
        var opens = driver.heldOpenStarts.makeAsyncIterator()
        let older = Task { try await registry.renewPaneFeed(identity: identity) }
        _ = await opens.next()
        let newer = Task { try await registry.renewPaneFeed(identity: identity) }
        _ = await opens.next()

        if newerIsAnswered {
            driver.settleHeldOpen(1, error: nil)
            try await newer.value
        }
        driver.settleHeldOpen(0, error: unanswered)
        await #expect(throws: PanesStateChannelClient.ClientError.self) { try await older.value }
        #expect(registry.activeConnectionCount == (newerIsAnswered ? 1 : 0))
        if !newerIsAnswered {
            driver.settleHeldOpen(1, error: unanswered)
            _ = await newer.result
        }
    }

    @Test("@spec REMOTE-14.7: When remote project metadata arrives during refresh, the application shall derive project contents and removal authority from the same per-owner snapshot.")
    func sidebarAuthorityUsesOneSnapshot() async throws {
        let store = RemoteMacStore(storeURL: try tempStoreURL())
        let remote = try remoteMac()
        try store.add(remote)
        let project = SidebarProject(id: "remote-project", repositoryID: "/repo", name: "Project")
        let driver = SidebarSnapshotSequenceDriver(next: .init(projects: [project]))
        let paneStore = WorktreePanesStore(driver: driver)
        let registry = RemoteMacConnectionRegistry { remoteMac, identity in
            .init(id: UUID(), identity: identity, remoteMac: remoteMac, createdAt: Date(),
                  connection: RemoteMacsModelTestConnection(), paneEnvironment: .init(worktreePanesStore: paneStore, paneControlClient: nil))
        }
        let model = RemoteMacsModel(store: store, connectionRegistry: registry)
        await model.loadSavedRemotes()
        _ = try await model.connect(to: remote)
        let first = await model.sidebarRelaySnapshot()
        #expect(first.projects.isEmpty)
        #expect(first.authoritativeOwnerIDs.isEmpty)
        #expect(driver.readCount == 0)
        await paneStore.applySnapshot([])
        let second = await model.sidebarRelaySnapshot()
        #expect(second.projects.isEmpty)
        #expect(second.authoritativeOwnerIDs.isEmpty)
        #expect(driver.readCount == 1)
        let row = WorktreePanes(path: "/repo/worktree", displayName: "branch", repoDisplayName: "Project", repositoryID: "/repo", displayBranch: "branch", state: .closed, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil, layout: nil,
            sidebar: .init(id: "stable-worktree", projectID: project.id))
        await paneStore.applySnapshot([row])
        // The model callback has not published this frame yet. Relayed
        // navigation must still use its metadata and rows together.
        #expect(model.worktreePanesByRemote[RemoteMacIdentity(remote)] == nil)
        let third = await model.sidebarRelaySnapshot()
        #expect(third.projects.map(\.id) == [project.id])
        #expect(third.authoritativeOwnerIDs == [remote.id])
        #expect(third.worktrees.compactMap { $0.sidebar?.id } == ["stable-worktree"])
        #expect(driver.readCount == 2)
        model.disconnect(identity: RemoteMacIdentity(remote))
    }

    @Test("Unavailable downstream project metadata cannot authorize cached project deletion")
    func staleDownstreamProjectHasNoRemovalAuthority() async throws {
        let store = RemoteMacStore(storeURL: try tempStoreURL())
        let remote = try remoteMac()
        try store.add(remote)
        let owner = WorktreeOrigin(deviceID: .init(value: "worker"), deviceLabel: "Worker", relayDepth: 1)
        let project = SidebarProject(id: "worker:project", repositoryID: "worker-alias", name: "Project", owner: owner, isAvailable: false)
        let driver = SidebarSnapshotSequenceDriver(next: .init(projects: [project]))
        let paneStore = WorktreePanesStore(driver: driver)
        let registry = RemoteMacConnectionRegistry { remoteMac, identity in
            .init(id: UUID(), identity: identity, remoteMac: remoteMac, createdAt: Date(),
                  connection: RemoteMacsModelTestConnection(), paneEnvironment: .init(worktreePanesStore: paneStore, paneControlClient: nil))
        }
        let model = RemoteMacsModel(store: store, connectionRegistry: registry)
        await model.loadSavedRemotes()
        _ = try await model.connect(to: remote)
        defer { model.disconnect(identity: RemoteMacIdentity(remote)) }
        await paneStore.applySnapshot([])
        await paneStore.applySnapshot([])
        let snapshot = await model.sidebarRelaySnapshot(includeRelayed: true)
        #expect(snapshot.projects.first?.id == project.id)
        #expect(snapshot.authoritativeOwnerIDs == [remote.id])
    }

    @Test func remoteNotificationResolvesCurrentProjectInitials() async throws {
        let store = RemoteMacStore(storeURL: try tempStoreURL())
        let remote = try remoteMac()
        try store.add(remote)
        let project = SidebarProject(id: "project", repositoryID: "/repo", name: "Project", initials: "NEW")
        let driver = SidebarSnapshotSequenceDriver(next: .init(projects: [project]))
        let paneStore = WorktreePanesStore(driver: driver)
        let registry = RemoteMacConnectionRegistry { remoteMac, identity in
            .init(id: UUID(), identity: identity, remoteMac: remoteMac, createdAt: Date(),
                  connection: RemoteMacsModelTestConnection(), paneEnvironment: .init(worktreePanesStore: paneStore, paneControlClient: nil))
        }
        let model = RemoteMacsModel(store: store, connectionRegistry: registry)
        await model.loadSavedRemotes()
        _ = try await model.connect(to: remote)
        await paneStore.applySnapshot([])
        await paneStore.applySnapshot([])
        let event = RemoteNotificationEvent(id: UUID(), kind: .agentStop,
            origin: .init(deviceID: remote.id, deviceLabel: remote.label, relayDepth: 0),
            originFingerprint: RemoteMacIdentity(remote).fingerprint, worktreeID: "/repo", paneID: nil,
            title: "Review", body: "Done", timestamp: Date(),
            identityProject: SidebarProject(id: "project", repositoryID: "/repo", name: "Project", initials: "OLD"))
        let identity = await model.notificationProjectIdentity(for: event)
        #expect(identity?.0.displayInitials == "NEW")
        #expect(identity?.1 == nil)
        model.disconnect(identity: RemoteMacIdentity(remote))
    }

    @Test("@spec PERF-1.77: When RemoteMacsModel.notificationProjectIdentity resolves a notification whose project icon revision is already cached in ProjectIconCache, the application shall return the cached thumbnail without sending a remote icon RPC.")
    func notificationProjectIdentityReusesCachedRemoteIconWithoutRPC() async throws {
        let store = RemoteMacStore(storeURL: try tempStoreURL())
        let remote = try remoteMac()
        try store.add(remote)

        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try #require(CGContext(
            data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(try #require(CGColor(colorSpace: space, components: [0.2, 0.5, 0.9, 1])))
        ctx.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        let rep = NSBitmapImageRep(cgImage: try #require(ctx.makeImage()))
        let rawPNG = try #require(rep.representation(using: .png, properties: [:]))
        let revision = ProjectIconDiscovery.revision(rawPNG)

        let project = SidebarProject(
            id: "project", repositoryID: "/repo", name: "Project",
            owner: WorktreeOrigin(deviceID: remote.id, deviceLabel: remote.label, relayDepth: 0),
            iconRevision: revision
        )
        let iconCache = ProjectIconCache()
        iconCache.reconcile([project])
        await iconCache.load(for: project) { rawPNG }
        let expectedThumbnail = try #require(iconCache.icon(for: project))

        let recorder = RemoteMacsModelManagementRecorder(response: .icon(rawPNG))
        let driver = SidebarSnapshotSequenceDriver(next: .init(projects: [project]))
        let paneStore = WorktreePanesStore(driver: driver)
        let registry = RemoteMacConnectionRegistry { remoteMac, identity in
            .init(id: UUID(), identity: identity, remoteMac: remoteMac, createdAt: Date(),
                  connection: RemoteMacsModelRecordingConnection(managementRecorder: recorder),
                  paneEnvironment: .init(worktreePanesStore: paneStore, paneControlClient: nil))
        }
        let model = RemoteMacsModel(store: store, connectionRegistry: registry)
        await model.loadSavedRemotes()
        _ = try await model.connect(to: remote)
        await paneStore.applySnapshot([])
        await paneStore.applySnapshot([])

        let event = RemoteNotificationEvent(
            id: UUID(), kind: .agentStop,
            origin: .init(deviceID: remote.id, deviceLabel: remote.label, relayDepth: 0),
            originFingerprint: RemoteMacIdentity(remote).fingerprint,
            worktreeID: "/repo", paneID: nil, title: "Done", body: "Ready", timestamp: Date(),
            identityProject: project
        )
        let resolved = await model.notificationProjectIdentity(for: event, iconCache: iconCache)
        #expect(resolved?.0.id == project.id)
        #expect(resolved?.1 == expectedThumbnail)
        #expect(await recorder.requests().isEmpty)
        model.disconnect(identity: RemoteMacIdentity(remote))
    }

    @Test func legacyHomeNotificationUsesPublishedProjectFallback() async throws {
        let store = RemoteMacStore(storeURL: try tempStoreURL())
        let remote = try remoteMac()
        try store.add(remote)
        let registry = RemoteMacConnectionRegistry { remoteMac, identity in
            .init(id: UUID(), identity: identity, remoteMac: remoteMac, createdAt: Date(),
                  connection: RemoteMacsModelTestConnection(), paneEnvironment: .empty)
        }
        let model = RemoteMacsModel(store: store, connectionRegistry: registry)
        await model.loadSavedRemotes()
        let identity = RemoteMacIdentity(remote)
        var events: [RemoteNotificationEvent] = []
        model.onRemoteNotification = { event, _ in events.append(event) }
        func snapshot(attention: String?) -> [WorktreePanes] {
            [WorktreePanes(path: "/repo", displayName: "root", repoDisplayName: "Repo",
                displayBranch: "release", state: .closed, isMainCheckout: true, prBadge: nil,
                stats: nil, attentionText: attention, attentionSource: .userNotify,
                attentionTimestamp: attention == nil ? nil : Date(timeIntervalSince1970: 100), layout: nil)]
        }
        registry.onPaneSnapshot(identity, snapshot(attention: nil))
        registry.onPaneSnapshot(identity, snapshot(attention: "Review"))
        let event = try #require(events.first)
        let rows = try #require(model.worktreePanesByRemote[identity])
        let publishedProject = try #require(SidebarProjection.projects(rows).first)
        #expect(event.identityProject?.id == publishedProject.id)
        #expect(event.identityProject?.colorIndex == publishedProject.colorIndex)
        #expect(event.identityProject?.displayInitials == publishedProject.displayInitials)
    }

    private func tempStoreURL() throws -> URL {
        let dir = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("remote-macs.json")
    }

    private func fingerprint(_ byte: UInt8) throws -> RemoteIdentityFingerprint {
        try RemoteIdentityFingerprint(rawBytes: Data(repeating: byte, count: 32))
    }

    private func publicKey() throws -> RemoteIdentityPublicKey {
        try RemoteIdentityPublicKey(
            rawRepresentation: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        )
    }

    private func remoteMac(
        id: RemoteDeviceID = RemoteDeviceID(value: "studio-mac"),
        label: String = "Studio Mac",
        fingerprintByte: UInt8 = 0x22,
        baseURL: URL? = URL(string: "http://old.local:9000"),
        addedAt: Date = Date(timeIntervalSince1970: 1_700_000_000)
    ) throws -> RemoteMac {
        RemoteMac(
            id: id,
            label: label,
            fingerprint: try fingerprint(fingerprintByte),
            lastKnownBaseURL: baseURL,
            addedAt: addedAt
        )
    }

    private func makeModel(store: RemoteMacStore) -> RemoteMacsModel {
        RemoteMacsModel(store: store)
    }

    @Test("A host reconnect request waits for channel close and cannot override a manual disconnect",
          arguments: [false, true])
    func hostRequestedReconnect(manualDisconnect: Bool) async throws {
        let url = try tempStoreURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = RemoteMacStore(storeURL: url)
        let remote = try remoteMac()
        try store.add(remote)
        let registry = RemoteMacConnectionRegistry { remoteMac, identity in
            RemoteMacConnectionRegistry.Entry(
                id: UUID(), identity: identity, remoteMac: remoteMac,
                createdAt: Date(), connection: RemoteMacsModelTestConnection(),
                paneEnvironment: .empty
            )
        }
        let model = RemoteMacsModel(store: store, connectionRegistry: registry)
        await model.loadSavedRemotes()
        let original = try await model.connect(to: remote)
        await registry.teamChannelClosed(original)
        #expect(try await model.connect(to: remote).id == original.id)
        let request = try JSONEncoder().encode(RemoteTeamRequest.prepareReconnect)
        let response = await registry.handleTeamRequest(request, for: original)
        #expect(try JSONDecoder().decode(RemoteTeamResponse.self, from: response) == .ok)
        #expect(try await model.connect(to: remote).id == original.id)
        if manualDisconnect { model.disconnect(identity: original.identity) }
        await registry.teamChannelClosed(original)
        if manualDisconnect {
            #expect(model.connectionState(for: original.identity) == .offline)
            #expect(registry.activeConnectionCount == 0)
        } else {
            let replacement = try await model.connect(to: remote)
            #expect(replacement.id != original.id)
            let staleReply = await registry.handleTeamRequest(request, for: original)
            guard case .error = try JSONDecoder().decode(RemoteTeamResponse.self, from: staleReply) else {
                Issue.record("An obsolete channel may not request reconnect"); return
            }
            await registry.teamChannelClosed(original)
            #expect(try await model.connect(to: remote).id == replacement.id)
            model.disconnect(identity: original.identity)
        }
    }

    @Test("An acknowledged host reconnect survives connection reuse and respects a later manual disconnect",
          arguments: [false, true])
    func hostRequestedReconnectDuringConnectionReuse(manualDisconnect: Bool) async throws {
        let url = try tempStoreURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = RemoteMacStore(storeURL: url)
        let remote = try remoteMac()
        try store.add(remote)
        let stateGate = RemoteMacsModelConnectGate()
        let connections = RemoteMacsModelConnectionSequence([
            RemoteMacsModelTestConnection(stateGate: stateGate),
            RemoteMacsModelTestConnection(),
        ])
        let registry = RemoteMacConnectionRegistry { remoteMac, identity in
            RemoteMacConnectionRegistry.Entry(
                id: UUID(), identity: identity, remoteMac: remoteMac,
                createdAt: Date(), connection: connections.next(),
                paneEnvironment: .empty
            )
        }
        let model = RemoteMacsModel(store: store, connectionRegistry: registry)
        await model.loadSavedRemotes()
        let original = try await model.connect(to: remote)
        defer { model.disconnect(identity: original.identity) }
        let request = try JSONEncoder().encode(RemoteTeamRequest.prepareReconnect)
        let response = await registry.handleTeamRequest(request, for: original)
        #expect(try JSONDecoder().decode(RemoteTeamResponse.self, from: response) == .ok)

        let reuse = Task { try await model.connect(to: remote) }
        await stateGate.waitUntilStarted()
        #expect(model.connectionState(for: original.identity) == .connecting)
        #expect(connections.issuedCount == 1)

        // Start close handling on the same actor before unblocking reuse.
        // The close callback runs until it completes or awaits that reuse.
        let closeStarted = AsyncStream<Void>.makeStream()
        let closing = Task { @MainActor in
            closeStarted.continuation.yield(())
            await registry.teamChannelClosed(original)
        }
        var starts = closeStarted.stream.makeAsyncIterator()
        _ = await starts.next()
        closeStarted.continuation.finish()
        if manualDisconnect { model.disconnect(identity: original.identity) }
        await stateGate.release()
        await closing.value

        if manualDisconnect {
            await #expect(throws: CancellationError.self) { try await reuse.value }
            #expect(model.connectionState(for: original.identity) == .offline)
            #expect(registry.activeConnectionCount == 0)
            #expect(connections.issuedCount == 1)
        } else {
            #expect(try await reuse.value.id == original.id)
            let replacement = try await model.connect(to: remote)
            #expect(replacement.id != original.id)
            #expect(connections.issuedCount == 2)
        }
    }

    @Test("CLI reconnect resolves a saved name or ID and shares a pending attempt",
          arguments: ["Studio Mac", "studio-mac"])
    func cliReconnectResolvesSavedMac(target: String) async throws {
        let url = try tempStoreURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let remote = try remoteMac()
        try RemoteMacStore(storeURL: url).add(remote)
        let gate = RemoteMacsModelConnectGate()
        var dialed: [RemoteMac] = []
        let registry = RemoteMacConnectionRegistry { remoteMac, identity in
            dialed.append(remoteMac)
            await gate.wait()
            return RemoteMacConnectionRegistry.Entry(
                id: UUID(), identity: identity, remoteMac: remoteMac,
                createdAt: Date(), connection: RemoteMacsModelTestConnection(),
                paneEnvironment: .empty
            )
        }
        let model = RemoteMacsModel(
            store: RemoteMacStore(storeURL: url), connectionRegistry: registry
        )
        // The reply must arrive while the connection factory is still blocked.
        #expect(await model.reconnectRemoteMac(target: target) == .ok)
        #expect(await model.reconnectRemoteMac(target: target) == .ok)
        await gate.waitUntilStarted()
        #expect(dialed == [remote])
        #expect(model.connectionState(for: RemoteMacIdentity(remote)) == .connecting)
        await gate.release()
        _ = try await model.connect(to: remote)
        #expect(model.connectionState(for: RemoteMacIdentity(remote)) == .connected)
        model.disconnect(identity: RemoteMacIdentity(remote))
    }

    @Test("CLI reconnect rejects unknown and ambiguous targets without dialing")
    func cliReconnectRejectsUnresolvedTargets() async throws {
        let url = try tempStoreURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = RemoteMacStore(storeURL: url)
        try store.add(try remoteMac())
        try store.add(try remoteMac(id: RemoteDeviceID(value: "second-mac")))
        let registry = RemoteMacConnectionRegistry { _, _ in
            Issue.record("Unresolved targets must not dial")
            throw CancellationError()
        }
        let model = RemoteMacsModel(store: store, connectionRegistry: registry)
        #expect(await model.reconnectRemoteMac(target: "unknown") == .error(
            "Unknown Remote Host 'unknown'. Use a saved name or device ID from the Remote Hosts sidebar."
        ))
        guard case .error(let message) = await model.reconnectRemoteMac(target: "Studio Mac") else {
            Issue.record("Expected ambiguous target error")
            return
        }
        #expect(message.contains("Ambiguous"))
        #expect(message.contains("studio-mac"))
        #expect(message.contains("second-mac"))
    }

    @Test("saved remotes load from RemoteMacStore")
    func savedRemotesLoadFromStore() async throws {
        let store = RemoteMacStore(storeURL: try tempStoreURL())
        let remote = try remoteMac()
        try store.add(remote)
        let model = makeModel(store: store)

        await model.loadSavedRemotes()

        #expect(model.savedRemoteMacs == [remote])
        #expect(model.connectionState(for: RemoteMacIdentity(remote)) == .offline)
    }

    @Test("""
    @spec REMOTE-13.24: While GrafttyMobile views a paired host, the \
    application shall show each saved downstream host's connection state and \
    allow an unavailable downstream host to reconnect from the mobile list.
    """)
    func savedRemoteConnectionCanBeListedAndReconnected() async throws {
        let store = RemoteMacStore(storeURL: try tempStoreURL())
        let remote = try remoteMac()
        try store.add(remote)
        let closeGate = RemoteMacsModelConnectGate()
        let connections = RemoteMacsModelConnectionSequence([
            RemoteMacsModelTestConnection(closeGate: closeGate),
            RemoteMacsModelTestConnection(),
        ])
        let registry = RemoteMacConnectionRegistry { remoteMac, identity in
            RemoteMacConnectionRegistry.Entry(
                id: UUID(),
                identity: identity,
                remoteMac: remoteMac,
                createdAt: Date(),
                connection: connections.next(),
                paneEnvironment: .empty
            )
        }
        let model = RemoteMacsModel(
            store: store,
            connectionRegistry: registry
        )

        let offline = await model.remoteMacConnectionSummaries()
        #expect(offline == [
            RemoteMacConnectionSummary(
                deviceID: remote.id,
                fingerprint: remote.fingerprint,
                label: remote.label,
                lastKnownHost: remote.lastKnownBaseURL?.host,
                state: .offline
            ),
        ])

        #expect(await model.reconnectRemoteMac(
            deviceID: remote.id,
            fingerprint: remote.fingerprint
        ) == .ok)
        let firstConnection = try await model.connect(to: remote)
        #expect(await model.remoteMacConnectionSummaries().map(\.state) == [
            .connected,
        ])

        #expect(await model.reconnectRemoteMac(
            deviceID: remote.id,
            fingerprint: remote.fingerprint
        ) == .ok)
        await closeGate.waitUntilStarted()
        #expect(connections.issuedCount == 1)
        await closeGate.release()
        let replacementConnection = try await model.connect(to: remote)
        #expect(replacementConnection.id != firstConnection.id)
        #expect(connections.issuedCount == 2)
    }

    @Test("disconnect during reconnect teardown prevents a replacement dial")
    func disconnectDuringReconnectTeardownPreventsRedial() async throws {
        let store = RemoteMacStore(storeURL: try tempStoreURL())
        let remote = try remoteMac()
        try store.add(remote)
        let closeGate = RemoteMacsModelConnectGate()
        let connections = RemoteMacsModelConnectionSequence([
            RemoteMacsModelTestConnection(closeGate: closeGate),
            RemoteMacsModelTestConnection(),
        ])
        let registry = RemoteMacConnectionRegistry { remoteMac, identity in
            RemoteMacConnectionRegistry.Entry(
                id: UUID(),
                identity: identity,
                remoteMac: remoteMac,
                createdAt: Date(),
                connection: connections.next(),
                paneEnvironment: .empty
            )
        }
        let model = RemoteMacsModel(
            store: store,
            connectionRegistry: registry
        )
        _ = try await model.connect(to: remote)

        #expect(await model.reconnectRemoteMac(
            deviceID: remote.id,
            fingerprint: remote.fingerprint
        ) == .ok)
        await closeGate.waitUntilStarted()
        model.disconnect(identity: RemoteMacIdentity(remote))
        await closeGate.release()
        await Task.yield()

        #expect(connections.issuedCount == 1)
        #expect(model.connectionState(for: RemoteMacIdentity(remote)) == .offline)
    }

    @Test("@spec REMOTE-22.31: When maintenance reconnection is cancelled during teardown, the application shall clear the cancelled connection attempt so a later Connect can recover.")
    func maintenanceReconnectCancellationAllowsRecovery() async throws {
        let store = RemoteMacStore(storeURL: try tempStoreURL())
        let remote = try remoteMac()
        try store.add(remote)
        let closeGate = RemoteMacsModelConnectGate()
        let connections = RemoteMacsModelConnectionSequence([
            RemoteMacsModelTestConnection(closeGate: closeGate),
            RemoteMacsModelTestConnection(),
        ])
        let registry = RemoteMacConnectionRegistry { remoteMac, identity in
            RemoteMacConnectionRegistry.Entry(
                id: UUID(),
                identity: identity,
                remoteMac: remoteMac,
                createdAt: Date(),
                connection: connections.next(),
                paneEnvironment: .empty
            )
        }
        let model = RemoteMacsModel(
            store: store,
            connectionRegistry: registry
        )
        await model.loadSavedRemotes()
        _ = try await model.connect(to: remote)

        let maintenance = Task { try await model.reconnectAfterMaintenance(remote) }
        await closeGate.waitUntilStarted()
        maintenance.cancel()
        await closeGate.release()
        await #expect(throws: CancellationError.self) { try await maintenance.value }

        #expect(connections.issuedCount == 1)
        #expect(model.connectionState(for: RemoteMacIdentity(remote)) != .connecting)
        _ = try await model.connect(to: remote)
        #expect(connections.issuedCount == 2)
    }

    @Test("@spec REMOTE-22.36: When maintenance reconnection is cancelled after dialing begins, the application shall cancel that dial, reject connected publication, and allow a later connection to recover.")
    func maintenanceReconnectCancellationDuringDial() async throws {
        let store = RemoteMacStore(storeURL: try tempStoreURL())
        let remote = try remoteMac()
        try store.add(remote)
        let gate = MaintenanceDialCancellationGate()
        let registry = RemoteMacConnectionRegistry { remoteMac, identity in
            try await gate.waitForReplacementDial()
            return .init(id: UUID(), identity: identity, remoteMac: remoteMac, createdAt: Date(),
                         connection: RemoteMacsModelTestConnection(), paneEnvironment: .empty)
        }
        let model = RemoteMacsModel(store: store, connectionRegistry: registry)
        await model.loadSavedRemotes()
        _ = try await model.connect(to: remote)
        let maintenance = Task { try await model.reconnectAfterMaintenance(remote) }
        await gate.waitUntilStarted()
        let started = ContinuousClock.now
        maintenance.cancel()
        await #expect(throws: CancellationError.self) { try await maintenance.value }
        #expect(started.duration(to: .now) < .seconds(1))
        #expect(await gate.cancelled)
        #expect(registry.activeConnectionCount == 0)
        #expect(model.connectionState(for: RemoteMacIdentity(remote)) != .connected)
        _ = try await model.connect(to: remote)
        #expect(registry.activeConnectionCount == 1)
    }

    @Test("disconnect during cached terminal connection teardown prevents a replacement dial")
    func disconnectDuringTerminalConnectionTeardownPreventsRedial() async throws {
        let url = try tempStoreURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = RemoteMacStore(storeURL: url)
        let remote = try remoteMac()
        try store.add(remote)
        let closeGate = RemoteMacsModelConnectGate()
        let connections = RemoteMacsModelConnectionSequence([
            RemoteMacsModelTestConnection(
                closeGate: closeGate,
                states: RemoteMacsModelConnectionStates([.connected, .closed])
            ),
            RemoteMacsModelTestConnection(),
        ])
        let registry = RemoteMacConnectionRegistry { remoteMac, identity in
            RemoteMacConnectionRegistry.Entry(
                id: UUID(), identity: identity, remoteMac: remoteMac,
                createdAt: Date(), connection: connections.next(),
                paneEnvironment: .empty
            )
        }
        let model = RemoteMacsModel(store: store, connectionRegistry: registry)
        let original = try await model.connect(to: remote)
        defer { model.disconnect(identity: original.identity) }

        let reconnect = Task { try await model.connect(to: remote) }
        await closeGate.waitUntilStarted()
        #expect(registry.activeConnectionCount == 0)
        #expect(connections.issuedCount == 1)
        model.disconnect(identity: original.identity)
        await closeGate.release()

        await #expect(throws: CancellationError.self) { try await reconnect.value }
        #expect(model.connectionState(for: original.identity) == .offline)
        #expect(registry.activeConnectionCount == 0)
        #expect(connections.issuedCount == 1)
    }

    @Test("connection registry reuses one entry per remote identity")
    func registryReusesEntryPerIdentity() async throws {
        let registry = RemoteMacConnectionRegistry(factory: { remoteMac, identity in
            RemoteMacConnectionRegistry.Entry(
                id: UUID(),
                identity: identity,
                remoteMac: remoteMac,
                createdAt: Date(timeIntervalSince1970: 1_700_000_000),
                connection: RemoteMacsModelTestConnection(),
                paneEnvironment: .empty
            )
        })
        let first = try remoteMac(
            id: RemoteDeviceID(value: "same-device"),
            fingerprintByte: 0x11
        )
        let sameIdentity = try remoteMac(
            id: RemoteDeviceID(value: "same-device"),
            label: "Renamed",
            fingerprintByte: 0x11
        )
        let rotatedKey = try remoteMac(
            id: RemoteDeviceID(value: "same-device"),
            fingerprintByte: 0x22
        )

        let firstEntry = try await registry.connect(to: first)
        let reusedEntry = try await registry.connect(to: sameIdentity)
        let secondEntry = try await registry.connect(to: rotatedKey)

        #expect(firstEntry.id == reusedEntry.id)
        #expect(firstEntry.identity == RemoteMacIdentity(first))
        #expect(secondEntry.id != firstEntry.id)
        #expect(secondEntry.identity == RemoteMacIdentity(rotatedKey))
        #expect(registry.activeConnectionCount == 2)
    }

    @Test("""
    @spec REMOTE-12.8: If the user disconnects a Remote Mac while connection \
    setup is suspended, the late setup result shall not overwrite the explicit \
    offline state.
    """)
    func disconnectWinsOverSuspendedConnectResult() async throws {
        let gate = RemoteMacsModelConnectGate()
        let registry = RemoteMacConnectionRegistry(factory: { remoteMac, identity in
            await gate.wait()
            return RemoteMacConnectionRegistry.Entry(
                id: UUID(),
                identity: identity,
                remoteMac: remoteMac,
                createdAt: Date(),
                connection: RemoteMacsModelTestConnection(),
                paneEnvironment: .empty
            )
        })
        let store = RemoteMacStore(storeURL: try tempStoreURL())
        let remote = try remoteMac()
        let identity = RemoteMacIdentity(remote)
        // Only a saved host can be connected.
        try store.add(remote)
        let model = RemoteMacsModel(store: store, connectionRegistry: registry)

        let connect = Task { try await model.connect(to: remote) }
        await gate.waitUntilStarted()
        model.disconnect(identity: identity)
        await gate.release()
        _ = try? await connect.value

        #expect(model.connectionState(for: identity) == .offline)
    }

    @Test("""
    @spec REMOTE-13.12: When several panes in one remote layout request a \
    connection concurrently, they shall share the same connection attempt \
    rather than cancelling earlier pane opens.
    """)
    func concurrentConnectCallersShareOneAttempt() async throws {
        let gate = RemoteMacsModelConnectGate()
        let registry = RemoteMacConnectionRegistry(factory: {
            remoteMac, identity in
            await gate.wait()
            return RemoteMacConnectionRegistry.Entry(
                id: UUID(),
                identity: identity,
                remoteMac: remoteMac,
                createdAt: Date(),
                connection: RemoteMacsModelTestConnection(),
                paneEnvironment: .empty
            )
        })
        let remote = try remoteMac()
        let store = RemoteMacStore(storeURL: try tempStoreURL())
        // Only a saved host can be connected.
        try store.add(remote)
        let model = RemoteMacsModel(
            store: store,
            connectionRegistry: registry
        )

        let first = Task { try await model.connect(to: remote) }
        await gate.waitUntilStarted()
        let second = Task { try await model.connect(to: remote) }
        await gate.release()

        let firstEntry = try await first.value
        let secondEntry = try await second.value
        #expect(firstEntry.id == secondEntry.id)
        #expect(
            model.connectionState(for: RemoteMacIdentity(remote))
                == .connected
        )
    }

    @Test("""
    @spec REMOTE-12.17: When the user selects an offline saved \
    Remote Mac, the application shall request a replacement dial; \
    if a live local connection exists, it shall reuse that connection \
    without starting another transport.
    """)
    func userSelectionCarriesReplacementIntentWithoutChurningALiveEntry() async throws {
        let store = RemoteMacStore(storeURL: try tempStoreURL())
        let remote = try remoteMac()
        try store.add(remote)
        var intents: [Bool] = []
        let registry = RemoteMacConnectionRegistry(
            intentAwareFactory: { remoteMac, identity, replacing in
                intents.append(replacing)
                return RemoteMacConnectionRegistry.Entry(
                    id: UUID(),
                    identity: identity,
                    remoteMac: remoteMac,
                    createdAt: Date(),
                    connection: RemoteMacsModelTestConnection(),
                    paneEnvironment: .empty
                )
            }
        )
        let model = RemoteMacsModel(store: store, connectionRegistry: registry)
        await model.loadSavedRemotes()

        let first = try await model.connectFromUserSelection(to: remote)
        let reused = try await model.connectFromUserSelection(to: remote)

        #expect(intents == [true])
        #expect(reused.id == first.id)
    }

    @Test("""
    @spec REMOTE-12.18: When an explicit reconnect arrives during an ordinary \
    connection attempt, the application shall replace the weaker attempt with \
    one signed replacement attempt and shall deduplicate further reconnects \
    while that replacement attempt remains pending.
    """)
    func explicitReconnectUpgradesAnOrdinaryInflightAttempt() async throws {
        let store = RemoteMacStore(storeURL: try tempStoreURL())
        let remote = try remoteMac()
        try store.add(remote)
        let started = AsyncStream<Void>.makeStream()
        var starts = started.stream.makeAsyncIterator()
        let replacementGate = RemoteMacsModelConnectGate()
        var intents: [Bool] = []
        let registry = RemoteMacConnectionRegistry(
            intentAwareFactory: { remoteMac, identity, replacing in
                intents.append(replacing)
                if intents.count == 1 {
                    started.continuation.yield(())
                    try await Task.sleep(for: .seconds(30))
                } else {
                    await replacementGate.wait()
                }
                return RemoteMacConnectionRegistry.Entry(
                    id: UUID(),
                    identity: identity,
                    remoteMac: remoteMac,
                    createdAt: Date(),
                    connection: RemoteMacsModelTestConnection(),
                    paneEnvironment: .empty
                )
            }
        )
        let model = RemoteMacsModel(store: store, connectionRegistry: registry)
        await model.loadSavedRemotes()

        let ordinary = Task { try await model.connect(to: remote) }
        _ = await starts.next()
        started.continuation.finish()
        #expect(await model.reconnectRemoteMac(
            deviceID: remote.id,
            fingerprint: remote.fingerprint
        ) == .ok)
        // Keep the replacement in flight through the second request's host-pin refresh.
        await replacementGate.waitUntilStarted()
        #expect(await model.reconnectRemoteMac(
            deviceID: remote.id,
            fingerprint: remote.fingerprint
        ) == .ok)
        #expect(intents == [false, true])
        await replacementGate.release()

        await #expect(throws: CancellationError.self) {
            _ = try await ordinary.value
        }
        _ = try await model.connectFromUserSelection(to: remote)
        #expect(intents == [false, true])
    }

    @Test("user selection behind a reuse check does not churn the live connection")
    func userSelectionUpgradePreservesLiveRegistryEntry() async throws {
        let remote = try remoteMac()
        let stateGate = RemoteMacsModelConnectGate()
        let connections = RemoteMacsModelConnectionSequence([
            RemoteMacsModelTestConnection(stateGate: stateGate),
        ])
        let registry = RemoteMacConnectionRegistry { remoteMac, identity in
            RemoteMacConnectionRegistry.Entry(
                id: UUID(),
                identity: identity,
                remoteMac: remoteMac,
                createdAt: Date(),
                connection: connections.next(),
                paneEnvironment: .empty
            )
        }
        let store = RemoteMacStore(storeURL: try tempStoreURL())
        // Only a saved host can be connected.
        try store.add(remote)
        let model = RemoteMacsModel(
            store: store,
            connectionRegistry: registry
        )
        let original = try await model.connect(to: remote)

        let ordinaryReuse = Task { try await model.connect(to: remote) }
        await stateGate.waitUntilStarted()
        let selection = Task {
            try await model.connectFromUserSelection(to: remote)
        }
        await stateGate.release()

        await #expect(throws: CancellationError.self) {
            _ = try await ordinaryReuse.value
        }
        #expect(try await selection.value.id == original.id)
        #expect(connections.issuedCount == 1)
    }

    @Test("forced reconnect upgrades a pending selection recovery")
    func forcedReconnectBehindSelectionStillReplacesTheLiveEntry() async throws {
        let store = RemoteMacStore(storeURL: try tempStoreURL())
        let remote = try remoteMac()
        try store.add(remote)
        let stateGate = RemoteMacsModelConnectGate()
        let connections = RemoteMacsModelConnectionSequence([
            RemoteMacsModelTestConnection(stateGate: stateGate),
            RemoteMacsModelTestConnection(),
        ])
        let registry = RemoteMacConnectionRegistry { remoteMac, identity in
            RemoteMacConnectionRegistry.Entry(
                id: UUID(),
                identity: identity,
                remoteMac: remoteMac,
                createdAt: Date(),
                connection: connections.next(),
                paneEnvironment: .empty
            )
        }
        let model = RemoteMacsModel(store: store, connectionRegistry: registry)
        await model.loadSavedRemotes()
        let original = try await model.connect(to: remote)

        let selection = Task {
            try await model.connectFromUserSelection(to: remote)
        }
        await stateGate.waitUntilStarted()
        #expect(await model.reconnectRemoteMac(
            deviceID: remote.id,
            fingerprint: remote.fingerprint
        ) == .ok)
        for _ in 0..<100 where connections.issuedCount < 2 {
            await Task.yield()
        }
        #expect(connections.issuedCount == 2)
        await stateGate.release()

        await #expect(throws: CancellationError.self) {
            _ = try await selection.value
        }
        let replacement = try await model.connect(to: remote)
        #expect(replacement.id != original.id)
        #expect(connections.issuedCount == 2)
    }

    @Test("""
    @spec REMOTE-13.14: While a Mac displays a remote worktree, pane \
    control requests shall be serialized per owning Mac so repeated split \
    resize and layout commands cannot overlap the single-request channel, \
    and a disconnect shall invalidate every command queued for the old \
    connection.
    """)
    func paneControlRequestsAreSerializedPerRemote() async throws {
        let recorder = RemoteMacsModelPaneControlRecorder(
            suspendFirstRequest: true
        )
        let client = PaneControlClient(driver: recorder)
        try await client.open()
        let registry = RemoteMacConnectionRegistry(factory: {
            remoteMac, identity in
            RemoteMacConnectionRegistry.Entry(
                id: UUID(),
                identity: identity,
                remoteMac: remoteMac,
                createdAt: Date(),
                connection: RemoteMacsModelTestConnection(),
                paneEnvironment: RemoteMacPaneEnvironment(
                    worktreePanesStore: nil,
                    paneControlClient: client
                )
            )
        })
        let remote = try remoteMac()
        let store = RemoteMacStore(storeURL: try tempStoreURL())
        // Only a saved host can be connected.
        try store.add(remote)
        let model = RemoteMacsModel(
            store: store,
            connectionRegistry: registry
        )

        let first = model.queuePaneControl(
            on: remote,
            request: .resize(
                target: "pane-a",
                direction: .right,
                amount: 4,
                viewportExtent: 1440
            )
        )
        await recorder.waitUntilFirstRequestStarted()
        let second = model.queuePaneControl(
            on: remote,
            request: .equalize(target: "pane-a")
        )
        await Task.yield()
        #expect(await recorder.requests().count == 1)

        await recorder.releaseFirstRequest()
        #expect(await first.value == .ok)
        #expect(await second.value == .ok)
        #expect(await recorder.requests() == [
            .resize(
                target: "pane-a",
                direction: .right,
                amount: 4,
                viewportExtent: 1440
            ),
            .equalize(target: "pane-a"),
        ])
    }

    @Test("disconnect invalidates every queued pane command")
    func disconnectInvalidatesQueuedPaneCommands() async throws {
        let recorder = RemoteMacsModelPaneControlRecorder(
            suspendFirstRequest: true
        )
        let client = PaneControlClient(driver: recorder)
        try await client.open()
        let registry = RemoteMacConnectionRegistry(factory: {
            remoteMac, identity in
            RemoteMacConnectionRegistry.Entry(
                id: UUID(),
                identity: identity,
                remoteMac: remoteMac,
                createdAt: Date(),
                connection: RemoteMacsModelTestConnection(),
                paneEnvironment: RemoteMacPaneEnvironment(
                    worktreePanesStore: nil,
                    paneControlClient: client
                )
            )
        })
        let remote = try remoteMac()
        let store = RemoteMacStore(storeURL: try tempStoreURL())
        // Only a saved host can be connected.
        try store.add(remote)
        let model = RemoteMacsModel(
            store: store,
            connectionRegistry: registry
        )

        let first = model.queuePaneControl(
            on: remote,
            request: .equalize(target: "pane-a")
        )
        await recorder.waitUntilFirstRequestStarted()
        let second = model.queuePaneControl(
            on: remote,
            request: .close(target: "pane-a")
        )
        let third = model.queuePaneControl(
            on: remote,
            request: .split(target: "pane-a", direction: .right)
        )

        model.disconnect(identity: RemoteMacIdentity(remote))
        await recorder.releaseFirstRequest()

        let cancelled = PaneControlResponse.error(
            code: "cancelled",
            message: "pane command was cancelled"
        )
        #expect(await first.value == cancelled)
        #expect(await second.value == cancelled)
        #expect(await third.value == cancelled)
        #expect(await recorder.requests() == [
            .equalize(target: "pane-a")
        ])
    }

    @Test("@spec TEAM-15.9: When a relayed terminal requests agent completion, the application shall fetch the terminal-owning host's catalog, preserve its routing addresses, and map the current worktree to the viewer's opaque ID for project priority.")
    func relayedAgentCompletionUsesTerminalOwner() async throws {
        let path = "/repos/app/.worktrees/feature"
        let candidate = AgentCompletionCandidate(address: path + "#codex", projectPath: "/repos/app",
            projectName: "app", worktreePath: path, worktreeName: "feature", hostName: "This Mac", runtime: "codex")
        let recorder = RemoteMacsModelManagementRecorder(response: .agentCompletions([candidate]))
        let registry = RemoteMacConnectionRegistry(factory: { remoteMac, identity in
            RemoteMacConnectionRegistry.Entry(id: UUID(), identity: identity, remoteMac: remoteMac,
                createdAt: Date(), connection: RemoteMacsModelRecordingConnection(managementRecorder: recorder),
                paneEnvironment: RemoteMacPaneEnvironment(worktreePanesStore: nil, paneControlClient: nil))
        })
        let remote = try remoteMac()
        let store = RemoteMacStore(storeURL: try tempStoreURL())
        try store.add(remote)
        let model = RemoteMacsModel(store: store, connectionRegistry: registry)
        await model.loadSavedRemotes()
        _ = try await model.connect(to: remote)
        registry.onPaneSnapshot(RemoteMacIdentity(remote), [
            WorktreePanes(path: path, displayName: "feature", repoDisplayName: "app", repositoryID: "/repos/app",
                displayBranch: "feature", state: .running, isMainCheckout: false, prBadge: nil, stats: nil,
                attentionText: nil, layout: nil,
                origin: WorktreeOrigin(deviceID: remote.id, deviceLabel: remote.label, relayDepth: 0))
        ])
        let promoted = try #require(model.promotedWorktreesForRelay().first)
        let response = await model.sendRelayedWorktreeManagement(.worktreeAgentCompletions(worktreeID: promoted.path))
        guard case .agentCompletions(let candidates) = response else {
            Issue.record("Expected destination catalog")
            return
        }
        #expect(candidates.first?.address == path + "#codex")
        #expect(candidates.first?.projectPath == "/repos/app")
        #expect(candidates.first?.worktreePath == promoted.path)
        #expect(await recorder.requests() == [.worktreeAgentCompletions(worktreeID: path)])
    }

    @Test("direct and relayed layout commands forward opaque targets")
    func directAndRelayedOpenAndLayoutCommandsForwardOpaqueTargets()
        async throws {
        let paneRecorder = RemoteMacsModelPaneControlRecorder(
            splitCreatedSessionName: "created-pane"
        )
        let managementRecorder = RemoteMacsModelManagementRecorder()
        let client = PaneControlClient(driver: paneRecorder)
        try await client.open()
        let registry = RemoteMacConnectionRegistry(factory: {
            remoteMac, identity in
            RemoteMacConnectionRegistry.Entry(
                id: UUID(),
                identity: identity,
                remoteMac: remoteMac,
                createdAt: Date(),
                connection: RemoteMacsModelRecordingConnection(
                    managementRecorder: managementRecorder
                ),
                paneEnvironment: RemoteMacPaneEnvironment(
                    worktreePanesStore: nil,
                    paneControlClient: client
                )
            )
        })
        let remote = try remoteMac()
        let identity = RemoteMacIdentity(remote)
        let store = RemoteMacStore(storeURL: try tempStoreURL())
        try store.add(remote)
        let model = RemoteMacsModel(
            store: store,
            connectionRegistry: registry
        )
        await model.loadSavedRemotes()
        _ = try await model.connect(to: remote)

        #expect(await model.openWorktree(
            on: remote,
            worktreePath: "/repos/app/.worktrees/feature"
        ) == .ok)

        registry.onPaneSnapshot(identity, [
            WorktreePanes(
                path: "/repos/app/.worktrees/feature",
                displayName: "feature",
                repoDisplayName: "app",
                repositoryID: "/repos/app",
                displayBranch: "feature",
                state: .running,
                isMainCheckout: false,
                prBadge: nil,
                stats: nil,
                attentionText: nil,
                layout: .leaf(
                    sessionName: "real-pane",
                    title: "shell",
                    attentionText: nil,
                    isBusy: false,
                    attentionSource: nil
                ),
                origin: WorktreeOrigin(
                    deviceID: remote.id,
                    deviceLabel: remote.label,
                    relayDepth: 0
                )
            )
        ])
        let promoted = try #require(
            model.promotedWorktreesForRelay().first
        )
        let paneAlias = try #require(promoted.layout?.leaves.first?.sessionName)

        #expect(await model.sendRelayedPaneControl(
            .equalize(target: paneAlias)
        ) == .ok)
        let splitResponse = await model.sendRelayedPaneControl(
            .split(target: paneAlias, direction: .right)
        )
        guard case .splitCreated(let createdPaneAlias) = splitResponse else {
            Issue.record("expected an aliased created-pane response")
            return
        }
        #expect(createdPaneAlias.hasPrefix("relay-pane-"))
        #expect(await model.sendRelayedPaneControl(
            .close(target: createdPaneAlias)
        ) == .ok)
        #expect(await model.sendRelayedPaneControl(
            .resize(
                target: paneAlias,
                direction: .down,
                amount: 7,
                viewportExtent: 900
            )
        ) == .ok)
        #expect(await model.sendRelayedWorktreeManagement(
            .open(worktreeID: promoted.path)
        ) == .ok)

        #expect(await paneRecorder.requests() == [
            .equalize(target: "real-pane"),
            .split(target: "real-pane", direction: .right),
            .close(target: "created-pane"),
            .resize(
                target: "real-pane",
                direction: .down,
                amount: 7,
                viewportExtent: 900
            ),
        ])
        #expect(await managementRecorder.requests() == [
            .open(worktreeID: "/repos/app/.worktrees/feature"),
            .open(worktreeID: "/repos/app/.worktrees/feature"),
        ])
    }

    @Test("""
    @spec REMOTE-12.14: If a saved Remote Mac presents a host key that does \
    not match its pinned fingerprint, the application shall fail closed, \
    transition the Mac to needs pairing, and preserve that state through \
    connection failure callbacks rather than treating reachability as \
    renewed trust.
    """)
    func hostKeyMismatchRequiresPairing() async throws {
        let registryReference = RemoteMacsModelRegistryReference()
        let expectedFingerprint = try fingerprint(0x22)
        let offeredFingerprint = try fingerprint(0x33)
        let registry = RemoteMacConnectionRegistry(factory: { _, identity in
            // The live transport publishes `.failed` before its typed SSH
            // mismatch reaches `connect(to:)`; force that ordering here so
            // the generic callback cannot consume the model's attempt token.
            registryReference.registry?.onConnectionStateChange(
                identity,
                .failed(reason: "SSH host key mismatch")
            )
            throw PinnedHostKeyError.hostKeyMismatch(
                expected: expectedFingerprint,
                offered: offeredFingerprint
            )
        })
        registryReference.registry = registry

        let store = RemoteMacStore(storeURL: try tempStoreURL())
        let remote = try remoteMac()
        try store.add(remote)
        let identity = RemoteMacIdentity(remote)
        let model = RemoteMacsModel(store: store, connectionRegistry: registry)
        await model.loadSavedRemotes()

        do {
            _ = try await model.connect(to: remote)
            Issue.record("Expected the mismatched host key to reject the connection")
        } catch let error as PinnedHostKeyError {
            #expect(error == .hostKeyMismatch(
                expected: expectedFingerprint,
                offered: offeredFingerprint
            ))
        }

        #expect(model.connectionState(for: identity) == .needsPairing)

        #expect(await model.reconnectRemoteMac(target: remote.label) == .error(
            "Pair \(remote.label) again on the connected host."
        ))

        registry.onConnectionStateChange(
            identity,
            .failed(reason: "late terminal callback")
        )
        #expect(model.connectionState(for: identity) == .needsPairing)
        _ = await model.remoteMacConnectionSummaries()
        #expect(model.connectionState(for: identity) == .needsPairing)
    }

    @Test("live panes snapshots from registry update sidebar projection")
    func livePaneSnapshotsUpdateSidebarProjection() async throws {
        let store = RemoteMacStore(storeURL: try tempStoreURL())
        let registry = RemoteMacConnectionRegistry(factory: { remoteMac, identity in
            RemoteMacConnectionRegistry.Entry(
                id: UUID(),
                identity: identity,
                remoteMac: remoteMac,
                createdAt: Date(timeIntervalSince1970: 1_700_000_000),
                connection: RemoteMacsModelTestConnection(),
                paneEnvironment: .empty
            )
        })
        let remote = try remoteMac()
        // Only a saved host can be connected.
        try store.add(remote)
        let model = RemoteMacsModel(store: store, connectionRegistry: registry)
        let snapshot = [
            WorktreePanes(
                path: "/Users/me/project",
                displayName: "project",
                repoDisplayName: "project",
                displayBranch: "main",
                state: .running,
                isMainCheckout: true,
                prBadge: nil,
                stats: nil,
                attentionText: nil,
                layout: nil
            )
        ]

        registry.onPaneSnapshot(RemoteMacIdentity(remote), snapshot)

        let rows = try #require(model.worktreePanesByRemote[RemoteMacIdentity(remote)])
        #expect(rows.count == snapshot.count)
        let row = try #require(rows.first)
        #expect(row.path == snapshot[0].path)
        #expect(row.displayBranch == snapshot[0].displayBranch)
        #expect(row.layout == snapshot[0].layout)
        #expect(row.origin?.deviceID == remote.id)
        #expect(row.sidebar?.projectID == "\(remote.id.value):project")
    }

    @Test("""
    @spec REMOTE-13.9: When a Remote Mac connection becomes unavailable, \
    the application shall remove its cached worktree and repository rows so \
    offline remote worktrees are not displayed or relayed.
    """)
    func offlineRemoteRowsAreRemoved() async throws {
        let store = RemoteMacStore(storeURL: try tempStoreURL())
        let registry = RemoteMacConnectionRegistry(factory: {
            remoteMac, identity in
            RemoteMacConnectionRegistry.Entry(
                id: UUID(),
                identity: identity,
                remoteMac: remoteMac,
                createdAt: Date(),
                connection: RemoteMacsModelTestConnection(),
                paneEnvironment: .empty
            )
        })
        let remote = try remoteMac()
        let identity = RemoteMacIdentity(remote)
        // Only a saved host can be connected.
        try store.add(remote)
        let model = RemoteMacsModel(
            store: store,
            connectionRegistry: registry
        )
        let snapshot = [
            WorktreePanes(
                path: "/repos/app",
                displayName: "main",
                repoDisplayName: "app",
                repositoryID: "/repos/app",
                displayBranch: "main",
                state: .running,
                isMainCheckout: true,
                prBadge: nil,
                stats: nil,
                attentionText: nil,
                layout: nil
            )
        ]
        registry.onPaneSnapshot(identity, snapshot)

        registry.onConnectionStateChange(
            identity,
            .closed
        )

        #expect(model.worktreePanesByRemote[identity] == nil)
        #expect(model.repositoriesByRemote[identity] == nil)
        #expect(model.promotedWorktreesForRelay().isEmpty)
    }

    @Test("failed setup removes snapshots received during the connection attempt")
    func failedSetupRemovesEarlySnapshot() async throws {
        struct SetupFailure: Error {}

        let store = RemoteMacStore(storeURL: try tempStoreURL())
        let remote = try remoteMac()
        try store.add(remote)
        let identity = RemoteMacIdentity(remote)
        let registry = RemoteMacConnectionRegistry(factory: { _, _ in
            throw SetupFailure()
        })
        let model = RemoteMacsModel(
            store: store,
            connectionRegistry: registry
        )
        await model.loadSavedRemotes()

        registry.onPaneSnapshot(identity, [
            WorktreePanes(
                path: "/repos/app",
                displayName: "app",
                repoDisplayName: "app",
                repositoryID: "/repos/app",
                displayBranch: "main",
                state: .running,
                isMainCheckout: true,
                prBadge: nil,
                stats: nil,
                attentionText: nil,
                layout: nil
            )
        ])
        #expect(model.worktreePanesByRemote[identity]?.count == 1)

        await #expect(throws: SetupFailure.self) {
            _ = try await model.connect(to: remote)
        }

        #expect(model.connectionState(for: identity) == .failed)
        #expect(model.worktreePanesByRemote[identity] == nil)
        #expect(model.repositoriesByRemote[identity] == nil)
        #expect(model.promotedWorktreesForRelay().isEmpty)
    }

    @Test("""
    @spec REMOTE-13.5: While a Remote Mac is connected, when a remote \
    worktree receives a new user-notify or agent-stop attention transition, \
    the application shall deliver a macOS notification targeting that exact \
    worktree or pane, but shall not replay attention already present in the \
    first snapshot after connection.
    """)
    func remoteAttentionNotifiesOnlyOnLiveTransitions() async throws {
        let store = RemoteMacStore(storeURL: try tempStoreURL())
        let remote = try remoteMac()
        try store.add(remote)
        let registry = RemoteMacConnectionRegistry(factory: {
            remoteMac, identity in
            RemoteMacConnectionRegistry.Entry(
                id: UUID(),
                identity: identity,
                remoteMac: remoteMac,
                createdAt: Date(),
                connection: RemoteMacsModelTestConnection(),
                paneEnvironment: .empty
            )
        })
        let model = RemoteMacsModel(
            store: store,
            connectionRegistry: registry
        )
        await model.loadSavedRemotes()
        let identity = RemoteMacIdentity(remote)
        var events: [RemoteNotificationEvent] = []
        model.onRemoteNotification = { event, _ in events.append(event) }

        func snapshot(
            worktreeAttention: String? = nil,
            worktreeSource: AttentionSource? = nil,
            worktreeAttentionTimestamp: Date? = nil,
            paneAttention: String? = nil,
            source: AttentionSource? = nil,
            paneAttentionTimestamp: Date? = nil
        ) -> [WorktreePanes] {
            [
                WorktreePanes(
                    path: "/repos/app/.worktrees/feature",
                    displayName: "feature",
                    repoDisplayName: "app",
                    repositoryID: "/repos/app",
                    displayBranch: "feature",
                    state: .running,
                    isMainCheckout: false,
                    prBadge: nil,
                    stats: nil,
                    attentionText: worktreeAttention,
                    attentionSource: worktreeSource,
                    attentionTimestamp: worktreeAttentionTimestamp,
                    layout: .leaf(
                        sessionName: "agent-pane",
                        title: "agent",
                        attentionText: paneAttention,
                        isBusy: false,
                        attentionSource: source,
                        attentionTimestamp: paneAttentionTimestamp
                    ),
                    origin: WorktreeOrigin(
                        deviceID: remote.id,
                        deviceLabel: remote.label,
                        relayDepth: 0
                    )
                )
            ]
        }

        // First snapshot is durable state restoration, not a new event.
        registry.onPaneSnapshot(
            identity,
            snapshot(worktreeAttention: "old notification")
        )
        #expect(events.isEmpty)

        registry.onPaneSnapshot(identity, snapshot())
        let firstOccurrence = Date(timeIntervalSince1970: 1_700_000_100)
        registry.onPaneSnapshot(
            identity,
            snapshot(
                worktreeAttention: "deploy finished",
                worktreeAttentionTimestamp: firstOccurrence
            )
        )
        #expect(events.count == 1)
        #expect(events[0].kind == .userNotify)
        #expect(events[0].worktreeID == "/repos/app/.worktrees/feature")
        #expect(events[0].paneID == nil)
        #expect(events[0].timestamp == firstOccurrence)

        // A repeated notification is a new occurrence even when its visible
        // text/source are unchanged and the original badge is still active.
        let repeatedOccurrence = firstOccurrence.addingTimeInterval(1)
        registry.onPaneSnapshot(
            identity,
            snapshot(
                worktreeAttention: "deploy finished",
                worktreeAttentionTimestamp: repeatedOccurrence
            )
        )
        #expect(events.count == 2)
        #expect(events[1].timestamp == repeatedOccurrence)

        registry.onPaneSnapshot(identity, snapshot())
        registry.onPaneSnapshot(
            identity,
            snapshot(
                paneAttention: "Claude needs input",
                source: .agentStop
            )
        )
        #expect(events.count == 3)
        #expect(events[2].kind == .agentStop)
        #expect(events[2].paneID == "agent-pane")

        registry.onPaneSnapshot(identity, snapshot())
        registry.onPaneSnapshot(
            identity,
            snapshot(
                worktreeAttention: "Claude needs input",
                worktreeSource: .agentStop
            )
        )
        #expect(events.count == 4)
        #expect(events[3].kind == .agentStop)
        #expect(events[3].paneID == nil)

        // Reconnect restoration remains silent even if the badge persists.
        model.disconnect(identity: identity)
        registry.onPaneSnapshot(
            identity,
            snapshot(
                worktreeAttention: "Claude needs input",
                worktreeSource: .agentStop
            )
        )
        #expect(events.count == 4)

        // Command-finished attention is a visual status marker, not a system
        // notification.
        registry.onPaneSnapshot(identity, snapshot())
        registry.onPaneSnapshot(
            identity,
            snapshot(paneAttention: "✓", source: .commandFinished)
        )
        #expect(events.count == 4)

        // The host names a session's newest request in place and keeps its time (AGENT-3.7).
        registry.onPaneSnapshot(identity, snapshot())
        for text in ["Claude wants to run git status", "Claude wants to edit App.swift"] {
            registry.onPaneSnapshot(identity, snapshot(
                paneAttention: text, source: .agentStop, paneAttentionTimestamp: repeatedOccurrence))
        }
        #expect(events.count == 5)
        // A lock screen can show the notification, and a command can hold a secret (NOTIF-1.38).
        #expect(events.last?.title == "Claude needs permission")
        #expect(events.last?.body.hasSuffix("Claude needs permission") == true)
        #expect(events.last?.body.contains("git status") == false)
    }

    @Test("""
    @spec NOTIF-1.8: When a connected Remote Mac records a stopped turn that requests input, the application shall send one macOS notification with its stable purpose title and worktree identity. The application shall keep routine completions, repeated snapshots, initial snapshots, and superseded prompts at the same target silent.
    """)
    func remoteRecapsUseTaskContent() async throws {
        let store = RemoteMacStore(storeURL: try tempStoreURL())
        let remote = try remoteMac()
        try store.add(remote)
        let registry = RemoteMacConnectionRegistry { remoteMac, identity in
            .init(id: UUID(), identity: identity, remoteMac: remoteMac, createdAt: Date(),
                  connection: RemoteMacsModelTestConnection(), paneEnvironment: .empty)
        }
        let model = RemoteMacsModel(store: store, connectionRegistry: registry)
        await model.loadSavedRemotes()
        let identity = RemoteMacIdentity(remote)
        var events: [RemoteNotificationEvent] = []
        var eligibility: [() -> Bool] = []
        model.onRemoteNotification = { event, isCurrent in
            events.append(event)
            eligibility.append(isCurrent)
        }
        let recap = AttentionRecap(title: "Attention queue", completed: "Tests passed.", next: "Review.",
                                   need: "Does this look right?")
        func snapshot(time: Double?, userNotification: Bool = false,
                      promptTime: Double? = nil, separatePane: Bool = false, worktreePrompt: Bool = false, home: Bool = false, bare: Bool = false, routine: Bool = false) -> [WorktreePanes] {
            var report = recap
            if routine { report.need = nil }
            let stop = time.map { SidebarAgentStop(agentName: "Codex", stoppedAt: Date(timeIntervalSince1970: $0),
                                                  recap: bare ? nil : report, paneSlotID: "slot") }
            let prompt = PaneLayoutNode.leaf(sessionName: separatePane ? "other-pane" : "agent-pane", title: "Agent",
                attentionText: userNotification ? "Check the preview" : time == nil ? nil : "Codex has a question", isBusy: false,
                attentionSource: userNotification ? .userNotify : .agentStop,
                attentionTimestamp: promptTime.map(Date.init(timeIntervalSince1970:)))
            let layout = separatePane ? PaneLayoutNode.split(direction: .horizontal, ratio: 0.5,
                left: .leaf(sessionName: "agent-pane", title: "Agent", attentionText: nil, isBusy: false, attentionSource: nil),
                right: prompt) : prompt
            return [WorktreePanes(path: "/repo/sidebar", displayName: "sidebar", repoDisplayName: "Repo",
                displayBranch: "sidebar", state: .running, isMainCheckout: home, prBadge: nil,
                stats: nil, attentionText: worktreePrompt ? "Worktree requires permission" : nil,
                attentionSource: .agentStop, attentionTimestamp: worktreePrompt ? promptTime.map(Date.init(timeIntervalSince1970:)) : nil,
                layout: layout,
                sidebar: .init(id: "stable", projectID: "project", paneIDs: ["agent-pane": "slot", "other-pane": "other-slot"], unseenAgentStop: stop, emoji: "📥"))]
        }
        registry.onPaneSnapshot(identity, snapshot(time: 10))
        #expect(events.isEmpty)
        registry.onPaneSnapshot(identity, snapshot(time: nil))
        registry.onPaneSnapshot(identity, snapshot(time: 100))
        #expect(events.count == 1)
        #expect(eligibility.last?() == true)
        let event = try #require(events.first)
        #expect(event.title == recap.title)
        #expect(event.body.contains("📥 sidebar"))
        #expect(event.body.contains(recap.need!))
        #expect(event.paneID == "agent-pane")
        registry.onPaneSnapshot(identity, snapshot(time: 100))
        #expect(events.count == 1)
        registry.onPaneSnapshot(identity, snapshot(time: 200))
        #expect(events.count == 2)
        registry.onPaneSnapshot(identity, snapshot(time: 300, userNotification: true))
        #expect(events.count == 4)
        #expect(events.last?.kind == .userNotify)
        registry.onPaneSnapshot(identity, snapshot(time: 300, promptTime: 400))
        #expect(events.count == 5)
        #expect(events.last?.paneID == "agent-pane")
        registry.onPaneSnapshot(identity, snapshot(time: 300, promptTime: 200, separatePane: true))
        #expect(events.count == 6)
        #expect(events.last?.paneID == "other-pane")
        registry.onPaneSnapshot(identity, snapshot(time: 300, promptTime: 200, worktreePrompt: true))
        #expect(events.count == 7)
        #expect(events.last?.title == "Worktree requires permission")
        #expect(events.last?.paneID == nil)
        registry.onPaneSnapshot(identity, snapshot(time: 500, home: true))
        let homeEvent = try #require(events.last)
        #expect(homeEvent.body.contains("📥") == false)
        #expect(homeEvent.identityProject?.id == "project")
        #expect(event.identityProject == nil)
        let decoded = try JSONDecoder().decode(RemoteNotificationEvent.self, from: JSONEncoder().encode(homeEvent))
        #expect(decoded.identityProject?.name == "Repo")
        let fallback = await model.notificationProjectIdentity(for: decoded)
        #expect(fallback?.0.id == "project")
        let count = events.count
        registry.onPaneSnapshot(identity, snapshot(time: 600, bare: true))
        registry.onPaneSnapshot(identity, snapshot(time: 700, routine: true))
        #expect(events.count == count)
        #expect(eligibility.last?() == false)
        model.disconnect(identity: identity)
        registry.onPaneSnapshot(identity, snapshot(time: 800, routine: true))
        #expect(events.count == count)
        registry.onPaneSnapshot(identity, snapshot(time: 900))
        #expect(events.count == count + 1)
        #expect(events.last?.body.contains(recap.need!) == true)
        #expect(eligibility.last?() == true)
        registry.onPaneSnapshot(identity, snapshot(time: nil))
        #expect(eligibility.last?() == false)
    }

    @Test("""
    @spec REMOTE-13.11: When a Remote Mac reconnects with user-notify or \
    agent-stop attention that was not present in its final connected snapshot, \
    the application shall deliver one summary notification for all newly \
    observed items, keep unchanged attention silent, and target the first \
    affected worktree or pane when the summary is activated.
    """)
    func reconnectCollapsesNewAttentionIntoOneSummary() async throws {
        let store = RemoteMacStore(storeURL: try tempStoreURL())
        let remote = try remoteMac()
        try store.add(remote)
        let registry = RemoteMacConnectionRegistry(factory: {
            remoteMac, identity in
            RemoteMacConnectionRegistry.Entry(
                id: UUID(),
                identity: identity,
                remoteMac: remoteMac,
                createdAt: Date(),
                connection: RemoteMacsModelTestConnection(),
                paneEnvironment: .empty
            )
        })
        let model = RemoteMacsModel(
            store: store,
            connectionRegistry: registry
        )
        await model.loadSavedRemotes()
        let identity = RemoteMacIdentity(remote)
        var events: [RemoteNotificationEvent] = []
        model.onRemoteNotification = { event, _ in events.append(event) }

        func snapshot(
            worktreeAttention: String? = nil,
            paneAttention: String? = nil
        ) -> [WorktreePanes] {
            [
                WorktreePanes(
                    path: "/repos/app/.worktrees/feature",
                    displayName: "feature",
                    repoDisplayName: "app",
                    repositoryID: "/repos/app",
                    displayBranch: "feature",
                    state: .running,
                    isMainCheckout: false,
                    prBadge: nil,
                    stats: nil,
                    attentionText: worktreeAttention,
                    layout: .leaf(
                        sessionName: "agent-pane",
                        title: "agent",
                        attentionText: paneAttention,
                        isBusy: false,
                        attentionSource: paneAttention == nil
                            ? nil
                            : .agentStop
                    ),
                    origin: WorktreeOrigin(
                        deviceID: remote.id,
                        deviceLabel: remote.label,
                        relayDepth: 0
                    )
                )
            ]
        }

        // Establish an empty connected baseline, then observe two new items in
        // the first snapshot after reconnect.
        registry.onPaneSnapshot(identity, snapshot())
        model.disconnect(identity: identity)
        registry.onPaneSnapshot(
            identity,
            snapshot(
                worktreeAttention: "deploy finished",
                paneAttention: "Claude needs input"
            )
        )

        #expect(events.count == 1)
        let summary = try #require(events.first)
        #expect(summary.kind == .reconnectSummary)
        #expect(summary.title == "Studio Mac needs attention")
        #expect(summary.body == "2 items across 1 remote worktree need attention.")
        #expect(summary.worktreeID == "/repos/app/.worktrees/feature")
        #expect(summary.paneID == nil)

        // Repeated durable state and another reconnect with the same badges do
        // not replay the summary.
        registry.onPaneSnapshot(
            identity,
            snapshot(
                worktreeAttention: "deploy finished",
                paneAttention: "Claude needs input"
            )
        )
        model.disconnect(identity: identity)
        registry.onPaneSnapshot(
            identity,
            snapshot(
                worktreeAttention: "deploy finished",
                paneAttention: "Claude needs input"
            )
        )
        #expect(events.count == 1)
    }

    @Test("""
    @spec REMOTE-12.4: When Mac-to-Mac pairing succeeds, the application \
    shall persist a saved Remote Mac using the pinned host identity, \
    fingerprint, display name, protocol version, and advertised LAN/Tailscale \
    routes.
    """)
    func pairingSuccessSavesPinnedHost() async throws {
        let store = RemoteMacStore(storeURL: try tempStoreURL())
        let model = makeModel(store: store)
        await model.loadSavedRemotes()
        let key = try publicKey()
        let routes = [
            RemoteConnectionRoute(
                kind: .lan,
                baseURL: URL(string: "http://paired.local:8800")!
            ),
            RemoteConnectionRoute(
                kind: .tailscaleDNS,
                baseURL: URL(string: "http://paired.tailnet.ts.net:8800")!
            ),
        ]
        let pinned = PinnedHost(
            id: RemoteDeviceID(value: "paired-host"),
            kind: .mac,
            publicKey: key,
            displayName: "Paired Studio",
            pinnedAt: Date(timeIntervalSince1970: 1_710_000_000),
            lastConnectedAt: nil,
            pairingURL: URL(string: "http://paired.local:8800/v2/pairing")!,
            routes: routes
        )

        try model.recordPairingResult(.paired(pinned))

        let identity = RemoteMacIdentity(
            id: pinned.id,
            fingerprint: RemoteIdentityFingerprint(of: key)
        )
        let saved = try #require(model.savedRemoteMacs.first)
        #expect(saved.id == pinned.id)
        #expect(saved.label == "Paired Studio")
        #expect(saved.fingerprint == identity.fingerprint)
        #expect(saved.lastKnownBaseURL == routes[0].baseURL)
        #expect(saved.routes == routes)
        #expect(saved.pairingProtocolVersion == RemoteAccessProtocol.version)
        #expect(try store.get(id: pinned.id, fingerprint: identity.fingerprint) != nil)
    }

    @Test("pairing denial or failure does not save")
    func pairingDenialOrFailureDoesNotSave() async throws {
        let store = RemoteMacStore(storeURL: try tempStoreURL())
        let model = makeModel(store: store)
        await model.loadSavedRemotes()

        try model.recordPairingResult(.denied)
        try model.recordPairingResult(.failed("host rejected pairing"))

        #expect(model.savedRemoteMacs.isEmpty)
        #expect(store.remoteMacs.isEmpty)
    }
}

@MainActor
private final class RemoteMacsModelRegistryReference {
    var registry: RemoteMacConnectionRegistry?
}

private actor MaintenanceDialCancellationGate {
    private var calls = 0
    private var started = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private(set) var cancelled = false
    func waitForReplacementDial() async throws {
        calls += 1
        guard calls == 2 else { return }
        started = true
        waiters.forEach { $0.resume() }; waiters.removeAll()
        do { try await Task.sleep(for: .seconds(2)) }
        catch { cancelled = true; throw error }
    }
    func waitUntilStarted() async {
        guard !started else { return }
        await withCheckedContinuation { waiters.append($0) }
    }
}

private actor RemoteMacsModelConnectGate {
    private var started = false
    private var released = false
    private var skippedFirstCall = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func waitAfterFirstCall() async {
        guard skippedFirstCall else {
            skippedFirstCall = true
            return
        }
        await wait()
    }

    func wait() async {
        started = true
        startWaiters.forEach { $0.resume() }
        startWaiters.removeAll()
        guard !released else { return }
        await withCheckedContinuation { releaseWaiters.append($0) }
    }

    func waitUntilStarted() async {
        guard !started else { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    func release() {
        released = true
        releaseWaiters.forEach { $0.resume() }
        releaseWaiters.removeAll()
    }
}

@MainActor
private final class RemoteMacsModelConnectionSequence {
    private var connections: [any DirectHostLink]
    private(set) var issuedCount = 0

    init(_ connections: [any DirectHostLink]) {
        self.connections = connections
    }

    func next() -> any DirectHostLink {
        issuedCount += 1
        return connections.removeFirst()
    }
}

private actor RemoteMacsModelConnectionStates {
    private var states: [RemoteHostConnectionState]

    init(_ states: [RemoteHostConnectionState]) {
        self.states = states
    }

    func next() -> RemoteHostConnectionState {
        states.removeFirst()
    }
}

private struct RemoteMacsModelTestConnection: RemoteHostLinkFake {
    let closeGate: RemoteMacsModelConnectGate?
    let stateGate: RemoteMacsModelConnectGate?
    let states: RemoteMacsModelConnectionStates?

    init(
        closeGate: RemoteMacsModelConnectGate? = nil,
        stateGate: RemoteMacsModelConnectGate? = nil,
        states: RemoteMacsModelConnectionStates? = nil
    ) {
        self.closeGate = closeGate
        self.stateGate = stateGate
        self.states = states
    }

    func setOnStateChange(_ handler: (@Sendable (RemoteHostConnectionState) -> Void)?) {}

    var state: RemoteHostConnectionState {
        get async {
            await stateGate?.waitAfterFirstCall()
            return await states?.next() ?? .connected
        }
    }

    func makePanesStateDriver(originAware _: Bool) -> any PanesStateSubscriptionDriver {
        RemoteMacsModelTestPanesStateDriver()
    }

    func makePaneControlDriver() async throws -> any PaneControlChannelDriver {
        RemoteMacsModelTestPaneControlDriver()
    }

    func openTerminalClient(sessionName: String, preferPaged: Bool) -> any WebSocketClient & Sendable {
        RemoteMacsModelTestWebSocketClient()
    }

    func close() async {
        await closeGate?.wait()
    }
}

private struct RemoteMacsModelRecordingConnection: RemoteHostLinkFake {
    let managementRecorder: RemoteMacsModelManagementRecorder

    var state: RemoteHostConnectionState { .connected }
    func setOnStateChange(_ handler: (@Sendable (RemoteHostConnectionState) -> Void)?) {}

    func makePanesStateDriver(originAware _: Bool) -> any PanesStateSubscriptionDriver {
        RemoteMacsModelTestPanesStateDriver()
    }

    func makePaneControlDriver() async throws
        -> any PaneControlChannelDriver {
        RemoteMacsModelTestPaneControlDriver()
    }

    func makeWorktreeManagementDriver() async throws
        -> any WorktreeManagementChannelDriver {
        managementRecorder
    }

    func openTerminalClient(sessionName: String, preferPaged: Bool) -> any WebSocketClient & Sendable {
        RemoteMacsModelTestWebSocketClient()
    }

    func close() async {}
}

private actor RemoteMacsModelPaneControlRecorder:
    PaneControlChannelDriver {
    private var recordedRequests: [PaneControlRequest] = []
    private let suspendFirstRequest: Bool
    private let splitCreatedSessionName: String?
    private var firstRequestStarted = false
    private var firstRequestStartWaiters:
        [CheckedContinuation<Void, Never>] = []
    private var firstRequestReleaseWaiters:
        [CheckedContinuation<Void, Never>] = []
    private var firstRequestReleased = false

    init(
        suspendFirstRequest: Bool = false,
        splitCreatedSessionName: String? = nil
    ) {
        self.suspendFirstRequest = suspendFirstRequest
        self.splitCreatedSessionName = splitCreatedSessionName
    }

    func open() async throws {}
    nonisolated func close() {}

    func send(
        _ request: PaneControlRequest
    ) async throws -> PaneControlResponse {
        recordedRequests.append(request)
        if recordedRequests.count == 1, suspendFirstRequest {
            firstRequestStarted = true
            firstRequestStartWaiters.forEach { $0.resume() }
            firstRequestStartWaiters.removeAll()
            if !firstRequestReleased {
                await withCheckedContinuation {
                    firstRequestReleaseWaiters.append($0)
                }
            }
        }
        if case .split = request, let splitCreatedSessionName {
            return .splitCreated(sessionName: splitCreatedSessionName)
        }
        return .ok
    }

    func waitUntilFirstRequestStarted() async {
        guard !firstRequestStarted else { return }
        await withCheckedContinuation {
            firstRequestStartWaiters.append($0)
        }
    }

    func releaseFirstRequest() {
        firstRequestReleased = true
        firstRequestReleaseWaiters.forEach { $0.resume() }
        firstRequestReleaseWaiters.removeAll()
    }

    func requests() -> [PaneControlRequest] {
        recordedRequests
    }
}

private actor RemoteMacsModelManagementRecorder:
    WorktreeManagementChannelDriver {
    private var recordedRequests: [WorktreeManagementRequest] = []
    private let response: WorktreeManagementResponse
    private let gate: RemoteMacsModelConnectGate?

    init(response: WorktreeManagementResponse = .ok, gate: RemoteMacsModelConnectGate? = nil) {
        self.response = response; self.gate = gate
    }

    func open() async throws {}
    nonisolated func close() {}

    func send(
        _ request: WorktreeManagementRequest
    ) async throws -> WorktreeManagementResponse {
        recordedRequests.append(request)
        await gate?.wait()
        return response
    }

    func requests() -> [WorktreeManagementRequest] {
        recordedRequests
    }
}

private final class SidebarSnapshotSequenceDriver: PanesStateChannelDriver, SidebarSnapshotProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var reads = 0
    private let next: SidebarSnapshot
    init(next: SidebarSnapshot) { self.next = next }
    var readCount: Int { lock.withLock { reads } }
    var sidebarSnapshot: SidebarSnapshot? {
        lock.withLock {
            reads += 1
            return reads == 1 ? nil : next
        }
    }
    func open() async throws {}
    func close() {}
}

private struct RemoteMacsModelTestPanesStateDriver: PanesStateSubscriptionDriver {
    func open() async throws {}
    func close() {}
    func setCallbacks(
        onSnapshot _: @escaping PanesStateChannelClient.OnSnapshot,
        onClosed _: @escaping PanesStateChannelClient.OnClosed
    ) {}
}

private struct RemoteMacsModelTestPaneControlDriver: PaneControlChannelDriver {
    func open() async throws {}
    func close() {}

    func send(_ request: PaneControlRequest) async throws -> PaneControlResponse {
        .ok
    }
}

private final class RemoteMacsModelTestWebSocketClient: WebSocketClient, @unchecked Sendable {
    func send(_ frame: WebSocketFrame) async throws {}
    func receive() async throws -> WebSocketFrame { .binary(Data()) }
    func close() {}
}

private struct ModelRecoveryConnection: RemoteHostLinkFake {
    let driver: ModelRecoveryPanesDriver
    let didClose: @Sendable () -> Void
    var state: RemoteHostConnectionState { .connected }
    func setOnStateChange(_ handler: (@Sendable (RemoteHostConnectionState) -> Void)?) {}
    func makePanesStateDriver(originAware: Bool) -> any PanesStateSubscriptionDriver { driver }
    func makePaneControlDriver() async throws -> any PaneControlChannelDriver { RemoteMacsModelTestPaneControlDriver() }
    func openTerminalClient(sessionName: String, preferPaged: Bool) async throws -> any WebSocketClient & Sendable { RemoteMacsModelTestWebSocketClient() }
    func close() async { didClose() }
}

private final class ModelRecoveryPanesDriver: PanesStateSubscriptionDriver, SidebarSnapshotProviding, @unchecked Sendable {
    let rows: [WorktreePanes]
    let sidebarSnapshot: SidebarSnapshot? = .init(projects: [.init(id: "project", repositoryID: "/repo", name: "Project")])
    private let lock = NSLock()
    private var snapshot: PanesStateChannelClient.OnSnapshot = { _ in }
    private var opens = 0
    private var openError: (any Error)?
    private let holdsOpens: Bool
    private var heldOpens: [CheckedContinuation<(any Error)?, Never>] = []
    let heldOpenStarts: AsyncStream<Void>
    private let didHoldOpen: AsyncStream<Void>.Continuation
    var openCount: Int { lock.withLock { opens } }
    /// With `holdsOpens`, each open waits for `settleHeldOpen`.
    init(rows: [WorktreePanes], holdsOpens: Bool = false) {
        self.rows = rows
        self.holdsOpens = holdsOpens
        (heldOpenStarts, didHoldOpen) = AsyncStream.makeStream()
    }
    func settleHeldOpen(_ index: Int, error: (any Error)?) {
        lock.withLock { heldOpens[index] }.resume(returning: error)
    }
    func failOpens(with error: any Error) { lock.withLock { openError = error } }
    func setCallbacks(onSnapshot: @escaping PanesStateChannelClient.OnSnapshot, onClosed: @escaping PanesStateChannelClient.OnClosed) {
        lock.withLock { snapshot = onSnapshot }
    }
    func open() async throws {
        let error = lock.withLock { opens += 1; return openError }
        if let error { throw error }
        if holdsOpens {
            let heldError = await withCheckedContinuation { continuation in
                lock.withLock { heldOpens.append(continuation) }
                didHoldOpen.yield(())
            }
            if let heldError { throw heldError }
        }
        await lock.withLock { snapshot }(rows)
    }
    func close() {}
}


@MainActor
final class RemoteMacsModelWakeRecorder {
    var dials: [Bool] = []
    var failures: [Error] = []
}

@Suite("Saved host removal") @MainActor
struct SavedHostRemovalTests {
    private struct Fixture {
        let model: RemoteMacsModel
        let store: RemoteMacStore
        let pins: PinnedHostStore
        let pinsDirectory: URL
        let storeDirectory: URL
        let cache: HostSnapshotCache
        let cleared: OSAllocatedUnfairLock<[RemoteIdentityFingerprint]>
    }

    private func tempDirectory() throws -> URL {
        let dir = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func pin(id: String) throws -> PinnedHost {
        PinnedHost(
            id: RemoteDeviceID(value: id), kind: .mac,
            publicKey: try RemoteIdentityPublicKey(
                rawRepresentation: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation),
            displayName: id, pinnedAt: Date(timeIntervalSince1970: 1_700_000_000),
            pairingURL: URL(string: "http://\(id).local:9000")!)
    }

    private func remote(_ pin: PinnedHost) -> RemoteMac {
        RemoteMac(id: pin.id, label: pin.displayName, fingerprint: pin.fingerprint,
                  lastKnownBaseURL: pin.pairingURL, addedAt: pin.pinnedAt)
    }

    private func fixture(
        saved: [RemoteMac], pinned: [PinnedHost],
        registry: RemoteMacConnectionRegistry? = nil
    ) async throws -> Fixture {
        let storeDirectory = try tempDirectory()
        let store = RemoteMacStore(storeURL: storeDirectory.appendingPathComponent("remote-macs.json"))
        for remote in saved { try store.add(remote) }
        let pinsDirectory = try tempDirectory()
        let pins = PinnedHostStore(directory: pinsDirectory)
        for pin in pinned { try pins.add(pin) }
        let cache = HostSnapshotCache(directory: try tempDirectory())
        for remote in saved {
            try cache.save(hostID: remote.id, projects: [SidebarProject(id: "p", repositoryID: "/r", name: "R")], rows: [])
        }
        let cleared = OSAllocatedUnfairLock(initialState: [RemoteIdentityFingerprint]())
        let model = RemoteMacsModel(
            store: store,
            connectionRegistry: registry ?? RemoteMacConnectionRegistry(factory: { _, _ in throw URLError(.cannotConnectToHost) }),
            maintenancePins: pins, hostSnapshotCache: cache,
            clearTailcatEndpoint: { fingerprint in cleared.withLock { $0.append(fingerprint) } })
        await model.loadSavedRemotes()
        return Fixture(model: model, store: store, pins: pins, pinsDirectory: pinsDirectory,
                       storeDirectory: storeDirectory, cache: cache, cleared: cleared)
    }

    @Test("@spec REMOTE-33.57: When the user removes a saved host, the application shall disconnect it and delete its saved record, trust pin, saved Tailcat endpoint and cached snapshot.")
    func removesEverything() async throws {
        let pin = try pin(id: "studio")
        let remote = remote(pin)
        let f = try await fixture(saved: [remote], pinned: [pin])
        #expect(f.cache.load(hostID: remote.id) != nil)

        try await f.model.removeSavedHost(remote)

        #expect(f.model.savedRemoteMacs.isEmpty)
        #expect(f.store.remoteMacs.isEmpty)
        #expect(try f.pins.get(id: remote.id) == nil)
        #expect(f.cleared.withLock { $0 } == [remote.fingerprint])
        #expect(f.cache.load(hostID: remote.id) == nil)
        #expect(f.model.connectionState(for: RemoteMacIdentity(remote)) == .offline)
    }

    @Test("@spec REMOTE-33.45: If deleting a saved host's trust pin or saved record fails, then the application shall keep the host saved and report the error.")
    func failedPinRemovalKeepsRecord() async throws {
        let pin = try pin(id: "studio")
        let remote = remote(pin)
        let f = try await fixture(saved: [remote], pinned: [pin])
        // A read-only directory lets the pin file load but not be rewritten.
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: f.pinsDirectory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: f.pinsDirectory.path) }

        await #expect(throws: (any Error).self) { try await f.model.removeSavedHost(remote) }

        #expect(f.model.savedRemoteMacs.map(\.id) == [remote.id])
        #expect(f.store.remoteMacs.map(\.id) == [remote.id])
        #expect(try f.pins.get(id: remote.id) != nil)
    }

    @Test("@spec REMOTE-33.46: While another saved host record has the same device ID, removing one record shall keep the shared trust pin.")
    func sharedPinSurvives() async throws {
        let pin = try pin(id: "studio")
        let first = remote(pin)
        let second = RemoteMac(id: pin.id, label: "Studio again",
                               fingerprint: try RemoteIdentityFingerprint(rawBytes: Data(repeating: 0x77, count: 32)),
                               lastKnownBaseURL: pin.pairingURL, addedAt: pin.pinnedAt)
        let f = try await fixture(saved: [first, second], pinned: [pin])

        try await f.model.removeSavedHost(first)

        #expect(try f.pins.get(id: first.id) != nil)
        #expect(f.cache.load(hostID: first.id) != nil)
        #expect(f.model.savedRemoteMacs == [second])
    }

    @Test func missingPinStillRemoves() async throws {
        let remote = remote(try pin(id: "studio"))
        let f = try await fixture(saved: [remote], pinned: [])

        try await f.model.removeSavedHost(remote)

        #expect(f.model.savedRemoteMacs.isEmpty)
    }

    @Test func removalDuringConnectDoesNotResurrect() async throws {
        let gate = RemoteMacsModelConnectGate()
        let registry = RemoteMacConnectionRegistry(factory: { remoteMac, identity in
            await gate.wait()
            return RemoteMacConnectionRegistry.Entry(
                id: UUID(), identity: identity, remoteMac: remoteMac, createdAt: Date(),
                connection: RemoteMacsModelTestConnection(), paneEnvironment: .empty)
        })
        let pin = try pin(id: "studio")
        let remote = remote(pin)
        let f = try await fixture(saved: [remote], pinned: [pin], registry: registry)

        let connect = Task { try await f.model.connect(to: remote) }
        await gate.waitUntilStarted()
        try await f.model.removeSavedHost(remote)
        await gate.release()
        _ = try? await connect.value

        #expect(f.model.savedRemoteMacs.isEmpty)
        #expect(f.model.connectionState(for: RemoteMacIdentity(remote)) == .offline)
    }

    @Test func failedRecordDeletionKeepsHost() async throws {
        let pin = try pin(id: "studio")
        let remote = remote(pin)
        let f = try await fixture(saved: [remote], pinned: [pin])
        // A read-only directory keeps the saved record from being rewritten.
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: f.storeDirectory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: f.storeDirectory.path) }

        await #expect(throws: RemoteMacStore.StoreError.self) { try await f.model.removeSavedHost(remote) }

        #expect(f.model.savedRemoteMacs.map(\.id) == [remote.id])
        #expect(f.store.remoteMacs.map(\.id) == [remote.id])
    }

    @Test func connectStartedDuringRemovalLeavesNoConnection() async throws {
        let created = OSAllocatedUnfairLock(initialState: [RemoteMacConnectionRegistry.Entry]())
        let registry = RemoteMacConnectionRegistry(factory: { remoteMac, identity in
            let entry = RemoteMacConnectionRegistry.Entry(
                id: UUID(), identity: identity, remoteMac: remoteMac, createdAt: Date(),
                connection: RemoteMacsModelTestConnection(), paneEnvironment: .empty)
            created.withLock { $0.append(entry) }
            return entry
        })
        let pin = try pin(id: "studio")
        let remote = remote(pin)
        let f = try await fixture(saved: [remote], pinned: [pin], registry: registry)

        // Main-actor work runs in order, so this connect starts when the
        // removal first suspends, deleting the pin: after the removal's first
        // disconnect, and while the host is still saved and may be dialed.
        let connect = Task { try await f.model.connect(to: remote) }
        try await f.model.removeSavedHost(remote)

        // A connect refused as unsaved would never have tested the removal.
        if case .failure(let error) = await connect.result { #expect(error is CancellationError) }
        #expect(created.withLock { $0 }.allSatisfy { !registry.isCurrentConnection($0) })
        #expect(f.model.connectionState(for: RemoteMacIdentity(remote)) == .offline)
        #expect(f.model.savedRemoteMacs.isEmpty)
    }

    @Test func connectRefusesAHostThatIsNotSaved() async throws {
        let dials = OSAllocatedUnfairLock(initialState: 0)
        let registry = RemoteMacConnectionRegistry(factory: { remoteMac, identity in
            dials.withLock { $0 += 1 }
            return RemoteMacConnectionRegistry.Entry(
                id: UUID(), identity: identity, remoteMac: remoteMac, createdAt: Date(),
                connection: RemoteMacsModelTestConnection(), paneEnvironment: .empty)
        })
        let saved = remote(try pin(id: "studio"))
        let unsaved = remote(try pin(id: "gone"))
        let f = try await fixture(saved: [saved], pinned: [], registry: registry)

        await #expect(throws: LinuxHostSetupError.self) { try await f.model.connect(to: unsaved) }

        #expect(dials.withLock { $0 } == 0)
        #expect(f.model.connectionState(for: RemoteMacIdentity(unsaved)) == .offline)
    }
}
