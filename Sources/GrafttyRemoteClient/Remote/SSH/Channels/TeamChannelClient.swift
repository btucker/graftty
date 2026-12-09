import Foundation
import GrafttyProtocol
import NIOConcurrencyHelpers
import NIOCore
import NIOSSH

/// One duplex RPC session on an already authenticated SSH connection.
/// Team, MCP, and Git control negotiate their compressed binary v2 subsystem
/// when `preferredV2Subsystem` is configured, falling back to v1 on older hosts.
public final class TeamChannelClient: @unchecked Sendable {
    public enum ClientError: Error, Sendable {
        case channelClosed, subsystemRejected, timedOut, alreadyOpened
    }

    private let subsystemName: String
    private let preferredV2Subsystem: String?
    private let parentChannel: Channel
    private let parentHandler: NIOSSHHandler
    private let handler: TeamRPCSession.Handler
    private let onClose: @Sendable () async -> Void
    private let openTimeout: Duration
    private let lock = NIOLock()
    private var childChannel: Channel?
    private var session: TeamRPCSession?
    private var activeWaiter: SSHSubsystemReplyWaiter?
    private var opened = false
    private var established = false
    private var closed = false

    public init(
        parentChannel: Channel,
        parentHandler: NIOSSHHandler,
        subsystemName: String = SSHChannelTypeNames.team,
        preferredV2Subsystem: String? = nil,
        handler: @escaping TeamRPCSession.Handler,
        onClose: @escaping @Sendable () async -> Void = {},
        openTimeout: Duration = .seconds(30)
    ) {
        self.subsystemName = subsystemName
        self.preferredV2Subsystem = preferredV2Subsystem
        self.parentChannel = parentChannel
        self.parentHandler = parentHandler
        self.handler = handler
        self.onClose = onClose
        self.openTimeout = openTimeout
    }

    public func open() async throws {
        try lock.withLock {
            guard !closed else { throw ClientError.channelClosed }
            guard !opened else { throw ClientError.alreadyOpened }
            opened = true
        }
        if let v2 = preferredV2Subsystem {
            do {
                try await openAttempt(subsystem: v2, compressed: true, binaryEncoding: true)
                return
            } catch ClientError.subsystemRejected {
                try Task.checkCancellation()
            } catch {
                close()
                throw error
            }
        }
        do {
            try await openAttempt(subsystem: subsystemName, compressed: false, binaryEncoding: false)
        } catch {
            close()
            throw error
        }
    }

    private func openAttempt(subsystem: String, compressed: Bool, binaryEncoding: Bool) async throws {
        let waiter = SSHSubsystemReplyWaiter()
        try lock.withLock {
            guard !closed else { throw ClientError.channelClosed }
            activeWaiter = waiter
        }
        do {
            try await waiter.wait(
                timeout: openTimeout,
                timeoutError: ClientError.timedOut,
                onAbort: { [weak self] in self?.close() },
                start: { [weak self] in
                    self?.startOpening(subsystem: subsystem, compressed: compressed, binaryEncoding: binaryEncoding, waiter: waiter)
                }
            )
            let ok = lock.withLock { () -> Bool in
                guard !closed, let child = childChannel, child.isActive else { return false }
                if activeWaiter === waiter { activeWaiter = nil }
                established = true
                return true
            }
            guard ok else { throw ClientError.channelClosed }
        } catch ClientError.subsystemRejected {
            // Reset channel/session for clean fallback to v1 without marking the client closed.
            let stale = lock.withLock { () -> (Channel?, TeamRPCSession?) in
                let pair = (childChannel, session)
                childChannel = nil
                session = nil
                if activeWaiter === waiter { activeWaiter = nil }
                return pair
            }
            stale.0?.close(promise: nil)
            if let staleSession = stale.1 { await staleSession.close() }
            throw ClientError.subsystemRejected
        }
    }

    private func startOpening(subsystem: String, compressed: Bool, binaryEncoding: Bool, waiter: SSHSubsystemReplyWaiter) {
        makeChildChannel(
            parentChannel: parentChannel,
            parentHandler: parentHandler
        ) { [weak self] child, _ in
            guard let self else { return child.eventLoop.makeFailedFuture(ClientError.channelClosed) }
            return child.eventLoop.makeCompletedFuture {
                let accepted = self.lock.withLock {
                    guard !self.closed else { return false }
                    self.childChannel = child
                    return true
                }
                guard accepted else { throw ClientError.channelClosed }
                child.closeFuture.whenComplete { [weak self] _ in
                    guard let self else { return }
                    // Ignore closeFuture while openAttempt still owns negotiation
                    // so a rejected V2 candidate cannot tear down the V1 fallback.
                    let shouldClose = self.lock.withLock { self.established && self.childChannel === child }
                    if shouldClose { self.close() }
                }
                try installSubsystemPipeline(
                    on: child,
                    maximumBufferSize: TeamRPCSession.maximumEnvelopeBytes + (compressed ? 16 : 0),
                    compressed: compressed,
                    maxDecompressedBytes: TeamRPCSession.maximumEnvelopeBytes,
                    relay: FrameRelay(
                        onFrame: { [weak self] in self?.receive($0) },
                        onError: { [weak self] _ in
                            guard let self else { return }
                            let isEstablished = self.lock.withLock { self.established && self.childChannel === child }
                            if isEstablished { self.close() }
                        }
                    ),
                    ack: SubsystemAckRelay(
                        waiter: waiter,
                        rejected: ClientError.subsystemRejected,
                        closed: ClientError.channelClosed
                    )
                )
            }
        }.whenComplete { [weak self] result in
            switch result {
            case .success(let child):
                guard let self else {
                    child.close(promise: nil)
                    return
                }
                self.requestSubsystem(subsystem, binaryEncoding: binaryEncoding, on: child, waiter: waiter)
            case .failure(let error): waiter.finish(.failure(error))
            }
        }
    }

    private func requestSubsystem(_ subsystem: String, binaryEncoding: Bool, on child: Channel, waiter: SSHSubsystemReplyWaiter) {
        let session = TeamRPCSession(handler: handler, writer: { [weak child] bytes in
            guard let child, child.isActive else { throw ClientError.channelClosed }
            try await child.writeAndFlush(child.allocator.buffer(bytes: bytes)).get()
        }, binaryEncoding: binaryEncoding, onClose: { [weak child] in
            child?.close(promise: nil)
        })
        let accepted = lock.withLock {
            guard !closed, childChannel === child else { return false }
            self.session = session
            return true
        }
        guard accepted else {
            Task { await session.close() }
            child.close(promise: nil)
            return
        }
        child.triggerUserOutboundEvent(SSHChannelRequestEvent.SubsystemRequest(subsystem: subsystem, wantReply: true))
            .whenFailure { waiter.finish(.failure($0)) }
    }

    public func send(_ payload: Data) async throws -> Data {
        guard let session = lock.withLock({ closed ? nil : session }) else { throw ClientError.channelClosed }
        return try await session.send(payload)
    }

    public func close() {
        let state = lock.withLock { () -> (Channel?, TeamRPCSession?, SSHSubsystemReplyWaiter?)? in
            guard !closed else { return nil }
            closed = true
            let state = (childChannel, session, activeWaiter)
            childChannel = nil
            session = nil
            activeWaiter = nil
            return state
        }
        guard let state else { return }
        state.2?.finish(.failure(ClientError.channelClosed))
        state.0?.close(promise: nil)
        Task { [onClose] in
            await state.1?.close()
            await onClose()
        }
    }

    private func receive(_ bytes: Data) {
        guard let session = lock.withLock({ session }) else { return }
        Task { await session.receive(bytes) }
    }
}
