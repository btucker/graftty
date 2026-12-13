import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyCommandUI

@MainActor
struct ProjectCloneTerminalTests {
    @Test("@spec REMOTE-28.31: When the user types or resizes an idle clone terminal, the application shall wake the next poll without overlapping terminal requests.", .timeLimit(.minutes(1)))
    func inputWakesPoll() async throws {
        let terminal = ProjectCloneTerminal(pollInterval: .seconds(600))
        let id = UUID()
        let key = Data([97])
        var requests = [Data]()
        let response = try await terminal.run(id: id) { action in
            switch action {
            case .terminal(id, let input, _, _):
                requests.append(input)
                if requests.count == 1 {
                    Task { @MainActor in terminal.session.sendInput(key) }
                    return .projectSetup(.terminal(.init(bytes: Data(), exitStatus: nil)))
                }
                return .projectSetup(.terminal(.init(bytes: Data(), exitStatus: 0)))
            case .finish(id): return .ok
            default: throw CancellationError()
            }
        }
        guard case .ok = response else { Issue.record("Clone failed"); return }
        #expect(requests == [Data(), key])
    }
}
