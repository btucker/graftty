import GrafttyProtocol
import SwiftUI

enum WorktreeDetailPolicy {
    static func accepts(_ row: WorktreePanes, after displayed: WorktreePanes) -> Bool {
        guard displayed.showsCreationProgress else { return true }
        if row.state == .running, row.creationProgress == nil { return true }
        return row.creationProgress?.operationID == displayed.creationProgress?.operationID
    }

    static func suspendsPreviews(scene: ScenePhase, gateUnlocked: Bool, hasLayout: Bool) -> Bool {
        !gateUnlocked || !hasLayout || LiveSessionReadiness.shouldSuspendTransport(scene: scene)
    }
}

#if canImport(UIKit)
import GrafttyCommandUI
import UIKit

/// Second "inside a host" screen — shows the split-faithful tree of
/// panes for the selected worktree. Tapping a pane tile pushes a
/// `SessionStep` onto the navigation stack which opens that pane's
/// terminal fullscreen.
public struct WorktreeDetailView: View {
    public let host: Host
    public let worktree: WorktreePanes
    public let onSelectPane: (_ sessionName: String) -> Void
    let sidebarNavigation: SidebarNavigationState?
    private var context: SidebarWorktreeContext {
        sidebarNavigation?.worktreeContext(currentWorktree) ?? SidebarWorktreeContext(worktree: currentWorktree)
    }
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.biometricGate) private var gate
    /// Resolves the per-host `RemoteHostConnection` for the preview pool
    /// so pane previews ride SSH-over-WebRTC when `host` is paired,
    /// failing closed when no authenticated channel is available.
    @Environment(\.remoteConnectionCoordinator) private var coordinator
    @Environment(\.multiHostFeed) private var feed

    @State private var liveCreation: CreationSnapshot?
    private var creationIdentity: CreationIdentity {
        .init(hostID: host.id, path: worktree.path, operationID: worktree.creationProgress?.operationID)
    }
    private var baseWorktree: WorktreePanes {
        if let liveCreation, liveCreation.identity == creationIdentity { return liveCreation.worktree }
        return worktree
    }
    private var currentWorktree: WorktreePanes {
        feed?.hydrated(baseWorktree, on: host.id) ?? baseWorktree
    }

    @State private var baseConfig: String?
    @State private var baseConfigHostID: UUID?
    @State private var preferredStyle: UIUserInterfaceStyle = .unspecified
    @State private var previews: PanePreviewClientPool<SessionClient>?

    public init(
        host: Host,
        worktree: WorktreePanes,
        sidebarNavigation: SidebarNavigationState? = nil,
        onSelectPane: @escaping (_ sessionName: String) -> Void
    ) {
        self.host = host
        self.worktree = worktree
        self.sidebarNavigation = sidebarNavigation
        self.onSelectPane = onSelectPane
    }

    private var theme: GhosttyThemeColors {
        GhosttyThemeColors(parsingConfigText: (baseConfigHostID == host.id ? baseConfig : nil) ?? "")
    }
    /// IOS-4.55: worktrees with agents get agent cards instead of pane tiles.
    private var overview: MobileWorktreeOverview? {
        guard !currentWorktree.showsCreationProgress,
              CompactTerminalPresentation.agentWorkspace(path: currentWorktree.path, rows: [currentWorktree], fallback: nil) != nil
        else { return nil }
        return MobileWorktreeOverview(worktree: currentWorktree, context: context)
    }

    public var body: some View {
        content
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if !currentWorktree.showsCreationProgress && !currentWorktree.isDeletedOnDisk {
                    MobileNewAgentMenu(host: host, worktree: worktree.path, onSelect: onSelectPane)
                }
                WorktreePreviewMenu(host: host, worktree: worktree.path, theme: theme)
            }
        }
        .navigationTitle(currentWorktree.showsCreationProgress ? currentWorktree.displayName : "")
        .navigationBarTitleDisplayMode(.inline)
        // Follow this worktree's row in the shared feed, rather than freezing
        // the navigation destination's initial snapshot or opening a terminal
        // early, while the screen is active and unlocked.
        .modifier(FollowsFeed(
            isFollowing: LiveSessionReadiness.isActive(scene: scenePhase, gateUnlocked: gate.isUnlocked),
            read: { [hostID = host.id, path = worktree.path] in $0.state.presentedRows(of: hostID).first { $0.path == path } },
            apply: { applyObservedRow($0 ?? nil) }))
        .task(id: DetailFetchKey(
            hostID: host.id,
            worktreePath: baseWorktree.path,
            detailRevision: baseWorktree.sidebar?.detailRevision,
            isReady: LiveSessionReadiness.isActive(scene: scenePhase, gateUnlocked: gate.isUnlocked),
            isLive: feed?.isLive(host.id) == true
        )) {
            guard LiveSessionReadiness.isActive(scene: scenePhase, gateUnlocked: gate.isUnlocked),
                  feed?.isLive(host.id) == true else { return }
            await feed?.ensureDetailLoaded(for: baseWorktree, on: host)
        }
        .task(id: ConfigurationKey(
            hostID: host.id,
            isReady: LiveSessionReadiness.isActive(
                scene: scenePhase,
                gateUnlocked: gate.isUnlocked
            )
        )) {
            guard LiveSessionReadiness.isActive(
                scene: scenePhase,
                gateUnlocked: gate.isUnlocked
            ) else { return }
            if baseConfigHostID != host.id {
                baseConfigHostID = host.id
                baseConfig = nil
            }
            // Preserve an already-loaded config across lifecycle rekeys. A
            // nil value means an earlier fetch was canceled before it could
            // safely publish, so foregrounding should try again.
            guard baseConfig == nil else { return }
            let text = await coordinator?
                .presentation(for: host)?
                .ghosttyConfig
            guard !Task.isCancelled,
                  LiveSessionReadiness.isActive(
                      scene: scenePhase,
                      gateUnlocked: gate.isUnlocked
                  )
            else { return }
            preferredStyle = GhosttyConfigFetcher.preferredInterfaceStyle(for: text)
            baseConfig = text ?? ""
        }
        // Re-keys on layout / scene-phase / gate transitions. Transient
        // `.inactive` phases preserve live transport; `.background` suspends
        // transport without releasing preview surfaces, and `.active +
        // unlocked` resumes those same clients.
        .task(id: PoolKey(layout: currentWorktree.layout, showsCreationProgress: currentWorktree.showsCreationProgress, usesOverview: overview != nil,
                         scene: scenePhase, gateUnlocked: gate.isUnlocked)) {
            await driveLifecycle()
        }
        .onDisappear {
            // A compact NavigationStack push temporarily removes this view
            // from the window. Preserve the preview clients so returning does
            // not manufacture four fresh Ghostty surfaces at once; the pool
            // dies with this view when it is actually popped.
            previews?.suspendAll()
        }
    }

    @ViewBuilder
    private var content: some View {
        if let overview {
            ScrollView {
                VStack(spacing: 0) {
                    if currentWorktree.isDeletedOnDisk { MobileDeletedWorktreeNotice(host: host, worktree: currentWorktree, theme: theme) }
                    MobileWorktreeIdentityHeader(worktree: currentWorktree, purpose: overview.purpose, theme: theme)
                    MobileWorktreeOverviewView(host: host, path: currentWorktree.path, overview: overview, theme: theme, onSelect: onSelectPane)
                }
            }
            .background(alignment: .top) { MobileWorktreeHeaderWash(worktree: currentWorktree, theme: theme) }
            .background(theme.background.ignoresSafeArea())
            .environment(\.colorScheme, theme.isDark ? .dark : .light)
            .toolbarBackground(.hidden, for: .navigationBar)
        } else {
            VStack(spacing: 0) {
                if !currentWorktree.showsCreationProgress {
                    MobileWorktreeIdentityHeader(worktree: currentWorktree,
                        purpose: MobileWorktreeOverview(worktree: currentWorktree, context: context).purpose, theme: theme)
                }
                if currentWorktree.isDeletedOnDisk, currentWorktree.keepsContentAfterDeletion {
                    MobileDeletedWorktreeNotice(host: host, worktree: currentWorktree, theme: theme)
                }
                paneContent
            }
            .background(alignment: .top) {
                if !currentWorktree.showsCreationProgress { MobileWorktreeHeaderWash(worktree: currentWorktree, theme: theme) }
            }
        }
    }


    @ViewBuilder
    private var paneContent: some View {
        Group {
            if currentWorktree.showsCreationProgress {
                MobileCreationDetailView(host: host, worktree: currentWorktree)
            } else if currentWorktree.isDeletedOnDisk, !currentWorktree.keepsContentAfterDeletion {
                MobileDeletedWorktreeNotice(host: host, worktree: currentWorktree, theme: theme)
            } else if let layout = currentWorktree.layout {
                PaneLayoutView(
                    layout: layout,
                    baseConfig: baseConfig,
                    previewClient: { previews?.clients[$0] },
                    preferredInterfaceStyle: preferredStyle
                ) { sessionName in
                    onSelectPane(sessionName)
                }
            } else {
                ContentUnavailableView {
                    Label("No active agents", systemImage: "terminal")
                } actions: {
                    MobileNewAgentMenu(host: host, worktree: worktree.path, onSelect: onSelectPane)
                }
            }
        }

    }

    private struct CreationIdentity: Hashable {
        let hostID: UUID
        let path: String
        let operationID: String?
    }

    private struct CreationSnapshot {
        let identity: CreationIdentity
        let worktree: WorktreePanes
    }

    private func applyObservedRow(_ row: WorktreePanes?) {
        guard let row else { return }
        let displayed = currentWorktree
        guard WorktreeDetailPolicy.accepts(row, after: displayed) else { return }
        liveCreation = CreationSnapshot(identity: creationIdentity, worktree: row)
        if displayed.showsCreationProgress, !row.showsCreationProgress, row.state == .running,
           row.layout?.isLeaf == true, let pane = row.layout?.leaves.first {
            onSelectPane(pane.sessionName)
        }
    }

    private struct PoolKey: Hashable {
        let layout: PaneLayoutNode?
        let showsCreationProgress: Bool
        let usesOverview: Bool
        let scene: ScenePhase
        let gateUnlocked: Bool
    }

    private struct ConfigurationKey: Hashable {
        let hostID: UUID
        let isReady: Bool
    }

    private struct DetailFetchKey: Equatable {
        let hostID: UUID
        let worktreePath: String
        let detailRevision: String?
        let isReady: Bool
        let isLive: Bool
    }

    private func driveLifecycle() async {
        guard !Task.isCancelled else { return }
        if WorktreeDetailPolicy.suspendsPreviews(scene: scenePhase, gateUnlocked: gate.isUnlocked,
                                                hasLayout: !currentWorktree.showsCreationProgress && currentWorktree.layout != nil) {
            previews?.suspendAll()
            // RootView's coordinator access gate tears down the negotiated
            // connection on the same `.background` transition. Each preserved
            // client re-resolves a fresh connection when resumed.
            return
        }
        guard LiveSessionReadiness.isActive(scene: scenePhase, gateUnlocked: gate.isUnlocked) else { return }
        guard !currentWorktree.showsCreationProgress, let layout = currentWorktree.layout else { return }
        // IOS-4.55: agent cards render from metadata, not live pane previews.
        guard overview == nil else {
            previews?.stopAll()
            previews = nil
            return
        }
        // IOS-4.14: skip the preview terminal pool for single-pane worktrees.
        guard !layout.isLeaf else {
            previews?.stopAll()
            previews = nil
            return
        }
        if previews == nil {
            // The factory below re-resolves `coordinator.connection(for:)`
            // on EVERY dial (not once at pool-construction time) — the
            // same per-dial provider `SessionClient.live` uses for the
            // fullscreen path. That's what keeps a background→foreground
            // cycle from reusing a stale, already-invalidated connection:
            // each resumed `SessionClient` asks the coordinator fresh rather
            // than retaining the previous authenticated connection.
            previews = PanePreviewClientPool { [coordinator, host] sessionName in
                SessionClient.live(
                    sessionName: sessionName,
                    role: .preview,
                    remoteConnectionProvider: makeRemoteConnectionProvider(coordinator: coordinator, host: host, sessionName: sessionName)
                )
            }
        }
        previews?.update(layout: layout)
        previews?.resumeAll()
    }
}
#endif
