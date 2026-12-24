import AppKit
import LocalAuthentication
import LocalAuthenticationEmbeddedUI

/// Only an operation from a verified worktree supplies a scope. Ordinary requests keep
/// using the system prompt, which has no way to add a checkbox.
struct SocketApprovalPrompt {
    enum Decision { case deny, once, remember }
    static let remoteTitle = "Approve remote operation?"

    static let refusal = "Host approval required. The request was declined, or nobody approved it within 60 seconds. "
        + "Run the command again and approve the prompt on this Mac."
    /// For actions that a pane may take in its own worktree without asking.
    static let worktreeRefusal = refusal
        + " A command run in a Graftty pane needs no approval for that pane's own worktree. Other worktrees need it."

    let reason: String
    var scope: String?
    var rememberByDefault = false
    var computeTitle: String?
    var title = Self.remoteTitle

    static func compute(host: String, fingerprint: String, origin: String) -> Self {
        let name = String(host.prefix(80)).debugDescription
        return .init(reason: "This Mac is busy. Allow \(name) (\(fingerprint)) to help now and automatically during future busy periods?",
                     scope: "All panes in \(origin.debugDescription) can send working changes, including nonignored new files, and run programs there. Agents and sign-ins stay here. Revoke in Settings → Devices.",
                     computeTitle: "Use \(name) for extra compute?")
    }

    @MainActor
    func makeAlert(context: LAContext, scope: String) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = computeTitle ?? title
        alert.informativeText = "\(reason)\n\n\(scope)"
        alert.showsSuppressionButton = computeTitle == nil
        alert.suppressionButton?.title = "Remember until Graftty quits"
        alert.suppressionButton?.state = rememberByDefault ? .on : .off
        alert.addButton(withTitle: computeTitle == nil ? "Use System Dialog…" : "Allow Automatically…")
        alert.addButton(withTitle: computeTitle == nil ? "Cancel" : "Not Now").keyEquivalent = "\u{1b}"
        if context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil) {
            let view = LAAuthenticationView(context: context, controlSize: .large)
            let hint = NSTextField(labelWithString: "Use Touch ID to approve")
            let row = NSStackView(views: [view, hint])
            row.alignment = .centerY
            row.setFrameSize(row.fittingSize)
            alert.accessoryView = row
        } else if computeTitle == nil {
            alert.buttons.first?.title = "Continue…"
        }
        return alert
    }

    @MainActor
    func present() async -> Decision {
        let deadline = ContinuousClock.now + .seconds(60)
        guard let scope, let window = SheetAlert.readyHostWindow(), !window.isMiniaturized else {
            let request = computeTitle == nil ? reason : [reason, scope].compactMap { $0 }.joined(separator: " ")
            return await systemApproval(request, deadline: deadline) ? .once : .deny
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
            let success = try? await context.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, localizedReason: reason)
            guard !Task.isCancelled, sheet.sheetParent === window else { return .deny }
            let remember = alert.suppressionButton?.state == .on
            window.endSheet(sheet, returnCode: success == true ? .OK : .cancel)
            guard success == true else { return .deny }
            return remember ? .remember : .once
        }
        NSApp.activate()
        // macOS can refuse activation while another app is in use. Without a Dock bounce,
        // the sheet can expire behind that app before anyone sees it.
        let attention = NSApp.isActive ? nil : NSApp.requestUserAttention(.criticalRequest)
        let response = await alert.beginSheetModal(for: window)
        if let attention { NSApp.cancelUserAttentionRequest(attention) }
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
