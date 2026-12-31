#if os(macOS)
import GrafttyTestSupport
import Testing

@MainActor
struct HiddenProtocolTestWindowTests {
    @Test
    func shownWindowsStayHidden() {
        #expect(shownTestWindowStaysHidden())
    }
}
#endif
