import Foundation
import Testing
@testable import GrafttyProtocol

struct ViewerAgentLaunchTests {
    @Test("@spec GIT-5.6: When local Add Worktree succeeds, the application shall adopt the resolved branch, start watchers and divergence tracking, start the first pane, mark the worktree running, and select it only if the agent has no initial prompt or the user chose a shell.")
    func selectionAfterCreation() {
        #expect(WorktreeAgentConfiguration().shouldSelectAfterCreation)
        #expect(WorktreeAgentConfiguration(taskDescription: " \n ").shouldSelectAfterCreation)
        #expect(!WorktreeAgentConfiguration(taskDescription: "Fix the tests").shouldSelectAfterCreation)
        #expect(!WorktreeAgentConfiguration(promptImages: [Data([1])]).shouldSelectAfterCreation)
        #expect(!WorktreeAgentConfiguration(promptFiles: [.init(name: "notes", data: Data())]).shouldSelectAfterCreation)
        var shell = WorktreeAgentConfiguration(taskDescription: "Unused draft")
        shell.launchAgent = false
        #expect(shell.shouldSelectAfterCreation)
    }

    @Test("@spec GIT-5.49: When a mobile worktree prompt includes files, the application shall send their names and bytes with the draft, require a host that supports files, and give the first agent turn private host paths for those files.")
    func promptFilesRequireAnUpdatedHost() throws {
        let json = Data(#"{"taskDescription":"Read", "promptFiles":[{"name":"notes.txt","data":"YWJj"}]}"#.utf8)
        let agent = try JSONDecoder().decode(WorktreeAgentConfiguration.self, from: json)
        #expect(agent.promptFiles == [.init(name: "notes.txt", data: Data("abc".utf8))])
        let request = WorktreeManagementRequest.create(repositoryID: "repo", worktreeName: "files",
            branchName: "files", existingSource: nil, agent: agent)
        let data = try JSONEncoder().encode(request)
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["type"] as? String == "create_with_prompt_files")
        #expect(try JSONDecoder().decode(WorktreeManagementRequest.self, from: data) == request)
    }

    @Test func promptFilesShareTheImageBudget() {
        let file = WorktreePromptFile(name: "a.pdf", data: Data([1]))
        #expect(WorktreeAgentConfiguration.attachmentError(images: [Data(count: WorktreeAgentConfiguration.maximumPromptImageBytes)], files: [file]) != nil)
        #expect(WorktreeAgentConfiguration.attachmentError(images: [], files: Array(repeating: file, count: 9)) != nil)
        #expect(WorktreeAgentConfiguration(promptFiles: [file]).initialPrompt != nil)
    }

    @Test("@spec GIT-5.37: When a worktree creation request specifies an agent or task, the application shall use a distinct request type so older hosts reject the request rather than silently discard its configuration.")
    func configuredCreationUsesDistinctRequestType() throws {
        for agent in [WorktreeAgentConfiguration(provider: "claude"), .init(taskDescription: "Fix this.\nThen test.")] {
            let request = WorktreeManagementRequest.create(repositoryID: "repo", worktreeName: "feature",
                branchName: "feature", existingSource: nil, agent: agent)
            let data = try JSONEncoder().encode(request)
            let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(object["type"] as? String == "create_with_agent")
            #expect(try JSONDecoder().decode(WorktreeManagementRequest.self, from: data) == request)
        }
        let legacy = WorktreeManagementRequest.create(repositoryID: "repo", worktreeName: "feature",
            branchName: "feature", existingSource: nil)
        let object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(legacy)) as? [String: Any])
        #expect(object["type"] as? String == "create")
    }

    @Test("@spec GIT-5.46: When the user pastes images into the initial worktree prompt on Mac or mobile, the application shall preserve the images in order with the optional text and send them to the owning host for the first agent turn.")
    func promptImagesRoundTripAndRequireAnUpdatedHost() throws {
        let agent = WorktreeAgentConfiguration(taskDescription: "Use these screenshots.\n",
            promptImages: [Data([1, 2]), Data([3, 4])])
        let request = WorktreeManagementRequest.create(repositoryID: "repo", worktreeName: "feature",
            branchName: "feature", existingSource: nil, agent: agent)
        let data = try JSONEncoder().encode(request)
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["type"] as? String == "create_with_prompt_images")
        #expect(try JSONDecoder().decode(WorktreeManagementRequest.self, from: data) == request)
        #expect(WorktreeAgentConfiguration(promptImages: agent.promptImages).initialPrompt != nil)
    }

    @Test func maximumPromptImagesFitTheRelayQueue() throws {
        let bytes = WorktreeAgentConfiguration.maximumPromptImageBytes
        let image = Data(repeating: 0xff, count: bytes)
        #expect(WorktreeAgentConfiguration.promptImageSizeError([image]) == nil)
        #expect(WorktreeAgentConfiguration.promptImageSizeError([image, Data([1])]) != nil)
        let request = WorktreeManagementRequest.create(repositoryID: "repo", worktreeName: "images",
            branchName: "images", existingSource: nil, agent: .init(promptImages: [image]))
        // Leave space in the 8 MiB relay queue for SSH framing and other writes.
        #expect(try JSONEncoder().encode(request).count < 7 * 1024 * 1024)
    }

    @Test("@spec GIT-5.35: When a client creates a worktree with an agent choice and optional task description, the application shall preserve the provider and exact multiline description across transport and use the destination's default agent when the provider is omitted.")
    func creationPreservesAgentAndTask() throws {
        let prompt = "Fix the tests.\nKeep $(literal syntax).\n"
        for provider in [nil, "codex", "claude"] as [String?] {
            var agent: [String: Any] = ["taskDescription": prompt]
            agent["provider"] = provider
            let object: [String: Any] = ["type": "create", "repositoryID": "repo", "worktreeName": "feature",
                "branchName": "feature", "agent": agent]
            let request = try JSONDecoder().decode(WorktreeManagementRequest.self, from: JSONSerialization.data(withJSONObject: object))
            let result = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any])
            let encoded = try #require(result["agent"] as? [String: Any])
            #expect(encoded["provider"] as? String == provider)
            #expect(encoded["taskDescription"] as? String == prompt)
            #expect(result["launchDefaultAgent"] as? Bool == true)
        }
    }

    @Test("@spec AGENT-6.148: When a paired viewer adds an agent, the application shall round-trip the worktree identity, optional provider, and stable launch operation ID independently of any existing pane.", arguments: ["codex", "claude", nil] as [String?])
    func launchWithoutPaneRoundTrips(provider: String?) throws {
        var object: [String: Any] = ["type": "add_agent", "worktreeID": "opaque-worktree", "operationID": UUID().uuidString]
        object["provider"] = provider
        let request = try JSONDecoder().decode(WorktreeManagementRequest.self, from: JSONSerialization.data(withJSONObject: object))
        let encoded = try JSONEncoder().encode(request)
        let result = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: String])
        #expect(result == object as? [String: String])
        #expect(try JSONDecoder().decode(WorktreeManagementRequest.self, from: encoded) == request)
    }

    @Test("@spec IOS-9.18: When a paired client creates a worktree, the application shall request its host's default agent as the first session unless the request explicitly selects shell-only creation.")
    func creationCarriesDefaultAgentIntent() throws {
        for launch in [false, true] {
            let object: [String: Any] = ["type": "create", "repositoryID": "repo", "worktreeName": "feature",
                "branchName": "feature", "launchDefaultAgent": launch]
            let request = try JSONDecoder().decode(WorktreeManagementRequest.self, from: JSONSerialization.data(withJSONObject: object))
            let encoded = try JSONEncoder().encode(request)
            let result = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
            #expect(result["launchDefaultAgent"] as? Bool == launch)
        }
        let old = Data(#"{"type":"create","repositoryID":"repo","worktreeName":"feature","branchName":"feature"}"#.utf8)
        let request = try JSONDecoder().decode(WorktreeManagementRequest.self, from: old)
        let result = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any])
        #expect(result["launchDefaultAgent"] as? Bool == true)
    }

    @Test func shellOnlyCreationOmitsTheUnusedAgentDraft() throws {
        let draft = WorktreeAgentConfiguration(provider: "codex", taskDescription: "private draft", promptImages: [Data([1])],
                                               promptFiles: [.init(name: "private.txt", data: Data([2]))])
        let request = WorktreeManagementRequest.create(repositoryID: "repo", worktreeName: "task", branchName: "task",
                                                      existingSource: nil, launchDefaultAgent: false, agent: draft)
        let data = try JSONEncoder().encode(request)
        let result = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(result["type"] as? String == "create")
        #expect(result["launchDefaultAgent"] as? Bool == false)
        #expect(result["agent"] == nil)
    }
}
