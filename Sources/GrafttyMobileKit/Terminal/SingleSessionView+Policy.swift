#if canImport(UIKit)
import GhosttyTerminal
import GrafttyCommandUI
import GrafttyProtocol
import SwiftUI

/// Decisions the fullscreen terminal makes, kept apart from its view so
/// tests can call them directly.
extension SingleSessionView {
    /// IPAD-1.18: fullscreen controls navigation chrome, not display
    /// ownership, so Take Control depends only on the client. AGENT-6.533:
    /// Chat works whoever controls the terminal, so it never offers control.
    static func shouldShowTakeControl(clientCanTakeControl: Bool, showsChat: Bool) -> Bool {
        clientCanTakeControl && !showsChat
    }

    /// AGENT-6.534: a request for control waits, unhandled, while Chat shows.
    static func shouldTakeControlOnOpen(
        requested: Bool, handled: Bool, isPaneFocused: Bool, isLive: Bool, isEligible: Bool, showsChat: Bool
    ) -> Bool {
        requested && !handled && isPaneFocused && isLive && isEligible && !showsChat
    }

    /// IOS-6.13: keyboard chrome appears only for the display owner.
    static func shouldExposeKeyboard(clientIsOwner: Bool) -> Bool {
        clientIsOwner
    }

    static func isTerminalKeyboardEligible(
        clientIsOwner: Bool,
        isPaneFocused: Bool = true,
        keyboardAllowed: Bool = true
    ) -> Bool {
        clientIsOwner && isPaneFocused && keyboardAllowed
    }

    static func handleAgentCompletionSceneChange(
        _ phase: ScenePhase,
        model: AgentCompletionModel,
        transportIsAvailable: Bool
    ) {
        guard phase != .active, model.isActive else { return }
        if phase == .inactive, transportIsAvailable {
            model.invalidateBoundary()
        } else {
            model.cancel(preserveLiteral: false)
        }
    }

    /// `keyboardAllowed` is the terminal's choice. While Chat shows, the
    /// keyboard belongs to its message field.
    static func shouldDismissKeyboard(
        isKeyboardVisible: Bool,
        keyboardAllowed: Bool,
        isPaneFocused: Bool,
        showsChat: Bool = false
    ) -> Bool {
        isPaneFocused && isKeyboardVisible && !keyboardAllowed && !showsChat
    }

    static func showsTerminalScrollbackRail(showsChat: Bool) -> Bool {
        !showsChat
    }

    static func floatingRailTopInset(
        hasFloatingControls: Bool,
        floatingControlsHeight: CGFloat,
        inputRequestHeight: CGFloat,
        topOverlayInset: CGFloat
    ) -> CGFloat {
        let controlsHeight = hasFloatingControls ? floatingControlsHeight : 0
        return max(
            ScrollbackMapLayout.topInset(belowControlsAt: 12, controlsHeight: controlsHeight),
            inputRequestHeight > 0 ? topOverlayInset : 0
        )
    }

    static func chatRailTopInset(
        isEmbeddedPane: Bool,
        hasCompactWorkspace: Bool,
        topSafeAreaInset: CGFloat = 0,
        hasFloatingControls: Bool,
        floatingControlsHeight: CGFloat,
        inputRequestHeight: CGFloat,
        topOverlayInset: CGFloat
    ) -> CGFloat {
        if isEmbeddedPane {
            return inputRequestHeight > 0 ? inputRequestHeight + 8 : 0
        }
        if hasCompactWorkspace {
            return 0
        }
        let controlsHeight = hasFloatingControls ? floatingControlsHeight : 0
        let belowControls = topSafeAreaInset + ScrollbackMapLayout.topInset(belowControlsAt: 12, controlsHeight: controlsHeight)
        let belowBanner = inputRequestHeight > 0 ? max(topOverlayInset, belowControls + inputRequestHeight) : 0
        return max(belowControls, belowBanner)
    }

    static func shouldFocusKeyboardOnOwnerTransition(
        wasOwner: Bool,
        isOwner: Bool,
        keyboardAllowed: Bool
    ) -> Bool {
        !wasOwner && isOwner && keyboardAllowed
    }

    static func shouldSynchronizeViewportOnOwnerTransition(
        wasOwner: Bool,
        isOwner: Bool
    ) -> Bool {
        !wasOwner && isOwner
    }

    static func configByApplyingFontPreference(
        _ preferredFontSize: Float?,
        to baseConfig: String
    ) -> String {
        guard let preferredFontSize else { return baseConfig }
        let clamped = TerminalFontSizeAdjustment.apply(
            steps: 0,
            to: preferredFontSize
        )
        if let configured = GhosttyConfigFetcher.lastFontSize(in: baseConfig),
           abs(configured - Double(clamped)) < 0.0001 {
            return baseConfig
        }
        return MobileTerminalControllerFactory.appendingFontSizeOverride(
            to: baseConfig,
            fontSize: clamped,
            comment: "GrafttyMobile live worktree font size"
        )
    }

    enum ConnectionState: Equatable {
        case connecting
        case live
        case suspended
        case ended

        var presentation: ConnectionPresentation {
            switch self {
            case .connecting:
                return .loading
            case .live, .suspended:
                return .terminal
            case .ended:
                return .ended
            }
        }
    }

    enum ConnectionPresentation: Equatable {
        case loading
        case terminal
        case ended
    }

    /// @spec IPAD-1.40
    /// While an iPad stage pane has no header and its controls are in the toolbar, the application shall reserve no row above the pane, so the stage starts level with the sidebar column.
    static func embeddedHeaderRowHeight(hasHeader: Bool, exportsControls: Bool) -> CGFloat {
        hasHeader || !exportsControls ? 44 : 0
    }

    struct HostRowsReading: Equatable {
        var isLive: Bool
        var rows: [WorktreePanes]
    }

    /// The terminal opens with rows from the list beneath it. Until the feed
    /// first reports the host live, which can take a moment after waking it,
    /// those stay; after that, an unreachable host shows none (IOS-4.76).
    static func hostRows(after reading: HostRowsReading, current: [WorktreePanes],
                         hostReported: Bool) -> (rows: [WorktreePanes], hostReported: Bool) {
        if reading.isLive { return (reading.rows, true) }
        return hostReported ? ([], true) : (current, false)
    }
}

/// Fullscreen routes fill the screen. Contained routes, including embedded
/// iPad panes, respect the header and safe-area bounds supplied by their parent.
struct FullScreenChrome: ViewModifier {
    let enabled: Bool
    var contained = false

    func body(content: Content) -> some View {
        if contained { content.ignoresSafeArea(.keyboard).toolbar(enabled ? .hidden : .automatic, for: .navigationBar) }
        else if enabled {
            content
                .ignoresSafeArea(.all, edges: [.top, .bottom])
                .toolbar(.hidden, for: .navigationBar)
        } else {
            content
                // Standalone regular-width routes keep their edge-to-edge
                // presentation; embedded workspaces use the contained branch.
                .ignoresSafeArea(.container, edges: [.top, .bottom])
                .toolbarBackground(.hidden, for: .navigationBar)
        }
    }
}
#endif
