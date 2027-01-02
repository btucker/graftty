import Foundation
import GrafttyKit

/// Centralized UserDefaults key strings used across Settings panes and observers.
enum SettingsKeys {
    static let worktreeAutoSleep = WorktreeSleepPreferences.enabledKey
    static let worktreeAutoSleepMinutes = WorktreeSleepPreferences.minutesKey
    static let rememberRemoteApprovals = "rememberRemoteApprovals"
    static let keepMacAwake              = "keepMacAwake"
    static let suppressFullDiskAccessPrompt = "suppressFullDiskAccessPrompt"
    static let agentPluginInstallOfferRevision = "agentPluginInstallOfferRevision"
    static let agentPluginOfferedProviders = "agentPluginOfferedProviders"
    static let agentPluginInstalledRevision = "agentPluginInstalledRevision"
    static let agentPluginInstalledBuildVersion = "agentPluginInstalledBuildVersion"
    static let antigravityPluginInstalledBuildVersion = "antigravityPluginInstalledBuildVersion"
    static let channelsEnabled           = "channelsEnabled"
    static let teamEventRoutingPreferences = "teamEventRoutingPreferences"
    static let teamPrompt                = "teamPrompt"
    static let defaultCommand            = "defaultCommand"
    static let newChatEnabled            = "NewChatEnabled"
    // Editor keys are owned by GrafttyKit (so the resolver and the UI never drift).
    static let editorKind                = EditorPreference.Keys.kind
    static let editorAppBundleID         = EditorPreference.Keys.appBundleID
    static let editorCliCommand          = EditorPreference.Keys.cliCommand
}
