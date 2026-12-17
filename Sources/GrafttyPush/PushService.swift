import AuthenticationServices
import Combine
import CryptoKit
import Foundation
import GrafttyProtocol
import GrafttyRemoteClient

@MainActor
public final class PushService: ObservableObject {
    @Published public var serviceURL: String
    @Published public private(set) var isSignedIn = false
    @Published public private(set) var isBusy = false
    @Published public private(set) var status = "Enter the notification relay URL used by your devices."

    private let kind: PushRelayClient.DeviceKind
    private let displayName: () -> String
    private let signInSession = PushSignIn()
    private let uploads = PushSerialQueue()
    private var enrollment: Enrollment?
    private var phoneRegistration: Task<Void, Error>?
    private var phoneDelivery: PhoneDelivery?

    private struct PhoneDelivery: Codable {
        let deviceID: String
        let enabledAt: Date
    }

    public var macDeliveryScope: PushDeliveryScope? {
        guard kind == .mac, let credential = enrollment?.credential,
              let account = credential.accountScope, let enabledAt = credential.enrolledAt else { return nil }
        return .init(account: account, enabledAt: enabledAt)
    }

    /// Use the authenticated origin even if the editable URL has changed.
    public var watchRelayEndpoint: URL? {
        guard kind == .mac, let enrollment, let url = URL(string: enrollment.url) else { return nil }
        return url.appendingPathComponent("watch/v1")
    }

    public func registerWatchRoute(endpoint: URL, address: String, route: String, grant: UUID,
                                   expires: Date) async throws {
        guard endpoint == watchRelayEndpoint, let enrollment else { throw PushRelayClient.Failure.invalidCredential }
        try await enrollment.client().registerWatchRoute(address: address, route: route, grant: grant,
            expires: expires, deviceToken: enrollment.credential.deviceToken)
        guard self.enrollment == enrollment else { throw PushRelayClient.Failure.invalidCredential }
    }

    public func phoneDeliveryScope() async -> PushDeliveryScope? {
        // A connected snapshot can win the race with the registration response.
        // Wait for the request so a definite registration rejection keeps local delivery.
        _ = await phoneRegistration?.result
        guard let credential = enrollment?.credential, let account = credential.accountScope,
              let phoneDelivery, phoneDelivery.deviceID == credential.deviceID else { return nil }
        return .init(account: account, enabledAt: phoneDelivery.enabledAt)
    }

    private func setPhoneDelivery(_ value: PhoneDelivery?) {
        phoneDelivery = value
        UserDefaults.standard.set(value.flatMap { try? JSONEncoder().encode($0) }, forKey: Self.phoneDeliveryKey)
    }

    private struct Enrollment: Equatable {
        let url: String
        let credential: PushCredential

        func client() throws -> PushRelayClient {
            guard let base = URL(string: url) else { throw PushRelayClient.Failure.invalidServerURL }
            return try PushRelayClient(baseURL: base)
        }
    }

    public init(kind: PushRelayClient.DeviceKind, displayName: @escaping () -> String) {
        self.kind = kind
        self.displayName = displayName
        serviceURL = UserDefaults.standard.string(forKey: Self.urlKey) ?? ""
        do {
            if !serviceURL.isEmpty, let credential = try PushCredentialStore(serviceURL: serviceURL).load() {
                enrollment = .init(url: serviceURL, credential: credential)
                isSignedIn = true
                if kind == .phone, let saved = UserDefaults.standard.data(forKey: Self.phoneDeliveryKey) {
                    phoneDelivery = try? JSONDecoder().decode(PhoneDelivery.self, from: saved)
                }
                status = "Signed in to the notification relay."
            }
        } catch {
            status = Self.message(for: error)
        }
    }

    private static let urlKey = "pushServerURL.v1"
    private static let phoneDeliveryKey = "pushPhoneDelivery.v1"

    public func signIn() async {
        guard !isBusy, enrollment == nil else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            let input = serviceURL.trimmingCharacters(in: .whitespacesAndNewlines)
            guard var parts = URLComponents(string: input), parts.path.isEmpty || parts.path == "/" else {
                throw PushRelayClient.Failure.invalidServerURL
            }
            parts.path = ""
            parts.scheme = parts.scheme?.lowercased()
            parts.host = parts.host?.lowercased()
            if parts.port == 443 { parts.port = nil }
            guard let base = parts.url else { throw PushRelayClient.Failure.invalidServerURL }
            let api = try PushRelayClient(baseURL: base)
            let nonce = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0).base64EncodedString() }
            let start = try await api.startSignIn(returnURL: PushOAuthCallback.returnURL(state: nonce))
            let callback = try await signInSession.authenticate(url: start.authorizeURL)
            let token = try PushOAuthCallback.token(from: callback, expectedState: nonce)
            let accountScope = try PushOAuthCallback.accountScope(issuer: base, token: token)
            let registration = try await api.register(enrollmentToken: token, kind: kind, displayName: displayName())
            let credential = PushCredential(deviceID: registration.deviceID, deviceToken: registration.deviceToken,
                                            accountScope: accountScope, enrolledAt: Date())
            let url = base.absoluteString
            do { try PushCredentialStore(serviceURL: url).save(credential) }
            catch {
                try? await api.revoke(deviceID: credential.deviceID, deviceToken: credential.deviceToken)
                throw error
            }
            enrollment = .init(url: url, credential: credential)
            serviceURL = url
            UserDefaults.standard.set(url, forKey: Self.urlKey)
            isSignedIn = true
            status = "Signed in to the notification relay."
        } catch {
            status = Self.message(for: error)
        }
    }

    public func updatePhone(token: String?, recipientKey: @escaping (Date) throws -> Data = { _ in Data() }) async throws {
        guard kind == .phone, let enrollment else { return }
        let task = Task {
            try await uploads.perform {
                guard self.enrollment == enrollment else { return }
                let api = try enrollment.client()
                let credential = enrollment.credential
                if let token {
                    let previous = self.phoneDelivery
                    let delivery = previous ?? PhoneDelivery(deviceID: credential.deviceID, enabledAt: Date())
                    let key = try recipientKey(delivery.enabledAt)
                    self.setPhoneDelivery(delivery)
                    self.status = "Registering with the notification relay…"
                    do {
                        try await api.updatePhone(deviceID: credential.deviceID, deviceToken: credential.deviceToken,
                                                  apnsToken: token, publicKey: key)
                    } catch {
                        // A timeout or server failure can follow a successful update.
                        // Keep the reserved delivery path until the relay answers again.
                        if self.enrollment == enrollment,
                           case PushRelayClient.Failure.httpStatus(let code) = error,
                           (400..<500).contains(code), code != 408, code != 429 {
                            self.setPhoneDelivery(previous)
                        }
                        throw error
                    }
                } else {
                    try await api.disablePhone(deviceID: credential.deviceID, deviceToken: credential.deviceToken)
                    if self.enrollment == enrollment { self.setPhoneDelivery(nil) }
                }
                if self.enrollment == enrollment {
                    self.status = token == nil ? "Push notifications are off for this device."
                        : "Registered with the notification relay."
                }
            }
        }
        phoneRegistration = task
        try await task.value
    }

    public func signOut(clearLocalState: () -> Void = {}) async {
        guard let enrollment, !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        do { try PushCredentialStore(serviceURL: enrollment.url).delete() }
        catch { status = Self.message(for: error); return }
        self.enrollment = nil
        if kind == .phone { setPhoneDelivery(nil) }
        isSignedIn = false
        clearLocalState()
        status = "Signed out of the notification relay."
        do {
            try await uploads.perform {
                let credential = enrollment.credential
                try await enrollment.client().revoke(deviceID: credential.deviceID, deviceToken: credential.deviceToken)
            }
        } catch PushRelayClient.Failure.httpStatus(401), PushRelayClient.Failure.httpStatus(404) {
            // This credential is already inactive.
        } catch {
            status = "Signed out on this device. The relay did not confirm revocation."
        }
    }

    public func publish(_ event: RemoteNotificationEvent, signingKey: Curve25519.Signing.PrivateKey,
                        pairedKeys: Set<Data>, isCurrent: @escaping @MainActor @Sendable () -> Bool) async {
        guard let enrollment, let scope = macDeliveryScope, event.timestamp >= scope.enabledAt,
              isCurrent() else { return }
        do {
            let results = try await enrollment.client().publish(event, deviceToken: enrollment.credential.deviceToken,
                signingKey: signingKey, pairedKeys: pairedKeys, isCurrent: { @MainActor in
                    self.enrollment == enrollment && isCurrent()
                })
            guard self.enrollment == enrollment else { return }
            if results.contains(where: { $0.status == .batched }) {
                status = "The relay batched the alert under its delivery limit."
            } else if !results.isEmpty {
                status = "The relay processed the alert."
            }
        } catch {
            if self.enrollment == enrollment { status = Self.message(for: error) }
        }
    }

    public func report(_ message: String) { status = message }

    public static func message(for error: Error) -> String {
        switch error {
        case PushRelayClient.Failure.invalidServerURL: "Enter an HTTPS notification relay origin."
        case PushRelayClient.Failure.httpStatus(let status): "The notification relay returned HTTP \(status)."
        case PushRelayEnvelope.Failure.payloadTooLarge: "The alert is too large to send through Apple."
        case let error as PushRelayError: error.localizedDescription
        case let error as ASWebAuthenticationSessionError:
            switch error.code {
            case .canceledLogin: "GitHub sign-in was canceled."
            case .presentationContextNotProvided, .presentationContextInvalid:
                PushRelayError.signInUnavailable.localizedDescription
            @unknown default: "Graftty could not complete GitHub sign-in."
            }
        case is URLError: "Graftty could not connect to the notification relay."
        default: "The notification relay operation failed."
        }
    }
}
