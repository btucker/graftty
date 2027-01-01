import Foundation
import os
import SwiftUI
import GrafttyProtocol

/// A device asking to be trusted by this Mac for the first time.
struct PairingRequest: Identifiable, Equatable, Sendable {
    enum Origin: Equatable, Sendable { case invite, nearby, browser }
    let id: UUID
    let deviceID: RemoteDeviceID
    let displayName: String
    let kind: RemoteDeviceKind
    let publicKey: RemoteIdentityPublicKey
    let origin: Origin
    /// Six digits the requesting device shows too.
    let code: String
}

enum PairingDecision: Equatable, Sendable {
    case accepted, declined
    /// Nobody answered within the approval window.
    case expired
    /// The Devices pane is not accepting requests, the queue is full, or the requester left.
    case unavailable
}

/// Every first-time device waits here for a person to accept it on the
/// Devices pane. Nothing in the app trusts a new device by another route.
///
/// @spec REMOTE-34.6
/// While a pairing request is shown, the application shall hold at most four more waiting requests and shall refuse any beyond that.
@MainActor
final class PairingRequestQueue: ObservableObject {
    static let waitingLimit = 4
    /// How long a request must be on screen before Accept works, so a click or
    /// Return meant for something else cannot accept a request that just appeared.
    nonisolated static let acceptDelay: Duration = .seconds(1)

    /// The request the Devices pane shows now.
    @Published private(set) var current: PairingRequest?
    /// Counts devices enrolled after Accept, so the paired list can reload.
    @Published private(set) var enrolledCount = 0

    func noteEnrolled() { enrolledCount += 1 }

    /// The answer to a queued request, for a caller that has more to do before it waits.
    @MainActor
    final class Pending {
        private var decision: PairingDecision?
        private var waiter: CheckedContinuation<PairingDecision, Never>?
        private var handler: ((PairingDecision) -> Void)?

        fileprivate func resolve(_ decision: PairingDecision) {
            guard self.decision == nil else { return }
            self.decision = decision
            waiter?.resume(returning: decision)
            waiter = nil
            handler?(decision)
            handler = nil
        }

        /// Calls `handler` in the same turn as the decision, or now if there
        /// already is one. A caller that must act on Accept before anything
        /// else can happen, such as the pane closing, uses this.
        func onDecision(_ handler: @escaping (PairingDecision) -> Void) {
            if let decision { handler(decision) } else { self.handler = handler }
        }

        /// The decision, once there is one. Await it from one place only.
        func value() async -> PairingDecision {
            if let decision { return decision }
            return await withCheckedContinuation { waiter = $0 }
        }
    }

    private struct Entry {
        let request: PairingRequest
        let pending: Pending
        let timeout: Task<Void, Never>
    }

    private let visibility: PairingVisibility
    private let approvalWindow: Duration
    private let sleep: @Sendable (Duration) async throws -> Void
    private var entries: [Entry] = []
    private let acceptDelay: Duration
    private let now: () -> ContinuousClock.Instant
    private var currentSince: ContinuousClock.Instant?
    /// Requests withdrawn before they were submitted; the two arrive as separate hops.
    private var withdrawnEarly: [UUID] = []
    private let accepting = OSAllocatedUnfairLock(initialState: false)

    /// Whether a request submitted now could be shown. Readable from any thread,
    /// so a sign-in can be refused before its connection is given longer to wait.
    nonisolated var isAccepting: Bool { accepting.withLock { $0 } }

    init(visibility: PairingVisibility, approvalWindow: Duration = .seconds(120),
         acceptDelay: Duration = PairingRequestQueue.acceptDelay,
         now: @escaping () -> ContinuousClock.Instant = { .now },
         sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.visibility = visibility
        self.approvalWindow = approvalWindow
        self.acceptDelay = acceptDelay
        self.now = now
        self.sleep = sleep
        let visibleNow = visibility.isVisible
        accepting.withLock { $0 = visibleNow }
        visibility.observe { [weak self] visible in
            self?.accepting.withLock { $0 = visible }
            if !visible { self?.resolveAll(.unavailable) }
        }
    }

    /// Waits for a person's answer. Returns `.unavailable` at once when the
    /// Devices pane is not accepting requests, the queue is full, or the
    /// requester already left.
    func submit(_ request: PairingRequest) async -> PairingDecision {
        guard let pending = enqueue(request) else { return .unavailable }
        return await pending.value()
    }

    /// Queues a request without waiting for its answer, or returns nil when
    /// `submit` would return `.unavailable` at once. A caller that must act
    /// between queueing and waiting uses this; the request is in the queue,
    /// and counted against it, by the time this returns.
    func enqueue(_ request: PairingRequest) -> Pending? {
        visibility.tick()
        if let index = withdrawnEarly.firstIndex(of: request.id) {
            withdrawnEarly.remove(at: index)
            return nil
        }
        guard visibility.isVisible, entries.count <= Self.waitingLimit,
              !entries.contains(where: { $0.request.id == request.id }) else { return nil }
        let pending = Pending()
        let timeout = Task { [weak self, sleep, approvalWindow] in
            guard (try? await sleep(approvalWindow)) != nil else { return }
            self?.resolve(request.id, .expired)
        }
        entries.append(Entry(request: request, pending: pending, timeout: timeout))
        publishCurrent()
        return pending
    }

    /// Whether Accept would work for the shown request now.
    func canAccept(_ id: UUID) -> Bool {
        guard current?.id == id, let currentSince else { return false }
        return currentSince.duration(to: now()) >= acceptDelay
    }

    /// The sheet for this request has reached the screen. The accept delay
    /// counts from here: another sheet on the window can hold a request back
    /// long after it became the current one.
    func noteShown(_ id: UUID) {
        guard current?.id == id else { return }
        currentSince = now()
    }

    /// Accepts the shown request. Ignored for a waiting request and for one
    /// that only just appeared.
    func accept(_ id: UUID) {
        guard canAccept(id) else { return }
        visibility.noteInteraction()
        resolve(id, .accepted)
    }

    func decline(_ id: UUID) {
        guard entries.contains(where: { $0.request.id == id }) else { return }
        visibility.noteInteraction()
        resolve(id, .declined)
    }

    /// The requesting connection went away, possibly before its request arrived.
    func withdraw(_ id: UUID) {
        if !resolve(id, .unavailable) {
            withdrawnEarly.append(id)
            if withdrawnEarly.count > 64 { withdrawnEarly.removeFirst() }
        }
    }

    @discardableResult
    private func resolve(_ id: UUID, _ decision: PairingDecision) -> Bool {
        guard let index = entries.firstIndex(where: { $0.request.id == id }) else { return false }
        let entry = entries.remove(at: index)
        entry.timeout.cancel()
        publishCurrent()
        entry.pending.resolve(decision)
        return true
    }

    private func resolveAll(_ decision: PairingDecision) {
        let resolved = entries
        entries = []
        publishCurrent()
        for entry in resolved {
            entry.timeout.cancel()
            entry.pending.resolve(decision)
        }
    }

    private func publishCurrent() {
        // REMOTE-34.16: a shown request suspends the idle limit, so when it ends the
        // limit is checked before the next is shown. Past the limit this refuses every
        // waiting request, re-entering this method through `resolveAll`.
        if let shown = current, entries.first?.request != shown { visibility.setRequestShown(false) }
        let next = entries.first?.request
        if current != next {
            current = next
            currentSince = next == nil ? nil : now()
        }
        visibility.setRequestShown(next != nil)
    }
}
