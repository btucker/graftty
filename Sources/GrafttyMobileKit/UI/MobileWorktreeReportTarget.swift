#if canImport(UIKit)
import SwiftUI
import GrafttyCommandUI
import GrafttyProtocol

@MainActor
struct MobileWorktreeReportContent: View {
    let context: SidebarWorktreeContext
    let onOpen: () async -> Bool
    let onDismiss: () -> Void
    let onClose: () -> Void
    var host: Host? = nil
    nonisolated let remoteConnectionProvider: RemoteConnectionProvider?
    @Environment(\.multiHostFeed) private var feed
    @State private var browserURL: PortPreview?
    @State private var openingPort = false
    @State private var portError: String?
    @State private var portOpenTask: Task<Void, Never>?

    init(context: SidebarWorktreeContext, onOpen: @escaping () async -> Bool,
         onDismiss: @escaping () -> Void, onClose: @escaping () -> Void,
         host: Host? = nil, remoteConnectionProvider: RemoteConnectionProvider? = nil) {
        self.context = context
        self.onOpen = onOpen
        self.onDismiss = onDismiss
        self.onClose = onClose
        self.host = host
        self.remoteConnectionProvider = remoteConnectionProvider
    }

    private struct PortPreview: Identifiable {
        let id = UUID()
        let url: URL
    }

    private var hydratedContext: SidebarWorktreeContext {
        guard let host, let feed else { return context }
        let hydrated = feed.hydrated(context.worktree, on: host.id)
        return context.replacingWorktree(hydrated)
    }

    var body: some View {
        SidebarWorktreeReport(context: hydratedContext, onOpen: onOpen, onDismiss: onDismiss, onClose: onClose,
            onOpenPort: host != nil && remoteConnectionProvider != nil ? { openPort($0) } : nil)
            .mobileAgentLinks(host: host, worktree: hydratedContext.worktree)
            .frame(idealWidth: 380, idealHeight: 440)
            .frame(maxHeight: 600)
            .task(id: "\(host?.id.uuidString ?? "")\u{0}\(context.worktree.path)\u{0}\(context.worktree.sidebar?.detailRevision ?? "")\u{0}\(host.map { feed?.isLive($0.id) == true } ?? false)") {
                guard let host, feed?.isLive(host.id) == true else { return }
                await feed?.ensureDetailLoaded(for: context.worktree, on: host)
            }
            .overlay { if openingPort { ProgressView("Opening port…").padding().background(.regularMaterial, in: Capsule()) } }
            .sheet(item: $browserURL) { preview in
                if let host, let remoteConnectionProvider {
                    HostBrowserView(url: preview.url, host: host, connectionProvider: remoteConnectionProvider)
                }
            }
            .alert("Could not open port", isPresented: Binding(
                get: { portError != nil }, set: { if !$0 { portError = nil } }
            )) { Button("OK") { portError = nil } } message: { Text(portError ?? "") }
            .onDisappear { portOpenTask?.cancel() }
    }

    private func openPort(_ port: WorktreePort) {
        guard !openingPort else { return }
        openingPort = true
        portOpenTask = Task { @MainActor in
            defer { openingPort = false }
            do {
                let url = try await WorktreePortClient.open(port, in: context.worktree) { request in
                    try await RelayedWorktreeManagementClient.send(request, using: remoteConnectionProvider)
                }
                guard !Task.isCancelled else { return }
                browserURL = PortPreview(url: url)
            } catch { if !Task.isCancelled { portError = error.localizedDescription } }
        }
    }
}

/// A sibling of the terminal tap target so preview never also opens a pane.
struct MobileWorktreeReportButton: View {
    let worktreeName: String
    let onReport: () -> Void

    func activate() { onReport() }

    var body: some View {
        Button(action: activate) {
            Image(systemName: "info.circle")
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Show report for \(worktreeName)")
    }
}

/// A row's tap target. Touch and hold belongs to the row's menu (LAYOUT-2.141).
struct MobileWorktreeReportTarget<Content: View>: View {
    @Environment(\.editMode) private var editMode
    let onOpen: () -> Void
    let onReport: () -> Void
    @ViewBuilder let content: () -> Content

    func open() { onOpen() }

    var body: some View {
        content()
            .contentShape(Rectangle())
            .gesture(TapGesture().onEnded { open() },
                     including: editMode?.wrappedValue.isEditing == true ? .none : .all)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { onOpen() }
            .accessibilityAction(named: "Show report") { onReport() }
    }
}

struct MobileWorktreeMoveTarget: Identifiable {
    let id: String
    let label: String
    let needsProjectSetup: Bool
    let action: () -> Void
}

/// What touching and holding a worktree row offers (LAYOUT-2.141).
struct MobileWorktreeRowMenu: View {
    enum Action: Equatable { case dismissRequest, showReport, pin, unpin, autoTrack, rename, moveToHost }

    let context: SidebarWorktreeContext
    let onReport: () -> Void
    let onDismiss: () -> Void
    var onSetPinned: ((Bool) -> Void)? = nil
    var onSetAutoTrack: ((Bool) -> Void)? = nil
    var onRename: (() -> Void)? = nil
    var moveTargets: [MobileWorktreeMoveTarget] = []

    var actions: [Action] {
        var actions: [Action] = []
        if SidebarAttentionDismissal.isAvailable(context) { actions.append(.dismissRequest) }
        actions.append(.showReport)
        let worktree = context.worktree
        if onSetPinned != nil, worktree.repositoryID != nil, MobileWorktreePinDrop.canChangePin(worktree) {
            actions.append(worktree.sidebar?.isPinned == true ? .unpin : .pin)
        }
        if onSetAutoTrack != nil, worktree.repositoryID != nil, worktree.autoTrack != nil { actions.append(.autoTrack) }
        if onRename != nil { actions.append(.rename) }
        if !moveTargets.isEmpty { actions.append(.moveToHost) }
        return actions
    }

    func perform(_ action: Action) {
        switch action {
        case .dismissRequest: onDismiss()
        case .showReport: onReport()
        case .pin: onSetPinned?(true)
        case .unpin: onSetPinned?(false)
        case .autoTrack: if let autoTrack = context.worktree.autoTrack { onSetAutoTrack?(!autoTrack.isEnabled) }
        case .rename: onRename?()
        case .moveToHost: break
        }
    }

    var body: some View {
        ForEach(actions, id: \.self) { action in
            switch action {
            case .dismissRequest:
                Button(SidebarAttentionDismissal.title, systemImage: "bell.slash") { perform(action) }
            case .showReport:
                Button("Show Report", systemImage: "doc.text") { perform(action) }
            case .pin:
                Button("Pin Worktree", systemImage: "pin") { perform(action) }
            case .unpin:
                Button("Unpin Worktree", systemImage: "pin.slash") { perform(action) }
            case .autoTrack:
                if let autoTrack = context.worktree.autoTrack {
                    Toggle(autoTrack.title, isOn: Binding(get: { autoTrack.isEnabled }, set: { _ in perform(action) }))
                }
            case .rename:
                Button("Rename Worktree…", systemImage: "pencil") { perform(action) }
            case .moveToHost:
                Menu {
                    let existing = moveTargets.filter { !$0.needsProjectSetup }
                    let setup = moveTargets.filter(\.needsProjectSetup)
                    ForEach(existing) { target in
                        Button(target.label, action: target.action)
                    }
                    if !existing.isEmpty && !setup.isEmpty {
                        Divider()
                    }
                    ForEach(setup) { target in
                        Button("\(target.label) (Set Up Project…)", action: target.action)
                    }
                } label: {
                    Label("Move Worktree to", systemImage: "arrow.right.arrow.left")
                }
            }
        }
    }
}
#endif
