import GrafttyProtocol
import SwiftUI

/// Asks the person at this Mac whether a device may connect to it.
///
/// @spec REMOTE-34.9
/// While a pairing request is waiting, the Devices pane shall show the requesting device's name and its verification code with Accept and Decline.
struct PairingRequestSheet: View {
    let request: PairingRequest
    /// Accept stays off until the request has been on screen for a moment.
    let canAccept: () -> Bool
    let onAccept: () -> Void
    let onDecline: () -> Void

    struct Copy: Equatable {
        let title: String
        let detail: String
        let prompt: String
        let code: String
    }

    static func copy(for request: PairingRequest) -> Copy {
        Copy(
            title: "\u{201C}\(request.displayName)\u{201D} wants to connect to this Mac",
            detail: request.origin == .invite
                ? "\(request.kind.displayLabel) · using an invite from this Mac"
                : "\(request.kind.displayLabel) · found this Mac nearby",
            prompt: "Check that it shows the same code:",
            code: PairingVerificationCode.display(request.code)
        )
    }

    @State private var acceptEnabled = false

    var body: some View {
        let copy = Self.copy(for: request)
        VStack(alignment: .leading, spacing: 14) {
            Text(copy.title).font(.headline)
            Text(copy.detail).font(.callout).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 6) {
                Text(copy.prompt)
                Text(copy.code)
                    .font(.system(size: 30, weight: .semibold, design: .monospaced))
                    .textSelection(.enabled)
                    .accessibilityLabel("Verification code \(request.code.map(String.init).joined(separator: " "))")
            }
            Text("Accept only if you started this from that device. It will be able to open terminals on this Mac.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Decline", role: .cancel, action: onDecline)
                    .keyboardShortcut(.cancelAction)
                // No default-button shortcut: Return must never accept a device.
                Button("Accept", action: onAccept)
                    .disabled(!acceptEnabled)
            }
        }
        .padding(20)
        .frame(width: 420)
        .task(id: request.id) {
            acceptEnabled = false
            while !canAccept() {
                guard (try? await Task.sleep(for: .milliseconds(100))) != nil else { return }
            }
            acceptEnabled = true
        }
    }
}
