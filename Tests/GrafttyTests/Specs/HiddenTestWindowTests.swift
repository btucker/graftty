#if os(macOS)
import GrafttyTestSupport
import Testing

@MainActor
struct HiddenTestWindowTests {
    @Test("@spec TECH-6.15: While a macOS test process runs without GRAFTTY_SHOW_TEST_WINDOWS set, the test support shall keep every window transparent and closed to mouse events, so that tests do not cover or interrupt the desktop.")
    func shownWindowsStayHidden() {
        #expect(shownTestWindowStaysHidden())
    }
}
#endif
