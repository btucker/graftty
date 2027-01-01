import Foundation

/// Composes the shareable URL used in the "Copy web URL" action and
/// the Settings-pane "Base URL" row. Pure transformation from
/// (host, port, session) to a string URL.
public enum WebURLComposer {

    /// Session-scoped URL. Percent-encodes the session segment with
    /// `urlPathAllowed` so session names containing reserved path
    /// separators (`?`, `#`) don't confuse the browser's URL parser
    /// (WEB-1.9).
    public static func url(session: String, host: String, port: Int) -> String {
        let encodedSession = session.addingPercentEncoding(
            withAllowedCharacters: .urlPathAllowed
        ) ?? session
        return "\(baseURL(host: host, port: port))session/\(encodedSession)"
    }

    /// Root URL of the server. HTTPS-only per WEB-6.1.
    public static func baseURL(host: String, port: Int) -> String {
        return "https://\(authority(host: host, port: port))/"
    }

    /// Compose a URI authority (`<host>:<port>`), bracketing IPv6.
    /// Used by the Settings-pane's "Listening on" diagnostic row
    /// (WEB-1.10) where host is still an IP literal.
    public static func authority(host: String, port: Int) -> String {
        let hostPart = host.contains(":") ? "[\(host)]" : host
        return "\(hostPart):\(port)"
    }
}
