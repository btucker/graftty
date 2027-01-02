import Foundation
@testable import Graftty
import GrafttyTestSupport
import Testing

@Suite("@spec CHAT-2.63: The application shall start a new Claude in Chat only after the user turns the new Chat on, and only if the app contains its command line tool.")
struct NewChatSettingTests {
    @Test(arguments: [(nil, true, false), (false, true, false), (true, true, true), (true, false, false)] as [(Bool?, Bool, Bool)])
    func theHelperIsUsedOnlyWhenTheNewChatIsOn(setting: Bool?, hasTool: Bool, isUsed: Bool) throws {
        let app = try makeTempDir(prefix: "new-chat"), suite = "new-chat-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: app)
        }
        let tool = app.appendingPathComponent("Contents/Helpers/graftty")
        if hasTool {
            try FileManager.default.createDirectory(at: tool.deletingLastPathComponent(), withIntermediateDirectories: true)
            #expect(FileManager.default.createFile(atPath: tool.path, contents: nil, attributes: [.posixPermissions: 0o755]))
        }
        if let setting { defaults.set(setting, forKey: SettingsKeys.newChatEnabled) }
        #expect(NewChat.helper(defaults: defaults, app: app) == (isUsed ? tool.path : nil))
    }
}
