import Foundation
import GrafttyProtocol
import NIOConcurrencyHelpers
import NIOCore
import NIOSSH

/// Each candidate has one consumer so decoding a large snapshot cannot
/// block sibling SSH channels. Count the frame being decoded in the budget.
struct ChatFrameInbox: Sendable {
    private let maximumBytes: Int
    private let bufferedBytes = NIOLockedValueBox(0)
    private let frames: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation

    init(maximumBytes: Int, maximumFrames: Int) {
        self.maximumBytes = maximumBytes
        (frames, continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingOldest(maximumFrames))
    }

    func enqueue(_ data: Data) -> Bool {
        bufferedBytes.withLockedValue { bytes in
            guard data.count <= maximumBytes - bytes,
                  case .enqueued = continuation.yield(data) else { return false }
            bytes += data.count
            return true
        }
    }

    func finish() { continuation.finish() }

    func drain(_ receive: (Data) async -> Void) async {
        for await frame in frames {
            await receive(frame)
            bufferedBytes.withLockedValue { $0 -= frame.count }
        }
    }
}

/// One paired viewer's Chat channel for one agent tab. The host answers the
/// opening frame with the conversation so far and then streams every change.
/// Replies to submissions and answers carry the ID they answer, so they can
/// interleave with that stream.
public final class AgentChatChannelClient: @unchecked Sendable {
    static let unsupported = "Chat is not available from the host that runs this agent. The terminal is still available."
    static let unreachable = "Chat could not reach the host that runs this agent. The terminal is still available."

    // Snapshots and resume replies can contain hundreds of conversation rows.
    private static let maximumResponseBytes = WireCompression.defaultMaximumOutputBytes
    private static let maximumUpdateBytes = 8 << 20

    private enum ClientError: Error { case closed, rejected, timedOut }

    private let parentChannel: Channel
    private let parentHandler: NIOSSHHandler
    private let subsystemReplyTimeout: Duration
    private let deadline: ReplyDeadline
    private let preferV2: @Sendable () -> Bool
    private let onV2Outcome: (@Sendable (Bool) -> Void)?
    private let lock = NIOLock()
    private var activeChannel: SubsystemChannel?
    private var closed = false
    private var pending: [String: SSHReplyWaiter<AgentChatServerMessage>] = [:]
    private var supportsSteering = false
    private var viewerLeft = false
    private var supportsWhy = false
    private var supportsImages = false
    private var supportsDocuments = false
    private var updates: AsyncStream<AgentChatUpdate>.Continuation?

    public convenience init(parentChannel: Channel, parentHandler: NIOSSHHandler, timeout: Duration = .seconds(30)) {
        self.init(parentChannel: parentChannel, parentHandler: parentHandler,
                  subsystemReplyTimeout: timeout, deadline: .after(timeout))
    }

    init(
        parentChannel: Channel,
        parentHandler: NIOSSHHandler,
        timeout: Duration = .seconds(30),
        preferV2: @escaping @Sendable () -> Bool,
        onV2Outcome: (@Sendable (Bool) -> Void)?
    ) {
        self.parentChannel = parentChannel
        self.parentHandler = parentHandler
        self.subsystemReplyTimeout = timeout
        self.deadline = .after(timeout)
        self.preferV2 = preferV2
        self.onV2Outcome = onV2Outcome
    }

    init(parentChannel: Channel, parentHandler: NIOSSHHandler, subsystemReplyTimeout: Duration, deadline: ReplyDeadline) {
        self.parentChannel = parentChannel
        self.parentHandler = parentHandler
        self.subsystemReplyTimeout = subsystemReplyTimeout
        self.deadline = deadline
        self.preferV2 = { true }
        self.onV2Outcome = nil
    }

    private func makeChannel(subsystem: String, compressed: Bool, initialFrame: Data?) -> SubsystemChannel {
        SubsystemChannel(
            parentChannel: parentChannel,
            parentHandler: parentHandler,
            subsystem: subsystem,
            maximumBufferSize: Self.maximumResponseBytes + 16,
            compressed: compressed,
            maxDecompressedBytes: Self.maximumResponseBytes,
            // A failed open must not take the whole link down with it.
            closeParentOnOpenTimeout: false,
            reply: .acknowledged(timeout: subsystemReplyTimeout, initialFrame: initialFrame),
            errors: SubsystemErrors(
                closed: ClientError.closed, rejected: ClientError.rejected, timedOut: ClientError.timedOut
            )
        )
    }

    /// Attaches to the tab's conversation. Negotiates `agent-chat-v2` (compressed)
    /// and falls back transparently to `agent-chat-v1` on older hosts. When `resume`
    /// is supplied, sends `sinceSequence` + `binding` so compatible hosts replay only
    /// missed updates; older hosts ignore those fields and return a full snapshot.
    public func open(
        worktreePath: String,
        agentID: String,
        features: AgentChatFeatures = .fullChat,
        resume: AgentChatResumeCursor? = nil
    ) async -> AgentChatFeed {
        let message = AgentChatClientMessage.open(
            worktreePath: worktreePath,
            agentID: agentID,
            features: features.names,
            sinceSequence: resume?.sinceSequence,
            binding: resume?.binding,
            sessionToken: resume?.sessionToken
        )
        do {
            if preferV2() {
                do {
                    let feed = try await openChannel(message, compressed: true, resume: resume)
                    onV2Outcome?(true)
                    return feed
                } catch ClientError.rejected {
                    onV2Outcome?(false)
                }
            }
            return try await openChannel(message, compressed: false, resume: resume)
        } catch ClientError.rejected {
            return .unavailable(Self.unsupported)
        } catch {
            return .unavailable(Self.unreachable)
        }
    }

    private func openChannel(
        _ message: AgentChatClientMessage, compressed: Bool, resume: AgentChatResumeCursor?
    ) async throws -> AgentChatFeed {
        let body = try JSONEncoder.shared.encode(message)
        guard body.count <= message.encodedByteLimit else { throw ClientError.closed }
        let subsystem = compressed ? SSHChannelTypeNames.agentChatV2 : SSHChannelTypeNames.agentChat
        let candidate = makeChannel(subsystem: subsystem, compressed: compressed, initialFrame: compressed ? body : nil)
        // The snapshot and live events can arrive before open() resumes.
        // Install both destinations first, scoped to this candidate.
        let waiter = SSHReplyWaiter<AgentChatServerMessage>()
        let (stream, continuation) = AsyncStream<AgentChatUpdate>.makeStream(bufferingPolicy: .bufferingOldest(8))
        try lock.withLock {
            guard !closed, activeChannel == nil else { throw ClientError.closed }
            activeChannel = candidate
            pending["open"] = waiter
            updates = continuation
        }
        let inbox = ChatFrameInbox(maximumBytes: Self.maximumResponseBytes + Self.maximumUpdateBytes, maximumFrames: 64)
        do {
            try await candidate.open(
                onFrame: { bytes in
                    if !inbox.enqueue(bytes) {
                        inbox.finish()
                        candidate.close()
                    }
                },
                onError: { _ in inbox.finish() },
                onClose: { inbox.finish() }
            )
            // A refused candidate must never terminate the fallback stream.
            continuation.onTermination = { [weak self] _ in self?.endViewing() }
            // Drain only the accepted candidate. Even a close in the same
            // network read as the final reply must follow that reply.
            Task { [self] in
                await inbox.drain { await receive($0, from: candidate) }
                channelClosed(for: candidate)
            }
            let reply = try await waiter.wait(
                scheduleTimeout: deadline.schedule,
                timeoutError: ClientError.timedOut,
                onAbort: { candidate.close() },
                start: {
                    guard !compressed, let child = candidate.channel else { return }
                    child.writeAndFlush(child.allocator.buffer(bytes: body)).whenFailure { waiter.finish(.failure($0)) }
                }
            )
            switch reply {
            case .snapshot(let snapshot):
                lock.withLock {
                    supportsSteering = snapshot.queuedMessages != nil
                    supportsWhy = snapshot.supportsWhy == true
                    supportsImages = snapshot.supportsImages == true
                    supportsDocuments = snapshot.supportsDocuments == true
                }
                return .attached(snapshot, stream)
            case .resumed(let binding, let sequence, let missed, let token):
                // A delta reply omits the capabilities from the original snapshot.
                lock.withLock {
                    supportsSteering = resume?.supportsSteering == true
                    supportsWhy = resume?.supportsWhy == true
                    supportsImages = resume?.supportsImages == true
                    supportsDocuments = resume?.supportsDocuments == true
                }
                return .resumed(binding, sequence: sequence, missed, stream, sessionToken: token)
            case .unavailable(let reason):
                close()
                return .unavailable(reason)
            default:
                throw ClientError.closed
            }
        } catch {
            inbox.finish()
            channelClosed(for: candidate)
            candidate.close()
            throw error
        }
    }

    public func submit(_ submission: AgentChatSubmission) async -> AgentChatSubmissionResult {
        if submission.documents != nil, !lock.withLock({ supportsDocuments }) { return .rejected(.unavailable) }
        if submission.images != nil, !lock.withLock({ supportsImages }) { return .rejected(.unavailable) }
        if submission.mode != nil, !lock.withLock({ supportsSteering }) { return .rejected(.unavailable) }
        // Once the frame is written the host may act on it, whatever happens
        // to its reply.
        let written = NIOLockedValueBox(false)
        let reply = try? await request("submit:\(submission.submissionID)", .submit(submission), onWritten: {
            written.withLockedValue { $0 = true }
        })
        if case .submitted(_, let result) = reply { return result }
        return written.withLockedValue { $0 } ? .uncertain : .rejected(.unavailable)
    }

    public func answer(binding: AgentChatBinding, requestID: String, decision: AgentChatDecision) async -> Bool {
        let reply = try? await request(
            "answer:\(requestID)", .answer(binding: binding, requestID: requestID, decision: decision)
        )
        if case .answered(_, let accepted) = reply { return accepted }
        return false
    }

    public func cancelQueued(binding: AgentChatBinding, submissionID: String) async -> Bool {
        await updateQueue(submissionID, .cancelQueued(binding: binding, submissionID: submissionID))
    }

    public func promoteQueued(binding: AgentChatBinding, submissionID: String) async -> Bool {
        await updateQueue(submissionID, .promoteQueued(binding: binding, submissionID: submissionID))
    }

    public func editQueued(binding: AgentChatBinding, submissionID: String, text: String) async -> Bool {
        await updateQueue(submissionID, .editQueued(binding: binding, submissionID: submissionID, text: text))
    }

    private func updateQueue(_ submissionID: String, _ message: AgentChatClientMessage) async -> Bool {
        let reply = await steeringRequest("queue:\(submissionID)", message)
        if case .queueUpdated(_, let accepted) = reply { return accepted }
        return false
    }

    public func interrupt(binding: AgentChatBinding) async -> Bool {
        let reply = await steeringRequest("interrupt", .interrupt(binding: binding))
        if case .interrupted(let accepted) = reply { return accepted }
        return false
    }

    private func steeringRequest(_ key: String, _ message: AgentChatClientMessage) async -> AgentChatServerMessage? {
        guard lock.withLock({ supportsSteering }) else { return nil }
        // These acknowledgments reuse the item ID (or a single interrupt key).
        // Retire the channel before another action can consume an abandoned reply.
        return try? await request(key, message, onAbort: { [weak self] in self?.close() })
    }

    fileprivate func teamInbox(_ action: CloudTeamRequest) async -> CloudTeamResponse {
        let id = UUID()
        guard case .teamInbox(_, let result) = try? await request(
            "team:\(id)", .teamInbox(id: id, request: action), timeout: .after(.seconds(90))
        ) else { return .unavailable }
        return result
    }

    fileprivate func preview(_ action: CloudPreviewRequest) async -> CloudPreviewResponse {
        let id = UUID()
        let timeout: Duration
        switch action {
        case .prepare: timeout = CloudPreviewRequest.prepareTimeout + .seconds(10)
        case .read: timeout = .seconds(120)
        }
        guard case .preview(_, let result) = try? await request(
            "preview:\(id)", .preview(id: id, request: action), timeout: .after(timeout)
        ) else { return .unavailable }
        return result
    }

    fileprivate func explain(_ question: AgentChatWhy) async -> AgentChatWhy.Result {
        guard lock.withLock({ supportsWhy }) else { return .unsupported }
        defer { closeIfFinishedViewing() }
        let id = UUID()
        guard case .explanation(_, let result) = try? await request(
            "why:\(id)", .explain(id: id, question: question), timeout: .after(.seconds(150))
        ) else { return .unavailable }
        return result
    }

    /// Dismissing Why to approve the CLI in Terminal must not cancel its
    /// reply. The last pending explanation releases this channel on return
    /// or timeout. An actual transport failure still closes it immediately.
    fileprivate func endViewing() {
        let stream = lock.withLock {
            viewerLeft = true
            defer { updates = nil }
            return updates
        }
        stream?.finish()
        closeIfFinishedViewing()
    }

    private func closeIfFinishedViewing() {
        if lock.withLock({ viewerLeft && !pending.keys.contains(where: { $0.hasPrefix("why:") }) }) {
            close()
        }
    }

    public func close() {
        let channel = lock.withLock {
            closed = true
            return activeChannel
        }
        if let channel {
            channelClosed(for: channel)
            channel.close()
        }
    }

    /// Sends one message and waits for the reply filed under `key`.
    private func request(
        _ key: String, _ message: AgentChatClientMessage, timeout: ReplyDeadline? = nil,
        onAbort: @escaping @Sendable () -> Void = {},
        onWritten: @escaping @Sendable () -> Void = {}
    ) async throws -> AgentChatServerMessage {
        let body = try JSONEncoder.shared.encode(message)
        guard body.count <= message.encodedByteLimit else { throw ClientError.closed }
        let waiter = SSHReplyWaiter<AgentChatServerMessage>()
        let child = try lock.withLock {
            guard !closed, !viewerLeft, pending[key] == nil, let child = activeChannel?.channel else { throw ClientError.closed }
            pending[key] = waiter
            return child
        }
        defer { lock.withLock { if pending[key] === waiter { pending[key] = nil } } }
        return try await waiter.wait(
            scheduleTimeout: (timeout ?? deadline).schedule,
            timeoutError: ClientError.timedOut,
            onAbort: onAbort,
            start: {
                child.writeAndFlush(child.allocator.buffer(bytes: body)).whenComplete { result in
                    switch result {
                    case .success: onWritten()
                    case .failure(let error): waiter.finish(.failure(error))
                    }
                }
            }
        )
    }

    private func receive(_ bytes: Data, from channel: SubsystemChannel) async {
        guard lock.withLock({ activeChannel === channel }) else { return }
        guard let message = try? JSONDecoder.shared.decode(AgentChatServerMessage.self, from: bytes) else {
            close()
            return
        }
        let key: String
        switch message {
        case .update(let update):
            guard bytes.count <= Self.maximumUpdateBytes else {
                close()
                return
            }
            guard let stream = lock.withLock({ updates }) else { return }
            // bufferingOldest rejects the incoming update when full. Retain it
            // in this channel’s ordered decoder while the UI catches up. The
            // byte-bounded inbox still limits incoming frames during the wait.
            var delay = 4
            while case .dropped = stream.yield(update) {
                guard delay <= 128 else {
                    close()
                    return
                }
                do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
                delay *= 2
            }
            return
        case .snapshot, .resumed, .unavailable: key = "open"
        case .submitted(let submissionID, _): key = "submit:\(submissionID)"
        case .answered(let requestID, _): key = "answer:\(requestID)"
        case .queueUpdated(let submissionID, _): key = "queue:\(submissionID)"
        case .teamInbox(let id, _): key = "team:\(id)"
        case .preview(let id, _): key = "preview:\(id)"
        case .explanation(let id, _): key = "why:\(id)"
        case .interrupted: key = "interrupt"
        case .conversation: return
        }
        lock.withLock { pending.removeValue(forKey: key) }?.finish(.success(message))
    }

    private func channelClosed(for channel: SubsystemChannel) {
        var waiters = [SSHReplyWaiter<AgentChatServerMessage>]()
        let continuation = lock.withLock { () -> AsyncStream<AgentChatUpdate>.Continuation? in
            guard activeChannel === channel else { return nil }
            activeChannel = nil
            waiters = Array(pending.values)
            pending = [:]
            defer { updates = nil }
            return updates
        }
        waiters.forEach { $0.finish(.failure(ClientError.closed)) }
        continuation?.finish()
    }
}

extension AgentChatConnection {
    /// Chat for one tab through whichever link `link` returns when the view
    /// opens. Sends and answers stay on the channel that open made.
    public static func following(
        worktreePath: String, agentID: String,
        features: AgentChatFeatures = .fullChat,
        link: @escaping @Sendable () async -> (any RemoteHostLink)?
    ) -> AgentChatConnection {
        remote(worktreePath: worktreePath, agentID: agentID, features: features) {
            guard let link = await link() as? any AgentChatHostLink else { throw ChannelError.ioOnClosedChannel }
            return try await link.makeAgentChatClient()
        }
    }

    /// Chat for one tab over a paired link. Each `open` uses a fresh channel
    /// from `makeClient`, replacing the one before it.
    public static func remote(
        worktreePath: String, agentID: String,
        features: AgentChatFeatures = .fullChat,
        makeClient: @escaping @Sendable () async throws -> AgentChatChannelClient
    ) -> AgentChatConnection {
        let current = NIOLockedValueBox<AgentChatChannelClient?>(nil)
        return AgentChatConnection(
            teamInbox: { action in
                await current.withLockedValue { $0 }?.teamInbox(action) ?? .unavailable
            },
            preview: { action in
                await current.withLockedValue { $0 }?.preview(action) ?? .unavailable
            },
            openResuming: { resume in
                guard let client = try? await makeClient() else {
                    return .unavailable(AgentChatChannelClient.unreachable)
                }
                current.withLockedValue { earlier in
                    defer { earlier = client }
                    return earlier
                }?.endViewing()
                return await client.open(worktreePath: worktreePath, agentID: agentID, features: features, resume: resume)
            },
            submit: { submission in
                await current.withLockedValue { $0 }?.submit(submission) ?? .rejected(.unavailable)
            },
            answer: { binding, requestID, decision in
                await current.withLockedValue { $0 }?.answer(
                    binding: binding, requestID: requestID, decision: decision
                ) ?? false
            },
            cancelQueued: { binding, id in
                await current.withLockedValue { $0 }?.cancelQueued(binding: binding, submissionID: id) ?? false
            },
            promoteQueued: { binding, id in
                await current.withLockedValue { $0 }?.promoteQueued(binding: binding, submissionID: id) ?? false
            },
            editQueued: { binding, id, text in
                await current.withLockedValue { $0 }?.editQueued(binding: binding, submissionID: id, text: text) ?? false
            },
            explain: { question in
                await current.withLockedValue { $0 }?.explain(question) ?? .unavailable
            },
            interrupt: { binding in
                await current.withLockedValue { $0 }?.interrupt(binding: binding) ?? false
            }
        )
    }
}
