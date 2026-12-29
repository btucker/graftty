import AppKit
import GrafttyKit

enum AgentPluginInstallOfferPresenter {
    /// Antigravity's plugin installs itself, so it needs no offer.
    static let offered: [AgentPluginProvider] = [.codex, .claude]

    static func providers(installed: Set<AgentPluginProvider>) -> [AgentPluginProvider] {
        offered.filter(installed.contains)
    }

    private static func names(_ providers: [AgentPluginProvider]) -> String {
        providers.map(\.displayName).joined(separator: " and ")
    }

    static func offer(for providers: [AgentPluginProvider], whileWorking: Bool = false) -> SheetAlert.Configuration {
        .init(
            messageText: "Install \(names(providers)) \(providers.count == 1 ? "Plugin" : "Plugins")?",
            informativeText: "Graftty connects \(names(providers)) to its Attention and agent team features through provider plugins that add its skills and lifecycle hooks. Until they are installed, agents won't be connected to Graftty. Graftty can run the provider-native install commands now and will refresh the plugins automatically when the app updates. You can also install them later from Agents Settings.",
            style: .informational,
            primaryButton: providers.count == 1 ? "Install Plugin" : "Install Plugins",
            secondaryButton: "Not Now",
            escapeButton: whileWorking ? nil : .secondary,
            returnAccepts: !whileWorking
        )
    }

    /// Offers the plugins of the agents in `installed`. Returns false if there was nothing to offer.
    @MainActor
    @discardableResult
    static func presentWhenWindowIsReady(
        installed: Set<AgentPluginProvider>,
        whileWorking: Bool = false,
        defaults: UserDefaults = .standard,
        installer suppliedInstaller: AgentPluginInstaller? = nil
    ) async -> Bool {
        let providers = AgentPluginInstallOfferPolicy.unoffered(providers(installed: installed), in: defaults)
        guard !providers.isEmpty else { return false }
        let installer = suppliedInstaller ?? AgentPluginInstaller(
            grafttyCLIPath: GrafttyApp.agentHookCLIPath()
        )

        // prepare() rewrites the app-owned marketplace snapshots on disk
        // (recursive copy plus hooks.json rewrite). Run it off the main
        // actor before claiming a host window so launch-time file I/O cannot
        // wedge control-socket handling or race with sibling startup sheets
        // (ATTN-2.19 / OffMainIO).
        let plan: AgentPluginSetupPlan
        do {
            plan = try await OffMainIO.run { try installer.prepare() }.limited(to: providers)
        } catch {
            guard let window = await SheetAlert.awaitReadyHostWindow() else { return true }
            await SheetAlert.presentAsync(
                .init(
                    messageText: "Could Not Prepare Provider Plugins",
                    informativeText: "Graftty could not prepare the plugins for \(names(providers)): \(error). Try again from Agents Settings.",
                    style: .warning,
                    primaryButton: "OK"
                ),
                on: window
            )
            return true
        }

        // Check after the wait: the user may have installed the plugins from Settings meanwhile.
        guard let offerWindow = await SheetAlert.awaitReadyHostWindow(),
              AgentPluginInstallOfferPolicy.unoffered(providers, in: defaults) == providers else { return true }
        let response = await SheetAlert.presentAsync(
            offer(for: providers, whileWorking: whileWorking),
            on: offerWindow
        )
        guard response != .cancelled else { return true }
        AgentPluginInstallOfferPolicy.recordOffered(providers, in: defaults)
        guard response == .primary else { return true }

        let report = await installer.installReplacingLegacy(plan)
        AgentPluginInstallOfferPolicy.recordInstallation(
            succeeded: report.succeeded,
            in: defaults
        )
        guard let resultWindow = await SheetAlert.awaitReadyHostWindow() else { return true }
        let details = report.succeeded
            ? report.summary
            : report.summary + " Retry, or copy the manual setup commands, from Agents Settings."
        await SheetAlert.presentAsync(
            .init(
                messageText: report.succeeded
                    ? "Provider Plugins Installed"
                    : "Provider Plugin Installation Incomplete",
                informativeText: details,
                style: report.succeeded ? .informational : .warning,
                primaryButton: "OK"
            ),
            on: resultWindow
        )
        return true
    }
}
