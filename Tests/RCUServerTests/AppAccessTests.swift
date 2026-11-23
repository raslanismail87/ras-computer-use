import Foundation
import Synchronization
import Testing
@testable import RCUServer
import RCUCore

@Suite struct AppAccessTests {
    @Test func aDeniedAppIsNeitherReadNorPictured() throws {
        let safety = SafetyGate()
        let terminal = AppRef(name: "Terminal", bundleId: "com.apple.Terminal", pid: 10)
        let renamed = AppRef(name: "Shell", bundleId: "com.apple.Terminal", pid: 11)
        let editor = AppRef(name: "TextEdit", bundleId: "com.apple.TextEdit", pid: 12)
        for app in [terminal, renamed] {
            let refusal = try #require(AppAccess.refusal(app, safety: safety), "\(app.name) is refused")
            #expect(refusal.isError)
            #expect(refusal == .text("error: \(app.name) is on the deny list; drive it through the host's own tools", isError: true))
        }
        #expect(AppAccess.refusal(editor, safety: safety) == nil)
        #expect(AppAccess.refusal(editor, safety: SafetyGate(extraDenied: ["com.apple.TextEdit"])) != nil, "an added entry counts")
    }

    @Test func aValueBuiltWithoutAPartIsBuiltAgainOnceThePartExists() {
        final class Built: Sendable {
            let complete: Bool
            init(complete: Bool) { self.complete = complete }
        }
        let cache = CompletableCache<Built>()
        let available = Mutex(false)
        let builds = Mutex(0)
        func value() -> Built {
            cache.value(isComplete: \.complete, canComplete: { available.withLock { $0 } }) {
                builds.withLock { $0 += 1 }
                return Built(complete: available.withLock { $0 })
            }
        }
        let first = value()
        #expect(!first.complete)
        #expect(value() === first, "while the part is missing the first value is kept")
        #expect(builds.withLock { $0 } == 1)
        available.withLock { $0 = true }
        let second = value()
        #expect(second.complete && second !== first, "built again once the part exists")
        #expect(value() === second)
        #expect(builds.withLock { $0 } == 2)
    }
}
