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
        XCTAssertTrue(app.staticTexts["Environment copies: 1"].exists)
    }

    // The fixture rejects configuration requests to Studio Mac, so any copy fails creation.
    func testCreatingOnMacDoesNotCopyFromAnotherHost() {
        let app = launch("--paired-macs")
        chooseHost("Studio Mac", in: app)
        enterName("no-copy", in: app)
        create(in: app)
        expectReceipt("Studio Mac | /studio/fieldnotes | no-copy | no-copy | new | none | default | none", in: app)
    }

    /// @spec REMOTE-13.103: When the user changes the destination host in mobile Add Worktree, the application shall discard the configuration source and skill overwrite choices made for the previous host.
    func testChangingHostForgetsConfigurationSource() {
        let app = launch("--paired-macs")
        chooseHost("Studio Mac", in: app)
        let source = picker("Configuration source", in: app)
        XCTAssertTrue(source.waitForExistence(timeout: 5), app.debugDescription)
        if !source.isHittable { app.swipeUp() }
        source.tap()
        app.buttons["Desk Mac"].tap()
        // The toggle appears only while a source is chosen.
        let overwrite = app.switches["Overwrite changed skills on Studio Mac"]
        XCTAssertTrue(overwrite.waitForExistence(timeout: 5), app.debugDescription)

        chooseHost("Desk Mac", in: app)
        chooseHost("Studio Mac", in: app)
        XCTAssertTrue(source.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertFalse(overwrite.exists, app.debugDescription)
        enterName("no-copy", in: app)
        create(in: app)
        expectReceipt("Studio Mac | /studio/fieldnotes | no-copy | no-copy | new | none | default | none", in: app)
    }

    func testInteractiveOriginCloneAcceptsKeyboardInput() {
        let app = launch("--empty-runner")
        chooseHost("Build runner · Set Up Project…", in: app)
        let source = picker("Source", in: app)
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

    /// @spec IOS-9.26: When a host refresh removes the chosen checkout or marks it offline in mobile Add Worktree, the application shall keep the selection and draft, disable Create while the checkout is unavailable, and use that checkout when it returns.
    func testHostSelectionSurvivesCheckoutRefresh() {
        checkHostRecovery("--refresh-studio")
    }

    func testCachedOfflineHostCannotCreate() {
        checkHostRecovery("--offline-studio")
    }

    private func checkHostRecovery(_ scenario: String) {
        let app = launch(scenario)
        enterName("studio-refresh", in: app)
        chooseHost("Studio Mac", in: app)

        let restore = app.buttons["Restore Studio Mac"]
        XCTAssertTrue(restore.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Create"].isEnabled, app.debugDescription)
        let picker = hostPicker(in: app)
        XCTAssertTrue(picker.label.contains("Studio Mac") || (picker.value as? String)?.contains("Studio Mac") == true, app.debugDescription)
        restore.tap()

        let createButton = app.buttons["Create"]
        XCTAssertTrue(createButton.wait(for: \.isEnabled, toEqual: true, timeout: 5))
        XCTAssertTrue(picker.label.contains("Studio Mac") || picker.value as? String == "Studio Mac", app.debugDescription)
        attach("Selected host after refresh", app: app)
        create(in: app)
        expectReceipt("Studio Mac | /studio/fieldnotes | studio-refresh | studio-refresh | new | none | default | none", in: app)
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

    /// @spec IOS-9.27: When the user pastes text and images into the mobile Add Worktree prompt, the application shall insert the text at the selection, preserve line breaks, and attach the images in order for the first agent turn.
    func testPasteIntoTaskAttachesImagesInOrder() {
        let app = launch("--prompt-paste")
        enterName("paste-test", in: app)
        let prompt = pasteIntoPrompt(in: app)
        XCTAssertTrue(app.buttons["Remove image 2"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.buttons["Remove Sketch.pdf"].exists, app.debugDescription)
        XCTAssertEqual(prompt.value as? String, "Compare\nthese")
        prompt.typeText(" screenshots")
        attach("Prompt with two screenshots and a file", app: app)
        create(in: app)
        expectReceipt("Desk Mac | /desk/fieldnotes | paste-test | paste-test | new | none | default | Compare\nthese screenshots | square | wide | Sketch.pdf sample", in: app)
    }

    func testDropFilesAndImagesIntoPrompt() {
        let app = launch("--prompt-drop")
        let prompt = app.textViews["What do you want to do?"]
        XCTAssertTrue(prompt.waitForExistence(timeout: 5))
        // Typing can move the sheet as the simulator switches keyboards.
        // Finish both coordinate-based drags before entering any text.
        for (source, removal) in [("Drag PDF", "Remove Sketch.pdf"), ("Drag image", "Remove image 1")] {
            let start = app.staticTexts[source].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            let end = prompt.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            start.press(forDuration: 1, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.7)
            XCTAssertTrue(app.buttons[removal].waitForExistence(timeout: 5), app.debugDescription)
        }
        XCTAssertEqual(prompt.value as? String ?? "", "")
        prompt.tap()
        prompt.typeText("Compare")
        enterName("drop", in: app)
        create(in: app)
        expectReceipt("Desk Mac | /desk/fieldnotes | drop | drop | new | none | default | Compare | wide | Sketch.pdf sample", in: app)
    }

    func testCommandVPastesMixedPrompt() {
        let app = launch("--prompt-paste")
        enterName("keyboard", in: app)
        let prompt = app.textViews["What do you want to do?"]
        if !prompt.isHittable { app.swipeDown() }
        prompt.tap()
        prompt.typeKey("v", modifierFlags: .command)
        XCTAssertTrue(app.buttons["Remove image 2"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.buttons["Remove Sketch.pdf"].exists)
        XCTAssertEqual(prompt.value as? String, "Compare\nthese")
        create(in: app)
        expectReceipt("Desk Mac | /desk/fieldnotes | keyboard | keyboard | new | none | default | Compare\nthese | square | wide | Sketch.pdf sample", in: app)
    }

    func testCommandVPastesDocumentInsteadOfItsThumbnail() {
        let app = launch("--prompt-paste", "--file-only", "--file-thumbnail")
        enterName("thumbnail", in: app)
        let prompt = app.textViews["What do you want to do?"]
        XCTAssertTrue(prompt.waitForExistence(timeout: 5))
        prompt.tap()
        prompt.typeKey("v", modifierFlags: .command)
        XCTAssertTrue(app.buttons["Remove Sketch.pdf"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertFalse(app.buttons["Remove image 1"].exists)
        create(in: app)
        expectReceipt("Desk Mac | /desk/fieldnotes | thumbnail | thumbnail | new | none | default | none | Sketch.pdf sample", in: app)
    }

    func testFileOnlyPasteCanBeRemoved() {
        let app = launch("--prompt-paste", "--file-only")
        let prompt = pasteIntoPrompt(in: app)
        let remove = app.buttons["Remove Sketch.pdf"]
        XCTAssertTrue(remove.waitForExistence(timeout: 5), app.debugDescription)
        if !remove.isHittable { app.swipeUp() }
        remove.tap()
        XCTAssertTrue(remove.waitForNonExistence(timeout: 5))
        XCTAssertEqual(prompt.value as? String ?? "", "")
    }

    func testPastedFileUsesDocumentInsteadOfClipboardLabel() {
        let app = launch("--prompt-paste", "--file-sidecar")
        enterName("document", in: app)
        _ = pasteIntoPrompt(in: app)
        XCTAssertTrue(app.buttons["Remove Sketch.pdf"].waitForExistence(timeout: 5), app.debugDescription)
        create(in: app)
        expectReceipt("Desk Mac | /desk/fieldnotes | document | document | new | none | default | none | Sketch.pdf sample", in: app)
    }

    func testFilePasteSurvivesHostSwitch() {
        let app = launch("--delayed-file")
        enterName("switch", in: app)
        let prompt = app.textViews["What do you want to do?"]
        if !prompt.isHittable { app.swipeDown() }
        prompt.tap()
        app.buttons["Start file transfer"].tap()
        let finish = app.buttons["Finish file transfer"]
        XCTAssertTrue(finish.waitForExistence(timeout: 5))
        ensureOptionsExpanded(in: app)
        chooseHost("Studio Mac", in: app)
        XCTAssertFalse(app.buttons["Create"].isEnabled)
        finish.tap()
        XCTAssertTrue(app.buttons["Create"].wait(for: \.isEnabled, toEqual: true, timeout: 5))
        create(in: app)
        expectReceipt("Studio Mac | /studio/fieldnotes | switch | switch | new | none | default | none | Sketch.pdf sample", in: app)
    }

    /// @spec IOS-9.28: When the mobile Add Worktree prompt contains images and files, the application shall show them in one horizontal row with a separate removal control for each attachment.
    func testPasteButtonUsesTheSameComposer() {
        let app = launch("--prompt-paste")
        let paste = app.buttons["Paste into prompt"]
        XCTAssertTrue(paste.waitForExistence(timeout: 5), app.debugDescription)
        if !paste.isHittable { app.swipeDown() }
        paste.tap()
        let removeFile = app.buttons["Remove Sketch.pdf"]
        XCTAssertTrue(removeFile.waitForExistence(timeout: 5), app.debugDescription)
        for index in 1...2 {
            let removeImage = app.buttons["Remove image \(index)"]
            XCTAssertTrue(removeImage.exists)
            XCTAssertEqual(removeImage.frame.midY, removeFile.frame.midY, accuracy: 2)
        }
        let prompt = app.textViews["What do you want to do?"]
        XCTAssertEqual(prompt.value as? String, "Compare\nthese")
        app.buttons["Remove image 1"].tap()
        XCTAssertTrue(app.buttons["Remove image 2"].waitForNonExistence(timeout: 5))
        XCTAssertTrue(removeFile.exists)
    }

    func testImageOnlyPaste() {
        let app = launch("--prompt-paste", "--image-only")
        let prompt = pasteIntoPrompt(in: app)
        XCTAssertTrue(app.buttons["Remove image 1"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertEqual(prompt.value as? String ?? "", "")
    }

    private func pasteIntoPrompt(in app: XCUIApplication) -> XCUIElement {
        let prompt = app.textViews["What do you want to do?"]
        XCTAssertTrue(prompt.waitForExistence(timeout: 5))
        if !prompt.isHittable { app.swipeDown() }
        prompt.tap()
        prompt.tap()
        let paste = app.descendants(matching: .any)["Paste"].firstMatch
        XCTAssertTrue(paste.waitForExistence(timeout: 5), app.debugDescription)
        paste.tap()
        return prompt
    }

    func testTaskReturnInsertsNewline() {
        let app = launch()
        enterName("task-test", in: app)
        let prompt = app.textViews["What do you want to do?"]
        if !prompt.isHittable { app.swipeDown() }
        prompt.tap()
        prompt.typeText("First line")
        app.keyboards.buttons["Return"].tap()
        prompt.typeText("Second line")
        XCTAssertEqual(prompt.value as? String, "First line\nSecond line")
        attach("Multiline task with keyboard still open", app: app)
        create(in: app)
        expectReceipt("Desk Mac | /desk/fieldnotes | task-test | task-test | new | none | default | First line\nSecond line", in: app)
    }

    /// @spec IOS-9.29: When the user selects a non-default agent in mobile Add Worktree, the application shall keep that explicit provider across repository loads, parent refreshes, form edits, and submission without changing the host's default preference, and shall submit the default path when no override is chosen.
    func testNonDefaultAgentSticksAndDefaultRemainsUnchanged() {
        // 1. Explicit non-default override before repository load finishes, across load completion,
        // provider switch (Antigravity -> Shell only -> Claude), parent refresh, prompt edits, and submission.
        let app = launch("--default-codex", "--slow-repos", "--live-refresh")
        let finishLoad = app.buttons["Finish repo load"].firstMatch
        XCTAssertTrue(finishLoad.waitForExistence(timeout: 5), app.debugDescription)
        let provider = app.buttons["agent.provider"].firstMatch
        XCTAssertTrue(provider.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertEqual(provider.value as? String, "Default agent", app.debugDescription)

        chooseAgent("Antigravity", in: app)
        XCTAssertEqual(provider.value as? String, "Antigravity", app.debugDescription)

        finishLoad.tap()
        let createButton = app.buttons["Create"]
        XCTAssertTrue(createButton.wait(for: \.isEnabled, toEqual: true, timeout: 5))
        XCTAssertEqual(provider.value as? String, "Antigravity", "Explicit Antigravity choice did not survive repo load:\n\(app.debugDescription)")

        chooseAgent("Shell only", in: app)
        XCTAssertEqual(provider.value as? String, "Shell only", app.debugDescription)

        chooseAgent("Claude", in: app)
        XCTAssertEqual(provider.value as? String, "Claude", app.debugDescription)

        app.buttons["Refresh parent"].tap()
        XCTAssertEqual(provider.value as? String, "Claude", "Explicit Claude choice did not survive parent refresh:\n\(app.debugDescription)")

        let prompt = app.textViews["What do you want to do?"].firstMatch
        XCTAssertTrue(prompt.waitForExistence(timeout: 5))
        prompt.tap()
        prompt.typeText("Check agent override")
        enterName("explicit-claude", in: app)
        dismissEditing(in: app)
        XCTAssertEqual(provider.value as? String, "Claude", "Explicit Claude choice did not survive form edits:\n\(app.debugDescription)")
        create(in: app)
        expectReceipt("Desk Mac | /desk/fieldnotes | explicit-claude | explicit-claude | new | none | claude | Check agent override", in: app)

        // 2. Default path (no override) on a fresh sheet in the same session: confirms the prior
        // override did not alter the host default and submits the default path.
        app.buttons["Add Worktree"].tap()
        XCTAssertTrue(finishLoad.waitForExistence(timeout: 5), app.debugDescription)
        finishLoad.tap()
        XCTAssertTrue(createButton.wait(for: \.isEnabled, toEqual: true, timeout: 5), app.debugDescription)
        XCTAssertEqual(provider.value as? String, "Codex (default)", app.debugDescription)
        enterName("default-agent", in: app)
        dismissEditing(in: app)
        XCTAssertEqual(provider.value as? String, "Codex (default)", app.debugDescription)
        create(in: app)
        expectReceipt("Desk Mac | /desk/fieldnotes | default-agent | default-agent | new | none | default | none", in: app, count: 2)
        app.terminate()

        // 3. Host-preselected agent (no default on Desk Mac): tapping it explicitly confirms it
        // so switching to Studio Mac (default Claude) keeps Codex.
        let confirmedApp = launch("--no-default-installed")
        let confirmedProvider = confirmedApp.buttons["agent.provider"].firstMatch
        XCTAssertTrue(confirmedProvider.waitForExistence(timeout: 5), confirmedApp.debugDescription)
        XCTAssertTrue(confirmedApp.buttons["Create"].wait(for: \.isEnabled, toEqual: true, timeout: 5), confirmedApp.debugDescription)
        XCTAssertEqual(confirmedProvider.value as? String, "Codex", confirmedApp.debugDescription)
        chooseAgent("Codex", in: confirmedApp)
        chooseHost("Studio Mac", in: confirmedApp)
        XCTAssertEqual(confirmedProvider.value as? String, "Codex", "Confirmed Codex choice did not survive host switch:\n\(confirmedApp.debugDescription)")
        enterName("confirmed-codex", in: confirmedApp)
        dismissEditing(in: confirmedApp)
        create(in: confirmedApp)
        expectReceipt("Studio Mac | /studio/fieldnotes | confirmed-codex | confirmed-codex | new | none | codex | none", in: confirmedApp)
        confirmedApp.terminate()
    }

    private func launch(_ arguments: String...) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--form-trial", "--reset-form-trial-host"] + arguments
        app.launch()
        return app
    }

    private func ensureOptionsExpanded(in app: XCUIApplication) {
        let nameField = app.textFields["Automatic if blank"]
        if nameField.exists { return }
        let toggle = app.buttons["Worktree options"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 5), "Worktree options should be available")
        if !toggle.isHittable { app.swipeUp() }
        toggle.tap()
        XCTAssertTrue(nameField.waitForExistence(timeout: 5), "Worktree options should expand draft fields")
    }

    private func hostPicker(in app: XCUIApplication) -> XCUIElement { picker("Host", in: app) }

    private func picker(_ title: String, in app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label == %@ OR label BEGINSWITH %@", title, title + ",")).firstMatch
    }

    private func chooseHost(_ host: String, in app: XCUIApplication) {
        ensureOptionsExpanded(in: app)
        let picker = hostPicker(in: app)
        XCTAssertTrue(picker.waitForExistence(timeout: 5), "Host picker should be available")
        if !picker.isHittable { app.swipeUp() }
        picker.tap()
        app.buttons[host].tap()
    }

    private func enterName(_ name: String, in app: XCUIApplication) {
        ensureOptionsExpanded(in: app)
        let field = app.textFields["Automatic if blank"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        if !field.isHittable { app.swipeUp() }
        field.tap()
        field.typeText(name)
    }

    private func enterBranch(_ branch: String, in app: XCUIApplication) {
        ensureOptionsExpanded(in: app)
        let field = app.textFields["existing-branch-name"]
        if !field.isHittable { app.swipeUp() }
        field.tap()
        field.typeText(branch)
    }

    private func chooseExistingBranch(in app: XCUIApplication) {
        ensureOptionsExpanded(in: app)
        let mode = app.buttons["Existing branch"]
        XCTAssertTrue(mode.waitForExistence(timeout: 5))
        if !mode.isHittable { app.swipeUp() }
        mode.tap()
    }

    private func expectDraft(name: String, branch: String, in app: XCUIApplication) {
        ensureOptionsExpanded(in: app)
        let nameField = app.textFields["Automatic if blank"]
        XCTAssertTrue(nameField.waitForExistence(timeout: 5))
        XCTAssertEqual(nameField.value as? String, name)
        XCTAssertEqual(app.textFields["existing-branch-name"].value as? String, branch)
    }

    private func chooseClaude(in app: XCUIApplication) {
        chooseAgent("Claude", in: app)
    }

    private func chooseAgent(_ title: String, in app: XCUIApplication) {
        let picker = app.buttons["agent.provider"].firstMatch
        XCTAssertTrue(picker.waitForExistence(timeout: 5), app.debugDescription)
        if !picker.isHittable { app.swipeDown() }
        picker.tap()
        let option = app.buttons[title].firstMatch
        XCTAssertTrue(option.waitForExistence(timeout: 5), "Agent menu did not show \(title):\n\(app.debugDescription)")
        option.tap()
    }

    private func dismissEditing(in app: XCUIApplication) {
        let keyboard = app.keyboards.firstMatch
        if keyboard.exists {
            let done = keyboard.buttons["Done"]
            if done.exists && done.isHittable {
                done.tap()
                XCTAssertTrue(keyboard.waitForNonExistence(timeout: 5))
            } else {
                // On iPad simulators the software keyboard's Done key can sit off-screen;
                // submit Return on the focused TextField to trigger the same onSubmit handler.
                app.typeText("\n")
            }
        }
        XCTAssertTrue(app.buttons["Create"].wait(for: \.isHittable, toEqual: true, timeout: 5), "Finishing edits should leave Create reachable")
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

    private func expectReceipt(_ summary: String, in app: XCUIApplication, count expectedCount: Int = 1) {
        let count = app.staticTexts["Requests: \(expectedCount)"]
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
