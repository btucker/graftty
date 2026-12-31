import GrafttyCommandUI
import SwiftUI

/// The notice about a change of mode, in the active window only.
struct WorkspaceAgentViewNotice: View {
    let windows: WorkspaceWindows
    let window: WorkspaceWindowSelection
    var views = AgentViewStore.shared
    let theme: GhosttyTheme

    var body: some View {
        if windows.active === window {
            AgentViewNotice(store: views).foregroundStyle(theme.foreground)
        }
    }
}
