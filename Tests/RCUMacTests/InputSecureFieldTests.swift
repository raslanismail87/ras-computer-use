import ApplicationServices
import CoreGraphics
import Foundation
import Testing
@testable import RCUCore
@testable import RCUMac

/// No accessibility write and no text reaches a secure (password) field: each path refuses before its first write.
@Suite struct InputSecureFieldTests {
    static let app = AppRef(name: "Doc", bundleId: "com.example.doc", pid: 100)
    static var field: AXUIElement { AXUIElementCreateApplication(931) }
    static var password: AXUIElement { AXUIElementCreateApplication(932) }

    /// Elements as accessibility shows them, with a record of every write.
    final class Fields: @unchecked Sendable {
        private let lock = NSLock()
        private var _writes: [String] = []
        private var values: [String: String] = [:]
        var writes: [String] { lock.withLock { _writes } }

        static func name(_ el: AXUIElement) -> String { CFEqual(el, InputSecureFieldTests.password) ? "password" : "field" }

        var access: MacDesktop.ElementAccess {
            MacDesktop.ElementAccess(
                isSecure: { CFEqual($0, InputSecureFieldTests.password) },
                // AppKit's secure field is a text field by role; only its subrole tells it apart.
                role: { _ in "AXTextField" },
                isSettable: { _, _ in true },
                string: { el, attr in self.lock.withLock { self.values["\(Fields.name(el)) \(attr)"] } },
                selection: { _ in NSRange(location: 0, length: 0) },
                set: { el, attr, value in
                    self.lock.withLock {
                        self._writes.append("\(Fields.name(el)) \(attr)")
                        if let s = value as? String {
                            self.values["\(Fields.name(el)) \(attr)"] = s
                            if attr == kAXSelectedTextAttribute { self.values["\(Fields.name(el)) \(kAXValueAttribute)"] = s }
                        }
                    }
                    return .success
                })
        }
    }

    static func expectRefused(_ body: () async throws -> Void) async {
        do {
            try await body()
            Issue.record("the write was not refused")
        } catch DesktopError.refused {
        } catch {
            Issue.record("unexpected \(error)")
        }
    }

    @Test func aValueWriteIntoASecureFieldIsRefusedBeforeAnythingIsWrittenOrPrepared() async throws {
        let fields = Fields()
        var prepared = false
        await Self.expectRefused {
            _ = try await MacDesktop.writeValue("hunter2", into: Self.password, access: fields.access) { prepared = true }
        }
        #expect(fields.writes.isEmpty && !prepared, "neither the write nor the focus hold happened")

        let honored = try await MacDesktop.writeValue("hello", into: Self.field, access: fields.access) {}
        #expect(honored == true && fields.writes == ["field \(kAXValueAttribute)"])
    }

    @Test func textIsNeverInsertedIntoASecureFieldThroughAccessibility() async throws {
        let fields = Fields()
        await Self.expectRefused { _ = try MacDesktop.insert("hunter2", into: Self.password, access: fields.access) }
        #expect(fields.writes.isEmpty)
        #expect(try MacDesktop.insert("hello", into: Self.field, access: fields.access) == .applied)
        #expect(try MacDesktop.insert("hello", into: nil, access: fields.access) == .unavailable)
    }

    @Test func selectAllInASecureFieldIsLeftToTheKey() {
        let fields = Fields()
        #expect(!MacDesktop.selectAll(in: Self.password, access: fields.access))
        #expect(fields.writes.isEmpty)
        #expect(MacDesktop.selectAll(in: Self.field, access: fields.access))
        #expect(fields.writes == ["field \(kAXSelectedTextRangeAttribute)"])
    }

    @Test func aFieldIsSecureByItsRoleOrItsSubrole() {
        #expect(MacDesktop.isSecure(role: "AXTextField", subrole: "AXSecureTextField"))
        #expect(MacDesktop.isSecure(role: "AXSecureTextField", subrole: nil))
        #expect(!MacDesktop.isSecure(role: "AXTextField", subrole: nil))
        #expect(!MacDesktop.isSecure(role: nil, subrole: "AXSearchField"))
    }

    static func facts(focused: AXUIElement?, onScreen: Bool = true, front: pid_t = 7) -> MacDesktop.WindowFacts {
        let focused = focused.map(KeyAimTests.Element.init)
        var f = MacDesktop.WindowFacts()
        f.frontmostPid = { front }
        f.onScreen = { _ in onScreen }
        f.focusedElement = { _ in focused?.ax }
        f.isSecure = { CFEqual($0, InputSecureFieldTests.password) }
        return f
    }

    @Test func backgroundTextIsRefusedWhenTheFocusIsOnASecureFieldAtDelivery() async {
        await Self.expectRefused {
            try MacDesktop.validateBackground(app: Self.app, window: 1, front: 7, activated: true, text: true, facts: Self.facts(focused: Self.password))
        }
        // A key without text, and text for an ordinary field, go ahead.
        #expect(throws: Never.self) {
            try MacDesktop.validateBackground(app: Self.app, window: 1, front: 7, activated: true, text: false, facts: Self.facts(focused: Self.password))
        }
        #expect(throws: Never.self) {
            try MacDesktop.validateBackground(app: Self.app, window: 1, front: 7, activated: true, text: true, facts: Self.facts(focused: Self.field))
        }
        #expect(throws: Never.self) {
            try MacDesktop.validateBackground(app: Self.app, window: 1, front: 7, activated: true, text: true, facts: Self.facts(focused: nil))
        }
    }

    @Test func backgroundInputIsWithheldWhenItsWindowClosedOrThePersonSwitchedApps() {
        #expect(throws: DesktopError.self) {
            try MacDesktop.validateBackground(app: Self.app, window: 1, front: 7, activated: true, text: false, facts: Self.facts(focused: nil, onScreen: false))
        }
        #expect(throws: DesktopError.self) {
            try MacDesktop.validateBackground(app: Self.app, window: 1, front: 7, activated: true, text: false, facts: Self.facts(focused: nil, front: 8))
        }
        // Input sent to the window as it is (not made key) does not depend on which app is in front.
        #expect(throws: Never.self) {
            try MacDesktop.validateBackground(app: Self.app, window: 1, front: nil, activated: false, text: false, facts: Self.facts(focused: nil, front: 8))
        }
    }
}
