import AppKit
import GhosttyKit
import Testing
@testable import Graftty

@MainActor
struct SurfaceNSViewScreenChangeTests {
    @Test("@spec TERM-4.5: When a window changes screens or displays are reconfigured, the application shall resynchronize each local terminal pane's content scale and backing-pixel viewport even if the scale is unchanged. While the window has no screen, the application shall preserve the last scale and size except for follower sizes supplied in pixels.",
          .enabled(if: !NSScreen.screens.isEmpty, "needs a display"))
    func screenChangesResynchronizeAndScreenlessGapKeepsSize() async throws {
        _ = NSApplication.shared
        #expect(ghosttyInitWithoutArguments() == 0)
        let app = GhosttyApp(config: GhosttyConfig()) { _, _ in true }
        let size = CGRect(x: 0, y: 0, width: 600, height: 400)
        let terminal = SurfaceNSView(frame: size)
        var config = ghostty_surface_config_new()
        config.platform_tag = GHOSTTY_PLATFORM_MACOS
        config.platform.macos.nsview = Unmanaged.passUnretained(terminal).toOpaque()
        config.scale_factor = 2
        config.backend = GHOSTTY_SURFACE_IO_BACKEND_HOST_MANAGED
        config.receive_buffer = { _, _, _ in }
        config.receive_resize = { _, _, _, _, _ in }
        let surface = try #require(ghostty_surface_new(app.app, &config))
        terminal.surface = surface
        defer {
            terminal.surface = nil
            ghostty_surface_free(surface)
            withExtendedLifetime(app) {}
        }
        var scales: [Double] = []
        var sizeCalls = 0
        terminal.surfaceOperations.setSize = { surface, width, height in
            sizeCalls += 1
            ghostty_surface_set_size(surface, width, height)
        }
        terminal.surfaceOperations.setContentScale = { surface, x, y in
            scales.append(x)
            ghostty_surface_set_content_scale(surface, x, y)
        }

        let display = try #require(NSScreen.screens.first)
        let window = ScreenControlledWindow(contentRect: size, styleMask: [.borderless], backing: .buffered, defer: false)
        window.screenForTest = display
        window.backingScaleForTest = 2
        let container = NSView(frame: size)
        window.contentView = container
        container.addSubview(terminal)
        defer { terminal.removeFromSuperview(); window.orderOut(nil); window.contentView = nil }
        let onScreen = ghostty_surface_size(surface)

        // Another display with the same scale: no backing-properties change.
        sizeCalls = 0
        NotificationCenter.default.post(name: NSWindow.didChangeScreenNotification, object: window)
        #expect(sizeCalls > 0)

        // The display is gone for a moment and the window reports 1x.
        window.screenForTest = nil
        window.backingScaleForTest = 1
        sizeCalls = 0
        scales.removeAll()
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        terminal.setFrameSize(size.size)
        await flushMainQueue()
        #expect(sizeCalls == 0)
        #expect(scales.isEmpty)
        #expect(ghostty_surface_size(surface).width_px == onScreen.width_px)

        // A follower's size is in pixels, so it needs no screen to be right.
        terminal.followerPixelSize = CGSize(width: 500, height: 300)
        terminal.setFrameSize(NSSize(width: 250, height: 150))
        #expect(ghostty_surface_size(surface).width_px == 500)
        #expect(ghostty_surface_size(surface).height_px == 300)
        #expect(scales.isEmpty)
        terminal.followerPixelSize = nil
        terminal.setFrameSize(size.size)

        // The display returns after the notification but before the
        // deferred pass. Both the display link and viewport need updating.
        var displayIDs: [UInt32] = []
        terminal.surfaceOperations.setDisplayID = { _, id in displayIDs.append(id) }
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        window.screenForTest = display
        window.backingScaleForTest = 2
        await flushMainQueue()
        let number = try #require(display.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)
        #expect(displayIDs.last == number.uint32Value)
        #expect(scales.first == 2)
        let pixels = terminal.convertToBacking(terminal.bounds.size)
        #expect(ghostty_surface_size(surface).width_px == UInt32(pixels.width))
        #expect(ghostty_surface_size(surface).height_px == UInt32(pixels.height))
    }

    private func flushMainQueue() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }
}

private final class ScreenControlledWindow: NSWindow {
    var screenForTest: NSScreen?
    var backingScaleForTest: CGFloat?

    override var screen: NSScreen? { screenForTest }

    override var backingScaleFactor: CGFloat {
        backingScaleForTest ?? super.backingScaleFactor
    }
}
