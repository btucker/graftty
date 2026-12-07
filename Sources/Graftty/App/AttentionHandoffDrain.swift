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
    private let handoff: AttentionFileHandoff
    private let apply: @MainActor (AttentionFileActivityEvent) -> Void
    private let persist: @MainActor () async throws -> Void
    private var isDraining = false
    private var drainAgain = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(
        handoff: AttentionFileHandoff,
        apply: @escaping @MainActor (AttentionFileActivityEvent) -> Void,
        persist: @escaping @MainActor () async throws -> Void
    ) {
        self.handoff = handoff
        self.apply = apply
        self.persist = persist
    }

    /// Returns once every event file written before the call is applied, or a pass failed. A pass
    /// in flight may have read the directory before those files existed, so wait for its follow-up.
    func drainAndWait() async {
        guard isDraining else { return await drain() }
        drainAgain = true
        await withCheckedContinuation { waiters.append($0) }
    }

    func drain() async {
        guard !isDraining else {
            drainAgain = true
            return
        }
        isDraining = true
        defer {
            isDraining = false
            let resumed = waiters
            waiters = []
            resumed.forEach { $0.resume() }
        }
        repeat {
            drainAgain = false
            do {
                let (events, handled) = try await OffMainIO.run { [handoff] in
                    var events: [AttentionFileActivityEvent] = []
                    let files = try handoff.takeActivities { events.append($0) }
                    return (events, files)
                }
                guard !handled.isEmpty else { continue }
                for event in events { apply(event) }
                try await persist()
                try await OffMainIO.run { [handoff] in try handoff.remove(handled) }
            } catch {
                NSLog("[Graftty] Attention file handoff failed: %@", String(describing: error))
                return
            }
        } while drainAgain
    }
}
