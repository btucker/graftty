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
            guard project.isAvailable, let revision = project.iconRevision,
                  cache.needsLoad(for: project) else { return nil }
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
                             fetch: @escaping @MainActor (WorktreePanes, String) async -> WorktreeDrawingCache.FetchedDrawing?) {
        var seenRevisions: Set<String> = []
        let pending = worktrees.compactMap { worktree -> (WorktreePanes, String)? in
            guard case .drawing(let revision, _) = worktree.iconIdentity,
                  cache.needsLoad(revision: revision),
                  seenRevisions.insert(revision).inserted else { return nil }
            return (worktree, revision)
        }
        guard !pending.isEmpty else { return }
        Task {
            await withTaskGroup(of: Void.self) { group in
                var iterator = pending.makeIterator()
                for _ in 0..<4 {
                    guard let (worktree, revision) = iterator.next() else { break }
                    group.addTask { @MainActor in
                        await cache.loadFetched(revision: revision) { await fetch(worktree, revision) }
                    }
                }
                while await group.next() != nil {
                    guard let (worktree, revision) = iterator.next() else { continue }
                    group.addTask { @MainActor in
                        await cache.loadFetched(revision: revision) { await fetch(worktree, revision) }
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

    /// Fetches a worktree drawing as compact SVG + hue and renders locally on iOS,
    /// falling back transparently to host-rendered PNG on older hosts or render errors.
    static func fetchWorktreeDrawing(
        worktreeID: String,
        revision: String,
        using provider: RemoteConnectionProvider?
    ) async -> WorktreeDrawingCache.FetchedDrawing? {
        do {
            let response = try await RelayedWorktreeManagementClient.send(
                .worktreeIcon(worktreeID: worktreeID, revision: revision, preferSVG: true),
                using: provider
            )
            switch response {
            case .worktreeDrawing(let svg, let hue):
                if let png = await Task.detached(priority: .userInitiated, operation: {
                    WorktreeDrawingLocalRenderer.renderPNG(svg: svg, hue: hue, expectedRevision: revision)
                }).value {
                    return .locallyRenderedPNG(png)
                }
                return await fetchIcon(
                    .worktreeIcon(worktreeID: worktreeID, revision: revision, preferSVG: false),
                    using: provider
                ).map(WorktreeDrawingCache.FetchedDrawing.remotePNG)
            case .icon(let data):
                return data.map(WorktreeDrawingCache.FetchedDrawing.remotePNG)
            default:
                projectIconLogger.error("drawing refused: \(String(describing: response), privacy: .public)")
                return nil
            }
        } catch {
            projectIconLogger.error("drawing fetch failed: \(String(describing: error), privacy: .public)")
            return nil
        }
    }
}
#endif
