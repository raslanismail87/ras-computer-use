@preconcurrency import ApplicationServices
import CoreGraphics
import Foundation
import RCUCore

/// Thin, allocation-light helpers over the AXUIElement C API.
enum AX {
    static let batchAttributes: [String] = [
        kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXValueAttribute, kAXDescriptionAttribute,
        "AXIdentifier", kAXPositionAttribute, kAXSizeAttribute, kAXEnabledAttribute, kAXChildrenAttribute,
        kAXSelectedAttribute,
    ]

    static func attribute(_ el: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(el, name as CFString, &value) == .success ? value : nil
    }

    static func string(_ el: AXUIElement, _ name: String) -> String? { stringValue(attribute(el, name)) }

    static func elements(_ el: AXUIElement, _ name: String) -> [AXUIElement] {
        (attribute(el, name) as? [AXUIElement]) ?? []
    }

    static func element(_ el: AXUIElement, _ name: String) -> AXUIElement? {
        guard let v = attribute(el, name), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    /// Fetches many attributes in one IPC round trip; missing attributes come back as nil.
    static let debugCounters = ProcessInfo.processInfo.environment["RCU_DEBUG_SNAPSHOT"] == "1"
    static let counterLock = NSLock()
    nonisolated(unsafe) static var batchFallbacks = 0
    nonisolated(unsafe) static var actionReads = 0

    static func batch(_ el: AXUIElement, _ names: [String]) -> [CFTypeRef?] {
        var values: CFArray?
        let err = AXUIElementCopyMultipleAttributeValues(el, names as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &values)
        guard err == .success, let array = values as? [CFTypeRef], array.count == names.count else {
            if debugCounters { counterLock.withLock { batchFallbacks += 1 } }
            return names.map { attribute(el, $0) }
        }
        return array.map { v in
            if CFGetTypeID(v) == AXValueGetTypeID(), AXValueGetType(v as! AXValue) == .axError { return nil }
            return v
        }
    }

    /// Batched reads of many elements on `workers` threads, results in input order.
    static func batch(_ els: [AXUIElement], _ names: [String], workers: Int) -> [[CFTypeRef?]] {
        guard workers > 1, els.count >= 8 else { return els.map { batch($0, names) } }
        let box = BatchResults(count: els.count)
        let chunk = (els.count + workers - 1) / workers
        DispatchQueue.concurrentPerform(iterations: workers) { w in
            for i in stride(from: w * chunk, to: min(els.count, (w + 1) * chunk), by: 1) { box.set(i, batch(els[i], names)) }
        }
        return box.values
    }

    private final class BatchResults: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var values: [[CFTypeRef?]]
        init(count: Int) { values = Array(repeating: [], count: count) }
        func set(_ i: Int, _ v: [CFTypeRef?]) { lock.withLock { values[i] = v } }
    }

    static func stringValue(_ v: CFTypeRef?) -> String? {
        guard let v else { return nil }
        let type = CFGetTypeID(v)
        if type == CFStringGetTypeID() { return (v as! String) }
        if type == CFNumberGetTypeID() { return (v as! NSNumber).stringValue }
        if type == CFBooleanGetTypeID() { return CFBooleanGetValue((v as! CFBoolean)) ? "1" : "0" }
        if type == CFAttributedStringGetTypeID() { return (v as! NSAttributedString).string }
        if type == CFURLGetTypeID() { return (v as! URL).absoluteString }
        return nil
    }

    static func boolValue(_ v: CFTypeRef?) -> Bool? {
        guard let v else { return nil }
        if CFGetTypeID(v) == CFBooleanGetTypeID() { return CFBooleanGetValue((v as! CFBoolean)) }
        if CFGetTypeID(v) == CFNumberGetTypeID() { return (v as! NSNumber).boolValue }
        return nil
    }

    static func point(_ v: CFTypeRef?) -> CGPoint? {
        guard let v, CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var p = CGPoint.zero
        // Apps report NaN or infinite geometry for parts they have not laid out (iWork table cells out of view).
        return AXValueGetValue(v as! AXValue, .cgPoint, &p) && p.x.isFinite && p.y.isFinite ? p : nil
    }

    static func size(_ v: CFTypeRef?) -> CGSize? {
        guard let v, CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var s = CGSize.zero
        return AXValueGetValue(v as! AXValue, .cgSize, &s) && s.width.isFinite && s.height.isFinite ? s : nil
    }

    static func frame(_ el: AXUIElement) -> ScreenRect? {
        let v = batch(el, [kAXPositionAttribute, kAXSizeAttribute])
        guard let p = point(v[0]), let s = size(v[1]) else { return nil }
        return ScreenRect(x: p.x, y: p.y, width: s.width, height: s.height)
    }

    static func actions(_ el: AXUIElement) -> [String] {
        var names: CFArray?
        guard AXUIElementCopyActionNames(el, &names) == .success, let list = names as? [String] else { return [] }
        return list
    }

    @discardableResult
    static func perform(_ el: AXUIElement, _ action: String) -> AXError {
        AXUIElementPerformAction(el, action as CFString)
    }

    @discardableResult
    static func set(_ el: AXUIElement, _ name: String, _ value: CFTypeRef) -> AXError {
        AXUIElementSetAttributeValue(el, name as CFString, value)
    }

    static func isSettable(_ el: AXUIElement, _ name: String) -> Bool {
        var settable: DarwinBoolean = false
        return AXUIElementIsAttributeSettable(el, name as CFString, &settable) == .success && settable.boolValue
    }

    static func app(_ pid: pid_t, timeout: Float = 0.5) -> AXUIElement {
        let el = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(el, timeout)
        return el
    }

    private typealias GetWindowFn = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
    private static let getWindowFn: GetWindowFn? = {
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_AXUIElementGetWindow") else { return nil }
        return unsafeBitCast(sym, to: GetWindowFn.self)
    }()

    /// The CGWindowID behind an AXWindow element (private but long-stable HIServices function).
    static func windowId(_ el: AXUIElement) -> CGWindowID? {
        guard let fn = getWindowFn else { return nil }
        var id: CGWindowID = 0
        return fn(el, &id) == .success && id != 0 ? id : nil
    }
}
