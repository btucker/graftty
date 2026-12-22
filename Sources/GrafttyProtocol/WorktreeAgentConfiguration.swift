import Foundation

public struct WorktreePromptFile: Codable, Equatable, Sendable {
    public let name: String
    public let data: Data

    public init(name: String, data: Data) {
        self.name = name
        self.data = data
    }

    public static func validName(_ name: String) -> Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && name != "." && name != ".." && name.utf8.count <= 255
            && name.rangeOfCharacter(from: .controlCharacters.union(.newlines).union(CharacterSet(charactersIn: "/\\:"))) == nil
    }
}

/// @spec GIT-5.35
/// When a client creates a worktree with an agent choice and optional task description, the application shall preserve the provider and exact multiline description across transport and use the destination's default agent when the provider is omitted.
public struct WorktreeAgentConfiguration: Codable, Equatable, Sendable {
    public static let maximumPromptImageCount = 8
    // Paired hosts send one JSON frame. Base64 and slash escaping must fit
    // the 8 MiB WebRTC send queue with room for the prompt and SSH framing.
    public static let maximumPromptImageBytes = 5 * 1024 * 1024 / 2

    public var launchAgent = true
    /// Only the blank-name UI flow opts in to an agent display name with the first drawing.
    public var automaticWorktreeName = false
    /// The current choice came from `applyHostDefault`, not from the user. Never sent.
    public var choseForHost = false
    /// nil selects the owning host's configured default when launching an agent.
    public var provider: String?
    public var model: String?
    public var taskDescription: String
    public var promptImages: [Data]
    public var promptFiles: [WorktreePromptFile]

    public init(provider: String? = nil, model: String? = nil, taskDescription: String = "", promptImages: [Data] = [],
                promptFiles: [WorktreePromptFile] = []) {
        self.provider = provider
        self.model = model
        self.taskDescription = taskDescription
        self.promptImages = promptImages
        self.promptFiles = promptFiles
    }

    /// A new container may have no default provider configured.
    public mutating func selectInstalledAgent(_ installed: Set<TeamHookRuntime>) {
        dropHostChoice()
        guard launchAgent, provider == nil else { return }
        provider = TeamHookRuntime.allCases.first(where: installed.contains)?.rawValue
        launchAgent = provider != nil
    }

    /// Choose for the user only when the host has no default to offer, and drop
    /// that choice when another host or a newer answer makes it unnecessary.
    public mutating func applyHostDefault(_ hostDefault: TeamHookRuntime?, installed: Set<TeamHookRuntime>?) {
        dropHostChoice()
        guard launchAgent, provider == nil, hostDefault == nil, let installed else { return }
        selectInstalledAgent(installed)
        choseForHost = true
    }

    /// A choice made for the previous host is not the user's, unless they gave it a model.
    private mutating func dropHostChoice() {
        if choseForHost, model == nil {
            launchAgent = true
            provider = nil
        }
        choseForHost = false
    }

    public static func modelError(_ model: String?) -> String? {
        guard let model else { return nil }
        guard model.utf8.count <= 512, !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !model.hasPrefix("-"), model.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else {
            return "--model requires a nonblank model ID of at most 512 UTF-8 bytes without control characters or a leading dash"
        }
        return nil
    }

    public var initialPrompt: String? {
        if !taskDescription.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return taskDescription }
        if !promptFiles.isEmpty { return "Review the attachments." }
        return promptImages.isEmpty ? nil : "Review the attached images."
    }

    /// A shell or an agent without a first task needs input from the user.
    public var shouldSelectAfterCreation: Bool {
        !launchAgent || initialPrompt == nil
    }

    public static func promptImageSizeError(_ images: [Data]) -> String? {
        attachmentError(images: images, files: [])
    }

    public static func attachmentError(images: [Data], files: [WorktreePromptFile]) -> String? {
        guard images.count + files.count <= maximumPromptImageCount else {
            return "Attach up to \(maximumPromptImageCount) items."
        }
        guard files.allSatisfy({ WorktreePromptFile.validName($0.name) }) else {
            return "An attachment has an invalid file name."
        }
        var remaining = maximumPromptImageBytes
        for data in images + files.map(\.data) {
            guard data.count <= remaining else { return "Attachments must total 2.5 MB or less." }
            remaining -= data.count
        }
        return nil
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        launchAgent = try c.decodeIfPresent(Bool.self, forKey: .launchAgent) ?? true
        automaticWorktreeName = try c.decodeIfPresent(Bool.self, forKey: .automaticWorktreeName) ?? false
        provider = try c.decodeIfPresent(String.self, forKey: .provider)
        model = try c.decodeIfPresent(String.self, forKey: .model)
        taskDescription = try c.decodeIfPresent(String.self, forKey: .taskDescription) ?? ""
        promptImages = try c.decodeIfPresent([Data].self, forKey: .promptImages) ?? []
        promptFiles = try c.decodeIfPresent([WorktreePromptFile].self, forKey: .promptFiles) ?? []
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        if !launchAgent { try c.encode(false, forKey: .launchAgent) }
        if automaticWorktreeName { try c.encode(true, forKey: .automaticWorktreeName) }
        try c.encodeIfPresent(provider, forKey: .provider)
        try c.encodeIfPresent(model, forKey: .model)
        try c.encode(taskDescription, forKey: .taskDescription)
        if !promptImages.isEmpty { try c.encode(promptImages, forKey: .promptImages) }
        if !promptFiles.isEmpty { try c.encode(promptFiles, forKey: .promptFiles) }
    }

    private enum CodingKeys: String, CodingKey { case launchAgent, automaticWorktreeName, provider, model, taskDescription, promptImages, promptFiles }
}
