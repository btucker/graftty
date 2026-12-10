import Foundation
import GrafttyProtocol
import NIOConcurrencyHelpers

/// An unopened panes-state channel whose callbacks the subscription rewires
/// to the store it builds around the channel.
public typealias PanesStateSubscriptionDriver =
    PanesStateChannelDriver & PanesStateCallbacksConfigurable

/// Handshake options supplied to `panes-state-v3@graftty.dev` channels.
public struct PanesStateV3Options: Sendable, Equatable {
    public var resumeSeed: PanesStateResumeSeed?
    public var directDeviceIDs: [RemoteDeviceID]

    public init(
        resumeSeed: PanesStateResumeSeed? = nil,
        directDeviceIDs: [RemoteDeviceID] = []
    ) {
        self.resumeSeed = resumeSeed
        self.directDeviceIDs = directDeviceIDs
    }
}

/// Builds unopened panes-state channels that request a subsystem reply, so a
/// host that predates V3/V2z/V2 can reject it. Both host connection actors conform;
/// tests substitute fakes.
public protocol PanesStateDriverMaking: Sendable {
    func makePanesStateDriver(
        originAware: Bool
    ) async throws -> any PanesStateSubscriptionDriver

    func makePanesStateDriver(
        originAware: Bool,
        compressed: Bool
    ) async throws -> any PanesStateSubscriptionDriver

    func makePanesStateV3Driver(
        options: PanesStateV3Options
    ) async throws -> any PanesStateSubscriptionDriver
}

extension PanesStateDriverMaking {
    public func makePanesStateDriver(
        originAware: Bool,
        compressed: Bool
    ) async throws -> any PanesStateSubscriptionDriver {
        if compressed { throw PanesStateChannelClient.ClientError.subsystemRejected }
        return try await makePanesStateDriver(originAware: originAware)
    }

    public func makePanesStateV3Driver(
        options: PanesStateV3Options
    ) async throws -> any PanesStateSubscriptionDriver {
        throw PanesStateChannelClient.ClientError.subsystemRejected
    }
}

/// The one panes-state subscription path shared by the Mac-to-Mac registry
/// and the mobile coordinator.
public enum PanesStateSubscription {
    public static func open(
        on host: some PanesStateDriverMaking,
        resumeSeed: (@Sendable () async -> PanesStateResumeSeed?)? = nil,
        directDeviceIDs: (@Sendable () async -> [RemoteDeviceID])? = nil,
        onSnapshot: @escaping PanesStateChannelClient.OnSnapshot = { _ in },
        onClosed: @escaping PanesStateChannelClient.OnClosed = { _ in }
    ) async throws -> WorktreePanesStore {
        try await open(
            on: host,
            health: .init(),
            resumeSeed: resumeSeed,
            directDeviceIDs: directDeviceIDs,
            onSnapshot: onSnapshot,
            onClosed: onClosed
        )
    }

    static func open(
        on host: some PanesStateDriverMaking,
        health: PanesStateHealthPolicy,
        resumeSeed: (@Sendable () async -> PanesStateResumeSeed?)? = nil,
        directDeviceIDs: (@Sendable () async -> [RemoteDeviceID])? = nil,
        onSnapshot: @escaping PanesStateChannelClient.OnSnapshot = { _ in },
        onClosed: @escaping PanesStateChannelClient.OnClosed = { _ in }
    ) async throws -> WorktreePanesStore {
        let driver = RenewingPanesStateDriver(health: health) { continuation in
            let seed = await resumeSeed?()
            let directIDs = await directDeviceIDs?() ?? []
            return try await openOnce(
                on: host,
                v3Options: PanesStateV3Options(resumeSeed: seed, directDeviceIDs: directIDs),
                onClosed: { _ in continuation.finish() },
                onFrame: { continuation.yield($0) }
            )
        }
        return try await subscribe(driver: driver, onSnapshot, onClosed)
    }

    /// Returns a subscribed store negotiating `panes-state-v3` → `panes-state-v2z`
    /// → `panes-state-v2` → `panes-state`. `onClosed` only hears closes that follow a
    /// completed open; a close during the open fails the subscription instead,
    /// and the owner hears nothing further from that channel.
    static func openOnce(
        on host: some PanesStateDriverMaking,
        v3Options: PanesStateV3Options = .init(),
        onSnapshot: @escaping PanesStateChannelClient.OnSnapshot = { _ in },
        onClosed: @escaping PanesStateChannelClient.OnClosed = { _ in },
        onFrame: @escaping @Sendable (PanesStateMessage) async -> Void = { _ in }
    ) async throws -> WorktreePanesStore {
        try Task.checkCancellation()
        do {
            let driver = try await host.makePanesStateV3Driver(options: v3Options)
            return try await subscribe(driver: driver, onSnapshot, onClosed, onFrame)
        } catch let error where isSubsystemRejection(error) {
            try Task.checkCancellation()
            do {
                return try await subscribe(host, originAware: true, compressed: true, onSnapshot, onClosed, onFrame)
            } catch let error where isSubsystemRejection(error) {
                try Task.checkCancellation()
                do {
                    return try await subscribe(host, originAware: true, compressed: false, onSnapshot, onClosed, onFrame)
                } catch let error where isSubsystemRejection(error) {
                    // A superseded or torn-down attempt must not open a second channel.
                    try Task.checkCancellation()
                    return try await subscribe(host, originAware: false, compressed: false, onSnapshot, onClosed, onFrame)
                }
            }
        }
    }

    private static func subscribe(
        _ host: some PanesStateDriverMaking,
        originAware: Bool,
        compressed: Bool,
        _ onSnapshot: @escaping PanesStateChannelClient.OnSnapshot,
        _ onClosed: @escaping PanesStateChannelClient.OnClosed,
        _ onFrame: @escaping @Sendable (PanesStateMessage) async -> Void
    ) async throws -> WorktreePanesStore {
        let driver = try await host.makePanesStateDriver(originAware: originAware, compressed: compressed)
        return try await subscribe(driver: driver, onSnapshot, onClosed, onFrame)
    }

    private static func subscribe(
        driver: any PanesStateSubscriptionDriver,
        _ onSnapshot: @escaping PanesStateChannelClient.OnSnapshot,
        _ onClosed: @escaping PanesStateChannelClient.OnClosed,
        _ onFrame: @escaping @Sendable (PanesStateMessage) async -> Void = { _ in }
    ) async throws -> WorktreePanesStore {
        let store = WorktreePanesStore(driver: driver)
        // Exactly one side decides each close: before the open completes it
        // fails the subscription; afterwards it reaches the owner.
        let gate = NIOLockedValueBox(OpenGate.opening)
        (driver as? PanesStateResourcesConfigurable)?.setOnResources { [weak store] sample in
            guard let store else { return }
            await store.applyResources(sample)
            if gate.withLockedValue({ $0.closeDuringOpen(of: store) }) == nil {
                await onFrame(.resources(sample))
            }
        }
        driver.setCallbacks(
            onSnapshot: { [weak store] snapshot in
                guard let store, await store.applySnapshotIfOpen(snapshot) else { return }
                // Frames buffered before a close during the open still drain;
                // the failed subscription must not hand them to the owner.
                if gate.withLockedValue({ $0.closeDuringOpen(of: store) }) == nil {
                    if let frame = await store.currentSnapshot { await onFrame(frame) }
                    await onSnapshot(snapshot)
                }
            },
            onClosed: { [weak store] reason in
                let reachesOwner = gate.withLockedValue { state in
                    if case .open = state { return true }
                    state = .closedDuringOpen(reason)
                    return false
                }
                await store?.markClosed(reason: reason)
                if reachesOwner { await onClosed(reason) }
            }
        )
        do {
            try await store.subscribe()
            try Task.checkCancellation()
        } catch {
            await store.unsubscribe()
            throw error
        }
        let closedDuringOpen = gate.withLockedValue { state -> String? in
            if let reason = state.closeDuringOpen(of: store) {
                state = .closedDuringOpen(reason)
                return reason
            }
            state = .open
            return nil
        }
        if let closedDuringOpen {
            await store.unsubscribe()
            throw WorktreePanesStore.SubscriptionError.closedDuringOpen(reason: closedDuringOpen)
        }
        return store
    }

    private enum OpenGate {
        case opening, open
        case closedDuringOpen(String)

        func closeDuringOpen(of store: WorktreePanesStore) -> String? {
            switch self {
            case .opening: store.observedCloseReason
            case .closedDuringOpen(let reason): reason
            case .open: nil
            }
        }
    }

    private static func isSubsystemRejection(_ error: any Error) -> Bool {
        switch error as? PanesStateChannelClient.ClientError {
        case .subsystemRejected:
            return true
        case .openFailed(let underlying):
            return isSubsystemRejection(underlying)
        case .channelClosed, .timedOut, nil:
            return false
        }
    }
}

extension DirectSSHHostConnection: PanesStateDriverMaking {
    public func makePanesStateDriver(
        originAware: Bool
    ) throws -> any PanesStateSubscriptionDriver {
        try makePanesStateClient(
            onSnapshot: { _ in }, onClosed: { _ in },
            originAware: originAware, compressed: false, requestReply: true
        )
    }

    public func makePanesStateDriver(
        originAware: Bool,
        compressed: Bool
    ) throws -> any PanesStateSubscriptionDriver {
        try makePanesStateClient(
            onSnapshot: { _ in }, onClosed: { _ in },
            originAware: originAware, compressed: compressed, requestReply: true
        )
    }

    public func makePanesStateV3Driver(
        options: PanesStateV3Options
    ) throws -> any PanesStateSubscriptionDriver {
        try makePanesStateV3Client(
            options: options,
            onSnapshot: { _ in },
            onClosed: { _ in }
        )
    }
}

/// Renewal does not infer health from incremental traffic: idle hosts deduplicate it.
/// Compressed `panes-state-v2z` channels use lightweight 15-byte ping/pong probes every
/// `keepalive` interval instead of tearing down and re-downloading full snapshots every 60s.
struct PanesStateHealthPolicy: Sendable {
    var renewal: ReplyDeadline = .after(.seconds(60))
    var keepalive: ReplyDeadline = .after(.seconds(20))
    var keepaliveReply: ReplyDeadline = .after(.seconds(15))
    var initialSnapshot: ReplyDeadline = .after(RemoteLinkDeadlines.firstSnapshot)
}
