import SwiftUI

@MainActor @Observable final class SwiftUIListModel {
    var rows: [TrialRow] = []
    var position = ScrollPosition(idType: String.self, edge: .bottom)
    var following = true
}

private struct ListBody: View {
    @Bindable var model: SwiftUIListModel
    var body: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(model.rows) { TrialRowView(row: $0).equatable() }
            }.scrollTargetLayout()
        }
        .scrollPosition($model.position, anchor: model.following ? .bottom : .top)
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        .defaultScrollAnchor(model.following ? .bottom : .top, for: .sizeChanges)
    }
}

@MainActor final class SwiftUIList: TrialList {
    private let model = SwiftUIListModel()
    #if os(macOS)
    private lazy var host: PlatformView = NSHostingView(rootView: ListBody(model: model))
    #else
    private lazy var controller = UIHostingController(rootView: ListBody(model: model))
    private var host: PlatformView { controller.safeAreaRegions = []; return controller.view }
    #endif
    var view: PlatformView { host }
    var following: Bool { get { model.following } set { model.following = newValue } }
    var scrollView: PlatformScrollView? { Self.find(in: view) }

    private static func find(in view: PlatformView) -> PlatformScrollView? {
        if let scroll = view as? PlatformScrollView { return scroll }
        for child in view.subviews { if let found = find(in: child) { return found } }
        return nil
    }

    func show(_ rows: [TrialRow]) {
        model.rows = rows
        if model.following { model.position.scrollTo(edge: .bottom) }
    }

    func jump(to id: String) {
        model.following = false
        model.position.scrollTo(id: id, anchor: .top)
    }
}
