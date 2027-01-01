import Foundation
import SwiftUI
import Testing
@testable import Graftty
@testable import GrafttyKit
import GrafttyProtocol

@MainActor
@Suite("@spec AGENT-3.66: When a pane send targets a pane whose agent is waiting on a prompt, the application shall refuse it and type nothing.")
struct SendPanePromptGuardTests {
    enum Prompt: CaseIterable {
        case shown, dismissed
    }

    @Test(arguments: Prompt.allCases)
    func refusesThroughTheSurface(prompt: Prompt) async throws {
        let fixture = try Fixture(prompt: prompt)
        let backend = try fixture.attachSurface()

        #expect(await fixture.send("1") == .error(Self.refusal))
        #expect(backend.writes.isEmpty)
    }

    @Test(arguments: Prompt.allCases)
    func refusesWithoutASurface(prompt: Prompt) async throws {
        let fixture = try Fixture(prompt: prompt)

        #expect(await fixture.send("1") == .error(Self.refusal))
        #expect(fixture.zmxCalls == nil)
    }

    @Test func sendsThroughTheSurfaceWithNoPrompt() async throws {
        let fixture = try Fixture(prompt: nil)
        let backend = try fixture.attachSurface()

        #expect(await fixture.send("pnpm test") == .ok)
        #expect(backend.writes == [Data("pnpm test\r".utf8)])
    }

    @Test func sendsWithoutASurfaceWithNoPrompt() async throws {
        let fixture = try Fixture(prompt: nil)

        #expect(await fixture.send("pnpm test") == .ok)
        #expect(fixture.zmxCalls == "send \(fixture.sessionName) pnpm test\r")
    }

    @Test func aPromptInAnotherPaneDoesNotBlockTheSend() async throws {
        let fixture = try Fixture(prompt: .shown)

        #expect(await fixture.send("pnpm test", to: 2) == .ok)
        #expect(fixture.zmxCalls != nil)
    }

    private static let refusal = "The agent in this pane is waiting for an answer. Answer it in Graftty."

    @MainActor
    private final class Fixture {
        private static let path = "/repo/feature"
        private let directory: URL
        private let calls: URL
        private let pane = PaneSlotID()
        private let manager = TerminalManager(socketPath: "/tmp/graftty-send-pane-prompt-guard.sock")
        private let harness = SurfaceHandleTestHarness(surface: fakeSurface())
        private var state: AppState
        let sessionName: String

        init(prompt: Prompt?) throws {
            directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("send-pane-prompt-guard-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            calls = directory.appendingPathComponent("calls")
            let executable = directory.appendingPathComponent("zmx")
            try "#!/bin/sh\nprintf '%s' \"$*\" >> '\(calls.path)'\n"
                .write(to: executable, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
            manager.zmxLauncher = ZmxLauncher(executable: executable, zmxDir: directory)

            let other = PaneSlotID(), session = PaneSessionID()
            sessionName = ZmxLauncher.sessionName(for: session)
            var worktree = WorktreeEntry(path: Self.path, branch: "feature", state: .running)
            worktree.splitTree = SplitTree(root: .split(.init(
                direction: .horizontal, ratio: 0.5, left: .leaf(pane), right: .leaf(other))))
            worktree.paneSessions = [pane: session, other: PaneSessionID()]
            if let prompt {
                worktree.setAttention(Attention(text: "Claude needs permission", timestamp: Date(), source: .agentStop,
                                                providerSessionKey: "claude:session"), pane: pane)
                if prompt == .dismissed { worktree.acknowledgeAttention() }
            }
            state = AppState(repos: [RepoEntry(path: "/repo", displayName: "repo", worktrees: [worktree])])
        }

        deinit { try? FileManager.default.removeItem(at: directory) }

        var zmxCalls: String? { try? String(contentsOf: calls, encoding: .utf8) }

        func attachSurface() throws -> FakeSurfaceHandleZmxBackend {
            let backend = FakeSurfaceHandleZmxBackend()
            let handle = try #require(SurfaceHandle(
                terminalID: pane, app: fakeApp(), worktreePath: Self.path,
                socketPath: "/tmp/graftty-send-pane-prompt-guard.sock",
                zmxSpawnConfiguration: testSurfaceHandleSpawnConfiguration(),
                surfaceFactory: harness.factory,
                zmxBackendFactory: { _, _, _, _ in backend }))
            manager.insertSurfaceForTesting(handle, for: pane)
            return backend
        }

        func send(_ text: String, to index: Int = 1) async -> ResponseMessage? {
            await SocketRequestRouter.handlePaneRequest(
                .sendPane(path: Self.path, index: index, text: text, pressEnter: true),
                appState: Binding(get: { self.state }, set: { self.state = $0 }),
                terminalManager: manager,
                teamInbox: TeamInbox(rootDirectory: directory.appendingPathComponent("inbox")),
                remoteMacsModel: RemoteMacsModel(
                    store: RemoteMacStore(storeURL: directory.appendingPathComponent("remotes.json")),
                    socketApprovals: .init(defaults: nil)),
                remoteTeamRouter: RemoteTeamRouter(),
                openStore: .shared,
                resourceOpener: .live)
        }
    }
}
