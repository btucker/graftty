import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyKit

private let firstDrawing = WorktreeDrawingSVGTests.svg("<circle cx=\"32\" cy=\"32\" r=\"20\" fill=\"primary\" stroke=\"ink\"/>")
private let secondDrawing = WorktreeDrawingSVGTests.svg("<rect x=\"8\" y=\"8\" width=\"48\" height=\"48\" fill=\"accent\"/>")

private func recap(icon: String?, purposeChanged: Bool? = nil) -> AttentionRecap {
    var recap = AttentionRecap(title: "Parser cache", completed: "Cached parses.", next: "Measure.", emoji: "🗃️",
                               purposeChanged: purposeChanged)
    recap.icon = icon
    return recap
}

private func repos() -> [RepoEntry] {
    [RepoEntry(path: "/repo", displayName: "Repo", worktrees: [
        WorktreeEntry(path: "/repo", branch: "main"),
        WorktreeEntry(path: "/repo/parser-cache", branch: "parser-cache"),
        WorktreeEntry(path: "/repo/lexer-speed", branch: "lexer-speed"),
    ])]
}

@Suite("@spec AGENT-3.57: When a worktree created with an automatic name receives its first valid drawing from the context owner, the application shall adopt an available short task name supplied with that drawing for display only, preserving manual names, the branch and the checkout path.")
struct WorktreeDrawingNameTests {
    private let path = "/repo/parser-cache"

    private func report(_ name: String, icon: String = firstDrawing) throws -> AttentionRecap {
        let json = try JSONEncoder().encode(["icon": icon, "worktreeName": name])
        return AttentionRecap(update: try JSONDecoder().decode(WorktreeContextUpdate.self, from: json))
    }

    @Test func firstIconNamesWorktreeOnce() throws {
        var state = AppState(repos: repos())
        state.repos[0].worktrees[1].awaitingAgentName = true
        let request = WorktreeDrawing.turnStartRequest(forWorktreePath: path, in: state.repos)
        #expect(try TeamHookRenderer.userPromptSubmit(drawingRedraw: request).contains("worktreeName"))
        state.recordAgentRecap(try report("parser-cache-eviction"), callerPath: path, reportedAt: Date())
        let entry = state.repos[0].worktrees[1]
        #expect(entry.customName == "parser-cache-eviction")
        #expect(state.repos[0].reservedWorktreeNames.contains("parser-cache-eviction"))
        #expect(entry.branch == "parser-cache")
        #expect(entry.path == path)
        #expect(WorktreeNameLookup.resolve(name: "parser-cache-eviction", in: state.repos) == .found(path))
        var redraw = try report("another-name", icon: secondDrawing)
        redraw.purposeChanged = true
        state.recordAgentRecap(redraw, callerPath: path, reportedAt: Date().addingTimeInterval(1))
        #expect(state.repos[0].worktrees[1].customName == entry.customName)
    }

    @Test(arguments: ["lexer-speed", "../other", "too-many-words-for-this", "single"])
    func ignoresInvalidOrTakenNames(_ name: String) throws {
        var state = AppState(repos: repos())
        state.repos[0].worktrees[1].awaitingAgentName = true
        state.recordAgentRecap(try report(name), callerPath: path, reportedAt: Date())
        #expect(state.repos[0].worktrees[1].customName == nil)
        #expect(state.repos[0].worktrees[1].drawing != nil)
    }

    @Test(arguments: [true, false])
    func preservesUserNames(renamed: Bool) throws {
        var state = AppState(repos: repos())
        if renamed {
            state.repos[0].worktrees[1].awaitingAgentName = true
            try state.renameWorktree(target: path, name: "My label")
        }
        let request = WorktreeDrawing.turnStartRequest(forWorktreePath: path, in: state.repos)
        #expect(try !TeamHookRenderer.userPromptSubmit(drawingRedraw: request).contains("worktreeName"))
        state.recordAgentRecap(try report("parser-cache-eviction"), callerPath: path, reportedAt: Date())
        #expect(state.repos[0].worktrees[1].customName == (renamed ? "My label" : nil))
    }
}

@Suite("@spec AGENT-3.34: When a valid recap newer than the worktree's brief carries a drawing for a linked worktree, the application shall adopt it if the worktree has none, replace it only for a purpose change or a one-time redraw, keep its assigned hue across redraws, and ignore drawings for the home checkout.")
struct WorktreeDrawingAdoptionTests {
    @Test func staleRecapKeepsNewerDrawing() {
        var state = AppState(repos: repos())
        let now = Date()
        state.recordAgentRecap(recap(icon: secondDrawing), callerPath: "/repo/parser-cache", reportedAt: now)
        state.recordAgentRecap(recap(icon: firstDrawing, purposeChanged: true), callerPath: "/repo/parser-cache",
                               reportedAt: now.addingTimeInterval(-60))
        #expect(state.repos[0].worktrees[1].drawing?.svg == secondDrawing)
    }

    @Test func droppedStopKeepsNewerDrawing() {
        var state = AppState(repos: repos())
        let now = Date()
        for (icon, stoppedAt) in [(secondDrawing, now), (firstDrawing, now.addingTimeInterval(-60))] {
            _ = state.recordStoppedTurn(callerPath: "/repo/parser-cache", runtime: .codex, callerAgentID: "agent",
                                        sessionID: "session", paneSessionName: nil, recap: recap(icon: icon, purposeChanged: true),
                                        stoppedAt: stoppedAt, paneTitle: { _, _ in nil })
        }
        #expect(state.repos[0].worktrees[1].drawing?.svg == secondDrawing)
    }

    @Test func adoptsFirstDrawing() throws {
        var repos = repos()
        SidebarHostNavigation.adoptReportedDrawing(recap(icon: firstDrawing), worktreePath: "/repo/parser-cache", projectHue: nil, in: &repos)
        let worktree = repos[0].worktrees[1]
        #expect(worktree.drawing?.svg == firstDrawing)
        #expect(worktree.drawingHue == 25)
        #expect(worktree.drawing?.revision.hasSuffix(":25") == true)
    }

    @Test func keepsDrawingWithoutPurposeChange() {
        var repos = repos()
        SidebarHostNavigation.adoptReportedDrawing(recap(icon: firstDrawing), worktreePath: "/repo/parser-cache", projectHue: nil, in: &repos)
        SidebarHostNavigation.adoptReportedDrawing(recap(icon: secondDrawing), worktreePath: "/repo/parser-cache", projectHue: nil, in: &repos)
        SidebarHostNavigation.adoptReportedDrawing(recap(icon: secondDrawing, purposeChanged: false), worktreePath: "/repo/parser-cache", projectHue: nil, in: &repos)
        #expect(repos[0].worktrees[1].drawing?.svg == firstDrawing)
    }

    @Test func replacesOnPurposeChange() {
        var repos = repos()
        SidebarHostNavigation.adoptReportedDrawing(recap(icon: firstDrawing), worktreePath: "/repo/parser-cache", projectHue: 200, in: &repos)
        let hue = repos[0].worktrees[1].drawingHue
        SidebarHostNavigation.adoptReportedDrawing(recap(icon: secondDrawing, purposeChanged: true), worktreePath: "/repo/parser-cache", projectHue: 90, in: &repos)
        #expect(repos[0].worktrees[1].drawing?.svg == secondDrawing)
        #expect(repos[0].worktrees[1].drawingHue == hue)
    }

    @Test func homeCheckoutIgnoresDrawing() {
        var repos = repos()
        SidebarHostNavigation.adoptReportedDrawing(recap(icon: firstDrawing), worktreePath: "/repo", projectHue: nil, in: &repos)
        #expect(repos[0].worktrees[0].drawing == nil)
    }

    @Test func rejectsUnsafeDrawing() {
        var repos = repos()
        let unsafe = WorktreeDrawingSVGTests.svg("<script>x()</script>")
        SidebarHostNavigation.adoptReportedDrawing(recap(icon: unsafe), worktreePath: "/repo/parser-cache", projectHue: nil, in: &repos)
        #expect(repos[0].worktrees[1].drawing == nil)
    }

    @Test func siblingsGetDistinctHues() {
        var repos = repos()
        SidebarHostNavigation.adoptReportedDrawing(recap(icon: firstDrawing), worktreePath: "/repo/parser-cache", projectHue: 250, in: &repos)
        SidebarHostNavigation.adoptReportedDrawing(recap(icon: secondDrawing), worktreePath: "/repo/lexer-speed", projectHue: 250, in: &repos)
        #expect(repos[0].worktrees[1].drawingHue == 70)
        #expect(repos[0].worktrees[2].drawingHue == 160)
    }

    @Test func decodesEntryWithoutDrawingKeys() throws {
        let legacy = try JSONEncoder().encode(WorktreeEntry(path: "/repo/parser-cache", branch: "parser-cache"))
        var object = try #require(JSONSerialization.jsonObject(with: legacy) as? [String: Any])
        object["drawing"] = nil; object["drawingHue"] = nil; object["emojiChosenByUser"] = nil
        let decoded = try JSONDecoder().decode(WorktreeEntry.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(decoded.drawing == nil)
        #expect(decoded.emojiChosenByUser == false)
    }

    @Test func userChoiceIsRecordedAndCleared() {
        var repos = repos()
        let id = repos[0].worktrees[1].id
        #expect(SidebarHostNavigation.setManualEmoji("🎱", worktreeID: id, in: &repos))
        #expect(repos[0].worktrees[1].emojiChosenByUser)
        SidebarHostNavigation.clearEmoji(worktreeID: id, in: &repos)
        #expect(!repos[0].worktrees[1].emojiChosenByUser)
    }
}

@Suite("@spec LAYOUT-2.204: If a host cannot render worktree drawings, then the application shall not advertise their revisions, so clients keep showing the emoji instead of requesting images the host cannot serve.")
struct WorktreeDrawingAdvertisingTests {
    #if os(Linux) || os(macOS)
    @Test("@spec LAYOUT-2.317: When a Docker runner serves a linked worktree drawing, the application shall return a palette-colored, outlined PNG at the revision advertised to Mac and mobile clients.")
    func runnerRendersWideDrawing() async throws {
        #if os(Linux)
        guard WorktreeDrawingRenderer.isAvailable else { return }
        let converter = "/usr/bin/rsvg-convert"
        #else
        guard let converter = ["/opt/homebrew/bin/rsvg-convert", "/usr/local/bin/rsvg-convert"]
            .first(where: FileManager.default.isExecutableFile(atPath:)) else { return }
        #endif
        let svg = "<svg viewBox='0 0 96 64'><rect x='12' y='8' width='32' height='32' fill='primary'/></svg>"
        let drawing = WorktreeDrawing(svg: svg, hue: 25)
        let data = try #require(try await WorktreeDrawingRenderer.renderWithLibrsvg(drawing, hue: 25, converter: converter))
        #expect(Array(data.prefix(8)) == [137, 80, 78, 71, 13, 10, 26, 10])
        #expect(Array(data[16..<24]) == [0, 0, 1, 128, 0, 0, 1, 0])
        let sized = WorktreeDrawing(svg: svg.replacingOccurrences(of: "<svg ", with: "<svg width='384' height='256' "), hue: 25)
        let resizedData = try await WorktreeDrawingRenderer.renderWithLibrsvg(sized, hue: 25, converter: converter)
        #expect(data == resizedData)
        #if os(Linux)
        var entries = repos()
        entries[0].worktrees[1].drawing = drawing
        entries[0].worktrees[1].drawingHue = 25
        let tree = entries[0].worktrees[1]
        let revision = try #require(SidebarHostNavigation.metadata(for: tree, projectID: "repo", folders: [], repositoryPath: "/repo").drawingRevision)
        #expect(await WorktreeDrawingRenderer.iconResponse(for: entries, worktreeID: tree.path, revision: revision) == data)
        #expect(await WorktreeDrawingRenderer.iconResponse(for: entries, worktreeID: tree.path, revision: "stale") == nil)
        #endif
    }
    #endif

    @Test func metadataAdvertisesOnlyRenderableDrawings() {
        var worktree = WorktreeEntry(path: "/repo/parser-cache", branch: "parser-cache")
        worktree.drawingHue = 25
        worktree.drawing = WorktreeDrawing(svg: firstDrawing, hue: 25)
        let metadata = SidebarHostNavigation.metadata(for: worktree, projectID: "repo", folders: [], repositoryPath: "/repo")
        #expect(metadata.drawingRevision == (WorktreeDrawingRenderer.isAvailable ? worktree.drawing?.revision : nil))
    }
}

@Suite("@spec AGENT-3.35: When the application records a recap that carried a worktree icon, it shall store and broadcast that recap without the icon SVG.")
struct WorktreeDrawingRecapStrippingTests {
    @Test func stoppedTurnStripsIcon() {
        var state = AppState(repos: repos())
        _ = state.recordStoppedTurn(callerPath: "/repo/parser-cache", runtime: .codex, callerAgentID: "agent", sessionID: "session",
                                    paneSessionName: nil, recap: recap(icon: firstDrawing), stoppedAt: Date(), paneTitle: { _, _ in nil })
        let worktree = state.repos[0].worktrees[1]
        #expect(worktree.drawing?.svg == firstDrawing)
        #expect(worktree.lastAgentStop?.recap != nil)
        #expect(worktree.lastAgentStop?.recap?.icon == nil)
    }

    @Test func recordedRecapAdoptsDrawing() {
        var state = AppState(repos: repos())
        state.recordAgentRecap(recap(icon: firstDrawing), callerPath: "/repo/parser-cache", reportedAt: Date())
        #expect(state.repos[0].worktrees[1].drawing?.svg == firstDrawing)
    }
}

private let wideDrawing = WorktreeDrawingSVGTests.svg("<rect x=\"8\" y=\"8\" width=\"80\" height=\"48\" fill=\"accent\"/>", viewBox: "0 0 96 64")
private let otherWideDrawing = WorktreeDrawingSVGTests.svg("<circle cx=\"48\" cy=\"32\" r=\"20\" fill=\"primary\"/>", viewBox: "0 0 96 64")

@Suite("@spec AGENT-3.43: When a worktree's adopted drawing uses the older square canvas, the application shall replace it with the first wide drawing a valid recap carries, even without purposeChanged, and keep its hue.")
struct WorktreeWideRedrawTests {
    @Test func squareDrawingTakesOneWideRedraw() {
        var repos = repos()
        SidebarHostNavigation.adoptReportedDrawing(recap(icon: firstDrawing), worktreePath: "/repo/parser-cache", projectHue: nil, in: &repos)
        let hue = repos[0].worktrees[1].drawingHue
        // Another square drawing still needs a purpose change.
        SidebarHostNavigation.adoptReportedDrawing(recap(icon: secondDrawing), worktreePath: "/repo/parser-cache", projectHue: nil, in: &repos)
        #expect(repos[0].worktrees[1].drawing?.svg == firstDrawing)
        SidebarHostNavigation.adoptReportedDrawing(recap(icon: wideDrawing), worktreePath: "/repo/parser-cache", projectHue: nil, in: &repos)
        #expect(repos[0].worktrees[1].drawing?.svg == wideDrawing)
        #expect(repos[0].worktrees[1].drawingHue == hue)
        // Once wide, the usual rule applies again.
        SidebarHostNavigation.adoptReportedDrawing(recap(icon: otherWideDrawing), worktreePath: "/repo/parser-cache", projectHue: nil, in: &repos)
        #expect(repos[0].worktrees[1].drawing?.svg == wideDrawing)
    }
}

@Suite("@spec AGENT-3.47: When a linked worktree has a saved wide drawing from before varied compositions, the application shall request a new composition at turn start and adopt the first different wide drawing from a valid recap while keeping the worktree's assigned hue.")
struct WorktreeCompositionRedrawTests {
    @Test func savedWideDrawingTakesOneDifferentWideRedraw() throws {
        var repos = repos()
        let path = "/repo/parser-cache"
        let legacy = try legacyWideDrawing()
        repos[0].worktrees[1].drawing = legacy
        repos[0].worktrees[1].drawingHue = 197

        let prompt = try TeamHookRenderer.userPromptSubmit(drawingRedraw: legacy.redraw)
        #expect(prompt.contains("new composition"))
        for icon in [wideDrawing, firstDrawing, "<svg><script/></svg>"] {
            SidebarHostNavigation.adoptReportedDrawing(recap(icon: icon), worktreePath: path, projectHue: nil, in: &repos)
            #expect(repos[0].worktrees[1].drawing == legacy)
        }

        SidebarHostNavigation.adoptReportedDrawing(recap(icon: otherWideDrawing), worktreePath: path, projectHue: nil, in: &repos)
        let updated = try #require(repos[0].worktrees[1].drawing)
        #expect(updated.svg == otherWideDrawing)
        #expect(repos[0].worktrees[1].drawingHue == 197)
        #expect(updated.revision.hasSuffix(":197"))
        let restored = try JSONDecoder().decode(WorktreeDrawing.self, from: JSONEncoder().encode(updated))
        #expect(restored.redraw == nil)
        #expect(!(try TeamHookRenderer.userPromptSubmit(drawingRedraw: restored.redraw)).contains("new composition"))
        SidebarHostNavigation.adoptReportedDrawing(recap(icon: wideDrawing), worktreePath: path, projectHue: nil, in: &repos)
        #expect(repos[0].worktrees[1].drawing == updated)
    }

    private func legacyWideDrawing() throws -> WorktreeDrawing {
        let legacy = ["svg": wideDrawing, "revision": "old:197", "description": "a subject beside a detail"]
        return try JSONDecoder().decode(WorktreeDrawing.self, from: JSONEncoder().encode(legacy))
    }
}


@Suite("@spec AGENT-3.45: When the application adopts a recap's drawing, it shall store the recap's iconDescription of at most 120 characters with that drawing, keep the description of a drawing it does not adopt out of the worktree, keep saved drawings without a description decodable, and reject a recap whose iconDescription is longer.")
struct WorktreeDrawingDescriptionTests {
    private func described(_ icon: String, _ description: String?, purposeChanged: Bool? = nil) -> AttentionRecap {
        var described = recap(icon: icon, purposeChanged: purposeChanged)
        described.iconDescription = description
        return described
    }

    @Test func adoptedDrawingKeepsItsDescription() {
        var repos = repos()
        SidebarHostNavigation.adoptReportedDrawing(described(wideDrawing, "a clock beside a git branch"),
                                                   worktreePath: "/repo/parser-cache", projectHue: nil, in: &repos)
        #expect(repos[0].worktrees[1].drawing?.description == "a clock beside a git branch")
    }

    @Test func ignoredDrawingLeavesDescriptionAlone() {
        var repos = repos()
        SidebarHostNavigation.adoptReportedDrawing(described(wideDrawing, "a clock beside a git branch"),
                                                   worktreePath: "/repo/parser-cache", projectHue: nil, in: &repos)
        SidebarHostNavigation.adoptReportedDrawing(described(otherWideDrawing, "a ship in a bottle"),
                                                   worktreePath: "/repo/parser-cache", projectHue: nil, in: &repos)
        #expect(repos[0].worktrees[1].drawing?.description == "a clock beside a git branch")
        SidebarHostNavigation.adoptReportedDrawing(described(otherWideDrawing, nil, purposeChanged: true),
                                                   worktreePath: "/repo/parser-cache", projectHue: nil, in: &repos)
        #expect(repos[0].worktrees[1].drawing?.svg == otherWideDrawing)
        #expect(repos[0].worktrees[1].drawing?.description == nil)
    }

    @Test func longDescriptionInvalidatesRecap() {
        #expect(described(wideDrawing, String(repeating: "a", count: 120)).isValid)
        #expect(!described(wideDrawing, String(repeating: "a", count: 121)).isValid)
        #expect(!described(wideDrawing, "  ").isValid)
    }

    @Test func savedDrawingWithoutDescriptionDecodes() throws {
        let json = #"{"svg":"<svg viewBox='0 0 96 64'></svg>","revision":"abc:25"}"#
        let drawing = try JSONDecoder().decode(WorktreeDrawing.self, from: Data(json.utf8))
        #expect(drawing.description == nil)
        #expect(drawing.revision == "abc:25")
    }

    @Test func recapDecodesDescription() throws {
        let json = #"{"title":"t","completed":"c","next":"n","iconDescription":"a clock beside a git branch"}"#
        let decoded = try JSONDecoder().decode(AttentionRecap.self, from: Data(json.utf8))
        #expect(decoded.iconDescription == "a clock beside a git branch")
    }
}
