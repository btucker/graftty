import Foundation
import Testing
import GrafttyKit
@testable import Graftty

@Suite("Native provider plugin launch offer")
struct AgentPluginInstallOfferPolicyTests {
    @Test("""
    @spec AGENT-6.15: When Graftty finds Codex or Claude on the Mac and no earlier offer or installation covered its plugin, the application shall offer once, with explicit consent, to install the plugins of only the agents it found, and shall not ask while it finds neither; a complete installation shall record the installed integration revision, and an incomplete installation shall record nothing so the offer and the Settings warning persist.
    """)
    func launchOfferIsGatedAndVersioned() {
        let revision = AgentPluginInstaller.integrationRevision

        #expect(AgentPluginInstallOfferPolicy.shouldOffer(
            lastAcknowledgedRevision: nil,
            installedRevision: nil
        ))

        #expect(!AgentPluginInstallOfferPolicy.isCurrentIntegrationInstalled(
            installedRevision: revision - 1
        ))
        #expect(AgentPluginInstallOfferPolicy.isCurrentIntegrationInstalled(
            installedRevision: revision
        ))
        #expect(!AgentPluginInstallOfferPolicy.shouldOffer(
            lastAcknowledgedRevision: revision,
            installedRevision: nil
        ))
        #expect(!AgentPluginInstallOfferPolicy.shouldOffer(
            lastAcknowledgedRevision: nil,
            installedRevision: revision
        ))
        #expect(!AgentPluginInstallOfferPolicy.shouldOffer(
            lastAcknowledgedRevision: revision - 1,
            installedRevision: revision - 1
        ))

        let suite = "AgentPluginInstallResult-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(!AgentPluginInstallOfferPolicy.recordInstallation(
            succeeded: false,
            in: defaults,
            buildVersion: "100"
        ))
        #expect(defaults.object(forKey: SettingsKeys.agentPluginInstalledRevision) == nil)
        #expect(!AgentPluginInstallOfferPolicy.isCurrentIntegrationInstalled(in: defaults))

        #expect(AgentPluginInstallOfferPolicy.recordInstallation(
            succeeded: true,
            in: defaults,
            buildVersion: "100"
        ))
        #expect(defaults.integer(forKey: SettingsKeys.agentPluginInstalledRevision) == revision)
        #expect(defaults.string(forKey: SettingsKeys.agentPluginInstalledBuildVersion) == "100")
        #expect(AgentPluginInstallOfferPolicy.isCurrentIntegrationInstalled(in: defaults))
    }

    @Test("The launch offer covers only the agents that are installed, and Antigravity needs no offer.",
          arguments: [([], []), ([.antigravity], []), ([.claude], [.claude]), ([.codex, .antigravity], [.codex]),
                      ([.claude, .codex], [.codex, .claude])] as [(Set<AgentPluginProvider>, [AgentPluginProvider])])
    func offersInstalledAgentsOnly(installed: Set<AgentPluginProvider>, expected: [AgentPluginProvider]) {
        #expect(AgentPluginInstallOfferPresenter.providers(installed: installed) == expected)
    }

    @Test("The launch offer names only the agents that it would set up.")
    func offerNamesInstalledAgents() {
        let both = AgentPluginInstallOfferPresenter.offer(for: [.codex, .claude])
        #expect(both.messageText == "Install Codex and Claude Plugins?")
        #expect(both.informativeText.contains("connects Codex and Claude to"))
        let claude = AgentPluginInstallOfferPresenter.offer(for: [.claude])
        #expect(claude.messageText == "Install Claude Plugin?")
        #expect(!claude.informativeText.contains("Codex"))
        let codex = AgentPluginInstallOfferPresenter.offer(for: [.codex])
        #expect(codex.messageText == "Install Codex Plugin?")
        #expect(!codex.informativeText.contains("Claude"))
    }

    @Test("An agent installed after the first offer gets its own offer, and answered offers are not repeated.")
    func laterAgentIsOffered() throws {
        let suite = "AgentPluginLaterOffer-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(AgentPluginInstallOfferPolicy.unoffered([.claude], in: defaults) == [.claude])
        AgentPluginInstallOfferPolicy.recordOffered([.claude], in: defaults)
        AgentPluginInstallOfferPolicy.recordInstalled(in: defaults)
        #expect(AgentPluginInstallOfferPolicy.unoffered([.claude], in: defaults) == [])
        #expect(AgentPluginInstallOfferPolicy.unoffered([.codex, .claude], in: defaults) == [.codex])
        AgentPluginInstallOfferPolicy.recordOffered([.codex], in: defaults)
        #expect(AgentPluginInstallOfferPolicy.unoffered([.codex, .claude], in: defaults) == [])
    }

    @Test("Someone who answered the older offer for both agents, or set up plugins in Settings, is not asked again.")
    func earlierAnswersCoverBothAgents() throws {
        let suite = "AgentPluginOlderOffer-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        AgentPluginInstallOfferPolicy.recordAcknowledged(in: defaults)
        #expect(AgentPluginInstallOfferPolicy.unoffered([.codex, .claude], in: defaults) == [])
    }

    @Test("An offer that arrives while the user works cannot be answered by typing in a terminal.")
    func lateOfferIgnoresTyping() {
        let launch = AgentPluginInstallOfferPresenter.offer(for: [.codex])
        #expect(launch.returnAccepts && launch.escapeButton == .secondary)
        let late = AgentPluginInstallOfferPresenter.offer(for: [.codex], whileWorking: true)
        #expect(!late.returnAccepts && late.escapeButton == nil)
    }

    /// Revision 9 was the last integration that kept a working non-plugin
    /// delivery path, so declining its offer left agents connected. Once the
    /// plugins became the only path, that old "Not Now" must not suppress the
    /// launch offer.
    @Test("A launch offer declined while legacy wrapper delivery still worked is offered again.")
    func offerDeclinedBeforePluginOnlyDeliveryIsRepeated() {
        #expect(AgentPluginInstallOfferPolicy.shouldOffer(
            lastAcknowledgedRevision: 9,
            installedRevision: nil
        ))
    }

    @Test("Acknowledgement and successful installation persist independently.")
    func recordsOfferLifecycle() {
        let suite = "AgentPluginInstallOfferPolicy-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        AgentPluginInstallOfferPolicy.recordAcknowledged(in: defaults)
        #expect(defaults.integer(forKey: SettingsKeys.agentPluginInstallOfferRevision)
            == AgentPluginInstaller.integrationRevision)
        #expect(defaults.object(forKey: SettingsKeys.agentPluginInstalledRevision) == nil)

        AgentPluginInstallOfferPolicy.recordInstalled(in: defaults)
        #expect(defaults.integer(forKey: SettingsKeys.agentPluginInstalledRevision)
            == AgentPluginInstaller.integrationRevision)
    }
}
