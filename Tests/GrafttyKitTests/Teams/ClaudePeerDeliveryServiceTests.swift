import Foundation
import Testing
@testable import GrafttyKit
import GrafttyTestSupport

@Suite("Claude native peer delivery")
struct ClaudePeerDeliveryServiceTests {
    @Test("@spec SLEEP-16: If wake admission fails before native team-message delivery, then the application shall leave the message pending without contacting the provider.")
    func failedWakeLeavesMessagePending() async throws {
        let fixture = try Fixture(wakeBeforeDelivery: { _ in false })
        _ = try fixture.append(body: "please review")
        await fixture.service.onMessageArrival(team: fixture.teamID, worktree: fixture.worktree)
        #expect(await fixture.client.calls.isEmpty)
        #expect(try fixture.inbox.worktreeWatermark(teamID: fixture.teamID, worktree: fixture.worktree) == nil)
    }

    @Test("""
    @spec AGENT-6.6: When inbox rows are deliverable to a reachable protocol-v1 Claude agent, the application shall send the leading same-sender run of all rows deliverable to that agent through Claude's native peer socket, preserve skipped rows for other targets as pending gaps, and update shared delivery state only after the socket accepts the full frame, except that a lone row exceeding the frame cap shall be skipped; on discovery or transport failure, the row shall remain unread for wrapper fallback or retry.
    """)
    func exactAgentDeliveryAdvancesOnlyAfterAcceptance() async throws {
        let fixture = try Fixture()
        let message = try fixture.append(body: "please review")

        await fixture.service.onMessageArrival(
            team: fixture.teamID,
            worktree: fixture.worktree
        )

        let calls = await fixture.client.calls
        #expect(calls.count == 1)
        #expect(calls[0].socketPath == fixture.socketPath)
        #expect(calls[0].body == TeamPeerMessageFormatter.context(messages: [message]))
        #expect(calls[0].body.contains(#"agent="/repo""#))
        #expect(calls[0].senderName == "repo/main")
        #expect(try fixture.inbox.worktreeWatermark(
            teamID: fixture.teamID,
            worktree: fixture.worktree
        )?.lastDeliveredToAnySessionID == message.id)
    }

    @Test("Transport failure leaves exact row unread.")
    func failureLeavesRowUnread() async throws {
        let fixture = try Fixture(error: StubError())
        _ = try fixture.append(body: "please review")

        await fixture.service.onMessageArrival(
            team: fixture.teamID,
            worktree: fixture.worktree
        )

        #expect(try fixture.inbox.worktreeWatermark(
            teamID: fixture.teamID,
            worktree: fixture.worktree
        ) == nil)
    }

    @Test("An oversized lone row is skipped past so it cannot wedge the worktree queue.")
    func oversizedSingleRowIsSkippedPast() async throws {
        let fixture = try Fixture(errorForBody: { body in
            body.contains("OVERSIZED")
                ? ClaudePeerMessagingError.messageTooLarge(bytes: 99_999, maxBytes: 1)
                : nil
        })
        let oversized = try fixture.append(body: "OVERSIZED payload")
        let deliverable = try fixture.append(body: "please review")

        await fixture.service.onMessageArrival(
            team: fixture.teamID,
            worktree: fixture.worktree
        )

        // Batch of two overflows, halves to the oversized row alone, which
        // still overflows and is skipped; the next pass delivers the rest.
        let calls = await fixture.client.calls
        #expect(calls.count == 3)
        #expect(calls[0].body.contains("OVERSIZED payload"))
        #expect(calls[0].body.contains("please review"))
        #expect(calls[1].body.contains("OVERSIZED payload"))
        #expect(!calls[1].body.contains("please review"))
        #expect(calls[2].body.contains("please review"))
        #expect(!calls[2].body.contains("OVERSIZED payload"))
        #expect(try fixture.inbox.worktreeWatermark(
            teamID: fixture.teamID,
            worktree: fixture.worktree
        )?.lastDeliveredToAnySessionID == deliverable.id)
        let skip = try fixture.deliveryEvents().first {
            $0.detail["outcome"] == "skipped_oversized"
        }
        #expect(skip?.detail["messageIDs"] == oversized.id)
    }

    @Test(
        "A watermark-commit failure after an accepted send logs error_watermark_write, not error_delivery.",
        .enabled(if: geteuid() != 0, "Root writes to directories regardless of their permission bits.")
    )
    func watermarkCommitFailureIsNotASendFailure() async throws {
        let fixture = try Fixture()
        let first = try fixture.append(body: "first")
        await fixture.service.onMessageArrival(
            team: fixture.teamID,
            worktree: fixture.worktree
        )
        let second = try fixture.append(body: "second")
        // The first delivery materialized the worktrees/ watermark directory;
        // making it read-only makes the next atomic watermark write throw
        // while reads (and the already-created lock file) keep working.
        let worktreesDir = fixture.root
            .appendingPathComponent(TeamInbox.fileComponent(fixture.teamID), isDirectory: true)
            .appendingPathComponent("worktrees", isDirectory: true)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o555], ofItemAtPath: worktreesDir.path
        )
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o755], ofItemAtPath: worktreesDir.path
            )
        }

        await fixture.service.onMessageArrival(
            team: fixture.teamID,
            worktree: fixture.worktree
        )

        #expect(await fixture.client.calls.count == 2)
        #expect(try fixture.inbox.worktreeWatermark(
            teamID: fixture.teamID,
            worktree: fixture.worktree
        )?.lastDeliveredToAnySessionID == first.id)
        let events = try fixture.deliveryEvents()
        #expect(!events.contains { $0.detail["outcome"] == "error_delivery" })
        let failure = events.first {
            $0.detail["outcome"] == "error_watermark_write"
        }
        #expect(failure?.detail["messageIDs"] == second.id)
    }

    @Test("A send failure after halving logs the shrunk batch's ids, not the whole run's.")
    func sendFailureLogsActualBatchIDs() async throws {
        let fixture = try Fixture(errorForBody: { body in
            if body.contains("\n\n") {
                return ClaudePeerMessagingError.messageTooLarge(bytes: 99_999, maxBytes: 1)
            }
            return body.contains("first") ? StubError() : nil
        })
        let first = try fixture.append(body: "first")
        _ = try fixture.append(body: "second")

        await fixture.service.onMessageArrival(
            team: fixture.teamID,
            worktree: fixture.worktree
        )

        let calls = await fixture.client.calls
        #expect(calls.count == 2)
        #expect(calls[0].body.contains("first"))
        #expect(calls[0].body.contains("second"))
        #expect(calls[1].body.contains("first"))
        #expect(!calls[1].body.contains("second"))
        #expect(try fixture.inbox.worktreeWatermark(
            teamID: fixture.teamID,
            worktree: fixture.worktree
        ) == nil)
        let failure = try fixture.deliveryEvents().first {
            $0.detail["outcome"] == "error_delivery"
        }
        #expect(failure?.detail["messageIDs"] == first.id)
    }

    @Test("""
    @spec AGENT-6.19: When pending deliverable rows are sent through Claude's native peer socket, the application shall send only the leading run of rows sharing one derived display name and canonical sender endpoint per frame, wrap every row in the provenance envelope for its agent, forge, or Graftty-system origin, join the envelopes with a blank line, and leave later runs for subsequent frames.
    """)
    func mixedSendersSplitIntoPerSenderFrames() async throws {
        let fixture = try Fixture()
        let codexSender = TeamInboxEndpoint(
            member: "main",
            worktree: fixture.teamID,
            runtime: "codex",
            agentID: "codex-0123456789ab"
        )
        _ = try fixture.append(body: "first", from: codexSender)
        _ = try fixture.append(body: "second", from: codexSender)
        _ = try fixture.append(body: "PR #42 opened", from: .system(repoPath: fixture.teamID), source: "github")
        let last = try fixture.append(body: "roster changed", from: .system(repoPath: fixture.teamID))

        await fixture.service.onMessageArrival(
            team: fixture.teamID,
            worktree: fixture.worktree
        )

        let calls = await fixture.client.calls
        #expect(calls.count == 3)
        #expect(calls[0].body.contains(#"agent="/repo#codex-0123456789ab" fallback-agent="/repo#codex""#))
        #expect(calls[0].body.contains("first"))
        #expect(calls[0].body.contains("second"))
        #expect(calls[0].senderName == "repo/main#codex-0123456789ab")
        #expect(calls[1].body.contains(#"<graftty-forge-message provider="github">"#))
        #expect(calls[1].body.contains("PR #42 opened"))
        #expect(calls[1].senderName == "GitHub")
        #expect(calls[2].body.contains("<graftty-system-message>"))
        #expect(calls[2].body.contains("roster changed"))
        #expect(calls[2].senderName == "Graftty team")
        #expect(!calls[1].body.contains("<graftty-peer-message"))
        #expect(!calls[2].body.contains("<graftty-peer-message"))
        #expect(try fixture.inbox.worktreeWatermark(
            teamID: fixture.teamID,
            worktree: fixture.worktree
        )?.lastDeliveredToAnySessionID == last.id)
    }

    @Test("Native display-name truncation leaves the full canonical reply routes in the body.")
    func truncatedDisplayNamePreservesCanonicalEnvelope() throws {
        let longComponent = String(repeating: "long-worktree-", count: 6)
        let worktree = "/repo/.worktrees/\(longComponent)"
        let senderID = "codex-0123456789ab"
        let message = TeamInboxMessage(
            id: "message-1",
            batchID: nil,
            createdAt: Date(timeIntervalSince1970: 1_800),
            team: "repo",
            repoPath: "/repo",
            from: TeamInboxEndpoint(
                member: longComponent,
                worktree: worktree,
                runtime: "codex",
                agentID: senderID
            ),
            to: TeamInboxEndpoint(
                member: "recipient",
                worktree: "/repo/recipient",
                runtime: "claude"
            ),
            priority: .normal,
            body: "reply to this"
        )
        let senderName = ClaudePeerSenderName.name(for: message)
        #expect(senderName.count > 64)

        let line = try ClaudePeerProtocol.encodeUserMessage(
            body: TeamPeerMessageFormatter.context(messages: [message]),
            senderName: senderName
        )
        let decoded = try ClaudePeerProtocol.decodeUserMessageLine(line)

        #expect(decoded.senderName?.hasSuffix("…") == true)
        #expect(decoded.body.contains(#"agent="\#(worktree)#\#(senderID)""#))
        #expect(decoded.body.contains(#"fallback-agent="\#(worktree)#codex""#))
    }

    @Test("A Claude-qualified default ignores an earlier Codex agent.")
    func runtimeDefaultSelectsClaude() async throws {
        let fixture = try Fixture(includeEarlierCodex: true)
        let message = try fixture.append(body: "please review", exact: false)

        await fixture.service.onMessageArrival(
            team: fixture.teamID,
            worktree: fixture.worktree
        )

        #expect(await fixture.client.calls.count == 1)
        #expect(try fixture.inbox.worktreeWatermark(
            teamID: fixture.teamID,
            worktree: fixture.worktree
        )?.lastDeliveredToAnySessionID == message.id)
    }

    @Test("Claude delivery skips another runtime's row without consuming it or blocking a later Claude row.")
    func runtimeTargetedGapDoesNotBlockClaudeDelivery() async throws {
        let fixture = try Fixture()
        let codex = try fixture.inbox.appendMessage(
            teamID: fixture.teamID,
            teamName: "repo",
            repoPath: fixture.teamID,
            from: TeamInboxEndpoint(member: "main", worktree: fixture.teamID, runtime: nil),
            to: TeamInboxEndpoint(
                member: "feature",
                worktree: fixture.worktree,
                runtime: "codex"
            ),
            priority: .normal,
            body: "for Codex"
        )
        let claude = try fixture.append(body: "for Claude")

        await fixture.service.onMessageArrival(
            team: fixture.teamID,
            worktree: fixture.worktree
        )

        let calls = await fixture.client.calls
        #expect(calls.count == 1)
        #expect(calls[0].body.contains("for Claude"))
        #expect(!calls[0].body.contains("for Codex"))
        let watermark = try fixture.inbox.worktreeWatermark(
            teamID: fixture.teamID,
            worktree: fixture.worktree
        )
        #expect(watermark?.lastDeliveredToAnySessionID == claude.id)
        #expect(watermark?.pendingBeforeWatermarkIDs == [codex.id])
        #expect(try fixture.inbox.worktreePendingMessages(
            teamID: fixture.teamID,
            recipientWorktree: fixture.worktree
        ).map(\.id) == [codex.id])
    }

    @Test("Native reply sockets preserve separate origins when two Macs have identical sender display names")
    func nativeRepliesKeepSameNamedRemoteOriginsSeparate() async throws {
        let recorder = ReplyRecorder()
        let bridge = ClaudePeerReplyBridge { message, _, _ in
            await recorder.append(message.from.worktree)
            return .ok
        }
        let fixture = try Fixture(replyBridge: bridge)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        for device in ["mac-a", "mac-b"] {
            _ = try fixture.append(body: device, from: .init(member: "main", worktree: "graftty-mac://\(device)/repo", runtime: "codex", agentID: "codex-0123456789ab"))
        }
        await fixture.service.onMessageArrival(team: fixture.teamID, worktree: fixture.worktree)
        let calls = await fixture.client.calls
        #expect(calls.count == 2)
        #expect(calls[0].senderName == calls[1].senderName)
        let first = try #require(calls[0].replySocketPath)
        let second = try #require(calls[1].replySocketPath)
        #expect(first != second)
        for path in [first, second] {
            await bridge.receive(try ClaudePeerProtocol.encodeUserMessage(body: "reply", replySocketPath: fixture.socketPath), socketPath: path)
        }
        #expect(await recorder.origins == ["graftty-mac://mac-a/repo", "graftty-mac://mac-b/repo"])
        await bridge.close()
    }

    @Test("Cross-repository native delivery identifies the sender's team and consumes the recipient's inbox")
    func crossRepositoryDeliveryPreservesSenderLabel() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let repos = [
            TeamTestFixtures.makeRepo(path: "/source", displayName: "source", branches: ["main"]),
            RepoEntry(path: fixture.teamID, displayName: "target", worktrees: [
                WorktreeEntry(path: fixture.teamID, branch: "main"),
                WorktreeEntry(path: fixture.worktree, branch: "feature"),
            ]),
        ]
        let dispatcher = TeamEventDispatcher(
            inbox: fixture.inbox,
            preferencesProvider: { TeamEventRoutingPreferences() },
            templateProvider: { "" }
        )
        let message = try #require(try dispatcher.dispatchTeamMessage(
            fromWorktree: "/source", to: fixture.worktree,
            text: "cross repository brief", priority: .normal,
            repos: repos, senderRuntime: .codex, senderAgentID: "codex-0123456789ab"
        ))
        #expect(message.repoPath == fixture.teamID)
        #expect(try fixture.inbox.messages(teamID: "/source").isEmpty)

        await fixture.service.onMessageArrival(team: fixture.teamID, worktree: fixture.worktree)
        let call = try #require(await fixture.client.calls.first)
        #expect(call.senderName == "source/main#codex-0123456789ab")
        #expect(call.body.contains("/source#codex-0123456789ab"))
        #expect(call.body.contains("cross repository brief"))
        #expect(try fixture.inbox.worktreePendingMessages(
            teamID: fixture.teamID, recipientWorktree: fixture.worktree
        ).isEmpty)
    }

    @Test("Native reply listener failure preserves delivery with the inbox ID for CLI replies")
    func unavailableNativeBridgeKeepsCLIReply() async throws {
        let bridge = ClaudePeerReplyBridge { _, _, _ in .ok }
        await bridge.close()
        let fixture = try Fixture(replyBridge: bridge)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let message = try fixture.append(body: "hello")
        await fixture.service.onMessageArrival(team: fixture.teamID, worktree: fixture.worktree)
        let call = try #require(await fixture.client.calls.first)
        #expect(call.replySocketPath == nil)
        #expect(call.body.contains("id=\"\(message.id)\""))
        #expect(!call.body.contains("Graftty reply:"))
        #expect(try fixture.inbox.worktreePendingMessages(teamID: fixture.teamID, recipientWorktree: fixture.worktree).isEmpty)
    }

    @Test("Claude sender-run splitting delivers both [quiet, wake] and [wake, quiet] batches without stranding trailing quiet rows.")
    func senderSplitDeliversQuietWakeAndWakeQuietOrders() async throws {
        // Order 1: [quiet(system), wake(peer)]
        let quietFirst = try Fixture()
        defer { try? FileManager.default.removeItem(at: quietFirst.root) }
        _ = try quietFirst.append(
            body: "blocker changed",
            from: .system(repoPath: quietFirst.teamID),
            deliveryMode: .quiet
        )
        let wake1 = try quietFirst.append(body: "please review", deliveryMode: .wake)
        await quietFirst.service.onMessageArrival(team: quietFirst.teamID, worktree: quietFirst.worktree)

        let calls1 = await quietFirst.client.calls
        #expect(calls1.count == 2)
        #expect(calls1[0].body.contains("blocker changed"))
        #expect(calls1[1].body.contains("please review"))
        #expect(try quietFirst.inbox.worktreeWatermark(teamID: quietFirst.teamID, worktree: quietFirst.worktree)?.lastDeliveredToAnySessionID == wake1.id)
        #expect(try quietFirst.inbox.worktreePendingMessages(teamID: quietFirst.teamID, recipientWorktree: quietFirst.worktree).isEmpty)

        // Order 2: [wake(peer), quiet1(github), quiet2(system)]
        let wakeFirst = try Fixture()
        defer { try? FileManager.default.removeItem(at: wakeFirst.root) }
        _ = try wakeFirst.append(body: "peer ping", deliveryMode: .wake)
        _ = try wakeFirst.append(
            body: "ci updated",
            from: .system(repoPath: wakeFirst.teamID),
            source: "github",
            deliveryMode: .quiet
        )
        let lastQuiet = try wakeFirst.append(
            body: "agent exited",
            from: .system(repoPath: wakeFirst.teamID),
            deliveryMode: .quiet
        )
        await wakeFirst.service.onMessageArrival(team: wakeFirst.teamID, worktree: wakeFirst.worktree)

        let calls2 = await wakeFirst.client.calls
        #expect(calls2.count == 3)
        #expect(calls2[0].body.contains("peer ping"))
        #expect(calls2[1].body.contains("ci updated"))
        #expect(calls2[2].body.contains("agent exited"))
        #expect(try wakeFirst.inbox.worktreeWatermark(teamID: wakeFirst.teamID, worktree: wakeFirst.worktree)?.lastDeliveredToAnySessionID == lastQuiet.id)
        #expect(try wakeFirst.inbox.worktreePendingMessages(teamID: wakeFirst.teamID, recipientWorktree: wakeFirst.worktree).isEmpty)
    }

    private actor ReplyRecorder {
        var origins: [String] = []
        func append(_ origin: String) { origins.append(origin) }
    }

    private struct Fixture {
        let teamID = "/repo"
        let worktree = "/repo/feature"
        let socketPath = "/tmp/cc-socks/101.sock"
        let root: URL
        let inbox: TeamInbox
        let client: StubClient
        let service: ClaudePeerDeliveryService
        let agentID: String

        init(
            error: Error? = nil,
            includeEarlierCodex: Bool = false,
            errorForBody: (@Sendable (String) -> Error?)? = nil,
            replyBridge: ClaudePeerReplyBridge? = nil,
            wakeBeforeDelivery: @escaping @Sendable (String) -> Bool = { _ in true }
        ) throws {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("graftty-claude-delivery-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let ids = TeamTestFixtures.SequentialMessageIDs()
            let inbox = TeamInbox(rootDirectory: root, idGenerator: { ids.next() })
            let client = StubClient(error: error, errorForBody: errorForBody)
            let agentID = TeamAgentIdentity(runtime: .claude, nativeSessionID: "session-1").rawValue
            let presence = TeamPresenceRecord(
                teamID: teamID,
                worktree: worktree,
                runtime: .claude,
                paneSessionName: "graftty-aabbccdd",
                pid: 101,
                processStartTimeMicroseconds: 1_001,
                registeredAt: Date(timeIntervalSince1970: 10),
                runtimeSessionID: "session-1",
                agentID: agentID,
                transport: .claude(socketPath: socketPath, protocolVersion: 1)
            )
            let codexPresence = TeamPresenceRecord(
                teamID: teamID,
                worktree: worktree,
                runtime: .codex,
                paneSessionName: "graftty-codex",
                pid: 100,
                processStartTimeMicroseconds: 1_000,
                registeredAt: Date(timeIntervalSince1970: 1),
                runtimeSessionID: "codex-earlier"
            )
            let records = includeEarlierCodex ? [codexPresence, presence] : [presence]
            self.root = root
            self.inbox = inbox
            self.client = client
            self.agentID = agentID
            self.service = ClaudePeerDeliveryService(
                inbox: inbox,
                presenceRecords: { records },
                agentReachability: { _ in true },
                client: client,
                eventLog: TeamEventLog(rootDirectory: root),
                replyBridge: replyBridge,
                wakeBeforeDelivery: wakeBeforeDelivery,
                systemEventCoalesceDelay: .zero
            )
        }

        func deliveryEvents() throws -> [TeamEvent] {
            try TeamTestFixtures.events(root: root, teamID: teamID)
        }

        func append(
            body: String,
            exact: Bool = true,
            from: TeamInboxEndpoint? = nil,
            source: String? = nil,
            deliveryMode: TeamInboxDeliveryMode? = nil
        ) throws -> TeamInboxMessage {
            try inbox.appendMessage(
                teamID: teamID,
                teamName: "repo",
                repoPath: teamID,
                from: from ?? TeamInboxEndpoint(member: "main", worktree: teamID, runtime: nil),
                to: TeamInboxEndpoint(
                    member: "feature",
                    worktree: worktree,
                    runtime: "claude",
                    agentID: exact ? agentID : nil
                ),
                priority: .normal,
                body: body,
                source: source,
                deliveryMode: deliveryMode
            )
        }
    }

    private actor StubClient: ClaudePeerClienting {
        struct Call: Sendable {
            let body: String
            let socketPath: String
            let replySocketPath: String?
            let senderName: String?
        }

        private(set) var calls: [Call] = []
        let error: Error?
        let errorForBody: (@Sendable (String) -> Error?)?

        init(error: Error?, errorForBody: (@Sendable (String) -> Error?)? = nil) {
            self.error = error
            self.errorForBody = errorForBody
        }

        func send(
            body: String,
            socketPath: String,
            replySocketPath: String?,
            senderName: String?
        ) async throws -> UUID {
            calls.append(Call(
                body: body,
                socketPath: socketPath,
                replySocketPath: replySocketPath,
                senderName: senderName
            ))
            if let error { throw error }
            if let bodyError = errorForBody?(body) { throw bodyError }
            return UUID()
        }
    }
}
