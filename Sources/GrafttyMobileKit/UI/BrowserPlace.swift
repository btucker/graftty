import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// Names the two places a page can open: this device's browser, or Chrome on the host.
struct BrowserPlace: Equatable, Sendable {
    let device: String
    let host: String

    init(device: String, host: String?) {
        self.device = device
        let name = host?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.host = name.isEmpty ? "Host" : name
    }

    func openOn(_ name: String) -> String { "Open on \(name)" }
    var hostTabs: String { "Chrome on \(host)" }
    /// The page runs on this device but its server is on the host.
    var tunneled: String { "localhost via \(host)" }
}

#if canImport(UIKit)
extension BrowserPlace {
    @MainActor static func thisDevice(host: String?) -> Self {
        Self(device: UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone", host: host)
    }
}
#endif
