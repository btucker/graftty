import GrafttyProtocol
import SwiftUI

extension View {
    /// SwiftUI uses this action for both linked Text and Link controls.
    public func agentLinks(_ open: @escaping @MainActor (URL) -> Void) -> some View {
        environment(\.openURL, .agentLinkAction(open))
    }
}

extension OpenURLAction {
    public static func agentLinkAction(_ open: @escaping @MainActor (URL) -> Void) -> Self {
        OpenURLAction { url in
            guard AgentLink.handles(url) else { return .systemAction }
            open(url)
            return .handled
        }
    }
}

extension Text {
    /// Keep ordinary Context text literal. Only make agent endpoints interactive.
    public init(agentText text: String) {
        guard text.localizedCaseInsensitiveContains("localhost") || text.contains("127.0.0.1") else {
            self.init(verbatim: text)
            return
        }
        var value = AttributedString(text)
        AgentLinkText.detect(in: &value)
        self.init(value)
    }
}

enum AgentLinkText {
    private static let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    private static let markdown = try? NSRegularExpression(pattern: #"\[([^\]\n]+)\]\((https?://[^\s)]+)\)"#, options: .caseInsensitive)

    static func detect(in value: inout AttributedString) {
        let text = String(value.characters)
        guard text.localizedCaseInsensitiveContains("http") else { return }
        let full = NSRange(text.startIndex..., in: text)
        let links = text.contains("](") ? markdown?.matches(in: text, range: full) ?? [] : []
        for link in links {
            guard let target = Range(link.range(at: 2), in: text), let url = URL(string: String(text[target])),
                  AgentLink.handles(url), let range = Range(link.range, in: value) else { continue }
            value[range].link = url
        }
        for match in detector?.matches(in: text, range: full) ?? [] {
            guard let url = match.url, AgentLink.handles(url),
                  !links.contains(where: { NSIntersectionRange($0.range, match.range).length > 0 }),
                  let range = Range(match.range, in: value) else { continue }
            value[range].link = url
        }
    }
}
