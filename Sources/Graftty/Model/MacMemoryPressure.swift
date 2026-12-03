import Combine
import Dispatch

/// One dispatch source serves the Mac's pollers and terminal surface budget.
@MainActor
final class MacMemoryPressure {
    enum Level { case normal, warning, critical }

    static let shared = MacMemoryPressure(observingSystem: true)
    private(set) var level: Level = .normal
    let changes = PassthroughSubject<Level, Never>()
    private var source: DispatchSourceMemoryPressure?

    init(observingSystem: Bool = false) {
        guard observingSystem else { return }
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .main)
        source.setEventHandler { [weak self, weak source] in
            guard let event = source?.data else { return }
            if event.contains(.critical) { self?.update(.critical) }
            else if event.contains(.warning) { self?.update(.warning) }
            else if event.contains(.normal) { self?.update(.normal) }
        }
        self.source = source
        source.activate()
    }

    func update(_ level: Level) {
        self.level = level
        changes.send(level)
    }
}
