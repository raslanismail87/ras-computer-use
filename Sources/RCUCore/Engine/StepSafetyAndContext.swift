import Foundation

extension TaskEngine {
    /// What an action operates, independent of transport: the resolved element, or the control under a mark, OCR hit or
    /// point; for Return, the dialog it would confirm. Wires `VisualMark` OCR + enclosing panel context into `ActionIntent`.
    static func intent(of step: Step, resolved: ResolvedTarget?, destination: ResolvedTarget?, in snap: Snapshot, app: AppRef,
                       held: [KeyCombo] = [], planning: Snapshot? = nil,
                       strokes bank: StrokeBank = .shared) -> SafetyGate.ActionIntent {
        var names = resolved?.element?.names ?? []
        var descriptions: [String] = []
        var element = resolved?.element
        if element == nil, let p = resolved?.point {
            element = control(at: p, in: snap)
            names += element?.names ?? []
            if let t = step.target { descriptions += [t.mark, t.text, t.label].compactMap { $0 } }
        }
        if step.action == .drag {
            names += destination?.element?.names ?? destination.flatMap { control(at: $0.point, in: snap) }?.names ?? []
            if let t = step.to { descriptions += [t.mark, t.text, t.label].compactMap { $0 } }
        }
        // A stroke that starts on a control presses it: what lies under each stroke's first point is what the drawing
        // may act on (a canvas has nothing there).
        if step.action == .draw, let strokes = try? Self.drawing(step, resolved: resolved, in: snap, planning: planning, strokes: bank).strokes {
            for start in strokes.prefix(64).compactMap(\.points.first) {
                if let under = control(at: start, in: snap), under.ref != resolved?.element?.ref { names += under.names }
            }
        }
        // A key goes to the window in front; so does a line break in typed text, which is Return there.
        let keyLike = [.key, .keydown].contains(step.action) || step.action == .type && step.text?.contains(where: \.isNewline) == true
        // Text without a target goes to the field that has the keyboard: its window is the one the step acts in.
        let textLike = [.type, .paste, .set].contains(step.action)
        let windowRef = element?.windowRef ?? resolved?.containerWindow
            ?? (keyLike || textLike ? (focusedElement(snap)?.windowRef ?? snap.windows.first(where: \.isFocused)?.ref) : nil)
        let dialog = windowRef.flatMap { dialogContext($0, in: snap) }
        let focused = focusedElement(snap)
        let besideSearch = windowRef.map { w in snap.elements.contains { $0.windowRef == w && isSearchField($0) } } ?? false
        // A modifier held by an earlier `keydown` is part of whatever key this step presses.
        var heldModifiers: [Modifier] = []
        for combo in held {
            for m in combo.modifiers + [Self.modifier(named: combo.key)].compactMap({ $0 }) where !heldModifiers.contains(m) { heldModifiers.append(m) }
        }
        return SafetyGate.ActionIntent(step: step, app: app, targetNames: names, targetDescriptions: descriptions,
                                       dialogText: dialog?.text, dialogButtons: dialog?.buttons ?? [], inDialog: dialog != nil,
                                       returnInsertsText: focused?.role == "AXTextArea", besideSearchField: besideSearch,
                                       heldModifiers: heldModifiers, targetRole: element?.role,
                                       visualMark: resolved?.visualMark)
    }

    /// The text and buttons of `window` when it is a dialog or carries a sheet.
    static func dialogContext(_ window: String, in snap: Snapshot) -> (text: String, buttons: [String])? {
        guard let w = snap.window(window), w.subrole == "AXDialog" || w.subrole == "AXSystemDialog" || w.role == "AXSheet"
                || snap.elements.contains(where: { $0.windowRef == window && $0.role == "AXSheet" }) || Resolver.blockingDialog(snap) == window
        else { return nil }
        // A window carrying a sheet: the sheet is the dialog, not the panels behind it (a list's Remove button).
        let behind = Resolver.blockedBySheet(snap)
        let inside = snap.elements.filter { $0.windowRef == window && !behind.contains($0.ref) }
        let text = inside.filter { $0.role == "AXStaticText" }.compactMap { $0.value ?? $0.title }.joined(separator: " ")
        return (text, inside.filter { $0.role == "AXButton" }.compactMap(\.label))
    }

    /// Whether a window can skip `.raise` before pointer input: sole window, already focused, or no sibling window overlaps it.
    static func canElideRaise(windowRef: String, in snap: Snapshot) -> Bool {
        if snap.windows.count <= 1 { return true }
        guard let target = snap.window(windowRef) else { return false }
        if target.isFocused { return true }
        guard let tf = target.frame, !tf.isEmpty else { return false }
        return !snap.windows.contains { other in
            other.ref != target.ref && other.placement != .hidden && other.placement != .otherSpace && (other.frame?.intersection(tf) != nil)
        }
    }

    /// Roles of standard AX text fields that normally expose keyboard focus.
    private static let standardTextFieldRoles: Set<String> = ["AXTextField", "AXTextArea", "AXSearchField", "AXSecureTextField"]

    /// Standard non-text interactive controls whose focus indicates a regular widget rather than an opaque container.
    private static let standardNonContainerFocusedRoles: Set<String> = [
        "AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton",
        "AXTab", "AXSlider", "AXLink", "AXDisclosureTriangle", "AXSwitch",
    ]

    /// True when `w` is an open, walked, on-screen non-main popup, floating panel, or dialog window.
    static func isOpenNonMainPopupOrDialog(_ w: WindowInfo, in snap: Snapshot) -> Bool {
        guard !w.isMain, w.walked, w.placement == nil else { return false }
        if ["AXPopover", "AXSheet", "AXMenu", "AXDialog"].contains(w.role) { return true }
        if let sub = w.subrole,
           ["AXDialog", "AXSystemDialog", "AXFloatingWindow", "AXSystemFloatingWindow", "AXUnknown", "AXPopover"].contains(sub) {
            return true
        }
        if w.subrole != "AXStandardWindow" {
            if w.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
            if snap.elements.contains(where: { $0.windowRef == w.ref && ["AXMenu", "AXMenuItem", "AXPopover"].contains($0.role) }) {
                return true
            }
        }
        return false
    }

    /// Explicit `act` allowance for `cmd+a` before untargeted `type` when AX reports no focused text input:
    /// (a) the focused window is custom-drawn (`ObservationRenderer.drawnWindows`),
    /// (b) an open non-main popup/floating/dialog window has zero `AXTextField`/`AXTextArea`/`AXSearchField` elements, or
    /// (c) an earlier step in this explicit run clicked a coordinate/mark target, focus is nil or a non-standard container,
    ///     and no `AXTextField`/`AXTextArea`/`AXSearchField` sits at that clicked point.
    static func allowsExplicitSelectAllBeforeType(
        in snap: Snapshot,
        lastCoordClick: (point: ScreenPoint, windowRef: String?)?
    ) -> Bool {
        if let w = snap.windows.first(where: \.isFocused)?.ref, ObservationRenderer.drawnWindows(snap).contains(w) {
            return true
        }
        guard !snap.truncated, !snap.unanswered else { return false }
        let hasOpaquePopup = snap.windows.contains { w in
            guard isOpenNonMainPopupOrDialog(w, in: snap) else { return false }
            return !snap.elements.contains { $0.windowRef == w.ref && standardTextFieldRoles.contains($0.role) }
        }
        if hasOpaquePopup { return true }
        if let click = lastCoordClick {
            let focused = focusedElement(snap)
            let focusIsNilOrNonStandardContainer = focused.map {
                !standardNonContainerFocusedRoles.contains($0.role) && !isTextInput($0)
            } ?? true
            if focusIsNilOrNonStandardContainer {
                let textFieldAtPoint = snap.elements.contains { el in
                    guard standardTextFieldRoles.contains(el.role), let frame = el.frame, frame.contains(click.point) else { return false }
                    if let wRef = click.windowRef, let elW = el.windowRef, elW != wRef { return false }
                    return true
                }
                if !textFieldAtPoint { return true }
            }
        }
        return false
    }

    /// True when typed text ends with a newline and begins with an HTTP(S) URL (browser address bar navigation).
    static func isNavigableURLInput(_ value: String) -> Bool {
        guard value.hasSuffix("\n") || value.hasSuffix("\r") else { return false }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://")
    }

}
