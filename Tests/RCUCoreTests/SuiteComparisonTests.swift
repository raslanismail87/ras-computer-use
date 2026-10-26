import Foundation
import Testing
@testable import RCUCore

private func trial(_ task: String, _ arm: String, _ seconds: Double, verified: Bool = true, turns: Int = 1, n: Int = 1) -> TrialRecord {
    TrialRecord(task: task, arm: arm, trial: n, startedAt: Date(timeIntervalSince1970: Double(n)), seconds: seconds, verified: verified,
                hostTurns: turns, capSeconds: 600, environment: ["host": arm == "plugin" ? "rcu" : "computer-use"])
}

@Test func medianOfOddAndEvenCounts() {
    #expect(SuiteComparison.median([3, 1, 2]) == 2)
    #expect(SuiteComparison.median([4, 1, 3, 2]) == 2.5)
    #expect(SuiteComparison.median([]).isNaN)
}

@Test func speedupsUseMediansAndGeometricMean() {
    let records = [
        trial("G1", "plugin", 10, n: 1), trial("G1", "plugin", 12, n: 2), trial("G1", "plugin", 50, n: 3),
        trial("G1", "builtin", 100, n: 1), trial("G1", "builtin", 120, n: 2), trial("G1", "builtin", 110, n: 3),
        trial("G2", "plugin", 20), trial("G2", "builtin", 80),
    ]
    let c = SuiteComparison.compare(records)
    #expect(c.tasks.map(\.task) == ["G1", "G2"])
    #expect(c.tasks[0].pluginMedian == 12 && c.tasks[0].baselineMedian == 110)
    #expect(abs(c.tasks[1].speedup - 4) < 1e-9)
    let expected = ((110.0 / 12) * 4).squareRoot()
    #expect(abs(c.geometricMeanSpeedup - expected) < 1e-9)
    #expect(c.minimumSpeedup == 4)
    #expect(c.meetsNumericTargets == (expected >= 5))
}

@Test func failuresCountAtTheCap() {
    let records = [trial("G3", "plugin", 5), trial("G3", "builtin", 30, verified: false)]
    let c = SuiteComparison.compare(records)
    #expect(c.tasks[0].baselineMedian == 600)
    #expect(c.tasks[0].baselineFailures == 1)
    #expect(c.tasks[0].speedup == 120)
}

@Test func floorFailsEvenWithAHighMean() {
    let records = [trial("A", "plugin", 1), trial("A", "builtin", 100), trial("B", "plugin", 10), trial("B", "builtin", 25)]
    let c = SuiteComparison.compare(records)
    #expect(c.geometricMeanSpeedup > 5)
    #expect(c.minimumSpeedup == 2.5)
    #expect(!c.meetsNumericTargets)
    #expect(c.markdown.contains("misses"))
}

@Test func tasksWithOneArmAreIncompleteAndBlockAPass() {
    let records = [trial("A", "plugin", 1), trial("A", "builtin", 100), trial("B", "plugin", 1)]
    let c = SuiteComparison.compare(records)
    #expect(c.incomplete == ["B"])
    #expect(c.tasks.count == 1)
    #expect(!c.meetsNumericTargets)
}

@Test func passesAtTheExactThresholds() {
    let records = [trial("A", "plugin", 10), trial("A", "builtin", 30), trial("B", "plugin", 3), trial("B", "builtin", 75)]
    let c = SuiteComparison.compare(records, target: (3.0 * 25).squareRoot() - 1e-9, floor: 3)
    #expect(c.minimumSpeedup == 3)
    #expect(c.meetsNumericTargets)
    #expect(c.environments["plugin"]?["host"] == "rcu")
}

@Test func comparisonPreservesDistinctHostModelsAcrossTrials() {
    var earlier = trial("G1", "plugin", 10)
    earlier.environment = ["host model": "Claude", "macOS": "26.5.2"]
    var later = trial("G5", "plugin", 20, n: 2)
    later.environment = ["host model": "Codex", "macOS": "26.5.2"]
    let records = [earlier, later, trial("G1", "builtin", 30)]
    let comparison = SuiteComparison.compare(records)
    #expect(comparison.environments["plugin"]?["host model"] == "Claude / Codex")
    #expect(comparison.environments["plugin"]?["macOS"] == "26.5.2")
    #expect(comparison == SuiteComparison.compare(Array(records.reversed())))
}
