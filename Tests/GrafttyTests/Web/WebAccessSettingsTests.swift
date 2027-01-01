import Foundation
import Testing
@testable import Graftty

@Suite("WebAccessSettings")
struct WebAccessSettingsTests {

    @MainActor
    @Test("""
    @spec WEB-1.4: The feature shall be off by default.
    """)
    func webAccessIsDisabledByDefault() throws {
        let suite = "WebAccessSettings-\(UUID())"
        let store = try #require(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let settings = WebAccessSettings(store: store)

        #expect(settings.isEnabled == false)
    }
}
