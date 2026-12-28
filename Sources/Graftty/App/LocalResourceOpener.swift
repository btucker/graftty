import AppKit
import GrafttyKit

/// Opens a checked link in this Mac's browser, or a checked document in its default app.
@MainActor
struct LocalResourceOpener {
    enum Failure: LocalizedError {
        case noApplication, notOpened
        var errorDescription: String? {
            switch self {
            case .noApplication: "No application is available for this document type."
            case .notOpened: "macOS could not open this resource."
            }
        }
    }

    let open: @MainActor (OpenResourceTarget) async throws -> Void

    static let live = Self { target in
        switch target {
        case .web(let url):
            guard NSWorkspace.shared.open(url) else { throw Failure.notOpened }
        case .document(let document):
            defer { withExtendedLifetime(document) {} }
            guard let application = NSWorkspace.shared.urlForApplication(toOpen: document.contentType) else {
                throw Failure.noApplication
            }
            _ = try await NSWorkspace.shared.open([document.referenceURL], withApplicationAt: application, configuration: .init())
        }
    }
}
