import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Provider identity uses template tint, independent of attention/status color.
@MainActor
public struct AgentProviderIcon: View {
    public let provider: String?
    public var size: CGFloat
    public init(provider: String?, size: CGFloat = 16) { self.provider = provider; self.size = size }
    private static let claude = load("claude")
    private static let codex = load("codex")
    /// No bundled mark: a native menu needs an image, since it ignores the composed fallback in `body`.
    private static let antigravity = load("antigravity")

    static func providerImage(_ provider: String?) -> Image? {
        switch provider {
        case "claude": claude
        case "codex": codex
        case "antigravity": antigravity
        default: nil
        }
    }

    private static func load(_ name: String) -> Image? {
        #if os(macOS)
        guard let image = nativeProviderImage(name) else { return nil }
        return Image(nsImage: image)
        #else
        if name == "antigravity" { return UIImage(systemName: "sparkle").map { Image(uiImage: $0) } }
        guard let url = CommandUIResourceBundle.bundle?.url(forResource: name, withExtension: "png") else { return nil }
        guard let image = UIImage(contentsOfFile: url.path) else { return nil }
        return Image(uiImage: image)
        #endif
    }

    #if os(macOS)
    static func nativeProviderImage(_ name: String) -> NSImage? {
        let source = name == "antigravity" ? NSImage(systemSymbolName: "sparkle", accessibilityDescription: nil)
            : CommandUIResourceBundle.bundle?.url(forResource: name, withExtension: "png").flatMap(NSImage.init(contentsOf:))
        guard let image = source else { return nil }
        // AppKit menus read the native image size, ignoring SwiftUI's frame.
        image.size = NSSize(width: 16, height: 16)
        image.isTemplate = true
        return image
    }
    #endif

    public var body: some View {
        Group {
            if let image = Self.providerImage(provider) {
                // The bitmaps are far larger than they draw: without this they alias when small.
                image.resizable().interpolation(.high).renderingMode(.template).scaledToFit()
            } else {
                Image(systemName: "terminal").resizable().scaledToFit().padding(2)
            }
        }
        .frame(width: size, height: size)
        .accessibilityLabel(Self.displayName(provider))
    }

    private static func displayName(_ provider: String?) -> String {
        switch provider {
        case "claude": "Claude"
        case "codex": "Codex"
        case "antigravity": "Antigravity"
        default: "Terminal"
        }
    }
}
