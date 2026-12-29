import Foundation
import Testing
@testable import GrafttyCommandUI

@Suite("Automatic Add Worktree names")
struct WorktreeNameSuggestionTests {
    private actor UnresponsiveModel {
        private var reply: CheckedContinuation<String?, Never>?
        private var started: CheckedContinuation<Void, Never>?
        private var released = false
        private(set) var watchdogFired = false

        func generate() async -> String? {
            if released { return "late-result" }
            return await withCheckedContinuation {
                reply = $0
                started?.resume()
                started = nil
            }
        }

        func waitUntilStarted() async {
            if reply != nil || released { return }
            await withCheckedContinuation { started = $0 }
        }

        func release(watchdog: Bool = false) {
            watchdogFired = watchdogFired || watchdog
            released = true
            reply?.resume(returning: "late-result")
            reply = nil
            started?.resume()
            started = nil
        }
    }

    @Test("@spec GIT-5.40: When the user submits Add Worktree on Mac or mobile with a blank worktree name and a task description, the application shall request a task-specific on-device Apple Intelligence name without supplying the repository name, normalize it to lowercase kebab-case of at most four words and 40 characters, and use it for an unnamed new branch while preserving explicit worktree and branch names.")
    func blankNamesUseModelAndPreserveBranches() async throws {
        let names = try await WorktreeNameSuggestion.resolve(
            worktreeName: "  ", branchName: "", repositoryName: "App",
            taskDescription: "Fix login timeout", generate: { prompt in
                #expect(prompt.contains("Fix login timeout"))
                #expect(!prompt.contains("App"))
                return "`Fix_Login/Timeout!`\nExplanation"
            }
        )
        #expect(names.worktree == "fix-login-timeout")
        #expect(names.branch == names.worktree)
        for existing in [false, true] {
            let custom = try await WorktreeNameSuggestion.resolve(
                worktreeName: "", branchName: "feature/explicit", existing: existing,
                repositoryName: "App", taskDescription: "Fix login", generate: { _ in "Cedar Stream" }
            )
            #expect(custom.worktree == "cedar-stream")
            #expect(custom.branch == "feature/explicit")
        }
        let explicit = try await WorktreeNameSuggestion.resolve(
            worktreeName: "My-Worktree", branchName: "feature/Manual", repositoryName: "App",
            taskDescription: "Fix login", generate: { _ in
                Issue.record("An explicit name must bypass the model")
                return nil
            }
        )
        #expect(explicit.worktree == "My-Worktree")
        #expect(explicit.branch == "feature/Manual")
    }

    @Test("@spec GIT-5.51: When both worktree name and task description are blank, the application shall choose a short two-word local name without waiting for Apple Intelligence and avoid known collisions.")
    func blankTaskUsesLocalName() async throws {
        var reserved: Set<String> = []
        for _ in 0..<5 {
            let names = try await WorktreeNameSuggestion.resolve(
                worktreeName: "", branchName: "", repositoryName: "App", taskDescription: " \n ",
                reservedNames: reserved, generate: { _ in Issue.record("No text to summarize"); return nil }
            )
            #expect(names.automatic)
            #expect(names.branch == names.worktree)
            #expect(!reserved.contains(names.worktree))
            reserved.insert(names.worktree)
        }
    }

    @Test("@spec GIT-5.41: If Apple Intelligence is unavailable, fails, exceeds an eight-second generation budget, or returns no usable name, then the application shall use a brief unique kebab-case fallback; if name generation is cancelled, then the application shall stop submission.")
    func unavailableModelFallsBackAndCancellationStopsSubmission() async throws {
        struct Failure: Error {}
        let generators: [WorktreeNameSuggestion.Generator] = [
            { _ in nil }, { _ in throw Failure() }, { _ in "!!!" }, { _ in "" },
        ]
        var fallbacks: Set<String> = []
        for generate in generators {
            let names = try await WorktreeNameSuggestion.resolve(
                worktreeName: "", branchName: "", repositoryName: "App",
                taskDescription: "Fix login", generate: generate
            )
            #expect(names.worktree.hasPrefix("worktree-"))
            #expect(names.worktree.range(of: "^[a-z0-9]+(-[a-z0-9]+)*$", options: .regularExpression) != nil)
            #expect(names.worktree.count <= 40)
            #expect(names.branch == names.worktree)
            fallbacks.insert(names.worktree)
        }
        #expect(fallbacks.count == generators.count)
        await #expect(throws: CancellationError.self) {
            _ = try await WorktreeNameSuggestion.resolve(
                worktreeName: "", branchName: "", repositoryName: "App",
                taskDescription: "Fix login", generate: { _ in throw CancellationError() }
            )
        }
    }

    @Test("@spec GIT-5.50: When a generated worktree name repeats the repository name alongside at least two task words, the application shall omit the repository name before applying the length limits and use a numbered suffix for collisions.")
    func preservesTaskWords() async throws {
        let names = try await WorktreeNameSuggestion.resolve(
            worktreeName: "", branchName: "", repositoryName: "Sample-App", taskDescription: "Fix remote terminal resize",
            reservedNames: ["Remote-Terminal-Resize", "remote-terminal-resize-2/detail"],
            generate: { _ in "remote-sample-app-terminal-resize" }
        )
        #expect(names.worktree == "remote-terminal-resize-3")
        #expect(names.branch == names.worktree)
    }

    @Test("@spec GIT-5.75: If a generated worktree name only repeats an example from the naming prompt that the task does not mention, then the application shall reject it and build the name from the task's own words; if the task is about that example's subject, then the application shall keep the name.", arguments: [
        // Copied examples.
        ("Try it out", "search-focus-loss", "try-out"),
        ("Fix the login page", "search-focus-loss", "login-page"),
        ("Focus on the README typos", "search-focus-loss", "focus-readme-typos"),
        ("Check the build", "Tab-Drag-Reorder", "check-build"),
        ("Update the docs", "the-search-field-loses", "update-docs"),
        ("Hello", "android badge position", "hello"),
        ("Update the Sample-App release notes", "search-focus-loss", "update-release-notes"),
        // Words such as "the", "is" and "fix" do not tie a task to an example.
        ("The login page is broken", "The badge is misplaced on Android", "login-page-broken"),
        ("Let me upload files to S3", "Let me drag tabs to reorder them", "upload-files-s3"),
        ("Fix the login page", "fix-search-focus-loss", "login-page"),
        // Apostrophes and accents do not split a word.
        ("Can't open files", "search-focus-loss", "cant-open-files"),
        ("The page doesn\u{2019}t load", "search-focus-loss", "page-doesnt-load"),
        ("R\u{E9}organiser les menus", "search-focus-loss", "reorganiser-les-menus"),
        // Real tasks about the same subjects.
        ("The search field loses focus", "search-focus-loss", "search-focus-loss"),
        ("Typing in search drops keyboard focus", "search-focus-loss", "search-focus-loss"),
        ("Reordering tabs is broken", "tab-drag-reorder", "tab-drag-reorder"),
        ("Badges overlap the title on Android", "android-badge-position", "android-badge-position"),
        // An ordinary name that shares a word with an example.
        ("Speed up search", "search-index-speed", "search-index-speed"),
    ])
    func copiedExamplesFallBackToTheTask(task: String, reply: String, expected: String) async throws {
        let names = try await WorktreeNameSuggestion.resolve(
            worktreeName: "", branchName: "", repositoryName: "Sample-App",
            taskDescription: task, generate: { _ in reply }
        )
        #expect(names.worktree == expected)
        #expect(names.branch == expected)
    }

    @Test("A task without usable words gets the unique fallback name, and a name built from the task still avoids collisions")
    func copiedExampleFallbackLimits() async throws {
        let unnamed = try await WorktreeNameSuggestion.resolve(
            worktreeName: "", branchName: "", repositoryName: "App",
            taskDescription: "\u{76F4}\u{3057}\u{3066}", generate: { _ in "search-focus-loss" }
        )
        #expect(unnamed.worktree.hasPrefix("worktree-"))
        let taken = try await WorktreeNameSuggestion.resolve(
            worktreeName: "", branchName: "", repositoryName: "App", taskDescription: "Check the build",
            reservedNames: ["check-build"], generate: { _ in "search-focus-loss" }
        )
        #expect(taken.worktree == "check-build-2")
    }

    @Test func numberedNamesStayWithinBothLimits() async throws {
        for name in ["one-two-three-four", String(repeating: "a", count: 40)] {
            let names = try await WorktreeNameSuggestion.resolve(
                worktreeName: "", branchName: "custom", repositoryName: "App", taskDescription: "Fix login",
                reservedNames: [name], generate: { _ in name }
            )
            #expect(names.worktree.hasSuffix("-2"))
            #expect(names.worktree.count <= 40)
            #expect(names.worktree.split(separator: "-").count <= 4)
            #expect(names.branch == "custom")
        }
    }

    @Test("Known names reject automatic collisions while explicit names remain unchanged")
    func generatedNamesAvoidKnownCollisions() async throws {
        let reserved: Set<String> = ["Fix-Login", "custom-directory"]
        for reply in ["fix-login", "custom-directory"] {
            let names = try await WorktreeNameSuggestion.resolve(
                worktreeName: "", branchName: "", repositoryName: "App", taskDescription: "Fix login",
                reservedNames: reserved, generate: { _ in reply }
            )
            #expect(names.worktree == reply + "-2")
            #expect(names.branch == names.worktree)
        }
        let explicit = try await WorktreeNameSuggestion.resolve(
            worktreeName: "custom-directory", branchName: "feature/explicit", repositoryName: "App",
            taskDescription: "Fix login", reservedNames: reserved, generate: { _ in
                Issue.record("Explicit names must bypass generation and collision fallback")
                return nil
            }
        )
        #expect(explicit.worktree == "custom-directory")
        #expect(explicit.branch == "feature/explicit")
    }

    @Test("Timeout and cancellation return even when the model ignores cancellation", arguments: [false, true])
    func unresponsiveModelDoesNotHoldSubmission(cancelling: Bool) async throws {
        let model = UnresponsiveModel()
        let task = Task {
            try await WorktreeNameSuggestion.resolve(
                worktreeName: "", branchName: "", repositoryName: "App", taskDescription: "Fix login",
                timeout: cancelling ? .seconds(60) : .milliseconds(10),
                generate: { _ in await model.generate() }
            )
        }
        // Release a broken implementation too, so a regression fails rather than hangs.
        let watchdog = Task {
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            await model.release(watchdog: true)
        }
        await model.waitUntilStarted()
        if cancelling {
            task.cancel()
            await #expect(throws: CancellationError.self) { _ = try await task.value }
        } else {
            let names = try await task.value
            #expect(names.worktree.hasPrefix("worktree-"))
        }
        #expect(await !model.watchdogFired)
        watchdog.cancel()
        await model.release()
    }

    @Test("A slow model falls back and a cancelled submission never falls back")
    func slowModelAndCancelledTask() async throws {
        let names = try await WorktreeNameSuggestion.resolve(
            worktreeName: "", branchName: "", repositoryName: "App", taskDescription: "Fix login",
            timeout: .milliseconds(1), generate: { _ in
                try await Task.sleep(for: .seconds(60))
                return "too-late"
            }
        )
        #expect(names.worktree.hasPrefix("worktree-"))
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await WorktreeNameSuggestion.resolve(
                worktreeName: "", branchName: "", repositoryName: "App", taskDescription: "Fix login",
                generate: { _ in Issue.record("Cancelled submission ran the model"); return nil }
            )
        }
        await #expect(throws: CancellationError.self) { _ = try await task.value }
    }

    @Test("Blank worktree and new branch can submit; existing branches still require selection")
    func submissionPolicy() {
        #expect(WorktreeNameSuggestion.canSubmit(worktreeName: "", branchName: "", existing: false))
        #expect(WorktreeNameSuggestion.canSubmit(worktreeName: "", branchName: "feature", existing: true))
        #expect(!WorktreeNameSuggestion.canSubmit(worktreeName: "", branchName: "", existing: true))
        #expect(!WorktreeNameSuggestion.canSubmit(worktreeName: "feature", branchName: "", existing: false))
    }

    @Test("Generated names are bounded and cannot introduce Git ref or path syntax")
    func normalizesGeneratedNames() {
        #expect(WorktreeNameSuggestion.normalized("../../Fix AUTH.lock@{oops}//") == "fix-auth-lock-oops")
        #expect(WorktreeNameSuggestion.normalized("one two three four five") == "one-two-three-four")
        #expect(WorktreeNameSuggestion.normalized(String(repeating: "A", count: 100)) == String(repeating: "a", count: 40))
        #expect(WorktreeNameSuggestion.normalized("\n\"Cedar Stream\"\n") == "cedar-stream")
        #expect(WorktreeNameSuggestion.normalized("🎉") == nil)
    }
}
