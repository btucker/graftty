import SwiftUI
import GrafttyKit
import GrafttyHostAgent

/// The Web Access `Section` of the Advanced pane.
struct WebAccessSection: View {
    @StateObject private var settings = WebAccessSettings.shared
    @EnvironmentObject private var controller: WebServerController

    private static let tailscaleAdminDNSURL = URL(string: "https://login.tailscale.com/admin/dns")!

    var body: some View {
        Section {
            Toggle("Enable web access", isOn: $settings.isEnabled)
            LabeledContent("Port") {
                TextField("Port", value: $settings.port, format: WebPortFormat.noGrouping)
                    .labelsHidden()
                    .multilineTextAlignment(.trailing)
                    .font(.system(.body, design: .monospaced))
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 80)
            }
            statusRow
            if case let .listening(_, port) = controller.status,
               let host = controller.serverHostname {
                baseURLRow(url: WebURLComposer.baseURL(host: host, port: port))
            }
        } header: {
            Text("Web Access")
        } footer: {
            Text("Serves HTTPS only. Binds to Tailscale IPs. Allows only your Tailscale identity.")
                .foregroundStyle(.secondary)
                .font(.caption)
        }
    }

    /// "Base URL  <link>  [copy]" — a clickable `Link` that opens in the
    /// default browser plus an `NSPasteboard` copy button. Falls back to
    /// plain selectable text if the string somehow isn't a parseable URL
    /// (shouldn't happen: WebURLComposer always emits a well-formed URL).
    /// WEB-1.12.
    @ViewBuilder private func baseURLRow(url: String) -> some View {
        LabeledContent("Base URL") {
            HStack(spacing: 8) {
                Group {
                    if let parsed = URL(string: url) {
                        Link(url, destination: parsed)
                    } else {
                        Text(url)
                    }
                }
                .font(.system(.callout, design: .monospaced))
                .textSelection(.enabled)
                .lineLimit(1)
                .truncationMode(.middle)
                SettingsCopyButton(
                    value: url,
                    helpText: "Copy URL",
                    accessibilityText: "Copy URL"
                )
            }
        }
    }

    @ViewBuilder private var statusRow: some View {
        LabeledContent("Status") {
            switch controller.status {
            case .stopped:
                SettingsStatusIndicator(color: .secondary, text: "Stopped", font: .callout)
            case .listening(let addrs, let port):
                // `verbatim:` because `Text("…\(port)")` goes through
                // LocalizedStringKey, which formats `Int` with the
                // locale's grouping separator (e.g., `12,345`). Format
                // each address with its port via `authority(...)` so
                // IPv6 gets bracketed and the port isn't ambiguously
                // floating off the last address (WEB-1.10).
                let joined = addrs
                    .map { WebURLComposer.authority(host: $0, port: port) }
                    .joined(separator: ", ")
                HStack(spacing: 6) {
                    Circle().fill(Color.green).frame(width: 7, height: 7)
                    Text(verbatim: "Listening on \(joined)")
                        .font(.system(.callout, design: .monospaced))
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
                        .multilineTextAlignment(.trailing)
                }
            case .tailscaleUnavailable:
                SettingsStatusIndicator(color: .orange, text: "Tailscale unavailable", font: .callout, textStyle: .orange)
            case .magicDNSDisabled:
                adminConsoleError("MagicDNS must be enabled on your tailnet.")
            case .httpsCertsNotEnabled:
                adminConsoleError("HTTPS certificates must be enabled on your tailnet.")
            case .provisioningCert:
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Provisioning certificate from Tailscale…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            case .certFetchFailed(let msg):
                VStack(alignment: .trailing, spacing: 2) {
                    Text("Could not fetch certificate: \(msg)")
                        .font(.callout)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.trailing)
                        .lineLimit(2)
                    Text("Graftty will retry automatically.")
                        .foregroundStyle(.secondary)
                        .font(.caption)
                }
            case .portUnavailable:
                SettingsStatusIndicator(color: .red, text: "Port in use", font: .callout, textStyle: .red)
            case .error(let msg):
                Text("Error: \(msg)")
                    .font(.callout)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.trailing)
                    .lineLimit(2)
            }
        }
    }

    @ViewBuilder private func adminConsoleError(_ message: String) -> some View {
        VStack(alignment: .trailing, spacing: 2) {
            SettingsStatusIndicator(color: .orange, text: message, font: .callout, textStyle: .orange)
            Link("Open Tailscale admin", destination: Self.tailscaleAdminDNSURL)
                .font(.caption)
        }
    }
}
