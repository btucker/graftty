import Foundation
import GrafttyProtocol
import NIOConcurrencyHelpers
import NIOCore
import NIOSSH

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
    private var supportsImages = false
    private var supportsWhy = false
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

    private func makeChannel(subsystem: String, compressed: Bool) -> SubsystemChannel {
        SubsystemChannel(
            parentChannel: parentChannel,
            parentHandler: parentHandler,
            subsystem: subsystem,
            maximumBufferSize: Self.maximumResponseBytes + 16,
            compressed: compressed,
            maxDecompressedBytes: Self.maximumResponseBytes,
            // A failed open must not take the whole link down with it.
            closeParentOnOpenTimeout: false,
            reply: .acknowledged(timeout: subsystemReplyTimeout),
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
        resume: AgentChatResumeCursor? = nil
    ) async -> AgentChatFeed {
        var openedV2 = false
        if preferV2() {
            do {
                try await openChannel(subsystem: SSHChannelTypeNames.agentChatV2, compressed: true)
                onV2Outcome?(true)
                openedV2 = true
            } catch ClientError.rejected {
                onV2Outcome?(false)
            } catch {
                return .unavailable(Self.unreachable)
            }
        }
        if !openedV2 {
            do {
                try await openChannel(subsystem: SSHChannelTypeNames.agentChat, compressed: false)
            } catch ClientError.rejected {
                return .unavailable(Self.unsupported)
            } catch {
                return .unavailable(Self.unreachable)
            }
        }
        let (stream, continuation) = AsyncStream<AgentChatUpdate>.makeStream(bufferingPolicy: .bufferingOldest(8))
        let accepted = lock.withLock { () -> Bool in
            guard !closed, activeChannel != nil else { return false }
            updates = continuation
            return true
        }
        guard accepted else {
            continuation.finish()
            return .unavailable(Self.unreachable)
        }
        continuation.onTermination = { [weak self] _ in self?.close() }
        let reply = try? await request("open", .open(
            worktreePath: worktreePath,
            agentID: agentID,
            features: AgentChatFeatures([.terminalDraft, .midTurnSteering, .images, .why]).names,
            sinceSequence: resume?.sinceSequence,
            binding: resume?.binding,
            sessionToken: resume?.sessionToken
        ))
        switch reply {
        case .snapshot(let snapshot):
            lock.withLock {
                supportsSteering = snapshot.queuedMessages != nil
                supportsImages = snapshot.supportsImages == true
                supportsWhy = snapshot.supportsWhy == true
            }
            return .attached(snapshot, stream)
        case .resumed(let binding, let sequence, let missed, let token):
            lock.withLock {
                supportsSteering = resume?.supportsSteering == true
                supportsImages = resume?.supportsImages == true
                supportsWhy = resume?.supportsWhy == true
            }
            return .resumed(binding, sequence: sequence, missed, stream, sessionToken: token)
        case .unavailable(let reason):
            close()
            return .unavailable(reason)
        default:
            close()
            return .unavailable(Self.unreachable)
        }
    }

    private func openChannel(subsystem: String, compressed: Bool) async throws {
        let candidate = makeChannel(subsystem: subsystem, compressed: compressed)
        guard lock.withLock({ guard !closed else { return false }; activeChannel = candidate; return true }) else {
            throw ClientError.closed
        }
        do {
            try await candidate.open(
                onFrame: { [self] bytes in receive(bytes) },
                onError: { [weak self] _ in
                    guard let self else { return }
                    if self.lock.withLock({ self.activeChannel === candidate }) { self.close() }
                },
                onClose: { [weak self] in
                    guard let self else { return }
                    if self.lock.withLock({ self.activeChannel === candidate }) { self.channelClosed() }
                }
            )
        } catch {
            // Clear activeChannel before closing so a rejected V2 candidate's
            // onClose callback cannot tear down the subsequent V1 fallback.
            lock.withLock {
                if activeChannel === candidate { activeChannel = nil }
            }
            candidate.close()
            throw error
        }
    }

    public func submit(_ submission: AgentChatSubmission) async -> AgentChatSubmissionResult {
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

    fileprivate func explain(_ question: AgentChatWhy) async -> AgentChatWhy.Result {
        guard lock.withLock({ supportsWhy }) else { return .unsupported }
        let id = UUID()
        guard case .explanation(_, let result) = try? await request(
            "why:\(id)", .explain(id: id, question: question), timeout: .after(.seconds(150))
        ) else { return .unavailable }
        return result
    }

    public func close() {
        let channel = lock.withLock { () -> SubsystemChannel? in
            closed = true
            defer { activeChannel = nil }
            return activeChannel
        }
        channel?.close()
        channelClosed()
    }

    /// Sends one message and waits for the reply filed under `key`.
    private func request(
        _ key: String, _ message: AgentChatClientMessage, timeout: ReplyDeadline? = nil,
        onAbort: @escaping @Sendable () -> Void = {},
        onWritten: @escaping @Sendable () -> Void = {}
    ) async throws -> AgentChatServerMessage {
        let body = try JSONEncoder.shared.encode(message)
        guard body.count <= message.encodedByteLimit,
              let child = lock.withLock({ activeChannel?.channel }) else {
            throw ClientError.closed
        }
        let waiter = SSHReplyWaiter<AgentChatServerMessage>()
        let registered = lock.withLock {
            guard pending[key] == nil else { return false }
            pending[key] = waiter
            return true
        }
        guard registered else { throw ClientError.closed }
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

    private func receive(_ bytes: Data) {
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
            if case .dropped = lock.withLock({ updates })?.yield(update) {
                close()
            }
            return
        case .snapshot, .resumed, .unavailable: key = "open"
        case .submitted(let submissionID, _): key = "submit:\(submissionID)"
        case .answered(let requestID, _): key = "answer:\(requestID)"
        case .queueUpdated(let submissionID, _): key = "queue:\(submissionID)"
        case .explanation(let id, _): key = "why:\(id)"
        case .interrupted: key = "interrupt"
        }
        lock.withLock { pending.removeValue(forKey: key) }?.finish(.success(message))
    }

    private func channelClosed() {
        let (waiters, continuation) = lock.withLock {
            defer { pending = [:]; updates = nil }
            return (Array(pending.values), updates)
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
        link: @escaping @Sendable () async -> (any RemoteHostLink)?
    ) -> AgentChatConnection {
        remote(worktreePath: worktreePath, agentID: agentID) {
            guard let link = await link() as? any AgentChatHostLink else { throw ChannelError.ioOnClosedChannel }
            return try await link.makeAgentChatClient()
        }
    }

    /// Chat for one tab over a paired link. Each `open` uses a fresh channel
    /// from `makeClient`, replacing the one before it.
    public static func remote(
        worktreePath: String, agentID: String,
        makeClient: @escaping @Sendable () async throws -> AgentChatChannelClient
    ) -> AgentChatConnection {
        let current = NIOLockedValueBox<AgentChatChannelClient?>(nil)
        return AgentChatConnection(
            openResuming: { resume in
                guard let client = try? await makeClient() else {
                    return .unavailable(AgentChatChannelClient.unreachable)
                }
                current.withLockedValue { earlier in
                    defer { earlier = client }
                    return earlier
                }?.close()
                return await client.open(worktreePath: worktreePath, agentID: agentID, resume: resume)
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
