#if os(macOS)
import GrafttyTestSupport
import Testing

@MainActor
struct HiddenCommandUITestWindowTests {
    @Test
    func shownWindowsStayHidden() {
        #expect(shownTestWindowStaysHidden())
    }
}
#endif
