import Observation
import SwiftUI
import GrafttyProtocol

/// Pauses a setup flow after the runner profile is installed, before it creates the
/// worktree or moves conversations, until the user has seen which Claude skills were
/// left out of the profile. Shared by Mac and mobile.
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
                Text(notice.skills.count == 1 ? "1 Claude skill wasn’t copied" : "\(notice.skills.count) Claude skills weren’t copied")
                    .font(.subheadline.weight(.medium))
                let rows = VStack(alignment: .leading, spacing: 6) {
                    ForEach(notice.skills, id: \.name) { skill in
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
