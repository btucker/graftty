import AppKit
import LocalAuthentication
import LocalAuthenticationEmbeddedUI

/// Only an operation from a verified worktree supplies a scope. Ordinary requests keep
/// using the system prompt, which has no way to add a checkbox.
struct SocketApprovalPrompt {
    enum Decision {
        case deny, once, remember
        /// Nobody chose. The prompt expired, was closed from elsewhere, or could not be shown.
        case unanswered

        var isApproval: Bool { self == .once || self == .remember }
    }

    static let timeout = Duration.seconds(60)
    static let remoteTitle = "Approve remote operation?"

    static let refusal = "Host approval required. The request was declined, or nobody approved it within 60 seconds. "
        + "Run the command again and approve the prompt on this Mac."
    /// For actions that a pane may take in its own worktree without asking.
    static let worktreeRefusal = refusal + worktreeHint
    static let openCardRefusal = "Host approval required. Nobody has approved the request yet, but it is still open on the user's "
        + "iPhone or iPad. Run the same command again within 15 minutes. It goes through once they approve it."
    static let worktreeHint = " A command run in a Graftty pane needs no approval for that pane's own worktree. Other worktrees need it."

    /// Long text is shortened to fit the Mac's dialogs.
    let reason: String
    var wholeReason: String?
    var scope: String?
    var rememberByDefault = false
    var computeTitle: String?
    var title = Self.remoteTitle

    var offersRemember: Bool { scope != nil && computeTitle == nil }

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
        let deadline = ContinuousClock.now + Self.timeout
        guard let scope, let window = SheetAlert.readyHostWindow(), !window.isMiniaturized else {
            let request = computeTitle == nil ? reason : [reason, scope].compactMap { $0 }.joined(separator: " ")
            return await systemApproval(request, deadline: deadline)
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
            guard alert.accessoryView != nil, sheet.sheetParent === window else { return .unanswered }
            let decision = await Self.authenticate(context, .deviceOwnerAuthenticationWithBiometrics, reason: reason)
            guard !Task.isCancelled, sheet.sheetParent === window else { return .unanswered }
            let remember = alert.suppressionButton?.state == .on
            window.endSheet(sheet, returnCode: decision.isApproval ? .OK : .cancel)
            return decision == .once && remember ? .remember : decision
        }
        NSApp.activate()
        // macOS can refuse activation while another app is in use. Without a Dock bounce,
        // the sheet can expire behind that app before anyone sees it.
        let attention = NSApp.isActive ? nil : NSApp.requestUserAttention(.criticalRequest)
        let response = await withTaskCancellationHandler {
            await alert.beginSheetModal(for: window)
        } onCancel: {
            Task { @MainActor in
                if sheet.sheetParent === window { window.endSheet(sheet, returnCode: .cancel) }
            }
        }
        if let attention { NSApp.cancelUserAttentionRequest(attention) }
        expiry.cancel()
        authentication.cancel()
        context.invalidate()
        guard ContinuousClock.now < deadline, !Task.isCancelled else { return .unanswered }
        if response == .OK || response == .cancel { return await authentication.value }
        guard response == .alertFirstButtonReturn else { return .deny }
        let remember = alert.suppressionButton?.state == .on
        let detail = remember ? "\(scope) \(reason)" : reason
        let decision = await systemApproval(detail, deadline: deadline)
        return decision == .once && remember ? .remember : decision
    }

    @MainActor
    private func systemApproval(_ detail: String, deadline: ContinuousClock.Instant) async -> Decision {
        let context = LAContext()
        let expiry = Task {
            try await Task.sleep(until: deadline, clock: .continuous)
            context.invalidate()
        }
        defer { expiry.cancel(); context.invalidate() }
        let decision = await withTaskCancellationHandler {
            await Self.authenticate(context, .deviceOwnerAuthentication, reason: detail)
        } onCancel: {
            Task { @MainActor in context.invalidate() }
        }
        return ContinuousClock.now < deadline && !Task.isCancelled ? decision : .unanswered
    }

    /// Only the user cancelling is a refusal. A locked Mac also fails here, and the phone can still answer.
    @MainActor
    private static func authenticate(_ context: LAContext, _ policy: LAPolicy, reason: String) async -> Decision {
        do {
            return try await context.evaluatePolicy(policy, localizedReason: reason) ? .once : .unanswered
        } catch {
            return (error as? LAError)?.code == .userCancel ? .deny : .unanswered
        }
    }
}
