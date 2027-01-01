#if os(macOS)
import Foundation
import GrafttyProtocol

/// Everything that would type text into the pane of a Claude that runs in Chat comes through here.
public enum PaneTextDelivery {
    static let isWaiting = "The agent in this pane is waiting for an answer. Answer it in Graftty."

    public static func deliver(_ text: String, to session: String) async -> ConversationOutcome {
        await deliver(text, id: UUID().uuidString.lowercased(), by: .user, to: session)
    }

    /// The same `id` is delivered once.
    static func deliver(_ text: String, id: String, by author: ChatHelperQueue.Author, to session: String,
                        stateDirectory: URL = AppState.defaultDirectory) async -> ConversationOutcome {
        await deliver(text, id: id, by: author) { try await HelperLink.open(sessionID: session, stateDirectory: stateDirectory) }
    }

    static func deliver(_ text: String, id: String, by author: ChatHelperQueue.Author, patience: Duration = .seconds(10),
                        open: HelperLink.Open) async -> ConversationOutcome {
        let link: HelperLink
        do { link = try await open() } catch let error as POSIXError where [.ENOENT, .ECONNREFUSED].contains(error.code) {
            return .refused("Claude no longer runs in Chat.")
        } catch HelperSocketError.refusedByHelper {
            return .refused(ClaudeDirectConnection.wasReplaced)
        } catch {
            return .refused("Claude doesn't respond right now. Try again.")
        }
        // Closing the link ends the wait below.
        let deadline = Task {
            guard (try? await Task.sleep(for: patience, clock: .suspending)) != nil else { return }
            link.close()
        }
        defer {
            deadline.cancel()
            link.close()
        }
        let request = UUID()
        var isGiven = false
        func send(_ message: some Encodable) { if let line = try? JSONEncoder().encode(message) { link.send(line) } }
        send(HelperCoreRequest.state)
        for await line in link.lines {
            if !isGiven, let state = try? JSONDecoder().decode(HelperCoreState.self, from: line) {
                guard state.openAsks.isEmpty else { return .refused(isWaiting) }
                isGiven = true
                send(ChatHelperRequest(perform: .init(
                    id: request, command: .send(id: id, text: text, files: [], images: [], afterThisTurn: false), author: author)))
            } else if let reply = try? JSONDecoder().decode(ChatHelperReply.self, from: line) {
                if let performed = reply.performed, performed.id == request { return performed.outcome }
                if reply.isUnsupported == true { return .refused("This Claude was started by another version of Graftty. Start it again to send it text.") }
            }
        }
        return isGiven ? .uncertain : .refused("Claude doesn't respond right now. Try again.")
    }
}
#endif
