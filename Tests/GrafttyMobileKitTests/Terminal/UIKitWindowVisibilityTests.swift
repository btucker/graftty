#if canImport(UIKit)
    #if !targetEnvironment(macCatalyst)
        import CoreGraphics
        import Foundation
        import IOSurface
        import QuartzCore
        import Testing
        import UIKit
        @testable import GhosttyTerminal

        @MainActor
        struct UIKitWindowVisibilityTests {
            @Test("@spec PERF-1.97: When a GrafttyMobile UITerminalView detaches from its window while retained in memory, the application shall mark the native surface occluded so libghostty pauses rendering while continuing to parse incoming bytes, and when the view reattaches it shall restore visibility and present the latest frame promptly.")
            func detachOccludesSurfaceKeepsParsingAndRevealPresentsLatestFrame() async throws {
                let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 500))
                let host = UIViewController()
                let view = UITerminalView(frame: window.bounds)
                let session = InMemoryTerminalSession(write: { _ in }, resize: { _ in })
                let controller = TerminalController()
                window.rootViewController = host
                window.makeKeyAndVisible()
                host.view.addSubview(view)
                view.configuration = .init(backend: .inMemory(session))
                view.controller = controller
                defer {
                    view.removeFromSuperview()
                    window.isHidden = true
                }

                let surface = try #require(view.surface)
                #expect(view.core.testHooks_isWindowVisible)
                #expect(view.core.testHooks_canRenderFrame)

                // Initial visible frame (blue background) renders cleanly.
                session.receive("\u{1b}]11;rgb:00/00/f0\u{7}\u{1b}[2J\u{1b}[Hbefore-hide")
                for _ in 0..<100 where session.readViewportText()?.contains("before-hide") != true {
                    controller.tick()
                    try await Task.sleep(for: .milliseconds(10))
                }
                try #require(session.readViewportText()?.contains("before-hide") == true)
                view.core.requestImmediateTick()
                view.core.tick()

                // Detach from window (models navigating away, switching iPad tabs,
                // or switching to Chat while retained in RetainedPaneClientPool).
                view.removeFromSuperview()
                #expect(!view.core.testHooks_isWindowVisible)
                #expect(!view.core.testHooks_canRenderFrame)
                #expect(view.surface === surface)

                // Sustained burst output while detached must keep parsing and
                // updating terminal state without losing the final marker.
                for idx in 0..<200 {
                    session.receive("detached-line-\(idx)\r\n")
                }
                session.receive("\u{1b}]11;rgb:f0/00/00\u{7}\u{1b}[2J\u{1b}[Hafter-detached-burst")
                for _ in 0..<100 where session.readViewportText()?.contains("after-detached-burst") != true {
                    try await Task.sleep(for: .milliseconds(10))
                }
                try #require(session.readViewportText()?.contains("after-detached-burst") == true)

                // Reattach to window: visibility restores and the latest frame
                // (red background) presents promptly.
                host.view.addSubview(view)
                view.layoutIfNeeded()
                #expect(view.core.testHooks_isWindowVisible)
                #expect(view.core.testHooks_canRenderFrame)
                view.core.requestImmediateTick()
                view.core.tick()

                let layer = try #require(view.layer.sublayers?.first {
                    NSStringFromClass(type(of: $0)) == "IOSurfaceLayer"
                })
                var sawRed = false
                var lastPixel = "nil"
                for _ in 0..<100 {
                    controller.tick()
                    view.core.tick()
                    if let contents = layer.contents,
                       CFGetTypeID(contents as CFTypeRef) == IOSurfaceGetTypeID()
                    {
                        let frame = unsafeBitCast(contents as CFTypeRef, to: IOSurfaceRef.self)
                        if IOSurfaceGetBytesPerElement(frame) == 4,
                           IOSurfaceLock(frame, .readOnly, nil) == 0
                        {
                            defer { IOSurfaceUnlock(frame, .readOnly, nil) }
                            let base = IOSurfaceGetBaseAddress(frame)
                                .advanced(
                                    by: IOSurfaceGetBytesPerRow(frame) * (IOSurfaceGetHeight(frame) / 2)
                                        + 4 * (IOSurfaceGetWidth(frame) / 2)
                                )
                                .assumingMemoryBound(to: UInt8.self)
                            lastPixel = "fmt=\(IOSurfaceGetPixelFormat(frame)) b=\(base[0]) g=\(base[1]) r=\(base[2]) a=\(base[3])"
                            if Int(base[2]) > Int(base[0]) + 100 {
                                sawRed = true
                                break
                            }
                        }
                    }
                    try await Task.sleep(for: .milliseconds(10))
                }
                #expect(sawRed, "Expected red pixel after reveal, last=\(lastPixel)")
            }
        }
    #endif
#endif
