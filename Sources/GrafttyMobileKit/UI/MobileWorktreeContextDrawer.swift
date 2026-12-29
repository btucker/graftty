#if canImport(UIKit)
import GrafttyCommandUI
import GrafttyProtocol
import SwiftUI

private struct OpenWorktreeContextKey: EnvironmentKey {
    static let defaultValue: (() -> Void)? = nil
}

extension Host {
    /// The owning host and the worktree's path, for where the user left it on this phone (CONTEXT-113).
    func departureKey(worktreePath: String) -> String {
        WorktreeDepartureStore.key(host: remoteDeviceID?.value ?? id.uuidString, worktreePath: worktreePath)
    }
}

extension EnvironmentValues {
    var openWorktreeContext: (() -> Void)? {
        get { self[OpenWorktreeContextKey.self] }
        set { self[OpenWorktreeContextKey.self] = newValue }
    }
}

/// An edge gesture and an explicit button share a drawer without remounting the terminal.
struct MobileWorktreeContextDrawer: ViewModifier {
    var theme: GhosttyThemeColors = .fallback
    /// The phone's sidebar of the worktree's panel and agent cards. It receives the drawer's close action.
    var sidebar: ((@escaping () -> Void) -> AnyView)? = nil
    /// Opening the sidebar is an arrival in this worktree and closing it a departure (CONTEXT-113).
    var departureKey: String? = nil
    @Environment(\.biometricGate) private var gate
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openWorktreeContext) private var inheritedOpen
    @Environment(\.worktreeContextActions) private var contextActions
    @State private var isPresented = false
    /// The worktree the open sidebar's visit belongs to, so closing ends that visit.
    @State private var openedDepartureKey: String?
    @State private var width: CGFloat = 0

    func body(content: Content) -> some View {
        content
            // A modifier with no sidebar keeps an enclosing drawer's action.
            .environment(\.openWorktreeContext, isAvailable ? open : inheritedOpen)
            .environment(\.scrollbackRailAcceptsTouches, !isPresented)
            .accessibilityHidden(isPresented)
            .background {
                GeometryReader { geometry in
                    Color.clear
                        .onAppear { width = geometry.size.width }
                        .onChange(of: geometry.size.width) { _, value in width = value }
                }
            }
            .simultaneousGesture(DragGesture(minimumDistance: 20).onEnded { value in
                guard isAvailable, !isPresented else { return }
                if MobileContextDrawerGesture.shouldOpen(startX: value.startLocation.x, width: width,
                    x: value.translation.width, y: value.translation.height) { open() }
            })
            .overlay {
                if isPresented, isAvailable {
                    GeometryReader { geometry in
                        ZStack(alignment: .trailing) {
                            Color.black.opacity(0.25)
                                .contentShape(Rectangle())
                                .onTapGesture { close() }
                                .accessibilityLabel("Close sidebar")
                                .accessibilityAddTraits(.isButton)
                            Group { if let sidebar { sidebar(close) } }
                            .environment(\.worktreeContextActions, navigationActions)
                            .accessibilityAddTraits(.isModal)
                            .frame(width: min(420, max(0, geometry.size.width - 20)))
                            .frame(maxHeight: .infinity)
                            .environment(\.colorScheme, theme.isDark ? .dark : .light)
                            .shadow(color: .black.opacity(0.2), radius: 18, x: -4)
                        }
                    }
                    .transition(reduceMotion ? .opacity : .move(edge: .trailing))
                    .accessibilityAction(.escape, close)
                }
            }
            .onChange(of: scenePhase) { _, phase in if phase != .active { close() } }
            .onChange(of: gate?.state) { _, state in if state == .locked { close() } }
            .onChange(of: isAvailable) { _, available in if !available { close() } }
    }

    private var isAvailable: Bool { sidebar != nil }

    private var navigationActions: WorktreeContextActions? {
        contextActions.map { actions in
            WorktreeContextActions(openWorktree: { path, source in
                guard actions.openWorktree(path, source) else { return false }
                close()
                return true
            }, revealInTerminal: actions.revealInTerminal.map { reveal in
                { request in
                    // The drawer covers the terminal, so close it once the pane has scrolled.
                    guard await reveal(request) else { return false }
                    close()
                    return true
                }
            }, answerQuestion: actions.answerQuestion.map { answer in
                { [key = openedDepartureKey ?? departureKey] request in
                    // Answering counts the visit (CONTEXT-113).
                    if let key { WorktreeDepartureStore.shared.acted(in: key) }
                    return await answer(request)
                }
            }, questionChat: actions.questionChat, departureKey: openedDepartureKey ?? departureKey,
            dismissNotice: actions.dismissNotice)
        }
    }

    private func open() {
        guard gate?.state != .locked else { return }
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        openedDepartureKey = departureKey
        if let departureKey { WorktreeDepartureStore.shared.arrived(at: departureKey) }
        withAnimation(.easeInOut(duration: reduceMotion ? 0 : 0.22)) { isPresented = true }
    }

    private func close() {
        if isPresented, let openedDepartureKey { WorktreeDepartureStore.shared.left(openedDepartureKey) }
        openedDepartureKey = nil
        withAnimation(.easeInOut(duration: reduceMotion ? 0 : 0.22)) { isPresented = false }
    }
}
#endif
