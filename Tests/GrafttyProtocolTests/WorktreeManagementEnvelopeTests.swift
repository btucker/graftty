#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import Testing
@testable import GrafttyProtocol

@Suite("Worktree management wire envelope")
struct WorktreeManagementEnvelopeTests {
    @Test("@spec AGENT-6.138: When a paired viewer reads or resumes a retained agent conversation, the application shall round-trip its exact worktree and agent identities over the authenticated worktree-management channel.")
    func agentConversationRoundTrips() throws {
        for action in [AgentConversationAction.read, .resume, .messages(from: 8192)] {
            let request = WorktreeManagementRequest.agentConversation(worktreeID: "opaque-worktree", agentID: "exact-agent", action: action)
            #expect(try JSONDecoder().decode(WorktreeManagementRequest.self, from: JSONEncoder().encode(request)) == request)
        }
        let response = WorktreeManagementResponse.agentConversation(.init(agentID: "exact-agent", assignmentID: "assignment",
            result: "Done", transcript: "Retained transcript", failure: nil, canResume: true))
        #expect(try JSONDecoder().decode(WorktreeManagementResponse.self, from: JSONEncoder().encode(response)) == response)
    }

    @Test("answerRequest preserves optional sender and stays backwards-compatible when absent")
    func answerRequestSenderRoundTrips() throws {
        let occurrence = SidebarAttentionOccurrence(
            timestamp: Date(timeIntervalSinceReferenceDate: 42),
            text: "Codex stopped",
            source: .agentStop
        )
        let human = WorktreeManagementRequest.answerRequest(
            worktreeID: "/repo/wt", paneID: "pane-1", occurrence: occurrence, text: "Ship"
        )
        let humanData = try JSONEncoder().encode(human)
        #expect(!String(decoding: humanData, as: UTF8.self).contains("\"sender\""))
        #expect(try JSONDecoder().decode(WorktreeManagementRequest.self, from: humanData) == human)

        let agent = WorktreeManagementRequest.answerRequest(
            worktreeID: "/repo/wt", paneID: "pane-1", occurrence: occurrence, text: "Ship",
            sender: "/repo/main#codex-1"
        )
        let agentData = try JSONEncoder().encode(agent)
        #expect(String(decoding: agentData, as: UTF8.self).contains("\"sender\""))
        #expect(try JSONDecoder().decode(WorktreeManagementRequest.self, from: agentData) == agent)
    }

    @Test("""
    @spec REMOTE-13.3: When a paired Mac or GrafttyMobile client manages a \
    remote worktree or downstream Mac connection, the application shall \
    round-trip host presentation, repository, connection status, reconnect, \
    create, pull, open, rename, delete, and acknowledgement requests over the \
    authenticated worktree-management channel using opaque resource \
    identifiers.
    """)
    func everyRequestRoundTrips() throws {
        let fingerprint = try RemoteIdentityFingerprint(
            rawBytes: Data(repeating: 0x42, count: 32)
        )
        let requests: [WorktreeManagementRequest] = [
            .hostPresentation,
            .tailcatEndpoint,
            .wakeOnLAN,
            .listRepositories,
            .listRemoteMacConnections,
            .connectRemoteMac(
                deviceID: RemoteDeviceID(value: "studio"),
                fingerprint: fingerprint
            ),
            .renameRemoteMac(deviceID: RemoteDeviceID(value: "studio"), fingerprint: fingerprint, name: "Studio Mac"),
            .create(
                repositoryID: "repo-token",
                worktreeName: "feature",
                branchName: "feature/login",
                existingSource: .remoteOnly
            ),
            .create(
                repositoryID: "repo-token",
                worktreeName: "fresh-snapshot-gap",
                branchName: "feature/remote",
                existingSource: .automatic
            ),
            .pullDefaultBranch(repositoryID: "repo-token"),
            .open(worktreeID: "worktree-token"),
            .rename(worktreeID: "worktree-token", name: "Feature review"),
            .renameByAddress(address: "relay-worktree-review", name: "Review"),
            .delete(worktreeID: "worktree-token", force: true),
            .delete(worktreeID: "worktree-token", force: false, endProcesses: [.init(pid: 7, startTime: 9, name: "node a.ts", ports: [80])]),
            .deletionPreview(worktreeID: "worktree-token"),
            .acknowledge(
                worktreeID: "worktree-token",
                paneID: "pane-token"
            ),
        ]

        for request in requests {
            let data = try JSONEncoder().encode(request)
            #expect(
                try JSONDecoder().decode(
                    WorktreeManagementRequest.self,
                    from: data
                ) == request
            )
        }
    }

    @Test("repository metadata and every response round-trip")
    func everyResponseRoundTrips() throws {
        let fingerprint = try RemoteIdentityFingerprint(
            rawBytes: Data(repeating: 0x42, count: 32)
        )
        let origin = WorktreeOrigin(
            deviceID: RemoteDeviceID(value: "studio"),
            deviceLabel: "Studio",
            relayDepth: 1
        )
        let repository = RemoteRepositoryInfo(
            id: "repo-token",
            displayName: "graftty",
            origin: origin,
            defaultBranchStatus: .init(
                branchName: "main",
                remoteRef: "origin/main",
                behindCount: 2
            ),
            branches: [
                .init(
                    name: "feature",
                    source: .local,
                    lastCommitDate: Date(timeIntervalSince1970: 1_700_000_000),
                    mountedWorktreeID: nil,
                    pullRequest: .init(number: 42, title: "Ship it")
                ),
            ]
        )
        let responses: [WorktreeManagementResponse] = [
            .tailcatEndpoint(nil),
            .tailcatEndpoint(.init(address: "fixture", port: 8801)),
            .wakeOnLAN(nil),
            .wakeOnLAN(try WakeOnLANAdvertisement(
                hostDeviceID: RemoteDeviceID(value: "studio"),
                targets: [WakeOnLANTarget(macAddress: "02:11:22:33:44:55", ipv4Address: "192.168.1.10")],
                signingKey: Curve25519.Signing.PrivateKey()
            )),
            .hostPresentation(
                RemoteHostPresentation(
                    ghosttyConfig: "font-size = 14",
                    keybindings: GhosttyKeybindingsResponse(
                        bindings: ["new_split:right": ShortcutChord(
                            key: "d",
                            modifiers: [.command]
                        )]
                    )
                )
            ),
            .repositories([repository]),
            .remoteMacConnections([
                RemoteMacConnectionSummary(
                    deviceID: RemoteDeviceID(value: "studio"),
                    fingerprint: fingerprint,
                    label: "Studio Mac",
                    lastKnownHost: "studio.local",
                    state: .offline
                ),
            ]),
            .created(worktreeID: "worktree-token", paneID: "pane-token"),
            .deleted(dismissed: true),
            .deletionPreview(.init(ignoredFiles: .init(files: [".env"], generated: ["dist"]), detachedProcesses: [.init(pid: 7, startTime: 9, name: "x")])),
            .ok,
            .error(
                code: "git-failed",
                message: "dirty worktree",
                forceAllowed: true,
                shortStatus: " M file.swift"
            ),
        ]

        for response in responses {
            let data = try JSONEncoder().encode(response)
            #expect(
                try JSONDecoder().decode(
                    WorktreeManagementResponse.self,
                    from: data
                ) == response
            )
        }
    }
}
