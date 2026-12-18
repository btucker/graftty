import Foundation
import Testing
import GrafttyProtocol
@testable import GrafttyKit

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

@MainActor
struct ConversationHandoffTests {
    typealias Platform = ControlRequestCoreTests.RecordingPlatform
    private let source = Curve25519.Signing.PrivateKey()
    private let destinationKey = try! RemoteIdentityPublicKey(rawRepresentation: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation)
    private let commit = String(repeating: "a", count: 40)
    private var sourceKey: RemoteIdentityPublicKey { try! .init(rawRepresentation: source.publicKey.rawRepresentation) }

    private func makeCopy(on platform: Platform, provider: TeamHookRuntime = .codex, primary: Bool = false) throws -> (NativeConversationStore, ConversationSnapshot) {
        let session = UUID().uuidString.lowercased()
        let row = NativeConversation(provider: provider, sessionID: session, assignmentID: UUID(), name: "Fixture", primary: primary)
        let log = provider == .codex
            ? #"{"type":"session_meta","payload":{"id":"\#(session)","cwd":"/source"}}"#
            : #"{"type":"user","sessionId":"\#(session)","cwd":"/source","message":{"role":"user","content":"fixture"}}"#
        let bytes = Data((log + "\n").utf8)
        var snapshot = ConversationSnapshot(conversation: row, sourcePath: "/source", size: bytes.count,
                                            sha256: NativeConversationStore.digest(bytes), destinationID: platform.state.repos[0].worktrees[0].id,
                                            resumeIssue: nil)
        snapshot.handoffEpoch = 1
        snapshot.writerActive = false
        snapshot.sourceWorktreeID = UUID()
        snapshot.sourceCommit = commit
        snapshot.destinationPublicKey = destinationKey
        snapshot.backupClientKey = try RemoteIdentityPublicKey(rawRepresentation: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation)
        try snapshot.sign(using: source)
        let store = NativeConversationStore(codex: platform.root.appendingPathComponent("codex"), claude: platform.root.appendingPathComponent("claude"),
                                            replicas: platform.root.appendingPathComponent("copies"))
        try store.receive(bytes, snapshot: snapshot, at: "/repo")
        return (store, snapshot)
    }

    @Test("@spec REMOTE-27.4: If native session data, paths, runtime versions, or destination authentication prevent resumption, then the application shall preserve the copied data and report the incompatibility without claiming successful resume.", arguments: [TeamHookRuntime.codex, .claude])
    func registrationRequiresObservedExactSessionAndLiveProcess(provider: TeamHookRuntime) async throws {
        let platform = try Platform()
        let (store, snapshot) = try makeCopy(on: platform, provider: provider)
        try store.install(snapshot, at: "/repo")
        let session = try #require(snapshot.conversation.sessionID)
        var imported = ManagedAgent(name: "Fixture", provider: provider, parent: nil, launchOrigin: .resumedSession, isPrimary: true)
        imported.providerSessionID = session
        imported.acceptedConversationSHA256 = snapshot.sha256
        imported.paneSlotID = platform.state.repos[0].worktrees[0].paneSessions.keys.first
        imported.paneSessionID = platform.state.repos[0].worktrees[0].paneSessions.values.first
        imported.nativeAgentID = TeamAgentIdentity(runtime: provider, nativeSessionID: UUID().uuidString).rawValue
        imported.nativeBindingDate = Date()
        imported.resumeLaunchStartedAt = ProcessIdentityReader.currentProcessStart.addingTimeInterval(2)
        platform.state.repos[0].worktrees[0].agents = [imported]
        platform.state.repos[0].worktrees[0].conversationEpochs = [provider.rawValue + ":" + session: 1]
        platform.state.repos[0].worktrees[0].conversationGrantSigners = [provider.rawValue + ":" + session: .init(of: sourceKey)]
        let pid = ProcessInfo.processInfo.processIdentifier
        func register(at date: Date) throws {
            try platform.teamPresence.write(.init(teamID: "/repo", worktree: "/repo", runtime: provider, paneSessionName: platform.paneSession,
                pid: pid, processStartTimeMicroseconds: ProcessIdentityReader.startTimeMicroseconds(ofPID: pid), registeredAt: date,
                runtimeSessionID: session, agentID: imported.nativeAgentID))
        }
        try register(at: Date().addingTimeInterval(-60))
        func attempt() async throws -> ConversationTransferReply {
            try await ConversationHandoff.resume(snapshot, path: "/repo", platform: platform, store: store, nativePath: "/repo", destinationKey: destinationKey, commit: commit, pollAttempts: 1)
        }
        let unobserved = try await attempt()
        #expect(unobserved != .resumed)
        _ = try await AgentControl.sessionContext(path: "/repo", agentID: imported.nativeAgentID, paneSessionName: platform.paneSession,
            provider: provider, providerSessionID: session, isSessionStart: true, platform: platform)
        let oldRegistration = try await attempt()
        #expect(oldRegistration != .resumed)
        platform.state.repos[0].worktrees[0].agents[0].resumeLaunchStartedAt = ProcessIdentityReader.currentProcessStart.addingTimeInterval(-1)
        try register(at: Date())
        let observed = try await attempt()
        #expect(observed == .resumed)
        platform.state.repos[0].worktrees[0].agents[0].acceptedConversationSHA256 = String(repeating: "0", count: 64)
        let differentReceipt = try await attempt()
        #expect(differentReceipt != .resumed)
        platform.state.repos[0].worktrees[0].agents[0].acceptedConversationSHA256 = snapshot.sha256
        platform.liveAgentSessionNames = []
        let exited = try await attempt()
        #expect(exited != .resumed)
        #expect(store.hasCopy(snapshot, at: "/repo"))
        #expect(platform.platformRequests.isEmpty)
    }

    @Test func restoresSourcePrimaryAfterAdditionalAndRecoversMissingFirstLaunch() async throws {
        let platform = try Platform()
        platform.controlCapabilities.insert(.paneAgent)
        let (store, snapshot) = try makeCopy(on: platform, primary: true)
        platform.state.repos[0].worktrees[0].agents = [ManagedAgent(name: "Additional", provider: .claude, parent: nil, isPrimary: false)]
        _ = try await ConversationHandoff.resume(snapshot, path: "/repo", platform: platform, store: store, nativePath: "/repo", destinationKey: destinationKey, commit: commit, pollAttempts: 1)
        var imported = try #require(platform.state.repos[0].worktrees[0].agents.last)
        #expect(imported.isPrimary == true)
        let key = snapshot.conversation.id.lowercased()
        #expect(platform.state.repos[0].worktrees[0].conversationGrantSigners?[key] == .init(of: sourceKey))
        #expect(platform.state.repos[0].worktrees[0].conversationParents?[key] == snapshot.backupClientKey.map(RemoteIdentityFingerprint.init(of:)))
        #expect(imported.status == .starting || imported.status == .closed)
        imported.recoverUnlaunchedConversation()
        #expect(imported.status == .closed)
        #expect(imported.resumingSessionID == nil)
        #expect(imported.acceptedConversationSHA256 == snapshot.sha256)
    }

    @Test func returningWriterRequiresNewerEpochAndRecordedOwner() async throws {
        let platform = try Platform()
        platform.controlCapabilities.insert(.paneAgent)
        let (store, initial) = try makeCopy(on: platform)
        let key = initial.conversation.provider.rawValue + ":" + (try #require(initial.conversation.sessionID))
        let destination = UUID()
        var original = ManagedAgent(name: "Former source", provider: .codex, parent: nil, status: .closed)
        original.providerSessionID = initial.conversation.sessionID
        platform.state.repos[0].worktrees[0].agents = [original]
        try await ConversationHandoff.relinquish(initial.conversation, path: "/repo", destination: destination, platform: platform, destinationKey: sourceKey)
        try await ConversationHandoff.relinquish(initial.conversation, path: "/repo", destination: destination, platform: platform, destinationKey: sourceKey)
        #expect(platform.state.repos[0].worktrees[0].conversationEpochs?[key] == 1)
        var stale = initial
        stale.sourceWorktreeID = destination
        try stale.sign(using: source)
        await #expect(throws: (any Error).self) {
            _ = try await ConversationHandoff.resume(stale, path: "/repo", platform: platform, store: store, nativePath: "/repo", destinationKey: destinationKey, commit: commit, pollAttempts: 1)
        }
        var unrelated = initial
        unrelated.sourceWorktreeID = UUID()
        unrelated.handoffEpoch = 2
        try unrelated.sign(using: source)
        await #expect(throws: (any Error).self) {
            _ = try await ConversationHandoff.resume(unrelated, path: "/repo", platform: platform, store: store, nativePath: "/repo", destinationKey: destinationKey, commit: commit, pollAttempts: 1)
        }
        #expect(platform.state.repos[0].worktrees[0].conversationDestinations?[key] == destination)
        var returning = stale
        returning.handoffEpoch = 2
        var wrongSigner = returning
        try wrongSigner.sign(using: .init())
        await #expect(throws: (any Error).self) {
            _ = try await ConversationHandoff.resume(wrongSigner, path: "/repo", platform: platform, store: store,
                nativePath: "/repo", destinationKey: destinationKey, commit: commit, pollAttempts: 1)
        }
        try returning.sign(using: source)
        _ = try await ConversationHandoff.resume(returning, path: "/repo", platform: platform, store: store, nativePath: "/repo", destinationKey: destinationKey, commit: commit, pollAttempts: 1)
        #expect(platform.state.repos[0].worktrees[0].conversationDestinations?[key] == nil)
        #expect(platform.state.repos[0].worktrees[0].conversationEpochs?[key] == 2)
        #expect(platform.state.repos[0].worktrees[0].agents.count == 1)
    }

    @Test func relinquishesOnlyTheRegisteredActiveProviderAndKeepsItsHistory() async throws {
        let platform = try Platform()
        let (store, snapshot) = try makeCopy(on: platform)
        let session = try #require(snapshot.conversation.sessionID)
        let slot = try #require(platform.state.repos[0].worktrees[0].paneSessions.keys.first)
        let pane = platform.paneSession
        let routing = TeamAgentIdentity(runtime: .codex, nativeSessionID: UUID().uuidString).rawValue
        var agent = ManagedAgent(name: "Live source", provider: .codex, parent: nil)
        agent.providerSessionID = session
        agent.paneSlotID = slot
        agent.paneSessionID = platform.state.repos[0].worktrees[0].paneSessions[slot]
        agent.nativeAgentID = routing
        platform.state.repos[0].worktrees[0].agents = [agent]
        try store.install(snapshot, at: "/repo")
        let original = try store.snapshot(snapshot.conversation, path: "/repo", resumeIssue: nil).1
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["60"]
        try process.run()
        let pid = process.processIdentifier
        defer {
            if process.isRunning {
                // Swift/Foundation on Linux can spawn children with SIGTERM blocked,
                // which would otherwise make /bin/sleep wait out the full 60s.
                _ = kill(pid, SIGKILL)
                process.waitUntilExit()
            }
        }
        let birth = try #require(ProcessIdentityReader.startTimeMicroseconds(ofPID: pid))
        try platform.teamPresence.write(.init(teamID: "/repo", worktree: "/repo", runtime: .codex, paneSessionName: pane,
            pid: pid, processStartTimeMicroseconds: birth, registeredAt: Date(), runtimeSessionID: session, agentID: routing))
        platform.beforeAgentClose = { [weak platform] in
            #expect(platform?.state.repos[0].worktrees[0].conversationEpochs?.isEmpty != false)
            _ = kill(pid, SIGKILL)
            process.waitUntilExit()
        }
        let target = UUID()
        try await ConversationHandoff.relinquish(snapshot.conversation, path: "/repo", destination: target,
                                                  platform: platform, destinationKey: sourceKey)
        #expect(!TeamPresenceMonitor.kernelIsAlive(pid))
        #expect(try store.snapshot(snapshot.conversation, path: "/repo", resumeIssue: nil).1 == original)
        #expect(platform.closedAgentSlots == [slot])
        let tree = platform.state.repos[0].worktrees[0]
        #expect(tree.agents.first?.status == .interrupted)
        #expect(tree.agents.first?.providerSessionID == session)
        #expect(tree.conversationEpochs?[snapshot.conversation.id.lowercased()] == 1)
        #expect(tree.conversationDestinations?[snapshot.conversation.id.lowercased()] == target)
        #expect(store.hasCopy(snapshot, at: "/repo"))
    }

    @Test func retainsTheShellOfAnExitedProvider() async throws {
        let platform = try Platform()
        let (_, snapshot) = try makeCopy(on: platform)
        var agent = ManagedAgent(name: "Ended provider", provider: .codex, parent: nil)
        agent.providerSessionID = snapshot.conversation.sessionID
        agent.paneSlotID = platform.state.repos[0].worktrees[0].paneSessions.keys.first
        agent.paneSessionID = platform.state.repos[0].worktrees[0].paneSessions.values.first
        agent.sessionEnded(reason: "Provider exited")
        platform.state.repos[0].worktrees[0].agents = [agent]
        let target = UUID()
        try await ConversationHandoff.relinquish(snapshot.conversation, path: "/repo", destination: target,
                                                  platform: platform, destinationKey: sourceKey)
        #expect(platform.closedAgentSlots.isEmpty)
        #expect(platform.state.repos[0].worktrees[0].conversationDestinations?[snapshot.conversation.id.lowercased()] == target)
    }

    @Test func activeDescendantBlocksParentTeardown() async throws {
        let platform = try Platform()
        let (_, snapshot) = try makeCopy(on: platform)
        var parent = ManagedAgent(name: "Parent", provider: .codex, parent: nil, isPrimary: true)
        parent.providerSessionID = snapshot.conversation.sessionID
        parent.paneSlotID = platform.state.repos[0].worktrees[0].paneSessions.keys.first
        parent.paneSessionID = platform.state.repos[0].worktrees[0].paneSessions.values.first
        let endpoint = TeamInboxEndpoint(member: "parent", worktree: "/repo", runtime: "codex", agentID: parent.id)
        var child = ManagedAgent(name: "Child", provider: .claude, parent: endpoint, launchOrigin: .cliAgentAdd, isPrimary: false)
        child.parentManagedAgentID = parent.id
        platform.state.repos[0].worktrees[0].agents = [parent, child]
        await #expect(throws: (any Error).self) {
            try await ConversationHandoff.relinquish(snapshot.conversation, path: "/repo", destination: UUID(), platform: platform, destinationKey: sourceKey)
        }
        #expect(platform.closedAgentSlots.isEmpty)
        #expect(platform.state.repos[0].worktrees[0].conversationDestinations?.isEmpty != false)
    }

    @Test func liveUnmanagedProcessWithMissingSocketBlocksHandoff() async throws {
        let platform = try Platform()
        let (_, snapshot) = try makeCopy(on: platform, provider: .claude)
        var ended = ManagedAgent(name: "Closed tab", provider: .claude, parent: nil, status: .closed)
        ended.providerSessionID = snapshot.conversation.sessionID
        platform.state.repos[0].worktrees[0].agents = [ended]
        let pid = ProcessInfo.processInfo.processIdentifier
        try platform.teamPresence.write(.init(teamID: "/repo", worktree: "/repo", runtime: .claude, paneSessionName: nil,
            pid: pid, processStartTimeMicroseconds: ProcessIdentityReader.startTimeMicroseconds(ofPID: pid), registeredAt: Date(),
            runtimeSessionID: ended.providerSessionID, transport: .claude(socketPath: platform.root.appendingPathComponent("absent.sock").path, protocolVersion: 1)))
        await #expect(throws: (any Error).self) {
            try await ConversationHandoff.relinquish(snapshot.conversation, path: "/repo", destination: UUID(), platform: platform, destinationKey: sourceKey)
        }
        #expect(platform.state.repos[0].worktrees[0].conversationEpochs?.isEmpty != false)
    }

    @Test func runningDevContainerKeepsItsPaneAndStoppedDevContainerCanHandOffRetainedHistory() async throws {
        let platform = try Platform()
        let (_, snapshot) = try makeCopy(on: platform)
        var writer = ManagedAgent(name: "Source fixture", provider: .codex, parent: nil)
        writer.providerSessionID = snapshot.conversation.sessionID
        writer.paneSlotID = platform.state.repos[0].worktrees[0].paneSessions.keys.first
        writer.paneSessionID = platform.state.repos[0].worktrees[0].paneSessions.values.first
        platform.state.repos[0].worktrees[0].agents = [writer]
        let executor = FakeCLIExecutor()
        let preparer = DevContainerPreparer(executor: executor)
        let container = PreparedDevContainer(containerID: String(repeating: "a", count: 64), workspace: "/repo",
            configurationPath: "/repo/.devcontainer/devcontainer.json", configurationDigest: "fixture",
            remoteWorkspaceFolder: "/workspace", remoteUser: nil, usesRelativeGitWorktree: false)
        let args = ["inspect", "--format", "{{.State.Running}}", container.containerID]
        executor.stub(command: "docker", args: args, output: .init(stdout: "true", stderr: "", exitCode: 0))
        let destination = UUID()
        await #expect(throws: (any Error).self) {
            try await ConversationHandoff.relinquish(snapshot.conversation, path: "/repo", destination: destination, platform: platform, destinationKey: sourceKey,
                                                     container: container, devContainers: preparer)
        }
        #expect(platform.closedAgentSlots.isEmpty)
        #expect(platform.state.repos[0].worktrees[0].conversationDestinations?.isEmpty != false)
        platform.state.repos[0].worktrees[0].agents = []
        executor.stub(command: "docker", args: args, output: .init(stdout: "false", stderr: "", exitCode: 0))
        try await ConversationHandoff.relinquish(snapshot.conversation, path: "/repo", destination: destination, platform: platform, destinationKey: sourceKey,
                                                 container: container, devContainers: preparer)
        #expect(platform.state.repos[0].worktrees[0].conversationDestinations?[snapshot.conversation.id.lowercased()] == destination)
    }

    @Test func parallelRetriesLaunchOneDestinationAgent() async throws {
        let platform = try Platform()
        platform.controlCapabilities.insert(.paneAgent)
        let (store, snapshot) = try makeCopy(on: platform)
        async let first = ConversationHandoff.resume(snapshot, path: "/repo", platform: platform, store: store, nativePath: "/repo", destinationKey: destinationKey, commit: commit, pollAttempts: 1)
        async let second = ConversationHandoff.resume(snapshot, path: "/repo", platform: platform, store: store, nativePath: "/repo", destinationKey: destinationKey, commit: commit, pollAttempts: 1)
        _ = try await (first, second)
        #expect(platform.state.repos[0].worktrees[0].agents.count == 1)
        #expect(platform.platformRequests.count == 1)
    }

    @Test func retainsUnmanagedHistoryAndRefusesToFenceAnUnverifiedWriter() async throws {
        let platform = try Platform()
        let (store, snapshot) = try makeCopy(on: platform)
        await #expect(throws: (any Error).self) {
            try await ConversationHandoff.relinquish(snapshot.conversation, path: "/repo", destination: UUID(), platform: platform, destinationKey: sourceKey)
        }
        #expect(platform.state.repos[0].worktrees[0].conversationDestinations?.isEmpty != false)
        let activity = await ConversationHandoff.writerActivity(snapshot.conversation, tree: platform.state.repos[0].worktrees[0], platform: platform, container: nil)
        #expect(activity == nil)
        #expect(store.hasCopy(snapshot, at: "/repo"))
    }
}
