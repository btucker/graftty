#if canImport(UIKit)
import GrafttyProtocol
import SwiftUI

struct MobileRenameRequest: Identifiable {
    let id = UUID()
    let title: String
    let name: String
    let save: @MainActor (String) async throws -> Void
}

struct MobileRenameSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var error: String?
    @State private var saving = false
    let request: MobileRenameRequest

    init(request: MobileRenameRequest) {
        self.request = request
        _name = State(initialValue: request.name)
    }

    var body: some View {
        NavigationStack {
            Form {
                TextField("Name", text: $name)
                    .disabled(saving)
                    .submitLabel(.done)
                    .onSubmit(rename)
                if let error {
                    Text(error).foregroundStyle(.red)
                }
            }
            .navigationTitle(request.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Rename", action: rename).disabled(saving || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .interactiveDismissDisabled(saving)
    }

    private func rename() {
        guard !saving else { return }
        saving = true
        Task {
            defer { saving = false }
            do {
                try await request.save(name)
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
extension WorktreeManagementResponse {
    func checkRenameResult() throws {
        switch self {
        case .ok: return
        case .error(_, let message, _, _): throw MobileRenameError(message: message)
        default: throw MobileRenameError(message: "The host returned an unexpected reply.")
        }
    }
}

private struct MobileRenameError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}
#endif
