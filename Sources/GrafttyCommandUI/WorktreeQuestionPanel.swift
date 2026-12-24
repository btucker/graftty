import SwiftUI

/// A waiting question and its answer controls, for display beside the question's document.
package struct WorktreeQuestionPanel: View {
    let context: SidebarWorktreeContext
    let missingFiles: [String]
    /// Reports the full content height, so a panel below the document can fit it.
    var onContentHeight: (CGFloat) -> Void

    package init(context: SidebarWorktreeContext, missingFiles: [String], onContentHeight: @escaping (CGFloat) -> Void = { _ in }) {
        self.context = context
        self.missingFiles = missingFiles
        self.onContentHeight = onContentHeight
    }

    static func missingFilesMessage(_ files: [String]) -> String? {
        files.isEmpty ? nil : "Couldn't open \(files.formatted(.list(type: .and).locale(Locale(identifier: "en_US"))))."
    }

    package var body: some View {
        ScrollView {
            content.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { onContentHeight($0) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("worktree.question.panel")
    }

    var content: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let message = Self.missingFilesMessage(missingFiles) {
                Label(message, systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            // The document is already beside the question, so its files are not listed again.
            WorktreeContextAsk(context: context, secondary: .secondary,
                evidence: AgentAskEvidenceView(files: [],
                    source: AgentAskEvidence.launchSource(context: context, session: context.questionPaneID),
                    secondary: .secondary))
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
