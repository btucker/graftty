import Foundation
import GrafttyProtocol
import NIOCore

/// Serves Chat for one agent tab to one paired viewer. The first frame names
/// the tab. The handler answers with the conversation so far, then every later
/// change in order, and relays the viewer's submissions and answers.
public final class AgentChatChannelHandler: ChannelInboundHandler, @unchecked Sendable {
    public typealias InboundIn = ByteBuffer
    public typealias OutboundOut = ByteBuffer
    /// Chat for the named tab as seen by this authenticated device.
    /// `features` are what the viewer can decode.
    public typealias Opener = @Sendable (
        RemoteDeviceID, _ worktreePath: String, _ agentID: String, _ features: AgentChatFeatures
    ) async -> AgentChatConnection

    private let deviceID: RemoteDeviceID
    private let opener: Opener
    // These properties are confined to the channel event loop.
    private var connection: AgentChatConnection?
    private var opened = false
    private var features: AgentChatFeatures = []
    private var inactive = false
    private static let maximumPending = 16
    private var tasks: [UUID: Task<Void, Never>] = [:]

    public init(deviceID: RemoteDeviceID, opener: @escaping Opener) {
        self.deviceID = deviceID
        self.opener = opener
    }

    public func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard !inactive else { return }
        guard tasks.count < Self.maximumPending else {
            close(context)
            return
        }
        let bytes = Data(unwrapInboundIn(data).readableBytesView)
        guard bytes.count <= AgentChatClientMessage.maximumEncodedBytes,
              let message = try? JSONDecoder.shared.decode(AgentChatClientMessage.self, from: bytes),
              bytes.count <= message.encodedByteLimit else {
            close(context)
            return
        }
        if case .submit(let submission) = message {
            guard submission.images == nil || features.contains(.images),
                  submission.documents == nil || features.contains(.documents),
                  AgentChatDocument.validationError(submission.documents ?? [], images: submission.images ?? []) == nil,
                  submission.text.utf8.count <= AgentChatClientMessage.maximumTextFrameBytes else { close(context); return }
        }
        let channel = context.channel
        switch message {
        case .open(let worktreePath, let agentID, let names, let sinceSequence, let binding, let sessionToken):
            // One channel serves one tab for its whole life.
            guard !opened else { close(context); return }
            opened = true
            let features = AgentChatFeatures(names: names)
            self.features = features
            let resumeCursor: AgentChatResumeCursor? = if let sinceSequence, let binding {
                AgentChatResumeCursor(binding: binding, sinceSequence: sinceSequence, sessionToken: sessionToken)
            } else {
                nil
            }
            run(on: channel) { [self, opener, deviceID] in
                let connection = await opener(deviceID, worktreePath, agentID, features)
                switch await connection.openResuming(resumeCursor) {
                case .unavailable(let reason):
                    await send(.unavailable(reason: reason), on: channel)
                case .attached(let snapshot, let updates):
                    await adopt(connection, on: channel)
                    guard await send(.snapshot(snapshot), on: channel) else { return }
                    await follow(updates, hasEnded: snapshot.endedReason != nil, on: channel)
                case .resumed(let resumedBinding, let resumedSequence, let missed, let updates, let token):
                    await adopt(connection, on: channel)
                    guard await send(
                        .resumed(binding: resumedBinding, sequence: resumedSequence, updates: missed, sessionToken: token),
                        on: channel
                    ) else { return }
                    await follow(updates, hasEnded: missed.contains { $0.endsConversation }, on: channel)
                }
            }
        case .teamInbox(let id, let request):
            let connection = connection
            run(on: channel) { [self] in
                let response = await connection?.teamInbox(request) ?? .unavailable
                await send(.teamInbox(id: id, response: response), on: channel)
            }
        case .preview(let id, let request):
            let connection = connection
            run(on: channel) { [self] in
                let response = await connection?.preview(request) ?? .unavailable
                await send(.preview(id: id, response: response), on: channel)
            }
        case .explain(let id, let question):
            guard features.contains(.why) else { close(context); return }
            let connection = connection
            run(on: channel) { [self] in
                let result = await connection?.explain(question) ?? .unavailable
                await send(.explanation(id: id, result: result), on: channel)
            }
        case .submit(let submission):
            let connection = connection
            run(on: channel) { [self] in
                let result = await connection?.submit(submission) ?? .rejected(.unavailable)
                await send(.submitted(submissionID: submission.submissionID, result: result), on: channel)
            }
        case .answer(let binding, let requestID, let decision):
            let connection = connection
            run(on: channel) { [self] in
                let accepted = await connection?.answer(binding, requestID, decision) ?? false
                await send(.answered(requestID: requestID, accepted: accepted), on: channel)
            }
        case .cancelQueued(let binding, let submissionID):
            queueAction(submissionID, on: context) { await $0.cancelQueued(binding, submissionID) }
        case .promoteQueued(let binding, let submissionID):
            queueAction(submissionID, on: context) { await $0.promoteQueued(binding, submissionID) }
        case .editQueued(let binding, let submissionID, let text):
            queueAction(submissionID, on: context) { await $0.editQueued(binding, submissionID, text) }
        case .conversation:
            // No host serves the conversation yet, so no viewer can have attached to it.
            close(context)
        case .interrupt(let binding):
            guard features.contains(.midTurnSteering) else { close(context); return }
            let connection = connection
            run(on: channel) { [self] in
                let accepted = await connection?.interrupt(binding) ?? false
                await send(.interrupted(accepted: accepted), on: channel)
            }
        }
    }

    public func errorCaught(context: ChannelHandlerContext, error: Error) { close(context) }

    private func close(_ context: ChannelHandlerContext) {
        inactive = true
        context.close(promise: nil)
    }

    public func channelInactive(context: ChannelHandlerContext) {
        inactive = true
        tasks.values.forEach { $0.cancel() }
        tasks = [:]
        connection = nil
        context.fireChannelInactive()
    }

    private func queueAction(
        _ submissionID: String, on context: ChannelHandlerContext,
        action: @escaping @Sendable (AgentChatConnection) async -> Bool
    ) {
        guard features.contains(.midTurnSteering) else { close(context); return }
        let channel = context.channel
        let connection = connection
        run(on: channel) { [self] in
            let accepted = if let connection { await action(connection) } else { false }
            await send(.queueUpdated(submissionID: submissionID, accepted: accepted), on: channel)
        }
    }

    /// Starts work that ends with the channel. Runs on the event loop.
    private func run(on channel: Channel, _ work: @escaping @Sendable () async -> Void) {
        let id = UUID()
        tasks[id] = Task { [self] in
            await work()
            channel.eventLoop.execute { [self] in tasks[id] = nil }
        }
    }

    private func adopt(_ connection: AgentChatConnection, on channel: Channel) async {
        try? await channel.eventLoop.submit { [self] in
            if !inactive { self.connection = connection }
        }.get()
    }

    /// Sends each update as it comes. Updates that stop before the conversation
    /// ends mean the link to the agent's host is gone, so the viewer has to
    /// attach again (WEB-12.12). A finished conversation keeps its channel.
    private func follow(_ updates: AsyncStream<AgentChatUpdate>, hasEnded: Bool, on channel: Channel) async {
        var hasEnded = hasEnded
        for await update in updates {
            guard !Task.isCancelled, await send(.update(update), on: channel) else { return }
            if update.endsConversation { hasEnded = true }
        }
        if !hasEnded { channel.close(promise: nil) }
    }

    /// Writes one frame and waits for it, so a slow viewer slows its own feed.
    @discardableResult
    private func send(_ message: AgentChatServerMessage, on channel: Channel) async -> Bool {
        guard let body = try? JSONEncoder.shared.encode(message) else { return false }
        do {
            try await channel.eventLoop.flatSubmit { [self] () -> EventLoopFuture<Void> in
                guard !inactive, features.allows(message) else {
                    return channel.eventLoop.makeFailedFuture(ChannelError.ioOnClosedChannel)
                }
                return channel.writeAndFlush(channel.allocator.buffer(bytes: body))
            }.get()
            return true
        } catch {
            channel.close(promise: nil)
            return false
        }
    }
}

private extension AgentChatUpdate {
    var endsConversation: Bool { if case .ended = event { true } else { false } }
}
