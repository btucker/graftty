import SwiftUI

public struct PushSettingsView: View {
    @ObservedObject private var service: PushService
    private let requestPermission: (() async -> Void)?
    private let signOut: (() async -> Void)?

    public init(service: PushService, requestPermission: (() async -> Void)? = nil,
                signOut: (() async -> Void)? = nil) {
        self.service = service
        self.requestPermission = requestPermission
        self.signOut = signOut
    }
    public var body: some View {
        Section {
            TextField("Graftty server URL", text: $service.serviceURL)
                .disabled(service.isSignedIn || service.isBusy)
                .autocorrectionDisabled()
            Text("Send encrypted agent alerts between paired devices signed in to the same relay account.")
                .font(.caption).foregroundStyle(.secondary)
            if service.isSignedIn {
                if let requestPermission {
                    Button("Allow notifications") { Task { await requestPermission() } }
                }
                Button("Sign out", role: .destructive) {
                    Task {
                        if let signOut { await signOut() }
                        else { await service.signOut() }
                    }
                }
            } else {
                Button("Sign in with GitHub") {
                    Task {
                        await service.signIn()
                        if service.isSignedIn { await requestPermission?() }
                    }
                }
            }
            Text(service.status).font(.caption).foregroundStyle(.secondary)
        } header: { Text("Attention notifications") }
        .disabled(service.isBusy)
    }
}
