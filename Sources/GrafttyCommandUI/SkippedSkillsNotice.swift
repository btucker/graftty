import Observation
import SwiftUI
import GrafttyProtocol

/// Shows skipped skills and plugins before Mac or mobile starts a worktree or resumes a conversation.
@MainActor @Observable
public final class SkippedSkillsNotice {
    public private(set) var skills: [ClaudeProfileSkippedSkill] = []
    public private(set) var isOverwriting = false
    public private(set) var overwriteError: String?
    public var canOverwrite: Bool {
        onOverwrite != nil && skills.contains { $0.reason == ClaudeProfileSkippedSkill.differentSkillReason }
    }
    @ObservationIgnored private var onOverwrite: (@MainActor () async throws -> [ClaudeProfileSkippedSkill])?
    @ObservationIgnored private var waiting: CheckedContinuation<Void, Never>?

    public init() {}

    /// Returns at once when nothing was skipped; otherwise after Continue, successful overwrite, or cancellation.
    public func acknowledge(
        _ skipped: [ClaudeProfileSkippedSkill],
        onOverwrite: (@MainActor () async throws -> [ClaudeProfileSkippedSkill])? = nil
    ) async {
        guard !skipped.isEmpty else { return }
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { return continuation.resume() }
                skills = skipped
                overwriteError = nil
                isOverwriting = false
                self.onOverwrite = onOverwrite
                waiting = continuation
            }
        } onCancel: {
            Task { @MainActor in self.dismiss() }
        }
    }

    public func overwrite() async {
        guard let handler = onOverwrite, !isOverwriting else { return }
        isOverwriting = true
        overwriteError = nil
        defer { isOverwriting = false }
        do {
            let remaining = try await handler()
            if remaining.isEmpty {
                dismiss()
            } else {
                skills = remaining
                if !remaining.contains(where: { $0.reason == ClaudeProfileSkippedSkill.differentSkillReason }) {
                    onOverwrite = nil
                }
            }
        } catch is CancellationError {
            dismiss()
        } catch {
            overwriteError = error.localizedDescription
        }
    }

    public func dismiss() {
        skills = []
        overwriteError = nil
        isOverwriting = false
        onOverwrite = nil
        waiting?.resume()
        waiting = nil
    }
}

public struct SkippedSkillsNoticeView: View {
    let notice: SkippedSkillsNotice

    public init(_ notice: SkippedSkillsNotice) { self.notice = notice }

    public var body: some View {
        if !notice.skills.isEmpty {
            let details = SkippedSkillsDetails(skills: notice.skills)
            VStack(alignment: .leading, spacing: 6) {
                details.heading
                // An unusable shared skill store skips every linked skill; keep Continue on screen.
                if notice.skills.count > 6 {
                    ScrollView { details.rows.frame(maxWidth: .infinity, alignment: .leading) }.frame(height: 120)
                } else {
                    details.rows
                }
                if let error = notice.overwriteError {
                    Text(error).font(.caption).foregroundStyle(.red)
                }
                HStack {
                    if notice.isOverwriting { ProgressView().controlSize(.small) }
                    Spacer()
                    if notice.canOverwrite {
                        Button("Overwrite Changed Skills") {
                            Task { await notice.overwrite() }
                        }
                        .disabled(notice.isOverwriting)
                    }
                    Button("Continue") { notice.dismiss() }
                        .disabled(notice.isOverwriting)
                }
            }
            .textSelection(.enabled)
            .accessibilityIdentifier("skipped-claude-skills")
        }
    }
}

struct SkippedSkillsDetails {
    let skills: [ClaudeProfileSkippedSkill]

    var heading: some View {
        Group {
            if skills.count == 1 {
                Text("1 item skipped")
            } else {
                Text("\(skills.count) items skipped")
            }
        }
        .font(.subheadline.weight(.medium))
        .accessibilityAddTraits(.isHeader)
    }

    var rows: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(skills.enumerated()), id: \.offset) { _, skill in
                Text("\(skill.name) — \(skill.reason)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
