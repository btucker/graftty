import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import GrafttyCommandUI
import GrafttyKit
import GrafttyProtocol
import SwiftUI

struct WebAccessSection: View {
    @StateObject private var settings = WebAccessSettings.shared
    @EnvironmentObject private var controller: WebServerController
    @State private var addresses: [WebAddress] = []
    @State private var invitation: BrowserInvitation?
    @State private var certificateError: String?

    private static let tailscaleAdminDNSURL = URL(string: "https://login.tailscale.com/admin/dns")!

    var body: some View {
        Section {
            Toggle("Enable web access", isOn: $settings.isEnabled)
            if settings.isEnabled {
                LabeledContent("Port") {
                    TextField("Port", value: $settings.port, format: WebPortFormat.noGrouping)
                        .labelsHidden().multilineTextAlignment(.trailing)
                        .font(.system(.body, design: .monospaced))
                        .textFieldStyle(.roundedBorder).frame(width: 80)
                }
                HStack {
                    Text("Listen on")
                    Spacer()
                    Button("Refresh", systemImage: "arrow.clockwise") {
                        refresh()
                        controller.refreshAddresses()
                    }
                }
                ForEach(addresses) { address in
                    Toggle(isOn: selection(address)) {
                        HStack {
                            Text(address.label)
                            Spacer()
                            Text(verbatim: address.id).font(.system(.callout, design: .monospaced))
                                .foregroundStyle(.secondary).textSelection(.enabled)
                        }
                    }.toggleStyle(.checkbox)
                    if let error = controller.localErrors[address.id] {
                        Text(error).font(.caption).foregroundStyle(.red)
                    }
                }
                if controller.status != .stopped { statusRow }
                if let certificateError { Text(certificateError).foregroundStyle(.red) }
                ForEach(controller.endpoints) { endpoint in
                    endpointRow(endpoint)
                }
                if let invitation {
                    InvitationView(dismiss: { self.invitation = nil }, invitation: invitation) { cancelInvitation() }
                }
            }
            BrowserRows(controller: controller)
        } header: {
            Text("Web Access")
        } footer: {
            if controller.endpoints.contains(where: { $0.rootDER != nil }) {
                Text("For LAN access, transfer the certificate directly from this Mac and trust it on the other device before pairing. Never continue past a browser certificate warning.")
            }
        }
        .onAppear { refresh() }
        .onDisappear { cancelInvitation() }
    }

    private func refresh() {
        addresses = WebAddress.available()
        for ip in (settings.selection ?? []).sorted() where !addresses.contains(where: { $0.id == ip }) {
            if let network = WebAddress.network(ip) {
                addresses.append(WebAddress(id: ip, label: "Unavailable", network: network))
            }
        }
    }

    private func selection(_ address: WebAddress) -> Binding<Bool> {
        Binding(get: {
            settings.selection?.contains(address.id) ?? (address.network == .tailscale)
        }, set: { enabled in
            cancelInvitation()
            var selected = settings.selection ?? Set(addresses.filter { $0.network == .tailscale }.map(\.id))
            if enabled { selected.insert(address.id) } else { selected.remove(address.id) }
            settings.selection = selected
        })
    }

    private func cancelInvitation() {
        invitation?.gate.cancelInvite()
        invitation = nil
    }

    private func endpointRow(_ endpoint: WebServerController.Endpoint) -> some View {
        HStack {
            if let url = URL(string: endpoint.id) {
                Link(endpoint.id, destination: url)
                    .font(.system(.callout, design: .monospaced)).lineLimit(1).truncationMode(.middle)
            }
            SettingsCopyButton(value: endpoint.id, helpText: "Copy URL", accessibilityText: "Copy URL")
            Spacer()
            if let root = endpoint.rootDER {
                Button("Certificate…") {
                    let panel = NSSavePanel()
                    panel.nameFieldStringValue = "Graftty LAN " + endpoint.host.replacingOccurrences(of: ":", with: "-") + ".cer"
                    panel.message = "Send this public certificate directly to your device. On iPhone or iPad, install the profile, then enable trust in Settings → General → About → Certificate Trust Settings."
                    guard panel.runModal() == .OK, let url = panel.url else { return }
                    do {
                        try root.write(to: url, options: .atomic)
                        certificateError = nil
                    } catch { certificateError = error.localizedDescription }
                }
                .help(endpoint.expiry.map { "Certificate expires " + $0.formatted(date: .abbreviated, time: .omitted) } ?? "")
            }
            Button("Pair Browser") {
                cancelInvitation()
                controller.visibility.noteInteraction()
                invitation = BrowserInvitation(gate: endpoint.approval, link: endpoint.invitationLink())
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

private struct BrowserInvitation {
    let gate: WebBrowserApproval
    let link: String
}

private struct InvitationView: View {
    let dismiss: () -> Void
    let invitation: BrowserInvitation
    let cancel: () -> Void

    var body: some View {
        HStack(spacing: 16) {
            if let image = qrCode {
                Image(decorative: image, scale: 1)
                    .resizable().interpolation(.none).frame(width: 168, height: 168)
                    .padding(16).background(.white)
            }
            VStack(alignment: .leading, spacing: 10) {
                Text("Pair a browser").font(.headline)
                Text("Scan the QR code or copy the private link. Keep Settings visible beside your browser on this Mac. Accept only if the numbers match.")
                HStack {
                    Text("One use · 2 minutes").foregroundStyle(.secondary)
                    SettingsCopyButton(value: invitation.link, helpText: "Copy invitation", accessibilityText: "Copy invitation")
                    Button("Cancel", action: cancel)
                }
            }
        }
        .task(id: invitation.link) {
            while invitation.gate.isInviting {
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            }
            if !Task.isCancelled { dismiss() }
        }
    }

    private var qrCode: CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(invitation.link.utf8)
        guard let image = filter.outputImage else { return nil }
        return CIContext().createCGImage(image, from: image.extent)
    }
}

struct BrowserApprovalSheet: View {
    let controller: WebServerController
    @ObservedObject var queue: PairingRequestQueue

    init(controller: WebServerController) {
        self.controller = controller
        queue = controller.requests
    }

    var body: some View {
        PairingVisibilityObserver(visibility: controller.visibility, isSelected: SettingsSelection.shared.tab == .advanced)
            .sheet(item: Binding(get: { queue.current }, set: { _ in })) { request in
                PairingRequestSheet(request: request, canAccept: { queue.canAccept(request.id) },
                                    onShown: { queue.noteShown(request.id) },
                                    onAccept: { queue.accept(request.id) },
                                    onDecline: { queue.decline(request.id) })
            }
    }
}

private struct BrowserRows: View {
    @ObservedObject var controller: WebServerController

    var body: some View {
        let browsers = controller.browserRegistry.paired
        if !browsers.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("Paired browsers").font(.headline)
                ForEach(browsers) { browser in
                    HStack {
                        Image(systemName: "globe")
                        VStack(alignment: .leading) {
                            Text(PairingRequestSheet.shownName(browser.name).isEmpty ? "Browser" : PairingRequestSheet.shownName(browser.name)).lineLimit(1)
                            if let key = try? RemoteIdentityPublicKey(rawRepresentation: browser.key) {
                                Text(browser.origin + " · " + SettingsFingerprintFormat.short(.init(of: key)))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        Button("Revoke", role: .destructive) { controller.forget(browser) }
                    }
                }
            }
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
        case .privateWeb: "Tailscale browser connected"
        case .lan: "LAN browser connected"
        case .both: "Tailscale and LAN browsers connected"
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
                BrowserRows(controller: controller)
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
