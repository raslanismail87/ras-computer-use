import CoreGraphics
import Foundation
import Testing
@testable import RCUCore
@testable import RCUMac

/// Collects what `bounded` releases, and waits a bounded time for it.
private final class Released: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Int] = []
    private var waiter: CheckedContinuation<Void, Never>?

    func add(_ v: Int) {
        let w: CheckedContinuation<Void, Never>? = lock.withLock {
            values.append(v)
            defer { waiter = nil }
            return waiter
        }
        w?.resume()
    }

    var all: [Int] { lock.withLock { values } }

    /// The released values once one arrived or `ms` passed.
    func collected(withinMs ms: UInt64) async -> [Int] {
        let timer = Task {
            try? await Task.sleep(nanoseconds: ms * 1_000_000)
            let w: CheckedContinuation<Void, Never>? = lock.withLock { defer { waiter = nil }; return waiter }
            w?.resume()
        }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let ready = lock.withLock { () -> Bool in
                if !values.isEmpty { return true }
                waiter = c
                return false
            }
            if ready { c.resume() }
        }
        timer.cancel()
        return all
    }
}

@Suite struct CaptureLifecycleTests {
    @Test func aStreamThatStartsAfterTheBoundIsReleased() async {
        let released = Released()
        await #expect(throws: DesktopError.self) {
            try await bounded(ms: 10, "a slow start", orRelease: { released.add($0) }) {
                try await Task.sleep(nanoseconds: 80_000_000)
                return 7
            }
        }
        #expect(await released.collected(withinMs: 2000) == [7])
    }

    @Test func aStreamThatStartsInTimeIsTheCallersAndNotReleased() async throws {
        let released = Released()
        let v = try await bounded(ms: 2000, "a quick start", orRelease: { released.add($0) }) { 3 }
        #expect(v == 3)
        #expect(await released.collected(withinMs: 50).isEmpty)
    }

    @Test func aListedFrameOffByAPointOrMoreIsOutdated() {
        let listed = CGRect(x: 100, y: 50, width: 800, height: 600)
        #expect(!ShareableContentCache.moved(listed, now: listed))
        #expect(!ShareableContentCache.moved(listed, now: CGRect(x: 100.4, y: 50, width: 800, height: 600)))
        #expect(ShareableContentCache.moved(listed, now: CGRect(x: 300, y: 50, width: 800, height: 600)))
        #expect(ShareableContentCache.moved(listed, now: CGRect(x: 100, y: 50, width: 800, height: 640)))
        // A window the window server does not report says nothing.
        #expect(!ShareableContentCache.moved(listed, now: nil))
    }

    @Test func aRegionWaitEndsWhenItsTaskIsCancelled() async {
        let watch = FrameWatch()
        let start = DispatchTime.now()
        let task = Task { await watch.wait(for: .changed, quietMs: 0, timeoutMs: 3000) }
        task.cancel()
        let changed = await task.value
        let ms = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6
        #expect(!changed)
        #expect(ms < 1000, "the wait ran on to its deadline after cancellation")
    }
}
