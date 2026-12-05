import Observation
import SwiftUI
import GrafttyProtocol

/// Shows skipped skills and plugins before Mac or mobile starts a worktree or resumes a conversation.
@MainActor @Observable
public final class SkippedSkillsNotice {
    public private(set) var skills: [ClaudeProfileSkippedSkill] = []
    @ObservationIgnored private var waiting: CheckedContinuation<Void, Never>?

    public init() {}

    /// Returns at once when nothing was skipped; otherwise after Continue or cancellation.
    public func acknowledge(_ skipped: [ClaudeProfileSkippedSkill]) async {
        guard !skipped.isEmpty else { return }
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { return continuation.resume() }
                skills = skipped
                waiting = continuation
            }
        } onCancel: {
            Task { @MainActor in self.dismiss() }
        }
    }

    public func dismiss() {
        skills = []
        waiting?.resume()
        waiting = nil
    }
}

public struct SkippedSkillsNoticeView: View {
    let notice: SkippedSkillsNotice

    public init(_ notice: SkippedSkillsNotice) { self.notice = notice }

    public var body: some View {
        if !notice.skills.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text("Some source configuration could not be installed")
                    .font(.subheadline.weight(.medium))
                let rows = VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(notice.skills.enumerated()), id: \.offset) { _, skill in
                        Text("\(skill.name) — \(skill.reason)").font(.caption).foregroundStyle(.secondary)
                    }
                }
                // An unusable shared skill store skips every linked skill; keep Continue on screen.
                if notice.skills.count > 6 {
                    ScrollView { rows.frame(maxWidth: .infinity, alignment: .leading) }.frame(height: 120)
                } else {
                    rows
                }
                HStack {
                    Spacer()
                    Button("Continue") { notice.dismiss() }
                }
            }
            .textSelection(.enabled)
            .accessibilityIdentifier("skipped-claude-skills")
        }
    }
}
