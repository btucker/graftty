import Foundation
import GrafttyProtocol

/// What one agent's connection implements.
public protocol ConversationConnection: Actor {
    func start() async throws -> AsyncStream<ConversationEvent>
    func perform(_ command: ConversationCommand) async -> ConversationOutcome
    /// The full output, diff or image of a record, from a byte offset.
    func detail(_ recordID: String, offset: Int) async -> Data?
    func stop() async
}
