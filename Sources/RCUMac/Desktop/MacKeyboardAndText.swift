import AppKit
@preconcurrency import ApplicationServices
import Foundation
import RCUCore

extension MacDesktop {
    public func ocr(_ region: ScreenRect, in app: AppRef?) async throws -> [TextBox] {
        try ensureScreenRecording()
        guard let app else {
            let native = try await bounded(ms: 4000, "the screen capture") { try await Capture.rectCGImage(region) }
            return try OCR.recognize(cgImage: native.cgImage, frame: native.frame, accurate: true)
        }
        // The region's own window: a dialog is a window of its own, which a capture of the app's input window (often the
        // main window behind it) does not show. Crop directly on the GPU via `sourceRect` and pass CGImage zero-copy to Vision.
        let shown = WindowServer.windows(pid: app.pid)
        let (holderId, holderBounds): (CGWindowID?, CGRect?) = {
            if let id = Self.window(holding: region, among: shown) {
                return (id, shown.first { $0.id == id }?.bounds)
            }
            let popups = Background.onScreenWindows(pid: app.pid)
                .filter { $0.layer >= 0 && $0.bounds.width >= 16 && $0.bounds.height >= 16 }
                .map { WindowServer.Window(id: $0.id, title: "", layer: $0.layer, bounds: $0.bounds, placement: .onScreen) }
            if let popupId = Self.window(holding: region, among: popups) {
                return (popupId, popups.first { $0.id == popupId }?.bounds)
            }
            return (nil, nil)
        }()
        let normRect: ScreenRect?
        if let b = holderBounds, b.width > 0, b.height > 0 {
            let wf = ScreenRect(x: b.minX, y: b.minY, width: b.width, height: b.height)
            guard let hit = region.intersection(wf) else { return [] }
            normRect = ScreenRect(
                x: (hit.minX - wf.minX) / wf.width,
                y: (hit.minY - wf.minY) / wf.height,
                width: hit.width / wf.width,
                height: hit.height / wf.height
            )
        } else {
            normRect = nil
        }
        let native = try await bounded(ms: 4000, "the screen capture") {
            try await Capture.windowCGImage(pid: app.pid, windowId: holderId, normalizedRect: normRect)
        }
        if normRect != nil {
            return try OCR.recognize(cgImage: native.cgImage, frame: native.frame, accurate: true)
        }
        let full = Capture.pixels(from: native.cgImage, origin: native.origin, scale: native.scale)
        guard let cropped = Self.crop(full, to: region) else { return [] }
        return try OCR.recognize(cropped, accurate: true)
    }

    /// The shown window whose frame matches `region` best (it is usually one window's frame), else the front-most one
    /// holding most of it; nil when no shown window holds half of it. `windows` are front to back.
    static func window(holding region: ScreenRect, among windows: [WindowServer.Window]) -> CGWindowID? {
        let r = CGRect(x: region.x, y: region.y, width: region.width, height: region.height)
        guard r.width > 0, r.height > 0 else { return nil }
        func area(_ c: CGRect) -> Double { c.isNull ? 0 : Double(c.width * c.height) }
        let shown = windows.filter { $0.placement != .notShown }
        let overlap = shown.map { w -> (id: CGWindowID, held: Double, iou: Double) in
            let common = area(w.bounds.intersection(r))
            return (w.id, common / area(r), common / max(1, area(w.bounds) + area(r) - common))
        }
        if let best = overlap.max(by: { $0.iou < $1.iou }), best.iou >= 0.8 { return best.id }
        return overlap.first { $0.held >= 0.5 }?.id
    }

    static func crop(_ image: CapturedImage, to region: ScreenRect) -> CapturedImage? {
        guard let r = region.intersection(image.frame) else { return nil }
        let x0 = Int(((r.minX - image.origin.x) * image.scale).rounded(.down)), y0 = Int(((r.minY - image.origin.y) * image.scale).rounded(.down))
        let w = min(image.width - x0, Int((r.width * image.scale).rounded(.up))), h = min(image.height - y0, Int((r.height * image.scale).rounded(.up)))
        guard w > 0, h > 0 else { return nil }
        var out = [UInt8](repeating: 0, count: w * h * 4)
        image.pixels.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                for y in 0..<h {
                    let s = ((y0 + y) * image.width + x0) * 4
                    dst.baseAddress!.advanced(by: y * w * 4).update(from: src.baseAddress!.advanced(by: s), count: w * 4)
                }
            }
        }
        return CapturedImage(width: w, height: h, pixels: out,
                             origin: ScreenPoint(x: image.origin.x + Double(x0) / image.scale, y: image.origin.y + Double(y0) / image.scale),
                             scale: image.scale)
    }

    /// Atomic clipboard-preserving paste shared by `.paste` and narrow `.type` auto-paste.
    func performPaste(_ text: String, app: AppRef, preference: DeliveryPreference, window: UInt32?,
                              start: DispatchTime) async throws -> ActionOutcome {
        try live()
        let pid = app.pid
        let saved = Pasteboard.save()
        let loan = PasteLoan<Pasteboard.Loan>(lend: { try Pasteboard.lend($0, over: saved) }, settle: { Pasteboard.settle($0) },
                                              mark: { Self.pasteFocus(pid: pid) })
        if StageHub.shared.hasSink, let gen = OperationContext.current?.generation,
           let focused = AX.element(AX.app(pid), kAXFocusedUIElementAttribute), let f = AX.frame(focused) {
            StageHub.shared.emit(.textEdit(opGen: gen, frame: f, windowId: window))
        }
        let outcome: ActionOutcome
        do {
            outcome = try await keyboardBatch(app: app, preference: preference, window: window, start: start, text: true,
                                              Self.pasteBatch(text, loan: loan))
        } catch {
            loan.settle()
            throw error
        }
        // The app reads the pasteboard when it handles the key: the earlier content goes back only after that.
        var taken = false
        if let mark = loan.mark {
            if mark.before != nil {
                taken = await Self.pasteTaken(after: mark.before, inserted: text.utf16.count, read: { Self.pasteFocus(pid: pid) },
                                              timeoutMs: Self.pasteReceiptCeilingMs, pid: pid)
            } else {
                // Nothing readable has the keyboard (a table cell, a canvas): the app's own reaction to the key is
                // the sign that it read the pasteboard, which it does before it changes anything.
                taken = await Self.pasteReaction(pid: pid, sawEffect: outcome.receipt == .applied)
            }
        }
        loan.settle()
        let ms = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6
        if taken { return ActionOutcome(mode: outcome.mode, durationMs: ms, note: outcome.note, receipt: .applied) }
        // Text that read the same all along shows the paste did not land there: no success is claimed for it.
        if loan.mark?.before != nil {
            throw Self.unreceived("the paste key was sent, but the text with keyboard focus in \(app.name) still read as before "
                                  + "\(Self.pasteReceiptCeilingMs / 1000) s later (the keys may have reached another window); "
                                  + "the earlier clipboard content was put back",
                                  mode: outcome.mode, sawEffect: outcome.receipt == .applied, oneKey: true)
        }
        let unseen = "the paste key was sent, but \(app.name)'s focused text showed no sign of it yet; "
            + "the earlier clipboard content was put back"
        return ActionOutcome(mode: outcome.mode, durationMs: ms, note: [outcome.note, unseen].compactMap { $0 }.joined(separator: "; "),
                             receipt: .uncertain)
    }

    /// What writes into an element read and change through accessibility; replaced in tests.
    struct ElementAccess: Sendable {
        var isSecure: @Sendable (AXUIElement) -> Bool = { MacDesktop.isSecureField($0) }
        var role: @Sendable (AXUIElement) -> String? = { AX.string($0, kAXRoleAttribute) }
        var isSettable: @Sendable (AXUIElement, String) -> Bool = { AX.isSettable($0, $1) }
        var string: @Sendable (AXUIElement, String) -> String? = { AX.string($0, $1) }
        var selection: @Sendable (AXUIElement) -> NSRange? = { MacDesktop.selectedRange($0) }
        var set: @Sendable (AXUIElement, String, CFTypeRef) -> AXError = { AX.set($0, $1, $2) }
    }

    /// Refuses when `el`, the element a write would reach, is a secure (password) field.
    static func refuseSecure(_ el: AXUIElement, _ what: String, access: ElementAccess = ElementAccess()) throws {
        if access.isSecure(el) { throw DesktopError.refused("will not \(what) a secure (password) field") }
    }

    /// Writes `value` as the element's value; `prepare` runs right before the write. Nil when the value cannot be set,
    /// else whether it reads back as written. For numeric `AXIncrementor` / `AXSlider` controls, retries with a
    /// `CFNumber` when the initial `CFString` write fails or is coerced.
    enum ValueWriteResult: Equatable {
        case unsupported
        case matched
        /// The AX setter was accepted (or readback moved/was unreadable), so retrying with another transport
        /// could produce a duplicate mutation on delayed or quantized controls (R4-17).
        case acceptedUnconfirmed
        case rejected
    }

    static func writeValue(_ value: String, into el: AXUIElement, access: ElementAccess = ElementAccess(),
                           prepare: () async throws -> Void) async throws -> Bool? {
        switch try await writeValueDetailed(value, into: el, access: access, prepare: prepare) {
        case .unsupported: return nil
        case .matched: return true
        case .acceptedUnconfirmed, .rejected: return false
        }
    }

    static func writeValueDetailed(_ value: String, into el: AXUIElement, access: ElementAccess = ElementAccess(),
                                   prepare: () async throws -> Void) async throws -> ValueWriteResult {
        try refuseSecure(el, "write into", access: access)
        guard access.isSettable(el, kAXValueAttribute) else { return .unsupported }
        try await prepare()
        let initial = access.string(el, kAXValueAttribute)
        let strErr = access.set(el, kAXValueAttribute, value as CFString)
        guard let readBack = access.string(el, kAXValueAttribute) else {
            // Readback unavailable after an accepted/uncertain write — preserve uncertainty without a second write (R4-17).
            return Self.surelyNotPerformed(strErr) ? .rejected : .acceptedUnconfirmed
        }
        if readBack == value { return .matched }
        // If the first write already moved or quantized the control value, return without issuing a second
        // numeric write so callers such as `adjust` see a single mutation per iteration (R3-22).
        if let initial, readBack != initial { return .acceptedUnconfirmed }
        if initial == nil, !readBack.isEmpty { return .acceptedUnconfirmed }
        if let role = access.role(el), ["AXIncrementor", "AXSlider"].contains(role),
           let parsed = Self.parseNumericValue(value) {
            // For `AXSlider`, do NOT send a second `CFNumber` write when the app accepted the `CFString` write
            // (it may apply asynchronously — R4-17). Keep the `CFNumber` fallback for `AXIncrementor` (Qt spinboxes
            // report `.success` while silently ignoring string writes) and for explicitly rejected slider writes.
            if role == "AXSlider", !Self.surelyNotPerformed(strErr) {
                return .acceptedUnconfirmed
            }
            let numErr = access.set(el, kAXValueAttribute, NSNumber(value: parsed))
            if let after = access.string(el, kAXValueAttribute) {
                if numErr == .success && (after == value || Self.numericMatches(after, expected: parsed)) {
                    return .matched
                }
                if after != readBack || !Self.surelyNotPerformed(numErr) {
                    return .acceptedUnconfirmed
                }
            } else if !Self.surelyNotPerformed(numErr) {
                return .acceptedUnconfirmed
            }
            return .rejected
        }
        return Self.surelyNotPerformed(strErr) ? .rejected : .acceptedUnconfirmed
    }

    /// Parses a plain decimal number (`-12`, `3.5`, `3,5`) while rejecting versions/IPs/paths (`1.2.3`).
    static func parseNumericValue(_ raw: String) -> Double? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, s.range(of: #"^[-+]?\d+([.,]\d+)?$"#, options: .regularExpression) != nil else { return nil }
        return Double(s.replacingOccurrences(of: ",", with: "."))
    }

    /// Whether a formatted numeric UI string (e.g. `"3,50 px"`, `"3.5"`, `"12,5%"`) matches `expected`.
    static func numericMatches(_ raw: String, expected: Double) -> Bool {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let r = s.range(of: #"^[-+]?\d+([.,]\d+)?"#, options: .regularExpression),
              let actual = Double(s[r].replacingOccurrences(of: ",", with: ".")) else { return false }
        return abs(actual - expected) < 1e-4
    }

    /// Selects all text of a text field or area through accessibility. A secure field is left to the key.
    static func selectAll(in el: AXUIElement?, access: ElementAccess = ElementAccess()) -> Bool {
        guard let el, !access.isSecure(el),
              let role = access.role(el), ["AXTextField", "AXSearchField", "AXComboBox", "AXTextArea"].contains(role),
              access.isSettable(el, kAXSelectedTextRangeAttribute) else { return false }
        let length = (access.string(el, kAXValueAttribute) ?? "").utf16.count
        var range = CFRange(location: 0, length: length)
        guard let value = AXValueCreate(.cfRange, &range) else { return false }
        _ = access.set(el, kAXSelectedTextRangeAttribute, value)
        // Some fields accept the write and ignore it: only a read-back of the whole range counts.
        guard let back = access.selection(el) else { return false }
        return back.location == 0 && back.length == length
    }

    /// How keys go: through the HID tap to an app that is already frontmost, else to its shown window in the background,
    /// else by bringing the app forward. Nothing an earlier delivery showed or missed changes it.
    static func keyRoute(preference: DeliveryPreference, available: Bool, frontmost: Bool, windowShown: Bool) -> Route {
        if frontmost { return .frontmostHID }
        return preference == .backgroundFirst && available && windowShown ? .background : .activate
    }

    /// Text sent in the background whose readable field still reads as before, while at most one key went out and
    /// nothing else showed, may never have arrived: the engine may send it once more as real input. Anything else
    /// (more keys went out, an effect showed, real input) is a plain failure, since a repeat could type it twice.
    static func unreceived(_ message: String, mode: DeliveryMode, sawEffect: Bool, oneKey: Bool) -> DesktopError {
        mode == .background && !sawEffect && oneKey ? .notDelivered(message) : .failed(message)
    }

    /// Pointer events that went to the process alone because their window could not be addressed, said in words.
    static func unaddressedNote(_ n: Int) -> String? {
        n > 0 ? "\(n) pointer event(s) could not be addressed to the window and went to the process alone, where apps drop button presses" : nil
    }

    /// The longest a paste keeps the text on the pasteboard while it waits for the app to show it handled the key. The
    /// wait also ends when the operation loses its permission (its deadline). Without a sign by then the key was still
    /// sent: the outcome is uncertain, never an error.
    static let pasteReceiptCeilingMs = 3_000
    /// How long a paste into something without readable text waits for the app to report anything.
    static let pasteReactionMs = 600

    /// Whether the app reacted to the paste key: the effect its delivery already saw, or a report from the app within
    /// `pasteReactionMs`. A short margin follows either, for an app that reports before it has finished reading.
    static func pasteReaction(pid: pid_t, sawEffect: Bool) async -> Bool {
        var reacted = sawEffect
        if !reacted {
            let stream = AXEventCenter.shared.stream(pid: pid)
            reacted = await withTaskGroup(of: Bool.self) { group in
                group.addTask { for await _ in stream { return true }; return false }
                group.addTask { try? await Task.sleep(nanoseconds: UInt64(pasteReactionMs) * 1_000_000); return false }
                let first = await group.next() ?? false
                group.cancelAll()
                return first
            }
        }
        let marginNs: UInt64 = sawEffect ? 20_000_000 : 80_000_000
        try? await Task.sleep(nanoseconds: marginNs)
        return reacted
    }

    /// A batch that is handed the destination check, to run it again right before its key.
    typealias CheckedBatch = @Sendable (EventPoster, EventPoster.Target, _ recheck: @Sendable () throws -> Void) throws -> Void

    /// The paste key batch: the pasteboard is lent only here, after the destination checks that run right before it,
    /// so it holds the text neither while the engine waits for the person to pause nor when the checks refuse. Reading
    /// the focused text and lending take time, so the destination is checked again after them, right before the key.
    static func pasteBatch<L>(_ text: String, loan: PasteLoan<L>) -> CheckedBatch {
        { poster, target, recheck in
            try loan.lend(text)
            try recheck()
            try poster.key(KeyCombo(key: "v", modifiers: [.command]), target: target)
        }
    }

    /// The app's focused element with the caret, selection and length of its text, or nil when it shows none of them.
    static func pasteFocus(pid: pid_t) -> PasteFocus? {
        guard let el = AX.element(AX.app(pid), kAXFocusedUIElementAttribute) else { return nil }
        return textReading(of: el)
    }

    /// The caret, selection, length, and bounded value (<= 512 chars) of one element's text (batched in 1 IPC),
    /// or nil when it shows none (or is gone). Including `kAXValueAttribute` allows spinboxes, custom Qt fields,
    /// and Swing (`jvm`) editors that expose `AXValue` without `AXNumberOfCharacters` to read back cleanly even
    /// when buffer contents exceed 256 characters.
    static func textReading(of el: AXUIElement, includeValue: Bool = true) -> PasteFocus? {
        let attrs = includeValue
            ? [kAXSelectedTextRangeAttribute, kAXNumberOfCharactersAttribute, kAXValueAttribute]
            : [kAXSelectedTextRangeAttribute, kAXNumberOfCharactersAttribute]
        guard let v = AX.read(el, attrs) else { return nil }
        return textReading(from: v, includeValue: includeValue, element: el)
    }

    static func textReading(from values: [CFTypeRef?], includeValue: Bool = true, element: AXUIElement? = nil) -> PasteFocus? {
        guard values.count >= 2 else { return nil }
        var range: NSRange?
        if let raw = values[0], CFGetTypeID(raw) == AXValueGetTypeID() {
            var r = CFRange()
            if AXValueGetValue(raw as! AXValue, .cfRange, &r) { range = NSRange(location: r.location, length: r.length) }
        }
        let rawVal = (includeValue && values.count > 2) ? AX.stringValue(values[2]) : nil
        let count = AX.number(values[1]).map { Int($0) } ?? rawVal?.utf16.count
        let value = rawVal.map { String($0.prefix(512)) }
        guard range != nil || count != nil || value != nil else { return nil }
        return PasteFocus(location: range?.location, length: range?.length, characters: count, value: value, element: element)
    }

    /// How typing is sent: the first character alone when the field can be read back (`probing`), then the rest; each
    /// part with the UTF-16 units it inserts (tabs and line breaks are keys that insert nothing countable).
    static func typingParts(_ text: String, probing: Bool) -> [(String, Int)] {
        func units(_ s: Substring) -> Int { s.filter { $0 != "\t" && !$0.isNewline }.utf16.count }
        guard probing, let first = text.first, first != "\t", !first.isNewline, text.count > 1 else { return [(text, units(text[...]))] }
        let rest = text.dropFirst()
        return [(String(first), units(text.prefix(1))), (String(rest), units(rest))]
    }

    /// How long typed text may take to show in the field it was typed into before the typing counts as not delivered.
    static let typeReceiptMs = 1_500

    private static func waitForTextNotification(pid: pid_t, maxNs: UInt64) async {
        let stream = AXEventCenter.shared.stream(pid: pid)
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                for await e in stream where e.kind == .valueChanged || e.kind == .selectionChanged {
                    return
                }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: maxNs)
            }
            _ = await group.next()
            group.cancelAll()
        }
    }

    /// Whether the field read as `before` shows the typed text: true once it does, false when it still reads as before at
    /// `timeoutMs`, nil when it can no longer be read (it closed with its dialog, or another element replaced it).
    static func typedTaken(after before: PasteFocus, inserted: Int, read: @Sendable () -> PasteFocus?, timeoutMs: Int,
                           revoked: @Sendable () -> Bool = { OperationContext.current?.signal.isRevoked == true },
                           pid: pid_t? = nil) async -> Bool? {
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(max(0, timeoutMs)) * 1_000_000
        while DispatchTime.now().uptimeNanoseconds < deadline, !revoked(), !Task.isCancelled {
            guard let now = read() else { return nil }
            if now.showsPaste(after: before, inserted: inserted) { return true }
            let nowNs = DispatchTime.now().uptimeNanoseconds
            let sliceNs = min(UInt64(15_000_000), deadline > nowNs ? deadline - nowNs : 0)
            guard sliceNs > 0 else { break }
            if let pid {
                await waitForTextNotification(pid: pid, maxNs: sliceNs)
            } else {
                try? await Task.sleep(nanoseconds: sliceNs)
            }
        }
        guard let now = read() else { return nil }
        return now.showsPaste(after: before, inserted: inserted) ? true : (revoked() || Task.isCancelled ? nil : false)
    }

    /// Waits for evidence that the app handled the paste key, and so has read the pasteboard: its focused text reads as
    /// the text pasted into what was read just before the key (see `PasteFocus.showsPaste`; each read is answered by the
    /// app's main thread). App-wide notifications are no evidence: they come from any element, also from earlier input.
    /// False once `timeoutMs` passes or `revoked` holds first; with nothing readable before the key that is the answer.
    static func pasteTaken(after before: PasteFocus?, inserted: Int, read: @Sendable () -> PasteFocus?, timeoutMs: Int,
                           revoked: @Sendable () -> Bool = { OperationContext.current?.signal.isRevoked == true },
                           pid: pid_t? = nil) async -> Bool {
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(max(0, timeoutMs)) * 1_000_000
        while DispatchTime.now().uptimeNanoseconds < deadline, !revoked(), !Task.isCancelled {
            if let before, let now = read(), now.showsPaste(after: before, inserted: inserted) { return true }
            let nowNs = DispatchTime.now().uptimeNanoseconds
            let sliceNs = min(UInt64(15_000_000), deadline > nowNs ? deadline - nowNs : 0)
            guard sliceNs > 0 else { break }
            if let pid {
                await waitForTextNotification(pid: pid, maxNs: sliceNs)
            } else {
                try? await Task.sleep(nanoseconds: sliceNs)
            }
        }
        return false
    }

    /// Coalesced focus validation: checks both `requireFocus` (when `window != nil`) and `refuseHiddenFocus` (when
    /// `checkHidden == true`) in a single batched app-header IPC instead of fetching `kAXWindowsAttribute` twice.
    static func validateFocusState(app: AppRef, window: CGWindowID?, preference: DeliveryPreference,
                                   checkHidden: Bool, focusedElement: AXUIElement? = nil) throws {
        let needHidden = checkHidden && preference == .backgroundFirst && Background.isAvailable && !Apps.isFrontmost(app.pid)
        guard window != nil || needHidden else { return }
        let appEl = AX.app(app.pid)
        let attrs = focusedElement == nil
            ? [kAXWindowsAttribute, kAXFocusedWindowAttribute, kAXFocusedUIElementAttribute]
            : [kAXWindowsAttribute, kAXFocusedWindowAttribute]
        let head = AX.read(appEl, attrs)
        let windows = (head?[0] as? [AXUIElement]) ?? []
        let focusedWin = head?[1].flatMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
        let el = focusedElement ?? (head != nil && head!.count > 2
            ? head![2].flatMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
            : nil)

        if let window, let el {
            if let modal = Background.modalWindow(windows), let id = AX.windowId(modal), id != window,
               Background.sheet(of: window, pid: app.pid)?.id != id {
                throw DesktopError.destinationChanged("\(AX.string(modal, kAXTitleAttribute).map { "the window \"\($0)\"" } ?? "a modal window") of \(app.name) takes the keys")
            }
            let holding = Background.windowsHolding(el, among: windows)
            if holding.isEmpty {
                let focusWindow = focusedWin.flatMap { AX.windowId($0) } ?? Background.focusedWindowId(pid: app.pid)
                if let focusWindow, focusWindow != window {
                    throw DesktopError.destinationChanged("keyboard focus is in another window of \(app.name)")
                }
            } else if !holding.contains(window) {
                throw DesktopError.destinationChanged("keyboard focus is in another window of \(app.name)")
            }
        }

        if needHidden {
            let kbWindow = Background.keyboardWindow(among: windows, focusedElement: el, focusedWindow: focusedWin)
            if let kbWindow, let id = AX.windowId(kbWindow) {
                let shown = Background.window(id)?.onScreen ?? (WindowServer.orderedIn(id) == false ? false : nil)
                if shown == false {
                    let title = AX.string(kbWindow, kAXTitleAttribute)
                    throw DesktopError.destinationChanged(hiddenFocusReason(app: app.name, window: title))
                }
            }
        }
    }

    /// Whether keys for an app delivered in the background would miss the window with keyboard focus: it is known and not
    /// shown. Foreground delivery shows it first.
    static func refusesKeys(preference: DeliveryPreference, background: Bool, focusWindowShown: () -> Bool?) -> Bool {
        preference == .backgroundFirst && background && focusWindowShown() == false
    }

    static func hiddenFocusReason(app: String, window title: String?) -> String {
        let window = title.flatMap { $0.isEmpty ? nil : "\"\($0)\"" } ?? "a window"
        return "keyboard focus is in \(window), which is not shown while \(app) is in the background (a panel that hides while "
            + "its app is inactive, or a window on another Space); the keys would reach another window, so nothing was sent. "
            + "Bring \(app) to the front (activate), click the field, then type"
    }

    /// What keys were aimed at when their action began.
    struct KeyAim: @unchecked Sendable {
        /// The app's focused element then.
        var element: AXUIElement?
        /// Whether the batch carries text (typing, a paste), which never goes to a secure field.
        var text: Bool
        /// Whether the focus must still be on `element`. Activating an app may move it legitimately.
        var sameElement: Bool
    }

    /// The focus must stay on the element read when the action began only across a wait for the person: their input may
    /// have moved it. Without that wait a change comes from rcu's own earlier input still being handled (a Tab, the click
    /// that focuses a field), and after activating the app the focus may move legitimately.
    static func keyAim(element: AXUIElement?, text: Bool, waited: Bool, activated: Bool) -> KeyAim {
        KeyAim(element: element, text: text, sameElement: waited && !activated)
    }

    /// Keystrokes reach the frontmost app's key window: both must still be the observed ones. After a wait for the person
    /// to pause, the focused element must also still be the one aimed at, and text never goes to a secure field.
    static func validateKeys(app: AppRef, window: CGWindowID?, aim: KeyAim? = nil, facts: WindowFacts = WindowFacts()) throws {
        guard facts.frontmostPid() == app.pid else {
            throw DesktopError.destinationChanged("\(app.name) is no longer the frontmost app")
        }
        if let window, let focused = facts.focusedWindow(app.pid), focused != window {
            throw DesktopError.destinationChanged("keyboard focus moved to another window of \(app.name)")
        }
        guard let aim else { return }
        let now = facts.focusedElement(app.pid)
        if aim.sameElement, let was = aim.element, let now, !CFEqual(was, now) {
            throw DesktopError.destinationChanged("keyboard focus moved to another element of \(app.name) before the keys were sent")
        }
        if aim.text, let now, facts.isSecure(now) {
            throw DesktopError.refused("will not send text to a secure (password) field")
        }
    }

    static func isSecureField(_ el: AXUIElement) -> Bool {
        guard let v = AX.read(el, [kAXRoleAttribute, kAXSubroleAttribute]) else { return false }
        return isSecure(role: AX.stringValue(v[0]), subrole: AX.stringValue(v[1]))
    }

    /// AppKit's secure field is a text field by role and tells itself apart by its subrole; other toolkits use the role.
    static func isSecure(role: String?, subrole: String?) -> Bool {
        subrole == "AXSecureTextField" || role == "AXSecureTextField"
    }

    /// `text` marks a batch that carries text (typing, a paste).
    func keyboard(app: AppRef, preference: DeliveryPreference, window: UInt32?, start: DispatchTime, text: Bool = false,
                          aimedElement: AXUIElement? = nil, around: [ScreenPoint] = [],
                          earlyReceipt: (@Sendable () async -> Bool)? = nil,
                          _ body: @escaping @Sendable (EventPoster, EventPoster.Target) throws -> Void) async throws -> ActionOutcome {
        let rollbackGuard = DeliveryHints.rollbackGuard
        return try await keyboardBatch(app: app, preference: preference, window: window, start: start, text: text,
                                aimedElement: aimedElement, around: around, earlyReceipt: earlyReceipt) { poster, target, _ in
            if let rollbackGuard {
                guard let window, self.sheet(of: window, pid: app.pid) == nil,
                      Background.focusedWindowId(pid: app.pid) == window else {
                    throw DesktopError.destinationChanged("undo target changed")
                }
                try rollbackGuard()
            }
            try body(poster, target)
        }
    }

    func keyboardBatch(app: AppRef, preference: DeliveryPreference, window: UInt32?, start: DispatchTime, text: Bool,
                               aimedElement: AXUIElement? = nil, around: [ScreenPoint] = [],
                               earlyReceipt: (@Sendable () async -> Bool)? = nil,
                               _ body: @escaping CheckedBatch) async throws -> ActionOutcome {
        func elapsed() -> Double { Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6 }
        let aimed = aimedElement ?? AX.element(AX.app(app.pid), kAXFocusedUIElementAttribute)
        let frontmost = Apps.isFrontmost(app.pid)
        let observed = !frontmost && preference == .backgroundFirst ? (window ?? Background.focusedWindowId(pid: app.pid)) : nil
        let observedRec = observed.flatMap { Background.window($0) }
        let shown = observedRec?.onScreen == true
        let route = Self.keyRoute(preference: preference, available: Background.isAvailable, frontmost: frontmost, windowShown: shown)
        if route == .activate, DeliveryHints.rollbackGuard != nil {
            throw DesktopError.destinationChanged("undo would require reactivating the app")
        }
        if route == .frontmostHID {
            if AttentionGate.active?.policy == .strictBackground {
                throw DesktopError.refused("attention policy strict_background forbids foreground HID keyboard delivery")
            }
            let waited = try await yieldToUser()
            try live()
            await ensureKeyWindow(app.pid)
            let aim = Self.keyAim(element: aimed, text: text, waited: waited, activated: false)
            let check: @Sendable () throws -> Void = { try Self.validateKeys(app: app, window: window, aim: aim) }
            try await EventPoster.shared.run(validate: check) { try body($0, .hid, check) }
            return ActionOutcome(mode: .foreground, durationMs: elapsed())
        }
        if route == .background, let observed {
            // Made key in the background, the window itself would take the keys its sheet is meant to get.
            let sheet = self.sheet(of: observed, pid: app.pid)
            if sheet != nil, DeliveryHints.rollbackGuard != nil {
                throw DesktopError.destinationChanged("a sheet blocks undo")
            }
            let target = sheet?.id ?? observed
            let targetBounds = target == observed ? observedRec?.bounds : nil
            let seen = try await inBackground(app, window: target, around: around, text: text,
                                              knownBounds: targetBounds, earlyReceipt: earlyReceipt) { try body($0, .process(app.pid), $1) }
            guard let seen else { return ActionOutcome(mode: .background, durationMs: elapsed()) }
            return ActionOutcome(mode: .background, durationMs: elapsed(), note: seen ? nil : "no effect of the background keystrokes seen yet",
                                 receipt: seen ? .applied : .uncertain)
        }
        if AttentionGate.active?.policy == .strictBackground {
            throw DesktopError.refused("attention policy strict_background forbids foreground activation and HID keyboard delivery")
        }
        let waited = try await yieldToUser()
        try live()
        try await activateKeepingWindow(app.pid)
        await Self.waitOnScreen(window ?? Background.focusedWindowId(pid: app.pid))
        await ensureKeyWindow(app.pid)
        let aim = Self.keyAim(element: aimed, text: text, waited: waited, activated: true)
        let check: @Sendable () throws -> Void = { try Self.validateKeys(app: app, window: window, aim: aim) }
        try await EventPoster.shared.run(validate: check) { try body($0, .hid, check) }
        return ActionOutcome(mode: .foreground, durationMs: elapsed())
    }

    enum Insertion: Equatable {
        case applied
        /// The value changed, but not into the requested result.
        case mismatch(String)
        /// Accessibility insertion is not possible here (no settable text element, or the write changed nothing).
        case unavailable
    }

    /// Returns the non-empty body when `text` ends with a single Return (`\n`, `\r`, or `\r\n`) and the body contains
    /// no tab or newline, allowing single-line AppKit fields to insert atomically via accessibility before pressing Return.
    static func singleLineReturnBody(_ text: String) -> String? {
        guard let tail = text.last, tail == "\n" || tail == "\r" || tail == "\r\n" else { return nil }
        let body = String(text.dropLast())
        guard !body.isEmpty, !body.contains("\t"), !body.contains(where: \.isNewline) else { return nil }
        return body
    }

    /// Inserts text at the caret of an AppKit text element, the app's focused one (exact: no autocorrect, works in the
    /// background).
    static func insert(_ text: String, into el: AXUIElement?, access: ElementAccess = ElementAccess()) throws -> Insertion {
        guard let el else { return .unavailable }
        try refuseSecure(el, "insert text into", access: access)
        guard let role = access.role(el), ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"].contains(role),
              access.isSettable(el, kAXSelectedTextAttribute) else { return .unavailable }
        let before = access.string(el, kAXValueAttribute) ?? ""
        let selection = access.selection(el)
        guard access.set(el, kAXSelectedTextAttribute, text as CFString) == .success else { return .unavailable }
        let after = access.string(el, kAXValueAttribute) ?? ""
        return insertionResult(before: before, selection: selection, inserted: text, after: after)
    }

    static func selectedRange(_ el: AXUIElement) -> NSRange? {
        var r = CFRange()
        guard let raw = AX.attribute(el, kAXSelectedTextRangeAttribute), CFGetTypeID(raw) == AXValueGetTypeID(),
              AXValueGetValue(raw as! AXValue, .cfRange, &r) else { return nil }
        return NSRange(location: r.location, length: r.length)
    }

    /// Compares the value after an insertion with the exact expected result: the selection (or caret) replaced by the
    /// text. Replacing a selection with identical text leaves the value unchanged and is still applied.
    static func insertionResult(before: String, selection: NSRange?, inserted: String, after: String) -> Insertion {
        let ns = before as NSString
        if let sel = selection, sel.location != NSNotFound, sel.location + sel.length <= ns.length {
            let expected = ns.replacingCharacters(in: sel, with: inserted)
            if after == expected { return .applied }
            return after == before ? .unavailable : .mismatch(after)
        }
        // Without a readable selection only an exact growth by the text counts.
        if after.count == before.count + inserted.count, after.contains(inserted) { return .applied }
        return after == before ? .unavailable : .mismatch(after)
    }

    /// Waits until the app reports `window` (or any window) as its focused window, i.e. its key-window change was processed.
    /// Activation makes Qt (and some other toolkits) re-key their main window; the window that was focused before (for
    /// example a dialog just raised for typing) is focused again so keystrokes reach it.
    func activateKeepingWindow(_ pid: pid_t) async throws {
        let appEl = AX.app(pid)
        let intended = AX.element(appEl, kAXFocusedWindowAttribute)
        try await Apps.activate(pid)
        try await Spaces.follow(pid: pid, window: intended.flatMap { AX.windowId($0) }, name: NSRunningApplication(processIdentifier: pid)?.localizedName ?? "the app")
        guard let intended, let id = AX.windowId(intended) else { return }
        if let now = AX.element(appEl, kAXFocusedWindowAttribute), AX.windowId(now) == id { return }
        try OperationContext.checkLive()
        AX.perform(intended, kAXRaiseAction)
        try OperationContext.checkLive()
        AX.set(intended, kAXMainAttribute, kCFBooleanTrue)
        try OperationContext.checkLive()
        AX.set(appEl, kAXFocusedWindowAttribute, intended)
        _ = await Self.waitFocusedWindow(pid: pid, window: id, timeoutMs: 300)
    }

    /// Keystrokes go to the key window. A dialog that a toolkit re-shows while its app is already active can be on top
    /// and focused for accessibility yet not key (Qt), so keys reach the main window instead. Re-activating the app
    /// makes the focused window key; it is done once each time the focused window changes to a non-main window.
    func ensureKeyWindow(_ pid: pid_t) async {
        let needsWatch = lock.withLock { focusWatch[pid] == nil }
        if needsWatch {
            let stream = AXEventCenter.shared.stream(pid: pid)
            let task = Task { [weak self] in
                for await e in stream where e.kind == .focusedWindowChanged || e.kind == .windowCreated {
                    self?.lock.withLock { self?.focusWatch[pid]?.changed = true }
                }
            }
            lock.withLock { focusWatch[pid] = (task, true) }
        }
        guard lock.withLock({ focusWatch[pid]?.changed ?? true }) else { return }
        let appEl = AX.app(pid)
        guard let focused = AX.element(appEl, kAXFocusedWindowAttribute), let fid = AX.windowId(focused) else { return }
        let main = AX.element(appEl, kAXMainWindowAttribute)
        lock.withLock { focusWatch[pid]?.changed = false }
        if let main, CFEqual(main, focused) { return }
        if Self.isPanel(subrole: AX.string(focused, kAXSubroleAttribute), level: Background.window(fid)?.layer) { return }
        // Only when the element that should receive the keys lives in that other window: re-activating the app while
        // an in-place editor in the main window has focus would close the editor and send the keys to the document.
        if let element = AX.element(appEl, kAXFocusedUIElementAttribute), let window = AX.element(element, kAXWindowAttribute),
           let main, CFEqual(window, main) { return }
        if let element = AX.element(appEl, kAXFocusedUIElementAttribute), AX.element(element, kAXWindowAttribute) == nil { return }
        guard !Task.isCancelled, OperationContext.current?.signal.isRevoked != true else { return }
        guard let other = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first else { return }
        // Reserve both activations atomically (Finder detour + restore of `pid`) so a 1-slot budget never strands Finder in front.
        do {
            try AttentionGate.require(.foregroundActivation, count: 2, reason: "re-activate app pid \(pid) via Finder bounce")
        } catch {
            return
        }
        other.activate()
        for _ in 0..<40 where Apps.isFrontmost(pid) {
            if Task.isCancelled || OperationContext.current?.signal.isRevoked == true { return }
            do { try await Task.sleep(nanoseconds: 10_000_000) } catch { return }
        }
        guard !Task.isCancelled, OperationContext.current?.signal.isRevoked != true else { return }
        try? await Apps.activate(pid, consumeAttention: false)
        _ = await Self.waitFocusedWindow(pid: pid, window: fid, timeoutMs: 400)
        if !Task.isCancelled, OperationContext.current?.signal.isRevoked != true {
            try? await Task.sleep(nanoseconds: 60_000_000)
        }
        lock.withLock { focusWatch[pid]?.changed = false }
    }

    /// A floating panel (an inspector, the Colors or Fonts panel) takes keys without being the main window, and it hides
    /// while its app is inactive: the re-activation detour would hide it and send the keys elsewhere. Qt names its tool
    /// panels AXUnknown, so the window server's level (above the normal 0) tells them apart too.
    static func isPanel(subrole: String?, level: Int?) -> Bool {
        subrole == "AXFloatingWindow" || subrole == "AXSystemFloatingWindow" || (level ?? 0) != 0
    }

    /// Holds foreground input back until the person at the Mac has paused using the mouse and keyboard. Returns whether
    /// that took any waiting (they were using it when the input was due).
    @discardableResult
    func yieldToUser() async throws -> Bool {
        let (idle, waited) = await UserPresence.idleWait()
        guard idle else {
            throw DesktopError.userBusy("the mouse or keyboard stayed in use for \(Int(UserPresence.maxWait)) s, so no foreground input was sent")
        }
        return waited
    }

    static func waitFocusedWindow(pid: pid_t, window: CGWindowID?, timeoutMs: Double) async -> Bool {
        @Sendable func ready() -> Bool {
            let app = AX.app(pid)
            if let w = AX.element(app, kAXFocusedWindowAttribute), window == nil || AX.windowId(w) == window,
               AX.boolValue(AX.attribute(w, kAXMainAttribute)) ?? true {
                return true
            }
            return false
        }
        if ready() { return true }
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(max(0, timeoutMs)) * 1_000_000
        let stream = AXEventCenter.shared.stream(pid: pid)
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                for await e in stream where e.kind == .focusedWindowChanged || e.kind == .appActivated || e.kind == .windowCreated {
                    if ready() { return true }
                }
                return false
            }
            group.addTask {
                while DispatchTime.now().uptimeNanoseconds < deadline, !Task.isCancelled,
                      OperationContext.current?.signal.isRevoked != true {
                    if ready() { return true }
                    let now = DispatchTime.now().uptimeNanoseconds
                    let slice = min(UInt64(10_000_000), deadline > now ? deadline - now : 0)
                    guard slice > 0 else { break }
                    do { try await Task.sleep(nanoseconds: slice) } catch { break }
                }
                return ready()
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
    }

    /// The text element (nil handle = focused element) and the UTF-16 range of the first occurrence of `text` in it.
    func textRange(_ h: ElementHandle?, app: AppRef, text: String) throws -> (AXUIElement, NSString, NSRange) {
        guard let el = try h.map(element) ?? AX.element(AX.app(app.pid), kAXFocusedUIElementAttribute) else {
            throw DesktopError.failed("no text element")
        }
        guard let value = AX.string(el, kAXValueAttribute) else { throw DesktopError.unsupported("the element has no text value") }
        let ns = value as NSString
        var range = ns.range(of: text)
        if range.location == NSNotFound { range = ns.range(of: text, options: [.caseInsensitive, .diacriticInsensitive]) }
        guard range.location != NSNotFound else { throw DesktopError.failed("\"\(text)\" is not in the element's text") }
        return (el, ns, range)
    }

    public func textStyle(_ app: AppRef, element h: ElementHandle?, text: String) async throws -> TextStyle {
        try ensureAccessibility()
        let (el, ns, range) = try textRange(h, app: app, text: text)
        var cf = CFRange(location: range.location, length: range.length)
        guard let axRange = AXValueCreate(.cfRange, &cf) else { throw DesktopError.failed("could not build the range") }
        guard let attributed = AX.parameterized(el, "AXAttributedStringForRange", axRange) as? NSAttributedString,
              attributed.length > 0 else {
            throw DesktopError.unsupported("the app does not expose text attributes through accessibility")
        }
        var style = TextStyle(bold: true, italic: true, underline: true, strikethrough: true)
        var runs = 0
        var alignmentRuns = 0
        let string = attributed.string as NSString
        attributed.enumerateAttributes(in: NSRange(location: 0, length: attributed.length)) { attrs, r, _ in
            if string.substring(with: r).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return }
            let font = attrs[NSAttributedString.Key("AXFont")] as? [String: Any]
            let name = font?["AXFontName"] as? String
            let size = (font?["AXFontSize"] as? NSNumber)?.doubleValue
            let traits = name.flatMap { NSFont(name: $0, size: CGFloat(size ?? 12)) }?.fontDescriptor.symbolicTraits ?? []
            let lower = name?.lowercased() ?? ""
            let flag = { (key: String) in ((attrs[NSAttributedString.Key(key)] as? NSNumber)?.intValue ?? 0) != 0 }
            style.bold = style.bold && (traits.contains(.bold) || ["bold", "black", "heavy", "semibold", "demibold"].contains { lower.contains($0) })
            style.italic = style.italic && (traits.contains(.italic) || lower.contains("italic") || lower.contains("oblique"))
            style.underline = style.underline && flag("AXUnderline")
            style.strikethrough = style.strikethrough && flag("AXStrikethrough")
            // AppKit reports the paragraph alignment with the classic constants, whatever the processor.
            let reported = (attrs[NSAttributedString.Key("AXATextAlignmentValue")] ?? attrs[NSAttributedString.Key("AXTextAlignment")]) as? NSNumber
            if reported != nil { alignmentRuns += 1 }
            let alignment = reported.flatMap { [0: TextStyle.Alignment.left, 1: .right, 2: .center, 3: .justified][$0.intValue] }
            if runs == 0 {
                style.fontName = name
                style.size = size
                style.alignment = alignment
            } else {
                // What differs between runs is no property of the whole text.
                if style.fontName != name { style.fontName = nil }
                if style.size != size { style.size = nil }
                if style.alignment != alignment { style.alignment = nil }
            }
            runs += 1
        }
        guard runs > 0 else { return TextStyle() }
        // An app that reports no alignment (Pages) still tells where it draws each line.
        if alignmentRuns == 0 {
            switch Self.layoutAlignment(el, text: ns, range: range) {
            case .aligned(let a): style.alignment = a
            case .mixed: style.alignment = nil
            case .unknown: style.alignmentUnreported = true
            }
        }
        return style
    }

    enum LayoutReading { case aligned(TextStyle.Alignment), mixed, unknown }

    /// The alignment the paragraphs holding `range` show by where their lines are drawn in the element's frame, each
    /// paragraph read on its own (see `TextLayout`): `mixed` when they show different ones.
    /// Samples up to 4 representative lines per paragraph (first, up to 2 interior lines, last) with bounded AX timeouts.
    static func layoutAlignment(_ el: AXUIElement, text: NSString, range: NSRange) -> LayoutReading {
        guard let column = AX.frame(el), text.length > 0, NSMaxRange(range) <= text.length else { return .unknown }
        func parameter(_ name: String, _ value: CFTypeRef) -> CFTypeRef? {
            AX.parameterized(el, name, value)
        }
        func bounds(_ r: NSRange) -> ScreenRect? {
            var cf = CFRange(location: r.location, length: r.length)
            guard let v = AXValueCreate(.cfRange, &cf), let out = parameter("AXBoundsForRange", v) else { return nil }
            var rect = CGRect.zero
            guard CFGetTypeID(out) == AXValueGetTypeID(), AXValueGetValue(out as! AXValue, .cgRect, &rect) else { return nil }
            return ScreenRect(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height)
        }
        func line(of index: Int) -> Int? { (parameter("AXLineForIndex", NSNumber(value: index)) as? NSNumber)?.intValue }
        func lineRange(_ n: Int) -> NSRange? {
            guard let out = parameter("AXRangeForLine", NSNumber(value: n)), CFGetTypeID(out) == AXValueGetTypeID() else { return nil }
            var cf = CFRange()
            guard AXValueGetValue(out as! AXValue, .cfRange, &cf) else { return nil }
            return NSRange(location: cf.location, length: cf.length)
        }
        var found: TextStyle.Alignment?
        var paragraph = text.paragraphRange(for: NSRange(location: range.location, length: 0))
        for _ in 0..<16 {
            guard let first = line(of: paragraph.location), let last = line(of: max(paragraph.location, NSMaxRange(paragraph) - 1)),
                  last >= first, last - first < 64 else { return .unknown }
            let sampleLines: [Int]
            if last - first + 1 <= 4 {
                sampleLines = Array(first...last)
            } else {
                let mid1 = first + (last - first) / 3
                let mid2 = first + (2 * (last - first)) / 3
                var picks = [first]
                if mid1 > first && mid1 < last { picks.append(mid1) }
                if mid2 > mid1 && mid2 < last { picks.append(mid2) }
                picks.append(last)
                sampleLines = picks
            }
            var rects: [ScreenRect] = []
            for n in sampleLines {
                guard let r = lineRange(n) else { return .unknown }
                let part = NSIntersectionRange(r, paragraph)
                // Trailing spaces and the line break take no visible room; leading ones are part of where the text sits.
                var length = part.length
                while length > 0, let c = Unicode.Scalar(text.character(at: part.location + length - 1)), CharacterSet.whitespacesAndNewlines.contains(c) { length -= 1 }
                guard length > 0 else { continue }
                guard let b = bounds(NSRange(location: part.location, length: length)) else { return .unknown }
                rects.append(b)
            }
            guard let a = TextLayout.alignment(lines: rects, column: column) else { return .unknown }
            if let found, found != a { return .mixed }
            found = found ?? a
            let next = NSMaxRange(paragraph)
            guard next < NSMaxRange(range) else { break }
            paragraph = text.paragraphRange(for: NSRange(location: next, length: 0))
        }
        return found.map { .aligned($0) } ?? .unknown
    }

}
