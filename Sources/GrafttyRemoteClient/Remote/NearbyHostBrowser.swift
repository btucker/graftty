#if canImport(Network)
import Foundation
import GrafttyProtocol
import Network

/// Finds Macs on this network that are offering to pair.
@MainActor
public final class NearbyHostBrowser: ObservableObject {
    public enum State: Equatable, Sendable {
        case stopped
        case looking
        /// This app is not allowed to use the local network.
        case denied
        case failed(String)
    }

    @Published public private(set) var hosts: [NearbyHost] = []
    @Published public private(set) var state = State.stopped

    private var browser: NWBrowser?
    private var retry: Task<Void, Never>?
    private let retryDelay: Duration
    private let startBrowser: @MainActor (NWBrowser) -> Void

    public convenience init() {
        self.init(retryDelay: .seconds(2), startBrowser: { $0.start(queue: .main) })
    }

    /// `startBrowser` lets a test hold browsers that never touch the network.
    init(retryDelay: Duration, startBrowser: @escaping @MainActor (NWBrowser) -> Void) {
        self.retryDelay = retryDelay
        self.startBrowser = startBrowser
    }

    public func start() {
        guard browser == nil else { return }
        retry?.cancel()
        retry = nil
        state = .looking
        look()
    }

    /// Starts a new browser and leaves `state` alone, so a search started
    /// again after a failure keeps reporting that failure until it works.
    private func look() {
        let parameters = NWParameters()
        parameters.includePeerToPeer = false
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: NearbyPairing.serviceType, domain: nil), using: parameters)
        self.browser = browser
        browser.stateUpdateHandler = { [weak self, weak browser] update in
            MainActor.assumeIsolated {
                guard let self, let browser, self.browser === browser else { return }
                self.state = Self.state(for: update) ?? self.state
                if case .failed = update { self.lookAgainLater() }
            }
        }
        browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
            MainActor.assumeIsolated {
                guard let self, let browser, self.browser === browser else { return }
                self.hosts = Self.hosts(in: results.map { ($0.endpoint, $0.metadata) })
            }
        }
        startBrowser(browser)
    }

    /// A failed browser finds nothing more, and what it found may be gone.
    /// REMOTE-35.23: a new one looks again after `retryDelay`.
    private func lookAgainLater() {
        browser?.cancel()
        browser = nil
        hosts = []
        retry?.cancel()
        retry = Task { [weak self, retryDelay] in
            guard (try? await Task.sleep(for: retryDelay)) != nil, !Task.isCancelled,
                  let self, self.browser == nil else { return }
            self.look()
        }
    }

    public func stop() {
        retry?.cancel()
        retry = nil
        browser?.cancel()
        browser = nil
        hosts = []
        state = .stopped
    }

    /// One row per advertised device, in a stable order. A device ID that
    /// appears with more than one key is someone copying another Mac's
    /// record; nothing here can tell which is the real one, so neither is listed.
    nonisolated static func hosts(in results: [(endpoint: NWEndpoint, metadata: NWBrowser.Result.Metadata)]) -> [NearbyHost] {
        var byID: [String: NearbyHost] = [:]
        var contested: Set<String> = []
        for result in results {
            guard case .bonjour(let record) = result.metadata,
                  let host = NearbyHost(txt: record.dictionary, endpoint: result.endpoint) else { continue }
            if let seen = byID[host.id] {
                if seen.fingerprint != host.fingerprint { contested.insert(host.id) }
            } else {
                byID[host.id] = host
            }
        }
        return byID.values.filter { !contested.contains($0.id) }.sorted {
            ($0.displayName.localizedLowercase, $0.id) < ($1.displayName.localizedLowercase, $1.id)
        }
    }

    /// The state a browser update means, or nil when it changes nothing.
    nonisolated static func state(for update: NWBrowser.State) -> State? {
        switch update {
        case .ready: return .looking
        case .waiting(let error), .failed(let error):
            return isLocalNetworkDenial(error) ? .denied : .failed(error.localizedDescription)
        default: return nil
        }
    }

    /// Bonjour reports a refused Local Network permission as a policy denial.
    public nonisolated static func isLocalNetworkDenial(_ error: NWError) -> Bool {
        if case .dns(let code) = error { return code == DNSServiceErrorType(kDNSServiceErr_PolicyDenied) }
        return false
    }
}

/// What the Nearby list shows, on the Mac's Devices pane and the phone's Add Host screen.
///
/// @spec REMOTE-35.17
/// The Nearby list shall offer Connect for each host found, shall mark a host that is already saved as already added with no button, and shall leave out the device it is shown on.
public enum NearbyHostRows {
    public struct Row: Identifiable, Equatable, Sendable {
        public let host: NearbyHost
        /// Already saved on this device, so there is nothing to connect.
        public let isAdded: Bool
        public var id: String { host.id }
    }

    public static let lookingTitle = "Looking for hosts on this network…"
    public static let lookingHint = "To find a Mac, open Settings → Devices on it and keep it open."
    public static let alreadyAdded = "Already added"
    public static let connect = "Connect"
    public static let codesMatch = "Codes Match"
    public static func confirmTitle(hostName: String) -> String { "Does \(hostName) show this code?" }
    public static func confirmInstruction(hostName: String) -> String {
        "Open Settings → Devices on \(hostName). Confirm only if it shows this code, then click Accept there."
    }

    public static func rows(found: [NearbyHost], savedDeviceIDs: Set<String>, ownDeviceID: String?) -> [Row] {
        found.filter { $0.id != ownDeviceID }.map { Row(host: $0, isAdded: savedDeviceIDs.contains($0.id)) }
    }
}
#endif
