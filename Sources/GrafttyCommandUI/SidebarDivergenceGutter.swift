import GrafttyProtocol
import SwiftUI

/// `↑X[+] ↓Y` divergence summary shared by the Mac and mobile worktree rows,
/// as one concatenated `Text` so both tokens share a text run (native
/// baseline/kerning, no HStack gap) while carrying their own colors. The
/// ahead side shows `↑0+` when there are uncommitted changes so the dirty
/// indicator never disappears; the behind side uses a less-muted foreground. An unfinished
/// merge draws both like a PR badge's merge conflict. Callers decide when
/// stats are empty enough to omit the gutter.
public struct SidebarDivergenceGutter: View {
    /// What the merge styling means (DIVERGE-1.9), for hover and VoiceOver. It holds whether the
    /// conflicts are still open or already resolved, and whoever started the merge.
    public static let mergeExplanation = "Unfinished merge: commit it or abort it"

    let ahead: Int
    let behind: Int
    let hasUncommittedChanges: Bool
    let aheadColor: Color
    let behindColor: Color
    let mergeInProgress: Bool

    public init(ahead: Int, behind: Int, hasUncommittedChanges: Bool, aheadColor: Color, behindColor: Color = .primary.opacity(0.75),
                mergeInProgress: Bool = false) {
        self.ahead = ahead
        self.behind = behind
        self.hasUncommittedChanges = hasUncommittedChanges
        self.aheadColor = aheadColor
        self.behindColor = behindColor
        self.mergeInProgress = mergeInProgress
    }

    /// Each side's token, or nil when it has nothing to say. An unfinished
    /// merge always has a token to style.
    public static func tokens(ahead: Int, behind: Int, hasUncommittedChanges: Bool,
                              mergeInProgress: Bool = false) -> (ahead: String?, behind: String?) {
        (ahead > 0 || hasUncommittedChanges || (mergeInProgress && behind == 0) ? "↑\(ahead)\(hasUncommittedChanges ? "+" : "")" : nil,
         behind > 0 ? "↓\(behind)" : nil)
    }

    public var body: some View {
        let tokens = Self.tokens(ahead: ahead, behind: behind, hasUncommittedChanges: hasUncommittedChanges,
                                 mergeInProgress: mergeInProgress)
        if mergeInProgress {
            let counts = [tokens.ahead, tokens.behind].compactMap { $0 }.joined(separator: " ")
            Text(counts)
                .foregroundColor(PRInfo.Mergeable.conflicting.statusColor)
                .font(Self.font)
                .padding(.horizontal, 3)
                .mergeConflictOutline(true)
                .accessibilityLabel("\(counts), \(Self.mergeExplanation)")
        } else {
            commitsText(tokens).font(Self.font)
        }
    }

    private static let font = Font.system(size: 10, design: .monospaced)

    private func commitsText(_ tokens: (ahead: String?, behind: String?)) -> Text {
        let aheadText = tokens.ahead.map { Text($0).foregroundColor(aheadColor) }
        let behindText = tokens.behind.map { Text($0).foregroundColor(behindColor) }
        switch (aheadText, behindText) {
        case let (ahead?, behind?): return ahead + Text(" ") + behind
        case let (ahead?, nil): return ahead
        case let (nil, behind?): return behind
        case (nil, nil): return Text("")
        }
    }
}
