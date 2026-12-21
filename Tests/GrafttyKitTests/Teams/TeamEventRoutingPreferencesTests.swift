import Testing
import Foundation
@testable import GrafttyKit

@Suite("TeamEventRoutingPreferences")
struct TeamEventRoutingPreferencesTests {

    @Test func defaultsMatchSpec() {
        let prefs = TeamEventRoutingPreferences()
        #expect(prefs.prStateChanged == .worktree)
        #expect(prefs.prMerged == .root)
        #expect(prefs.ciConclusionChanged == .worktree)
        #expect(prefs.mergabilityChanged == .worktree)
    }

    @Test func recipientSetSupportsUnion() {
        var s: RecipientSet = []
        #expect(s.isEmpty)
        s.insert(.root)
        #expect(s.contains(.root))
        #expect(!s.contains(.worktree))
        s.insert(.worktree)
        #expect(s.contains(.root))
        #expect(s.contains(.worktree))
        s.remove(.root)
        #expect(!s.contains(.root))
        #expect(s.contains(.worktree))
    }

    @Test func codableRoundTripPreservesValues() throws {
        var prefs = TeamEventRoutingPreferences()
        prefs.prStateChanged = [.worktree, .root]
        prefs.ciConclusionChanged = []
        let data = try JSONEncoder().encode(prefs)
        let decoded = try JSONDecoder().decode(TeamEventRoutingPreferences.self, from: data)
        #expect(decoded == prefs)
        #expect(decoded.prStateChanged.contains(.worktree))
        #expect(decoded.prStateChanged.contains(.root))
        #expect(decoded.ciConclusionChanged.isEmpty)
    }

    @Test func rawRepresentableRoundTrip() {
        var prefs = TeamEventRoutingPreferences()
        prefs.prMerged = [.root, .otherWorktrees]
        let raw = prefs.rawValue
        #expect(!raw.isEmpty)
        let decoded = TeamEventRoutingPreferences(rawValue: raw)
        #expect(decoded == prefs)
    }

    @Test("""
    @spec TEAM-1.14: When TeamEventRoutingPreferences initializes with defaults or decodes legacy JSON missing newer keys, the application shall default autoTrackFailed, worktreeAskPending, worktreeBlockerChanged, and agentLifecycle to empty recipients with quiet delivery mode, default PR routing rows to wake delivery mode, and treat explicit default delivery-mode entries as equal to omitted entries.
    """)
    func optInLifecycleDefaultsBackwardsCompatAndNormalizedEquatable() throws {
        let defaults = TeamEventRoutingPreferences()
        #expect(defaults.autoTrackFailed.isEmpty)
        #expect(defaults.worktreeAskPending.isEmpty)
        #expect(defaults.worktreeBlockerChanged.isEmpty)
        #expect(defaults.agentLifecycle.isEmpty)

        #expect(defaults.deliveryMode(for: .prStateChanged) == .wake)
        #expect(defaults.deliveryMode(for: .prMerged) == .wake)
        #expect(defaults.deliveryMode(for: .ciConclusionChanged) == .wake)
        #expect(defaults.deliveryMode(for: .mergabilityChanged) == .wake)
        #expect(defaults.deliveryMode(for: .autoTrackFailed) == .quiet)
        #expect(defaults.deliveryMode(for: .worktreeAskPending) == .quiet)
        #expect(defaults.deliveryMode(for: .worktreeBlockerChanged) == .quiet)
        #expect(defaults.deliveryMode(for: .agentLifecycle) == .quiet)

        // Legacy JSON containing only the 4 original PR keys decodes cleanly.
        let legacyJSON = #"{"prStateChanged":2,"prMerged":1,"ciConclusionChanged":2,"mergabilityChanged":2}"#
        let decodedLegacy = try #require(TeamEventRoutingPreferences(rawValue: legacyJSON))
        #expect(decodedLegacy == defaults)

        // Explicit default deliveryModes normalize equal to omitted entries.
        let explicitDefaults = TeamEventRoutingPreferences(
            deliveryModes: [
                RoutableEvent.prMerged.rawValue: .wake,
                RoutableEvent.agentLifecycle.rawValue: .quiet,
            ]
        )
        #expect(explicitDefaults == defaults)

        // Non-default opt-in routing and delivery modes round-trip via Codable and RawRepresentable.
        var customized = TeamEventRoutingPreferences()
        customized.autoTrackFailed = [.root]
        customized.worktreeAskPending = [.root, .otherWorktrees]
        customized.worktreeBlockerChanged = [.root]
        customized.agentLifecycle = [.worktree]
        customized.setDeliveryMode(.quiet, for: .ciConclusionChanged)
        customized.setDeliveryMode(.wake, for: .worktreeAskPending)

        let encoded = try JSONEncoder().encode(customized)
        let decoded = try JSONDecoder().decode(TeamEventRoutingPreferences.self, from: encoded)
        #expect(decoded == customized)
        #expect(decoded.deliveryMode(for: .ciConclusionChanged) == .quiet)
        #expect(decoded.deliveryMode(for: .worktreeAskPending) == .wake)
        #expect(TeamEventRoutingPreferences(rawValue: customized.rawValue) == customized)

        // Restoring a delivery mode back to default clears the override.
        customized.setDeliveryMode(.wake, for: .ciConclusionChanged)
        #expect(customized.deliveryModes[RoutableEvent.ciConclusionChanged.rawValue] == nil)
    }

    @Test func rawRepresentableRecoversFromGarbage() {
        // Invalid JSON should decode as nil (so @AppStorage falls back to default).
        #expect(TeamEventRoutingPreferences(rawValue: "not json") == nil)
        #expect(TeamEventRoutingPreferences(rawValue: "") == nil)
    }
}
