import XCTest

@MainActor
final class AddWorktreeInteractionTests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    /// @spec IOS-9.20: When the selected host for a mobile Add Worktree project fails to load its repositories, the application shall offer Retry for that host and keep host selection available when the project has multiple hosts.
    func testSwitchFromRememberedHostError() {
        let app = launch()
        chooseHost("Studio Mac", in: app)
        enterName("studio-seed", in: app)
        create(in: app)
        expectReceipt("Studio Mac | /studio/fieldnotes | studio-seed | studio-seed | new | none | default | none", in: app)

        app.terminate()
        app.launchArguments = ["--form-trial", "--studio-unavailable"]
        app.launch()
        XCTAssertTrue(app.staticTexts["Couldn't reach Studio Mac."].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Retry"].isHittable)
        attach("Remembered Studio load error", app: app)

        chooseHost("Desk Mac", in: app)
        enterName("docs-pass", in: app)
        attach("Desk ready to create", app: app)
        create(in: app)
        expectReceipt("Desk Mac | /desk/fieldnotes | docs-pass | docs-pass | new | none | default | none", in: app)
    }

    /// @spec IOS-9.25: When a user chooses a paired host that lacks the project in Add Worktree, the application shall preserve the draft on cancellation and use the confirmed checkout and selected agent for creation.
    func testFirstWorktreeOnRunner() {
        let app = launch("--empty-runner")
        enterName("first-worktree", in: app)
        finishEditing(in: app)
        let host = "Build runner · Set Up Project…"
        chooseHost(host, in: app)
        let confirm = app.buttons["Set Up Project"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        app.buttons["Cancel"].firstMatch.tap()
        XCTAssertEqual(app.textFields["Automatic if blank"].value as? String, "first-worktree")
        chooseHost(host, in: app)
        let agent = app.switches["Claude"]
        agent.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
        XCTAssertEqual(agent.value as? String, "1")
        confirm.tap()
        XCTAssertTrue(confirm.waitForNonExistence(timeout: 5), app.debugDescription)
        create(in: app)
        expectReceipt("Build runner | /runner/fieldnotes | first-worktree | first-worktree | new | none | claude | none", in: app)
        XCTAssertTrue(app.staticTexts["Setups: 1"].exists)
    }

    func testInteractiveOriginCloneAcceptsKeyboardInput() {
        let app = launch("--empty-runner")
        chooseHost("Build runner · Set Up Project…", in: app)
        let source = app.buttons.matching(NSPredicate(format: "label == %@ OR label BEGINSWITH %@", "Source", "Source,")).firstMatch
        source.tap()
        app.buttons["Clone from origin"].tap()
        app.buttons["Set Up Project"].tap()
        let terminal = app.descendants(matching: .any)["project-setup-terminal"].firstMatch
        XCTAssertTrue(terminal.waitForExistence(timeout: 10), app.debugDescription)
        terminal.tap()
        app.typeText("fixture-user\n")
        XCTAssertTrue(terminal.waitForNonExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(app.textFields["Automatic if blank"].isHittable)
    }

    func testFirstCheckoutMigration() {
        let app = launch("--empty-runner", "--migration")
        chooseHost("Build runner · Set Up Project…", in: app)
        app.switches["Claude"].coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
        let origin = app.textFields["Git origin (HTTPS or SSH)"]
        origin.tap()
        origin.typeText("git@fixture.invalid:fieldnotes.git")
        app.buttons["Move a worktree with its conversations…"].tap()
        let move = app.buttons["Move and Resume"]
        XCTAssertTrue(move.waitForExistence(timeout: 5))
        move.tap()
        XCTAssertTrue(app.staticTexts["This Antigravity history cannot be resumed."].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.buttons["Retry Migration"].waitForExistence(timeout: 5))
        app.buttons["Open Worktree"].tap()
        XCTAssertTrue(app.staticTexts["Opened Build runner /runner/worktrees/trail"].waitForExistence(timeout: 5), app.debugDescription)
    }

    /// @spec IOS-9.24: When a paired host cannot recognize project setup, the application shall tell the user to update Graftty on that host.
    func testOldRunnerExplainsSetupUpdate() {
        let app = launch("--empty-runner", "--old-runner")
        chooseHost("Build runner · Set Up Project…", in: app)
        app.buttons["Set Up Project"].tap()
        XCTAssertTrue(app.staticTexts["Update Graftty on the destination host to copy committed history."].waitForExistence(timeout: 5))
    }

    func testSingleHostCanRetryAfterItRecovers() {
        let app = launch("--studio-only", "--studio-recovers")
        XCTAssertTrue(app.staticTexts["Couldn't reach Studio Mac."].waitForExistence(timeout: 5))
        XCTAssertFalse(hostPicker(in: app).exists)
        attach("Single host load error", app: app)
        app.buttons["Retry"].tap()
        enterName("recovered", in: app)
        create(in: app)
        expectReceipt("Studio Mac | /studio/fieldnotes | recovered | recovered | new | none | default | none", in: app)
    }

    /// @spec IOS-9.21: When the user switches hosts in mobile Add Worktree, the application shall preserve the draft, use the selected host's repository and branch source, and ignore superseded repository load results.
    func testDraftSurvivesSwitchAndLateFailure() {
        let app = launch("--studio-late-error")
        chooseExistingBranch(in: app)
        enterName("switch-test", in: app)
        enterBranch("receipt-format", in: app)
        finishEditing(in: app)
        chooseClaude(in: app)

        chooseHost("Studio Mac", in: app)
        chooseHost("Desk Mac", in: app)
        expectDraft(name: "switch-test", branch: "receipt-format", in: app)
        XCTAssertFalse(app.staticTexts["Couldn't reach Studio Mac."].exists)
        create(in: app)
        expectReceipt(
            "Desk Mac | /desk/fieldnotes | switch-test | receipt-format | existing | remote_only | claude | none | Late Studio failures at Create: 1",
            in: app
        )
    }

    func testDraftSurvivesHostWithoutAdvertisedBranch() {
        let app = launch()
        chooseExistingBranch(in: app)
        enterName("switch-test", in: app)
        enterBranch("receipt-format", in: app)
        finishEditing(in: app)

        chooseHost("Studio Mac", in: app)
        expectDraft(name: "switch-test", branch: "receipt-format", in: app)
        create(in: app)
        expectReceipt("Studio Mac | /studio/fieldnotes | switch-test | receipt-format | existing | automatic | default | none", in: app)
    }

    /// @spec IOS-9.10: When the user presses Return in a mobile Add Worktree name or branch field, the application shall finish editing and keep the draft open for Create. Return in the optional task description shall insert a newline.
    func testKeyboardDoneLeavesDraftOpenForCreate() {
        let app = launch()
        chooseExistingBranch(in: app)
        enterName("fieldnotes-summary", in: app)
        XCTAssertFalse(app.buttons["Create"].isEnabled)
        enterBranch("receipt-format", in: app)
        attach("Existing branch before Done", app: app)
        finishEditing(in: app)
        attach("Branch Done with draft still open", app: app)

        chooseClaude(in: app)
        attach("Claude selected before Create", app: app)
        create(in: app)
        expectReceipt("Desk Mac | /desk/fieldnotes | fieldnotes-summary | receipt-format | existing | remote_only | claude | none", in: app)
    }

    func testWorktreeNameDoneLeavesDraftOpen() {
        let app = launch()
        enterName("docs-pass", in: app)
        attach("Worktree name before Done", app: app)
        finishEditing(in: app)
        XCTAssertEqual(app.textFields["Automatic if blank"].value as? String, "docs-pass")
        XCTAssertEqual(app.textFields["feature-xyz"].value as? String, "docs-pass")
    }

    func testTaskReturnInsertsNewline() {
        let app = launch()
        enterName("task-test", in: app)
        let prompt = app.textViews["What do you want to do?"]
        if !prompt.isHittable { app.swipeUp() }
        prompt.tap()
        prompt.typeText("First line")
        app.keyboards.buttons["Return"].tap()
        prompt.typeText("Second line")
        XCTAssertEqual(prompt.value as? String, "First line\nSecond line")
        attach("Multiline task with keyboard still open", app: app)
        create(in: app)
        expectReceipt("Desk Mac | /desk/fieldnotes | task-test | task-test | new | none | default | First line\nSecond line", in: app)
    }

    private func launch(_ arguments: String...) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--form-trial", "--reset-form-trial-host"] + arguments
        app.launch()
        return app
    }

    private func hostPicker(in app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label == %@ OR label BEGINSWITH %@", "Host", "Host,")).firstMatch
    }

    private func chooseHost(_ host: String, in app: XCUIApplication) {
        let picker = hostPicker(in: app)
        XCTAssertTrue(picker.waitForExistence(timeout: 5), "Host picker should be available")
        picker.tap()
        app.buttons[host].tap()
    }

    private func enterName(_ name: String, in app: XCUIApplication) {
        let field = app.textFields["Automatic if blank"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText(name)
    }

    private func enterBranch(_ branch: String, in app: XCUIApplication) {
        let field = app.textFields["existing-branch-name"]
        field.tap()
        field.typeText(branch)
    }

    private func chooseExistingBranch(in app: XCUIApplication) {
        let mode = app.buttons["Existing branch"]
        XCTAssertTrue(mode.waitForExistence(timeout: 5))
        mode.tap()
    }

    private func expectDraft(name: String, branch: String, in app: XCUIApplication) {
        let nameField = app.textFields["Automatic if blank"]
        XCTAssertTrue(nameField.waitForExistence(timeout: 5))
        XCTAssertEqual(nameField.value as? String, name)
        XCTAssertEqual(app.textFields["existing-branch-name"].value as? String, branch)
    }

    private func chooseClaude(in app: XCUIApplication) {
        let picker = app.buttons.matching(NSPredicate(format: "label == %@ OR label BEGINSWITH %@", "Agent", "Agent,")).firstMatch
        if !picker.isHittable { app.swipeUp() }
        picker.tap()
        app.buttons["Claude"].tap()
    }

    private func finishEditing(in app: XCUIApplication) {
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
        keyboard.buttons["Done"].tap()
        XCTAssertTrue(keyboard.waitForNonExistence(timeout: 5))
        attach("After tapping keyboard Done", app: app)
        XCTAssertTrue(app.buttons["Create"].isHittable, "Done should leave the form open")
    }

    private func create(in app: XCUIApplication) {
        app.buttons["Create"].tap()
    }

    private func expectReceipt(_ summary: String, in app: XCUIApplication) {
        let count = app.staticTexts["Requests: 1"]
        let received = app.staticTexts.matching(NSPredicate(format: "label == %@", summary)).firstMatch
        XCTAssertTrue(count.waitForExistence(timeout: 5))
        XCTAssertTrue(received.exists, app.debugDescription)
        let receipt = XCTAttachment(string: count.label + "\n" + received.label)
        receipt.name = "Creation request"
        receipt.lifetime = .keepAlways
        add(receipt)
        attach("One creation request", app: app)
    }

    private func attach(_ name: String, app: XCUIApplication) {
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = name
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }
}
