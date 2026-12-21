#if canImport(UIKit)
import UIKit

@MainActor
package final class MobileBackgroundTask {
    private var identifier: UIBackgroundTaskIdentifier = .invalid

    package init(name: String, onExpiration: @escaping @MainActor () -> Void = {}) {
        identifier = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            MainActor.assumeIsolated {
                onExpiration()
                self?.end()
            }
        }
    }

    package func end() {
        guard identifier != .invalid else { return }
        let current = identifier
        identifier = .invalid
        UIApplication.shared.endBackgroundTask(current)
    }
}
#endif
