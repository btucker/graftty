import CoreGraphics
import Testing
@testable import Graftty

@Suite("SettingsTab Tests")
struct SettingsTabTests {
    @Test("@spec REMOTE-33.48: The Mac Settings window shall present the tabs General, Devices, Agents and Advanced, in that order.")
    func tabsAreInOrder() {
        #expect(SettingsTab.allCases.map(\.title) == ["General", "Devices", "Agents", "Advanced"])
    }
}

@Suite("@spec LAYOUT-2.315: When the user switches Mac Settings tabs, the application shall size the window to the selected pane, keep its top edge in place when space allows, and scroll content that exceeds the available screen height.")
struct SettingsLayoutTests {
    @Test("Settings pane height fits content without scrolling when vertical screen space allows")
    func fitsContentWhenScreenHasRoom() {
        let fitted = SettingsLayout.fittedHeight(
            contentHeight: 620.4,
            screenVisibleHeight: 1080,
            windowChromeHeight: 80
        )
        // Rounds up + 1pt to prevent sub-pixel micro-scrolling while showing every row.
        #expect(fitted == 622)
    }

    @Test("Settings pane height caps to available screen space so tall panes scroll only when needed")
    func capsToScreenSpaceWhenContentExceedsDisplay() {
        let fitted = SettingsLayout.fittedHeight(
            contentHeight: 1400,
            screenVisibleHeight: 820,
            windowChromeHeight: 80
        )
        #expect(fitted == 820 - 80 - SettingsLayout.screenVerticalMargin)
    }

    @Test("Settings pane height respects the minimum floor for nearly-empty content")
    func respectsMinimumFloor() {
        let fitted = SettingsLayout.fittedHeight(
            contentHeight: 40,
            screenVisibleHeight: 900,
            windowChromeHeight: 80
        )
        #expect(fitted == SettingsLayout.minimumHeight)
    }

    @Test("Resizing the Settings window pins the top edge in place when switching tabs")
    func windowResizePinsTopEdge() {
        let screen = CGRect(x: 0, y: 70, width: 1440, height: 900)
        let current = CGRect(x: 400, y: 300, width: 580, height: 580) // maxY = 880
        let resized = SettingsLayout.windowFrame(
            currentFrame: current,
            contentHeight: 260,
            chromeHeight: 80,
            visibleFrame: screen
        )
        #expect(resized.maxY == current.maxY)
        #expect(resized.height == 341.0)
        #expect(resized.origin.x == current.origin.x)
        #expect(resized.width == current.width)
    }

    @Test("Expanding a tall Settings tab clamps inside the screen visible frame instead of running off the bottom")
    func windowResizeClampsToScreenVisibleFrame() {
        let screen = CGRect(x: 0, y: 70, width: 1440, height: 900)
        let current = CGRect(x: 400, y: 200, width: 580, height: 340) // maxY = 540
        let resized = SettingsLayout.windowFrame(
            currentFrame: current,
            contentHeight: 740,
            chromeHeight: 80,
            visibleFrame: screen
        )
        #expect(resized.minY >= screen.minY)
        #expect(resized.maxY <= screen.maxY)
        #expect(resized.height == 821.0)
    }
}
