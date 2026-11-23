import Foundation
import Testing
@testable import RCUServer

/// Each server runs from a copy of its own named by its pid; a copy whose process ended is removed by the next server.
@Suite struct PrivateCopyTests {
    @Test func aCopyIsNamedByItsProcess() {
        #expect(PrivateCopy.name(for: 4242) == "rcu-4242")
    }

    @Test func onlyCopiesOfEndedProcessesAreSwept() {
        let names = ["rcu-100", "rcu-200", "rcu-abc", "rcu--5", "notes.txt", "rcu-0"]
        let stale = PrivateCopy.stale(names, alive: { $0 == 200 })
        #expect(stale == ["rcu-100"], "a running server keeps its copy; other files are never touched")
    }

    @Test func thisProcessCountsAsRunning() {
        #expect(PrivateCopy.isRunning(getpid()))
        #expect(PrivateCopy.directory.path.hasSuffix("Library/Caches/ras-computer-use/servers"))
    }
}
