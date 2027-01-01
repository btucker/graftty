import SwiftUI

/// The terminal drawer's button: a bottom panel, because the terminal icon
/// marks a mode in `AgentViewSwitch`.
public enum TerminalDrawerIcon {
    public static let symbol = "rectangle.bottomthird.inset.filled"

    /// For a button that stays in place while the drawer opens and closes.
    public static func symbol(isOpen: Bool) -> String { isOpen ? symbol : "rectangle.split.1x2" }
}

public extension View {
    /// Make gaps clickable while allowing individual controls to handle their own clicks.
    func terminalDrawerHitArea(onToggle: @escaping () -> Void) -> some View {
        contentShape(Rectangle()).onTapGesture(perform: onToggle)
    }
}
