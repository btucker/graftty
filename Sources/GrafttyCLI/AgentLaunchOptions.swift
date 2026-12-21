import ArgumentParser
import GrafttyKit

struct AgentLaunchOptions: ParsableArguments {
    @Option(help: "Provider model ID for this launch, or default to use the provider setting")
    var model: String?

    @Option(help: "Reasoning effort for this launch, or default to use the provider setting")
    var effort: String?

    @Option(help: "Apply the host's delegation preferences for implementation, review, research or lightweight")
    var role: String?

    var selection: AgentLaunchSelection? {
        AgentLaunchSelection(model: model, effort: effort, role: role)
    }

    func validateAgentLaunch(enabled: Bool = true) throws {
        if selection != nil && !enabled {
            throw ValidationError("--model, --effort and --role require an agent launch")
        }
        if let error = WorktreeAgentLaunchCommand.modelError(model) { throw ValidationError(error) }
    }

    func apply(to request: inout AgentControlRequest) {
        request.model = model
        request.effort = effort
        request.role = role
    }
}
