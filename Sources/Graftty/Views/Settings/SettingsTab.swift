import Foundation
import Observation

/// The tabs of the Mac Settings window, in display order.
enum SettingsTab: String, CaseIterable {
    case general, devices, agents, advanced

    var title: String {
        switch self {
        case .general: "General"
        case .devices: "Devices"
        case .agents: "Agents"
        case .advanced: "Advanced"
        }
    }

    var systemImage: String {
        switch self {
        case .general: "gearshape"
        case .devices: "laptopcomputer.and.iphone"
        case .agents: "person.2"
        case .advanced: "gearshape.2"
        }
    }
}

/// The tab the Settings window shows, so another window can open a specific one.
@MainActor @Observable
final class SettingsSelection {
    static let shared = SettingsSelection()
    var tab = SettingsTab.general
}
