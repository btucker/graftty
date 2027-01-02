/// Lets calls that wait at the same time share one run. Each call gets a run that began after it.
actor SharedNextRun<Value: Sendable> {
    private let run: @Sendable () async -> Value
    private var current: Task<Value, Never>?
    private var next: Task<Value, Never>?

    init(_ run: @escaping @Sendable () async -> Value) { self.run = run }

    func value() async -> Value {
        if let next { return await next.value }
        let earlier = current
        let task = Task {
            _ = await earlier?.value
            return await start()
        }
        next = task
        return await task.value
    }

    private func start() async -> Value {
        current = next
        next = nil
        return await run()
    }
}
