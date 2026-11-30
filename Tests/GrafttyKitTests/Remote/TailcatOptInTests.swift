import Foundation
import GrafttyProtocol
import Testing

@Suite struct TailcatOptInTests {
    @Test("@spec REMOTE-11.31: On a new installation, the application shall enable Tailcat by default for paired remote connections and persist explicit user overrides.")
    func tailcatDefaultsOnAndPersistsOverride() throws {
        let name = "tailcat-setting-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        #expect(TailcatPreference.isEnabled(in: defaults))
        defaults.set(false, forKey: TailcatPreference.key)
        let reopened = try #require(UserDefaults(suiteName: name))
        #expect(!TailcatPreference.isEnabled(in: reopened))
        defaults.set(true, forKey: TailcatPreference.key)
        #expect(TailcatPreference.isEnabled(in: defaults))
    }
}
