import Foundation
import Testing
@testable import Graftty

@Suite("@spec LAYOUT-2.352: While the Mac window leaves less than 400 points for the terminal beside the agents column, the application shall hide that column without changing the user's saved choice, show it again when the window has room, and let the header button show it anyway.")
struct AgentsColumnVisibilityTests {
    /// A 900-point window with a 417-point sidebar.
    private let narrow: CGFloat = 483
    private let wide: CGFloat = 900

    @Test func narrowWindowHidesTheColumnAndWideningRestoresIt() {
        var column = AgentsColumnVisibility()
        #expect(column.isShown(preferred: true))
        column.detailResized(to: narrow, columnWidth: 220)
        #expect(!column.isShown(preferred: true))
        column.detailResized(to: wide, columnWidth: 220)
        #expect(column.isShown(preferred: true))
        #expect(!column.isShown(preferred: false))
    }

    @Test func aWiderColumnNeedsAWiderWindow() {
        var column = AgentsColumnVisibility()
        column.detailResized(to: 620, columnWidth: 220)
        #expect(column.isShown(preferred: true))
        column.detailResized(to: 620, columnWidth: 221)
        #expect(!column.isShown(preferred: true))
    }

    @Test func theButtonShowsAndHidesTheColumnInANarrowWindow() {
        var column = AgentsColumnVisibility()
        var preferred = true
        column.detailResized(to: narrow, columnWidth: 220)
        column.toggle(preferred: &preferred)
        #expect(preferred)
        #expect(column.isShown(preferred: preferred))
        // A further resize that stays narrow keeps the choice.
        column.detailResized(to: narrow - 20, columnWidth: 220)
        #expect(column.isShown(preferred: preferred))
        column.toggle(preferred: &preferred)
        #expect(!column.isShown(preferred: preferred))
        column.detailResized(to: wide, columnWidth: 220)
        #expect(!column.isShown(preferred: preferred))
    }

    @Test func narrowingAgainHidesAColumnShownEarlier() {
        var column = AgentsColumnVisibility()
        var preferred = true
        column.detailResized(to: narrow, columnWidth: 220)
        column.toggle(preferred: &preferred)
        column.detailResized(to: wide, columnWidth: 220)
        column.detailResized(to: narrow, columnWidth: 220)
        #expect(!column.isShown(preferred: preferred))
    }

    @Test func anUnmeasuredWindowHidesNothing() {
        var column = AgentsColumnVisibility()
        column.detailResized(to: 0, columnWidth: 220)
        #expect(column.isShown(preferred: true))
    }
}
