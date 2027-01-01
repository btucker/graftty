import SwiftUI
import GrafttyCommandUI
import GrafttyKit
import GrafttyHostAgent

/// The Web Access `Section` of the Advanced pane.
struct WebAccessSection: View {
    @StateObject private var settings = WebAccessSettings.shared
    @EnvironmentObject private var controller: WebServerController

    @State private var publicPort = 8443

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
                if let local = controller.localApproval {
                    BrowserGrantRow(title: "Browser on this Mac", grant: local)
                }
            }
        } header: {
            Text("Web Access")
        } footer: {
            Text("Private HTTPS requires your Tailscale identity. A browser on this Mac also needs a one-time code because a local proxy can appear as you.")
                .foregroundStyle(.secondary)
                .font(.caption)
        }
        if case let .listening(_, port) = controller.status, let host = controller.serverHostname {
            Section {
                if let gateway = controller.gateway {
                    baseURLRow(url: WebURLComposer.baseURL(host: host, port: gateway.externalPort))
                    LabeledContent("Forward in Terminal") {
                        Text(verbatim: "tailscale funnel --tcp=\(gateway.externalPort) tcp://127.0.0.1:\(gateway.localPort)")
                            .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    }
                    BrowserGrantRow(title: "Temporary browser", grant: gateway.approval)
                    Text("Revoke access, then stop Funnel with Control-C and verify the route is gone before releasing this port, changing Web Access or quitting.")
                        .font(.caption)
                    Button("Funnel is stopped — release port") { controller.releaseGateway() }
                } else {
                    Picker("Public HTTPS port", selection: $publicPort) {
                        ForEach([443, 8443, 10000].filter { $0 != port }, id: \.self) { value in
                            Text(verbatim: String(value)).tag(value)
                        }
                    }
                    .onChange(of: port, initial: true) { _, value in
                        if publicPort == value { publicPort = value == 8443 ? 443 : 8443 }
                    }
                    .disabled(controller.startingGateway)
                    Button("Prepare temporary access…") {
                        Task { await controller.startGateway(port: publicPort) }
                    }.disabled(controller.startingGateway)
                    if controller.gatewayFailed {
                        Text("Could not open a local port. Try again.").foregroundStyle(.red)
                    }
                }
            } header: {
                Text("Temporary Web Access via Funnel")
            } footer: {
                Text("Opens a loopback HTTPS listener only. Use a dedicated, unused Funnel port. Anyone with the code can control your terminals for up to eight hours. Graftty never starts or stops Funnel.")
                    .font(.caption)
            }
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

private struct BrowserGrantRow: View {
    let title: String
    let grant: WebBrowserApproval

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            LabeledContent(title) {
                switch grant.status {
                case .off:
                    Button("Issue one-time code") { grant.issue() }
                case let .waiting(code, expires):
                    VStack(alignment: .trailing, spacing: 4) {
                        Text(verbatim: code).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                        expiry("Unused code", expires)
                    }
                case let .redeemed(expires):
                    expiry("Code used", expires)
                }
            }
        }
    }

    private func expiry(_ label: String, _ date: Date) -> some View {
        HStack {
            Text("\(label) · ends \(date.formatted(date: .abbreviated, time: .standard))").font(.caption)
            Button("Revoke", role: .destructive) { grant.revoke() }
        }
    }
}

struct WebActivityButton: View {
    @EnvironmentObject private var controller: WebServerController
    @Environment(\.openSettings) private var openSettings

    @State private var showingDetails = false
    let activity: WebServerController.Activity

    var body: some View {
        let description = switch activity {
        case .privateWeb: "Private Web connected"
        case .temporary: "Temporary Web connected"
        case .both: "Private and temporary Web connected"
        }
        Button { showingDetails.toggle() } label: {
            ViewThatFits(in: .horizontal) {
                Label("Web connected", systemImage: "globe").fixedSize()
                Image(systemName: "globe")
            }
            .foregroundStyle(activity == .privateWeb ? Color.green : Color.orange)
            .padding(.horizontal, 7).frame(height: 28)
            .modifier(WorkspaceControlGlass())
        }
        .buttonStyle(.plain)
        .popover(isPresented: $showingDetails, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 10) {
                Text(description).font(.headline)
                if activity != .privateWeb {
                    Button("Revoke temporary access", role: .destructive) {
                        showingDetails = false
                        controller.gateway?.approval.revoke()
                    }
                }
                Button("Web Access Settings…") {
                    showingDetails = false
                    SettingsSelection.shared.tab = .advanced
                    openSettings()
                }
            }
            .padding()
        }
        .help(description)
        .accessibilityLabel(description)
        .accessibilityIdentifier("header.web")
    }
}
