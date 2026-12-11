import Foundation
import GhosttyKit

enum GhosttyPresentationConfig {
    static func drawingContext(config: ghostty_config_t) -> String {
        // The drawing reference needs background, foreground, and ANSI 0 through 15.
        render(config: config, text: "").split(separator: "\n")
            .filter { !$0.hasPrefix("unfocused-split-fill =") }
            .prefix(2 + 16)
            .joined(separator: "\n")
    }

    static func render(config: ghostty_config_t, text: String) -> String {
        var lines = text.components(separatedBy: .newlines).filter { line in
            let parts = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { return true }
            let key = parts[0].trimmingCharacters(in: .whitespaces)
            return key != "theme" && key != "config-file"
        }
        // Read the finalized host config so explicit overrides win over theme
        // values, including the host's selected branch of a light/dark pair.
        for key in ["background", "foreground", "unfocused-split-fill"] {
            var color = ghostty_config_color_s()
            let found = key.withCString {
                ghostty_config_get(config, &color, $0, UInt(key.utf8.count))
            }
            if found { lines.append("\(key) = \(hex(color))") }
        }
        for (index, color) in palette(config: config).enumerated() {
            lines.append("palette = \(index)=\(hex(color))")
        }
        if let size = fontSize(config: config) {
            lines.append("font-size = \(size)")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    static func palette(config: ghostty_config_t) -> [ghostty_config_color_s] {
        var palette = ghostty_config_palette_s()
        guard ghostty_config_get(config, &palette, "palette", 7) else { return [] }
        return withUnsafeBytes(of: &palette.colors) { Array($0.bindMemory(to: ghostty_config_color_s.self)) }
    }

    static func fontSize(config: ghostty_config_t) -> Double? {
        var size: Float = 0
        guard ghostty_config_get(config, &size, "font-size", 9), size.isFinite, size > 0 else { return nil }
        return Double(size)
    }

    private static func hex(_ color: ghostty_config_color_s) -> String {
        String(format: "#%02x%02x%02x", color.r, color.g, color.b)
    }
}
