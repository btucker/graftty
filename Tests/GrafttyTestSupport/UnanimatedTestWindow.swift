#if os(macOS)
import AppKit

/// Avoids animation workers when native tests order fixture windows in and out.
open class UnanimatedTestWindow: NSWindow {
    public override init(contentRect: NSRect, styleMask: NSWindow.StyleMask,
                         backing: NSWindow.BackingStoreType, defer flag: Bool) {
        super.init(contentRect: contentRect, styleMask: styleMask, backing: backing, defer: flag)
        animationBehavior = .none
    }
}
#endif
