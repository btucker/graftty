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
    private let retainedBytes: (PaneSlotID) -> Int?
    private let onEvict: @MainActor (PaneSlotID) -> Void
    var isPresented: (String) -> Bool = { _ in false }

    private var currentTrees: (@MainActor () -> [String: SplitTree])?
    private var trimScheduled = false

    func hiddenHistoryDidGrow() {
        guard let currentTrees, !trimScheduled else { return }
        trimScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            trimScheduled = false
            trim(using: currentTrees())
        }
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
        prune(using: splitTrees)
        evictBackgroundSurfaces(using: splitTrees, underPressure: true)
    }

    /// Most-recently-used first.
    private(set) var lru: [String] = []

    init(capacity: Int = 4, paneCapacity: Int = 8, byteCapacity: Int = 96 * 1024 * 1024,
         retainedBytes: @escaping (PaneSlotID) -> Int? = { _ in 0 }, onEvict: @escaping @MainActor (PaneSlotID) -> Void) {
        self.capacity = capacity
        self.paneCapacity = paneCapacity
        self.byteCapacity = byteCapacity
        self.retainedBytes = retainedBytes
        self.onEvict = onEvict
    }

    func noteSelected(
        worktreePath: String,
        splitTreesByPath: [String: SplitTree]
    ) {
        prune(using: splitTreesByPath)
        lru.removeAll { $0 == worktreePath }
        lru.insert(worktreePath, at: 0)
        evictBackgroundSurfaces(using: splitTreesByPath)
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
        prune(using: splitTreesByPath)
        if !lru.contains(worktreePath) {
            lru.append(worktreePath)
        }
        evictBackgroundSurfaces(using: splitTreesByPath)
    }

    func trim(using splitTreesByPath: [String: SplitTree]) {
        prune(using: splitTreesByPath)
        evictBackgroundSurfaces(using: splitTreesByPath)
    }

    private func prune(using splitTreesByPath: [String: SplitTree]) {
        lru.removeAll { !splitTreesByPath.keys.contains($0) }
    }

    private func evictBackgroundSurfaces(using splitTreesByPath: [String: SplitTree], underPressure: Bool = false) {
        var panes = 0
        var backgroundBytes = 0
        var background: [(path: String, leaves: [PaneSlotID], residentPanes: Int, bytes: Int)] = []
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
                background.append((path, leaves, residentPanes, bytes))
            }
        }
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
}
