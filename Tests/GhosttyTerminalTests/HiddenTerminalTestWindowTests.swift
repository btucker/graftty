#if os(macOS)
import GrafttyTestSupport
import Testing

@MainActor
struct HiddenTerminalTestWindowTests {
    @Test
    func shownWindowsStayHidden() {
        #expect(shownTestWindowStaysHidden())
    }
}
#endif
