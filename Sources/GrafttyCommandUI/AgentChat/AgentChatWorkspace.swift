import GrafttyProtocol
import SwiftUI

public struct ChatWorkspaceAgent: Identifiable {
    public let id: String
    let name: String
    let assignment: String
    let active: Bool
    let updated: Date?
    let connection: AgentChatConnection
    let model: AgentChatModel
    let completion: String?
    public init(info: AgentSessionInfo, model: AgentChatModel, connection: AgentChatConnection) {
        self.init(id: info.id, name: info.name, assignment: "\(info.id)/\(info.assignmentID ?? "")", active: false,
                  updated: info.finishedAt ?? info.nowUpdatedAt.map(Date.init(timeIntervalSinceReferenceDate:)),
                  model: model, completion: info.isCompleted ? (info.result ?? "Assignment finished.") : nil,
                  connection: connection)
    }
    public init(id: String, name: String, assignment: String, active: Bool, updated: Date?, model: AgentChatModel, completion: String? = nil, connection: AgentChatConnection) {
        self.model = model
        self.completion = completion
        self.id = id
        self.name = name
        self.assignment = assignment
        self.active = active
        self.updated = updated
        self.connection = connection
    }
}

enum ChatAgentPresence {
    static func isRecent(active: Bool, updated: Date?, now: Date) -> Bool {
        active || updated.map { now.timeIntervalSince($0) <= 900 } == true
    }

    static func paths(in items: [AgentChatItem]) -> [String] {
        var seen = Set<String>()
        var paths: [String] = []
        for item in items.reversed() {
            var text: String
            if item.kind == .fileChange { text = item.text }
            else if item.kind == .tool, let prefix = ["Read: ", "Read "].first(where: item.text.hasPrefix) {
                text = String(item.text.dropFirst(prefix.count))
            } else { continue }
            for line in text.split(whereSeparator: \.isNewline) {
                var path = String(line)
                if let url = URL(string: path), url.isFileURL { path = url.path }
                guard !["Changed files", "Edited files", "Edit", "Write", "NotebookEdit", "MultiEdit"].contains(path),
                      !path.hasSuffix("…"), !path.contains("://"), seen.insert(path).inserted else { continue }
                paths.append(path)
            }
        }
        return paths
    }
}

struct ChatAgentFileActivity {
    let currentPaths: [String]
    let edits: [String]
    let patches: [String: String]

    init(_ items: [AgentChatItem]) {
        let current = items.last?.turnID
        let recent = items.suffix(from: items.lastIndex(where: { $0.kind == .user }) ?? 0)
        currentPaths = ChatAgentPresence.paths(in: current.map { turn in items.filter { $0.turnID == turn } } ?? Array(recent))
        edits = ChatAgentPresence.paths(in: items.filter { $0.kind == .fileChange })
        patches = items.reduce(into: [:]) { result, item in
            if let diffs = item.fileDiffs { result.merge(diffs) { _, newer in newer } }
        }
    }
}

public struct ChatPreviewPin: Hashable, Sendable {
    public let agentID: String
    public let name: String
    public let paths: [String]
    let status: String
}

public struct AgentChatWorkspace: View {
    let agents: [ChatWorkspaceAgent]
    let initial: String
    let theme: GhosttyThemeColors
    let isPaneFocused: Bool
    let worktreePath: String
    let showTerminal: (String) -> Void
    let focus: (String) -> Void
    let aboveComposer: () -> AnyView

    public init(agents: [ChatWorkspaceAgent], initial: String, theme: GhosttyThemeColors,
                isPaneFocused: Bool, worktreePath: String, showTerminal: @escaping (String) -> Void,
                focus: @escaping (String) -> Void, aboveComposer: @escaping () -> AnyView = { AnyView(EmptyView()) }) {
        self.aboveComposer = aboveComposer
        self.agents = agents
        self.initial = initial
        self.theme = theme
        self.isPaneFocused = isPaneFocused
        self.worktreePath = worktreePath
        self.showTerminal = showTerminal
        self.focus = focus
    }

    public var body: some View {
        if let agent = agents.first(where: { $0.id == initial }) {
            VStack(spacing: 0) {
                if agents.count > 1 { recentChips }
                if let result = agent.completion {
                    ScrollView { Text(result).textSelection(.enabled).padding() }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    offstageRequests(agent)
                } else {
                    AgentChatView(model: agent.model, tabID: agent.assignment, agentName: agent.name,
                                  connection: agent.connection, theme: theme, worktreePath: worktreePath,
                                  isPaneFocused: isPaneFocused, managesFeed: false,
                                  aboveComposer: { AnyView(VStack(spacing: 0) { offstageRequests(agent); aboveComposer() }) },
                                  showTerminal: { showTerminal(agent.id) })
                }
            }
            .foregroundStyle(theme.foreground).background(theme.background)
            .background { WorkspaceAgentFeeds(agents: agents) }
        }
    }

    private var recentChips: some View {
        TimelineView(.periodic(from: .now, by: 60)) { time in
            let recent = agents.filter {
                let snapshot = $0.completion == nil ? $0.model.snapshot : nil
                return ChatAgentPresence.isRecent(active: $0.active || snapshot?.turnState == .active || snapshot?.turnState == .waitingOnRequest,
                                                  updated: max($0.updated ?? .distantPast, $0.model.lastActivity ?? .distantPast), now: time.date)
            }
            if recent.count >= 2 {
                ScrollView(.horizontal) { HStack { ForEach(recent) { WorkspaceAgentPin(agent: $0, focus: focus) } } }.scrollIndicators(.hidden)
            }
        }
    }

    @ViewBuilder private func offstageRequests(_ focused: ChatWorkspaceAgent) -> some View {
        ForEach(agents.filter { $0.id != focused.id && $0.completion == nil }) { owner in
            ForEach(owner.model.snapshot?.requests ?? []) { request in
                HStack {
                    if let notice = owner.model.notice { Text(notice).foregroundStyle(.secondary) }
                    Text(owner.name).bold()
                    Text(request.summary).lineLimit(2)
                    Spacer()
                    ForEach(AgentChatView.approvalDecisions(for: request), id: \.rawValue) { decision in
                        Button(decision == .accept ? "Approve" : decision == .acceptForSession ? "Approve for session" : "Decline") {
                            Task { await owner.model.answer(request, decision) }
                        }
                    }
                    if !request.canAnswerInChat { Button("Answer in Terminal") { showTerminal(owner.id) } }
                }.font(.caption).padding(6)
            }
        }
    }

}

/// Shared model subscriptions are reference counted across panes and the worktree panel.
private struct WorkspaceAgentFeeds: View {
    let agents: [ChatWorkspaceAgent]

    var body: some View {
        ForEach(agents.filter { $0.completion == nil }) { agent in
            Color.clear.frame(width: 0, height: 0)
                .task(id: "\(agent.assignment)/\(agent.model.reconnectGeneration)") {
                    await agent.model.watch(agent.connection, assignment: agent.assignment)
                }
        }
    }
}

private extension ChatWorkspaceAgent {
    @MainActor var statusDot: AgentTileDot? {
        guard completion == nil else { return nil }
        let state = model.snapshot?.turnState
        if state == .waitingOnRequest { return .asking }
        return state == .active || active ? .working : nil
    }
}

private struct WorkspaceAgentPin: View {
    let agent: ChatWorkspaceAgent
    let focus: (String) -> Void

    var body: some View {
        Button { focus(agent.id) } label: {
            HStack(spacing: 4) {
                if let dot = agent.statusDot { AgentStatusDot(dot: dot) }
                else { Circle().fill(.secondary).frame(width: 7, height: 7) }
                Text(agent.name).lineLimit(1)
            }
        }.buttonStyle(.borderless).font(.caption)
    }

}

public enum WorktreePanel: String, CaseIterable {
    case preview = "Preview"
    case evolution = "Evolution"
    case changes = "Changes"

    enum Layout { case closed, split, sheet }

    static func layout(width: CGFloat, isPhone: Bool, selection: Self?) -> Layout {
        guard selection != nil else { return .closed }
        return width >= 900 && !isPhone ? .split : .sheet
    }
}

/// One per worktree, outside the terminal and chat pane hierarchy.
public struct WorktreePanelHost<Content: View, Preview: View>: View {
    @Binding var selection: WorktreePanel?
    let chat: Binding<Bool>?
    let context: SidebarWorktreeContext?
    let agents: [ChatWorkspaceAgent]
    let target: String?
    let worktreePath: String
    let loadChanges: @MainActor () async throws -> [String: String]
    let focusAgent: (String) -> Void
    let content: Content
    let preview: ([ChatPreviewPin], @escaping (String) -> Void) -> Preview
    @State private var gitFiles: [String: String] = [:]
    @State private var loadError: String?
    @State private var loading = false
    @AppStorage("worktree.previewFraction") private var fraction = 0.52
    @State private var dragStart: Double?
    @State private var compact = true

    public init(selection: Binding<WorktreePanel?>, chat: Binding<Bool>? = nil, context: SidebarWorktreeContext?,
                agents: [ChatWorkspaceAgent], target: String?, worktreePath: String,
                loadChanges: @escaping @MainActor () async throws -> [String: String],
                focusAgent: @escaping (String) -> Void,
                @ViewBuilder content: () -> Content,
                @ViewBuilder preview: @escaping ([ChatPreviewPin], @escaping (String) -> Void) -> Preview) {
        _selection = selection
        self.chat = chat
        self.context = context
        self.agents = agents
        self.target = target
        self.worktreePath = worktreePath
        self.loadChanges = loadChanges
        self.focusAgent = focusAgent
        self.content = content()
        self.preview = preview
    }

    private var isPhone: Bool {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .phone
        #else
        false
        #endif
    }

    // iPad already has the worktree menu in its navigation bar.
    private var needsToolbar: Bool {
        #if os(macOS)
        true
        #else
        !isPhone && chat != nil
        #endif
    }

    public var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let layout = WorktreePanel.layout(width: width, isPhone: isPhone, selection: selection)
            VStack(spacing: 0) {
                if needsToolbar {
                    HStack(spacing: 12) {
                        if let chat {
                            Picker("View", selection: chat) {
                                Text("Chat").tag(true)
                                Text("Terminal").tag(false)
                            }.labelsHidden().pickerStyle(.segmented).fixedSize()
                        }
                        Spacer(minLength: 0)
                        #if os(macOS)
                        Button("Preview", systemImage: "sidebar.right") {
                            selection = selection == .preview ? nil : .preview
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(selection == .preview ? .isSelected : [])
                        Menu {
                            Button("Evolution", systemImage: "clock.arrow.circlepath") { selection = .evolution }
                            Button("Changes", systemImage: "plus.forwardslash.minus") { selection = .changes }
                        } label: { Label("Worktree views", systemImage: "ellipsis.circle").labelStyle(.iconOnly) }
                            .fixedSize()
                        #endif
                    }.font(.callout).padding(.horizontal, 12).frame(minHeight: 40)
                    Divider()
                }
                HStack(spacing: 0) {
                    content.frame(width: layout == .split ? max(380, min(width - 370, width * fraction)) : nil)
                    if layout == .split {
                        Divider().overlay {
                            Color.clear.frame(width: 14).contentShape(Rectangle())
                                .gesture(DragGesture(coordinateSpace: .global).onChanged { value in
                                    if dragStart == nil { dragStart = fraction }
                                    fraction = min(0.72, max(0.28, (dragStart ?? fraction) + value.translation.width / width))
                                }.onEnded { _ in dragStart = nil })
                                .accessibilityLabel("Resize workspace panel")
                        }
                        inspector
                    }
                }
            }
            .worktreeSheet(fullScreen: isPhone, isPresented: Binding(get: { layout == .sheet }, set: { visible in
                if !visible && compact { selection = nil }
            })) {
                inspector.frame(idealWidth: 720, idealHeight: 580)
            }
            .onChange(of: width, initial: true) { _, value in compact = isPhone || value < 900 }
        }
        .onChange(of: worktreePath) { _, _ in
            selection = nil
            gitFiles = [:]
            loadError = nil
        }
    }

    private func focus(_ id: String) {
        if compact { selection = nil }
        focusAgent(id)
    }

    private var pins: [ChatPreviewPin] {
        agents.map { agent in
            let status: String = switch agent.statusDot { case .asking: "Asking"; case .working: "Working"; case nil: "Idle" }
            return ChatPreviewPin(agentID: agent.id, name: agent.name, paths: agent.model.fileActivity.currentPaths.map(relativePath),
                                  status: status)
        }
    }
    private func relativePath(_ path: String) -> String {
        let prefix = worktreePath + "/"
        if path.hasPrefix(prefix) { return String(path.dropFirst(prefix.count)) }
        return path.hasPrefix("./") ? String(path.dropFirst(2)) : path
    }

    private var editedPaths: [String] {
        let changed = agents.flatMap { agent in
            agent.model.fileActivity.edits.map(relativePath)
        }
        return Set(changed).union(gitFiles.keys).sorted()
    }
    private func recordedDiff(_ path: String) -> String? {
        for agent in agents {
            if let value = agent.model.fileActivity.patches.first(where: { relativePath($0.key) == path })?.value { return value }
        }
        return nil
    }

    private var inspector: some View {
        VStack(spacing: 0) {
            if compact || selection != .preview {
                HStack {
                    Menu {
                        ForEach(WorktreePanel.allCases, id: \.self) { section in
                            Button(section.rawValue) { selection = section }
                        }
                    } label: {
                        Label(selection?.rawValue ?? "Preview", systemImage: "chevron.down")
                    }.fixedSize()
                    Spacer()
                    Button("Done") { selection = nil }
                }.padding(.horizontal, 14).frame(minHeight: 44)
                Divider()
            }
            switch selection {
            case .preview:
                preview(pins, focus)
            case .evolution:
                if let context {
                    ScrollView {
                        WorktreeBriefContent(context: context, compact: true).padding(16)
                    }
                } else {
                    ContentUnavailableView("No milestones yet", systemImage: "clock")
                }
            case .changes:
                changesView.task(id: worktreePath) {
                    while !Task.isCancelled {
                        loading = true
                        do {
                            let files = try await loadChanges()
                            try Task.checkCancellation()
                            if gitFiles != files { gitFiles = files }
                            loadError = nil
                        } catch {
                            guard !Task.isCancelled else { return }
                            loadError = error.localizedDescription
                        }
                        loading = false
                        do { try await Task.sleep(for: .seconds(12)) } catch { return }
                    }
                }
            case nil: EmptyView()
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background {
            if selection == .changes || (selection == .preview && agents.count > 1) {
                WorkspaceAgentFeeds(agents: agents)
            }
        }
    }

    private var changesView: some View {
        let currentPins = pins
        let agent = agents.first { $0.id == target && $0.completion == nil }
        return VStack {
            if let loadError { Text(loadError).foregroundStyle(.secondary) }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(editedPaths, id: \.self) { path in
                        HStack {
                            Text(path).font(.callout.monospaced()).textSelection(.enabled)
                            Spacer()
                            ForEach(agents.filter { a in currentPins.contains { $0.agentID == a.id && $0.paths.contains(relativePath(path)) } }) { WorkspaceAgentPin(agent: $0, focus: focus) }
                        }
                        let diff = gitFiles[path].flatMap { $0.isEmpty ? nil : $0 } ?? recordedDiff(path)
                        if let diff {
                            ForEach(ChatDiffLine.lines(diff)) { line in
                                Button {
                                    if let agent { agent.model.draft += "\n> \(path)\(line.number.map { ":\($0)" } ?? "")\n> \(line.text)\n" }
                                } label: {
                                    HStack(alignment: .top) {
                                        Text(line.number.map(String.init) ?? "").foregroundStyle(.secondary)
                                        Text(line.text)
                                    }
                                }.font(.caption.monospaced()).buttonStyle(.plain).disabled(agent == nil)
                                    .foregroundStyle(line.text.hasPrefix("+") ? Color.green : line.text.hasPrefix("-") ? .red : .primary)
                            }
                        }
                    }
                    if editedPaths.isEmpty && loading { ProgressView() }
                    else if editedPaths.isEmpty && loadError == nil { Text("No recorded file changes").foregroundStyle(.secondary) }
                }.padding(8)
            }
        }
    }
}

private extension View {
    @ViewBuilder func worktreeSheet<Panel: View>(fullScreen: Bool, isPresented: Binding<Bool>,
                                                 @ViewBuilder panel: @escaping () -> Panel) -> some View {
        #if os(iOS)
        if fullScreen {
            fullScreenCover(isPresented: isPresented, content: panel)
        } else {
            sheet(isPresented: isPresented, content: panel)
        }
        #else
        sheet(isPresented: isPresented, content: panel)
        #endif
    }
}
