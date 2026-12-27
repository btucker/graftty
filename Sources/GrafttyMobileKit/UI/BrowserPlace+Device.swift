#if canImport(UIKit)
import GrafttyProtocol
import UIKit

extension BrowserPlace {
    @MainActor static func thisDevice(host: String?) -> Self {
        Self(device: UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone", host: host)
    }
}
#endif
