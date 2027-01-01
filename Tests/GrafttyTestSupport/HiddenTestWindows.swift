#if os(macOS)
import AppKit

@MainActor
public func shownTestWindowStaysHidden() -> Bool {
    let environment = ProcessInfo.processInfo.environment
    if environment["GRAFTTY_SHOW_TEST_WINDOWS"] != nil || environment["GRAFTTY_TEST_SCREENSHOT_DIR"] != nil { return true }
    _ = NSApplication.shared
    let window = NSWindow(contentRect: .init(x: 100, y: 100, width: 40, height: 40),
                          styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.alphaValue = 1
    window.orderFrontRegardless()
    defer { window.orderOut(nil) }
    return window.isVisible && window.alphaValue == 0 && window.ignoresMouseEvents
}
#endif
