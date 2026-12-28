import Foundation
import GrafttyProtocol
import Observation

/// Where one browser sheet shows its page. Only a user's choice moves it to the host.
@MainActor @Observable
final class DeviceBrowserModel {
    enum Phase: Equatable {
        case device(URL)
        case host(ChromeTabInitialLaunch?)
        case failed(String)
    }

    private(set) var phase: Phase
    /// The page to try again on this device after a failure.
    private(set) var deviceURL: URL?
    private(set) var isFinished = false
    private let launch: ChromeTabInitialLaunch?

    /// Without a URL, the sheet shows the host's existing Chrome tabs.
    init(url: URL?, launch: ChromeTabInitialLaunch? = nil, startsOnHost: Bool = false) {
        self.launch = launch
        if let url, !startsOnHost {
            deviceURL = url
            phase = .device(url)
        } else {
            phase = .host(launch)
        }
    }

    func openOnHost() { phase = .host(launch) }

    func openOnDevice(_ url: URL) {
        deviceURL = url
        phase = .device(url)
    }

    func deviceFailed(_ message: String) {
        guard !isFinished, case .device = phase else { return }
        phase = .failed(message)
    }

    func finish() { isFinished = true }
}
