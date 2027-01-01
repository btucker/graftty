import Foundation

public final class WebBrowserRegistry: @unchecked Sendable {
    public struct Browser: Codable, Sendable, Identifiable {
        public let key: Data
        public let name: String
        public let origin: String
        public var id: String { origin + key.base64EncodedString() }
    }

    private let lock = NSLock()
    private let store: UserDefaults
    private let changed: @Sendable () -> Void
    private static let storageKey = "WebPairedBrowsers"
    private var browsers: [Browser]

    public init(store: UserDefaults, changed: @escaping @Sendable () -> Void = {}) {
        self.changed = changed
        self.store = store
        browsers = store.data(forKey: Self.storageKey).flatMap { try? JSONDecoder().decode([Browser].self, from: $0) } ?? []
    }

    public var paired: [Browser] { lock.withLock { browsers } }

    func contains(_ key: Data, origin: String) -> Bool {
        lock.withLock { browsers.contains { $0.key == key && $0.origin == origin } }
    }

    func remember(_ key: Data, name: String, origin: String) {
        lock.withLock {
            browsers.append(Browser(key: key, name: name, origin: origin))
            persist()
        }
        changed()
    }

    public func forget(_ key: Data, origin: String) {
        lock.withLock {
            browsers.removeAll { $0.key == key && $0.origin == origin }
            persist()
        }
        changed()
    }

    private func persist() {
        store.set(try? JSONEncoder().encode(browsers), forKey: Self.storageKey)
    }
}
