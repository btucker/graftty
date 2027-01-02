import SwiftUI

/// A link in a message to a file on the agent's computer.
struct ConversationFileLink: Hashable, Sendable {
    let path: String
    private static let scheme = "graftty-conversation-file"

    /// Nil for anything that is not a path or a file URL.
    init?(target: String) {
        guard !target.hasPrefix("#") else { return nil }
        var rest = target
        // A folder can be named C# and a file C#.md, so only what follows a file's ending is surely a section.
        rest.replace(#/(\.[^\/.#]+)#[^\/]*$|#[^\/.]+$/#) { $0.1 ?? "" }
        var hasLine = false
        if let line = rest.firstMatch(of: #/:\d+(?:[:\-]\d+)?$/#) {
            hasLine = true
            rest.removeSubrange(line.range)
        }
        if rest.lowercased().hasPrefix("file:") {
            guard let url = URL(string: rest), url.host() == nil || url.host() == "" || url.host() == "localhost" else { return nil }
            rest = url.path(percentEncoded: false)
            guard rest.hasPrefix("/") else { return nil }
        } else {
            guard !rest.hasPrefix("//"), rest.prefixMatch(of: #/[A-Za-z][A-Za-z0-9+.\-]*:/#) == nil else { return nil }
            // tel:123 and localhost:8080 look like a file with a line.
            if hasLine, !rest.contains(where: { $0 == "." || $0 == "/" }) { return nil }
            rest = rest.removingPercentEncoding ?? rest
        }
        guard !rest.isEmpty, !rest.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else { return nil }
        path = rest
    }

    private init(path: String) { self.path = path }

    /// The same link when it stands in a file of this folder.
    func from(_ folder: String) -> Self {
        guard !path.hasPrefix("/"), !path.hasPrefix("~") else { return self }
        var parts: [Substring] = []
        for part in "\(folder)/\(path)".split(separator: "/") where part != "." {
            if part == "..", let last = parts.last, last != ".." { parts.removeLast() } else { parts.append(part) }
        }
        return Self(path: (folder.hasPrefix("/") ? "/" : "") + parts.joined(separator: "/"))
    }

    /// Only a conversation's own rows can open this.
    var url: URL? {
        var components = URLComponents()
        components.scheme = Self.scheme
        components.queryItems = [.init(name: "path", value: path)]
        return components.url
    }

    init?(url: URL) {
        guard url.scheme == Self.scheme,
              let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first?.value else { return nil }
        self.path = path
    }

    func isNamed(by words: String) -> Bool {
        guard let named = Self(target: words.trimmingCharacters(in: .whitespaces))?.path else { return false }
        return path == named || path.hasSuffix("/" + named) || named.hasSuffix("/" + path)
    }
}

/// The parser leaves these links as plain text, and says here where they lead.
enum ConversationFileLinkAttribute: AttributedStringKey {
    typealias Value = ConversationFileLink
    static let name = "graftty.conversationFileLink"
}

extension OpenURLAction {
    /// Files open in the conversation's panel. Everything else goes where it went before.
    @MainActor static func conversationLinks(in model: ConversationModel, otherwise openURL: OpenURLAction) -> Self {
        OpenURLAction { url in
            if let file = ConversationFileLink(url: url) { model.panel = .file(file.path) } else { openURL(url) }
            return .handled
        }
    }
}
