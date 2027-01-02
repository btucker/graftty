import Foundation

enum NewChat {
    static func helper(defaults: UserDefaults = .standard, app: URL = Bundle.main.bundleURL) -> String? {
        let tool = app.appendingPathComponent("Contents/Helpers/graftty").path
        return defaults.bool(forKey: SettingsKeys.newChatEnabled) && FileManager.default.isExecutableFile(atPath: tool) ? tool : nil
    }
}
