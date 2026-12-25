import Foundation

/// The host's resolved Ghostty colours, for the web client's chrome, Chat and terminals.
/// Each is `#rrggbb`. The host applies the contrast rules, so the browser only paints.
public struct WebTheme: Codable, Sendable, Equatable {
    public var isDark: Bool
    public var background: String
    public var foreground: String
    public var sidebar: String
    /// A selected sidebar row.
    public var selected: String
    /// Lifted surfaces, such as an agent's reply.
    public var raised: String
    public var code: String
    public var accent: String
    public var userBubble: String
    public var userBubbleText: String
    /// The 16 ANSI colours, or nothing when the host does not know them all.
    public var palette: [String]
    /// The person's terminal fonts, first choice first.
    public var fontFamilies: [String]

    public init(isDark: Bool, background: String, foreground: String, sidebar: String, selected: String, raised: String, code: String,
                accent: String, userBubble: String, userBubbleText: String, palette: [String], fontFamilies: [String]) {
        self.isDark = isDark; self.background = background; self.foreground = foreground; self.sidebar = sidebar
        self.selected = selected; self.raised = raised; self.code = code; self.accent = accent
        self.userBubble = userBubble; self.userBubbleText = userBubbleText; self.palette = palette; self.fontFamilies = fontFamilies
    }
}
