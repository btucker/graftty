import Foundation
import GrafttyKit

/// Applies Attention file-handoff events to `AppState` and deletes each
/// event file only after the result is on disk, so a failed or interrupted
/// save leaves the event for retry (REMOTE-23.10). One batch costs one
/// off-main `state.json` write instead of a synchronous write per event.
///
/// Drains run one at a time: the save suspends, and a second drain started
/// meanwhile would re-read and re-apply the same files.
@MainActor
final class AttentionHandoffDrain {
    struct BatchOutcome: Equatable {
        var didMutateState: Bool
        var enqueuedContextWrites: Bool = false
    }

    private let handoff: AttentionFileHandoff
    private let applyBatch: @MainActor ([AttentionFileActivityEvent]) -> BatchOutcome
    private let persist: @MainActor (_ urgent: Bool) async throws -> Void
    private let flushInFlightPersist: @MainActor () -> Void
    private let finishContextWrites: @MainActor () async -> Void
    private var isDraining = false
    private var drainAgain = false
    private var needsPersist = false
    private var appliedPromptFiles = AppliedPromptFiles()
    private var nextPassWaiters: [CheckedContinuation<AttentionDrainOutcome, Never>] = []

    convenience init(
        handoff: AttentionFileHandoff,
        apply: @escaping @MainActor (AttentionFileActivityEvent) -> Void,
        persist: @escaping @MainActor () async throws -> Void
    ) {
        self.init(
            handoff: handoff,
            applyBatch: { events in
                for event in events { apply(event) }
                return BatchOutcome(didMutateState: true)
            },
            persist: { _ in try await persist() }
        )
    }

    init(
        handoff: AttentionFileHandoff,
        applyBatch: @escaping @MainActor ([AttentionFileActivityEvent]) -> BatchOutcome,
        persist: @escaping @MainActor (_ urgent: Bool) async throws -> Void,
        flushInFlightPersist: @escaping @MainActor () -> Void = {},
        finishContextWrites: @escaping @MainActor () async -> Void = {}
    ) {
        self.handoff = handoff
        self.applyBatch = applyBatch
        self.persist = persist
        self.flushInFlightPersist = flushInFlightPersist
        self.finishContextWrites = finishContextWrites
    }

    /// Returns once every event file written before the call is applied, or a pass failed. A
    /// pass in flight may have read the directory before those files existed, so wait for its follow-up.
    func drainAndWait() async -> AttentionDrainOutcome {
        guard isDraining else { return await drain(urgent: true) }
        drainAgain = true
        flushInFlightPersist()
        return await withCheckedContinuation { nextPassWaiters.append($0) }
    }

    /// False when a pass failed; true when it applied everything or another drain is already running.
    @discardableResult
    func drain() async -> Bool {
        await drain(urgent: false) == .saved
    }

    private func drain(urgent initialUrgent: Bool) async -> AttentionDrainOutcome {
        guard !isDraining else {
            drainAgain = true
            return .saved
        }
        isDraining = true
        var outcome = AttentionDrainOutcome.saved
        var currentPassWaiters: [CheckedContinuation<AttentionDrainOutcome, Never>] = []
        defer {
            isDraining = false
            let unread = nextPassWaiters
            nextPassWaiters = []
            currentPassWaiters.forEach { $0.resume(returning: outcome) }
            unread.forEach { $0.resume(returning: .readFailed) }
        }
        var passIndex = 0
        repeat {
            drainAgain = false
            // Waiters that arrived before this pass starts are satisfied as soon as
            // this pass finishes; new waiters arriving during this pass wait for the next.
            currentPassWaiters = nextPassWaiters
            nextPassWaiters = []
            let urgent = (passIndex == 0 && initialUrgent) || !currentPassWaiters.isEmpty
            passIndex += 1
            outcome = .readFailed
            do {
                let (events, handled) = try await OffMainIO.run { [handoff] in
                    var events: [AttentionFileActivityEvent] = []
                    let files = try handoff.takeActivities(drainAll: urgent) { events.append($0) }
                    return (events, files)
                }
                outcome = .saveFailed
                if !handled.isEmpty {
                    let batch = applyBatch(appliedPromptFiles.unapplied(events, from: handled))
                    if batch.didMutateState { needsPersist = true }
                    if needsPersist {
                        try await persist(urgent)
                        needsPersist = false
                    }
                    if batch.enqueuedContextWrites {
                        await finishContextWrites()
                    }
                    try await OffMainIO.run { [handoff] in try handoff.remove(handled) }
                    appliedPromptFiles.forget(handled)
                } else if needsPersist {
                    try await persist(urgent)
                    needsPersist = false
                }
                outcome = .saved
                let satisfied = currentPassWaiters
                currentPassWaiters = []
                satisfied.forEach { $0.resume(returning: .saved) }
            } catch {
                NSLog("[Graftty] Attention file handoff failed: %@", String(describing: error))
                return outcome
            }
        } while drainAgain || !nextPassWaiters.isEmpty
        return outcome
    }
}
