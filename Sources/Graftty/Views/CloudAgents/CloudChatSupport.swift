import AppKit
import GrafttyCommandUI
import GrafttyKit
import GrafttyProtocol
import SwiftUI

/// A cloud session's output files, ready to show.
struct CloudSessionFiles: Identifiable {
    let id = UUID()
    let config: CloudConnection
    let files: [CloudResource]

    static func load(config: CloudConnection, session: String) async throws -> CloudSessionFiles {
        .init(config: config, files: try await CloudClient(config).files(session: session))
    }
}

struct CloudSessionFilesSheet: View {
    @Environment(\.dismiss) private var dismiss
    let files: CloudSessionFiles
    let onFailure: (String) -> Void

    var body: some View {
        VStack {
            Text("Session files").font(.headline)
            if files.files.isEmpty { Text("No outputs yet. Ask Claude to save a patch in /mnt/session/outputs/.") }
            List(files.files) { file in
                HStack {
                    Text(file.name)
                    Spacer()
                    Button("Save…") { save(file) }
                }
            }
            Button("Done") { dismiss() }
        }.padding().frame(width: 460, height: 320)
    }

    private func save(_ file: CloudResource) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = file.name
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            do { try await CloudClient(files.config).download(file, to: url) }
            catch {
                dismiss()
                onFailure(error.localizedDescription)
            }
        }
    }
}

extension View {
    /// Opens files a cloud agent offers for preview in its chat.
    func cloudChatPreviews(model: AgentChatModel, problem: Binding<String?>) -> some View {
        modifier(CloudChatPreviews(model: model, problem: problem))
    }
}

private struct CloudChatPreviews: ViewModifier {
    let model: AgentChatModel
    @Binding var problem: String?
    @State private var requestedItem: String?
    @State private var preview: ImagePreviewStore.Preview?

    func body(content: Content) -> some View {
        content
            .environment(\.openChatPreview, { requestedItem = $0 })
            .overlay { if requestedItem != nil { ProgressView("Loading preview…").padding().background(.regularMaterial) } }
            .task(id: requestedItem) {
                guard let id = requestedItem else { return }
                defer { if requestedItem == id { requestedItem = nil } }
                problem = nil
                do {
                    let offers = try await model.preparePreview(itemID: id)
                    guard let collection = RemoteOpenOffer.previewCollections(in: offers).first,
                          collection.offers == offers else { throw RemoteOpenStore.Failure.invalidFile }
                    let files = try await FilePreviewCollectionLoader.load(collection) { request in
                        guard case let .read(id, offset) = request else { throw RemoteOpenStore.Failure.invalidFile }
                        return .chunk(try await model.readPreview(id: id, offset: offset))
                    }
                    try Task.checkCancellation()
                    preview = .init(files: files)
                } catch {
                    if !Task.isCancelled { problem = error.localizedDescription }
                }
            }
            .sheet(item: $preview) { item in
                VStack(spacing: 0) {
                    FilePreviewTray(preview: item, onDismiss: { preview = nil }, onInteraction: { _ in }, isWindowed: true)
                    Button("Done") { preview = nil }.keyboardShortcut(.cancelAction).padding(8)
                }.frame(minWidth: 640, minHeight: 480)
            }
    }
}
