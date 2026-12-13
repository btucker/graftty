#if GRAFTTY_BROWSER_CONTROL_FIXTURE
import GrafttyProtocol
import SwiftUI
import UniformTypeIdentifiers
@testable import GrafttyMobileKit

/// Exercises the production sheet with disposable repository responses and a local request receiver.
@MainActor
struct AddWorktreeFixture: View {
    @State private var showingSheet = true
    @State private var setupCount = 0
    @State private var prompted = false
    @State private var terminalInput = Data()
    @State private var studioLoads = 0
    @State private var studioMissing = false
    @State private var lateStudioFailures = 0
    @State private var pendingStudioLoad: CheckedContinuation<Void, Never>?
    @State private var receipts: [Receipt] = []
    @State private var openedMigration: String?

    static let project = "Fieldnotes"
    static let lastHostKey = "addWorktree.lastHost.\(project)"
    private static let desk = Host(label: "Desk Mac", baseURL: URL(string: "https://fixture.invalid")!, remoteDeviceID: .init(value: "desk"))
    private static let studio = Host(label: "Studio Mac", baseURL: URL(string: "https://fixture.invalid")!)
    private static let runner = Host(label: "Build runner", baseURL: URL(string: "https://fixture.invalid")!, remoteDeviceID: .init(value: "runner"))
    private let transferID = UUID()
    private let fixtureBundle = Data("fixture bundle".utf8)
    private let arguments = ProcessInfo.processInfo.arguments
    private var originKey: String { arguments.contains("--migration") ? "ssh://git@fixture.invalid/fieldnotes" : "github.com/example/fieldnotes" }
    private var routes: [AddWorktreeSheetView.Route] {
        let second = arguments.contains("--empty-runner") ? Self.runner : Self.studio
        var hosts = arguments.contains("--studio-only") ? [second] : [Self.desk, second]
        if studioMissing { hosts.removeAll { $0 == Self.studio } }
        return hosts.map { host in
            if host == Self.runner {
                return .init(choice: .init(setupHost: .init(value: "runner"), host: host.label, availability: .reachable),
                             host: host, provider: { nil }, repositoryID: nil)
            }
            let repositoryID = host.id == Self.desk.id ? "/desk/fieldnotes" : "/studio/fieldnotes"
            return .init(
                choice: .init(id: host.label, host: host.label, path: repositoryID, availability: .reachable),
                host: host,
                provider: { nil },
                repositoryID: repositoryID
            )
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Button("Add Worktree") { showingSheet = true }
                Text("Setups: \(setupCount)")
                Text("Requests: \(receipts.count)")
                if let openedMigration { Text(openedMigration) }
                ForEach(receipts.indices, id: \.self) { index in
                    Text(receipts[index].summary)
                }
            }
            .navigationTitle(Self.project)
            .onAppear {
                guard arguments.contains("--prompt-paste") else { return }
                func image(_ width: CGFloat) -> NSItemProvider {
                    let renderer = UIGraphicsImageRenderer(size: CGSize(width: width, height: 10))
                    return NSItemProvider(object: renderer.image { context in
                        context.fill(CGRect(x: 0, y: 0, width: width, height: 10))
                    })
                }
                let file = NSItemProvider(item: Data("sample".utf8) as NSData, typeIdentifier: UTType.pdf.identifier)
                file.suggestedName = "Sketch.pdf"
                let items: [NSItemProvider]
                if arguments.contains("--file-only") {
                    items = [file]
                } else if arguments.contains("--image-only") {
                    items = [image(20)]
                } else {
                    items = [NSItemProvider(object: "Compare\nthese" as NSString), image(10), file, image(20)]
                }
                UIPasteboard.general.setItemProviders(items, localOnly: true, expirationDate: nil)
            }
        }
        .sheet(isPresented: $showingSheet, onDismiss: finishPendingStudioLoad) {
            AddWorktreeSheetView(
                targets: [.init(id: Self.project, name: Self.project, routes: routes, originKey: originKey)],
                initialProjectID: Self.project,
                send: { route, request in
                    switch request {
                    case .listRepositories: return .repositories(try await repositories(route))
                    case .projectSetup where arguments.contains("--old-runner"), .setupProject where arguments.contains("--old-runner"):
                        return .error(code: "malformed-request", message: "Unknown request type", forceAllowed: false, shortStatus: nil)
                    case .projectSetup(.clone) where route.host == Self.runner:
                        return .projectSetup(.started(transferID))
                    case .projectSetup(.terminal(_, let input, _, _)) where route.host == Self.runner:
                        terminalInput.append(input)
                        if !prompted {
                            prompted = true
                            return .projectSetup(.terminal(.init(bytes: Data("Username: ".utf8), exitStatus: nil)))
                        }
                        let line = String(decoding: terminalInput, as: UTF8.self)
                        let entered = line.contains("fixture-user\r") || line.contains("fixture-user\n")
                        return .projectSetup(.terminal(.init(bytes: Data(), exitStatus: entered ? 0 : nil)))
                    case .projectSetup(.check(let setup)) where route.host == Self.runner:
                        let expectedOrigin = arguments.contains("--migration") ? "git@fixture.invalid:fieldnotes.git" : "https://github.com/example/fieldnotes"
                        guard setup.origin == expectedOrigin, setup.agents == [.claude], setup.expectedOriginKey == originKey, setup.copyClaudeProfile == true
                        else { throw URLError(.badURL) }
                        return .ok
                    case .projectSetup(.exportEnvironment("/desk/fieldnotes", _, _)) where route.host == Self.desk:
                        return .projectSetup(.exportedEnvironment(transferID, .init(size: fixtureBundle.count, sha256: String(repeating: "1", count: 64))))
                    case .projectSetup(.receiveEnvironment("/runner/fieldnotes", _, _)) where route.host == Self.runner:
                        return .projectSetup(.started(transferID))
                    case .projectSetup(.installEnvironment(transferID)) where route.host == Self.runner:
                        return .ok
                    case .projectSetup(.claudeProfile(.export("/desk/fieldnotes", _))) where route.host == Self.desk:
                        return .projectSetup(.claudeProfile(transferID, .init(size: fixtureBundle.count, sha256: String(repeating: "1", count: 64))))
                    case .projectSetup(.claudeProfile(.receive("/runner/fieldnotes", _, _))) where route.host == Self.runner:
                        return .projectSetup(.started(transferID))
                    case .projectSetup(.claudeProfile(.install)) where route.host == Self.runner:
                        return .ok
                    case .projectSetup(.conversations(.worktrees("/desk/fieldnotes", _))) where route.host == Self.desk:
                        return .projectSetup(.conversations(.worktrees([.init(path: "/desk/trees/trail", branch: "trail")])))
                    case .projectSetup(.conversations(.inventory)) where route.host == Self.desk:
                        let history = NativeConversation(provider: .antigravity, sessionID: "fixture", assignmentID: nil,
                            name: "Earlier agent", issue: "This Antigravity history cannot be resumed.")
                        return .projectSetup(.conversations(.inventory(commit: String(repeating: "a", count: 40), rows: [history])))
                    case .projectSetup(.conversations(.branch)) where route.host == Self.runner:
                        return .ok
                    case .create("/runner/fieldnotes", "trail", "trail", .local, false, _) where route.host == Self.runner:
                        return .created(worktreeID: "/runner/worktrees/trail", paneID: "fixture")
                    case .projectSetup(.conversations(.destination("/runner/worktrees/trail", "trail", _))) where route.host == Self.runner:
                        return .projectSetup(.conversations(.destination(transferID)))
                    case .projectSetup(.export(let repository, _)) where route.host == Self.desk && repository == "/desk/fieldnotes":
                        return .projectSetup(.exported(transferID, .init(branch: "main", commit: String(repeating: "a", count: 40), size: fixtureBundle.count)))
                    case .projectSetup(.read(_, 0)) where route.host == Self.desk:
                        return .projectSetup(.bytes(fixtureBundle))
                    case .projectSetup(.receive) where route.host == Self.runner:
                        return .projectSetup(.started(transferID))
                    case .projectSetup(.append(_, 0, let bytes)) where route.host == Self.runner && bytes == fixtureBundle:
                        return .ok
                    case .projectSetup(.close):
                        return .ok
                    case .projectSetup(.finish) where route.host == Self.runner:
                        setupCount += 1
                        var result = RemoteRepositoryInfo(id: "/runner/fieldnotes", displayName: Self.project, origin: nil,
                                                    defaultBranchStatus: nil, branches: [])
                        result.supportsRunnerClaudeProfile = true
                        result.supportsRunnerEnvironment = true
                        return .repositories([result])
                    default: throw URLError(.badServerResponse)
                    }
                },
                onMigrated: { host, path in openedMigration = "Opened \(host.label) \(path)" }
            ) { submission in
                let lateFailures = arguments.contains("--studio-late-error") ? lateStudioFailures : nil
                receipts.append(Receipt(submission, lateStudioFailures: lateFailures))
            }
            .safeAreaInset(edge: .bottom) {
                if studioMissing {
                    Button("Restore Studio Mac") { studioMissing = false }
                }
            }
        }
    }

    private func repositories(_ route: AddWorktreeSheetView.Route) async throws -> [RemoteRepositoryInfo] {
        let studio = route.host.id == Self.studio.id
        if studio {
            studioLoads += 1
            if arguments.contains("--refresh-studio"), studioLoads == 1 {
                studioMissing = true
                return []
            }
            if arguments.contains("--studio-late-error") {
                // Hold the response until Desk is selected, even if the task is cancelled.
                await withCheckedContinuation { continuation in
                    pendingStudioLoad = continuation
                }
                lateStudioFailures += 1
                throw URLError(.cannotConnectToHost)
            }
            if arguments.contains("--studio-unavailable") || (arguments.contains("--studio-recovers") && studioLoads == 1) {
                throw URLError(.cannotConnectToHost)
            }
        } else {
            finishPendingStudioLoad()
        }
        let branches = (studio ? ["main"] : ["main", "receipt-format"]).map { name in
            RemoteRepositoryInfo.Branch(
                name: name, source: name == "main" ? .local : .remoteOnly, lastCommitDate: .distantPast,
                mountedWorktreeID: nil, pullRequest: nil
            )
        }
        guard let repositoryID = route.repositoryID else { return [] }
        return [.init(id: repositoryID, displayName: Self.project, origin: nil, defaultBranchStatus: nil, branches: branches)]
    }

    private func finishPendingStudioLoad() {
        let continuation = pendingStudioLoad
        pendingStudioLoad = nil
        continuation?.resume()
    }

    private struct Receipt {
        let summary: String

        init(_ submission: AddWorktreeSheetView.Submission, lateStudioFailures: Int?) {
            let request = submission.request
            var fields = [
                submission.route.host.label, request.repoPath, request.worktreeName, request.branchName,
                request.existing ? "existing" : "new", submission.existingSource?.rawValue ?? "none",
                request.agent.provider ?? "default", request.agent.taskDescription.isEmpty ? "none" : request.agent.taskDescription,
            ]
            for data in request.agent.promptImages {
                let size = UIImage(data: data)?.size ?? .zero
                fields.append(size.width > size.height ? "wide" : "square")
            }
            for file in request.agent.promptFiles {
                fields.append(file.name + " " + String(decoding: file.data, as: UTF8.self))
            }
            if let lateStudioFailures {
                fields.append("Late Studio failures at Create: \(lateStudioFailures)")
            }
            summary = fields.joined(separator: " | ")
        }
    }
}
#endif
