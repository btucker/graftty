import Foundation
import GrafttyProtocol
import GrafttyTunnel
import NIOCore
import NIOSSH
import Testing
@testable import GrafttyRemoteClient

// The waits below have no deadline of their own, so a regression fails here
// instead of hanging the run.
@Suite(.timeLimit(.minutes(1)))
struct AgentChatChannelClientTests {
    private static let binding = AgentChatBinding(agentID: "codex-1", assignmentID: "A", conversationID: "T")

    /// The host end of the chat channel, scripted by the test.
    private final class Host: @unchecked Sendable {
        private let lock = NSLock()
        private var _received: [AgentChatClientMessage] = []
        private var channels: [Channel] = []
        var refusesSubsystem = false
        var requirePipelinedOpen = false
        var unavailable: String?
        var result: AgentChatSubmissionResult = .accepted
        /// Close the channel when a submission arrives, before any reply.
        var dropsOnSubmit = false
        var holdExplanation = false
        var holdQueueReplies = false
        var resumeSequence: Int?
        var closesAfterReply = false
        var snapshot = AgentChatSnapshot(binding: AgentChatChannelClientTests.binding)
        var conversation: ConversationPage?

        var received: [AgentChatClientMessage] { lock.withLock { _received } }

        func install(_ child: Channel) throws {
            let pipeline = child.pipeline.syncOperations
            try pipeline.addHandler(SSHChannelDataCodec())
            try pipeline.addHandler(LengthPrefixedFraming.makeFrameDecoder())
            try pipeline.addHandler(LengthPrefixedFraming.makeFramePrepender())
            if requirePipelinedOpen { try pipeline.addHandler(CompressedFrameCodec()) }
            try pipeline.addHandler(Handler(host: self))
        }

        func finishExplanation(id: UUID, result: AgentChatWhy.Result) {
            if let channel = lock.withLock({ channels.first }) {
                write(.explanation(id: id, result: result), on: channel)
            }
        }

        func push(_ update: AgentChatUpdate) {
            for channel in lock.withLock({ channels }) { write(.update(update), on: channel) }
        }

        func push(_ update: ConversationUpdate) {
            for channel in lock.withLock({ channels }) { write(.conversation(.update(update)), on: channel) }
        }

        fileprivate func write(_ message: AgentChatServerMessage, on channel: Channel) {
            guard let body = try? JSONEncoder().encode(message) else { return }
            // The testing event loop defers `execute` from its own thread
            // until the loop is run by hand; a direct write hops when needed.
            channel.writeAndFlush(channel.allocator.buffer(bytes: body), promise: nil)
        }

        fileprivate func handle(_ message: AgentChatClientMessage, on channel: Channel) {
            lock.withLock { _received.append(message) }
            switch message {
            case .open:
                if let unavailable {
                    write(.unavailable(reason: unavailable), on: channel)
                } else {
                    lock.withLock { channels.append(channel) }
                    if let conversation {
                        write(.conversation(.attached(conversation)), on: channel)
                    } else if let resumeSequence {
                        write(.resumed(binding: snapshot.binding, sequence: resumeSequence, updates: [],
                                       sessionToken: snapshot.sessionToken), on: channel)
                    } else {
                        write(.snapshot(snapshot), on: channel)
                    }
                }
            case .submit(let submission):
                if dropsOnSubmit {
                    channel.close(promise: nil)
                } else {
                    write(.submitted(submissionID: submission.submissionID, result: result), on: channel)
                    if closesAfterReply { channel.close(promise: nil) }
                }
            case .answer(_, let requestID, _):
                write(.answered(requestID: requestID, accepted: true), on: channel)
            case .cancelQueued(_, let id), .promoteQueued(_, let id), .editQueued(_, let id, _):
                if !holdQueueReplies { write(.queueUpdated(submissionID: id, accepted: true), on: channel) }
            case .teamInbox(let id, _):
                write(.teamInbox(id: id, response: .notes([])), on: channel)
            case .preview(let id, _):
                write(.preview(id: id, response: .chunk(Data([0, 255]))), on: channel)
            case .explain(let id, let question):
                if holdExplanation { return }
                write(.explanation(id: id, result: .answer(question.previous.last ?? question.passage)), on: channel)
            case .interrupt:
                write(.interrupted(accepted: true), on: channel)
            case .conversation:
                break
            }
        }
    }

    private final class Handler: ChannelInboundHandler, @unchecked Sendable {
        typealias InboundIn = ByteBuffer
        let host: Host
        init(host: Host) { self.host = host }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            let bytes = Data(unwrapInboundIn(data).readableBytesView)
            guard let message = try? JSONDecoder().decode(AgentChatClientMessage.self, from: bytes) else { return }
            if host.requirePipelinedOpen, case .open = message {
                context.triggerUserOutboundEvent(ChannelSuccessEvent(), promise: nil)
                host.handle(message, on: context.channel)
                host.push(.init(sequence: 1, event: .turnState(.active)))
                return
            }
            host.handle(message, on: context.channel)
        }

        func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
            guard let request = event as? SSHChannelRequestEvent.SubsystemRequest else {
                context.fireUserInboundEventTriggered(event)
                return
            }
            if host.requirePipelinedOpen {
                #expect(request.subsystem == SSHChannelTypeNames.agentChatV2)
                return // Withhold success until the initial frame arrives.
            }
            // This mock speaks uncompressed agent-chat v1; reject unknown/v2 subsystems
            // just like a pre-v2 host so the client exercises its v2->v1 fallback.
            if host.refusesSubsystem || request.subsystem != SSHChannelTypeNames.agentChat {
                if request.wantReply {
                    context.triggerUserOutboundEvent(ChannelFailureEvent(), promise: nil)
                }
                context.close(promise: nil)
            } else {
                if request.wantReply {
                    context.triggerUserOutboundEvent(ChannelSuccessEvent(), promise: nil)
                }
            }
        }
    }

    private func connect(_ host: Host, features: AgentChatFeatures = .fullChat) async throws -> (InMemorySSHLink, AgentChatConnection) {
        let link = try await InMemorySSHLink.make(serverChild: { try host.install($0) })
        let connection = AgentChatConnection.remote(worktreePath: "/repo/wt", agentID: "codex-1", features: features) {
            AgentChatChannelClient(parentChannel: link.client, parentHandler: link.clientHandler)
        }
        return (link, connection)
    }

    private func submission(_ text: String, id: String = "s1") -> AgentChatSubmission {
        AgentChatSubmission(binding: Self.binding, submissionID: id, text: text)
    }

    @Test func whyCanFinishAfterLeavingTheSheetToApprove() async throws {
        let host = Host()
        host.snapshot.supportsWhy = true
        host.holdExplanation = true
        let (link, connection) = try await connect(host)
        guard case .attached(_, let updates) = await connection.open() else {
            Issue.record("Expected an open channel")
            return
        }
        let viewer = Task { for await _ in updates {} }
        let question = AgentChatWhy(binding: Self.binding, passage: "Result", evidence: [], previous: [])
        let asking = Task { await connection.explain(question) }
        defer { asking.cancel() }
        for _ in 0..<200 where host.received.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
        guard case .explain(let id, _) = host.received.last else {
            Issue.record("Expected a question")
            return
        }
        viewer.cancel()
        await viewer.value
        let response = AgentChatWhy.Result.answer("Full buffer", nextQuestion: "Why was the buffer full?")
        host.finishExplanation(id: id, result: response)
        #expect(await asking.value == response)
        #expect(host.received.count == 2)
        await link.close()
    }

    @Test(arguments: [true, false])
    func whyRequiresHostSupport(available: Bool) async throws {
        let host = Host()
        host.snapshot.supportsWhy = available
        let (link, connection) = try await connect(host)
        guard case .attached(_, let updates) = await connection.open() else {
            Issue.record("Expected an open channel")
            return
        }
        defer { withExtendedLifetime(updates) {} }
        let question = AgentChatWhy(binding: Self.binding, passage: "Result", evidence: [], previous: ["Cause"])
        #expect(await connection.explain(question) == (available ? .answer("Cause") : .unsupported))
        #expect(host.received.count == (available ? 2 : 1))
        await link.close()
    }

    @Test("@spec AGENT-6.309: When a paired viewer reviews a hosted inbox, the application shall exchange inbox requests and responses on the active Chat channel.")
    func inboxReviewsUseTheActiveChatChannel() async throws {
        let host = Host()
        let (link, connection) = try await connect(host)
        guard case .attached(_, let updates) = await connection.open() else {
            Issue.record("Expected an open channel")
            return
        }
        defer { withExtendedLifetime(updates) {} }
        #expect(await connection.teamInbox(.list) == .notes([]))
        #expect(host.received.count == 2)
        await link.close()
    }

    @Test func previewRepliesUseTheActiveChatChannel() async throws {
        let host = Host()
        let (link, connection) = try await connect(host)
        guard case .attached(_, let updates) = await connection.open() else {
            Issue.record("Expected an open channel")
            return
        }
        defer { withExtendedLifetime(updates) {} }
        let request = CloudPreviewRequest.read(id: UUID(), offset: 0)
        #expect(await connection.preview(request) == .chunk(Data([0, 255])))
        #expect(host.received.count == 2)
        await link.close()
    }

    @Test func remoteQuestionCardRequestsOnlyPendingRequests() async throws {
        let host = Host()
        let (link, connection) = try await connect(host, features: .requestsOnly)
        _ = await connection.open()
        #expect(host.received == [.open(worktreePath: "/repo/wt", agentID: "codex-1", features: ["requestsOnly"])])
        await link.close()
    }

    @Test func aRemoteViewerReceivesTheSnapshotAndUpdates() async throws {
        let host = Host()
        host.snapshot.items = [AgentChatItem(id: "i1", turnID: "t1", kind: .agent, text: "Hello", isComplete: true)]
        let (link, connection) = try await connect(host)

        guard case .attached(let snapshot, let updates) = await connection.open() else {
            Issue.record("expected the conversation")
            return
        }
        #expect(snapshot == host.snapshot)
        #expect(host.received == [.open(worktreePath: "/repo/wt", agentID: "codex-1", features: ["terminalDraft", "midTurnSteering", "images", "documents", "why"])])

        let update = AgentChatUpdate(sequence: 1, event: .turnState(.active))
        host.push(update)
        var iterator = updates.makeAsyncIterator()
        #expect(await iterator.next() == update)
        await link.close()
    }

    @Test(arguments: [false, true])
    func imageSubmissionsRequireHostSupport(negotiated: Bool) async throws {
        let host = Host()
        if negotiated { host.snapshot.supportsImages = true }
        let (link, connection) = try await connect(host)
        guard case .attached(_, let updates) = await connection.open() else {
            Issue.record("Expected an open channel")
            return
        }
        defer { withExtendedLifetime(updates) {} }
        let sent = AgentChatSubmission(binding: Self.binding, submissionID: "paste", text: "",
                                       images: [Data(repeating: 1, count: 800_000)])
        #expect(await connection.submit(sent) == (negotiated ? .accepted : .rejected(.unavailable)))
        #expect(host.received.contains(.submit(sent)) == negotiated)
        await link.close()
    }

    @Test(arguments: [false, true])
    func queueActionsRequireHostSupport(negotiated: Bool) async throws {
        let host = Host()
        if negotiated { host.snapshot.queuedMessages = [] }
        let (link, connection) = try await connect(host)
        guard case .attached(_, let updates) = await connection.open() else {
            Issue.record("expected the conversation")
            return
        }
        defer { withExtendedLifetime(updates) {} }

        let binding = Self.binding
        #expect(await connection.editQueued(binding, "edit", "Revised") == negotiated)
        #expect(await connection.promoteQueued(binding, "edit") == negotiated)
        #expect(await connection.cancelQueued(binding, "cancel") == negotiated)
        #expect(await connection.interrupt(binding) == negotiated)
        let actions: [AgentChatClientMessage] = [
            .editQueued(binding: binding, submissionID: "edit", text: "Revised"),
            .promoteQueued(binding: binding, submissionID: "edit"),
            .cancelQueued(binding: binding, submissionID: "cancel"),
            .interrupt(binding: binding),
        ]
        #expect(Array(host.received.dropFirst()) == (negotiated ? actions : []))
        await link.close()
    }

    @Test(arguments: [true, false], [true, false])
    func deltaResumeKeepsThePreviousCapabilities(negotiated: Bool, pipelined: Bool) async throws {
        let host = Host()
        host.requirePipelinedOpen = pipelined
        host.snapshot.sessionToken = "same-session"
        host.resumeSequence = 5
        let (link, connection) = try await connect(host)
        let cursor = AgentChatResumeCursor(
            binding: Self.binding, sinceSequence: 4, sessionToken: "same-session",
            supportsSteering: negotiated, supportsImages: negotiated, supportsDocuments: negotiated, supportsWhy: negotiated
        )
        guard case .resumed(_, 5, _, let updates, _) = await connection.openResuming(cursor) else {
            Issue.record("expected a delta resume")
            await link.close()
            return
        }
        defer { withExtendedLifetime(updates) {} }
        #expect(await connection.cancelQueued(Self.binding, "q") == negotiated)
        #expect(host.received.contains(.cancelQueued(binding: Self.binding, submissionID: "q")) == negotiated)
        let image = AgentChatSubmission(binding: Self.binding, submissionID: "paste", text: "", images: [Data([1])])
        #expect(await connection.submit(image) == (negotiated ? .accepted : .rejected(.unavailable)))
        let document = AgentChatSubmission(binding: Self.binding, submissionID: "doc", text: "",
                                           documents: [.init(name: "report.pdf", data: Data([1]))])
        #expect(await connection.submit(document) == (negotiated ? .accepted : .rejected(.unavailable)))
        let question = AgentChatWhy(binding: Self.binding, passage: "Result", evidence: [], previous: [])
        #expect(await connection.explain(question) == (negotiated ? .answer("Result") : .unsupported))
        #expect(host.received.contains(.submit(document)) == negotiated)
        await link.close()
    }

    @Test func cancellingAnInFlightQueueEditRetiresTheChannel() async throws {
        let host = Host()
        host.snapshot.queuedMessages = []
        host.holdQueueReplies = true
        let (link, connection) = try await connect(host)
        guard case .attached(_, let updates) = await connection.open() else {
            Issue.record("expected a conversation")
            await link.close()
            return
        }
        defer { withExtendedLifetime(updates) {} }
        let action = Task { await connection.editQueued(Self.binding, "q", "revised") }
        let message = AgentChatClientMessage.editQueued(binding: Self.binding, submissionID: "q", text: "revised")
        for _ in 0..<200 where !host.received.contains(message) { try await Task.sleep(for: .milliseconds(5)) }
        #expect(host.received.contains(message))
        action.cancel()
        #expect(await action.value == false)
        #expect(await connection.interrupt(Self.binding) == false)
        #expect(!host.received.contains(.interrupt(binding: Self.binding)))
        await link.close()
    }

    @Test("@spec AGENT-6.182: When the user sends a slash command from an agent tab's Chat view on Mac or GrafttyMobile, the application shall deliver the draft's exact command text and arguments to that tab's bound session.")
    func aRemoteSubmissionReturnsTheHostsResult() async throws {
        let host = Host()
        let (link, connection) = try await connect(host)
        // The channel lives for as long as its feed is held.
        guard case .attached(_, let updates) = await connection.open() else {
            Issue.record("expected the conversation")
            return
        }
        defer { withExtendedLifetime(updates) {} }

        let sent = submission("/review the last commit")
        #expect(await connection.submit(sent) == .accepted)
        #expect(host.received.last == .submit(sent))

        host.result = .rejected(.notController)
        #expect(await connection.submit(submission("again", id: "s2")) == .rejected(.notController))

        #expect(await connection.answer(Self.binding, "r1", .accept))
        #expect(host.received.last == .answer(binding: Self.binding, requestID: "r1", decision: .accept))
        await link.close()
    }

    @Test func finalAcknowledgementPrecedesPeerClose() async throws {
        let host = Host()
        host.closesAfterReply = true
        let (link, connection) = try await connect(host)
        guard case .attached(_, let updates) = await connection.open() else {
            Issue.record("Expected an attached conversation")
            await link.close()
            return
        }
        #expect(await connection.submit(submission("hello")) == .accepted)
        var iterator = updates.makeAsyncIterator()
        #expect(await iterator.next() == nil)
        await link.close()
    }

    @Test func aLostAcknowledgmentIsReportedAsUncertain() async throws {
        let host = Host()
        host.dropsOnSubmit = true
        let (link, connection) = try await connect(host)

        // Nothing is open yet, so nothing can have been sent.
        #expect(await connection.submit(submission("early")) == .rejected(.unavailable))

        guard case .attached(_, let updates) = await connection.open() else {
            Issue.record("expected the conversation")
            return
        }
        #expect(await connection.submit(submission("hello")) == .uncertain)

        // The feed ends with the channel, and later sends are refused.
        var iterator = updates.makeAsyncIterator()
        #expect(await iterator.next() == nil)
        #expect(await connection.submit(submission("later", id: "s2")) == .rejected(.unavailable))
        #expect(await connection.answer(Self.binding, "r1", .accept) == false)
        await link.close()
    }

    @Test func aHostThatCannotServeChatExplainsWhy() async throws {
        let host = Host()
        host.refusesSubsystem = true
        let (link, connection) = try await connect(host)
        guard case .unavailable(let reason) = await connection.open() else {
            Issue.record("expected Chat to be unavailable")
            return
        }
        #expect(reason == "Chat is not available from the host that runs this agent. The terminal is still available.")
        #expect(host.received.isEmpty)

        host.refusesSubsystem = false
        host.unavailable = "Chat is not available for this agent yet. Use Terminal."
        guard case .unavailable(let hostReason) = await connection.open() else {
            Issue.record("expected the host's reason")
            return
        }
        #expect(hostReason == "Chat is not available for this agent yet. Use Terminal.")
        await link.close()
    }

    @Test func reopeningReplacesTheEarlierChannel() async throws {
        let host = Host()
        let (link, connection) = try await connect(host)
        guard case .attached(_, let first) = await connection.open(),
              case .attached(_, let second) = await connection.open() else {
            Issue.record("expected the conversation twice")
            return
        }
        defer { withExtendedLifetime(second) {} }
        var iterator = first.makeAsyncIterator()
        #expect(await iterator.next() == nil)
        #expect(await connection.submit(submission("hello")) == .accepted)
        await link.close()
    }

    @Test("@spec AGENT-6.278: When a burst of remote Chat updates briefly outpaces rendering, the client shall preserve their order without disconnecting or growing the update buffer.")
    func burstWhileTheReaderIsBusy() async throws {
        let host = Host()
        let (link, connection) = try await connect(host)
        guard case .attached(_, let updates) = await connection.open() else {
            Issue.record("Expected a live feed")
            await link.close()
            return
        }
        for sequence in 1...16 {
            host.push(.init(sequence: sequence, event: .turnState(.active)))
        }
        // Leave the consumer idle across a few display frames.
        try await Task.sleep(for: .milliseconds(50))
        var iterator = updates.makeAsyncIterator()
        var received: [Int] = []
        while received.count < 16, let update = await iterator.next() {
            received.append(update.sequence)
        }
        #expect(received == Array(1...16))
        #expect(await connection.submit(submission("next")) == .accepted)
        await link.close()
    }

    @Test func aConversationWhoseEarlierPageNeverCameHasToBeOpenedAgain() async throws {
        let host = Host()
        host.conversation = .init(view: .init(), cursor: .init(binding: Self.binding, sequence: 0, token: "k"), earlier: "k")
        let link = try await InMemorySSHLink.make(serverChild: { try host.install($0) })
        let clock = ManualReplyDeadline()
        let client = ConversationClient.remote(worktreePath: "/repo/wt", agentID: "codex-1") {
            AgentChatChannelClient(parentChannel: link.client, parentHandler: link.clientHandler,
                                   subsystemReplyTimeout: .seconds(30), deadline: clock.deadline)
        }
        guard case .attached(_, let updates) = await client.open(nil) else {
            Issue.record("Expected the conversation")
            return
        }
        async let page = client.earlier("k")
        while host.received.count < 2 { await Task.yield() }
        await clock.waitUntilArmed()
        clock.fire()
        #expect(await page == nil)
        // The host counts the page as held, so it would also send changes to rows that never came.
        host.push(.init(sequence: 1, change: .init(removed: ["u"])))
        var iterator = updates.makeAsyncIterator()
        #expect(await iterator.next() == nil)
        await link.close()
    }

    @Test func aFeedNobodyReadsClosesItsChannel() async throws {
        let host = Host()
        let (link, connection) = try await connect(host)
        guard case .attached = await connection.open() else {
            Issue.record("expected the conversation")
            return
        }
        // The feed was dropped, so the viewer has gone and nothing is sent.
        #expect(await connection.submit(submission("hello")) == .rejected(.unavailable))
        #expect(host.received.count == 1)
        await link.close()
    }

    @Test("@spec REMOTE-36.24: When opening chat v2, the viewer shall send its read-only open request with subsystem selection and retain the first live update even if the snapshot arrives immediately.")
    func pipelinesOpenAndRetainsEarlyUpdate() async throws {
        let host = Host()
        host.requirePipelinedOpen = true
        let link = try await InMemorySSHLink.make(serverChild: { try host.install($0) })
        let client = AgentChatChannelClient(parentChannel: link.client, parentHandler: link.clientHandler)
        let resume = AgentChatResumeCursor(binding: Self.binding, sinceSequence: 12, sessionToken: "resume-token")
        let feed = await client.open(worktreePath: "/repo/wt", agentID: "codex-1", resume: resume)
        if case .attached(let snapshot, let updates) = feed {
            #expect(snapshot == host.snapshot)
            var iterator = updates.makeAsyncIterator()
            #expect(await iterator.next() == .init(sequence: 1, event: .turnState(.active)))
        } else {
            Issue.record("The host awaited the opening frame before acknowledging chat v2")
        }
        #expect(host.received == [.open(worktreePath: "/repo/wt", agentID: "codex-1",
                                        features: ["terminalDraft", "midTurnSteering", "images", "documents", "why"],
                                        sinceSequence: 12,
                                        binding: Self.binding, sessionToken: "resume-token")])
        client.close()
        await link.close()
    }

    @Test("@spec REMOTE-36.29: While receiving chat replies, the viewer shall queue a bounded number of bytes and frames for ordered decoding off the SSH event loop and drain accepted frames before a peer close.")
    func boundsAndDrainsFramesInOrder() async {
        let inbox = ChatFrameInbox(maximumBytes: 4, maximumFrames: 2)
        #expect(inbox.enqueue(Data([1, 2])))
        #expect(!inbox.enqueue(Data([3, 4, 5])))
        #expect(inbox.enqueue(Data([3])))
        #expect(!inbox.enqueue(Data([4])))
        inbox.finish()
        var received = [Data]()
        await inbox.drain { received.append($0) }
        #expect(received == [Data([1, 2]), Data([3])])
        #expect(!inbox.enqueue(Data([5])))
    }
}
