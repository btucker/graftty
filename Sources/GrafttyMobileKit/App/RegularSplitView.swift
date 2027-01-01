#if canImport(UIKit)
import GrafttyProtocol
import Observation
import SwiftUI
import UIKit

/// Native `UISplitViewController` bridge for the regular-width mobile layout.
///
/// SwiftUI's `NavigationSplitView` re-dirties `_UIHostingView` inside
/// `CA::Layer::layout_and_display_if_needed` while `AttributeGraph`'s
/// `TypeDescriptorCache::drain_queue` builds column layout descriptors on a
/// background queue on iOS 26.5, spinning for thousands of passes under CPU
/// contention (#704). Hosting each column in its own `UINavigationController`
/// + `UIHostingController` inside `UISplitViewController(style: .doubleColumn)`
/// avoids `NavigationSplitCoordinator.updateStackCoordinators` while keeping
/// native two-column tiled navigation, system sidebar toggle chrome, and
/// interactive column sizing.
struct RegularSplitView<Sidebar: View, Detail: View>: View {
    @Binding var columnVisibility: NavigationSplitViewVisibility
    let minSidebarWidth: CGFloat
    let idealSidebarWidth: CGFloat
    let maxSidebarWidth: CGFloat
    let isDarkTheme: Bool
    let arrowKeys: WorktreeArrowKeys?
    let sidebar: Sidebar
    let detail: Detail

    @State private var sidebarWidthBox = SidebarWidthBox()

    init(
        columnVisibility: Binding<NavigationSplitViewVisibility>,
        minSidebarWidth: CGFloat,
        idealSidebarWidth: CGFloat,
        maxSidebarWidth: CGFloat,
        isDarkTheme: Bool,
        arrowKeys: WorktreeArrowKeys? = nil,
        @ViewBuilder sidebar: () -> Sidebar,
        @ViewBuilder detail: () -> Detail
    ) {
        self._columnVisibility = columnVisibility
        self.minSidebarWidth = minSidebarWidth
        self.idealSidebarWidth = idealSidebarWidth
        self.maxSidebarWidth = maxSidebarWidth
        self.isDarkTheme = isDarkTheme
        self.arrowKeys = arrowKeys
        self.sidebar = sidebar()
        self.detail = detail()
    }

    var body: some View {
        RegularSplitControllerRepresentable(
            columnVisibility: $columnVisibility,
            minSidebarWidth: minSidebarWidth,
            idealSidebarWidth: idealSidebarWidth,
            maxSidebarWidth: maxSidebarWidth,
            isDarkTheme: isDarkTheme,
            arrowKeys: arrowKeys,
            sidebar: sidebar,
            detail: detail,
            onSidebarWidthChange: { width in
                if sidebarWidthBox.width != width {
                    sidebarWidthBox.width = width
                }
            }
        )
        .ignoresSafeArea()
        .background(SidebarWidthPreferenceEmitter(box: sidebarWidthBox))
    }
}

/// Decouples `SidebarWidthKey` preference publication from `RegularSplitView.body`
/// so width measurements do not trigger `updateUIViewController` or re-root
/// both columns on every layout or interactive drag step.
@MainActor
@Observable
private final class SidebarWidthBox {
    var width: Double = 0
}

private struct SidebarWidthPreferenceEmitter: View {
    let box: SidebarWidthBox

    var body: some View {
        Color.clear.preference(key: SidebarWidthKey.self, value: box.width)
    }
}

/// Forwards parent `EnvironmentValues` (custom keys, `scenePhase`,
/// `defaultAppStorage`, etc.) across the `UIHostingController` boundary while
/// preserving UIKit's per-column trait-derived environment values and theme
/// color scheme.
private struct RegularSplitColumnRoot<Content: View>: View {
    let parentEnvironment: EnvironmentValues
    let isDarkTheme: Bool
    let content: Content

    var body: some View {
        content
            .transformEnvironment(\.self) { target in
                let horizontal = target.horizontalSizeClass
                let vertical = target.verticalSizeClass
                let scale = target.displayScale
                let dynamicTypeSize = target.dynamicTypeSize
                let legibilityWeight = target.legibilityWeight
                let layoutDirection = target.layoutDirection
                let editMode = target.editMode
                let locale = target.locale
                let calendar = target.calendar
                let timeZone = target.timeZone
                target = parentEnvironment
                target.horizontalSizeClass = horizontal
                target.verticalSizeClass = vertical
                target.displayScale = scale
                target.colorScheme = isDarkTheme ? .dark : .light
                target.dynamicTypeSize = dynamicTypeSize
                target.legibilityWeight = legibilityWeight
                target.layoutDirection = layoutDirection
                target.editMode = editMode
                target.locale = locale
                target.calendar = calendar
                target.timeZone = timeZone
            }
    }
}

private final class RegularSplitPrimaryHost<Content: View>: UIHostingController<RegularSplitColumnRoot<Content>> {
    var onLayout: (@MainActor () -> Void)?

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        onLayout?()
    }
}

final class RegularSplitViewController: UISplitViewController {
    var onLayout: (@MainActor () -> Void)?
    var arrowKeys: WorktreeArrowKeys?

    /// UIKit asks on every key press, so this follows the focused text.
    override var keyCommands: [UIKeyCommand]? {
        guard let arrowKeys else { return super.keyCommands }
        return (super.keyCommands ?? [])
            + arrowKeys.keyCommands(over: arrowKeys.window.focusedResponder, action: #selector(performArrowCommand(_:)))
    }

    @objc func performArrowCommand(_ key: UIKeyCommand) {
        guard let command = (key.propertyList as? String).flatMap(WorktreeArrowCommand.init(rawValue:)) else { return }
        arrowKeys?.perform(command)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        onLayout?()
    }
}

private struct RegularSplitControllerRepresentable<Sidebar: View, Detail: View>: UIViewControllerRepresentable {
    @Binding var columnVisibility: NavigationSplitViewVisibility
    let minSidebarWidth: CGFloat
    let idealSidebarWidth: CGFloat
    let maxSidebarWidth: CGFloat
    let isDarkTheme: Bool
    let arrowKeys: WorktreeArrowKeys?
    let sidebar: Sidebar
    let detail: Detail
    let onSidebarWidthChange: @MainActor (Double) -> Void

    @MainActor
    final class Coordinator: NSObject, UISplitViewControllerDelegate {
        var parent: RegularSplitControllerRepresentable
        var primaryHost: RegularSplitPrimaryHost<Sidebar>?
        var secondaryHost: UIHostingController<RegularSplitColumnRoot<Detail>>?
        var lastAppliedMode: UISplitViewController.DisplayMode
        var pendingUIKitMode: UISplitViewController.DisplayMode?
        var lastAppliedIdealWidth: CGFloat = 0
        var lastReportedSidebarWidth: Double = 0
        var visibilitySyncTask: Task<Void, Never>?
        var widthReportTask: Task<Void, Never>?

        init(_ parent: RegularSplitControllerRepresentable) {
            self.parent = parent
            self.lastAppliedMode = Self.displayMode(for: parent.columnVisibility)
        }

        static func sanitizedWidths(
            min rawMin: CGFloat,
            ideal rawIdeal: CGFloat,
            max rawMax: CGFloat
        ) -> (min: CGFloat, ideal: CGFloat, max: CGFloat) {
            let minWidth = (rawMin.isFinite && rawMin > 0) ? rawMin : 220
            let maxCandidate = (rawMax.isFinite && rawMax > 0) ? rawMax : 676
            let maxWidth = max(minWidth, maxCandidate)
            let idealCandidate = (rawIdeal.isFinite && rawIdeal > 0) ? rawIdeal : minWidth
            let idealWidth = min(maxWidth, max(minWidth, idealCandidate))
            return (minWidth, idealWidth, maxWidth)
        }

        static func displayMode(for visibility: NavigationSplitViewVisibility) -> UISplitViewController.DisplayMode {
            visibility == .detailOnly ? .secondaryOnly : .oneBesideSecondary
        }

        static func visibility(for displayMode: UISplitViewController.DisplayMode) -> NavigationSplitViewVisibility {
            displayMode == .secondaryOnly ? .detailOnly : .all
        }

        func reportSidebarWidth(from split: UISplitViewController) {
            guard !split.isCollapsed else { return }
            let rawWidth: CGFloat
            let columnWidth = split.primaryColumnWidth
            if columnWidth != UISplitViewController.automaticDimension, columnWidth.isFinite, columnWidth > 0 {
                rawWidth = columnWidth
            } else if let primaryView = primaryHost?.viewIfLoaded,
                      primaryView.window != nil,
                      primaryView.bounds.width.isFinite,
                      primaryView.bounds.width > 0 {
                rawWidth = primaryView.bounds.width
            } else {
                return
            }
            let width = Double(rawWidth)
            guard width.isFinite, width > 0 else { return }
            let rounded = (width * 2).rounded() / 2
            guard rounded.isFinite, rounded > 0, rounded != lastReportedSidebarWidth else { return }
            lastReportedSidebarWidth = rounded
            widthReportTask?.cancel()
            widthReportTask = Task { @MainActor [weak self] in
                guard let self, !Task.isCancelled, self.lastReportedSidebarWidth == rounded else { return }
                self.parent.onSidebarWidthChange(rounded)
            }
        }

        private func syncVisibilityFromUIKit(_ svc: UISplitViewController, displayMode: UISplitViewController.DisplayMode) {
            guard !svc.isCollapsed,
                  svc.viewIfLoaded?.window != nil,
                  svc.traitCollection.horizontalSizeClass == .regular else { return }
            let next = Self.visibility(for: displayMode)
            let normalizedMode = Self.displayMode(for: next)
            visibilitySyncTask?.cancel()
            visibilitySyncTask = nil
            if parent.columnVisibility == next {
                pendingUIKitMode = nil
                lastAppliedMode = normalizedMode
                return
            }
            pendingUIKitMode = normalizedMode
            visibilitySyncTask = Task { @MainActor [weak self] in
                guard let self, !Task.isCancelled, self.pendingUIKitMode == normalizedMode else { return }
                self.pendingUIKitMode = nil
                self.lastAppliedMode = normalizedMode
                if self.parent.columnVisibility != next {
                    self.parent.columnVisibility = next
                }
            }
        }

        func splitViewController(
            _ svc: UISplitViewController,
            willChangeTo displayMode: UISplitViewController.DisplayMode
        ) {
            syncVisibilityFromUIKit(svc, displayMode: displayMode)
        }

        func splitViewController(_ svc: UISplitViewController, didShow column: UISplitViewController.Column) {
            syncVisibilityFromUIKit(svc, displayMode: svc.displayMode)
        }

        func splitViewController(_ svc: UISplitViewController, didHide column: UISplitViewController.Column) {
            syncVisibilityFromUIKit(svc, displayMode: svc.displayMode)
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    private func applyColumnWidths(
        to split: UISplitViewController,
        coordinator: Coordinator,
        forceIdeal: Bool
    ) {
        let widths = Coordinator.sanitizedWidths(
            min: minSidebarWidth,
            ideal: idealSidebarWidth,
            max: maxSidebarWidth
        )
        if split.minimumPrimaryColumnWidth != widths.min {
            split.minimumPrimaryColumnWidth = widths.min
        }
        if split.maximumPrimaryColumnWidth != widths.max {
            split.maximumPrimaryColumnWidth = widths.max
        }
        let idealChanged = coordinator.lastAppliedIdealWidth != widths.ideal
        let echoesMeasured = coordinator.lastReportedSidebarWidth > 0
            && abs(Double(widths.ideal) - coordinator.lastReportedSidebarWidth) < 0.5
        if forceIdeal || (idealChanged && !echoesMeasured) {
            coordinator.lastAppliedIdealWidth = widths.ideal
            split.preferredPrimaryColumnWidth = widths.ideal
        } else if idealChanged {
            coordinator.lastAppliedIdealWidth = widths.ideal
        }
    }

    func makeUIViewController(context: Context) -> UISplitViewController {
        let split = RegularSplitViewController(style: .doubleColumn)
        split.arrowKeys = arrowKeys
        arrowKeys?.window.splitView = split
        let coordinator = context.coordinator
        split.delegate = coordinator
        split.preferredSplitBehavior = .tile
        split.presentsWithGesture = true
        split.showsSecondaryOnlyButton = true
        split.displayModeButtonVisibility = .always
        split.primaryBackgroundStyle = .none
        split.overrideUserInterfaceStyle = isDarkTheme ? .dark : .light
        split.view.backgroundColor = .clear

        applyColumnWidths(to: split, coordinator: coordinator, forceIdeal: true)
        let initialMode = Coordinator.displayMode(for: columnVisibility)
        split.preferredDisplayMode = initialMode
        coordinator.lastAppliedMode = initialMode

        let env = context.environment
        let primaryHost = RegularSplitPrimaryHost(
            rootView: RegularSplitColumnRoot(parentEnvironment: env, isDarkTheme: isDarkTheme, content: sidebar)
        )
        primaryHost.view.backgroundColor = .clear
        primaryHost.navigationItem.leftItemsSupplementBackButton = true
        let secondaryHost = UIHostingController(
            rootView: RegularSplitColumnRoot(parentEnvironment: env, isDarkTheme: isDarkTheme, content: detail)
        )
        secondaryHost.view.backgroundColor = .clear
        secondaryHost.navigationItem.leftItemsSupplementBackButton = true

        coordinator.primaryHost = primaryHost
        coordinator.secondaryHost = secondaryHost

        primaryHost.onLayout = { [weak coordinator, weak split] in
            guard let coordinator, let split else { return }
            coordinator.reportSidebarWidth(from: split)
        }
        split.onLayout = { [weak coordinator, weak split] in
            guard let coordinator, let split else { return }
            coordinator.reportSidebarWidth(from: split)
        }

        let primaryNav = UINavigationController(rootViewController: primaryHost)
        primaryNav.view.backgroundColor = .clear
        let secondaryNav = UINavigationController(rootViewController: secondaryHost)
        secondaryNav.view.backgroundColor = .clear

        split.setViewController(primaryNav, for: .primary)
        split.setViewController(secondaryNav, for: .secondary)
        return split
    }

    func updateUIViewController(_ split: UISplitViewController, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        (split as? RegularSplitViewController)?.arrowKeys = arrowKeys

        let style: UIUserInterfaceStyle = isDarkTheme ? .dark : .light
        if split.overrideUserInterfaceStyle != style {
            split.overrideUserInterfaceStyle = style
        }

        applyColumnWidths(to: split, coordinator: coordinator, forceIdeal: false)

        let targetMode = Coordinator.displayMode(for: columnVisibility)
        if let pending = coordinator.pendingUIKitMode {
            if pending == targetMode {
                coordinator.pendingUIKitMode = nil
                coordinator.lastAppliedMode = targetMode
                if split.displayMode == targetMode, split.preferredDisplayMode != targetMode {
                    split.preferredDisplayMode = targetMode
                }
            }
        } else if coordinator.lastAppliedMode != targetMode {
            coordinator.visibilitySyncTask?.cancel()
            coordinator.visibilitySyncTask = nil
            coordinator.lastAppliedMode = targetMode
            if split.preferredDisplayMode != targetMode {
                split.preferredDisplayMode = targetMode
            }
            if split.viewIfLoaded?.window != nil, split.displayMode != targetMode {
                if targetMode == .secondaryOnly {
                    split.hide(.primary)
                } else {
                    split.show(.primary)
                }
            }
        } else if split.displayMode == targetMode, split.preferredDisplayMode != targetMode {
            split.preferredDisplayMode = targetMode
        }

        let env = context.environment
        coordinator.primaryHost?.rootView = RegularSplitColumnRoot(
            parentEnvironment: env,
            isDarkTheme: isDarkTheme,
            content: sidebar
        )
        coordinator.secondaryHost?.rootView = RegularSplitColumnRoot(
            parentEnvironment: env,
            isDarkTheme: isDarkTheme,
            content: detail
        )
    }

    static func dismantleUIViewController(_ split: UISplitViewController, coordinator: Coordinator) {
        coordinator.visibilitySyncTask?.cancel()
        coordinator.visibilitySyncTask = nil
        coordinator.widthReportTask?.cancel()
        coordinator.widthReportTask = nil
        coordinator.pendingUIKitMode = nil
        split.delegate = nil
        coordinator.primaryHost?.onLayout = nil
        (split as? RegularSplitViewController)?.onLayout = nil
        (split as? RegularSplitViewController)?.arrowKeys = nil
    }
}
#endif
