import CoreGraphics

/// @spec IOS-13.33
/// While the phone gallery shows more agents than it can keep live, the application shall show live terminals only for visible tiles up to its limit, in tile order, and show the rest by caption and status alone.
public enum AgentGalleryPreviewBudget {
    public static func live(sessions: [String], visible: Set<String>, limit: Int = 4) -> [String] {
        Array(sessions.filter(visible.contains).prefix(max(0, limit)))
    }
}
