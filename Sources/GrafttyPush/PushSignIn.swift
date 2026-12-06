import AuthenticationServices
import Foundation
#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

@MainActor
final class PushSignIn {
    private var session: (web: ASWebAuthenticationSession, context: PresentationContext)?

    private final class PresentationContext: NSObject, ASWebAuthenticationPresentationContextProviding {
        let anchor: ASPresentationAnchor

        init(anchor: ASPresentationAnchor) { self.anchor = anchor }

        func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
            anchor
        }
    }

    func authenticate(url: URL) async throws -> URL {
        guard session == nil else { throw PushRelayError.signInInProgress }
        guard let anchor = Self.activeWindow() else { throw PushRelayError.signInUnavailable }
        let context = PresentationContext(anchor: anchor)
        return try await withCheckedThrowingContinuation { continuation in
            let web = ASWebAuthenticationSession(url: url, callbackURLScheme: "graftty") { [weak self, weak context] url, error in
                Task { @MainActor in
                    guard let self, let context, self.session?.context === context else { return }
                    self.session = nil
                    if let error { continuation.resume(throwing: error) }
                    else if let url { continuation.resume(returning: url) }
                    else { continuation.resume(throwing: PushRelayError.invalidCallback) }
                }
            }
            web.presentationContextProvider = context
            session = (web, context)
            if !web.start() {
                session = nil
                continuation.resume(throwing: PushRelayError.signInUnavailable)
            }
        }
    }

    private static func activeWindow() -> ASPresentationAnchor? {
        #if canImport(AppKit)
        return NSApp.keyWindow ?? NSApp.mainWindow
        #else
        return UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive }
            .flatMap(\.windows).first(where: \.isKeyWindow)
        #endif
    }
}
