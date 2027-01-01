import UIKit
import XCTest

@MainActor
final class IPadWorkspaceInteractionTests: XCTestCase {
    /// @spec IPAD-2.28: While an iPad workspace is visible, the application shall keep the agent gallery's tiles below the navigation bar and let selecting a tile change the focused terminal.
    func testTabsRemainBelowNavigationAndReceiveTaps() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "Requires iPad navigation chrome")
        defer { XCUIDevice.shared.orientation = .portrait }
        for orientation in [UIDeviceOrientation.landscapeLeft, .portrait] {
            XCUIDevice.shared.orientation = orientation
            checkWorkspaceTabs(orientation: orientation)
        }
    }

    /// @spec IPAD-1.31: While an iPad workspace is visible, the application shall title the navigation bar inline with the worktree's name and, on iPadOS 26, its PR and Git divergence as the subtitle, on its emoji wash, offer its agents from the title menu, keep the agent gallery directly under the navigation bar, put the Agent view switch in a toolbar group of its own, gather the sidebar toggle, the worktree's previews when it has any, the focused pane's browser, the terminal drawer toggle, and split actions in the toolbar group after it and its More menu, show no drawer bar while the drawer is closed, and show Back to worktrees only while the sidebar is hidden.
    func testWorkspaceLeadsWithIdentityAndItsControls() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "Requires iPad navigation chrome")
        let app = XCUIApplication()
        app.launchArguments = ["--ipad-workspace-fixture"]
        app.launch()
        defer { app.terminate() }
        let navigation = app.navigationBars["Workspace"]
        XCTAssertTrue(navigation.waitForExistence(timeout: 10), app.debugDescription)
        // The navigation bar is identified by its title, the worktree's name.
        let alpha = app.buttons["workspace.gallery.tile.alpha"]
        XCTAssertTrue(alpha.waitForExistence(timeout: 5))
        XCTAssertLessThan(navigation.frame.maxY, alpha.frame.minY + 1, "The gallery is not below the titled navigation bar")
        // IPAD-1.39: the purpose is in the sidebar's purpose block, not the navigation subtitle.
        let purpose = NSPredicate(format: "label CONTAINS %@", "Rethink panes and tabs")
        XCTAssertFalse(navigation.staticTexts.containing(purpose).firstMatch.exists, "The purpose is still in the navigation bar")
        XCTAssertTrue(app.staticTexts.containing(purpose).firstMatch.exists, "The sidebar does not show the worktree's purpose")
        // The worktree's panel leads the sidebar, with the agent cards under it.
        let panel = app.staticTexts.containing(purpose).firstMatch
        XCTAssertLessThan(panel.frame.minY - navigation.frame.maxY, 80,
            "Empty space pushes the sidebar down: purpose \(panel.frame) under navigation \(navigation.frame)")
        XCTAssertLessThan(panel.frame.maxY, alpha.frame.minY + 1, "The worktree's panel is not above the agent cards")
        XCTAssertTrue(navigation.buttons["workspace.sidebar.toggle"].exists, "The sidebar toggle is not in the toolbar group")
        XCTAssertTrue(navigation.switches["workspace.agentView.switch"].exists, "The Agent view switch is not in the toolbar")
        XCTAssertFalse(navigation.buttons["New agent"].exists, "New agent still has a toolbar button beside the sidebar's tile")
        XCTAssertTrue(navigation.buttons["More"].exists, "Split actions are not in the toolbar's More menu")
        XCTAssertFalse(navigation.buttons["Split Right"].exists, "Split actions still sit directly in the toolbar")
        XCTAssertFalse(app.buttons["worktree.context.open"].exists, "A context control remains beside the sidebar toggle")
        XCTAssertFalse(app.buttons["terminal.back"].exists, "Back is shown while the sidebar is visible")
        let drawer = navigation.buttons["workspace.drawer.toggle"]
        XCTAssertFalse(app.buttons["workspace.drawer.close"].exists, "A drawer bar shows while the drawer is closed")
        if !drawer.exists { // Narrow: IPAD-1.48
            navigation.buttons["More"].tap()
            app.buttons["Terminal"].firstMatch.tap()
        } else {
            drawer.tap()
        }
        XCTAssertTrue(app.buttons["workspace.drawer.close"].waitForExistence(timeout: 5), "The toolbar toggle did not open the drawer")
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "iPad workspace identity and controls"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    private func launchAgentView(_ arguments: String...) throws -> XCUIApplication {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "Requires iPad navigation chrome")
        let app = XCUIApplication()
        app.launchArguments = ["--agent-view-fixture"] + arguments
        app.launch()
        return app
    }

    private func waitForValue(_ value: String, of element: XCUIElement, _ message: String) {
        let matches = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", value), object: element)
        XCTAssertEqual(XCTWaiter().wait(for: [matches], timeout: 5), .completed, "\(message): \(element.value ?? "nil")")
    }

    /// @spec IPAD-1.47: While a worktree is open on iPad, the application shall show the whole Agent view switch in the toolbar, 72 by 44 points, before the sidebar button and apart from its group, whether an agent, a shell or a finished agent has focus and however narrow the toolbar is.
    func testAgentViewSwitchStaysInItsOwnToolbarGroup() throws {
        for arguments in [["--long-name", "--resources"], ["--shell"], ["--finished"]] {
            let app = try launchAgentView(arguments[0], arguments.last!)
            let control = app.navigationBars.switches["workspace.agentView.switch"]
            XCTAssertTrue(control.waitForExistence(timeout: 15), app.debugDescription)
            XCTAssertEqual(control.label, "Agent view")
            waitForValue("Terminal", of: control, "The switch starts in the wrong mode")
            XCTAssertEqual(control.frame.width, 72, accuracy: 1)
            XCTAssertEqual(control.frame.height, 44, accuracy: 1)
            let sidebar = app.navigationBars.buttons["workspace.sidebar.toggle"], more = app.navigationBars.buttons["More"].firstMatch
            XCTAssertTrue(sidebar.isHittable && more.isHittable && control.isHittable)
            XCTAssertGreaterThan(sidebar.frame.minX - control.frame.maxX, 8, "The switch is in the sidebar button's group")
            // Either half changes the mode.
            control.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5)).tap()
            waitForValue("Chat", of: control, "The left half did not change the mode")
            control.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5)).tap()
            waitForValue("Terminal", of: control, "The left half did not change it back")
            app.terminate()
        }
    }

    /// @spec IPAD-1.48: While the iPad's workspace is narrower than 600 points, the application shall offer Preview, Browser and the terminal drawer in one More menu instead of the toolbar, even when the panes cannot be split, and each shall open what its toolbar button opens. While the workspace is wider, the application shall keep those three in the toolbar with a single More menu beside them.
    func testResourcesMoveIntoMoreWhenNarrow() throws {
        defer { XCUIDevice.shared.orientation = .portrait }
        // 432 leaves just under 600 points of the 13-inch iPad. The list's own maximum leaves the least the system allows.
        for width in [676, 432, 431, 382] {
            let app = try launchAgentView("--long-name", "--resources", "--show-list", "--list-width=\(width)")
            let bar = app.navigationBars.containing(.switch, identifier: "workspace.agentView.switch").firstMatch
            XCTAssertTrue(bar.waitForExistence(timeout: 15), app.debugDescription)
            Thread.sleep(forTimeInterval: 6)
            let points = bar.frame.width, isNarrow = points < 600
            XCTAssertEqual(bar.buttons.matching(NSPredicate(format: "label == %@", "More")).count, 1, "\(points) points")
            XCTAssertTrue(bar.switches["workspace.agentView.switch"].isHittable && bar.buttons["workspace.sidebar.toggle"].isHittable, "\(points) points")
            for name in ["Worktree previews", "Browser", "Terminal"] {
                XCTAssertEqual(bar.buttons[name].exists, !isNarrow, "\(name) at \(points) points")
            }
            app.terminate()
        }
        for listed in ["--hide-list", "--list-width=676"] {
            for name in ["Browser", "Worktree previews", "Terminal"] {
                let app = try launchAgentView("--resources", "--show-list", listed)
                let bar = app.navigationBars.containing(.switch, identifier: "workspace.agentView.switch").firstMatch
                XCTAssertTrue(bar.waitForExistence(timeout: 15), app.debugDescription)
                Thread.sleep(forTimeInterval: 6)
                if !bar.buttons[name].exists {
                    XCTAssertLessThan(bar.frame.width, 600)
                    bar.buttons["More"].tap()
                    XCTAssertTrue(app.buttons[name].firstMatch.waitForExistence(timeout: 5), "\(name) is not in More: \(app.debugDescription)")
                }
                app.buttons[name].firstMatch.tap()
                // The fixture reaches no host, so opening the page ends with the offer to try elsewhere.
                let opened = switch name {
                case "Browser": app.buttons["Open on iPad"]
                case "Terminal": app.buttons["workspace.drawer.close"]
                default: app.buttons["sample.png"]
                }
                XCTAssertTrue(opened.waitForExistence(timeout: 5), "\(name) opened something else: \(app.debugDescription)")
                if name == "Browser" { XCTAssertTrue(app.staticTexts["Couldn’t open on iPad"].exists, "Browser listed places instead of opening one") }
                app.terminate()
            }
        }
    }

    /// @spec AGENT-6.508: When the user presses Control-Command-T on iPad, the application shall change the mode once for each press, however quickly the presses follow each other, whether a terminal, Chat's message field or nothing has the keyboard.
    func testShortcutFlipsOncePerPress() throws {
        let app = try launchAgentView()
        defer { app.terminate() }
        let control = app.navigationBars.switches["workspace.agentView.switch"]
        XCTAssertTrue(control.waitForExistence(timeout: 15), app.debugDescription)
        Thread.sleep(forTimeInterval: 2)
        connectKeyboard(app)
        func press(_ count: Int = 1) { for _ in 0..<count { app.typeKey("t", modifierFlags: [.control, .command]) } }
        // The mode moves the keyboard between the terminal and Chat's message field.
        press()
        waitForValue("Chat", of: control, "From the terminal")
        Thread.sleep(forTimeInterval: 1)
        press()
        waitForValue("Terminal", of: control, "From Chat's message field")
        Thread.sleep(forTimeInterval: 1)
        // An odd count ends in the other mode only if no press is lost or doubled.
        press(5)
        waitForValue("Chat", of: control, "After five quick presses")
        Thread.sleep(forTimeInterval: 1)
        press(3)
        waitForValue("Terminal", of: control, "After three more")
        app.terminate()

        let idle = try launchAgentView("--shell", "--finished")
        let idleControl = idle.navigationBars.switches["workspace.agentView.switch"]
        XCTAssertTrue(idleControl.waitForExistence(timeout: 15))
        Thread.sleep(forTimeInterval: 2)
        connectKeyboard(idle)
        XCTAssertEqual(idle.staticTexts["workspace.focus"].label, "done", "A finished agent gives nothing the keyboard")
        idle.typeKey("t", modifierFlags: [.control, .command])
        waitForValue("Chat", of: idleControl, "With nothing focused")
        for _ in 0..<3 { idle.typeKey("t", modifierFlags: [.control, .command]) }
        waitForValue("Terminal", of: idleControl, "Three quick presses with nothing focused")
        idle.terminate()
    }

    /// @spec AGENT-6.524: When the user presses Control-Command-T while an agent is open on iPhone, the application shall change the mode once for each press, whether the terminal, Chat's message field or nothing has the keyboard, and shall offer no other application command there.
    func testShortcutFlipsOncePerPressOnIPhone() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone, "Requires the iPhone session screen")
        for arguments in [[], ["--finished"]] {
            let app = try launchPhoneWithChords(arguments)
            let control = app.switches["workspace.agentView.switch"]
            waitForValue("Terminal", of: control, "The wrong mode to start")
            if arguments.isEmpty { app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap() }
            app.typeKey("t", modifierFlags: [.control, .command])
            waitForValue("Chat", of: control, "One press \(arguments)")
            Thread.sleep(forTimeInterval: 1)
            app.typeKey("t", modifierFlags: [.control, .command])
            waitForValue("Terminal", of: control, "From Chat \(arguments)")
            Thread.sleep(forTimeInterval: 1)
            // An odd count ends in the other mode only if no press is lost or doubled.
            for _ in 0..<3 { app.typeKey("t", modifierFlags: [.control, .command]) }
            waitForValue("Chat", of: control, "Three quick presses \(arguments)")
            app.terminate()
        }
    }

    /// Some launches in the simulator lose the modifiers of every key, so this
    /// tries again until the fixture's own chord arrives.
    private func launchPhoneWithChords(_ arguments: [String]) throws -> XCUIApplication {
        for _ in 0..<10 {
            let app = XCUIApplication()
            app.launchArguments = ["--agent-view-fixture"] + arguments
            app.launch()
            XCTAssertTrue(app.switches["workspace.agentView.switch"].waitForExistence(timeout: 20), app.debugDescription)
            Thread.sleep(forTimeInterval: 2)
            connectKeyboard(app)
            app.typeKey("y", modifierFlags: [.control, .command])
            if app.buttons["Chords arrive"].waitForExistence(timeout: 3) { return app }
            app.terminate()
        }
        throw XCTSkip("The simulator delivered no key with its modifiers in ten launches")
    }

    /// The first key event after a launch never arrives, so spend it on a key
    /// that does nothing.
    private func connectKeyboard(_ app: XCUIApplication) {
        app.typeKey(.F13, modifierFlags: [])
        Thread.sleep(forTimeInterval: 1)
    }

    /// Images for review. Name the arguments to vary, separated by commas, in GRAFTTY_CAPTURE_TOOLBARS,
    /// for example TEST_RUNNER_GRAFTTY_CAPTURE_TOOLBARS=--hide-list,--list-width=432.
    func testCaptureAgentViewToolbars() throws {
        guard let variants = ProcessInfo.processInfo.environment["GRAFTTY_CAPTURE_TOOLBARS"] else { throw XCTSkip("Set GRAFTTY_CAPTURE_TOOLBARS") }
        defer { XCUIDevice.shared.orientation = .portrait }
        for variant in variants.split(separator: ",").map(String.init) {
            for mode in ["--terminal", "--chat"] {
                for appearance in ["--dark", "--light"] {
                    let app = try launchAgentView(mode, appearance, variant, "--long-name", "--resources")
                    XCUIDevice.shared.orientation = variant.contains("landscape") ? .landscapeLeft : .portrait
                    XCTAssertTrue(app.navigationBars.switches["workspace.agentView.switch"].waitForExistence(timeout: 20), app.debugDescription)
                    Thread.sleep(forTimeInterval: 8)
                    let bar = app.navigationBars.containing(.switch, identifier: "workspace.agentView.switch").firstMatch
                    let shot = XCTAttachment(screenshot: app.screenshot())
                    shot.name = "toolbar-\(Int(bar.frame.width))\(mode)\(appearance)\(variant)"
                    shot.lifetime = .keepAlways
                    add(shot)
                    app.terminate()
                }
            }
        }
    }

    /// @spec AGENT-6.514: When the user presses Command-V in a terminal on iPad while the clipboard holds text, the application shall report that the user typed there.
    func testCommandVCountsAsTyping() throws {
        let app = try launchAgentView("--no-chat", "--chat", "--pasteboard")
        defer { app.terminate() }
        let control = app.navigationBars.switches["workspace.agentView.switch"], status = app.staticTexts["workspace.window"]
        XCTAssertTrue(control.waitForExistence(timeout: 15), app.debugDescription)
        Thread.sleep(forTimeInterval: 3)
        connectKeyboard(app)
        // A change of mode ends any visit that waking the keyboard started.
        control.tap()
        waitForValue("Terminal", of: control, "First change")
        control.tap()
        waitForValue("Chat", of: control, "Second change")
        Thread.sleep(forTimeInterval: 1)
        XCTAssertTrue(status.label.contains("keyboard=terminal") && status.label.hasSuffix("visits="), status.label)
        app.typeKey("v", modifierFlags: .command)
        Thread.sleep(forTimeInterval: 2)
        XCTAssertTrue(status.label.hasSuffix("visits=agent:typing"), status.label)
    }

    /// @spec AGENT-6.515: When the user leaves Graftty on iPad and comes back, the application shall keep a visit to an agent's terminal open.
    func testAVisitSurvivesTheBackground() throws {
        let app = try launchAgentView("--chat", "--visit")
        defer { app.terminate() }
        let status = app.staticTexts["workspace.window"]
        XCTAssertTrue(status.waitForExistence(timeout: 15), app.debugDescription)
        Thread.sleep(forTimeInterval: 4)
        XCTAssertTrue(status.label.contains("departures=0") && status.label.hasSuffix("visits=agent:chosen"), status.label)
        XCUIDevice.shared.press(.home)
        Thread.sleep(forTimeInterval: 6)
        app.activate()
        Thread.sleep(forTimeInterval: 3)
        XCTAssertTrue(status.label.contains("departures=1") && status.label.hasSuffix("visits=agent:chosen"), status.label)
    }

    /// AGENT-6.513 in two real windows, both on screen. iPadOS reopens them on
    /// every later launch, so this runs only when TEST_RUNNER_GRAFTTY_TWO_WINDOWS
    /// is set, on a simulator where the host app is freshly installed.
    func testOnlyTheActiveWindowTakesTheKeyboard() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["GRAFTTY_TWO_WINDOWS"] != nil, "Set GRAFTTY_TWO_WINDOWS")
        let app = try launchAgentView("--second-window")
        defer { app.terminate() }
        let status = app.staticTexts.matching(identifier: "workspace.window")
        XCTAssertTrue(status.firstMatch.waitForExistence(timeout: 15), app.debugDescription)
        Thread.sleep(forTimeInterval: 10)
        func windows() -> [String] { status.allElementsBoundByIndex.map(\.label).sorted() }
        XCTAssertTrue(windows().count == 2 && windows().allSatisfy { $0.hasPrefix("active") }, "Two windows are not on screen: \(windows())")
        for keyboard in ["message", "terminal", "message"] {
            let control = try XCTUnwrap(app.switches.matching(identifier: "workspace.agentView.switch").allElementsBoundByIndex.first(where: \.isHittable))
            control.tap()
            Thread.sleep(forTimeInterval: 3)
            XCTAssertTrue(windows().contains { $0.contains("appearance=1 keyboard=\(keyboard)") }, "\(windows())")
            XCTAssertTrue(windows().contains { $0.contains("appearance=0 keyboard=nothing") }, "\(windows())")
        }
    }

    /// @spec IPAD-1.32: While an iPad workspace is visible, the application shall show worktree history Back and Forward buttons to the left of the worktree name, enabled only when a visited worktree is available in that direction.
    func testHistoryButtonsSitLeftOfWorktreeName() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "Requires iPad navigation chrome")
        let app = XCUIApplication()
        app.launchArguments = ["--ipad-workspace-fixture"]
        app.launch()
        defer { app.terminate() }
        let navigation = app.navigationBars["Workspace"]
        XCTAssertTrue(navigation.waitForExistence(timeout: 10))
        let back = navigation.buttons["worktree.history.back"]
        let forward = navigation.buttons["worktree.history.forward"]
        let title = navigation.staticTexts["Workspace"].exists ? navigation.staticTexts["Workspace"] : navigation.buttons["Workspace"]
        XCTAssertTrue(back.waitForExistence(timeout: 5) && forward.exists && title.exists, app.debugDescription)
        XCTAssertLessThan(back.frame.midX, forward.frame.midX)
        XCTAssertLessThan(forward.frame.maxX, title.frame.minX + 1, "History buttons are not left of the name")
        XCTAssertFalse(back.isEnabled, "Back is enabled with no earlier worktree")
        XCTAssertFalse(forward.isEnabled, "Forward is enabled with no later worktree")
    }

    /// @spec LAYOUT-2.196: When a live input request arrives, the application shall show its banner once at the top of the focused stage pane, whichever agent asks. While the banner is visible and another agent is on stage, the application shall offer to put the asking agent on stage.
    func testInputRequestSitsAtTheTopOfTheStage() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "Requires iPad navigation chrome")
        let app = XCUIApplication()
        app.launchArguments = ["--ipad-workspace-fixture", "--input-request"]
        app.launch()
        defer { app.terminate() }
        let beta = app.buttons["workspace.gallery.tile.beta"]
        XCTAssertTrue(beta.waitForExistence(timeout: 10), app.debugDescription)
        let request = app.buttons["Pick a color?"]
        XCTAssertTrue(request.waitForExistence(timeout: 5), "The input request is not shown")
        XCTAssertEqual(app.buttons.matching(identifier: "Pick a color?").count, 1, "The request shows more than once")
        XCTAssertLessThan(request.frame.maxX, beta.frame.minX + 1, "The request is not on the stage")
        let navigation = app.navigationBars["Workspace"]
        XCTAssertGreaterThanOrEqual(request.frame.minY, navigation.frame.maxY - 1, "The request is under navigation chrome")
        XCTAssertLessThan(request.frame.minY - navigation.frame.maxY, 60, "The request is not at the top of the stage")
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "iPad input request at the top of the stage"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    private func checkWorkspaceTabs(orientation: UIDeviceOrientation) {
        let app = XCUIApplication()
        app.launchArguments = ["--ipad-workspace-fixture"]
        app.launch()
        defer { app.terminate() }
        XCTAssertEqual(app.frame.width > app.frame.height, orientation.isLandscape)
        let alpha = app.buttons["workspace.gallery.tile.alpha"]
        let beta = app.buttons["workspace.gallery.tile.beta"]
        XCTAssertTrue(alpha.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(beta.exists)
        let navigation = app.navigationBars["Workspace"]
        XCTAssertTrue(navigation.waitForExistence(timeout: 5))
        XCTAssertGreaterThanOrEqual(beta.frame.minY, navigation.frame.maxY - 1,
            "Tiles are underneath navigation chrome: \(beta.frame), \(navigation.frame)")
        beta.tap()
        XCTAssertEqual(app.staticTexts["workspace.focus"].label, "beta")
        alpha.tap()
        XCTAssertEqual(app.staticTexts["workspace.focus"].label, "alpha")
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "iPad workspace chrome and tappable gallery tiles"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }
}

@MainActor
final class RecentPaneInteractionTests: XCTestCase {
    /// @spec IOS-4.79: When the user opens a worktree terminal on iPhone, the application shall render the selected session's output on the first visit and after returning to the worktree.
    func testPhoneTerminalOpensAndReopens() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone, "Requires compact phone navigation")
        let app = XCUIApplication()
        app.launchArguments = ["--recent-panes-fixture", "--agent-workspace"]
        app.launch()
        defer { app.terminate() }
        for _ in 0..<2 {
            let open = app.buttons["Open alpha"]
            XCTAssertTrue(open.waitForExistence(timeout: 10))
            open.tap()
            let rendered = app.staticTexts.matching(NSPredicate(
                format: "identifier == %@ AND label CONTAINS %@", "Recent pane rendered target", "VISIBLE_ALPHA"
            )).firstMatch
            XCTAssertTrue(rendered.waitForExistence(timeout: 10), "The terminal never displayed the host's output")
            XCTAssertTrue(app.textViews.firstMatch.exists)
            app.buttons["terminal.back"].tap()
        }
    }

    func testAgentMenuLaunchesChosenModel() {
        let app = XCUIApplication()
        app.launchArguments = ["--agent-menu-delay-fixture"]
        app.launch()
        defer { app.terminate() }
        let menu = app.buttons["Agent menu"]
        XCTAssertTrue(menu.waitForExistence(timeout: 10))
        menu.tap()
        app.buttons["Choose provider and model…"].tap()
        let provider = app.buttons["agent.provider"]
        XCTAssertTrue(provider.waitForExistence(timeout: 5))
        provider.tap()
        app.buttons["Claude"].tap()
        app.buttons["agent.model"].tap()
        app.buttons["sample-claude"].tap()
        app.buttons["Start agent"].tap()
        XCTAssertTrue(app.staticTexts["claude / sample-claude"].waitForExistence(timeout: 5))
    }

    /// @spec AGENT-6.156: While an iPhone agent launch awaits the host's response, the application shall keep existing-agent selection and Terminal available in the agent dropdown and disable additional launches.
    func testAgentMenuRemainsUsableWhileLaunchIsPending() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--agent-menu-delay-fixture"]
        app.launch()
        defer { app.terminate() }
        let menu = app.buttons["Agent menu"]
        XCTAssertTrue(menu.waitForExistence(timeout: 10))
        menu.tap()
        app.buttons["New default agent"].tap()
        XCTAssertTrue(app.staticTexts["Starting fixture agent"].waitForExistence(timeout: 5))
        XCTAssertTrue(menu.isEnabled, "Pending creation must not disable existing-agent and Terminal access")
        guard menu.isEnabled else { return }
        menu.tap()
        XCTAssertFalse(app.buttons["New default agent"].isEnabled, "A second creation must remain disabled")
        app.buttons["Existing agent"].tap()
        XCTAssertTrue(app.staticTexts["Selected existing agent"].waitForExistence(timeout: 5))
        menu.tap()
        app.buttons["Terminal"].tap()
        XCTAssertTrue(app.staticTexts["Opened Terminal"].waitForExistence(timeout: 5))
        app.buttons["Finish launch"].tap()
    }

    func testBackLongPressJumpsToTheRenderedPaneAndRejectsStaleTargets() {
        let app = XCUIApplication()
        app.launchArguments = ["--recent-panes-fixture"]
        app.launch()
        defer { app.terminate() }
        let alpha = app.buttons["Open alpha"]
        XCTAssertTrue(alpha.waitForExistence(timeout: 10))
        alpha.tap()
        let status = app.staticTexts["Recent pane rendered target"]
        func rendered(_ name: String) {
            let expectation = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                status.exists && status.label.contains("/repo/" + name)
                    && status.label.contains("pane-" + name)
                    && status.label.contains("VISIBLE_" + name.uppercased())
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: 15), .completed,
                "Expected the actual target terminal's visible bytes: \(status.label)")
        }
        func screenshot(_ name: String) {
            let attachment = XCTAttachment(screenshot: app.screenshot())
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        rendered("alpha")
        let back = app.buttons["terminal.back"]
        XCTAssertTrue(back.waitForExistence(timeout: 5))
        back.press(forDuration: 1)
        let beta = app.buttons["Terminal beta · Project · beta · Studio"]
        XCTAssertTrue(beta.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "label == %@", "Terminal beta · Project · beta · Studio")).count, 1)
        screenshot("Recent panes long-press menu")
        beta.tap()
        rendered("beta")
        screenshot("Recent pane beta rendered")

        back.press(forDuration: 1)
        let returnAlpha = app.buttons["Terminal alpha · Project · alpha · Studio"]
        XCTAssertTrue(returnAlpha.waitForExistence(timeout: 5))
        returnAlpha.tap()
        rendered("alpha")
        back.press(forDuration: 1)
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "label == %@", "Terminal beta · Project · beta · Studio")).count, 1)
        let removed = app.buttons["Terminal removed · Project · removed · Studio"]
        XCTAssertTrue(removed.waitForExistence(timeout: 5))
        removed.tap()
        XCTAssertTrue(app.alerts["Could not open pane"].waitForExistence(timeout: 5))
        app.alerts.buttons["OK"].tap()
        rendered("alpha")
        screenshot("Stale recent pane leaves alpha rendered")

        back.tap()
        XCTAssertTrue(alpha.waitForExistence(timeout: 5), "An ordinary Back tap must return to the picker")
        XCTAssertTrue(status.waitForNonExistence(timeout: 5))
        screenshot("Ordinary Back returns to worktrees")
    }

    /// @spec IPAD-2.27: While a compact agent workspace is shown, the application shall open its shells from Terminal in the sidebar's top row instead of reserving a button in the top-right controls or a bottom bar, and shall open that sidebar only from the header's sidebar button, not from the agent's name.
    func testAgentWorkspaceTerminalLivesInSidebar() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--recent-panes-fixture", "--agent-workspace"]
        app.launch()
        defer { app.terminate() }
        let alpha = app.buttons["Open alpha"]
        XCTAssertTrue(alpha.waitForExistence(timeout: 10))
        alpha.tap()
        let sidebar = app.buttons["worktree.context.open"]
        XCTAssertTrue(sidebar.waitForExistence(timeout: 10), "the sidebar button is missing from the header")
        XCTAssertFalse(app.buttons["workspace.agent.switcher"].exists, "the agent's name is still a second agent switcher")
        XCTAssertFalse(app.buttons["Terminal"].exists, "Terminal must not reserve a header or bottom-bar button")
        sidebar.tap()
        let terminal = app.buttons["Terminal"]
        XCTAssertTrue(terminal.waitForExistence(timeout: 10), "Terminal is missing from the sidebar")
        XCTAssertTrue(app.buttons["workspace.gallery.newAgent"].exists, "The new-agent tile is missing from the sidebar")
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "Terminal in the sidebar"
        attachment.lifetime = .keepAlways
        add(attachment)
        terminal.tap()
        XCTAssertTrue(app.buttons["Hide terminal"].waitForExistence(timeout: 5), "Terminal did not open the sheet")
    }

    /// @spec IPAD-2.26: While a compact agent workspace shows the software keyboard, the application shall keep the terminal above the keyboard and place its key accessory bar directly against the keyboard.
    func testAgentWorkspaceTerminalStaysAboveKeyboard() throws {
        for arguments in [["--empty-agent-list"], ["--agent-workspace"]] {
            let app = XCUIApplication()
            app.launchArguments = ["--recent-panes-fixture"] + arguments
            app.launch()
            defer { app.terminate() }
            let alpha = app.buttons["Open alpha"]
            XCTAssertTrue(alpha.waitForExistence(timeout: 10))
            alpha.tap()
            let terminal = app.textViews.firstMatch
            XCTAssertTrue(terminal.waitForExistence(timeout: 10))
            terminal.tap()
            let keyboard = app.keyboards.firstMatch
            try XCTSkipUnless(keyboard.waitForExistence(timeout: 5), "The simulator has a hardware keyboard connected.")
            let submit = app.buttons["Submit return"]
            XCTAssertTrue(submit.waitForExistence(timeout: 5), "\(arguments): the key accessory bar is missing")
            let attachment = XCTAttachment(screenshot: app.screenshot())
            attachment.name = "Keyboard over alpha \(arguments)"
            attachment.lifetime = .keepAlways
            add(attachment)
            // The accessibility keyboard frame excludes its rounded top edge.
            // Use the system's full keyboard frame to measure the actual gap.
            let keyboardTop = try XCTUnwrap(Double(app.staticTexts["Recent pane keyboard top"].label))
            XCTAssertGreaterThan(keyboardTop, 0)
            XCTAssertLessThanOrEqual(terminal.frame.maxY, keyboardTop + 1,
                "\(arguments): terminal \(terminal.frame) extends behind keyboard top \(keyboardTop)")
            XCTAssertLessThanOrEqual(submit.frame.maxY, keyboardTop + 1,
                "\(arguments): accessory bar \(submit.frame) is behind keyboard top \(keyboardTop)")
            XCTAssertLessThanOrEqual(keyboardTop - submit.frame.maxY, 17,
                "\(arguments): accessory bar \(submit.frame) leaves a gap above keyboard top \(keyboardTop)")
        }
    }
}

private func rgb(in image: UIImage, x: CGFloat, y: CGFloat) throws -> (r: UInt8, g: UInt8, b: UInt8) {
    let rect = CGRect(x: x * image.scale, y: y * image.scale, width: 1, height: 1)
    let sample = try XCTUnwrap(image.cgImage?.cropping(to: rect))
    var pixel = [UInt8](repeating: 0, count: 4)
    try pixel.withUnsafeMutableBytes { buffer in
        let context = try XCTUnwrap(CGContext(data: buffer.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
            bytesPerRow: 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
        context.draw(sample, in: CGRect(x: 0, y: 0, width: 1, height: 1))
    }
    return (pixel[0], pixel[1], pixel[2])
}

final class ScrollbackInteractionTests: XCTestCase {
    /// @spec CONTEXT-36.1: While the iPhone scrollback rail or its message previews are visible, the application shall use the terminal's light or dark appearance for their backgrounds, text and message marks.
    func testRailAndPreviewsFollowTerminalAppearance() throws {
        let app = XCUIApplication()
        for dark in [true, false] {
            app.launchArguments = ["--transcript-map-fixture"] + (dark ? [] : ["--light-terminal"])
            app.launch()
            defer { app.terminate() }
            let map = app.descendants(matching: .any)["terminal.scrollbackMap"]
            XCTAssertTrue(map.waitForExistence(timeout: 5))
            let frame = map.frame
            let idle = app.screenshot().image
            let markY = frame.minY + 6 + 0.23 * (frame.height - 12)
            let input = try rgb(in: idle, x: frame.maxX - 4, y: markY)
            let reply = try rgb(in: idle, x: frame.maxX - 4, y: frame.midY)
            let backing = try rgb(in: idle, x: frame.maxX - 2, y: frame.minY + 20)
            XCTAssertGreaterThan(input.r, input.g)
            XCTAssertGreaterThan(reply.b, reply.r)
            XCTAssertEqual(input.r > 200, dark, "User mark brightness")
            XCTAssertEqual(reply.b > 200, dark, "Reply mark brightness")
            XCTAssertEqual(backing.r < 128, dark, "Idle rail background")

            map.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)).tap()
            let preview = app.screenshot()
            let attachment = XCTAttachment(screenshot: preview)
            attachment.name = dark ? "Dark terminal on a light iPhone" : "Light terminal on a dark iPhone"
            attachment.lifetime = .keepAlways
            add(attachment)
            let card = try rgb(in: preview.image, x: frame.maxX - 60, y: markY)
            XCTAssertEqual(card.r < 128, dark, "Message card background")
        }
    }

    func testLeaderScrollbackGestures() throws { try exerciseScrollback(follower: false) }
    func testFollowerScrollbackGestures() throws { try exerciseScrollback(follower: true) }

    func testTranscriptMapTapAndDragKeepTheSameVerticalScale() {
        let app = XCUIApplication()
        app.launchArguments = ["--transcript-map-fixture"]
        app.launch()
        defer { app.terminate() }

        let map = app.descendants(matching: .any)["terminal.scrollbackMap"]
        let requestedRow = app.staticTexts["transcript-map.requested-row"]
        XCTAssertTrue(map.waitForExistence(timeout: 5))
        let idleFrame = map.frame
        XCTAssertEqual(idleFrame.width, 44, accuracy: 1)
        let start = map.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
        let end = map.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8))
        start.tap()
        XCTAssertTrue(app.buttons["scrollbackMap.card"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertEqual(requestedRow.label, "-1", "A tap only opens the cards")
        XCTAssertEqual(map.frame, idleFrame, "Opening the cards leaves the map's own element in place")

        start.press(forDuration: 0.1, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.2)
        let row = Double(requestedRow.label) ?? -1
        // The strip is inset 6 points at each end, and the drag centers its row in 40 visible ones.
        let expected = (0.8 * idleFrame.height - 6) / (idleFrame.height - 12) * 1000 - 20
        XCTAssertEqual(row, expected, accuracy: 5, "Expected the row centered at 80% of the map")
        XCTAssertEqual(map.frame, idleFrame)

        // Reopen the cards, then choose the group box beside the rail.
        end.tap()
        XCTAssertEqual(Double(requestedRow.label), row)
        end.withOffset(CGVector(dx: -100, dy: 0)).tap()
        XCTAssertEqual(requestedRow.label, "800", "The box goes to its focused message")
    }

    private func exerciseScrollback(follower: Bool) throws {
        let app = XCUIApplication()
        app.launchArguments = ["--scrollback-fixture"] + (follower ? ["--follower"] : [])
        app.launch()
        defer { app.terminate(); XCUIDevice.shared.orientation = .portrait }
        let status = app.staticTexts["Scrollback status"]
        XCTAssertTrue(status.waitForExistence(timeout: 10))
        func value(_ key: String) -> Int {
            let text = status.value as? String ?? ""
            return text.split(separator: " ").first(where: { $0.hasPrefix(key + "=") })
                .flatMap { Int($0.dropFirst(key.count + 1)) } ?? -1
        }
        func wait(_ message: String, _ condition: @escaping () -> Bool) {
            let expectation = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: 8), .completed, message + " " + (status.value as? String ?? ""))
        }
        wait("Initial output should reach the bottom") {
            value("total") >= 500 && value("offset") == value("total") - value("len")
        }
        let initial = value("offset")
        let terminal = app.otherElements["Scrollback terminal"]
        XCTAssertTrue(terminal.waitForExistence(timeout: 5))
        let start = terminal.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
        let end = terminal.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7))
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.2)
        wait("Dragging down should reveal older output") { value("offset") >= 0 && value("offset") < initial - 5 }
        let scrolled = value("offset")
        let before = status.value as? String ?? ""
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = follower ? "Follower scrolled" : "Leader scrolled"
        shot.lifetime = .keepAlways
        add(shot)
        app.buttons["Append"].tap()
        wait("Appended output should be received") { value("total") >= 550 }
        XCTAssertEqual(value("offset"), scrolled, "Output must preserve the row being read. Before: \(before)")
        XCUIDevice.shared.orientation = .landscapeLeft
        wait("Rotate the terminal to landscape") {
            terminal.frame.width > terminal.frame.height && value("width") > value("height")
        }
        XCTAssertEqual(value("offset"), scrolled, "Rotation must preserve the native reading row")
        XCUIDevice.shared.orientation = .portrait
        wait("Rotate the terminal to portrait") {
            terminal.frame.height > terminal.frame.width && value("height") > value("width")
        }
        XCTAssertEqual(value("offset"), scrolled, "Rotating back must preserve the native reading row")
        terminal.swipeDown(velocity: .fast)
        wait("A fast downward fling should reach older output") { value("offset") < scrolled - 5 }
        let flingRow = value("offset")
        terminal.swipeUp(velocity: .fast)
        wait("Reversing the fling should approach live output") { value("offset") > flingRow + 5 }
        app.buttons["Bottom"].tap()
        wait("Return to live output") { value("offset") == value("total") - value("len") }
        app.buttons["Stream"].tap()
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.2)
        wait("Streaming output must not prevent scrolling into history") {
            value("total") >= 700 && value("offset") < value("total") - value("len") - 10
        }
        app.buttons["Top"].tap()
        wait("Position just before the oldest output") { value("offset") == 5 }
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.2)
        wait("Reach the oldest output") { value("offset") == 0 }
        let topShot = XCTAttachment(screenshot: app.screenshot())
        topShot.name = follower ? "Follower oldest history" : "Leader oldest history"
        topShot.lifetime = .keepAlways
        add(topShot)
        let assertHistoryFillsViewport = {
            XCTAssertLessThanOrEqual(value("gap"), 1, "Loaded history should fill the viewport at the oldest row")
        }
        if follower {
            // Known production defect: spare follower height remains above row zero.
            // Keep all other gesture assertions active, and fail if this unexpectedly passes.
            XCTExpectFailure("Follower layout leaves a top gap at the oldest history row",
                             failingBlock: assertHistoryFillsViewport)
        } else {
            assertHistoryFillsViewport()
        }
        app.buttons["Bottom"].tap()
        wait("Return to live after streaming") { value("offset") == value("total") - value("len") }
        app.buttons["Switch owner"].tap()
        wait("Ownership switch should retain history") { value("total") >= 500 }
        let switched = value("offset")
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.2)
        wait("Dragging should work after ownership changes") { value("offset") < switched - 5 }
    }
}

final class BrowserControlInteractionTests: XCTestCase {
    /// @spec PREVIEW-2.21: When the user chooses Open in Browser for a mobile Markdown preview, the application shall send the rendered document to the default browser.
    func testMarkdownInBrowser() {
        let app = XCUIApplication()
        app.launchArguments = ["--image-controls-fixture", "--preview-html", "--preview-collection"]
        app.launch()
        let open = app.buttons["Open in Browser"]
        XCTAssertTrue(open.waitForExistence(timeout: 15))
        let heading = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Notes sample'")).firstMatch
        XCTAssertTrue(heading.waitForExistence(timeout: 15), app.debugDescription)
        let expected = heading.label
        open.tap()
        let safari = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
        XCTAssertTrue(safari.staticTexts[expected].waitForExistence(timeout: 15), safari.debugDescription)
    }

    /// @spec PREVIEW-2.17: While an iPad preview is open, the application shall offer controls to expand the selected file to full screen, return to the sheet, and open HTML and rendered Markdown in the default browser or use a compatible app for other file types.
    func testIPadPreviewControls() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad)
        let app = XCUIApplication()
        for html in [true, false] {
            app.launchArguments = ["--image-controls-fixture"] + (html ? ["--preview-html", "--preview-collection"] : [])
            app.launch()
            let expand = app.buttons["Enter Full Screen"]
            XCTAssertTrue(expand.waitForExistence(timeout: 15), app.debugDescription)
            if html {
                XCTAssertTrue(app.buttons["Open In…"].isHittable)
                app.webViews.firstMatch.swipeLeft()
            }
            let openButtons = app.buttons.matching(identifier: html ? "Open in Browser" : "Open In…")
            let open = openButtons.firstMatch
            XCTAssertTrue(open.waitForExistence(timeout: 5) && open.isHittable, app.debugDescription)
            let sheetWidth = app.navigationBars.firstMatch.frame.width
            expand.tap()
            let collapse = app.buttons["Exit Full Screen"]
            XCTAssertTrue(collapse.waitForExistence(timeout: 5), app.debugDescription)
            XCTAssertGreaterThan(app.navigationBars.firstMatch.frame.width, sheetWidth)
            if html {
                let visibleReport = NSPredicate { _, _ in
                    app.staticTexts.matching(identifier: "Résumé — preview").allElementsBoundByIndex.contains(where: \.isHittable)
                }
                expectation(for: visibleReport, evaluatedWith: app)
                waitForExpectations(timeout: 10)
                let attachment = XCTAttachment(screenshot: app.screenshot())
                attachment.name = "iPad full-screen HTML preview"
                attachment.lifetime = .keepAlways
                add(attachment)
            }
            XCTAssertTrue(openButtons.allElementsBoundByIndex.contains(where: \.isHittable))
            collapse.tap()
            XCTAssertTrue(collapse.waitForNonExistence(timeout: 5), app.debugDescription)
            XCTAssertEqual(app.navigationBars.firstMatch.frame.width, sheetWidth, accuracy: 1)
            if html {
                let text = app.staticTexts.matching(NSPredicate(format: "label ENDSWITH ' in this passage'")).firstMatch.label
                open.tap()
                let safari = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
                XCTAssertTrue(safari.staticTexts[text].waitForExistence(timeout: 15), safari.debugDescription)
                XCTAssertTrue(safari.staticTexts["Résumé — preview"].exists, safari.debugDescription)
                app.activate()
                app.buttons["Done"].tap()
                XCTAssertTrue(expand.waitForNonExistence(timeout: 5))
            } else {
                open.tap()
                let picker = app.descendants(matching: .any)["ActivityListView"]
                let unavailable = app.alerts["Could not open preview"]
                XCTAssertTrue(picker.waitForExistence(timeout: 5) || unavailable.exists, app.debugDescription)
            }
            app.terminate()
        }
    }

    /// @spec PREVIEW-2.14: When a mobile preview displays HTML, the application shall allow the user to select a word in the rendered document and copy it.
    func testCopyWordInHTMLPreview() {
        let app = XCUIApplication()
        app.launchArguments = ["--image-controls-fixture", "--preview-html"]
        app.launch()
        let text = app.staticTexts.matching(NSPredicate(format: "label ENDSWITH ' in this passage'")).firstMatch
        XCTAssertTrue(text.waitForExistence(timeout: 15), app.debugDescription)
        let word = text.coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: 0.5))
        word.press(forDuration: 1)
        let copy = app.descendants(matching: .any).matching(NSPredicate(format: "label == 'Copy'")).firstMatch
        if !copy.waitForExistence(timeout: 2) { word.tap() }
        XCTAssertTrue(copy.waitForExistence(timeout: 5), app.debugDescription)
        copy.tap()
        app.buttons["Done"].tap()
        app.buttons["Paste"].tap()
        XCTAssertTrue(app.staticTexts["Pasted the selected word"].waitForExistence(timeout: 5))
    }

    /// @spec CHROME-2.29: While multiple terminal overlay actions appear on the right, the application shall join their backgrounds into one capsule, using Liquid Glass on iOS 26 and newer, while preserving separate accessible touch targets.
    func testRightOverlayActionsShareGlassCapsule() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--image-controls-fixture", "--wide-controls"]
        app.launch()
        defer { app.terminate() }
        let images = app.buttons["Images"]
        let browser = app.buttons["Browser"]
        XCTAssertTrue(images.waitForExistence(timeout: 5))
        XCTAssertTrue(browser.waitForExistence(timeout: 5))
        XCTAssertEqual(images.frame.midY, browser.frame.midY, accuracy: 1)
        let screenshot = app.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = "Joined overlay controls"
        attachment.lifetime = .keepAlways
        add(attachment)
        let cg = try XCTUnwrap(screenshot.image.cgImage)
        let scale = CGFloat(cg.width) / app.frame.width
        let gap = CGPoint(x: (images.frame.maxX + browser.frame.minX) / 2, y: images.frame.midY)
        let sample = try XCTUnwrap(cg.cropping(to: CGRect(x: gap.x * scale - 1, y: gap.y * scale - 1, width: 3, height: 3)))
        var pixel = [UInt8](repeating: 0, count: 4)
        pixel.withUnsafeMutableBytes { bytes in
            let context = CGContext(data: bytes.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                                    bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            context.draw(sample, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        XCTAssertGreaterThan(Int(pixel[0]) + Int(pixel[1]) + Int(pixel[2]), 30,
                             "The space between actions must contain the capsule, not the black terminal background")
        for control in [images, browser] {
            XCTAssertGreaterThanOrEqual(control.frame.width, 44)
            XCTAssertGreaterThanOrEqual(control.frame.height, 44)
            tapCenter(control, in: app)
            let done = app.buttons["Done"]
            XCTAssertTrue(done.waitForExistence(timeout: 5))
            done.tap()
            XCTAssertTrue(done.waitForNonExistence(timeout: 5))
        }
    }

    // Complements IMAGE-2.11 with actual touches and native scrolling, since
    // in-process UIKit traversal cannot inspect SwiftUI's scroll portals.
    func testShortClippedImagePaneKeepsBothActionsReachable() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--image-controls-fixture"]
        app.launch()
        defer { app.terminate() }
        let pane = app.otherElements["Image pane"]
        XCTAssertTrue(pane.waitForExistence(timeout: 5))
        XCTAssertEqual(pane.frame.width, 78, accuracy: 0.5)
        XCTAssertEqual(pane.frame.height, 78, accuracy: 0.5)
        // Retain the fixed pane's bounds independently of the changing nested
        // accessibility containers in the adaptive controls.
        let bounds = pane.frame
        let images = app.buttons["Images"]
        XCTAssertTrue(images.waitForExistence(timeout: 5))
        assertFullTarget(images, in: bounds)
        tapCenter(images, in: app)
        let done = app.buttons["Done"]
        XCTAssertTrue(done.waitForExistence(timeout: 5), "Images must open native Quick Look")
        done.tap()
        XCTAssertTrue(done.waitForNonExistence(timeout: 5))
        let scroll = app.scrollViews.firstMatch
        XCTAssertTrue(scroll.waitForExistence(timeout: 5))
        XCTAssertLessThanOrEqual(scroll.frame.height, 66.5)
        scroll.swipeUp()
        let browser = app.buttons["Browser"]
        XCTAssertTrue(browser.waitForExistence(timeout: 5))
        assertFullTarget(browser, in: bounds)
        tapCenter(browser, in: app)
        XCTAssertTrue(app.buttons["Open address"].waitForExistence(timeout: 5), "Browser must retain its independent action")
        XCTAssertTrue(done.waitForExistence(timeout: 5))
        done.tap()
    }

    private func assertFullTarget(_ control: XCUIElement, in bounds: CGRect) {
        XCTAssertGreaterThanOrEqual(control.frame.width, 43.99)
        XCTAssertGreaterThanOrEqual(control.frame.height, 43.99)
        XCTAssertTrue(bounds.insetBy(dx: -0.5, dy: -0.5).contains(control.frame))
        XCTAssertTrue(control.isHittable)
    }

    private func tapCenter(_ control: XCUIElement, in app: XCUIApplication) {
        app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: control.frame.midX, dy: control.frame.midY)).tap()
    }

    /// @spec CHROME-2.23: When the user taps the globe or its visible available-resource badge, the application shall invoke the same browser action.
    func testGlobeAndVisibleBadgeActivateTheSameControl() throws {
        for badge in [false, true] {
            let app = XCUIApplication()
            app.launchArguments = ["--browser-control-fixture"]
            app.launch()
            defer { app.terminate() }
            let browser = app.buttons["Browser"]
            XCTAssertTrue(browser.waitForExistence(timeout: 5))
            XCTAssertEqual(browser.value as? String, "1 available resources")
            let point: CGPoint
            if badge {
                // Use the displayed blue pixels, not an inferred button frame:
                // the badge extends into the label's top-right corner.
                point = try badgeCenter(in: app.screenshot().image, screen: app.frame, browser: browser.frame)
            } else {
                point = CGPoint(x: browser.frame.midX, y: browser.frame.midY)
            }
            app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: point.x, dy: point.y)).tap()
            XCTAssertTrue(app.staticTexts["Activated"].waitForExistence(timeout: 3), badge ? "Visible badge tap must activate Browser" : "Globe center tap must activate Browser")
        }
    }

    private func badgeCenter(in image: UIImage, screen: CGRect, browser: CGRect) throws -> CGPoint {
        let cg = try XCTUnwrap(image.cgImage)
        var pixels = [UInt8](repeating: 0, count: cg.width * cg.height * 4)
        try pixels.withUnsafeMutableBytes { bytes in
            let context = try XCTUnwrap(CGContext(data: bytes.baseAddress, width: cg.width, height: cg.height,
                bitsPerComponent: 8, bytesPerRow: cg.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
            context.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
        }
        var count = 0, xSum = 0, ySum = 0
        let region = browser.insetBy(dx: -12, dy: -12).intersection(screen)
        let minX = max(0, Int((region.minX - screen.minX) / screen.width * Double(cg.width)))
        let maxX = min(cg.width, Int(ceil((region.maxX - screen.minX) / screen.width * Double(cg.width))))
        let minY = max(0, Int((region.minY - screen.minY) / screen.height * Double(cg.height)))
        let maxY = min(cg.height, Int(ceil((region.maxY - screen.minY) / screen.height * Double(cg.height))))
        for y in minY..<maxY { for x in minX..<maxX {
            let index = (y * cg.width + x) * 4
            if Int(pixels[index + 2]) > Int(pixels[index]) + 40,
               Int(pixels[index + 2]) > Int(pixels[index + 1]) + 25 {
                count += 1; xSum += x; ySum += y
            }
        } }
        XCTAssertGreaterThan(count, 4, "The actual blue badge must be visible")
        guard count > 0 else { throw NSError(domain: "BrowserBadgeFixture", code: 1) }
        return CGPoint(x: screen.minX + Double(xSum) / Double(count * cg.width) * screen.width,
                       y: screen.minY + Double(ySum) / Double(count * cg.height) * screen.height)
    }
}

@MainActor
final class TerminalReadabilityInteractionTests: XCTestCase {
    func testNamedRowsWithKeyboardAndAfterPreview() throws {
        for rows in [2, 5, 0] { try replay(rows: rows) }
    }

    func testScrollbackRevealsEveryNamedRow() throws {
        try replay(rows: 40, scrollPasses: 4)
    }

    private func replay(rows: Int, scrollPasses: Int = 1) throws {
        let app = XCUIApplication()
        app.launchArguments = ["--readability-fixture", "--rows", String(rows)]
        app.launch()
        defer { app.terminate() }
        if !app.keyboards.firstMatch.waitForExistence(timeout: 2) {
            let keyboard = app.buttons["Show keyboard"]
            XCTAssertTrue(keyboard.waitForExistence(timeout: 10), app.debugDescription)
            keyboard.tap()
        }
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        // Host output arrives five seconds after mount.
        Thread.sleep(forTimeInterval: 6)
        capture(app, "rows-\(rows)-initial")
        for pass in 1...scrollPasses {
            drag(app, down: true)
            capture(app, "rows-\(rows)-scrolled-down-\(pass)")
        }
        for _ in 1...scrollPasses { drag(app, down: false) }
        capture(app, "rows-\(rows)-scrolled-up")
        let preview = app.buttons["Preview"]
        XCTAssertTrue(preview.waitForExistence(timeout: 5), app.debugDescription)
        preview.tap()
        let done = app.buttons["Done"]
        XCTAssertTrue(done.waitForExistence(timeout: 10), app.debugDescription)
        done.tap()
        XCTAssertTrue(done.waitForNonExistence(timeout: 5))
        if !app.keyboards.firstMatch.exists {
            let show = app.buttons["Show keyboard"]
            if show.exists { show.tap() }
            else {
                let terminal = app.textViews.firstMatch
                XCTAssertTrue(terminal.waitForExistence(timeout: 5), app.debugDescription)
                terminal.tap()
            }
        }
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5), "The post-preview replay requires the keyboard")
        capture(app, "rows-\(rows)-after-preview")
        for pass in 1...scrollPasses {
            drag(app, down: true)
            capture(app, "rows-\(rows)-after-preview-scroll-\(pass)")
        }
        if scrollPasses > 1 {
            for _ in 1...scrollPasses { drag(app, down: false) }
            capture(app, "rows-\(rows)-after-preview-return-to-bottom")
        }
    }

    private func drag(_ app: XCUIApplication, down: Bool) {
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.65, dy: down ? 0.23 : 0.43))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.65, dy: down ? 0.43 : 0.23))
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.1)
    }
    private func capture(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "readability-" + name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

@MainActor
final class WorktreeSidebarInteractionTests: XCTestCase {
    /// @spec IOS-13.40: While a mobile project is open, the application shall offer Add worktree above the pinned shelf and show the worktree list without row dividers or opaque section bands.
    func testProjectListChrome() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--worktree-delete-fixture"]
        app.launch()
        defer { app.terminate() }

        let feature = app.cells.containing(.button, identifier: "feature-wt").firstMatch
        XCTAssertTrue(feature.waitForExistence(timeout: 10), app.debugDescription)
        let add = app.buttons["Add worktree to graftty"]
        XCTAssertTrue(add.exists)
        XCTAssertLessThan(add.frame.midY, app.cells.firstMatch.frame.midY)

        let image = app.screenshot().image
        let x = feature.frame.midX
        let reference = try rgb(in: image, x: x, y: feature.frame.maxY - 3)
        for y in [feature.frame.maxY - 1 / image.scale, feature.frame.maxY, app.staticTexts["Recent"].firstMatch.frame.midY] {
            let pixel = try rgb(in: image, x: x, y: y)
            XCTAssertEqual(pixel.r, reference.r, accuracy: 3)
            XCTAssertEqual(pixel.g, reference.g, accuracy: 3)
            XCTAssertEqual(pixel.b, reference.b, accuracy: 3)
        }
    }

    /// @spec DIVERGE-1.7: While an ordinary iPad sidebar row outside Needs you has Git divergence or uncommitted changes, the application shall show the ahead, behind and dirty indicators at the trailing edge of its status line unless the row offers to remove a merged worktree.
    func testGitStatusOnWorktreeRows() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad)
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchArguments = ["--worktree-delete-fixture"]
        app.launch()
        defer { app.terminate() }

        let feature = app.cells.containing(.button, identifier: "feature-wt").firstMatch
        XCTAssertTrue(feature.waitForExistence(timeout: 10))
        let counts = feature.descendants(matching: .any).matching(
            NSPredicate(format: "label CONTAINS %@", "↑3+ ↓2")).firstMatch
        let gutter = try XCTUnwrap(counts.exists ? counts.frame : nil, "Expected Git status even without an activity message")
        let heading = feature.buttons["feature-wt"].frame
        XCTAssertGreaterThanOrEqual(gutter.minY, heading.maxY - 1)
        XCTAssertGreaterThan(gutter.minX, heading.midX)
        XCTAssertEqual(gutter.maxX, heading.maxX, accuracy: 2)
        let merged = app.cells.containing(.button, identifier: "Remove worktree merged-wt").firstMatch
        XCTAssertTrue(merged.exists)
        XCTAssertFalse(merged.descendants(matching: .any).matching(
            NSPredicate(format: "label CONTAINS %@", "↑9")).firstMatch.exists)
    }

    /// @spec IPAD-1.46: While the iPad sidebar displays unselected Recent rows, the application shall show the host's sidebar background through each row and its insets.
    func testWorktreeCellShowsSidebarTheme() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad)
        XCUIDevice.shared.orientation = .portrait

        let app = XCUIApplication()
        app.launchArguments = ["--worktree-delete-fixture"]
        app.launch()
        defer { app.terminate() }

        let cell = app.cells.containing(.button, identifier: "feature-wt").firstMatch
        XCTAssertTrue(cell.waitForExistence(timeout: 10), app.debugDescription)
        let recent = app.staticTexts["Recent"].firstMatch
        XCTAssertTrue(recent.exists)
        let screenshot = app.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = "Themed worktree sidebar"
        attachment.lifetime = .keepAlways
        add(attachment)
        // The fixture's blue sidebar distinguishes the theme from either system appearance.
        let reference = try rgb(in: screenshot.image, x: cell.frame.maxX - 20, y: recent.frame.midY)
        XCTAssertGreaterThan(Int(reference.b) - Int(reference.r), 50)
        let blocked = app.cells.containing(.button, identifier: "ci-watch").firstMatch
        XCTAssertTrue(blocked.exists)
        let frame = blocked.frame
        // The blocked row edges must both clear the five-point strip beside the dividers.
        for x in [frame.minX + 5, frame.maxX - 5] {
            for dy in stride(from: -6, through: 6, by: 2) {
                let pixel = try rgb(in: screenshot.image, x: x, y: frame.midY + CGFloat(dy))
                XCTAssertEqual(pixel.r, reference.r, accuracy: 2)
                XCTAssertEqual(pixel.g, reference.g, accuracy: 2)
                XCTAssertEqual(pixel.b, reference.b, accuracy: 2)
            }
        }
        for x in [cell.frame.minX + 2, cell.frame.maxX - 20] {
            let color = try rgb(in: screenshot.image, x: x, y: cell.frame.midY)
            XCTAssertEqual(color.r, reference.r, accuracy: 2)
            XCTAssertEqual(color.g, reference.g, accuracy: 2)
            XCTAssertEqual(color.b, reference.b, accuracy: 2)
        }
    }
}

@MainActor
final class WorktreeDeleteInteractionTests: XCTestCase {
    func testLongPressTargetsTheLinkedTileAndTapStillOpensIt() {
        if UIDevice.current.userInterfaceIdiom == .pad { XCUIDevice.shared.orientation = .landscapeLeft }
        defer { XCUIDevice.shared.orientation = .portrait }
        let app = XCUIApplication()
        app.launchArguments = ["--worktree-delete-fixture", "--waiting-pin"]
        app.launch()
        defer { app.terminate() }
        let tile = app.buttons["feature-wt, waiting for you"]
        XCTAssertTrue(tile.waitForExistence(timeout: 10), app.debugDescription)
        tile.press(forDuration: 1)
        let unpin = app.buttons["Unpin Worktree"]
        XCTAssertTrue(unpin.waitForExistence(timeout: 5), app.debugDescription)
        unpin.tap()
        // The fixture has no paired host. A pin request reports the failure and leaves the tile in place.
        let error = app.staticTexts["Couldn't update worktree pins on Studio. Reconnect and try again."]
        XCTAssertTrue(error.waitForExistence(timeout: 4))
        XCTAssertFalse(app.staticTexts["Worktree opened"].exists)
        tile.tap()
        let opened = app.staticTexts["Worktree opened"]
        XCTAssertTrue(opened.waitForExistence(timeout: 5))
        XCTAssertEqual(opened.value as? String, "/repo/feature-wt")
    }

    private func revealSwipeActions(on target: XCUIElement) {
        let start = target.coordinate(withNormalizedOffset: CGVector(dx: 0.65, dy: 0.5))
        let end = target.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: end)
    }

    /// @spec IOS-13.50: When the user swipes left on a waiting mobile worktree row and taps Clear, the application shall dismiss its current attention without opening, deleting, or unpinning the worktree.
    func testClearAttentionKeepsPinnedTile() {
        if UIDevice.current.userInterfaceIdiom == .pad { XCUIDevice.shared.orientation = .landscapeLeft }
        defer { XCUIDevice.shared.orientation = .portrait }
        let app = XCUIApplication()
        app.launchArguments = ["--worktree-delete-fixture", "--waiting-pin"]
        app.launch()
        defer { app.terminate() }
        XCTAssertTrue(app.buttons["feature-wt, waiting for you"].waitForExistence(timeout: 10))
        let row = app.cells.containing(.button, identifier: "Needs your input: Ship this?").firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10), app.debugDescription)
        revealSwipeActions(on: row)
        let clear = app.buttons["Clear attention"].firstMatch
        XCTAssertTrue(clear.waitForExistence(timeout: 4), app.debugDescription)
        XCTAssertTrue(app.buttons["Delete"].exists)
        clear.tap()
        XCTAssertTrue(row.waitForNonExistence(timeout: 4))
        XCTAssertTrue(app.buttons["feature-wt"].waitForExistence(timeout: 4))
        XCTAssertFalse(app.staticTexts["Worktree opened"].exists)
        XCTAssertFalse(app.staticTexts["Delete “feature-wt”?"].exists)
    }

    /// @spec IOS-13.37: When the user triggers worktree deletion or stale entry removal from a mobile row's trailing swipe action, the application shall keep the confirmation popover presented until the user confirms or cancels it.
    func testWorktreeDeleteConfirmationStaysPresented() throws {
        if UIDevice.current.userInterfaceIdiom == .pad {
            XCUIDevice.shared.orientation = .landscapeLeft
        }
        defer {
            if UIDevice.current.userInterfaceIdiom == .pad {
                XCUIDevice.shared.orientation = .portrait
            }
        }
        let app = XCUIApplication()
        app.launchArguments = ["--worktree-delete-fixture"]
        app.launch()
        defer { app.terminate() }

        func dismissConfirmation(_ dialogTitle: XCUIElement) {
            let cancel = app.buttons["Cancel"].firstMatch
            if cancel.exists {
                cancel.tap()
            } else {
                app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.85)).tap()
            }
            XCTAssertTrue(dialogTitle.waitForNonExistence(timeout: 3), "Failed to dismiss confirmation")
        }

        func revealSwipeAction(for name: String, button: String) -> XCUIElement {
            let cell = app.cells.containing(.button, identifier: name).firstMatch
            let target = cell.waitForExistence(timeout: 10) ? cell : app.buttons[name].firstMatch
            XCTAssertTrue(target.waitForExistence(timeout: 5), app.debugDescription)
            revealSwipeActions(on: target)
            let actionButton = app.buttons[button].firstMatch
            XCTAssertTrue(actionButton.waitForExistence(timeout: 5), app.debugDescription)
            return actionButton
        }

        let deleteTitle = app.staticTexts["Delete “feature-wt”?"].firstMatch
        let deleteMergedTitle = app.staticTexts["Delete “merged-wt”?"].firstMatch
        let dismissTitle = app.staticTexts["Dismiss Worktree?"].firstMatch

        // 1. Swipe Delete on non-merged row
        revealSwipeAction(for: "feature-wt", button: "Delete").tap()
        XCTAssertTrue(deleteTitle.waitForExistence(timeout: 5), "Swipe Delete confirmation never appeared\n\(app.debugDescription)")
        XCTAssertFalse(deleteTitle.waitForNonExistence(timeout: 1.0), "Swipe Delete confirmation disappeared\n\(app.debugDescription)")
        dismissConfirmation(deleteTitle)

        // 2. Trash button on merged row
        let trash = app.buttons["Remove worktree merged-wt"].firstMatch
        XCTAssertTrue(trash.waitForExistence(timeout: 5), app.debugDescription)
        trash.tap()
        XCTAssertTrue(deleteMergedTitle.waitForExistence(timeout: 5), "Trash button confirmation never appeared\n\(app.debugDescription)")
        XCTAssertFalse(deleteMergedTitle.waitForNonExistence(timeout: 1.0), "Trash button confirmation disappeared\n\(app.debugDescription)")
        dismissConfirmation(deleteMergedTitle)

        // 3. Swipe Delete on merged row
        revealSwipeAction(for: "merged-wt", button: "Delete").tap()
        XCTAssertTrue(deleteMergedTitle.waitForExistence(timeout: 5), "Merged swipe Delete confirmation never appeared\n\(app.debugDescription)")
        XCTAssertFalse(deleteMergedTitle.waitForNonExistence(timeout: 1.0), "Merged swipe Delete confirmation disappeared\n\(app.debugDescription)")
        dismissConfirmation(deleteMergedTitle)

        // 4. Swipe Dismiss on stale row
        revealSwipeAction(for: "stale-wt", button: "Dismiss").tap()
        XCTAssertTrue(dismissTitle.waitForExistence(timeout: 5), "Swipe Dismiss confirmation never appeared\n\(app.debugDescription)")
        XCTAssertFalse(dismissTitle.waitForNonExistence(timeout: 1.0), "Swipe Dismiss confirmation disappeared\n\(app.debugDescription)")
        dismissConfirmation(dismissTitle)
    }
}
