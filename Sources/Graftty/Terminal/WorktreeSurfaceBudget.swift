import Foundation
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

    private var pressureSource: DispatchSourceMemoryPressure?

    func observeMemoryPressure(splitTrees: @escaping @MainActor () -> [String: SplitTree]) {
        currentTrees = splitTrees
        pressureSource?.cancel()
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak self] in
            self?.trimForMemoryPressure(using: splitTrees())
        }
        pressureSource = source
        source.resume()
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
        var background: [(path: String, leaves: [PaneSlotID], bytes: Int)] = []
        for path in lru {
            guard let tree = splitTreesByPath[path] else { continue }
            var bytes = 0
            let leaves = tree.allLeaves.filter {
                guard let cost = retainedBytes($0) else { return false }
                bytes += cost
                return true
            }
            panes += leaves.count
            if !isPresented(path) {
                backgroundBytes += bytes
                background.append((path, leaves, bytes))
            }
        }
        for item in background.reversed() {
            guard underPressure || lru.count > capacity || panes > paneCapacity || backgroundBytes > byteCapacity else { break }
            lru.removeAll { $0 == item.path }
            panes -= item.leaves.count
            backgroundBytes -= item.bytes
            for leaf in item.leaves { onEvict(leaf) }
        }
    }
}
