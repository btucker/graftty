import Foundation

/// A file belongs to its offered snapshot. A web item always retains the original host URL.
public enum WorktreePreviewItem: Equatable, Sendable {
    case file(RemoteOpenOffer)
    case web(URL)

    public init?(offer: RemoteOpenOffer) {
        if let url = offer.url {
            guard offer.previewKind == "web", Self.webURL(url.absoluteString) != nil else { return nil }
            self = .web(url)
        } else {
            guard offer.previewKind == "file" || offer.previewKind == "image" else { return nil }
            self = .file(offer)
        }
    }

    public static func webURL(_ input: String) -> URL? {
        guard input.utf8.count <= 8192, let url = URL(string: input),
              let endpoint = BrowserDestination(url: url), !endpoint.isBlocked,
              url.user == nil, url.password == nil, WorktreeAuthenticationURL(url: url) == nil else { return nil }
        return url
    }
}
