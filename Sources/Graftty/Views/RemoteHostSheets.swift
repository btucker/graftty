import SwiftUI
import GrafttyKit
import GrafttyProtocol
import GrafttyRemoteClient

/// Owns the presentation state for the Add Remote Mac, Linux runner setup and
/// Update Runner sheets so the main window and the Settings window can present
/// the same sheets.
@MainActor
final class RemoteHostSheetController: ObservableObject {
    /// One presentation of the Linux runner setup sheet. The wrapper keeps
    /// `LinuxHostTrustRequest`'s Codable shape untouched.
    struct LinuxSetupPresentation: Identifiable {
        let id = UUID()
        let client: LinuxHostTrustRequest
    }

    @Published var isShowingAddRemoteMac = false
    /// Non-nil swaps the Add Remote Host sheet's content for Linux runner setup.
    @Published var linuxSetup: LinuxSetupPresentation?
    @Published var pendingMaintenance: LinuxHostMaintenanceRequest?
    /// Shown as an alert by `remoteHostSheets` when runner setup could not be prepared.
    @Published var setupError: String?

    private let model: RemoteMacsModel
    private let makeSetupClient: @MainActor () throws -> LinuxHostTrustRequest

    init(model: RemoteMacsModel,
         makeSetupClient: @escaping @MainActor () throws -> LinuxHostTrustRequest = RemoteHostSheetController.defaultSetupClient) {
        self.model = model
        self.makeSetupClient = makeSetupClient
    }

    static func defaultSetupClient() throws -> LinuxHostTrustRequest {
        let store = ClientIdentityStore(directory: ClientIdentityStore.defaultDirectory)
        let key = try store.loadOrGenerateAndPersist()
        return LinuxHostTrustRequest(
            deviceID: try AppServices.localRemoteDeviceID().value,
            displayName: AppServices.localHostDisplayName(),
            publicKey: key.publicKey.rawRepresentation.base64EncodedString()
        )
    }

    func presentAddRemoteMac() {
        isShowingAddRemoteMac = true
    }

    func presentLinuxHostSetup() {
        do {
            linuxSetup = LinuxSetupPresentation(client: try makeSetupClient())
            // One sheet, as on main: setup replaces the Add Remote Host content
            // rather than stacking a second sheet on a dismissing one.
            isShowingAddRemoteMac = true
        } catch {
            setupError = LinuxHostSetupError.message(for: error)
        }
    }

    func presentMaintenance(for remote: RemoteMac) {
        guard let pin = model.maintenanceHost(for: remote) else { return }
        pendingMaintenance = .init(remote: remote, pinnedHost: pin)
    }

    func completeLinuxHostSetup(_ result: LinuxHostSetupResult) async throws {
        try Task.checkCancellation()
        await model.loadSavedRemotes()
        try Task.checkCancellation()
        let controller = LinuxHostSetupConnectionController(
            pinnedHostStore: PinnedHostStore(directory: PinnedHostStore.defaultDirectory)
        )
        let saved = try controller.save(result, model: model)
        do {
            _ = try await model.connect(to: saved)
        } catch is CancellationError { throw CancellationError() }
        catch {
            if saved.transport == .tailcat {
                throw LinuxHostSetupError.invalidPlan("The runner is installed and paired, but Graftty could not reach it over Tailcat. Check that the runner has outbound internet access, then retry.\n\(error.localizedDescription)")
            }
            throw LinuxHostSetupError.invalidPlan("The runner is installed and paired, but Graftty could not reach \(saved.directEndpoint?.host ?? result.openSSH.hostname):\(result.identity.port). This release predates Tailcat, so the runner needs that port reachable. Check the firewall, then retry.\n\(error.localizedDescription)")
        }
    }
}

private struct RemoteHostSheetsModifier: ViewModifier {
    @ObservedObject var controller: RemoteHostSheetController
    let model: RemoteMacsModel
    let localRepos: () -> [RepoEntry]

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $controller.isShowingAddRemoteMac, onDismiss: { controller.linuxSetup = nil }) {
                if let setup = controller.linuxSetup {
                    LinuxHostSetupSheet(
                        client: setup.client,
                        initialProjects: localRepos().filter(\.isGitTracked).map { repo in
                            LinuxHostProject(
                                localPath: repo.path,
                                branch: repo.worktrees.first { $0.path == repo.path }?.branch ?? repo.defaultBranchHint ?? "",
                                directoryName: URL(fileURLWithPath: repo.path).lastPathComponent
                            )
                        },
                        onConnect: controller.completeLinuxHostSetup
                    )
                } else {
                    AddRemoteMacSheet(
                        model: model,
                        installLinux: controller.presentLinuxHostSetup,
                        onDismiss: { controller.isShowingAddRemoteMac = false }
                    )
                }
            }
            .sheet(item: $controller.pendingMaintenance) { request in
                LinuxHostMaintenanceSheet(remote: request.remote, pinnedHost: request.pinnedHost,
                    onValidated: { destination in
                        try model.saveMaintenanceDestination(destination, for: RemoteMacIdentity(request.remote))
                    }, onReconnect: {
                        do { try await model.reconnectAfterMaintenance(request.remote); return true }
                        catch { return false }
                    })
            }
            .alert("Could not prepare remote runner setup", isPresented: Binding(
                get: { controller.setupError != nil },
                set: { if !$0 { controller.setupError = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(controller.setupError ?? "")
            }
    }
}

extension View {
    func remoteHostSheets(_ controller: RemoteHostSheetController,
                          model: RemoteMacsModel,
                          localRepos: @escaping () -> [RepoEntry]) -> some View {
        modifier(RemoteHostSheetsModifier(controller: controller, model: model, localRepos: localRepos))
    }
}
