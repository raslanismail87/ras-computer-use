@preconcurrency import ApplicationServices
import CoreGraphics
import Foundation
import RCUCore

/// Thin, allocation-light helpers over the AXUIElement C API.
enum AX {
    /// What one batched read fetches of any element. A missing attribute costs nothing extra, so attributes only some
    /// roles have (placeholder, range, cell indexes) ride along instead of being read one by one.
    static let elementAttributes: [String] = [
        kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXValueAttribute, kAXDescriptionAttribute,
        "AXIdentifier", kAXPositionAttribute, kAXSizeAttribute, kAXEnabledAttribute, kAXSelectedAttribute,
        "AXPlaceholderValue", kAXHelpAttribute, kAXMinValueAttribute, kAXMaxValueAttribute, kAXOrientationAttribute,
        "AXRowIndexRange", "AXColumnIndexRange", kAXIndexAttribute,
    ]
    /// The walk also needs the children and a table's selected cells.
    static let batchAttributes: [String] = elementAttributes + [kAXChildrenAttribute, "AXSelectedCells"]
    /// A single re-read asks the element itself whether it has focus and what it is in, and leaves its children alone.
    static let singleAttributes: [String] = elementAttributes + [kAXFocusedAttribute, kAXParentAttribute, "AXSelectedCells"]

    /// Positions in `elementAttributes`, then of what `batchAttributes` and `singleAttributes` append.
    enum Slot {
        static let role = 0, subrole = 1, title = 2, value = 3, description = 4, identifier = 5, position = 6, size = 7
        static let enabled = 8, selected = 9, placeholder = 10, help = 11, minValue = 12, maxValue = 13, orientation = 14
        static let rowRange = 15, columnRange = 16, index = 17
        static let children = 18, selectedCells = 19
        static let focused = 18, parent = 19, singleSelectedCells = 20
    }

    /// Typed result of a single AX attribute read so `.apiDisabled` permission denial is never collapsed into `nil`.
    enum ReadResult {
        case value(CFTypeRef)
        case absent
        case permissionDenied
        case error(AXError)
    }

    static func isPermissionDenied(_ err: AXError) -> Bool {
        err == .apiDisabled
    }

    /// Extracts an embedded `AXError` from an `AXValue` returned by `AXUIElementCopyMultipleAttributeValues`.
    static func embeddedAXError(_ v: CFTypeRef) -> AXError? {
        guard CFGetTypeID(v) == AXValueGetTypeID(), AXValueGetType(v as! AXValue) == .axError else { return nil }
        var code = AXError.success
        guard AXValueGetValue(v as! AXValue, .axError, &code) else { return .failure }
        return code
    }

    static func attributeResult(_ el: AXUIElement, _ name: String, timeout: Float = messagingTimeout) -> ReadResult {
        AXUIElementSetMessagingTimeout(el, timeout)
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(el, name as CFString, &value)
        if err == .success, let value { return .value(value) }
        if isPermissionDenied(err) { return .permissionDenied }
        if err == .noValue || err == .attributeUnsupported { return .absent }
        return .error(err)
    }

    static func parameterizedResult(_ el: AXUIElement, _ name: String, _ parameter: CFTypeRef, timeout: Float = messagingTimeout) -> ReadResult {
        AXUIElementSetMessagingTimeout(el, timeout)
        var value: CFTypeRef?
        let err = AXUIElementCopyParameterizedAttributeValue(el, name as CFString, parameter, &value)
        if err == .success, let value { return .value(value) }
        if isPermissionDenied(err) { return .permissionDenied }
        if err == .noValue || err == .attributeUnsupported || err == .parameterizedAttributeUnsupported { return .absent }
        return .error(err)
    }

    static func attribute(_ el: AXUIElement, _ name: String, timeout: Float = messagingTimeout) -> CFTypeRef? {
        if case .value(let v) = attributeResult(el, name, timeout: timeout) { return v }
        return nil
    }

    static func parameterized(_ el: AXUIElement, _ name: String, _ parameter: CFTypeRef, timeout: Float = messagingTimeout) -> CFTypeRef? {
        if case .value(let v) = parameterizedResult(el, name, parameter, timeout: timeout) { return v }
        return nil
    }

    static func string(_ el: AXUIElement, _ name: String) -> String? { stringValue(attribute(el, name)) }

    static func elements(_ el: AXUIElement, _ name: String) -> [AXUIElement] {
        (attribute(el, name) as? [AXUIElement]) ?? []
    }

    static func element(_ el: AXUIElement, _ name: String) -> AXUIElement? {
        guard let v = attribute(el, name), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    static let debugCounters = ProcessInfo.processInfo.environment["RCU_DEBUG_SNAPSHOT"] == "1"
    static let counterLock = NSLock()
    nonisolated(unsafe) static var batchFallbacks = 0

    /// What an element said to a batched read.
    enum Answer {
        /// One value per attribute asked; nil for an attribute the element lacks.
        case values([CFTypeRef?])
        /// The element is gone, or its app refused at once (it has quit).
        case gone
        /// The app did not answer in time: what the element is and holds stays unknown.
        case stalled
        /// macOS / the target app explicitly denied Accessibility access (`kAXErrorAPIDisabled`).
        case permissionDenied
    }

    static let messagingTimeout: Float = 0.5
    /// The shortest a failed call lasts when it waited for an app that never answered: the messaging timeout or longer.
    /// A refusal (the element is gone, the app has quit) comes back far sooner.
    static let stallSeconds = Double(messagingTimeout) * 0.8

    static func stalled(_ err: AXError, after seconds: Double) -> Bool { err == .cannotComplete && seconds >= stallSeconds }

    private static func seconds(since start: DispatchTime) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e9
    }

    /// Fetches many attributes in one IPC round trip, waiting at most `timeout` for the app. A messaging timeout holds
    /// only for the element it is set on: one an app element hands out waits the system default (about 6 s) otherwise.
    static func answer(_ el: AXUIElement, _ names: [String], timeout: Float = messagingTimeout) -> Answer {
        AXUIElementSetMessagingTimeout(el, timeout)
        var values: CFArray?
        let start = DispatchTime.now()
        let err = AXUIElementCopyMultipleAttributeValues(el, names as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &values)
        if err == .success, let array = values as? [CFTypeRef], array.count == names.count {
            var out: [CFTypeRef?] = []
            out.reserveCapacity(array.count)
            for v in array {
                if let embedded = embeddedAXError(v) {
                    if isPermissionDenied(embedded) { return .permissionDenied }
                    out.append(nil)
                } else {
                    out.append(v)
                }
            }
            return .values(out)
        }
        if isPermissionDenied(err) { return .permissionDenied }
        // An element that is gone, or an app that did not answer in time, will not answer attribute by attribute either:
        // asking again would wait out the timeout once per attribute.
        if err == .cannotComplete { return stalled(err, after: seconds(since: start)) ? .stalled : .gone }
        if err == .invalidUIElement { return .gone }
        if debugCounters { counterLock.withLock { batchFallbacks += 1 } }
        var fallback: [CFTypeRef?] = []
        fallback.reserveCapacity(names.count)
        for name in names {
            switch attributeResult(el, name, timeout: timeout) {
            case .value(let v): fallback.append(v)
            case .permissionDenied: return .permissionDenied
            case .absent, .error: fallback.append(nil)
            }
        }
        return .values(fallback)
    }

    /// Fetches many attributes in one IPC round trip; missing attributes come back as nil. The whole result is nil
    /// when the element did not answer at all.
    static func read(_ el: AXUIElement, _ names: [String]) -> [CFTypeRef?]? {
        if case .values(let values) = answer(el, names) { return values }
        return nil
    }

    static func batch(_ el: AXUIElement, _ names: [String]) -> [CFTypeRef?] {
        read(el, names) ?? Array(repeating: nil, count: names.count)
    }

    /// Batched reads of many elements on `workers` threads, answers in input order. Once one read stalls, the elements
    /// not yet asked are answered `.stalled` without a request.
    static func answers(_ els: [AXUIElement], _ names: [String], workers: Int) -> [Answer] {
        let denied = Latch()
        let out = spread(els, workers: workers, halted: .stalled, halts: { ans in
            switch ans {
            case .stalled: return true
            case .permissionDenied: denied.set(); return true
            case .values, .gone: return false
            }
        }) { answer($0, names) }
        if denied.isSet {
            return out.map { if case .stalled = $0 { return .permissionDenied } else { return $0 } }
        }
        return out
    }

    enum ListedResult {
        case items([AXUIElement])
        case stalled
        case permissionDenied
    }

    static func listedResult(_ el: AXUIElement, _ name: String, timeout: Float = messagingTimeout) -> ListedResult {
        AXUIElementSetMessagingTimeout(el, timeout)
        var value: CFTypeRef?
        let start = DispatchTime.now()
        let err = AXUIElementCopyAttributeValue(el, name as CFString, &value)
        if isPermissionDenied(err) { return .permissionDenied }
        if stalled(err, after: seconds(since: start)) { return .stalled }
        return .items((err == .success ? value as? [AXUIElement] : nil) ?? [])
    }

    /// The elements an array attribute lists (none when the element lacks it); nil when the app did not answer in time
    /// or denied Accessibility access.
    static func listed(_ el: AXUIElement, _ name: String, timeout: Float = messagingTimeout) -> [AXUIElement]? {
        if case .items(let items) = listedResult(el, name, timeout: timeout) { return items }
        return nil
    }

    /// The action names of many elements, read on `workers` threads, in input order. Once one read stalls, the elements
    /// not yet asked get none without a request.
    static func actions(_ els: [AXUIElement], workers: Int) -> [[String]] {
        spread(els, workers: workers, halted: nil, halts: { $0 == nil }) { actionNames($0) }.map { $0 ?? [] }
    }

    /// Runs `body` over `items` on `workers` threads via dynamic work-stealing, returning results in input order.
    /// Once a result `halts`, unclaimed items keep `halted` without calling `body`: an app that did not answer one
    /// request in time would make every further request wait out the timeout too.
    static func spread<E, T>(_ items: [E], workers: Int, halted: T, halts: @Sendable (T) -> Bool,
                             _ body: @Sendable (E) -> T) -> [T] {
        let stop = Latch()
        func run(_ item: E) -> T {
            if stop.isSet { return halted }
            let result = body(item)
            if halts(result) { stop.set() }
            return result
        }
        guard workers > 1, items.count >= 4 else { return items.map(run) }
        let source = Items(items)
        let box = Results<T>(count: items.count, initial: halted)
        let cursor = WorkCursor(limit: items.count)
        let activeWorkers = min(workers, items.count)
        DispatchQueue.concurrentPerform(iterations: activeWorkers) { _ in
            while let i = cursor.next(stopped: { stop.isSet }) {
                let result = body(source[i])
                if halts(result) { stop.set() }
                box.set(i, result)
            }
        }
        return box.values
    }

    private final class Items<E>: @unchecked Sendable {
        let values: [E]
        init(_ values: [E]) { self.values = values }
        subscript(_ i: Int) -> E { values[i] }
    }

    private final class Results<T>: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var values: [T]
        init(count: Int, initial: T) { values = Array(repeating: initial, count: count) }
        func set(_ i: Int, _ v: T) { lock.withLock { values[i] = v } }
    }

    private final class WorkCursor: @unchecked Sendable {
        private let lock = NSLock()
        private var index = 0
        private let limit: Int
        init(limit: Int) { self.limit = limit }
        func next(stopped: () -> Bool) -> Int? {
            lock.withLock {
                if stopped() || index >= limit { return nil }
                defer { index += 1 }
                return index
            }
        }
    }

    private final class Latch: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.withLock { value } }
        func set() { lock.withLock { value = true } }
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

    /// No screen coordinate comes near this. Apps report NaN, infinite or absurd geometry for parts they have not laid
    /// out (iWork table cells out of view), and such a number must not reach an integer conversion.
    static let geometryLimit = 1e7

    static func point(_ v: CFTypeRef?) -> CGPoint? {
        guard let v, CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var p = CGPoint.zero
        return AXValueGetValue(v as! AXValue, .cgPoint, &p) && abs(p.x) < geometryLimit && abs(p.y) < geometryLimit ? p : nil
    }

    static func size(_ v: CFTypeRef?) -> CGSize? {
        guard let v, CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var s = CGSize.zero
        return AXValueGetValue(v as! AXValue, .cgSize, &s) && abs(s.width) < geometryLimit && abs(s.height) < geometryLimit ? s : nil
    }

    static func frame(_ el: AXUIElement) -> ScreenRect? {
        let v = batch(el, [kAXPositionAttribute, kAXSizeAttribute])
        return frame(position: v[0], size: v[1])
    }

    static func frame(position: CFTypeRef?, size s: CFTypeRef?) -> ScreenRect? {
        guard let p = point(position), let s = size(s) else { return nil }
        return ScreenRect(x: p.x, y: p.y, width: s.width, height: s.height)
    }

    static func number(_ v: CFTypeRef?) -> Double? {
        guard let v, CFGetTypeID(v) == CFNumberGetTypeID() else { return nil }
        let d = (v as! NSNumber).doubleValue
        return d.isFinite ? d : nil
    }

    /// A row or column number an app states. Anything that cannot be one counts as not stated: a fraction, a negative
    /// number, or NSNotFound (what a row no longer in its table answers), which no integer conversion may see.
    static func index(_ v: CFTypeRef?) -> Int? {
        guard let d = number(v), d == d.rounded(), d >= 0, d < Double(UIElement.indexLimit) else { return nil }
        return Int(d)
    }

    /// Where a cell's row or column range starts.
    static func rangeStart(_ v: CFTypeRef?) -> Int? {
        guard let v, CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var r = CFRange()
        return AXValueGetValue(v as! AXValue, .cfRange, &r) && r.location >= 0 && r.location < UIElement.indexLimit ? r.location : nil
    }

    /// How many values an array attribute holds, without transferring them.
    static func count(_ el: AXUIElement, _ name: String, timeout: Float = messagingTimeout) -> Int? {
        AXUIElementSetMessagingTimeout(el, timeout)
        var n: CFIndex = 0
        return AXUIElementGetAttributeValueCount(el, name as CFString, &n) == .success ? n : nil
    }

    static func actions(_ el: AXUIElement) -> [String] { actionNames(el) ?? [] }

    /// The element's action names; nil when the app did not answer in time.
    static func actionNames(_ el: AXUIElement, timeout: Float = messagingTimeout) -> [String]? {
        AXUIElementSetMessagingTimeout(el, timeout)
        var names: CFArray?
        let start = DispatchTime.now()
        let err = AXUIElementCopyActionNames(el, &names)
        if stalled(err, after: seconds(since: start)) { return nil }
        guard err == .success, let list = names as? [String] else { return [] }
        return list
    }

    @discardableResult
    static func perform(_ el: AXUIElement, _ action: String, timeout: Float = messagingTimeout) -> AXError {
        AXUIElementSetMessagingTimeout(el, timeout)
        return AXUIElementPerformAction(el, action as CFString)
    }

    @discardableResult
    static func set(_ el: AXUIElement, _ name: String, _ value: CFTypeRef, timeout: Float = messagingTimeout) -> AXError {
        AXUIElementSetMessagingTimeout(el, timeout)
        return AXUIElementSetAttributeValue(el, name as CFString, value)
    }

    static func isSettable(_ el: AXUIElement, _ name: String, timeout: Float = messagingTimeout) -> Bool {
        AXUIElementSetMessagingTimeout(el, timeout)
        var settable: DarwinBoolean = false
        return AXUIElementIsAttributeSettable(el, name as CFString, &settable) == .success && settable.boolValue
    }

    static func app(_ pid: pid_t, timeout: Float = messagingTimeout) -> AXUIElement {
        let el = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(el, timeout)
        return el
    }

    /// The process of the app that has the keyboard, by the system-wide accessibility focus; nil when it cannot be read.
    static func focusedApplicationPid() -> pid_t? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, messagingTimeout)
        guard let app = element(system, kAXFocusedApplicationAttribute) else { return nil }
        var pid: pid_t = 0
        return AXUIElementGetPid(app, &pid) == .success && pid > 0 ? pid : nil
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
