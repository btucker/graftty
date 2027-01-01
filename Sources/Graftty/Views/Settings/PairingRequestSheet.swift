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
    /// Called when the sheet reaches the screen, which starts the wait before Accept.
    var onShown: () -> Void = {}
    let onAccept: () -> Void
    let onDecline: () -> Void

    struct Copy: Equatable {
        let title: String
        let detail: String
        let prompt: String
        let code: String
    }

    /// The longest device name the sheet shows, in characters and in the
    /// scalars that make them up: one character can carry any number of
    /// combining marks, which draw over the lines around it.
    static let nameLimit = 40
    static let nameScalarLimit = 160

    /// The requesting device chooses its own name, so it is shown as one
    /// short line: it cannot add lines of its own text to the sheet or push
    /// the code and buttons out of view.
    static func shownName(_ name: String) -> String {
        let words = name.split { character in
            character.isWhitespace || character.unicodeScalars.contains {
                $0.properties.generalCategory == .control || $0.properties.isBidiControl
            }
        }
        let line = words.joined(separator: " ")
        var shown = String.UnicodeScalarView()
        shown.append(contentsOf: String(line.prefix(nameLimit)).unicodeScalars.prefix(nameScalarLimit))
        return shown.count == line.unicodeScalars.count ? line : String(shown) + "\u{2026}"
    }

    static func copy(for request: PairingRequest) -> Copy {
        let name = shownName(request.displayName)
        return Copy(
            title: name.isEmpty ? "A device wants to connect to this Mac"
                                : "\u{201C}\(name)\u{201D} wants to connect to this Mac",
            detail: request.origin == .browser ? "Web browser · invited by this Mac" : request.origin == .invite
                ? "\(request.kind.displayLabel) · using an invite from this Mac"
                : "\(request.kind.displayLabel) · found this Mac nearby",
            prompt: "Check that it shows the same code:",
            code: PairingVerificationCode.display(request.code)
        )
    }

    @State private var acceptEnabled = false

    var body: some View {
        let copy = Self.copy(for: request)
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 12) {
                if request.origin == .browser {
                    SettingsIconBadge(systemName: "globe", tint: .accentColor)
                } else {
                    SettingsIconBadge(deviceKind: request.kind, tint: .accentColor)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(copy.title)
                        .font(.headline)
                        .lineLimit(2)
                    Text(copy.detail)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                Text(copy.prompt)
                    .font(.callout)
                SettingsCodeWell(padding: 14) {
                    Text(copy.code)
                        .font(.system(size: 30, weight: .semibold, design: .monospaced))
                        .tracking(4)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .accessibilityLabel("Verification code \(request.code.map(String.init).joined(separator: " "))")
                }
            }

            Text("Accept only if you started this from that device. It will be able to open terminals on this Mac.")
                .font(.caption)
                .foregroundStyle(.secondary)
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
            onShown()
            acceptEnabled = false
            while !canAccept() {
                guard (try? await Task.sleep(for: .milliseconds(100))) != nil else { return }
            }
            acceptEnabled = true
        }
    }
}
