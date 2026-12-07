import Foundation
import GrafttyProtocol
import SwiftUI

/// What sits beneath an agent's question: the files it named, and the user's
/// own words that started it, only when the host verified them (CONTEXT-112).
public enum AgentAskEvidence {
    public struct Quote: Equatable {
        /// "You, to <launcher> · <time>".
        public let attribution: String
        /// Who the user's words went to.
        public let launcher: String
        /// When the user typed them, with the day when it is not today's.
        public let time: String?
        /// What the launcher proposed, when the user's words were a short reply to it.
        public let proposal: String?
        /// Only text the user typed, ending with "…" when it was cut short.
        public let words: String
    }

    public static func fileNames(_ files: [String]) -> [(name: String, path: String)] {
        files.map { path in
            let name = (path as NSString).lastPathComponent
            return (name.isEmpty ? path : name, path)
        }
    }

    /// The file names as one line, separated by " · ". A wrap breaks after a
    /// separator, never before one.
    public static func fileLine(_ files: [String]) -> String {
        fileNames(files).map(\.name).joined(separator: "\u{00A0}· ")
    }

    /// Nil unless the host recorded words the user typed. The time is that of
    /// the words, with the day when it is not `now`'s day.
    public static func quote(_ source: AgentLaunchSource?, now: Date,
                             locale: Locale = .autoupdatingCurrent, timeZone: TimeZone = .autoupdatingCurrent) -> Quote? {
        guard let source, let words = source.words?.trimmingCharacters(in: .whitespacesAndNewlines), !words.isEmpty
        else { return nil }
        var attribution = "You, to \(source.launcherName)"
        var time: String?
        if let at = source.inputAt {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
            func format(_ template: String) -> String {
                // ICU puts a narrow no-break space before the day period; the line uses plain spaces.
                formatter(template, locale: locale, timeZone: timeZone).string(from: at)
                    .replacingOccurrences(of: "\u{202F}", with: " ")
            }
            let clock = format("jmm")
            time = calendar.isDate(at, inSameDayAs: now) ? clock : format("MMMd") + ", " + clock
            attribution += " · " + (time ?? "")
        }
        let ended = source.wordsTruncated == true && !words.hasSuffix("…") ? words + "…" : words
        let proposal = source.answeredProposal?.trimmingCharacters(in: .whitespacesAndNewlines)
        return Quote(attribution: attribution, launcher: source.launcherName, time: time, proposal: proposal?.isEmpty == false ? proposal : nil, words: ended)
    }

    /// Formatters are costly to build and each card renders often.
    private static let formatters = NSCache<NSString, DateFormatter>()

    private static func formatter(_ template: String, locale: Locale, timeZone: TimeZone) -> DateFormatter {
        let key = "\(template)|\(locale.identifier)|\(timeZone.identifier)" as NSString
        if let cached = formatters.object(forKey: key) { return cached }
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = timeZone
        formatter.setLocalizedDateFormatFromTemplate(template)
        formatters.setObject(formatter, forKey: key)
        return formatter
    }

    /// Names the launcher when no words of the user's can be shown.
    public static func startedBy(_ source: AgentLaunchSource?) -> String? {
        guard let source, source.words?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true,
              !source.launcherName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return "Started by \(source.launcherName)"
    }

    /// The launch source of the agent in `session`, the pane that asks. Nil
    /// unless exactly one agent runs there, so words never show under another agent's question.
    public static func launchSource(context: SidebarWorktreeContext, session: String?) -> AgentLaunchSource? {
        agent(context: context, session: session)?.launchSource
    }

    /// The one agent in `session`; nil when none or several share it.
    static func agent(context: SidebarWorktreeContext, session: String?) -> AgentSessionInfo? {
        guard let session else { return nil }
        let agents = (context.worktree.agents ?? []).filter { $0.sessionName == session }
        return agents.count == 1 ? agents[0] : nil
    }
}

/// File names and the user's verified words, beneath a question (CONTEXT-112).
struct AgentAskEvidenceView: View {
    let files: [String]
    let quote: AgentAskEvidence.Quote?
    let startedBy: String?
    let secondary: Color
    /// Lines the user's words may take.
    let wordsLineLimit: Int

    /// Nil when there is nothing to show. `showsStartedBy` is false where the card already names who started the agent.
    init?(files: [String], source: AgentLaunchSource?, secondary: Color, wordsLineLimit: Int = 6, showsStartedBy: Bool = true) {
        let quote = AgentAskEvidence.quote(source, now: Date())
        let startedBy = quote == nil && showsStartedBy ? AgentAskEvidence.startedBy(source) : nil
        guard !files.isEmpty || quote != nil || startedBy != nil else { return nil }
        self.files = files; self.quote = quote; self.startedBy = startedBy
        self.secondary = secondary; self.wordsLineLimit = wordsLineLimit
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !files.isEmpty { AgentAskFilesLine(files: files, secondary: secondary) }
            if let quote {
                // How the agent came to exist: one exchange, each line led by its speaker.
                VStack(alignment: .leading, spacing: 4) {
                    if let proposal = quote.proposal {
                        Text("\(Text("\(quote.launcher):").fontWeight(.medium))  \(proposal)")
                            .font(.caption).foregroundStyle(secondary)
                            .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    }
                    let speaker = quote.proposal == nil ? "You, to \(quote.launcher)" : "You"
                    Text("\(Text("\(speaker):").fontWeight(.medium).foregroundStyle(secondary))  \(quote.words)")
                        .font(.caption)
                        .lineLimit(wordsLineLimit).fixedSize(horizontal: false, vertical: true)
                        .help(quote.words)
                    if let time = quote.time {
                        Text(time).font(.caption2).foregroundStyle(secondary.opacity(0.8))
                    }
                }
                .padding(.leading, 8)
                .overlay(alignment: .leading) { Rectangle().fill(secondary.opacity(0.45)).frame(width: 2) }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel([quote.proposal.map { "\(quote.launcher): \($0)" }, "\(quote.attribution): \(quote.words)"]
                    .compactMap { $0 }.joined(separator: ". "))
            } else if let startedBy {
                Text(startedBy).font(.caption).foregroundStyle(secondary)
            }
        }
    }
}

/// The files a question names, beneath it: one line of names, the full paths on hover.
struct AgentAskFilesLine: View {
    let files: [String]
    let secondary: Color

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Image(systemName: "doc.text").imageScale(.small)
            Text(AgentAskEvidence.fileLine(files)).fixedSize(horizontal: false, vertical: true)
        }
        .font(.system(.caption, design: .monospaced)).foregroundStyle(secondary)
        .help(files.joined(separator: "\n"))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Files: \(files.joined(separator: ", "))")
    }
}
