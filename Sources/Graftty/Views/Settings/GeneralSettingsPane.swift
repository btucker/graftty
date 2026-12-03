// Sources/Graftty/Views/Settings/GeneralSettingsPane.swift
import AppKit
import GrafttyKit
import GrafttyProtocol
import SwiftUI

/// Preferences pane for Graftty — the "General" tab inside the SwiftUI
/// `Settings` scene. The `TabView` + `.tabItem` shell lives in `GrafttyApp`
/// so this view renders its form directly; wrapping another `TabView` here
/// would nest a second "General" tab strip under the first.
struct GeneralSettingsPane: View {
    private enum EditorKind: String {
        case shell = ""
        case app
        case cli
    }

    @AppStorage(SettingsKeys.worktreeAutoSleep) private var worktreeAutoSleep = false
    @AppStorage(SettingsKeys.worktreeAutoSleepMinutes) private var worktreeAutoSleepMinutes = 15
    @AppStorage(SettingsKeys.editorKind) private var editorKind: String = ""
    @AppStorage(SettingsKeys.editorAppBundleID) private var editorAppBundleID: String = ""
    @AppStorage(SettingsKeys.editorCliCommand) private var editorCliCommand: String = ""

    @AppStorage(SidebarLayoutPolicy.projectRailSettingKey) private var showsProjectRail = true

    @State private var resolvedShellEditor: String = ""
    @State private var availableApps: [TextEditorApp] = []

    @ObservedObject var updaterController: UpdaterController

    /// Shared with `TerminalManager`; the `shellEditorValue()` probe-cache lives
    /// here so the Settings caption doesn't fire a second `$SHELL -ilc` probe.
    let editorPreference: EditorPreference?

    var body: some View {
        Form {
            Section {
                Toggle("Automatically sleep idle system zsh worktrees", isOn: $worktreeAutoSleep)
                LabeledContent("Sleep after") {
                    Stepper(value: $worktreeAutoSleepMinutes, in: 1...1440) {
                        Text("\(worktreeAutoSleepMinutes) \(worktreeAutoSleepMinutes == 1 ? "minute" : "minutes")")
                            .monospacedDigit()
                    }
                    .disabled(!worktreeAutoSleep)
                }
            } header: {
                Text("Worktrees")
            } footer: {
                Text("Applies to newly opened macOS system zsh sessions with Graftty shell hooks. Agents and shells with active jobs stay awake. Opening a sleeping worktree resumes its sessions; right-click a worktree to choose Keep Awake.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Sidebar") {
                Toggle(isOn: $showsProjectRail) {
                    Text("Show project rail")
                    Text("Turn off to group all projects and worktrees in one sidebar.")
                }
            }

            Section {
                Picker("Open files with", selection: $editorKind) {
                    Text("Shell $EDITOR").tag(EditorKind.shell.rawValue)
                    Text("Application").tag(EditorKind.app.rawValue)
                    Text("CLI command").tag(EditorKind.cli.rawValue)
                }

                if editorKind == EditorKind.shell.rawValue, !resolvedShellEditor.isEmpty {
                    LabeledContent("Current $EDITOR") {
                        Text(resolvedShellEditor)
                            .font(.system(.callout, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }

                if editorKind == EditorKind.app.rawValue {
                    Picker("Application", selection: $editorAppBundleID) {
                        Text("Choose…").tag("")
                        ForEach(availableApps) { app in
                            Text(app.displayName).tag(app.bundleID)
                        }
                    }
                    .onAppear { loadAvailableAppsIfNeeded() }
                }

                if editorKind == EditorKind.cli.rawValue {
                    TextField("Command", text: $editorCliCommand, prompt: Text("e.g., nvim"))
                        .font(.system(.body, design: .monospaced))
                }
            } header: {
                Text("Editor")
            } footer: {
                Text("Used when you ⌘-click a file path in a pane.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Updates") {
                Toggle(isOn: Binding(
                    get: { updaterController.prereleaseUpdatesEnabled },
                    set: { updaterController.prereleaseUpdatesEnabled = $0 }
                )) {
                    Text("Receive pre-release updates")
                    Text("Includes test builds that may be unstable. Stable updates remain available.")
                }
            }
        }
        .formStyle(.grouped)
        .settingsPaneSizing()
        .onAppear { loadResolvedShellEditor() }
    }

    /// Read the (already-cached) shell `$EDITOR` from the shared preference
    /// so this row's caption matches what cmd-click would actually fall back
    /// to. Hops to a background queue in case the cache is cold and the
    /// underlying probe still has to spawn the shell.
    private func loadResolvedShellEditor() {
        guard let pref = editorPreference else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            let value = pref.shellEditorValue() ?? "vi"
            DispatchQueue.main.async {
                self.resolvedShellEditor = value
            }
        }
    }

    private func loadAvailableAppsIfNeeded() {
        guard availableApps.isEmpty else { return }
        let sampleURL = URL(fileURLWithPath: "/tmp/x.txt")
        let urls = NSWorkspace.shared.urlsForApplications(toOpen: sampleURL)

        var seen = Set<String>()
        var apps: [TextEditorApp] = []
        for url in urls {
            guard let bundle = Bundle(url: url),
                  let bundleID = bundle.bundleIdentifier,
                  !seen.contains(bundleID) else { continue }
            seen.insert(bundleID)

            let displayName = FileManager.default.displayName(atPath: url.path)
            apps.append(TextEditorApp(bundleID: bundleID, displayName: displayName, url: url))
        }
        apps.sort { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
        self.availableApps = apps
    }
}

private struct TextEditorApp: Identifiable {
    let bundleID: String
    let displayName: String
    let url: URL
    var id: String { bundleID }
}
