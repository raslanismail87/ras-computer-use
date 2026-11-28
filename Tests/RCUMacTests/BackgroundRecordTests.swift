import CoreGraphics
import Foundation
import Testing
@testable import RCUMac

/// Window-addressed input rewrites the window server's event record: a record of another layout is never rewritten,
/// and the layout self-test holds on a system whose layout is the one rcu writes.
@Suite struct BackgroundRecordTests {
    static func record(size: UInt8, type: UInt8, length: Int = 0x100) -> [UInt8] {
        var b = [UInt8](repeating: 0, count: length)
        b[0x04] = size
        b[0x08] = type
        return b
    }

    @Test func aRecordOfAnotherLayoutIsNeverAddressed() {
        #expect(Background.recordFits(Self.record(size: 0xf8, type: 1), type: .leftMouseDown))
        #expect(!Background.recordFits(Self.record(size: 0xf0, type: 1), type: .leftMouseDown))
        #expect(!Background.recordFits(Self.record(size: 0xf8, type: 2), type: .leftMouseDown))
        #expect(!Background.recordFits([0, 0, 0, 0, 0xf8, 0], type: .leftMouseDown))
    }

    /// A self-test that failed by mistake would turn background input off for every app.
    @Test func theRecordLayoutHoldsOnThisSystem() {
        #expect(Background.recordLayout == true)
    }
}
