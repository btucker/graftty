import Testing
@testable import Graftty

@Suite("SettingsTab Tests")
struct SettingsTabTests {
    @Test("@spec REMOTE-33.48: The Mac Settings window shall present the tabs General, Devices, Agents and Advanced, in that order.")
    func tabsAreInOrder() {
        #expect(SettingsTab.allCases.map(\.title) == ["General", "Devices", "Agents", "Advanced"])
    }
}
