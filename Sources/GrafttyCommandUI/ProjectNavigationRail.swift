import SwiftUI
import GrafttyProtocol
#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

public enum ProjectAccentColor {
    private static let palette: [Color] = [.purple, .orange, .pink, .green, .gray, .teal, .blue, .indigo]
    public static func color(for project: SidebarProject) -> Color {
        guard let hex = project.accentHex, hex.count == 6, let value = UInt32(hex, radix: 16) else {
            return palette[project.colorIndex]
        }
        return Color(red: Double((value >> 16) & 255) / 255,
                     green: Double((value >> 8) & 255) / 255,
                     blue: Double(value & 255) / 255)
    }
}

public struct ProjectIdentityView: View {
    public let project: SidebarProject
    public var imageData: Data?
    public var size: CGFloat
    public init(project: SidebarProject, imageData: Data? = nil, size: CGFloat = 28) {
        self.project = project; self.imageData = imageData; self.size = size
    }
    private var accent: Color { ProjectAccentColor.color(for: project) }
    public var body: some View {
        Group {
            if let image = decodedImage {
                image.resizable().scaledToFit().padding(size < 20 ? 1 : 2)
            } else {
                Text(project.displayInitials).font(.system(size: size < 20 ? 8 : 11, weight: .semibold))
                    .foregroundStyle(accent)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(accent.opacity(0.16))
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size < 20 ? 4 : 6))
        .overlay(RoundedRectangle(cornerRadius: size < 20 ? 4 : 6).strokeBorder(.secondary.opacity(0.35)))
        .accessibilityHidden(true)
    }
    private var decodedImage: Image? {
        guard let imageData, imageData.count <= 65536 else { return nil }
        return ProjectIconImage.image(imageData)
    }
}

public struct ProjectNavigationRail: View {
    public var projects: [SidebarProject]
    public var counts: [String: Int]
    public var workingCounts: [String: Int]
    public var icons: [String: Data]
    public var selectedID: String?
    @Binding public var collapsed: Bool
    @Binding public var expandedWidth: Double
    public var onSelect: (SidebarProject) -> Void
    public var onMove: (String, String, Bool) -> Void
    public var menu: (SidebarProject) -> AnyView
    public var allowsReordering: Bool
    public var canExpand: Bool
    public var selectionColor: Color
    public var localDeviceID: RemoteDeviceID?
    public var management: () -> AnyView
    public var aboveManagement: () -> AnyView
    #if os(macOS)
    private var nativeMenu: ((SidebarProject) -> NSMenu)?
    #endif
    @State private var resizeStartWidth: Double?

    public init(projects: [SidebarProject], counts: [String: Int], workingCounts: [String: Int] = [:], icons: [String: Data], selectedID: String?,
                collapsed: Binding<Bool>, expandedWidth: Binding<Double> = .constant(196), allowsReordering: Bool = true, canExpand: Bool = true, selectionColor: Color = .primary.opacity(0.16),
                onSelect: @escaping (SidebarProject) -> Void,
                onMove: @escaping (String, String, Bool) -> Void,
                localDeviceID: RemoteDeviceID? = nil,
                aboveManagement: @escaping () -> AnyView = { AnyView(EmptyView()) },
                management: @escaping () -> AnyView = { AnyView(EmptyView()) },
                menu: @escaping (SidebarProject) -> AnyView = { _ in AnyView(EmptyView()) }) {
        self.projects = projects; self.counts = counts; self.icons = icons; self.selectedID = selectedID
        self.workingCounts = workingCounts
        self.localDeviceID = localDeviceID; self.management = management
        self.aboveManagement = aboveManagement
        self._collapsed = collapsed; self._expandedWidth = expandedWidth; self.onSelect = onSelect
        self.onMove = onMove; self.menu = menu; self.allowsReordering = allowsReordering; self.canExpand = canExpand; self.selectionColor = selectionColor
    }
    private var railWidth: Double {
        SidebarLayoutPolicy.railWidth(collapsed: collapsed, expandedWidth: expandedWidth, isMobile: isMobile)
    }

    private var isMobile: Bool {
        #if os(iOS)
        true
        #else
        false
        #endif
    }

    public var body: some View {
        VStack(spacing: 0) {
            if !isMobile || !collapsed {
                HStack {
                    if !collapsed { Text("Projects").font(.caption).foregroundStyle(.secondary); Spacer() }
                }.frame(height: 40).padding(.horizontal, 10)
            }
            ScrollView {
                LazyVStack(spacing: 3) {
                    ForEach(projects) { project in
                        projectButton(project)
                            .modifier(ProjectReorderTarget(projectID: project.id, allowsReordering: allowsReordering,
                                onSelect: { onSelect(project) }, onDrop: { payload, placement in
                                    payload.performMove(to: project.id, placement: placement, projectIDs: projects.map(\.id),
                                                        allowsReordering: allowsReordering, onMove: onMove)
                                }))
                    }
                }.padding(.horizontal, isMobile && collapsed ? 2 : 6)
            }
            aboveManagement()
            if collapsed { management() }
            HStack {
                if !collapsed { management(); Spacer() }
                Button { collapsed.toggle() } label: {
                    Image(systemName: collapsed ? "chevron.right" : "chevron.left")
                        .frame(minWidth: 36, minHeight: 40).contentShape(Rectangle())
                }
                    .buttonStyle(.plain)
                    .disabled(collapsed && !canExpand)
                    .help(collapsed ? "Expand project rail" : "Collapse project rail")
                    .accessibilityLabel(collapsed ? "Expand project rail" : "Collapse project rail")
            }.padding(.horizontal, isMobile && collapsed ? 2 : 10)
        }
        .frame(width: railWidth)
        .clipped()
        .overlay(alignment: .trailing) {
            if canExpand { resizeHandle }
        }
    }

    private var resizeHandle: some View {
        Color.clear
            .frame(width: 10)
            .contentShape(Rectangle())
            .modifier(ResizeCursorModifier(isHorizontal: true))
            .help("Drag to resize or collapse projects")
            .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .global)
                .onChanged { value in
                    if resizeStartWidth == nil {
                        resizeStartWidth = railWidth
                    }
                    let size = SidebarLayoutPolicy.resizedRail(
                        proposedWidth: (resizeStartWidth ?? 196) + value.translation.width,
                        expandedWidth: expandedWidth)
                    expandedWidth = size.expandedWidth
                    collapsed = size.collapsed
                }
                .onEnded { _ in resizeStartWidth = nil })
            .accessibilityLabel("Project rail width")
            .accessibilityValue(collapsed ? "Collapsed" : "\(Int(expandedWidth)) points")
            .accessibilityAdjustableAction { direction in
                let width = railWidth
                let proposed = direction == .increment ? max(128, width + 20) : width - 20
                let size = SidebarLayoutPolicy.resizedRail(proposedWidth: proposed, expandedWidth: expandedWidth)
                expandedWidth = size.expandedWidth
                collapsed = size.collapsed
            }
    }
    private func projectButton(_ project: SidebarProject) -> some View {
        let ownerHelp = project.owner.map { " on " + $0.deviceLabel } ?? ""
        let ownerAccessibility = project.owner.map { ", " + $0.deviceLabel } ?? ""
        let statusHelp = project.isAvailable ? "" : " · Offline"
        let helpText = "Open \(project.name) worktrees" + ownerHelp + statusHelp
        let accessibilityText = "Open \(project.name) worktrees, \(counts[project.id, default: 0]) pending requests, \(workingCounts[project.id, default: 0]) agents working" + ownerAccessibility
        return Button { onSelect(project) } label: {
            HStack(spacing: 9) {
                ProjectIdentityView(project: project, imageData: icons[project.id])
                    .overlay(alignment: .bottomLeading) {
                        if collapsed, let owner = project.owner, owner.deviceID != localDeviceID {
                            Image(systemName: "network").font(.system(size: 8))
                                .padding(2).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 3))
                        }
                    }
                    .frame(height: 44)
                    .overlay(alignment: .topTrailing) {
                        if !collapsed && expandedWidth < 160 { SidebarActivityBadge(counts[project.id, default: 0]) }
                    }
                    .overlay(alignment: .bottomTrailing) {
                        if !collapsed && expandedWidth < 160 { SidebarActivityBadge(workingCounts[project.id, default: 0], kind: .working) }
                    }
                if !collapsed {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(project.name).font(.callout).lineLimit(1)
                        if let subtitle = project.ownerSubtitle(localDeviceID: localDeviceID) {
                            Text(subtitle).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    Spacer(minLength: 0)
                    if expandedWidth >= 160 {
                        HStack(spacing: 4) {
                            SidebarActivityBadge(workingCounts[project.id, default: 0], kind: .working)
                            SidebarActivityBadge(counts[project.id, default: 0])
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, minHeight: 44)
            .overlay(alignment: .topTrailing) { if collapsed { SidebarActivityBadge(counts[project.id, default: 0]) } }
            .overlay(alignment: .bottomTrailing) { if collapsed { SidebarActivityBadge(workingCounts[project.id, default: 0], kind: .working) } }
            .padding(.horizontal, collapsed ? 0 : 8)
            .contentShape(Rectangle())
            .background(selectedID == project.id ? selectionColor : .clear, in: RoundedRectangle(cornerRadius: 6))
        }.buttonStyle(.plain)
            .help(helpText)
            .accessibilityLabel(accessibilityText)
            #if os(macOS)
            .overlay(ProjectRailRightClickMenuOverlay {
                buildNativeMenu(for: project)
            })
            #else
            .contextMenu {
                if allowsReordering, let index = projects.firstIndex(where: { $0.id == project.id }) {
                    if index > 0 { Button("Move Up") { onMove(project.id, projects[index-1].id, false) } }
                    if index+1 < projects.count { Button("Move Down") { onMove(project.id, projects[index+1].id, true) } }
                }
                menu(project)
            }
            #endif
            .accessibilityAction(named: "Move Up") { move(project.id, offset: -1) }
            .accessibilityAction(named: "Move Down") { move(project.id, offset: 1) }
    }
    private func move(_ id: String, offset: Int) {
        guard allowsReordering, let index = projects.firstIndex(where: { $0.id == id }), projects.indices.contains(index + offset) else { return }
        onMove(id, projects[index + offset].id, offset > 0)
    }

    #if os(macOS)
    /// Lazy macOS right-click menu builder for project rows (PERF-1.85).
    public func projectMenu(_ build: @escaping (SidebarProject) -> NSMenu) -> Self {
        var copy = self
        copy.nativeMenu = build
        return copy
    }

    func buildNativeMenu(for project: SidebarProject) -> NSMenu? {
        let result = NSMenu()
        if allowsReordering, let index = projects.firstIndex(where: { $0.id == project.id }) {
            if index > 0 {
                let targetID = projects[index - 1].id
                result.addItem(ProjectRailMenuItem(title: "Move Up") {
                    onMove(project.id, targetID, false)
                })
            }
            if index + 1 < projects.count {
                let targetID = projects[index + 1].id
                result.addItem(ProjectRailMenuItem(title: "Move Down") {
                    onMove(project.id, targetID, true)
                })
            }
        }
        if let extra = nativeMenu?(project), !extra.items.isEmpty {
            let items = extra.items
            extra.removeAllItems()
            if !result.items.isEmpty, items.first?.isSeparatorItem != true {
                result.addItem(.separator())
            }
            for item in items {
                result.addItem(item)
            }
        }
        if result.items.last?.isSeparatorItem == true {
            result.removeItem(at: result.numberOfItems - 1)
        }
        return result.items.isEmpty ? nil : result
    }
    #endif
}

#if os(macOS)
private struct ProjectRailRightClickMenuOverlay: NSViewRepresentable {
    let build: () -> NSMenu?

    func makeNSView(context: Context) -> ProjectRailRightClickMenuHostView {
        let view = ProjectRailRightClickMenuHostView()
        view.build = build
        return view
    }

    func updateNSView(_ view: ProjectRailRightClickMenuHostView, context: Context) {
        view.build = build
    }
}

final class ProjectRailRightClickMenuHostView: NSView {
    var build: (() -> NSMenu?)?
    var currentEvent: () -> NSEvent? = { NSApp.currentEvent }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard Self.shouldAcceptHit(for: currentEvent()) else { return nil }
        return super.hitTest(point)
    }

    static func shouldAcceptHit(for event: NSEvent?) -> Bool {
        guard let event else { return false }
        switch event.type {
        case .rightMouseDown, .rightMouseUp:
            return true
        case .leftMouseDown, .leftMouseUp:
            return event.modifierFlags.contains(.control)
        default:
            return false
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? { build?() }
}

private final class ProjectRailMenuItem: NSMenuItem {
    private let runAction: () -> Void

    init(title: String, action: @escaping () -> Void, keyEquivalent: String = "") {
        self.runAction = action
        super.init(title: title, action: #selector(invoke), keyEquivalent: keyEquivalent)
        self.target = self
    }

    required init(coder: NSCoder) { fatalError("init(coder:) is not used") }

    @objc private func invoke() { runAction() }
}
#endif
