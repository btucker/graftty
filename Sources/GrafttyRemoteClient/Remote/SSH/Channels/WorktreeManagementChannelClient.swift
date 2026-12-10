import Foundation
import GrafttyProtocol
import NIOConcurrencyHelpers
import NIOCore
import NIOSSH

/// Client for the authenticated worktree-management subsystem.
///
/// A response timeout or failed write closes the channel: the wire has no
/// request IDs, so a late reply must never answer a later request.
public final class WorktreeManagementChannelClient: @unchecked Sendable {
    public enum ClientError: Error, Sendable {
        case openFailed(any Error)
        case channelClosed
        case subsystemRejected
        case busy
        case timedOut
    }

    private let rpc: SubsystemRPCChannel<WorktreeManagementRequest, WorktreeManagementResponse>

    public convenience init(
        parentChannel: Channel,
        parentHandler: NIOSSHHandler,
        subsystemReplyTimeout: TimeAmount = .seconds(30),
        responseTimeout: TimeAmount = .seconds(30)
    ) {
        self.init(
            parentChannel: parentChannel,
            parentHandler: parentHandler,
            subsystemReplyTimeout: .nanoseconds(subsystemReplyTimeout.nanoseconds),
            responseDeadline: .after(.nanoseconds(responseTimeout.nanoseconds))
        )
    }

    init(
        parentChannel: Channel,
        parentHandler: NIOSSHHandler,
        subsystemReplyTimeout: Duration,
        responseDeadline: ReplyDeadline
    ) {
        rpc = SubsystemRPCChannel(
            parentChannel: parentChannel,
            parentHandler: parentHandler,
            subsystem: SSHChannelTypeNames.worktreeManagement,
            maximumBufferSize: WorktreeManagementV2ChannelClient.maximumEnvelopeBytes + 4,
            reply: .acknowledged(timeout: subsystemReplyTimeout),
            policy: .init(
                deadline: responseDeadline,
                closesOnDesync: true,
                strictFrames: false,
                closesOnCancellation: false
            ),
            errors: SubsystemErrors(
                closed: ClientError.channelClosed,
                rejected: ClientError.subsystemRejected,
                timedOut: ClientError.timedOut
            ),
            busy: ClientError.busy,
            decode: { try JSONDecoder.shared.decode(WorktreeManagementResponse.self, from: $0) }
        )
    }

    public func open() async throws {
        do {
            try await rpc.open()
        } catch {
            throw ClientError.openFailed(error)
        }
    }

    public func send(
        _ request: WorktreeManagementRequest
    ) async throws -> WorktreeManagementResponse {
        if let deadline = Self.customTimeout(for: request) {
            return try await rpc.send(request, deadline: .after(deadline))
        }
        return try await rpc.send(request)
    }

    public func close() {
        rpc.close()
    }

    static func customTimeout(for request: WorktreeManagementRequest) -> Duration? {
        // The clone and selected native installers each have their own host-side timeout.
        if case .setupProject(let setup) = request {
            return .seconds(660 + 450 * setup.agents.count)
        }
        if case .projectSetup(let action) = request {
            switch action {
            case .export, .check, .clone, .finish, .claudeProfile, .exportEnvironment, .installEnvironment:
                return .seconds(660 + 450 * TeamHookRuntime.allCases.count)
            case .conversations:
                // Git, native history validation and writer handoff can each outlast a normal RPC round trip.
                return .seconds(660)
            default: break
            }
        }
        return nil
    }
}

/// Compressed, request-ID multiplexed client for `worktree-management-v2@graftty.dev`.
/// Shares one long-lived SSH child channel across concurrent icon, preview, and
/// management RPCs (1 RTT per call instead of 3 RTTs per call).
public final class WorktreeManagementV2ChannelClient: @unchecked Sendable {
    public typealias ClientError = WorktreeManagementChannelClient.ClientError
    fileprivate static let maximumEnvelopeBytes = 8 << 20

    private let channel: SubsystemChannel
    private let defaultTimeout: Duration
    private let lock = NIOLock()
    private var session: TeamRPCSession?
    private let inbound = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingOldest(256))
    private var inboundBytes = 0
    var isClosed: Bool { channel.isClosed }

    public init(
        parentChannel: Channel,
        parentHandler: NIOSSHHandler,
        subsystemReplyTimeout: Duration = .seconds(30),
        responseTimeout: Duration = .seconds(30)
    ) {
        self.defaultTimeout = responseTimeout
        self.channel = SubsystemChannel(
            parentChannel: parentChannel,
            parentHandler: parentHandler,
            subsystem: SSHChannelTypeNames.worktreeManagementV2,
            maximumBufferSize: Self.maximumEnvelopeBytes + 16,
            compressed: true,
            maxDecompressedBytes: Self.maximumEnvelopeBytes,
            closeParentOnOpenTimeout: false,
            reply: .acknowledged(timeout: subsystemReplyTimeout),
            errors: SubsystemErrors(
                closed: ClientError.channelClosed,
                rejected: ClientError.subsystemRejected,
                timedOut: ClientError.timedOut
            )
        )
    }

    public func open() async throws {
        let session = TeamRPCSession(
            handler: { _ in Data() },
            writer: { [weak self] bytes in
                guard let child = self?.channel.channel, child.isActive else { throw ClientError.channelClosed }
                try await child.writeAndFlush(child.allocator.buffer(bytes: bytes)).get()
            },
            responseTimeout: defaultTimeout,
            binaryEncoding: true,
            maximumEnvelopeBytes: Self.maximumEnvelopeBytes,
            onClose: { [weak self] in self?.channel.close() }
        )
        try lock.withLock {
            guard self.session == nil, !channel.isClosed else { throw ClientError.channelClosed }
            self.session = session
        }
        Task { [frames = inbound.stream, weak self] in
            for await frame in frames {
                guard let self, lock.withLock({ self.session === session }) else { break }
                await session.receive(frame)
                lock.withLock { self.inboundBytes -= frame.count }
            }
        }
        do {
            try await channel.open(
                onFrame: { [weak self] in self?.receive($0) },
                onError: { [weak self] _ in self?.close() },
                onClose: { [weak self] in self?.close() }
            )
        } catch {
            close()
            throw ClientError.openFailed(error)
        }
    }

    public func send(_ request: WorktreeManagementRequest) async throws -> WorktreeManagementResponse {
        guard let session = lock.withLock({ self.session }), !channel.isClosed else {
            throw ClientError.channelClosed
        }
        let body = try JSONEncoder.shared.encode(request)
        let timeout = WorktreeManagementChannelClient.customTimeout(for: request) ?? defaultTimeout
        do {
            let reply = try await session.send(body, timeout: timeout)
            return try JSONDecoder.shared.decode(WorktreeManagementResponse.self, from: reply)
        } catch TeamRPCSession.SessionError.timedOut {
            throw ClientError.timedOut
        } catch TeamRPCSession.SessionError.channelClosed {
            throw ClientError.channelClosed
        } catch TeamRPCSession.SessionError.overloaded {
            throw ClientError.busy
        }
    }

    deinit { inbound.continuation.finish() }

    private func receive(_ frame: Data) {
        let admitted = lock.withLock {
            guard session != nil, frame.count <= (32 << 20) - inboundBytes else { return false }
            guard case .enqueued = inbound.continuation.yield(frame) else { return false }
            inboundBytes += frame.count
            return true
        }
        if !admitted { close() }
    }

    public func close() {
        inbound.continuation.finish()
        channel.close()
        let session = lock.withLock { () -> TeamRPCSession? in
            defer { self.session = nil }
            return self.session
        }
        if let session { Task { await session.close() } }
    }
}

public protocol WorktreeManagementChannelDriver: Sendable {
    func open() async throws
    func send(
        _ request: WorktreeManagementRequest
    ) async throws -> WorktreeManagementResponse
    func close()
}

extension WorktreeManagementChannelClient: WorktreeManagementChannelDriver {}
extension WorktreeManagementV2ChannelClient: WorktreeManagementChannelDriver {}
