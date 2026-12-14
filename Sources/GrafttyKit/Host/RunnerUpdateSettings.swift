import Foundation
import GrafttyProtocol

/// Only the image supervisor sets the version. It owns the schedule and the
/// phase file. The runner writes two independent flags in the persistent home.
struct RunnerUpdateSettings {
    let directory: URL
    let version: String

    static func container(state: URL, environment: [String: String] = ProcessInfo.processInfo.environment) -> Self? {
        guard let version = environment["GRAFTTY_CONTAINER_VERSION"], !version.isEmpty else { return nil }
        return Self(directory: state.appendingPathComponent("runner-updates"), version: version)
    }

    private func has(_ flag: String) -> Bool {
        FileManager.default.fileExists(atPath: directory.appendingPathComponent(flag).path)
    }

    var status: RunnerUpdateStatus {
        let raw = try? String(contentsOf: directory.appendingPathComponent("phase"), encoding: .utf8)
        let phase = raw.flatMap(RunnerUpdateStatus.Phase.init(rawValue:)) ?? .idle
        let automatic = has("automatic")
        let manual = has("check-now")
        let reported: RunnerUpdateStatus.Phase
        if manual { reported = phase == .waiting ? .waiting : .checking }
        else if !automatic && (phase == .waiting || phase == .checking) { reported = .idle }
        else { reported = phase }
        return .init(version: version, automatic: automatic, phase: reported)
    }

    func apply(_ action: RunnerUpdateAction) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let enabled = directory.appendingPathComponent("automatic")
        switch action {
        case .automatic(true): try Data().write(to: enabled, options: .atomic)
        case .automatic(false):
            if has("automatic") { try FileManager.default.removeItem(at: enabled) }
        case .checkNow: try Data().write(to: directory.appendingPathComponent("check-now"), options: .atomic)
        }
    }
}
