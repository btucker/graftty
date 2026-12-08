import SwiftUI
import GrafttyKit

extension GrafttyApp {
    @MainActor
    static func renameWorktree(target: String, name: String, appState: Binding<AppState>) throws {
        var candidate = appState.wrappedValue
        try candidate.renameWorktree(target: target, name: name)
        guard candidate.persistenceRevision != appState.wrappedValue.persistenceRevision else { return }
        do {
            try persistAppStateSynchronously(candidate)
        } catch {
            persistAppState(appState.wrappedValue)
            throw error
        }
        appState.wrappedValue = candidate
    }
}
