import Foundation

/// Names the two places a page can open: this device's browser, or Chrome on the host.
public struct BrowserPlace: Equatable, Sendable {
    public let device: String
    public let host: String

    public init(device: String, host: String?) {
        self.device = device
        let name = host?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.host = name.isEmpty ? "Host" : name
    }

    public func openOn(_ name: String) -> String { "Open on \(name)" }
    public var hostTabs: String { "Chrome on \(host)" }
    /// The page runs on this device but its server is on the host.
    public var tunneled: String { "localhost via \(host)" }
}

/// Why a page can't open on this device, or closed.
extension BrowserPlace {
    public var hostDisconnected: String { "\(host) is disconnected. Reconnect and try again." }
    public var closedByDisconnect: String { "The page closed because \(host) disconnected. Reconnect and try again." }
    public var closedByLostTunnel: String { "The page closed because it couldn’t reach \(host). Reconnect and try again." }
    public var paneNotListed: String { "This pane isn’t in the latest list from \(host). Reopen its worktree and try again." }
    public var hostNeedsUpdate: String { "Update Graftty on \(host) to open this link there." }
    public var unsupportedReturn: String {
        "\(device) can’t complete this page’s sign-in because its return address isn’t supported."
    }

    /// Why a device can't open an address that means something else on each machine.
    /// A server that listens on every address prints 0.0.0.0 or [::], and answers at localhost too.
    public static func cannotOpen(_ url: URL, on device: String) -> String {
        guard let host = url.host, !host.isEmpty else { return "\(device) can’t open this address." }
        guard let numericHost = BrowserDestination(url: url)?.numericHost, ["0.0.0.0", "::"].contains(numericHost),
              var local = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return "\(device) can’t open links to \(host)."
        }
        local.host = "localhost"
        return "\(device) can’t open \(host). Use \(local.string ?? "localhost") instead."
    }

    /// Apple devices have only the standard localhost addresses. A host can have others in 127.0.0.0/8.
    public static func deviceHas(_ loopbackHost: String) -> Bool { ["localhost", "127.0.0.1", "::1"].contains(loopbackHost) }

    /// Why the device can't forward a page. It must use the same localhost ports as the page and, for sign-in, its return address.
    public func portsInUse(for url: URL, forwardsCallback: Bool) -> String {
        let callback = forwardsCallback ? WorktreeAuthenticationURL(url: url)?.callbackURL : nil
        var ports: [Int] = []
        for local in [url, callback].compactMap({ $0 }) {
            guard let host = WorktreeAuthenticationURL.canonicalLoopbackHost(local.host ?? "") else { continue }
            guard Self.deviceHas(host) else { return "\(device) can’t open pages at \(host)." }
            let port = local.port ?? (local.scheme?.lowercased() == "https" ? 443 : 80)
            if !ports.contains(port) { ports.append(port) }
        }
        let names = ports.map(String.init).joined(separator: " or ")
        return "\(device) couldn’t use port \(names). Close anything using \(ports.count > 1 ? "those ports" : "that port") and try again."
    }
}

/// What a link needs from its host before it opens in this device's browser.
public enum DeviceBrowserLink: Equatable, Sendable {
    /// A localhost page, which loads through the host.
    case hostPage
    /// A public page that returns to localhost. The host must approve the return address.
    case signIn
    case publicPage
    /// The page returns to the host itself, but not to one address the host can check.
    case unsupportedReturn
    /// The address means something else on each machine, so only the host itself can open it.
    case unopenable

    /// `nil` unless the link is HTTP or HTTPS.
    public init?(url: URL) {
        guard ["https", "http"].contains(url.scheme?.lowercased() ?? "") else { return nil }
        let isLoopback = WorktreeAuthenticationURL.isLoopbackHost(url.host ?? "")
        guard isLoopback || !AgentLink.handles(url) else { self = .unopenable; return }
        let isSignIn = WorktreeAuthenticationURL(url: url) != nil
        let redirects = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.filter { $0.name == "redirect_uri" } ?? []
        let returnsToHost = redirects.contains { $0.value.flatMap(URL.init(string:)).map(AgentLink.handles) ?? false }
        if returnsToHost, !isSignIn { self = .unsupportedReturn }
        else if isLoopback { self = .hostPage }
        else { self = isSignIn ? .signIn : .publicPage }
    }
}

/// How this device shows a localhost link that an agent printed.
public enum AgentPageBrowser: Equatable, Sendable {
    /// The device's own browser, through the paired host's tunnel.
    case device
    /// A page with its own storage and connection, for an agent reached through another Mac.
    case isolated

    public init(link: AgentLink) { self = link.isRelayed ? .isolated : .device }
}
