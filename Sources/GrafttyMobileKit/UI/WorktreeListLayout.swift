#if canImport(UIKit)
import GrafttyProtocol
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
    @Binding var isPresented: Bool
    @ViewBuilder let content: () -> MobileWorktreeReportContent

    func body(content view: Content) -> some View {
        view.popover(isPresented: $isPresented, arrowEdge: .leading) {
            content().presentationCompactAdaptation(.sheet)
        }
    }
}
#endif
