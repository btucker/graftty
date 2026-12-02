import Foundation
import GrafttyProtocol
import Observation

/// One `.list` poll per worktree, shared by every control that shows its open
/// resources: a Mac's preview button and preview window, or each mobile
/// pane's browser button and the worktree preview menu.
@MainActor @Observable
public final class ResourceOfferPolls {
    /// The latest list and a response number that changes with every
    /// response, so a watcher can act on each one, including one that
    /// repeats the last list.
    public struct Snapshot: Equatable, Sendable {
        public var offers: [RemoteOpenOffer]
        public var responses: Int
    }

    /// Returns the worktree's offers, or nil when the host doesn't support
    /// listing them, which ends the poll.
    public typealias Fetch = @MainActor () async throws -> [RemoteOpenOffer]?
    public typealias Sleep = @Sendable (TimeInterval) async throws -> Void

    public static let interval: TimeInterval = 3

    public private(set) var snapshots: [String: Snapshot] = [:]
    @ObservationIgnored private var watchers: [String: Int] = [:]
    @ObservationIgnored private var polls: [String: Task<Void, Never>] = [:]
    /// Never reset, so a listing after a watcher leaves and rejoins still
    /// differs from the snapshot that watcher saw before.
    @ObservationIgnored private var responseCount = 0

    public init() {}

    /// The poll key for a worktree on a paired host.
    public static func key(hostID: UUID, worktree: String) -> String { "\(hostID):\(worktree)" }

    private struct NotAListing: Error {}

    /// Reads a management reply for the shared poll: its offers, nil when the
    /// host rejects listing, or a thrown error that skips one poll.
    public static func offers(in response: WorktreeManagementResponse) throws -> [RemoteOpenOffer]? {
        switch response {
        case .openResource(let reply): return try offers(in: reply)
        case .error: return nil
        default: throw NotAListing()
        }
    }

    /// Reads an open-resource reply for the shared poll; any reply other than
    /// a listing skips one poll.
    public static func offers(in response: RemoteOpenResponse) throws -> [RemoteOpenOffer]? {
        guard case .offers(let offers) = response else { throw NotAListing() }
        return offers
    }

    /// Polls a worktree's resources while at least one caller awaits this, and
    /// returns once the calling task is cancelled. Each new watcher restarts
    /// the poll with its fetch and sleep, so it sees a fresh listing at once.
    public func watch(_ key: String, sleep: @escaping Sleep = { try await Task.sleep(for: .seconds($0)) },
                      fetch: @escaping Fetch) async {
        watchers[key, default: 0] += 1
        polls[key]?.cancel()
        polls[key] = Task { @MainActor [weak self] in await self?.poll(key, sleep: sleep, fetch: fetch) }
        let (cancelled, finish) = AsyncStream<Never>.makeStream()
        await withTaskCancellationHandler {
            for await _ in cancelled {}
        } onCancel: {
            finish.finish()
        }
        let remaining = (watchers[key] ?? 1) - 1
        guard remaining == 0 else { watchers[key] = remaining; return }
        watchers[key] = nil
        polls.removeValue(forKey: key)?.cancel()
        snapshots[key] = nil
    }

    private func poll(_ key: String, sleep: Sleep, fetch: Fetch) async {
        while !Task.isCancelled {
            do {
                let offers = try await fetch()
                guard !Task.isCancelled else { return }
                // Older hosts reject the operation. Don't keep polling them.
                guard let offers else { return }
                responseCount += 1
                snapshots[key] = Snapshot(offers: offers, responses: responseCount)
            } catch {
                if Task.isCancelled { return }
            }
            do { try await sleep(Self.interval) } catch { return }
        }
    }
}
