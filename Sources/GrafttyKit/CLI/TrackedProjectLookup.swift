package enum TrackedProjectLookup {
    static let originSelector = "Git origin"

    /// Whether a host's reply says it has no checkout of the requested origin.
    /// Hosts report this as text, so released versions depend on this wording.
    package static func isUnknownOrigin(_ message: String) -> Bool {
        message.hasPrefix("Unknown destination \(originSelector).")
    }

    package static func resolve(_ project: String, in repos: [RepoEntry]) throws -> RepoEntry {
        let matches = repos.filter {
            project.hasPrefix("/") ? $0.path == project : $0.displayName == project
        }
        return try requireUnique(matches, selector: "project '\(project)'", in: repos)
    }

    static func requireUnique(_ matches: [RepoEntry], selector: String, in repos: [RepoEntry]) throws -> RepoEntry {
        guard matches.count == 1 else {
            let choices = repos.map { "\($0.displayName): \($0.path)" }.sorted().joined(separator: ", ")
            let reason = matches.isEmpty ? "Unknown" : "Ambiguous"
            throw LookupError(description: "\(reason) destination \(selector). Use --project with an exact name or absolute path. Available projects: \(choices.isEmpty ? "none" : choices)")
        }
        return matches[0]
    }

    struct LookupError: Error, CustomStringConvertible {
        let description: String
    }
}
