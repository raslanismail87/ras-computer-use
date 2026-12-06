import Foundation
import Testing
@testable import RCUCore
@testable import RCUServer

@Suite struct ServerCleanupRegressionTests {
    @Test func goalArgumentsSplitsOutsideQuotesViaSharedPlanDSLLexer() {
        let parts = PlanDSL.splitAllOutsideQuotes("a \"b, c\" d, e", separator: ",")
        #expect(parts == ["a \"b, c\" d", "e"])

        let pair = PlanDSL.splitOutsideQuotes("name=\"a=b\" rest", separator: "=")
        #expect(pair?.0 == "name")
        #expect(pair?.1 == "\"a=b\" rest")
    }

    @Test func programFileReadRefusesSymlinksViaSafeFile() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rcu-progfile-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let target = dir.appendingPathComponent("plan.txt")
        try "1 key return\n".write(to: target, atomically: true, encoding: .utf8)
        let link = dir.appendingPathComponent("plan-link.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        #expect(try ProgramFile.read(target.path) == "1 key return\n")
        #expect(throws: GoalArguments.Problem.self) {
            _ = try ProgramFile.read(link.path)
        }
    }
}
