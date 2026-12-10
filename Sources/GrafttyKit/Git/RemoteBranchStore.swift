import Foundation
import Observation
#if canImport(os)
import os
#endif

public struct BranchRef: Sendable, Equatable, Hashable {
    public let name: String
    public let lastCommitDate: Date

    public init(name: String, lastCommitDate: Date) {
        self.name = name
        self.lastCommitDate = lastCommitDate
    }
}

/// @spec PR-8.23
/// Per-repo remote-branch snapshot. `upstreams` is keyed by the
/// local branch name and resolves to the remote-side ref `git push`
/// would update — populated only for origin-tracked branches, so PR
/// lookup can ignore branches that don't map to a PR/MR head ref.
public struct RemoteBranchSnapshot: Sendable, Equatable {
    public let remoteBranches: [BranchRef]
    public let localBranches: [BranchRef]
    public let upstreams: [String: String]
    /// @spec LAYOUT-2.29
    /// Repository's default branch derived from origin/HEAD's symbolic-ref in
    /// the combined local-ref scan, with a main/master/develop ref fallback.
    /// `nil` when no default branch can be identified.
    public fileprivate(set) var defaultBranch: String?
    /// Tip commit SHA of each local branch, keyed by local branch name.
    /// @spec PR-1.3
    public let localTips: [String: String]
    public let remoteTips: [String: String]
    /// Membership index shared by branch lookups and scan callbacks.
    public let branches: Set<String>

    public init(
        remoteBranches: [BranchRef] = [],
        localBranches: [BranchRef] = [],
        upstreams: [String: String] = [:],
        defaultBranch: String? = nil,
        localTips: [String: String] = [:],
        remoteTips: [String: String] = [:]
    ) {
        self.remoteBranches = remoteBranches
        self.localBranches = localBranches
        self.upstreams = upstreams
        self.defaultBranch = defaultBranch
        self.localTips = localTips
        self.remoteTips = remoteTips
        self.branches = Set(remoteBranches.lazy.map(\.name))
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        // The name index is derived entirely from remoteBranches.
        lhs.remoteBranches == rhs.remoteBranches
            && lhs.localBranches == rhs.localBranches
            && lhs.upstreams == rhs.upstreams
            && lhs.defaultBranch == rhs.defaultBranch
            && lhs.localTips == rhs.localTips
            && lhs.remoteTips == rhs.remoteTips
    }

    /// Newly observed branches and branches whose object IDs changed during a ref scan.
    public func changedRemoteBranches(since previous: Self?) -> Set<String> {
        guard let previous else { return branches }
        return branches.filter { !previous.branches.contains($0) || remoteTips[$0] != previous.remoteTips[$0] }
    }
}

@MainActor
@Observable
public final class RemoteBranchStore {
    public private(set) var branchesByRepo: [String: RemoteBranchSnapshot] = [:]

    public typealias ListFunction = @Sendable (_ repoPath: String) async throws -> RemoteBranchSnapshot

    /// Called after every scan finishes, applied or discarded.
    @ObservationIgnored var onScanFinishedForTesting: (@MainActor () -> Void)?
    @ObservationIgnored public var onChange: (@MainActor (_ repoPath: String, _ old: Set<String>, _ new: Set<String>) -> Void)?
    /// Receives each applied ref transition once, whichever scan observed it first.
    @ObservationIgnored public var onSnapshotChange: (@MainActor (String, RemoteBranchSnapshot?, RemoteBranchSnapshot) -> Void)?
    @ObservationIgnored private let list: ListFunction
    /// Per-repo scan slots, abandonment, and the polling cursor.
    @ObservationIgnored private let scheduler: RepoPollScheduler
    /// Repos with one trailing scan queued behind a live one, and the
    /// completions waiting on that trailing scan.
    @ObservationIgnored private var pendingRerun: Set<String> = []
    @ObservationIgnored private var pendingCompletions: [String: [@MainActor () -> Void]] = [:]
    /// Completions keyed by the generation of the scan they wait on.
    @ObservationIgnored private var completions: [String: [Int: [@MainActor () -> Void]]] = [:]
    @ObservationIgnored private var ticker: PollingTickerLike?
    @ObservationIgnored private var getRepos: @MainActor () -> [RepoEntry] = { [] }
    @ObservationIgnored private let logger = Logger(subsystem: "com.btucker.graftty", category: "RemoteBranchStore")
    private nonisolated static let parseLogger = Logger(subsystem: "com.btucker.graftty", category: "RemoteBranchStore")

    /// Tests can retain each complete operation until they explicitly run it.
    @ObservationIgnored
    var dispatchWork: (@escaping @MainActor @Sendable () async -> Void) -> Void = { work in
        Task { await work() }
    }

    public init(
        list: @escaping ListFunction = RemoteBranchStore.defaultList,
        backgroundProcessLimiter: BackgroundProcessLimiter = BackgroundProcessLimiter(capacity: 4),
        now: @escaping () -> Date = Date.init
    ) {
        self.list = list
        self.scheduler = RepoPollScheduler(limiter: backgroundProcessLimiter, now: now)
        scheduler.bind(owner: self)
    }

    /// True iff `branch` has an upstream tracked under origin, or a
    /// same-named remote ref already exists (pushed without tracking).
    public func hasRemote(repoPath: String, branch: String) -> Bool {
        guard Self.isEligibleLocalBranch(branch) else { return false }
        guard let info = branchesByRepo[repoPath] else { return false }
        if info.upstreams[branch] != nil { return true }
        return info.branches.contains(branch)
    }

    /// `branch.<local>.merge` resolved to its origin-side ref name,
    /// or nil if the branch has no origin upstream. Callers fall
    /// back to the local branch name for PR lookup when nil.
    public func upstreamRemoteBranch(repoPath: String, branch: String) -> String? {
        branchesByRepo[repoPath]?.upstreams[branch]
    }

    /// Resolves the main-checkout label's primary text for a repo:
    /// the live `origin/HEAD`-derived value (from the latest snapshot)
    /// if available, else the hint persisted at add-repo time. Returns
    /// `nil` only when neither source is known — callers (specifically
    /// `SidebarWorktreeLabel.text`) fall back to `"main"` at the boundary.
    public func resolvedDefaultBranch(forRepoAt repoPath: String, hint: String?) -> String? {
        branchesByRepo[repoPath]?.defaultBranch ?? hint
    }

    public func clear(repoPath: String) {
        branchesByRepo.removeValue(forKey: repoPath)
        pendingRerun.remove(repoPath)
        pendingCompletions.removeValue(forKey: repoPath)
        scheduler.invalidate(repoPath)
    }

    func isInFlightForTesting(_ repoPath: String) -> Bool {
        scheduler.isInFlight(repoPath)
    }

    /// Simulates a scan that started at `date` and is still running.
    func seedInFlightSinceForTesting(_ date: Date, forRepo repoPath: String) {
        scheduler.seedInFlightForTesting(repoPath, since: date)
    }

    public func start(
        ticker: PollingTickerLike,
        getRepos: @escaping @MainActor () -> [RepoEntry]
    ) {
        stop()
        self.ticker = ticker
        self.getRepos = getRepos
        ticker.start { [weak self] in
            self?.pollTick()
        }
    }

    public func stop() {
        ticker?.stop()
        ticker = nil
        getRepos = { [] }
    }

    public func pulse() {
        ticker?.pulse()
    }

    private func pollTick() {
        let repos = getRepos().filter(\.isGitTracked)
        let batch = scheduler.nextBatch(from: repos, path: \.path)
        for repo in batch {
            refresh(repoPath: repo.path)
        }
    }

    public func refresh(repoPath: String, completion: (@MainActor () -> Void)? = nil) {
        if scheduler.isLive(repoPath) {
            // Coalesce into one trailing scan so a ref change observed
            // during the live scan is not missed. A scan past the
            // abandonment threshold no longer coalesces: the code below
            // supersedes it and starts the queued rerun now (GIT-2.12).
            pendingRerun.insert(repoPath)
            if let completion {
                pendingCompletions[repoPath, default: []].append(completion)
            }
            return
        }

        // A slot still in flight here holds an abandoned scan whose result
        // will be discarded, so its waiters join the fresh scan instead of
        // running on that discarded result (or never, if it stays hung).
        var callbacks: [@MainActor () -> Void] = []
        if scheduler.isInFlight(repoPath),
           let abandoned = completions.removeValue(forKey: repoPath) {
            callbacks = abandoned.sorted { $0.key < $1.key }.flatMap(\.value)
        }
        pendingRerun.remove(repoPath)
        callbacks += pendingCompletions.removeValue(forKey: repoPath) ?? []
        if let completion {
            callbacks.append(completion)
        }
        beginRefresh(repoPath: repoPath, callbacks: callbacks)
    }

    private func beginRefresh(
        repoPath: String,
        callbacks: [@MainActor () -> Void]
    ) {
        let refreshGeneration = scheduler.claim(repoPath)
        if !callbacks.isEmpty {
            completions[repoPath, default: [:]][refreshGeneration] = callbacks
        }
        let list = self.list
        let scheduler = self.scheduler
        dispatchWork { [weak self] in
            do {
                let snapshot = try await scheduler.run(repoPath, generation: refreshGeneration) {
                    try await list(repoPath)
                }
                if let snapshot {
                    self?.apply(
                        repoPath: repoPath,
                        snapshot: snapshot,
                        refreshGeneration: refreshGeneration
                    )
                } else {
                    self?.finish(
                        repoPath: repoPath,
                        refreshGeneration: refreshGeneration
                    )
                }
            } catch {
                self?.logger.info("remote branch scan failed for \(repoPath): \(String(describing: error))")
                self?.finish(repoPath: repoPath, refreshGeneration: refreshGeneration)
            }
        }
    }

    private func apply(repoPath: String, snapshot: RemoteBranchSnapshot, refreshGeneration: Int) {
        defer {
            finish(repoPath: repoPath, refreshGeneration: refreshGeneration)
        }
        guard scheduler.isCurrent(repoPath, generation: refreshGeneration) else { return }
        recordSnapshot(snapshot, for: repoPath)
    }

    /// A host that already scanned its refs can publish the same snapshot
    /// without launching a second Git process.
    func recordSnapshot(_ snapshot: RemoteBranchSnapshot, for repoPath: String) {
        let oldSnapshot = branchesByRepo[repoPath]
        guard oldSnapshot != snapshot else { return }
        branchesByRepo[repoPath] = snapshot
        let oldBranches = oldSnapshot?.branches ?? []
        if let onChange, oldBranches != snapshot.branches {
            onChange(repoPath, oldBranches, snapshot.branches)
        }
        onSnapshotChange?(repoPath, oldSnapshot, snapshot)
    }

    private func finish(repoPath: String, refreshGeneration: Int) {
        let ownedSlot = scheduler.release(repoPath, generation: refreshGeneration)

        let callbacks = completions[repoPath]?[refreshGeneration] ?? []
        completions[repoPath]?[refreshGeneration] = nil
        if completions[repoPath]?.isEmpty == true {
            completions.removeValue(forKey: repoPath)
        }

        if ownedSlot, pendingRerun.remove(repoPath) != nil {
            beginRefresh(
                repoPath: repoPath,
                callbacks: pendingCompletions.removeValue(forKey: repoPath) ?? []
            )
        }

        for callback in callbacks {
            callback()
        }
        onScanFinishedForTesting?()
    }

    nonisolated static func isEligibleLocalBranch(_ branch: String) -> Bool {
        if branch.utf8.first == 0x2D { return false }
        if branch.hasPrefix("(") && branch.hasSuffix(")") { return false }
        return branch.unicodeScalars.contains { !CharacterSet.whitespacesAndNewlines.contains($0) }
    }

    /// Parses the single `for-each-ref` result used by `defaultList`.
    /// Commit dates are integer Unix seconds (`%(committerdate:unix)`).
    /// Full ref names make heads and origin refs unambiguous; the upstream
    /// and symbolic-ref columns provide the remaining snapshot metadata
    /// without launching separate Git probes.
    nonisolated static func parseCombinedRefs(_ output: String) -> RemoteBranchSnapshot {
        let localPrefix = "refs/heads/"
        let remotePrefix = "refs/remotes/origin/"
        var remoteBranches: [BranchRef] = []
        var localBranches: [BranchRef] = []
        var upstreams: [String: String] = [:]
        var localTips: [String: String] = [:]
        var remoteTips: [String: String] = [:]
        var defaultBranch: String?

        forEachRefRow(in: output) { parts in
            if let localName = branchName(parts[0], under: localPrefix) {
                guard isEligibleLocalBranch(localName) else { return }
                localBranches.append(BranchRef(
                    name: localName,
                    lastCommitDate: parseCommitDate(parts[1], refName: localName)
                ))
                if parts.count >= 5, !parts[4].isEmpty {
                    localTips[localName] = String(decoding: parts[4], as: UTF8.self)
                }

                if let remoteName = branchName(parts[2], under: remotePrefix),
                   !remoteName.isEmpty, remoteName != "HEAD" {
                    upstreams[localName] = remoteName
                }
                return
            }

            guard let remoteName = branchName(parts[0], under: remotePrefix), !remoteName.isEmpty else { return }
            if remoteName == "HEAD" {
                if let name = branchName(parts[3], under: remotePrefix), !name.isEmpty, name != "HEAD" {
                    defaultBranch = name
                }
                return
            }
            if parts.count >= 5, !parts[4].isEmpty {
                remoteTips[remoteName] = String(decoding: parts[4], as: UTF8.self)
            }
            remoteBranches.append(BranchRef(
                name: remoteName,
                lastCommitDate: parseCommitDate(parts[1], refName: remoteName)
            ))
        }

        var snapshot = RemoteBranchSnapshot(
            remoteBranches: remoteBranches,
            localBranches: localBranches,
            upstreams: upstreams,
            defaultBranch: defaultBranch,
            localTips: localTips,
            remoteTips: remoteTips
        )
        if defaultBranch == nil {
            snapshot.defaultBranch = ["main", "master", "develop"].first(where: snapshot.branches.contains)
        }
        return snapshot
    }

    private typealias RefField = Slice<UnsafeBufferPointer<UInt8>>

    nonisolated private static func branchName(_ field: RefField, under prefix: String) -> String? {
        guard field.starts(with: prefix.utf8) else { return nil }
        let name = field.dropFirst(prefix.utf8.count)
        guard name.first != 0x2D else { return nil } // '-'
        // A leading combining mark can join the prefix's slash. Preserve
        // String.hasPrefix's character boundary for non-ASCII initials.
        if let first = name.first, first >= 0x80, !String(decoding: field, as: UTF8.self).hasPrefix(prefix) {
            return nil
        }
        return String(decoding: name, as: UTF8.self)
    }

    nonisolated private static func forEachRefRow(in output: String, _ visit: ([RefField]) -> Void) {
        var output = output
        output.withUTF8 { bytes in
            var fields: [RefField] = []
            fields.reserveCapacity(5)
            var start = 0
            var index = 0
            while index <= bytes.count {
                // A synthetic LF flushes an unterminated final row.
                let byte = index == bytes.count ? 0x0A : bytes[index]
                let length: Int
                switch byte {
                case 0x09, 0x0A...0x0D: length = 1 // TAB, LF, VT, FF, CR
                // Also match Character.isNewline's NEL, line and paragraph separators.
                case 0xC2 where bytes[index + 1] == 0x85: length = 2
                case 0xE2 where bytes[index + 1] == 0x80 && (0xA8...0xA9).contains(bytes[index + 2]): length = 3
                default:
                    index += 1
                    continue
                }
                if fields.count < 5 { fields.append(bytes[start..<index]) }
                if byte != 0x09 {
                    if fields.count >= 4 { visit(fields) }
                    fields.removeAll(keepingCapacity: true)
                }
                index += length
                start = index
            }
        }
    }

    nonisolated private static func parseCommitDate(
        _ field: RefField,
        refName: String
    ) -> Date {
        let dateString = String(decoding: field, as: UTF8.self)
        if let seconds = Int64(dateString) {
            return Date(timeIntervalSince1970: TimeInterval(seconds))
        }
        Self.parseLogger.info("RemoteBranchStore: failed to parse committerdate '\(dateString, privacy: .public)' for ref '\(refName, privacy: .public)'")
        return .distantPast
    }

    public nonisolated static let defaultList: ListFunction = makeDefaultList()

    nonisolated static func scanTimeout() -> Duration {
        .seconds(20)
    }

    /// Builds the recurring local-ref scan with one shared deadline and an
    /// executor seam for race-free timeout propagation tests.
    nonisolated static func makeDefaultList(
        executor: CLIExecutor? = nil,
        timeout: Duration = scanTimeout()
    ) -> ListFunction {
        { repoPath in
            let deadline = GitCommandDeadline(timeout: timeout)
            let output = try await GitRunner.run(
                args: [
                    "for-each-ref",
                    "--format=%(refname)\t%(committerdate:unix)\t%(upstream)\t%(symref)\t%(objectname)",
                    "refs/heads/",
                    "refs/remotes/origin",
                ],
                at: repoPath,
                timeout: try deadline.remaining(),
                using: executor
            )
            return parseCombinedRefs(output)
        }
    }

}
