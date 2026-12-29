import Foundation

/// Subset of Ghostty apprt actions Graftty exposes as menu items and
/// queries in `GhosttyKeybindBridge`. `rawValue` is the exact string
/// Ghostty's config parser accepts on the RHS of `keybind = chord=...`.
///
/// Changing a raw value orphans the bridge — menu shortcut hints will
/// silently stop resolving. Tests pin every string.
public enum GhosttyAction: String, CaseIterable, Sendable {
    case newSplitRight = "new_split:right"
    case newSplitLeft  = "new_split:left"
    case newSplitUp    = "new_split:up"
    case newSplitDown  = "new_split:down"
    case closeSurface  = "close_surface"
    case gotoSplitLeft   = "goto_split:left"
    case gotoSplitRight  = "goto_split:right"
    case gotoSplitUp   = "goto_split:up"
    case gotoSplitDown = "goto_split:down"
    case gotoSplitPrevious = "goto_split:previous"
    case gotoSplitNext     = "goto_split:next"
    case nextTab     = "next_tab"
    case previousTab = "previous_tab"
    case toggleSplitZoom = "toggle_split_zoom"
    case equalizeSplits  = "equalize_splits"
    case reloadConfig    = "reload_config"
    case openConfig      = "open_config"
    case increaseFontSize = "increase_font_size:1"
    case decreaseFontSize = "decrease_font_size:1"
    case resetFontSize = "reset_font_size"
    case closeWindow = "close_window"
}
