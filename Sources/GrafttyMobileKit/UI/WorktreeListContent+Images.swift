#if canImport(UIKit)
import GrafttyCommandUI
import GrafttyProtocol
import OSLog
import SwiftUI

private let projectIconLogger = Logger(subsystem: "com.quotably.graftty", category: "project-icon")

extension WorktreeListContent {
    /// Image fetches run outside the list's tasks: the screens pushed above it
    /// draw from the same caches, and a push cancels this view's tasks (IOS-4.64).
    static func loadProjectIcons(_ projects: [SidebarProject], into cache: ProjectIconCache,
                                 fetch: @escaping @MainActor (SidebarProject, String) async -> Data?) {
        let pending = projects.compactMap { project -> (SidebarProject, String)? in
            guard project.isAvailable, let revision = project.iconRevision else { return nil }
            return (project, revision)
        }
        guard !pending.isEmpty else { return }
        Task {
            await withTaskGroup(of: Void.self) { group in
                var iterator = pending.makeIterator()
                for _ in 0..<4 {
                    guard let (project, revision) = iterator.next() else { break }
                    group.addTask { @MainActor in
                        await cache.load(for: project) { await fetch(project, revision) }
                    }
                }
                while await group.next() != nil {
                    guard let (project, revision) = iterator.next() else { continue }
                    group.addTask { @MainActor in
                        await cache.load(for: project) { await fetch(project, revision) }
                    }
                }
            }
        }
    }

    /// Like project icons, drawings load outside the list's tasks (IOS-4.65).
    static func loadDrawings(_ worktrees: [WorktreePanes], into cache: WorktreeDrawingCache,
                             fetch: @escaping @MainActor (WorktreePanes, String) async -> Data?) {
        let pending = worktrees.compactMap { worktree -> (WorktreePanes, String)? in
            guard case .drawing(let revision, _) = worktree.iconIdentity, cache.images[revision] == nil else { return nil }
            return (worktree, revision)
        }
        guard !pending.isEmpty else { return }
        Task {
            await withTaskGroup(of: Void.self) { group in
                var iterator = pending.makeIterator()
                for _ in 0..<4 {
                    guard let (worktree, revision) = iterator.next() else { break }
                    group.addTask { @MainActor in
                        await cache.load(revision: revision) { await fetch(worktree, revision) }
                    }
                }
                while await group.next() != nil {
                    guard let (worktree, revision) = iterator.next() else { continue }
                    group.addTask { @MainActor in
                        await cache.load(revision: revision) { await fetch(worktree, revision) }
                    }
                }
            }
        }
    }

    static func fetchIcon(_ request: WorktreeManagementRequest, using provider: RemoteConnectionProvider?) async -> Data? {
        do {
            let response = try await RelayedWorktreeManagementClient.send(request, using: provider)
            if case .icon(let data) = response { return data }
            projectIconLogger.error("icon refused: \(String(describing: response), privacy: .public)")
        } catch {
            projectIconLogger.error("icon fetch failed: \(String(describing: error), privacy: .public)")
        }
        return nil
    }
}
#endif
