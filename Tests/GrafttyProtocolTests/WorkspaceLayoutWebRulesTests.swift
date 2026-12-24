import Foundation
import Testing
@testable import GrafttyProtocol

/// The web client keeps its own copy of `WorkspaceLayout` in TypeScript.
/// `worktree/workspaceLayout.test.ts` replays the same operations from
/// `workspace-layout-rules.json`, so a rule changed in one language fails here
/// or there until the other follows.
struct WorkspaceLayoutWebRulesTests {
    struct Rules: Codable {
        var cases: [Case]
        var drops: [Drop]
        var drawerHeights: [DrawerHeight]
    }
    struct Case: Codable {
        var name: String
        var steps: [Step]
        var result: Result?
    }
    struct Step: Codable {
        var op: String
        var session: String?
        /// A session in the target pane, because pane IDs are random.
        var pane: String?
        var target: String?
        var edge: WorkspaceLayout<String>.Edge?
        var after: Bool?
        var count: Int?
        var live: [String]?
        var agents: [String]?
        var launched: [String]?
    }
    struct Result: Codable, Equatable {
        var stage: Stage?
        var terminals: [String]
        var gallery: [String]
        var galleryVisible: Bool?
        var drawerVisible: Bool
        var selectedTerminal: String?
        var lastAgent: String?
        var focused: String?
    }
    indirect enum Stage: Codable, Equatable {
        case pane(tabs: [String], selected: String)
        case split(vertical: Bool, ratio: Double, first: Stage, second: Stage)

        private enum Key: String, CodingKey { case tabs, selected, vertical, ratio, first, second }
        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: Key.self)
            if let tabs = try values.decodeIfPresent([String].self, forKey: .tabs) {
                self = .pane(tabs: tabs, selected: try values.decode(String.self, forKey: .selected))
            } else {
                self = .split(vertical: try values.decode(Bool.self, forKey: .vertical), ratio: try values.decode(Double.self, forKey: .ratio),
                              first: try values.decode(Stage.self, forKey: .first), second: try values.decode(Stage.self, forKey: .second))
            }
        }
        func encode(to encoder: Encoder) throws {
            var values = encoder.container(keyedBy: Key.self)
            switch self {
            case .pane(let tabs, let selected):
                try values.encode(tabs, forKey: .tabs); try values.encode(selected, forKey: .selected)
            case .split(let vertical, let ratio, let first, let second):
                try values.encode(vertical, forKey: .vertical); try values.encode(ratio, forKey: .ratio)
                try values.encode(first, forKey: .first); try values.encode(second, forKey: .second)
            }
        }
    }
    struct Drop: Codable { var x: Double; var y: Double; var width: Double; var height: Double; var edge: WorkspaceLayout<String>.Edge? }
    struct DrawerHeight: Codable { var requested: Double; var by: Double; var available: Double; var height: Double }
    struct UnknownStep: Error { var op: String }

    static func apply(_ step: Step, to layout: inout WorkspaceLayout<String>) throws {
        let session = step.session ?? ""
        let pane = step.pane.flatMap { layout.group(containing: $0)?.id } ?? UUID()
        let agents = Set(step.agents ?? [])
        switch step.op {
        case "addAgent": layout.addAgent(session)
        case "addTerminal": layout.addTerminal(session)
        case "select": layout.select(session)
        case "stage": layout.stage(session)
        case "split": layout.split(session, beside: pane, edge: step.edge ?? .right)
        case "move": layout.move(session, to: pane)
        case "moveTab": layout.moveTab(session, relativeTo: step.target ?? "", after: step.after ?? false)
        case "moveTile": layout.moveTile(session, relativeTo: step.target ?? "", after: step.after ?? false)
        case "moveToDrawer": layout.moveToDrawer(session)
        case "removePane": layout.removePane(pane)
        case "remove": layout.remove(session)
        case "openDrawer": layout.openDrawer()
        case "hideDrawer": layout.hideDrawer()
        case "toggleGallery": layout.toggleGallery(agentCount: step.count ?? 0)
        case "returnHiddenShells": layout.returnHiddenShellsToDrawer(isAgent: agents.contains)
        case "reconcile": layout.reconcile(live: step.live ?? [], agents: agents, launched: Set(step.launched ?? []), preservingSelection: true)
        default: throw UnknownStep(op: step.op)
        }
    }

    static func result(of layout: WorkspaceLayout<String>) -> Result {
        func stage(_ node: WorkspaceLayout<String>.Node) -> Stage {
            switch node {
            case .group(let id):
                let group = layout.groups.first { $0.id == id }
                return .pane(tabs: group?.sessions ?? [], selected: group?.selected ?? "")
            case .split(let vertical, let ratio, let first, let second):
                return .split(vertical: vertical, ratio: ratio, first: stage(first), second: stage(second))
            }
        }
        return Result(stage: layout.root.map(stage), terminals: layout.terminals, gallery: layout.gallerySessions,
                      galleryVisible: layout.galleryVisible, drawerVisible: layout.drawerVisible,
                      selectedTerminal: layout.selectedTerminal, lastAgent: layout.lastAgent, focused: layout.focusedSession)
    }

    @Test func theWebClientSharesTheseRules() throws {
        let rules = try JSONDecoder().decode(Rules.self, from: WireFixture.data("workspace-layout-rules"))
        #expect(!rules.cases.isEmpty && !rules.drops.isEmpty && !rules.drawerHeights.isEmpty)
        for rule in rules.cases {
            var layout = WorkspaceLayout<String>()
            for step in rule.steps { try Self.apply(step, to: &layout) }
            #expect(Self.result(of: layout) == rule.result, "\(rule.name)")
        }
        for drop in rules.drops {
            #expect(WorkspaceLayout<String>.dropEdge(x: drop.x, y: drop.y, width: drop.width, height: drop.height) == drop.edge)
        }
        for drawer in rules.drawerHeights {
            #expect(WorkspaceLayout<String>.resizedDrawerHeight(drawer.requested, by: drawer.by, available: drawer.available) == drawer.height)
        }
    }
}
