import Foundation
import GrafttyProtocol
import NIOCore
import NIOConcurrencyHelpers
import NIOSSH

/// Client-side endpoint for the `panes-state@graftty.dev` (v1/v2/v2z) and
/// `panes-state-v3@graftty.dev` SSH channels.
///
/// On v1/v2/v2z, the host streams `.snapshot` (and `.resources`/`.pong` on v2z).
/// On v3, this client sends `.hello(lastRevision:directDeviceIDs:)` on open
/// (and again whenever direct peers change), reconstructs full snapshots from
/// `.delta` frames against its revision state or `resumeSeed`, and recovers
/// transparently from `.resyncRequired` or `baseRevision` mismatches.
public final class PanesStateChannelClient: @unchecked Sendable {
    public enum ClientError: Error, Sendable {
        case openFailed(any Error)
        case channelClosed
        case subsystemRejected
        case timedOut
    }

    public typealias OnSnapshot = @Sendable ([WorktreePanes]) async -> Void
    public typealias OnResources = @Sendable (HostResourceSnapshot) async -> Void
    public typealias OnClosed = @Sendable (String) async -> Void

    private static let encodedPing: Data = (try? JSONEncoder.shared.encode(PanesStateMessage.ping)) ?? Data(#"{"type":"ping"}"#.utf8)
    private static let maximumFrameBytes = 8 << 20
    /// Bound on consecutive mismatched `.delta` frames tolerated while awaiting
    /// a resync `.snapshot` so in-flight deltas never kill a healthy channel,
    /// while a broken server that never sends `.snapshot` still fails cleanly.
    private static let maxInFlightDeltasDuringResync = 16

    private let channel: SubsystemChannel?
    private let parentChannel: Channel
    private let parentHandler: NIOSSHHandler
    private let subsystemName: String
    private let requestReply: Bool
    private let subsystemReplyTimeout: TimeAmount
    private let childOpenTimeout: Duration
    private let onSubsystemOutcome: (@Sendable (Bool) -> Void)?
    private let compressed: Bool
    private let isV3: Bool
    public var supportsKeepalive: Bool { compressed }

    private enum V3ChannelState {
        case idle
        case opening
        case open(Channel)
        case closed
    }

    private let lock = NIOLock()
    private var v3ChannelState: V3ChannelState = .idle
    private var v3AckWaiter: SSHSubsystemReplyWaiter?
    /// Callbacks are mutable so the construction site can build the
    /// client with placeholders, hand it to its owning store, then
    /// backfill the closures pointing at the store.
    private var navigationSnapshot: SidebarSnapshot?
    public var sidebarSnapshot: SidebarSnapshot? { lock.withLock { navigationSnapshot } }
    private var v3State: PanesStateV3Snapshot?
    private var initialResumeSeed: PanesStateResumeSeed?
    private var currentDirectDeviceIDs: [RemoteDeviceID]
    private var hasSentInitialHello = false
    private var awaitingResyncAfterMismatch = false
    private var ignoredDeltasDuringResync = 0
    public var currentRevision: String? { lock.withLock { v3State?.revision } }

    private var onSnapshot: OnSnapshot
    private var onResources: OnResources
    private var onClosed: OnClosed
    private var pendingPing: SSHReplyWaiter<Void>?
    private var didNotifyClosed = false
    private static let closedReason = "channel-closed"
    public var observedCloseReason: String? { isUnderlyingChannelClosed ? Self.closedReason : nil }
    private let onSidebarSnapshot: @Sendable (SidebarSnapshot?) async -> Void

    /// Serial inbound queue preserving wire order across async actor hops.
    private let inboundContinuation: AsyncStream<Data>.Continuation
    private let inboundStream: AsyncStream<Data>

    /// Serial outbound control queue yielded under `lock` so concurrent
    /// `updateDirectDeviceIDs` and resync `.hello` frames always hit the wire
    /// in strict lock-acquisition order.
    private let controlContinuation: AsyncStream<PanesStateMessage>.Continuation
    private let controlStream: AsyncStream<PanesStateMessage>

    public convenience init(
        parentChannel: Channel,
        parentHandler: NIOSSHHandler,
        subsystemName: String = SSHChannelTypeNames.panesState,
        compressed: Bool = false,
        v3Options: PanesStateV3Options? = nil,
        requestReply: Bool = false,
        subsystemReplyTimeout: TimeAmount = .seconds(30),
        childOpenTimeout: Duration = RemoteLinkDeadlines.childChannelOpen,
        onSnapshot: @escaping OnSnapshot,
        onClosed: @escaping OnClosed,
        onSidebarSnapshot: @escaping @Sendable (SidebarSnapshot?) async -> Void = { _ in },
        onResources: @escaping OnResources = { _ in }
    ) {
        self.init(
            parentChannel: parentChannel,
            parentHandler: parentHandler,
            subsystemName: subsystemName,
            compressed: compressed,
            v3Options: v3Options,
            requestReply: requestReply,
            subsystemReplyTimeout: subsystemReplyTimeout,
            childOpenTimeout: childOpenTimeout,
            onSubsystemOutcome: nil,
            onSnapshot: onSnapshot,
            onClosed: onClosed,
            onSidebarSnapshot: onSidebarSnapshot,
            onResources: onResources
        )
    }

    init(
        parentChannel: Channel,
        parentHandler: NIOSSHHandler,
        subsystemName: String = SSHChannelTypeNames.panesState,
        compressed: Bool = false,
        v3Options: PanesStateV3Options? = nil,
        requestReply: Bool = false,
        subsystemReplyTimeout: TimeAmount = .seconds(30),
        childOpenTimeout: Duration = RemoteLinkDeadlines.childChannelOpen,
        onSubsystemOutcome: (@Sendable (Bool) -> Void)?,
        onSnapshot: @escaping OnSnapshot,
        onClosed: @escaping OnClosed,
        onSidebarSnapshot: @escaping @Sendable (SidebarSnapshot?) async -> Void = { _ in },
        onResources: @escaping OnResources = { _ in }
    ) {
        self.parentChannel = parentChannel
        self.parentHandler = parentHandler
        self.subsystemName = subsystemName
        self.requestReply = requestReply
        self.subsystemReplyTimeout = subsystemReplyTimeout
        self.childOpenTimeout = childOpenTimeout
        self.onSubsystemOutcome = onSubsystemOutcome
        self.isV3 = v3Options != nil || subsystemName == SSHChannelTypeNames.panesStateV3
        self.compressed = compressed || self.isV3
        self.initialResumeSeed = v3Options?.resumeSeed
        self.currentDirectDeviceIDs = Self.normalizedDirectDeviceIDs(v3Options?.directDeviceIDs ?? [])
        self.channel = self.isV3 ? nil : SubsystemChannel(
            parentChannel: parentChannel,
            parentHandler: parentHandler,
            subsystem: subsystemName,
            maximumBufferSize: Self.maximumFrameBytes + 16,
            compressed: self.compressed,
            maxDecompressedBytes: Self.maximumFrameBytes,
            childOpenTimeout: childOpenTimeout,
            closeParentOnOpenTimeout: false,
            reply: requestReply
                ? .acknowledged(timeout: .nanoseconds(subsystemReplyTimeout.nanoseconds))
                : .written(wantReply: false),
            errors: SubsystemErrors(
                closed: ClientError.channelClosed,
                rejected: ClientError.subsystemRejected,
                timedOut: ClientError.timedOut
            )
        )
        self.onSnapshot = onSnapshot
        self.onResources = onResources
        self.onClosed = onClosed
        self.onSidebarSnapshot = onSidebarSnapshot
        (inboundStream, inboundContinuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingOldest(8))
        // Each queued hello carries the latest direct IDs and the sticky resync state.
        (controlStream, controlContinuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    private var activeChildChannel: Channel? {
        if isV3 {
            return lock.withLock {
                if case .open(let child) = v3ChannelState { return child }
                return nil
            }
        }
        return channel?.channel
    }

    private var isUnderlyingChannelClosed: Bool {
        if isV3 {
            return lock.withLock {
                if case .closed = v3ChannelState { return true }
                return false
            }
        }
        return channel?.isClosed ?? true
    }

    public func setCallbacks(
        onSnapshot: @escaping OnSnapshot,
        onClosed: @escaping OnClosed
    ) {
        lock.withLock {
            self.onSnapshot = onSnapshot
            self.onClosed = onClosed
        }
    }

    public func setOnResources(_ onResources: @escaping OnResources) {
        lock.withLock { self.onResources = onResources }
    }

    /// Advertises an updated set of directly-connected peer device IDs on a live
    /// `panes-state-v3` channel so intermediary relays omit or restore those peers.
    public func updateDirectDeviceIDs(_ ids: [RemoteDeviceID]) async {
        guard isV3 else { return }
        let normalized = Self.normalizedDirectDeviceIDs(ids)
        lock.withLock {
            guard !didNotifyClosed, normalized != currentDirectDeviceIDs else { return }
            currentDirectDeviceIDs = normalized
            // If `open()` has not sent the initial `.hello` yet, it will read
            // `currentDirectDeviceIDs` once the subsystem ack completes.
            guard hasSentInitialHello else { return }
            let rev: String? = awaitingResyncAfterMismatch ? nil : (v3State?.revision ?? initialResumeSeed?.revision)
            controlContinuation.yield(.hello(lastRevision: rev, directDeviceIDs: normalized))
        }
    }

    /// Sends a lightweight `.ping` on compressed channels and waits for `.pong`.
    func ping(deadline: ReplyDeadline) async throws {
        guard compressed, let child = activeChildChannel else { throw ClientError.channelClosed }
        let waiter = SSHReplyWaiter<Void>()
        let registered = lock.withLock { () -> Bool in
            guard !didNotifyClosed, pendingPing == nil else { return false }
            pendingPing = waiter
            return true
        }
        guard registered else { throw ClientError.channelClosed }
        defer { lock.withLock { if pendingPing === waiter { pendingPing = nil } } }
        let buffer = child.allocator.buffer(bytes: Self.encodedPing)
        try await waiter.wait(
            scheduleTimeout: deadline.schedule,
            timeoutError: ClientError.timedOut,
            onAbort: { [weak self] in self?.failFeed() },
            start: {
                child.writeAndFlush(buffer).whenFailure { error in
                    waiter.finish(.failure(error))
                }
            }
        )
    }

    /// Opens the SSH child channel. On `panes-state-v3`, pipelines
    /// `.hello(lastRevision:directDeviceIDs:)` on the same event-loop turn as
    /// `SubsystemRequest("panes-state-v3")` to save 1 RTT on every open.
    public func open() async throws {
        if isV3 {
            do {
                try await openV3Pipelined()
            } catch {
                if case ClientError.subsystemRejected = error {
                    onSubsystemOutcome?(false)
                }
                throw ClientError.openFailed(error)
            }
            onSubsystemOutcome?(true)

            // Drain subsequent control frames serially in lock-acquisition order.
            Task { [controlStream, weak self] in
                for await message in controlStream {
                    guard let self, let child = self.activeChildChannel else { return }
                    guard let data = try? JSONEncoder.shared.encode(message) else { continue }
                    let buf = child.allocator.buffer(bytes: data)
                    do {
                        try await child.writeAndFlush(buf).get()
                    } catch {
                        self.failFeed()
                        return
                    }
                }
            }
        } else {
            do {
                guard let channel else { throw ClientError.channelClosed }
                try await channel.open(
                    onFrame: { [weak self] in self?.receiveFrame($0) },
                    onError: { [weak self] _ in self?.failFeed() },
                    onClose: { [self] in handleChildClose() }
                )
                guard !channel.isClosed else { throw ClientError.channelClosed }
            } catch {
                if case ClientError.subsystemRejected = error {
                    onSubsystemOutcome?(false)
                }
                throw ClientError.openFailed(error)
            }
            onSubsystemOutcome?(true)
            controlContinuation.finish()
        }

        Task { [inboundStream, self] in
            for await bytes in inboundStream {
                let onSnapshot = self.lock.withLock { self.onSnapshot }
                guard
                    let message = try? JSONDecoder.shared.decode(PanesStateMessage.self, from: bytes)
                else {
                    self.failFeed()
                    return
                }
                switch message {
                case let .snapshot(worktrees, sidebar, revision):
                    self.lock.withLock {
                        self.navigationSnapshot = sidebar
                        self.initialResumeSeed = nil
                        if let revision {
                            self.v3State = PanesStateV3Snapshot(worktrees: worktrees, sidebar: sidebar, revision: revision)
                        } else if self.isV3 {
                            self.v3State = PanesStateV3Snapshot.make(worktrees: worktrees, sidebar: sidebar)
                        }
                        self.awaitingResyncAfterMismatch = false
                        self.ignoredDeltasDuringResync = 0
                    }
                    await self.onSidebarSnapshot(sidebar)
                    await onSnapshot(worktrees)

                case .delta:
                    enum DeltaOutcome {
                        case applied(PanesStateV3Snapshot)
                        case ignoredDuringResync
                        case fail
                    }
                    let outcome: DeltaOutcome = self.lock.withLock {
                        if self.awaitingResyncAfterMismatch {
                            self.ignoredDeltasDuringResync += 1
                            if self.ignoredDeltasDuringResync > Self.maxInFlightDeltasDuringResync {
                                return .fail
                            }
                            return .ignoredDuringResync
                        }
                        let base: PanesStateV3Snapshot?
                        if let current = self.v3State {
                            base = current
                        } else if let seed = self.initialResumeSeed {
                            base = PanesStateV3Snapshot(
                                worktrees: seed.rows,
                                sidebar: PanesStateV3Snapshot.strippingResources(from: seed.sidebar),
                                revision: seed.revision
                            )
                        } else {
                            base = nil
                        }
                        self.initialResumeSeed = nil
                        if let base, let updated = PanesStateDelta.apply(message, to: base) {
                            self.v3State = updated
                            self.navigationSnapshot = updated.sidebar
                            self.awaitingResyncAfterMismatch = false
                            self.ignoredDeltasDuringResync = 0
                            return .applied(updated)
                        }
                        self.awaitingResyncAfterMismatch = true
                        self.ignoredDeltasDuringResync = 0
                        self.v3State = nil
                        self.controlContinuation.yield(
                            .hello(lastRevision: nil, directDeviceIDs: self.currentDirectDeviceIDs)
                        )
                        return .ignoredDuringResync
                    }
                    switch outcome {
                    case .applied(let updated):
                        await self.onSidebarSnapshot(updated.sidebar)
                        await onSnapshot(updated.worktrees)
                    case .ignoredDuringResync:
                        break
                    case .fail:
                        self.failFeed()
                        return
                    }

                case .resyncRequired:
                    self.lock.withLock {
                        self.v3State = nil
                        self.initialResumeSeed = nil
                    }

                case .resources(let sample):
                    let onResources = self.lock.withLock { () -> OnResources in
                        if var current = self.navigationSnapshot {
                            current.hostResources = sample.isValid ? sample : nil
                            self.navigationSnapshot = current
                        }
                        if let state = self.v3State, var sidebar = state.sidebar {
                            sidebar.hostResources = sample.isValid ? sample : nil
                            self.v3State = PanesStateV3Snapshot(
                                worktrees: state.worktrees,
                                sidebar: sidebar,
                                revision: state.revision
                            )
                        }
                        return self.onResources
                    }
                    await onResources(sample)

                case .pong:
                    self.lock.withLock { () -> SSHReplyWaiter<Void>? in
                        defer { self.pendingPing = nil }
                        return self.pendingPing
                    }?.finish(.success(()))

                case .ping, .hello:
                    break
                }
            }
        }
    }

    private func receiveFrame(_ bytes: Data) {
        if case .dropped = inboundContinuation.yield(bytes) {
            // A missing delta invalidates every later revision on this feed.
            failFeed()
        }
    }

    private func openV3Pipelined() async throws {
        let waiter: SSHSubsystemReplyWaiter? = requestReply ? SSHSubsystemReplyWaiter() : nil
        // Reject repeat open() outside the do/catch so an already-open v3
        // channel stays undisturbed (matching SubsystemChannel.open() / REMOTE-6.5).
        try lock.withLock {
            guard case .idle = v3ChannelState else { throw ClientError.channelClosed }
            v3ChannelState = .opening
            v3AckWaiter = waiter
        }
        do {
            let child = try await openChildChannel(
                parentChannel: parentChannel,
                parentHandler: parentHandler,
                timeout: childOpenTimeout,
                closeParentOnTimeout: false
            ) { [weak self] child, _ in
                child.eventLoop.makeCompletedFuture {
                    try installSubsystemPipeline(
                        on: child,
                        maximumBufferSize: Self.maximumFrameBytes + 16,
                        compressed: true,
                        maxDecompressedBytes: Self.maximumFrameBytes,
                        relay: FrameRelay(
                            onFrame: { [weak self] in self?.receiveFrame($0) },
                            onError: { [weak self] _ in self?.failFeed() }
                        ),
                        ack: waiter.map {
                            SubsystemAckRelay(
                                waiter: $0,
                                rejected: ClientError.subsystemRejected,
                                closed: ClientError.channelClosed
                            )
                        }
                    )
                }
            }
            let accepted = lock.withLock { () -> Bool in
                guard case .opening = v3ChannelState else { return false }
                v3ChannelState = .open(child)
                return true
            }
            guard accepted else {
                child.close(promise: nil)
                throw ClientError.channelClosed
            }
            child.closeFuture.whenComplete { [self] _ in
                _ = markV3Closed()
                handleChildClose()
            }

            let hello = lock.withLock { () -> PanesStateMessage in
                hasSentInitialHello = true
                return PanesStateMessage.hello(
                    lastRevision: initialResumeSeed?.revision,
                    directDeviceIDs: currentDirectDeviceIDs
                )
            }
            let helloData = try JSONEncoder.shared.encode(hello)
            let subsystem = subsystemName

            if let waiter {
                // Pipeline SubsystemRequest + `.hello` in the same event-loop turn (1 RTT).
                // Await subsystem ack BEFORE inspecting writeFuture so an older host
                // rejecting `panes-state-v3` always surfaces `ClientError.subsystemRejected`
                // rather than a racing write error.
                let writeFutureBox = NIOLockedValueBox<EventLoopFuture<Void>?>(nil)
                try await waiter.wait(
                    timeout: .nanoseconds(subsystemReplyTimeout.nanoseconds),
                    timeoutError: ClientError.timedOut,
                    onAbort: { child.close(promise: nil) },
                    start: {
                        let writePromise = child.eventLoop.makePromise(of: Void.self)
                        writeFutureBox.withLockedValue { $0 = writePromise.futureResult }
                        child.eventLoop.execute {
                            child.triggerUserOutboundEvent(
                                SSHChannelRequestEvent.SubsystemRequest(
                                    subsystem: subsystem,
                                    wantReply: true
                                )
                            ).whenFailure { waiter.finish(.failure($0)) }
                            child.writeAndFlush(child.allocator.buffer(bytes: helloData), promise: writePromise)
                        }
                    }
                )
                if let writeFuture = writeFutureBox.withLockedValue({ $0 }) {
                    try await writeFuture.get()
                }
            } else {
                let reqPromise = child.eventLoop.makePromise(of: Void.self)
                let writePromise = child.eventLoop.makePromise(of: Void.self)
                child.eventLoop.execute {
                    child.triggerUserOutboundEvent(
                        SSHChannelRequestEvent.SubsystemRequest(
                            subsystem: subsystem,
                            wantReply: false
                        ),
                        promise: reqPromise
                    )
                    child.writeAndFlush(child.allocator.buffer(bytes: helloData), promise: writePromise)
                }
                try await reqPromise.futureResult.get()
                try await writePromise.futureResult.get()
            }
            guard !isUnderlyingChannelClosed else { throw ClientError.channelClosed }
        } catch {
            closeUnderlyingChannel()
            throw error
        }
    }

    @discardableResult
    private func markV3Closed() -> Channel? {
        let (child, waiter) = lock.withLock { () -> (Channel?, SSHSubsystemReplyWaiter?) in
            var openChild: Channel?
            if case .open(let ch) = v3ChannelState { openChild = ch }
            v3ChannelState = .closed
            let w = v3AckWaiter
            v3AckWaiter = nil
            return (openChild, w)
        }
        waiter?.finish(.failure(ClientError.channelClosed))
        return child
    }

    private func closeUnderlyingChannel() {
        if isV3 {
            markV3Closed()?.close(promise: nil)
        } else {
            channel?.close()
        }
    }

    private static func normalizedDirectDeviceIDs(_ ids: [RemoteDeviceID]) -> [RemoteDeviceID] {
        Array(Set(ids)).sorted { $0.value < $1.value }
    }

    public func close() {
        inboundContinuation.finish()
        controlContinuation.finish()
        closeUnderlyingChannel()
    }

    private func failFeed() {
        close()
        handleChildClose()
    }

    private func handleChildClose() {
        let (onClosed, pingWaiter): (OnClosed?, SSHReplyWaiter<Void>?) = lock.withLock {
            let ping = self.pendingPing
            self.pendingPing = nil
            guard !didNotifyClosed else { return (nil, ping) }
            didNotifyClosed = true
            return (self.onClosed, ping)
        }
        pingWaiter?.finish(.failure(ClientError.channelClosed))
        controlContinuation.finish()
        guard let onClosed else { return }
        inboundContinuation.finish()
        Task { await onClosed(Self.closedReason) }
    }
}
