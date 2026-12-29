@preconcurrency import ApplicationServices
import Foundation
import RCUCore

struct Control: @unchecked Sendable {
    let element: AXUIElement
    let role: String
    let subrole: String?
    let names: [String]
    let identifier: String?
    let frame: ScreenRect?
    let enabled: Bool
    let text: Bool
    let secure: Bool
    let selected: String?

    private static let attributes = [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute,
                                     kAXIdentifierAttribute, kAXPositionAttribute, kAXSizeAttribute, kAXEnabledAttribute,
                                     kAXPlaceholderValueAttribute, kAXHelpAttribute]
    private static let actionable: Set<String> = [
        "AXButton", "AXLink", "AXCheckBox", "AXRadioButton", "AXSlider", "AXPopUpButton", "AXTab",
        "AXMenuButton", "AXMenuItem", "AXSwitch", "AXDisclosureTriangle", "AXIncrementor", "AXColorWell"
    ]
    var interactive: Bool { Self.actionable.contains(role) || text }
    var label: String { names.first ?? "" }
    var value: String? { secure ? nil : AX.string(element, kAXValueAttribute) }

    private init?(_ element: AXUIElement, _ v: [CFTypeRef?]) {
        guard let role = AX.stringValue(v[0]) else { return nil }
        self.element = element
        self.role = role
        subrole = AX.stringValue(v[1])
        identifier = AX.stringValue(v[4])
        secure = subrole == "AXSecureTextField" || role == "AXSecureTextField"
        text = !secure && ["AXTextArea", "AXTextField", "AXSearchField", "AXComboBox"].contains(role)
        enabled = AX.boolValue(v[7]) ?? true
        frame = AX.frame(position: v[5], size: v[6])
        names = [2,3,8,9,4].compactMap { AX.stringValue(v[$0])?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        selected = ["AXCheckBox","AXRadioButton","AXSwitch","AXSlider","AXPopUpButton"].contains(role)
            ? AX.string(element, kAXValueAttribute) : nil
    }

    init(_ el: AXUIElement) throws {
        guard let values = AX.read(el, Self.attributes), let control = Control(el, values) else {
            throw DesktopError.destinationChanged("control not responding")
        }
        self = control
    }

    func same(_ now: Control?) -> Bool {
        guard let now else { return false }
        return CFEqual(element, now.element) && role == now.role && identifier == now.identifier && subrole == now.subrole &&
            (text ? names.first == now.names.first : names == now.names) && enabled == now.enabled
    }

    func isSameElement(as other: Control?) -> Bool {
        other.map { CFEqual(element, $0.element) } ?? false
    }

    func refresh() throws -> Control {
        let now = try Control(element)
        guard same(now), !now.secure, now.enabled else { throw DesktopError.destinationChanged("control changed since it was shown") }
        return now
    }

    static func focus(_ pid: pid_t) throws -> Control? {
        let root = AX.app(pid)
        switch AX.attributeResult(root, kAXFocusedUIElementAttribute) {
        case .value(let el) where CFGetTypeID(el) == AXUIElementGetTypeID():
            return try Control(el as! AXUIElement)
        case .permissionDenied: throw DesktopError.permissionMissing("Accessibility")
        case .error(.cannotComplete): throw DesktopError.appNotReady("cannot confirm keyboard focus")
        default: return nil
        }
    }

    static func hit(_ p: ScreenPoint, on surface: Surface) throws -> Control? {
        var node: AXUIElement?
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, AX.messagingTimeout)
        let result = AXUIElementCopyElementAtPosition(system, Float(p.x), Float(p.y), &node)
        if result == .noValue || result == .notImplemented { return nil }
        guard result == .success, var el = node else { throw DesktopError.destinationChanged("target hit test unavailable") }
        var pid: pid_t = 0
        guard AXUIElementGetPid(el, &pid) == .success, pid == surface.pid || pid == surface.owner else {
            throw DesktopError.destinationChanged("target belongs to another app")
        }
        var first: Control?
        for _ in 0..<8 {
            let item = try Control(el)
            if item.secure { throw DesktopError.refused("secure field") }
            if first == nil { first = item }
            if item.interactive || AX.actions(el).contains(kAXPressAction) { return item }
            if ["AXWindow","AXSheet","AXApplication"].contains(item.role) { break }
            guard let parent = AX.element(el, kAXParentAttribute) else { break }
            el = parent
        }
        return first
    }

    static func visit(_ root: AXUIElement, limit: Int, budget: Double, body: (Control) -> Void) -> Bool {
        let end = Clock.now + budget
        var nodes = [root]
        var seen = Set<AXUIElement>()
        var complete = true
        var index = 0
        while index < nodes.count {
            if index >= limit || Clock.now >= end || Task.isCancelled || OperationContext.current?.signal.isRevoked == true { return false }
            let endIndex = min(nodes.count, index+16, limit)
            let group = nodes[index..<endIndex].filter { seen.insert($0).inserted }
            index = endIndex
            if group.isEmpty { continue }
            let rows = AX.answers(group, attributes + [kAXChildrenAttribute], workers: min(4, group.count))
            for (el, row) in zip(group, rows) {
                guard case .values(let values) = row, let control = Control(el, values) else { complete = false; continue }
                if control.secure { continue }
                body(control)
                if !control.text, let children = values[attributes.count] as? [AXUIElement] {
                    let free = max(0, limit - nodes.count)
                    if free < children.count { complete = false }
                    nodes.append(contentsOf: children.prefix(free))
                }
            }
        }
        return complete
    }
}

struct Anchor: Sendable {
    let landmark: Landmark
    let control: Control?
    var context: String?
    var center: ScreenPoint { landmark.frame.center }

    var riskNames: [String] {
        if let context, context != landmark.name { return [landmark.name, context] }
        return [landmark.name]
    }

    static func visibleFrame(_ frame: ScreenRect, in bounds: ScreenRect) -> ScreenRect? {
        guard bounds.contains(frame.center), let clipped = frame.intersection(bounds),
              clipped.area >= 16 else { return nil }
        return clipped
    }
}

struct Catalog: Sendable {
    var items = [Anchor]()
    var hints = [String]()
    var dialogText = [String]()
    var buttons = [String]()
    var partial = false
    var bounds: ScreenRect?

    static func matchingName(_ names: [String], role: String, query: String) -> String? {
        if let exact = names.first(where: { $0.localizedCaseInsensitiveCompare(query) == .orderedSame }) {
            return exact
        }
        if let match = names.first(where: { $0.localizedCaseInsensitiveContains(query) }) { return match }
        return role.localizedCaseInsensitiveContains(query) ? (names.first ?? "") : nil
    }

    mutating func hint(_ text: String) {
        guard hints.count < 8, !text.isEmpty else { return }
        let line = text.prefix(120).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if !line.isEmpty && !hints.contains(line) { hints.append(line) }
    }

    static func read(_ scene: Scene, view: LiveView, find: String?) -> Catalog {
        var result = Catalog(bounds: view.bounds)
        guard let root = scene.root, let surface = scene.surface else {
            result.partial = true
            return result
        }
        let maxItems = find == nil ? 36 : 80
        let rich = find != nil || surface.dialog
        let complete = Control.visit(root, limit: rich ? 1000 : 240, budget: rich ? 0.21 : 0.035) { control in
            if surface.dialog {
                if control.role == "AXStaticText" { result.dialogText.append(control.value ?? control.label) }
                if control.role == "AXButton" { result.buttons.append(control.label) }
            }
            guard control.interactive || (find != nil && ["AXStaticText", "AXCell", "AXRow"].contains(control.role)),
                  result.items.count < maxItems, control.enabled, let box = control.frame,
                  let frame = Anchor.visibleFrame(box, in: view.bounds) else { return }
            var name = control.label
            if let find {
                var names = control.names
                if names.isEmpty && control.role == "AXStaticText", let value = control.value { names.append(value) }
                guard let match = matchingName(names, role: control.role, query: find) else { return }
                name = match
            } else if name.isEmpty && !control.text { return }
            guard (try? surface.guardPoints([frame.center], stack: scene.stack)) != nil else { return }
            if !control.interactive {
                guard let find, control.role == "AXStaticText", name.localizedCaseInsensitiveCompare(find) == .orderedSame else {
                    result.hint(name)
                    return
                }
            }
            if name.count > 84 { name = String(name.prefix(83)) + "…" }
            let item = Landmark(role: String(control.role.dropFirst(2)), name: name, frame: frame, state: control.selected)
            if !control.interactive, result.items.contains(where: {
                $0.covers(item, owns: { $0.control?.same(try? Control.hit($1, on: surface)) == true })
            }) { return }
            result.items.append(Anchor(landmark: item, control: control.interactive ? control : nil))
        }
        result.partial = !complete || result.items.count >= maxItems
        result.items.sort {
            let a = $0.center, b = $1.center
            return (Int(a.y / 8), a.x) < (Int(b.y / 8), b.x)
        }
        return result
    }
}

extension Optional where Wrapped == Control {
    func matches(_ now: Control?) -> Bool { self?.same(now) ?? (now == nil) }
}

extension Control {
    func belongs(to scene: Scene) -> Bool {
        guard let surface = scene.surface else { return false }
        if surface.dialog {
            guard let frame, surface.content.intersects(CGRect(x: frame.x, y: frame.y,
                                                               width: frame.width, height: frame.height)) else { return false }
        }
        let root = scene.root
        var item: AXUIElement? = element
        for _ in 0..<18 {
            guard let node = item else { break }
            if let root, CFEqual(node, root) { return true }
            item = AX.element(node, kAXParentAttribute)
        }
        guard !surface.dialog else { return false }
        if let owner = AX.element(element, kAXWindowAttribute).flatMap(AX.windowId) {
            return owner == surface.logical || owner == surface.id
        }
        return false
    }
}
