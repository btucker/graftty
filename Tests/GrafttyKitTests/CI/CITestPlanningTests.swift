import Foundation
import Testing

@Suite("@spec TECH-6.16: When a macOS test launcher receives a termination signal while its helper is silent, the launcher shall kill the helper process group and reap the helper without waiting for the batch deadline.")
struct CITestPlanningTests {
    @Test("@spec TECH-6.3: When CI partitions Swift tests, the workflow shall select every discovered non-ownership test exactly once, preserve the separate ownership corpus gate, and reject an empty discovery result.")
    func partitionsDiscoveredTestsWithoutSubstringMatches() throws {
        var repository = URL(fileURLWithPath: #filePath)
        for _ in 0..<4 { repository.deleteLastPathComponent() }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", "-B", repository.appendingPathComponent("scripts/ci/test_test_plan.py").path]
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
    }
}
