import Foundation
import Testing
@testable import RCUCore

private final class Parked: @unchecked Sendable {
    private let lock = NSLock()
    private var held: [CheckedContinuation<Int, Never>] = []
    func park(_ c: CheckedContinuation<Int, Never>) { lock.withLock { held.append(c) } }
    func release() { lock.withLock { held.forEach { $0.resume(returning: -1) }; held.removeAll() } }
}

@Test func deadlineReturnsTheFallbackWhenWorkNeverResumes() async {
    let parked = Parked()
    let t0 = Date()
    let r = await Deadline.race(ms: 80, { await withCheckedContinuation { parked.park($0) } }, fallback: { 7 })
    #expect(r == 7)
    #expect(Date().timeIntervalSince(t0) < 1)
    parked.release()
}

@Test func deadlineReturnsTheWorkResultWhenItFinishesFirst() async {
    let r = await Deadline.race(ms: 2_000, { 3 }, fallback: { 7 })
    #expect(r == 3)
}
