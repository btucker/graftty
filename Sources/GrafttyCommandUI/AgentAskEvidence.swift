import Foundation
import GrafttyProtocol
import SwiftUI

/// What sits beneath an agent's question: the files it named, and the user's
/// own words that started it, only when the host verified them (CONTEXT-112).
public enum AgentAskEvidence {
    public struct Quote: Equatable {
        /// "You, to <launcher> · <time>".
        public let attribution: String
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

    /// The file names as one line, separated by " · ".
    public static func fileLine(_ files: [String]) -> String {
        fileNames(files).map(\.name).joined(separator: " · ")
    }

    /// Nil unless the host recorded words the user typed. The time is that of
    /// the words, with the day when it is not `now`'s day.
    public static func quote(_ source: AgentLaunchSource?, now: Date,
                             locale: Locale = .autoupdatingCurrent, timeZone: TimeZone = .autoupdatingCurrent) -> Quote? {
        guard let source, let words = source.words?.trimmingCharacters(in: .whitespacesAndNewlines), !words.isEmpty
        else { return nil }
        var attribution = "You, to \(source.launcherName)"
        if let at = source.inputAt {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
            func format(_ template: String) -> String {
                let formatter = DateFormatter()
                formatter.locale = locale
                formatter.timeZone = timeZone
                formatter.setLocalizedDateFormatFromTemplate(template)
                // ICU puts a narrow no-break space before the day period; the line uses plain spaces.
                return formatter.string(from: at).replacingOccurrences(of: "\u{202F}", with: " ")
            }
            let time = format("jmm")
            attribution += " · " + (calendar.isDate(at, inSameDayAs: now) ? time : format("MMMd") + ", " + time)
        }
        let ended = source.wordsTruncated == true && !words.hasSuffix("…") ? words + "…" : words
        let proposal = source.answeredProposal?.trimmingCharacters(in: .whitespacesAndNewlines)
        return Quote(attribution: attribution, proposal: proposal?.isEmpty == false ? proposal : nil, words: ended)
    }

    /// Names the launcher when no words of the user's can be shown.
    public static func startedBy(_ source: AgentLaunchSource?) -> String? {
        guard let source, quote(source, now: source.launchedAt) == nil,
              !source.launcherName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return "Started by \(source.launcherName)"
    }

    /// The launch source of the agent in `session`, the pane that asks. Nil
    /// unless exactly one agent runs there, so words never show under another agent's question.
    public static func launchSource(context: SidebarWorktreeContext, session: String?) -> AgentLaunchSource? {
        guard let session else { return nil }
        let agents = (context.worktree.agents ?? []).filter { $0.sessionName == session }
        return agents.count == 1 ? agents[0].launchSource : nil
    }
}

/// File names and the user's verified words, beneath a question (CONTEXT-112).
struct AgentAskEvidenceView: View {
    let files: [String]
    let source: AgentLaunchSource?
    let secondary: Color
    /// Lines the user's words may take.
    var wordsLineLimit: Int = 6
    /// False where the card already names who started the agent.
    var showsStartedBy: Bool = true

    static func isEmpty(files: [String], source: AgentLaunchSource?, showsStartedBy: Bool = true) -> Bool {
        files.isEmpty && AgentAskEvidence.quote(source, now: Date()) == nil
            && (!showsStartedBy || AgentAskEvidence.startedBy(source) == nil)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !files.isEmpty {
                let paths = files.joined(separator: "\n")
                Text(AgentAskEvidence.fileLine(files))
                    .font(.system(.caption, design: .monospaced)).foregroundStyle(secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 220, alignment: .leading)
                    .help(paths)
                    .accessibilityLabel("Files: \(files.joined(separator: ", "))")
            }
            if let quote = AgentAskEvidence.quote(source, now: Date()) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(quote.attribution).font(.caption).foregroundStyle(secondary)
                    if let proposal = quote.proposal {
                        Text(proposal).font(.caption).foregroundStyle(secondary)
                            .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    }
                    Text(quote.words).font(.body)
                        .lineLimit(wordsLineLimit).fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, 8)
                        .overlay(alignment: .leading) { Rectangle().fill(.orange).frame(width: 2) }
                        .help(quote.words)
                }
                .accessibilityElement(children: .combine)
            } else if showsStartedBy, let startedBy = AgentAskEvidence.startedBy(source) {
                Text(startedBy).font(.caption).foregroundStyle(secondary)
            }
        }
    }
}
