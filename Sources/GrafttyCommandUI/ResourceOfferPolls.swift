import Foundation
import GrafttyProtocol
import Observation

/// One `.list` poll per worktree, shared by every control that shows its open
/// resources: a Mac's preview button and preview window, or each mobile
/// pane's browser button and the worktree preview menu.
@MainActor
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

    /// Observed per worktree, so one worktree's listing redraws only its controls.
    @Observable @MainActor
    final class Entry {
        var snapshot: Snapshot?
    }

    private struct Watcher {
        let id = UUID()
        let sleep: Sleep
        let fetch: Fetch
    }

    /// Entries outlive their watchers: a control may read its entry before
    /// its watch starts, and that read must observe the first listing. Each
    /// is one optional per worktree a control has shown.
    private var entries: [String: Entry] = [:]
    /// The poll runs the newest watcher's fetch and sleep.
    private var watchers: [String: [Watcher]] = [:]
    private var polls: [String: (owner: UUID, task: Task<Void, Never>)] = [:]
    /// Never reset, so a listing after a watcher leaves and rejoins still
    /// differs from the snapshot that watcher saw before.
    private var responseCount = 0

    public init() {}

    public func snapshot(for key: String) -> Snapshot? { entry(key).snapshot }

    private func entry(_ key: String) -> Entry {
        if let entry = entries[key] { return entry }
        let entry = Entry()
        entries[key] = entry
        return entry
    }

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
    /// When that watcher leaves first, the poll restarts with the newest
    /// remaining watcher's, so it never runs a departed control's closures.
    public func watch(_ key: String, sleep: @escaping Sleep = { try await Task.sleep(for: .seconds($0)) },
                      fetch: @escaping Fetch) async {
        let watcher = Watcher(sleep: sleep, fetch: fetch)
        watchers[key, default: []].append(watcher)
        start(key, with: watcher)
        let (cancelled, finish) = AsyncStream<Never>.makeStream()
        await withTaskCancellationHandler {
            for await _ in cancelled {}
        } onCancel: {
            finish.finish()
        }
        watchers[key]?.removeAll { $0.id == watcher.id }
        if let next = watchers[key]?.last {
            if polls[key]?.owner == watcher.id { start(key, with: next) }
            return
        }
        watchers[key] = nil
        polls.removeValue(forKey: key)?.task.cancel()
        entries[key]?.snapshot = nil
    }

    private func start(_ key: String, with watcher: Watcher) {
        polls[key]?.task.cancel()
        let sleep = watcher.sleep, fetch = watcher.fetch
        let task: Task<Void, Never> = Task { @MainActor [weak self] in
            await self?.poll(key, sleep: sleep, fetch: fetch)
        }
        polls[key] = (owner: watcher.id, task: task)
    }

    private func poll(_ key: String, sleep: Sleep, fetch: Fetch) async {
        while !Task.isCancelled {
            do {
                let offers = try await fetch()
                guard !Task.isCancelled else { return }
                // Older hosts reject the operation. Don't keep polling them.
                guard let offers else { return }
                responseCount += 1
                entry(key).snapshot = Snapshot(offers: offers, responses: responseCount)
            } catch {
                if Task.isCancelled { return }
            }
            do { try await sleep(Self.interval) } catch { return }
        }
    }
}
