import CryptoKit
import Foundation

public enum PushRelayError: LocalizedError {
    case invalidCallback, invalidResponse, signInInProgress, signInUnavailable
    public var errorDescription: String? {
        switch self {
        case .invalidResponse: return "The notification configuration is invalid."
        case .invalidCallback: return "The sign-in response could not be verified. Try signing in again."
        case .signInInProgress: return "Sign-in is already in progress."
        case .signInUnavailable: return "Graftty could not open the GitHub sign-in window."
        }
    }
}

public enum PushOAuthCallback {
    // graftty-server preserves return_to verbatim, then appends the enrollment
    // token as a fragment. Its provider state is not returned to the app.
    public static func returnURL(state: String) -> URL {
        var url = URLComponents()
        url.scheme = "graftty"
        url.host = "push-callback"
        url.queryItems = [.init(name: "state", value: state)]
        return url.url!
    }

    public static func token(from url: URL, expectedState: String) throws -> String {
        guard url.scheme == "graftty", url.host == "push-callback", url.path.isEmpty,
              url.user == nil, url.password == nil, url.port == nil,
              !expectedState.isEmpty,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.queryItems == [.init(name: "state", value: expectedState)],
              let fragment = components.percentEncodedFragment,
              let fields = URLComponents(string: "https://callback.invalid/?" + fragment)?.queryItems,
              fields.count == 1, fields.first?.name == "enrollment_token",
              let token = fields.first?.value, !token.isEmpty,
              !token.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.union(.controlCharacters).contains($0) })
        else { throw PushRelayError.invalidCallback }
        return token
    }

    /// The server authenticates this token during registration. Only use
    /// the derived identifier after registration succeeds.
    static func accountScope(issuer: URL, token: String) throws -> String {
        struct Claims: Decodable { let sub: String }
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, !parts[1].isEmpty else { throw PushRelayError.invalidCallback }
        var body = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        body += String(repeating: "=", count: (4 - body.utf8.count % 4) % 4)
        guard let bytes = Data(base64Encoded: body),
              let claims = try? JSONDecoder().decode(Claims.self, from: bytes),
              !claims.sub.isEmpty else { throw PushRelayError.invalidCallback }
        return Data(SHA256.hash(data: Data("graftty.push.account.v1\0\(issuer.absoluteString)\0\(claims.sub)".utf8)))
            .base64EncodedString()
    }

}

public struct PushCredential: Codable, Sendable, Equatable {
    public let deviceID: String
    public let deviceToken: String
    let accountScope: String?
    let enrolledAt: Date?
    enum CodingKeys: String, CodingKey {
        case deviceID = "device_id", deviceToken = "device_token", accountScope, enrolledAt
    }
}
