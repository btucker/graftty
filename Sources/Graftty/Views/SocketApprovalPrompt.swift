import AppKit
import LocalAuthentication
import LocalAuthenticationEmbeddedUI

/// Only a verified remote operation supplies a scope. Ordinary requests keep
/// using the system prompt, which has no way to add a checkbox.
struct SocketApprovalPrompt {
    enum Decision { case deny, once, remember }

    let reason: String
    var scope: String?
    var rememberByDefault = false

    @MainActor
    func makeAlert(context: LAContext, scope: String) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = "Approve remote operation?"
        alert.informativeText = "\(reason)\n\n\(scope)"
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "Remember until Graftty quits"
        alert.suppressionButton?.state = rememberByDefault ? .on : .off
        alert.addButton(withTitle: "Use System Dialog…")
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        if context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil) {
            let view = LAAuthenticationView(context: context, controlSize: .large)
            let hint = NSTextField(labelWithString: "Use Touch ID to approve")
            let row = NSStackView(views: [view, hint])
            row.alignment = .centerY
            row.setFrameSize(row.fittingSize)
            alert.accessoryView = row
        } else {
            alert.buttons.first?.title = "Continue…"
        }
        return alert
    }

    @MainActor
    func present() async -> Decision {
        let deadline = ContinuousClock.now + .seconds(60)
        guard let scope, let window = NSApp.mainWindow, window.isVisible,
              !window.isMiniaturized, window.attachedSheet == nil else {
            return await systemApproval(reason, deadline: deadline) ? .once : .deny
        }

        let context = LAContext()
        let alert = makeAlert(context: context, scope: scope)
        let sheet = alert.window
        let expiry = Task {
            try await Task.sleep(until: deadline, clock: .continuous)
            if sheet.sheetParent === window { window.endSheet(sheet, returnCode: .cancel) }
        }
        // Capture the choice at authentication time. A sheet response alone
        // must never authorize an operation.
        let authentication = Task { @MainActor () -> Decision in
            guard alert.accessoryView != nil, sheet.sheetParent === window else { return .deny }
            let success = try? await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
            guard !Task.isCancelled, sheet.sheetParent === window else { return .deny }
            let remember = alert.suppressionButton?.state == .on
            window.endSheet(sheet, returnCode: success == true ? .OK : .cancel)
            guard success == true else { return .deny }
            return remember ? .remember : .once
        }
        NSApp.activate()
        let response = await alert.beginSheetModal(for: window)
        expiry.cancel()
        authentication.cancel()
        context.invalidate()
        guard ContinuousClock.now < deadline else { return .deny }
        if response == .OK { return await authentication.value }
        guard response == .alertFirstButtonReturn else { return .deny }
        let remember = alert.suppressionButton?.state == .on
        let detail = remember ? "\(scope) \(reason)" : reason
        guard await systemApproval(detail, deadline: deadline) else { return .deny }
        return remember ? .remember : .once
    }

    @MainActor
    private func systemApproval(_ detail: String, deadline: ContinuousClock.Instant) async -> Bool {
        let context = LAContext()
        let expiry = Task {
            try await Task.sleep(until: deadline, clock: .continuous)
            context.invalidate()
        }
        defer { expiry.cancel(); context.invalidate() }
        let success = try? await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: detail)
        return success == true && ContinuousClock.now < deadline
    }
}
