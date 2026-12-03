import Foundation
import SwiftUI
import GrafttyProtocol

/// A device asking to be trusted by this Mac for the first time.
struct PairingRequest: Identifiable, Equatable, Sendable {
    enum Origin: Equatable, Sendable { case invite, nearby }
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

    /// The request the Devices pane shows now.
    @Published private(set) var current: PairingRequest?
    /// Counts devices enrolled after Accept, so the paired list can reload.
    @Published private(set) var enrolledCount = 0

    func noteEnrolled() { enrolledCount += 1 }

    private struct Entry {
        let request: PairingRequest
        let continuation: CheckedContinuation<PairingDecision, Never>
        let timeout: Task<Void, Never>
    }

    private let visibility: PairingVisibility
    private let approvalWindow: Duration
    private let sleep: @Sendable (Duration) async throws -> Void
    private var entries: [Entry] = []

    init(visibility: PairingVisibility, approvalWindow: Duration = .seconds(120),
         sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.visibility = visibility
        self.approvalWindow = approvalWindow
        self.sleep = sleep
        visibility.onVisibilityChanged = { [weak self] visible in
            if !visible { self?.resolveAll(.unavailable) }
        }
    }

    /// Waits for a person's answer. Returns `.unavailable` at once when the
    /// Devices pane is not accepting requests or the queue is full.
    func submit(_ request: PairingRequest) async -> PairingDecision {
        guard visibility.isVisible, entries.count <= Self.waitingLimit,
              !entries.contains(where: { $0.request.id == request.id }) else { return .unavailable }
        return await withCheckedContinuation { continuation in
            let timeout = Task { [weak self, sleep, approvalWindow] in
                guard (try? await sleep(approvalWindow)) != nil else { return }
                self?.resolve(request.id, .expired)
            }
            entries.append(Entry(request: request, continuation: continuation, timeout: timeout))
            publishCurrent()
        }
    }

    func accept(_ id: UUID) { resolve(id, .accepted) }
    func decline(_ id: UUID) { resolve(id, .declined) }
    /// The requesting connection went away.
    func withdraw(_ id: UUID) { resolve(id, .unavailable) }

    private func resolve(_ id: UUID, _ decision: PairingDecision) {
        guard let index = entries.firstIndex(where: { $0.request.id == id }) else { return }
        let entry = entries.remove(at: index)
        entry.timeout.cancel()
        publishCurrent()
        entry.continuation.resume(returning: decision)
    }

    private func resolveAll(_ decision: PairingDecision) {
        let resolved = entries
        entries = []
        publishCurrent()
        for entry in resolved {
            entry.timeout.cancel()
            entry.continuation.resume(returning: decision)
        }
    }

    private func publishCurrent() {
        let next = entries.first?.request
        if current != next { current = next }
        visibility.setRequestShown(next != nil)
    }
}
