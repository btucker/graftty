import SwiftUI

/// The terminal drawer's button: a bottom panel, because the terminal icon
/// marks a mode in `AgentViewSwitch`.
public enum TerminalDrawerIcon {
    public static let symbol = "rectangle.bottomthird.inset.filled"
}

public extension View {
    /// Make gaps clickable while allowing individual controls to handle their own clicks.
    func terminalDrawerHitArea(onToggle: @escaping () -> Void) -> some View {
        contentShape(Rectangle()).onTapGesture(perform: onToggle)
    }
}
