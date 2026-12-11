import GrafttyProtocol
import SwiftUI

public enum ChatWorkspaceLayout {
    public static func docks(width: CGFloat, isPhone: Bool) -> Bool { width >= 900 && !isPhone }
}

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

/// The preview stays mounted as focus moves among the worktree's conversation feeds.
public struct AgentChatWorkspace<Preview: View>: View {
    let agents: [ChatWorkspaceAgent]
    let initial: String
    let theme: GhosttyThemeColors
    let isPaneFocused: Bool
    let hasPreview: Bool
    let revealPreview: UUID?
    let worktreePath: String
    let loadChanges: () async throws -> [String: String]
    @State private var gitFiles: [String: String] = [:]
    let previewTitle: String
    let showTerminal: (String) -> Void
    let preview: ([ChatPreviewPin], @escaping (String) -> Void) -> Preview
    @State private var focused: String?
    @State private var tab = "Preview"
    @State private var showSheet = false
    @State private var fraction = 0.43
    @State private var dragStart: Double?
    @AppStorage("agentChat.splitPreviewCollapsed") private var collapsed = false

    public init(agents: [ChatWorkspaceAgent], initial: String, theme: GhosttyThemeColors,
                isPaneFocused: Bool, hasPreview: Bool, previewTitle: String, revealPreview: UUID? = nil, worktreePath: String, loadChanges: @escaping () async throws -> [String: String], showTerminal: @escaping (String) -> Void,
                @ViewBuilder preview: @escaping ([ChatPreviewPin], @escaping (String) -> Void) -> Preview) {
        self.revealPreview = revealPreview
        self.worktreePath = worktreePath
        self.loadChanges = loadChanges
        self.agents = agents
        self.initial = initial
        self.theme = theme
        self.isPaneFocused = isPaneFocused
        self.hasPreview = hasPreview
        self.previewTitle = previewTitle
        self.showTerminal = showTerminal
        self.preview = preview
    }

    private var agent: ChatWorkspaceAgent? {
        agents.first { $0.id == (focused ?? initial) } ?? agents.first { $0.id == initial }
    }
    private var pins: [ChatPreviewPin] {
        agents.map { agent in
            let status: String = switch statusDot(agent) { case .asking: "Asking"; case .working: "Working"; case nil: "Idle" }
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
    private var isPhone: Bool {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .phone
        #else
        false
        #endif
    }
    public var body: some View {
        GeometryReader { geometry in
            if let agent {
                let wide = ChatWorkspaceLayout.docks(width: geometry.size.width, isPhone: isPhone)
                let hasContent = hasPreview || !editedPaths.isEmpty
                let dock = wide && hasContent && !collapsed
                HStack(spacing: 0) {
                    VStack(spacing: 0) {
                        HStack {
                            if !wide { recentChips }
                            else if agents.count > 1 {
                                Menu(agent.name) { ForEach(agents) { owner in Button(owner.name) { focus(owner.id) } } }
                                    .fixedSize()
                            }
                            Spacer()
                            if hasContent {
                                Button {
                                    if wide { collapsed.toggle() } else { showSheet = true }
                                } label: {
                                    Label(wide ? "Split Preview" : "Preview", systemImage: "rectangle.righthalf.inset.filled")
                                }.buttonStyle(.borderless)
                            }
                        }.font(.caption).padding(.horizontal, 8)
                        if !wide, hasContent {
                            Button {
                                tab = hasPreview ? "Preview" : "Changes"
                                showSheet = true
                            } label: {
                                Label(hasPreview ? previewTitle : "\(editedPaths.count) changed files", systemImage: hasPreview ? "doc.richtext" : "plus.forwardslash.minus")
                                    .lineLimit(1).padding(6).background(.quaternary, in: RoundedRectangle(cornerRadius: 5))
                            }.buttonStyle(.plain).font(.caption)
                        }
                        if let result = agent.completion {
                            ScrollView { Text(result).textSelection(.enabled).padding() }
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                            offstageRequests(agent)
                        } else {
                            AgentChatView(model: agent.model, tabID: agent.assignment, agentName: agent.name,
                                          connection: agent.connection, theme: theme, worktreePath: worktreePath, isPaneFocused: isPaneFocused,
                                          managesFeed: false, aboveComposer: { AnyView(offstageRequests(agent)) },
                                          showTerminal: { showTerminal(agent.id) })
                        }
                    }.frame(width: dock ? geometry.size.width * fraction : nil)
                    if dock {
                        Rectangle().fill(.secondary.opacity(0.2)).frame(width: 6)
                            .accessibilityLabel("Resize Chat and Preview")
                            .gesture(DragGesture(coordinateSpace: .global).onChanged { value in
                                if dragStart == nil { dragStart = fraction }
                                fraction = min(0.72, max(0.26, (dragStart ?? fraction) + value.translation.width / geometry.size.width))
                            }.onEnded { _ in dragStart = nil })
                        inspector
                    }
                }
                .onChange(of: revealPreview) { _, token in
                    guard token != nil else { return }
                    tab = "Preview"
                    if wide { collapsed = false } else { showSheet = true }
                }
                .sheet(isPresented: $showSheet) {
                    VStack { HStack { Spacer(); Button("Done") { showSheet = false } }.padding(8); inspector }
                        .frame(idealWidth: 690, idealHeight: 560)
                }
            }
        }
        .background {
            ForEach(agents.filter { $0.completion == nil }) { agent in
                Color.clear.frame(width: 0, height: 0)
                    .task(id: "\(agent.assignment)/\(agent.model.reconnectGeneration)") { await agent.model.watch(agent.connection, assignment: agent.assignment) }
            }
        }
        .task(id: worktreePath) {
            while !Task.isCancelled {
                if let files = try? await loadChanges(), !Task.isCancelled, gitFiles != files { gitFiles = files }
                do { try await Task.sleep(for: .seconds(12)) } catch { return }
            }
        }
        .onChange(of: initial) { _, _ in focused = nil }
        .foregroundStyle(theme.foreground).background(theme.background)
    }

    private func focus(_ id: String) {
        guard agents.contains(where: { $0.id == id }) else { return }
        focused = id
        showSheet = false
    }

    private var recentChips: some View {
        TimelineView(.periodic(from: .now, by: 60)) { time in
            let recent = agents.filter {
                let snapshot = $0.completion == nil ? $0.model.snapshot : nil
                return ChatAgentPresence.isRecent(active: $0.active || snapshot?.turnState == .active || snapshot?.turnState == .waitingOnRequest,
                                                  updated: max($0.updated ?? .distantPast, $0.model.lastActivity ?? .distantPast), now: time.date)
            }
            if recent.count >= 2 {
                ScrollView(.horizontal) { HStack { ForEach(recent) { pin($0) } } }.scrollIndicators(.hidden)
            }
        }
    }

    private func statusDot(_ agent: ChatWorkspaceAgent) -> AgentTileDot? {
        guard agent.completion == nil else { return nil }
        let state = agent.model.snapshot?.turnState
        if state == .waitingOnRequest { return .asking }
        return state == .active || agent.active ? .working : nil
    }

    private func pin(_ agent: ChatWorkspaceAgent) -> some View {
        return Button { focus(agent.id) } label: {
            HStack(spacing: 4) {
                if let dot = statusDot(agent) { AgentStatusDot(dot: dot) }
                else { Circle().fill(.secondary).frame(width: 7, height: 7) }
                Text(agent.name).lineLimit(1)
            }
        }.buttonStyle(.borderless).font(.caption)
    }

    @ViewBuilder private func offstageRequests(_ focused: ChatWorkspaceAgent) -> some View {
        if agents.count > 1, focused.completion == nil {
            Text("To \(focused.name)").font(.caption).foregroundStyle(.secondary)
        }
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

    private func recordedDiff(_ path: String) -> String? {
        for agent in agents {
            if let value = agent.model.fileActivity.patches.first(where: { relativePath($0.key) == path })?.value { return value }
        }
        return nil
    }

    private var inspector: some View {
        let section = hasPreview ? tab : "Changes"
        let currentPins = pins
        return VStack(spacing: 4) {
            Picker("Workspace", selection: Binding(get: { section }, set: { tab = $0 })) {
                Text("Preview").tag("Preview"); Text("Changes").tag("Changes")
            }.pickerStyle(.segmented).padding(6)
            if section == "Preview" {
                if agents.count > 1 { ScrollView(.horizontal) { HStack { ForEach(agents) { pin($0) } } } }
                preview(currentPins, focus)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(editedPaths, id: \.self) { path in
                            HStack {
                                Text(path).font(.callout.monospaced()).textSelection(.enabled)
                                Spacer()
                                ForEach(agents.filter { a in currentPins.contains { $0.agentID == a.id && $0.paths.contains(relativePath(path)) } }) { pin($0) }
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
                                    }.font(.caption.monospaced()).buttonStyle(.plain)
                                        .foregroundStyle(line.text.hasPrefix("+") ? Color.green : line.text.hasPrefix("-") ? .red : .primary)
                                }
                            }
                        }
                        if editedPaths.isEmpty { Text("No recorded file changes").foregroundStyle(.secondary) }
                    }.padding(8)
                }
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}
