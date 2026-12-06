import AuthenticationServices
import Foundation
import Testing
@testable import GrafttyPush

@MainActor
struct PushSignInStatusTests {
    @Test("@spec NOTIF-1.34: When relay sign-in fails, the application shall distinguish a canceled sign-in, an unavailable sign-in window, an unverifiable callback, and a relay connection failure without showing credentials.")
    func signInFailureStatus() {
        let canceled = NSError(
            domain: ASWebAuthenticationSessionError.errorDomain,
            code: ASWebAuthenticationSessionError.Code.canceledLogin.rawValue
        )
        let invalidContext = NSError(
            domain: ASWebAuthenticationSessionError.errorDomain,
            code: ASWebAuthenticationSessionError.Code.presentationContextInvalid.rawValue
        )

        #expect(PushService.message(for: canceled) == "GitHub sign-in was canceled.")
        #expect(PushService.message(for: invalidContext) == "Graftty could not open the GitHub sign-in window.")
        #expect(PushService.message(for: PushRelayError.invalidCallback)
            == "The sign-in response could not be verified. Try signing in again.")
        #expect(PushService.message(for: URLError(.notConnectedToInternet))
            == "Graftty could not connect to the notification relay.")
    }
}
