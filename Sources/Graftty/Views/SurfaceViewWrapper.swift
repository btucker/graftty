import SwiftUI
import AppKit
import GhosttyKit

/// Keeps native terminal sizing independent from the pane while following.
struct SurfaceViewWrapper: NSViewRepresentable {
    let handle: SurfaceHandle
    let theme: GhosttyTheme
    let onFocusTerminal: () -> Void

    var onExplainSelection: ((String) -> Void)? = nil

    func makeNSView(context: Context) -> MacFollowerTerminalView {
        let terminal = handle.view as! SurfaceNSView
        let view = MacFollowerTerminalView(
            terminalView: terminal,
            metrics: { [weak handle] in handle?.queryGridSize() ?? ghostty_surface_size_s() },
            makeHistorySurface: { [weak handle] view, scale in
                handle?.makeFollowerHistorySurface(in: view, scale: scale)
            }
        )
        handle.followerPresentation = view
        view.onFocusTerminal = onFocusTerminal
        view.onExplainSelection = onExplainSelection
        view.theme = theme
        view.showsFollowerChrome = handle.showsFollowerChrome
        view.followerGrid = handle.presentationGrid
        view.updateScrollbar(handle.followerScrollbar)
        return view
    }

    func updateNSView(_ view: MacFollowerTerminalView, context: Context) {
        applyUpdate(to: view)
    }

    func applyUpdate(to view: MacFollowerTerminalView) {
        view.onFocusTerminal = onFocusTerminal
        view.onExplainSelection = onExplainSelection
        if view.theme != theme {
            view.theme = theme
        }
        let nextChrome = handle.showsFollowerChrome
        if view.showsFollowerChrome != nextChrome {
            view.showsFollowerChrome = nextChrome
        }
        let nextGrid = handle.presentationGrid
        if view.followerGrid != nextGrid {
            view.followerGrid = nextGrid
        }
    }
}
