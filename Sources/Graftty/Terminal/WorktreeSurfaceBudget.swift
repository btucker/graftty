import Foundation
import Combine
import GrafttyKit

/// @spec MEM-1.1
/// While more than 4 worktrees have live surfaces, the application shall evict the least-recently-selected worktree outside the open windows. A background-created worktree that has never been selected enters as least recent.
@MainActor
final class WorktreeSurfaceBudget {
    let capacity: Int
    private let paneCapacity: Int
    private let byteCapacity: Int
    private let evictionGracePeriod: Duration
    private let evictionStaggerDelay: Duration
    private let retainedBytes: (PaneSlotID) -> Int?
    private let onEvict: @MainActor (PaneSlotID) -> Void
    var isPresented: (String) -> Bool = { _ in false }

    private var currentTrees: (@MainActor () -> [String: SplitTree])?
    private var fallbackTrees: [String: SplitTree] = [:]
    private var deferredTrimTask: Task<Void, Never>?
    private var deferredTrimGeneration: UInt64 = 0

    func scheduleTrim() {
        guard currentTrees != nil, deferredTrimTask == nil else { return }
        scheduleDeferredTrim(delay: .zero)
    }

    func scheduleDeferredTrim(using splitTreesByPath: [String: SplitTree]? = nil) {
        if currentTrees == nil, let splitTreesByPath {
            fallbackTrees = splitTreesByPath
        }
        scheduleDeferredTrim(delay: evictionGracePeriod)
    }

    private func scheduleDeferredTrim(delay: Duration) {
        let savedFallback = fallbackTrees
        cancelDeferredTrim()
        if currentTrees == nil {
            fallbackTrees = savedFallback
        }
        let generation = deferredTrimGeneration
        deferredTrimTask = Task { @MainActor [weak self] in
            if delay > .zero {
                do { try await Task.sleep(for: delay) } catch { return }
            } else {
                await Task.yield()
            }
            guard let self, !Task.isCancelled, self.deferredTrimGeneration == generation else { return }
            await self.runStaggeredEviction(generation: generation)
            if self.deferredTrimGeneration == generation {
                self.deferredTrimTask = nil
                self.fallbackTrees.removeAll()
            }
        }
    }

    private func cancelDeferredTrim() {
        deferredTrimGeneration &+= 1
        deferredTrimTask?.cancel()
        deferredTrimTask = nil
        fallbackTrees.removeAll()
    }

    private var pressureObserver: AnyCancellable?

    func observeMemoryPressure(splitTrees: @escaping @MainActor () -> [String: SplitTree]) {
        currentTrees = splitTrees
        let pressure = MacMemoryPressure.shared
        pressureObserver = pressure.changes.sink { [weak self] level in
            if level != .normal { self?.trimForMemoryPressure(using: splitTrees()) }
        }
        if pressure.level != .normal {
            trimForMemoryPressure(using: splitTrees())
        }
    }

    func trimForMemoryPressure(using splitTrees: [String: SplitTree]) {
        cancelDeferredTrim()
        prune(using: splitTrees)
        evictBackgroundSurfaces(using: splitTrees, underPressure: true)
    }

    /// Most-recently-used first.
    private(set) var lru: [String] = []

    init(
        capacity: Int = 4,
        paneCapacity: Int = 8,
        byteCapacity: Int = 96 * 1024 * 1024,
        evictionGracePeriod: Duration = .milliseconds(1500),
        evictionStaggerDelay: Duration = .milliseconds(50),
        retainedBytes: @escaping (PaneSlotID) -> Int? = { _ in 0 },
        onEvict: @escaping @MainActor (PaneSlotID) -> Void
    ) {
        self.capacity = capacity
        self.paneCapacity = paneCapacity
        self.byteCapacity = byteCapacity
        self.evictionGracePeriod = evictionGracePeriod
        self.evictionStaggerDelay = evictionStaggerDelay
        self.retainedBytes = retainedBytes
        self.onEvict = onEvict
    }

    deinit {
        deferredTrimTask?.cancel()
    }

    func noteSelected(
        worktreePath: String,
        splitTreesByPath: [String: SplitTree],
        deferEviction: Bool = false
    ) {
        prune(using: splitTreesByPath)
        lru.removeAll { $0 == worktreePath }
        lru.insert(worktreePath, at: 0)
        if deferEviction {
            scheduleDeferredTrim(using: splitTreesByPath)
        } else {
            cancelDeferredTrim()
            evictBackgroundSurfaces(using: splitTreesByPath)
        }
    }

    /// Counts a surface created without a Mac-window selection (for example,
    /// web and CLI worktree creation) without pretending the user selected it.
    /// A never-selected worktree is least recent and may evict itself when the
    /// existing selected set already fills the budget; zmx keeps its process
    /// alive for later reattachment.
    func noteCreated(
        worktreePath: String,
        splitTreesByPath: [String: SplitTree]
    ) {
        cancelDeferredTrim()
        prune(using: splitTreesByPath)
        if !lru.contains(worktreePath) {
            lru.append(worktreePath)
        }
        evictBackgroundSurfaces(using: splitTreesByPath)
    }

    func trim(using splitTreesByPath: [String: SplitTree]) {
        cancelDeferredTrim()
        prune(using: splitTreesByPath)
        evictBackgroundSurfaces(using: splitTreesByPath)
    }

    private func prune(using splitTreesByPath: [String: SplitTree]) {
        lru.removeAll { !splitTreesByPath.keys.contains($0) }
    }

    private struct BackgroundCandidate {
        let path: String
        let leaves: [PaneSlotID]
        let residentPanes: Int
        let bytes: Int
    }

    private func budgetAccounting(using splitTreesByPath: [String: SplitTree]) -> (
        panes: Int,
        backgroundBytes: Int,
        background: [BackgroundCandidate]
    ) {
        var panes = 0
        var backgroundBytes = 0
        var background: [BackgroundCandidate] = []
        for path in lru {
            guard let tree = splitTreesByPath[path] else { continue }
            let leaves = tree.allLeaves
            var bytes = 0
            var residentPanes = 0
            for leaf in leaves {
                guard let cost = retainedBytes(leaf) else { continue }
                residentPanes += 1
                bytes += cost
            }
            panes += residentPanes
            if !isPresented(path) {
                backgroundBytes += bytes
                background.append(BackgroundCandidate(path: path, leaves: leaves, residentPanes: residentPanes, bytes: bytes))
            }
        }
        return (panes, backgroundBytes, background)
    }

    private func evictBackgroundSurfaces(using splitTreesByPath: [String: SplitTree], underPressure: Bool = false) {
        var (panes, backgroundBytes, background) = budgetAccounting(using: splitTreesByPath)
        for item in background.reversed() {
            guard underPressure || lru.count > capacity || panes > paneCapacity || backgroundBytes > byteCapacity else { break }
            lru.removeAll { $0 == item.path }
            panes -= item.residentPanes
            backgroundBytes -= item.bytes
            // Every leaf in an evicted worktree reattaches to its session,
            // including panes with no native surface at the time of eviction.
            for leaf in item.leaves { onEvict(leaf) }
        }
    }

    private func nextBackgroundEvictionCandidate(using splitTreesByPath: [String: SplitTree]) -> BackgroundCandidate? {
        let (panes, backgroundBytes, background) = budgetAccounting(using: splitTreesByPath)
        guard lru.count > capacity || panes > paneCapacity || backgroundBytes > byteCapacity else { return nil }
        return background.last
    }

    private func runStaggeredEviction(generation: UInt64) async {
        var inProgress: (path: String, evicted: Set<PaneSlotID>)?
        while !Task.isCancelled, deferredTrimGeneration == generation {
            let trees = currentTrees?() ?? fallbackTrees
            prune(using: trees)

            if var current = inProgress {
                guard !isPresented(current.path), lru.contains(current.path),
                      let liveLeaves = trees[current.path]?.allLeaves else {
                    inProgress = nil
                    continue
                }
                let remaining = liveLeaves.filter { !current.evicted.contains($0) }
                guard let leaf = remaining.first else {
                    lru.removeAll { $0 == current.path }
                    inProgress = nil
                    continue
                }
                current.evicted.insert(leaf)
                let isLastLeaf = remaining.count == 1
                inProgress = isLastLeaf ? nil : current
                let wasResident = retainedBytes(leaf) != nil
                onEvict(leaf)
                if isLastLeaf, deferredTrimGeneration == generation {
                    let latestLeaves = (currentTrees?() ?? fallbackTrees)[current.path]?.allLeaves ?? []
                    if latestLeaves.allSatisfy({ current.evicted.contains($0) }) {
                        lru.removeAll { $0 == current.path }
                    } else {
                        inProgress = current
                    }
                }
                if wasResident {
                    guard await pauseBetweenEvictions(generation: generation) else { return }
                }
                continue
            }

            guard let victim = nextBackgroundEvictionCandidate(using: trees) else {
                return
            }
            if victim.leaves.isEmpty {
                lru.removeAll { $0 == victim.path }
                continue
            }
            inProgress = (victim.path, [])
        }
    }

    private func pauseBetweenEvictions(generation: UInt64) async -> Bool {
        if evictionStaggerDelay > .zero {
            do { try await Task.sleep(for: evictionStaggerDelay) } catch { return false }
        } else {
            await Task.yield()
        }
        return !Task.isCancelled && deferredTrimGeneration == generation
    }
}
