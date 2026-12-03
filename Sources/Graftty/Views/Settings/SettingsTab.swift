import Foundation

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
        case .general: "gear"
        case .devices: "laptopcomputer.and.iphone"
        case .agents: "person.2.fill"
        case .advanced: "gearshape.2"
        }
    }
}
