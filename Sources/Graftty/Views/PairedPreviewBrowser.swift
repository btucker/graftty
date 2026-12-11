import GrafttyProtocol
import GrafttyRemoteClient
import SwiftUI

/// Embedded web views keep the original origin. Only opening an external browser uses a forwarded URL.
struct PairedPreviewBrowser: Sendable {
    let hostID: UUID
    let authorize: @MainActor @Sendable (URL) async throws -> Void
    let connect: HostBrowserNetwork.Connector
    let externalURL: @MainActor @Sendable (URL) async throws -> URL
}

private struct PairedPreviewBrowserKey: EnvironmentKey {
    static let defaultValue: PairedPreviewBrowser? = nil
}
extension EnvironmentValues {
    var pairedPreviewBrowser: PairedPreviewBrowser? {
        get { self[PairedPreviewBrowserKey.self] }
        set { self[PairedPreviewBrowserKey.self] = newValue }
    }
}
