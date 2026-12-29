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

/// Holds the panel's position. Only `isPresented` changes when the panel comes or goes, so views
/// that read it are not rebuilt for each step of a drag.
@MainActor @Observable
final class MobileContextDrawerModel {
    private(set) var isPresented = false
    private(set) var state = MobileContextDrawerState.closed

    func update(_ state: MobileContextDrawerState) {
        if state != self.state { self.state = state }
        if state.isPresented != isPresented { isPresented = state.isPresented }
    }
}

/// Moves the panel with the finger. It alone reads the drag, so the panel's content stays as built.
private struct MobileContextDrawerSlide: ViewModifier {
    let model: MobileContextDrawerModel
    let width: CGFloat
    @Environment(\.layoutDirection) private var layoutDirection

    func body(content: Content) -> some View {
        content.offset(x: hidden * (layoutDirection == .rightToLeft ? -1 : 1))
    }

    /// Opening and closing without a finger are the panel's transition.
    private var hidden: CGFloat {
        if case .dragging(let shown, _) = model.state { width - shown } else { 0 }
    }
}

private struct MobileContextDrawerScrim: View {
    let model: MobileContextDrawerModel
    let width: CGFloat

    var body: some View { Color.black.opacity(0.25 * shownFraction).ignoresSafeArea() }

    private var shownFraction: CGFloat {
        if case .dragging(let shown, _) = model.state, width > 0 { shown / width } else { 1 }
    }
}

/// An edge gesture and an explicit button share a drawer without remounting the terminal.
struct MobileWorktreeContextDrawer: ViewModifier {
    enum Dismissal {
        /// Back to the page, with its keyboard.
        case toPage
        /// On to another agent or sheet, or to read a message.
        case elsewhere
    }

    var theme: GhosttyThemeColors = .fallback
    /// The phone's sidebar of the worktree's panel and agent cards. It receives the drawer's close action.
    var sidebar: ((@escaping (Dismissal) -> Void) -> AnyView)? = nil
    /// Opening the sidebar is an arrival in this worktree and closing it a departure (CONTEXT-113).
    var departureKey: String? = nil
    @Environment(\.biometricGate) private var gate
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openWorktreeContext) private var inheritedOpen
    @Environment(\.worktreeContextActions) private var contextActions
    @State private var model = MobileContextDrawerModel()
    @State private var keyboard = KeyboardFocusMemory()
    /// The worktree the open sidebar's visit belongs to, so closing ends that visit.
    @State private var openedDepartureKey: String?
    @State private var width: CGFloat = 0

    private var panelWidth: CGFloat { MobileContextDrawerGesture.panelWidth(in: width) }

    func body(content: Content) -> some View {
        content
            // A modifier with no sidebar keeps an enclosing drawer's action.
            .environment(\.openWorktreeContext, isAvailable ? open : inheritedOpen)
            .environment(\.scrollbackRailAcceptsTouches, !model.isPresented)
            .accessibilityHidden(model.isPresented)
            .background {
                GeometryReader { geometry in
                    Color.clear
                        .onAppear { width = geometry.size.width }
                        .onChange(of: geometry.size.width) { _, value in width = value }
                }
            }
            .background {
                MobileContextDrawerPan(isEnabled: isAvailable && gate?.state != .locked, isOpen: model.isPresented, onEvent: drag)
            }
            .overlay {
                ZStack(alignment: .trailing) {
                    if model.isPresented, let sidebar {
                        MobileContextDrawerScrim(model: model, width: panelWidth)
                            .contentShape(Rectangle())
                            .onTapGesture { close(.toPage) }
                            .accessibilityLabel("Close sidebar")
                            .accessibilityAddTraits(.isButton)
                            .transition(.opacity)
                        sidebar(close)
                            .environment(\.worktreeContextActions, navigationActions)
                            .accessibilityAddTraits(.isModal)
                            .frame(width: panelWidth)
                            .frame(maxHeight: .infinity)
                            .environment(\.colorScheme, theme.isDark ? .dark : .light)
                            .shadow(color: .black.opacity(0.2), radius: 18, x: -4)
                            .modifier(MobileContextDrawerSlide(model: model, width: panelWidth))
                            .transition(reduceMotion ? .opacity : .move(edge: .trailing))
                    }
                }
                .accessibilityAction(.escape) { close(.toPage) }
            }
            .onChange(of: scenePhase) { _, phase in if phase != .active { close(.elsewhere) } }
            .onChange(of: gate?.state) { _, state in if state == .locked { close(.elsewhere) } }
            .onChange(of: isAvailable) { _, available in if !available { close(.elsewhere) } }
    }

    private var isAvailable: Bool { sidebar != nil }

    private var navigationActions: WorktreeContextActions? {
        contextActions.map { actions in
            WorktreeContextActions(openWorktree: { path, source in
                guard actions.openWorktree(path, source) else { return false }
                close(.elsewhere)
                return true
            }, revealInTerminal: actions.revealInTerminal.map { reveal in
                { request in
                    // The drawer covers the terminal, so close it once the pane has scrolled.
                    guard await reveal(request) else { return false }
                    close(.elsewhere)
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
        settle(.open)
    }

    private func close(_ dismissal: Dismissal) { settle(.closed, dismissal) }

    private func drag(_ event: MobileContextDrawerPan.Event) {
        var state = model.state
        switch event {
        case .began:
            state.beginDrag(width: panelWidth)
            model.update(state)
        case .moved(let inward):
            state.drag(inward: inward, width: panelWidth)
            model.update(state)
        case .ended(let speed):
            state.endDrag(inwardSpeed: speed, width: panelWidth)
            settle(state)
        case .cancelled:
            state.cancelDrag()
            settle(state)
        }
    }

    /// The one place a visit begins or ends, so an abandoned drag is neither (CONTEXT-113).
    private func settle(_ state: MobileContextDrawerState, _ dismissal: Dismissal = .toPage) {
        let wasVisit = model.state.isVisit
        withAnimation(.easeOut(duration: reduceMotion ? 0 : 0.22)) { model.update(state) }
        if state.isVisit, !wasVisit {
            keyboard.resign()
            openedDepartureKey = departureKey
            if let departureKey { WorktreeDepartureStore.shared.arrived(at: departureKey) }
        } else if wasVisit, !state.isVisit {
            if let openedDepartureKey { WorktreeDepartureStore.shared.left(openedDepartureKey) }
            openedDepartureKey = nil
            switch dismissal {
            case .toPage: keyboard.restore()
            case .elsewhere: keyboard.forget()
            }
        }
    }
}
#endif
