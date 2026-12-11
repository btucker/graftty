import Foundation
import GrafttyProtocol
import NIOConcurrencyHelpers
import NIOCore
import NIOSSH

/// Bounded typed RPCs on the authenticated Chrome subsystem.
/// Negotiates `chrome-tabs-v3@graftty.dev` (compressed + binary JPEG responses +
/// server-pushed binary JPEG frames), falling back to `chrome-tabs-v2@graftty.dev`
/// and `chrome-tabs-v1@graftty.dev` for older hosts.
///
/// Any desynchronising event — a timeout, a failed write, a malformed or
/// unsolicited RPC response, or a cancelled caller — closes the channel.
public final class ChromeTabChannelClient: @unchecked Sendable {
    public enum ClientError: Error, Sendable { case channelClosed, busy, timedOut, unsupported }

    private let parentChannel: Channel
    private let parentHandler: NIOSSHHandler
    private let timeout: Duration
    private let preferV3: @Sendable () -> Bool
    private let preferV2: @Sendable () -> Bool
    private let onV3Outcome: (@Sendable (Bool) -> Void)?
    private let onV2Outcome: (@Sendable (Bool) -> Void)?
    private let lock = NIOLock()
    private var activeRPC: SubsystemRPCChannel<ChromeTabRequest, ChromeTabResponse>?
    private var activePushChannel: SubsystemChannel?
    private var pendingPushWaiter: SSHReplyWaiter<ChromeTabResponse>?
    private var pushedContinuation: AsyncStream<ChromeTabFrame>.Continuation?
    private var pushedStream: AsyncStream<ChromeTabFrame>?
    private var closed = false

    public var pushedFrames: AsyncStream<ChromeTabFrame>? {
        lock.withLock { pushedStream }
    }

    public convenience init(parentChannel: Channel, parentHandler: NIOSSHHandler, timeout: Duration = .seconds(30)) {
        self.init(
            parentChannel: parentChannel,
            parentHandler: parentHandler,
            timeout: timeout,
            preferV3: { true },
            preferV2: { true },
            onV3Outcome: nil,
            onV2Outcome: nil
        )
    }

    init(
        parentChannel: Channel,
        parentHandler: NIOSSHHandler,
        timeout: Duration = .seconds(30),
        preferV3: @escaping @Sendable () -> Bool,
        preferV2: @escaping @Sendable () -> Bool,
        onV3Outcome: (@Sendable (Bool) -> Void)?,
        onV2Outcome: (@Sendable (Bool) -> Void)?
    ) {
        self.parentChannel = parentChannel
        self.parentHandler = parentHandler
        self.timeout = timeout
        self.preferV3 = preferV3
        self.preferV2 = preferV2
        self.onV3Outcome = onV3Outcome
        self.onV2Outcome = onV2Outcome
    }

    private func makeRPC(subsystem: String, compressed: Bool) -> SubsystemRPCChannel<ChromeTabRequest, ChromeTabResponse> {
        SubsystemRPCChannel(
            parentChannel: parentChannel,
            parentHandler: parentHandler,
            subsystem: subsystem,
            maximumBufferSize: ChromeTabRequest.maximumResponseBytes + 16,
            compressed: compressed,
            maxDecompressedBytes: ChromeTabRequest.maximumResponseBytes,
            reply: .acknowledged(timeout: timeout),
            policy: .init(
                deadline: .after(timeout),
                closesOnDesync: true,
                strictFrames: true,
                closesOnCancellation: true
            ),
            errors: SubsystemErrors(
                closed: ClientError.channelClosed,
                rejected: ClientError.unsupported,
                timedOut: ClientError.timedOut
            ),
            busy: ClientError.busy,
            decode: { try ChromeTabResponse.decodeAuto($0) }
        )
    }

    private func makePushChannel() -> SubsystemChannel {
        SubsystemChannel(
            parentChannel: parentChannel,
            parentHandler: parentHandler,
            subsystem: SSHChannelTypeNames.chromeTabsV3,
            maximumBufferSize: ChromeTabRequest.maximumResponseBytes + 16,
            compressed: true,
            maxDecompressedBytes: ChromeTabRequest.maximumResponseBytes,
            reply: .acknowledged(timeout: timeout),
            errors: SubsystemErrors(
                closed: ClientError.channelClosed,
                rejected: ClientError.unsupported,
                timedOut: ClientError.timedOut
            )
        )
    }

    public func open() async throws {
        // 1. Prefer chrome-tabs-v3 (duplex server-pushed binary JPEG frames).
        if preferV3() {
            let v3 = makePushChannel()
            let (stream, continuation) = AsyncStream<ChromeTabFrame>.makeStream(bufferingPolicy: .bufferingNewest(2))
            let installedV3 = lock.withLock { () -> Bool in
                guard !closed else { return false }
                activePushChannel = v3
                pushedStream = stream
                pushedContinuation = continuation
                return true
            }
            guard installedV3 else {
                continuation.finish()
                throw ClientError.channelClosed
            }
            do {
                try await v3.open(
                    onFrame: { [weak self] bytes in self?.receivePushChannelFrame(bytes) },
                    onError: { [weak self] _ in
                        guard let self else { return }
                        if self.lock.withLock({ self.activePushChannel === v3 }) { self.close() }
                    },
                    onClose: { [weak self] in
                        guard let self else { return }
                        if self.lock.withLock({ self.activePushChannel === v3 }) { self.pushChannelClosed() }
                    }
                )
                onV3Outcome?(true)
                return
            } catch ClientError.unsupported {
                onV3Outcome?(false)
                lock.withLock {
                    if activePushChannel === v3 {
                        activePushChannel = nil
                        pushedStream = nil
                        pushedContinuation = nil
                    }
                }
                continuation.finish()
                v3.close()
            } catch {
                lock.withLock {
                    if activePushChannel === v3 {
                        activePushChannel = nil
                        pushedStream = nil
                        pushedContinuation = nil
                    }
                }
                continuation.finish()
                v3.close()
                throw error
            }
        }

        try Task.checkCancellation()
        // 2. Fall back to chrome-tabs-v2 (compressed binary JPEG RPC).
        if preferV2() {
            let v2 = makeRPC(subsystem: SSHChannelTypeNames.chromeTabsV2, compressed: true)
            guard lock.withLock({ guard !closed else { return false }; activeRPC = v2; return true }) else {
                throw ClientError.channelClosed
            }
            do {
                try await v2.open()
                onV2Outcome?(true)
                return
            } catch ClientError.unsupported {
                onV2Outcome?(false)
                v2.close()
            } catch {
                v2.close()
                throw error
            }
        }
        try Task.checkCancellation()
        // 3. Fall back to chrome-tabs-v1 (uncompressed JSON RPC).
        let v1 = makeRPC(subsystem: SSHChannelTypeNames.chromeTabs, compressed: false)
        guard lock.withLock({ guard !closed else { return false }; activeRPC = v1; return true }) else {
            throw ClientError.channelClosed
        }
        do {
            try await v1.open()
        } catch {
            v1.close()
            throw error
        }
    }

    public func send(_ request: ChromeTabRequest) async throws -> ChromeTabResponse {
        let body = try JSONEncoder.shared.encode(request)
        guard body.count <= ChromeTabRequest.maximumRequestBytes else { throw ClientError.channelClosed }
        if let rpc = lock.withLock({ closed ? nil : activeRPC }) {
            return try await rpc.send(encoded: body)
        }
        let waiter = SSHReplyWaiter<ChromeTabResponse>()
        let channel: Channel = try lock.withLock {
            guard !closed, let ch = activePushChannel?.channel else {
                throw ClientError.channelClosed
            }
            guard pendingPushWaiter == nil else {
                throw ClientError.busy
            }
            pendingPushWaiter = waiter
            return ch
        }
        defer {
            lock.withLock {
                if pendingPushWaiter === waiter { pendingPushWaiter = nil }
            }
        }
        let deadline = ReplyDeadline.after(timeout)
        return try await waiter.wait(
            scheduleTimeout: deadline.schedule,
            timeoutError: ClientError.timedOut,
            onAbort: { [weak self] in self?.close() },
            start: { [weak self] in
                channel.writeAndFlush(channel.allocator.buffer(bytes: body)).whenComplete { [weak self] result in
                    if case .failure(let error) = result {
                        self?.close()
                        waiter.finish(.failure(error))
                    }
                }
            }
        )
    }

    private func receivePushChannelFrame(_ bytes: Data) {
        guard let wire = try? ChromeTabWireMessage.decodeAuto(bytes) else {
            close()
            return
        }
        switch wire {
        case .pushedFrame(let frame):
            lock.withLock { pushedContinuation }?.yield(frame)
        case .response(let response):
            let waiter = lock.withLock { () -> SSHReplyWaiter<ChromeTabResponse>? in
                defer { pendingPushWaiter = nil }
                return pendingPushWaiter
            }
            if let waiter {
                waiter.finish(.success(response))
            } else {
                close()
            }
        }
    }

    private func pushChannelClosed() {
        let (waiter, continuation) = lock.withLock {
            defer {
                pendingPushWaiter = nil
                pushedContinuation = nil
            }
            return (pendingPushWaiter, pushedContinuation)
        }
        waiter?.finish(.failure(ClientError.channelClosed))
        continuation?.finish()
    }

    public func close() {
        let (rpc, pushChannel) = lock.withLock { () -> (SubsystemRPCChannel<ChromeTabRequest, ChromeTabResponse>?, SubsystemChannel?) in
            closed = true
            defer {
                activeRPC = nil
                activePushChannel = nil
            }
            return (activeRPC, activePushChannel)
        }
        rpc?.close()
        pushChannel?.close()
        pushChannelClosed()
    }
}
