#if canImport(UIKit)
import GrafttyProtocol
import GrafttyCommandUI
import SwiftUI

struct SidebarWorktreeViewportRow: Equatable {
    var id: String
    var minY: CGFloat
    var maxY: CGFloat
    var projectID: String? = nil

    static func topVisible(in rows: [Self]) -> String? {
        rows.filter { $0.maxY > 0 }.min { $0.minY < $1.minY }?.id
    }
}

struct SidebarWorktreeViewportPreference: PreferenceKey {
    static let defaultValue: [SidebarWorktreeViewportRow] = []
    static func reduce(value: inout [SidebarWorktreeViewportRow], nextValue: () -> [SidebarWorktreeViewportRow]) {
        value.append(contentsOf: nextValue())
    }
}

/// A row's or tile's report, a popover that becomes a sheet on iPhone.
struct ReportPopover: ViewModifier {
    typealias Reveal = @MainActor (TerminalRevealRequest, (TerminalRevealRequest) async -> Bool) async -> Bool
    @Binding var isPresented: Bool
    /// Shows a message of the report in the terminal, given the window's own action.
    let reveal: Reveal
    @ViewBuilder let content: () -> MobileWorktreeReportContent

    func body(content view: Content) -> some View {
        view.popover(isPresented: $isPresented, arrowEdge: .leading) {
            content().presentationCompactAdaptation(.sheet)
                .transformEnvironment(\.worktreeContextActions) { actions in
                    guard let onScreen = actions?.revealInTerminal else { return }
                    actions?.revealInTerminal = { await reveal($0, onScreen) }
                }
        }
    }
}
#endif
