import AppKit
@preconcurrency import ApplicationServices
import Foundation
import RCUCore

extension MacDesktop {
    func act(_ action: PrimitiveAction, on app: AppRef, preference: DeliveryPreference, window: UInt32?) async throws -> ActionOutcome {
        let start = DispatchTime.now()
        func done(_ mode: DeliveryMode, honored: Bool? = nil, note: String? = nil) -> ActionOutcome {
            ActionOutcome(mode: mode, honored: honored, durationMs: Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6, note: note)
        }
        switch action {
        case .press(let h):
            let el = try element(h)
            try live()
            try await holdFocus(for: el, app: app, preference: preference, window: window)
            if AX.actions(el).contains(kAXPressAction as String) {
                let result = AX.perform(el, kAXPressAction)
                if result == .success {
                    if StageHub.shared.hasSink, let gen = OperationContext.current?.generation, let f = AX.frame(el) {
                        let wid = window ?? AX.element(el, kAXWindowAttribute).flatMap { AX.windowId($0) }
                        StageHub.shared.emit(.axPress(opGen: gen, frame: f, windowId: wid))
                    }
                    return done(.accessibility)
                }
                if AX.isPermissionDenied(result) {
                    throw DesktopError.permissionMissing("Accessibility denied for \(app.name) (grant \(Permissions.responsibleHost()) access to \(app.bundleId ?? app.name))")
                }
                // A press the app may still have performed (it answered late or not at all) is not repeated as a click.
                if !Self.surelyNotPerformed(result) {
                    if StageHub.shared.hasSink, let gen = OperationContext.current?.generation {
                        let wid = window ?? AX.element(el, kAXWindowAttribute).flatMap { AX.windowId($0) }
                        StageHub.shared.emit(.receiptUncertain(opGen: gen, frame: AX.frame(el),
                                                               background: !Apps.isFrontmost(app.pid), windowId: wid))
                    }
                    var o = done(.accessibility, note: "the app did not confirm the press (\(result.rawValue))")
                    o.receipt = .uncertain
                    return o
                }
            }
            guard let f = AX.frame(el) else { throw DesktopError.unsupported("element has no press action and no frame") }
            return try await pointer(.click(f.center, button: .left, count: 1, modifiers: []), app: app, preference: preference,
                                     window: window ?? AX.element(el, kAXWindowAttribute).flatMap { AX.windowId($0) }, start: start)
        case .setValue(let h, let value) where (try? element(h)).flatMap({ AX.string($0, kAXRoleAttribute) }) == "AXPopUpButton":
            let el = try element(h)
            return try await choosePopupItem(value, in: el, app: app, preference: preference, window: window, start: start)
        case .setValue(let h, let value):
            let el = try element(h)
            if AX.string(el, "AXIdentifier") == "PathTextField" {
                lock.withLock { activePathField[app.pid] = el }
            }
            let writeResult = try await Self.writeValueDetailed(value, into: el, prepare: {
                try live()
                try await holdFocus(for: el, app: app, preference: preference, window: window)
            })
            switch writeResult {
            case .matched:
                return done(.accessibility, honored: true)
            case .acceptedUnconfirmed, .rejected:
                // Non-editable AXComboBox (e.g. Qt QComboBox without inner AXTextField): fall back to popup selection
                // ONLY when the AX write was explicitly rejected (not after an accepted-but-unconfirmed write — R5-09).
                if writeResult == .rejected,
                   AX.string(el, kAXRoleAttribute) == "AXComboBox",
                   !AX.elements(el, kAXChildrenAttribute).contains(where: { AX.string($0, kAXRoleAttribute) == "AXTextField" }) {
                    let picked = try await choosePopupItem(value, in: el, app: app, preference: preference, window: window, start: start)
                    if picked.honored == true { return picked }
                }
                var out = done(.accessibility, honored: false)
                if writeResult == .acceptedUnconfirmed { out.receipt = .uncertain }
                return out
            case .unsupported:
                break
            }
            if AX.string(el, kAXRoleAttribute) == "AXComboBox",
               !AX.elements(el, kAXChildrenAttribute).contains(where: { AX.string($0, kAXRoleAttribute) == "AXTextField" }) {
                return try await choosePopupItem(value, in: el, app: app, preference: preference, window: window, start: start)
            }
            return done(.accessibility, honored: false, note: "value not settable")
        case .focus(let h):
            let el = try element(h)
            if AX.string(el, "AXIdentifier") == "PathTextField" {
                lock.withLock { activePathField[app.pid] = el }
            }
            try live()
            // Keys go to the key window, so the element's own window (e.g. a non-modal dialog) is raised and focused too.
            if let window = AX.element(el, kAXWindowAttribute) {
                AX.perform(window, kAXRaiseAction)
                AX.set(window, kAXMainAttribute, kCFBooleanTrue)
                AX.set(AX.app(app.pid), kAXFocusedWindowAttribute, window)
            }
            AX.set(el, kAXFocusedAttribute, kCFBooleanTrue)
            // Honoured only when the app's keyboard focus really is the element (Qt may focus it inside a window that
            // is not key, and keystrokes would then reach another widget).
            let honored = AX.element(AX.app(app.pid), kAXFocusedUIElementAttribute).map { CFEqual($0, el) } ?? false
            return done(.accessibility, honored: honored)
        case .selectText(let h, let text):
            let (el, ns, range) = try textRange(h, app: app, text: text)
            try Self.refuseSecure(el, "select text in")
            guard AX.isSettable(el, kAXSelectedTextRangeAttribute) else {
                throw DesktopError.unsupported("the element's selection cannot be set through accessibility; select with keys")
            }
            try live()
            // Commands such as Bold act on the first responder's selection, so the element must be focused.
            if AX.boolValue(AX.attribute(el, kAXFocusedAttribute)) != true { AX.set(el, kAXFocusedAttribute, kCFBooleanTrue) }
            var cf = CFRange(location: range.location, length: range.length)
            guard let axRange = AXValueCreate(.cfRange, &cf) else { throw DesktopError.failed("could not build the range") }
            AX.set(el, kAXSelectedTextRangeAttribute, axRange)
            let selected = AX.string(el, kAXSelectedTextAttribute)
            return done(.accessibility, honored: selected == ns.substring(with: range),
                        note: "selected \(range.length) characters at \(range.location)")
        case .raise(let h):
            let el = try element(h)
            try live()
            AX.perform(el, kAXRaiseAction)
            AX.set(el, kAXMainAttribute, kCFBooleanTrue)
            return done(.accessibility)
        case .scrollToVisible(let h):
            let el = try element(h)
            try live()
            try await holdFocus(for: el, app: app, preference: preference, window: window)
            let result = AX.perform(el, "AXScrollToVisible")
            return done(.accessibility, honored: result == .success)
        case .menu(let path):
            // 1. Check warm cached menu index (0 IPCs) if valid; 2. Else try lazy single-branch resolution (~1.5 ms,
            // 8–15 IPCs) distinguishing a confirmed branch miss (skipping 35–50 ms full menu-bar rebuild thrash) from
            // inconclusive suffix paths / stalls; 3. Fall back to full `MenuCache` rebuild only when inconclusive.
            var found: (MenuCommand, AXUIElement)?
            var confirmedBranchMiss = false
            if let warm = menuCache.cached(pid: app.pid), let hit = MenuIndexer.find(path, in: warm),
               MenuIndexer.leadsToMenuBar(hit.1, read: MenuIndexer.step) != false {
                found = hit
            }
            if found == nil {
                switch MenuIndexer.resolveDetailed(path: path, pid: app.pid) {
                case .found(let cmd, let el):
                    found = (cmd, el)
                case .branchCheckedNotFound:
                    confirmedBranchMiss = true
                case .inconclusive:
                    break
                }
            }
            if found == nil, !confirmedBranchMiss {
                let index = menuIndex(pid: app.pid, refresh: true)
                found = MenuIndexer.find(path, in: index)
            }
            guard let (cmd, el) = found else { throw DesktopError.failed("menu command not found: \(path.joined(separator: " › "))") }
            let pid = app.pid
            let frontmost = Apps.isFrontmost(pid)
            // Alternates, and commands of a background app that have a shortcut, go through the keyboard: key equivalents
            // are validated when dispatched, while an inactive app's menu items keep stale enabled states (pressing a
            // disabled item reports success and does nothing).
            func enabledNow() -> Bool { AX.boolValue(AX.attribute(el, kAXEnabledAttribute)) ?? cmd.enabled }
            // With no window there is nothing to make key, and app-level commands (New, Open) work through a plain press.
            let appLevel = !frontmost && !cmd.alternate && !Background.hasWindow(pid: pid) && enabledNow()
            try live()
            if appLevel, preference == .backgroundFirst, AX.perform(el, kAXPressAction) == .success {
                if StageHub.shared.hasSink, let gen = OperationContext.current?.generation {
                    StageHub.shared.emitMenuAction(opGen: gen, path: cmd.path, windowId: window)
                }
                return done(.accessibility, note: cmd.displayPath)
            }
            if let combo = cmd.shortcut.flatMap(KeyCombo.init(parsing:)), cmd.alternate || (!frontmost && preference == .backgroundFirst) {
                var outcome = try await keyboard(app: app, preference: preference, window: window, start: start) { poster, target in
                    try poster.key(combo, target: target, phase: .press)
                }
                outcome.note = "\(cmd.displayPath) (sent as its shortcut \(combo))"
                return outcome
            }
            func press() throws {
                try live()
                let result = AX.perform(el, kAXPressAction)
                if result == .success { return }
                // Pressed again only when the first press certainly did not happen (a stale element), never on a late answer.
                guard Self.surelyNotPerformed(result) else { return }
                if let (_, again) = MenuIndexer.resolve(path: path, pid: pid), AX.perform(again, kAXPressAction) == .success {
                    return
                }
                let fresh = menuIndex(pid: pid, refresh: true)
                guard let (_, again) = MenuIndexer.find(path, in: fresh), AX.perform(again, kAXPressAction) == .success else {
                    throw DesktopError.failed("menu press failed: \(cmd.displayPath)")
                }
            }
            let note = cmd.displayPath
            if !frontmost {
                // Without a shortcut: the app takes its window for key (a background app has no key window, so
                // responder-chain commands would go nowhere), then the press, and a report whether something happened. A press
                // without a visible effect may still be on its way, so it is never repeated here.
                if preference == .backgroundFirst, Background.isAvailable, enabledNow(), let target = window ?? Background.focusedWindowId(pid: pid) {
                    let knownUnlisted = freshUnlisted(pid: pid)
                    guard DeliveryHints.effectEvidence else {
                        // The caller judges the effect itself: the app only has to have taken the window for key first.
                        await BackgroundFocus.shared.engage(pid: pid, window: target, knownUnlisted: knownUnlisted)
                        try press()
                        return done(.accessibility, note: note)
                    }
                    let stateBefore = AX.read(el, [kAXTitleAttribute, kAXEnabledAttribute, "AXMenuItemMarkChar", kAXParentAttribute])
                    let hadStateBefore = stateBefore != nil
                    let titleBefore = stateBefore.flatMap { AX.stringValue($0[0]) } ?? ""
                    let enabledBefore = stateBefore.flatMap { AX.boolValue($0[1]) }
                    let markBefore = stateBefore.flatMap { AX.stringValue($0[2]) } ?? ""
                    let parentMenu = stateBefore?[3].flatMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
                    let siblingsBefore = Self.menuSnapshot(parentMenu)
                    let probe = await Self.keyedProbe(pid: pid, window: target, knownUnlisted: knownUnlisted)
                    defer { probe.cancel() }
                    try press()
                    // Flush AppKit's event boundary *before* reading toggle state or waiting on EffectProbe so
                    // responder-chain menu updates commit immediately instead of stalling until perform() returns.
                    if app.toolkit == "appkit" { await endEvent(pid) }
                    // Direct live evidence for toggle/checkable/renaming menu items (avoids waiting out EffectProbe when
                    // only the menu title, checkmark, or enabled state toggled without a visible canvas diff).
                    final class MenuElementBox: @unchecked Sendable {
                        let el: AXUIElement
                        let parent: AXUIElement?
                        init(_ el: AXUIElement, parent: AXUIElement?) {
                            self.el = el
                            self.parent = parent
                        }
                    }
                    let menuBox = MenuElementBox(el, parent: parentMenu)
                    let menuItemChanged: @Sendable () -> Bool = {
                        guard let stateAfter = AX.read(menuBox.el, [kAXTitleAttribute, kAXEnabledAttribute, "AXMenuItemMarkChar"]) else {
                            // Menu item was replaced/removed on toggle (e.g. "Show X" swapped for "Hide X").
                            return hadStateBefore
                        }
                        let titleAfter = AX.stringValue(stateAfter[0]) ?? ""
                        let enabledAfter = AX.boolValue(stateAfter[1])
                        let markAfter = AX.stringValue(stateAfter[2]) ?? ""
                        if titleAfter != titleBefore || markAfter != markBefore || enabledAfter != enabledBefore {
                            return true
                        }
                        if let beforeList = siblingsBefore, let afterList = Self.menuSnapshot(menuBox.parent) {
                            return beforeList.count != afterList.count
                                || zip(beforeList, afterList).contains { $0.0 != $1.0 || $0.1 != $1.1 }
                        }
                        return false
                    }
                    if menuItemChanged() {
                        var outcome = done(.accessibility, note: note)
                        outcome.receipt = .applied
                        return outcome
                    }
                    let probeTimeout = probe.noEffectTimeoutMs
                    let seen = await withTaskGroup(of: Bool?.self) { group in
                        group.addTask { await probe.observed(withinMs: probeTimeout) }
                        group.addTask {
                            for delayMs in [18, 27] {
                                try? await Task.sleep(nanoseconds: UInt64(delayMs) * 1_000_000)
                                if Task.isCancelled { return nil }
                                if menuItemChanged() { return true }
                            }
                            return nil
                        }
                        var observed: Bool?
                        for await result in group {
                            if result == true {
                                group.cancelAll()
                                return true
                            }
                            if let result { observed = result }
                        }
                        return observed ?? false
                    }
                    var outcome = done(.accessibility, note: note + (seen ? "" : ": no effect seen yet in the background"))
                    outcome.receipt = seen ? .applied : .uncertain
                    return outcome
                }
                try await yieldToUser()
                try live()
                try await Apps.activate(pid)
                try await Spaces.follow(pid: pid, window: nil, name: app.name)
                _ = await Self.waitFocusedWindow(pid: pid, window: nil, timeoutMs: 300)
            }
            if enabledNow() {
                try press()
                if StageHub.shared.hasSink, let gen = OperationContext.current?.generation {
                    StageHub.shared.emitMenuAction(opGen: gen, path: cmd.path, windowId: window)
                }
                return done(frontmost ? .accessibility : .foreground, note: note)
            }
            // A command the previous step makes possible (a document still opening) can lag it: wait briefly for it.
            for _ in 0..<50 where !enabledNow() {
                try? await Task.sleep(nanoseconds: 30_000_000)
                try live()
            }
            if enabledNow() {
                try press()
                return done(frontmost ? .accessibility : .foreground, note: note + " (enabled after waiting)")
            }
            // Opening the menus revalidates the item; it is pressed only if it is really enabled.
            await InterruptMonitor.prepareForeground()
            try live()
            guard try await Self.pressThroughOpenMenu(cmd.path, pid: pid) else {
                throw DesktopError.failed("menu command is disabled: \(cmd.displayPath) (its precondition is not met, e.g. nothing is selected)")
            }
            return done(frontmost ? .accessibility : .foreground, note: note + " (revalidated by opening the menu)")
        case .click, .drag, .draw, .hover, .scroll:
            return try await pointer(action, app: app, preference: preference, window: window, start: start)
        case .paste(let text):
            let pasteFocusedEl = AX.element(AX.app(app.pid), kAXFocusedUIElementAttribute)
            if let pasteFocusedEl, Self.isSecureField(pasteFocusedEl) { throw DesktopError.refused("will not paste into a secure (password) field") }
            try Self.validateFocusState(app: app, window: window, preference: preference, checkHidden: true, focusedElement: pasteFocusedEl)
            return try await performPaste(text, app: app, preference: preference, window: window, start: start)
        case .key(let combo), .keyDown(let combo), .keyUp(let combo):
            // A shortcut is the app's command wherever focus is; a plain key edits or moves in the focused element. A release
            // always goes out.
            var release = false
            if case .keyUp = action { release = true }
            let checkHidden = !release && !combo.modifiers.contains(.command)
            let keyFocusedEl: AXUIElement?
            if window != nil || checkHidden || (combo.modifiers == [.command] && combo.key.lowercased() == "a") {
                keyFocusedEl = AX.element(AX.app(app.pid), kAXFocusedUIElementAttribute)
            } else {
                keyFocusedEl = nil
            }
            if window != nil || checkHidden {
                try Self.validateFocusState(app: app, window: window, preference: preference, checkHidden: checkHidden, focusedElement: keyFocusedEl)
            }
            if case .key = action, combo.modifiers == [.command], combo.key.lowercased() == "a",
               Self.selectAll(in: keyFocusedEl) {
                // Select-all inside a text input goes through accessibility, so a following accessibility insert replaces the
                // text instead of racing a keystroke that has not been handled yet.
                return done(.accessibility, note: "selected the focused field's text")
            }
            let phase: EventPoster.KeyPhase = {
                if case .keyDown = action { return .down }
                if case .keyUp = action { return .up }
                return .press
            }()
            return try await keyboard(app: app, preference: preference, window: window, start: start, aimedElement: keyFocusedEl) { poster, target in
                try poster.key(combo, target: target, phase: phase)
            }
        case .type(let text):
            let appEl = AX.app(app.pid)
            let focusedEl = AX.element(appEl, kAXFocusedUIElementAttribute)
            let focusedAttrs = focusedEl.flatMap { AX.read($0, [kAXRoleAttribute, kAXSubroleAttribute]) }
            let focusedRole = focusedAttrs.flatMap { AX.stringValue($0[0]) }
            let focusedSubrole = focusedAttrs.flatMap { AX.stringValue($0[1]) }
            if focusedEl != nil, Self.isSecure(role: focusedRole, subrole: focusedSubrole) {
                throw DesktopError.refused("will not type into a secure (password) field")
            }
            // Text goes to the focused element, also through accessibility: it must sit in the observed window.
            try Self.validateFocusState(app: app, window: window, preference: preference, checkHidden: true, focusedElement: focusedEl)
            // A tab, or a line break outside a multi-line text, is a key a person presses to move on (the next cell, the
            // next field, commit): such text is typed, never written into the field as characters.
            let navigates = text.contains("\t") || (text.contains(where: \.isNewline) && focusedRole != "AXTextArea")
            if Toolkit.of(pid: app.pid) == .appKit {
                if !navigates {
                    try live()
                    switch try Self.insert(text, into: focusedEl) {
                    case .applied: return done(.accessibility, honored: true, note: "inserted at the caret through accessibility")
                    case .mismatch(let shown):
                        // Something was written, but not the requested text: typing on top would duplicate it.
                        throw DesktopError.failed("the text field shows \"\(shown.prefix(80))\" after inserting \"\(text.prefix(80))\"")
                    case .unavailable: break
                    }
                } else if focusedRole != "AXTextArea", let body = Self.singleLineReturnBody(text) {
                    // Single-line AppKit field ending in a single Return: insert the body atomically through
                    // accessibility, flush AppKit's event boundary, then send Return so chunked keystrokes cannot
                    // trigger inline autocomplete (e.g. Safari Smart Search Field Top Hit) before commit.
                    try live()
                    switch try Self.insert(body, into: focusedEl) {
                    case .applied:
                        await endEvent(app.pid)
                        return try await keyboard(app: app, preference: preference, window: window, start: start, aimedElement: focusedEl) { poster, target in
                            try poster.key(KeyCombo(key: "return"), target: target)
                        }
                    case .mismatch(let shown):
                        // Something was written, but not the requested text: never press Return or type on top.
                        throw DesktopError.failed("the text field shows \"\(shown.prefix(80))\" after inserting \"\(body.prefix(80))\"")
                    case .unavailable: break
                    }
                }
            }
            // Narrow auto-paste: transparently use atomic `PasteLoan` paste ONLY for non-ASCII/emoji or >= 120-char
            // payloads (preserving secure-field refusal above, clipboard save/restore, and `RCU_NO_AUTO_PASTE=1`).
            if AttentionGate.allowsActive(.pasteboardChange), Pasteboard.shouldAutoPaste(text, navigates: navigates) {
                return try await performPaste(text, app: app, preference: preference, window: window, start: start)
            }
            // Text inputs take a burst of characters per key event; custom views (keypads, document views, games) read only
            // the first character of each event, so they get one character per event.
            let burst = focusedRole.map { ["AXTextField", "AXSearchField", "AXComboBox", "AXTextArea", "AXIncrementor"].contains($0) } ?? false
            let includeValue = focusedRole != "AXTextArea"
            // The keys go to the app's key window, which a toolkit can keep elsewhere while accessibility names this field
            // focused (Qt after one of its shortcuts took the keyboard): a field that can be read is read before and after,
            // and typing that left it as it was is reported, not trusted. Its first character goes alone and must arrive
            // before the rest is sent, so text aimed at the wrong window costs one stray key, not a line of shortcuts.
            let before = burst ? focusedEl.flatMap { Self.textReading(of: $0, includeValue: includeValue) } : nil
            if StageHub.shared.hasSink, let gen = OperationContext.current?.generation,
               let el = focusedEl, let f = AX.frame(el) {
                StageHub.shared.emit(.textEdit(opGen: gen, frame: f, windowId: window))
            }
            let focusPoints = focusedEl.flatMap { AX.frame($0) }.map { [$0.center] } ?? []
            var outcome: ActionOutcome?
            for (index, (part, units)) in Self.typingParts(text, probing: before?.element != nil).enumerated() {
                let reading = index == 0 ? before : before?.element.flatMap { Self.textReading(of: $0, includeValue: includeValue) }
                let sent: ActionOutcome
                if index > 0, reading != nil, units > 0 {
                    // Part 0 already confirmed keyboard focus and Part 1 has exact `typedTaken` readback (and cannot retry).
                    sent = try await DeliveryHints.$effectEvidence.withValue(false) {
                        try await keyboard(app: app, preference: preference, window: window, start: start, text: true,
                                           aimedElement: focusedEl, around: focusPoints) { poster, target in
                            try poster.type(part, target: target, perEvent: burst ? 20 : 1)
                        }
                    }
                } else {
                    let early: (@Sendable () async -> Bool)?
                    if let base = reading, units > 0 {
                        early = { @Sendable in
                            await Self.typedTaken(after: base, inserted: units,
                                                  read: { base.element.flatMap { Self.textReading(of: $0, includeValue: includeValue) } },
                                                  timeoutMs: 350, pid: app.pid) == true
                        }
                    } else {
                        early = nil
                    }
                    sent = try await keyboard(app: app, preference: preference, window: window, start: start, text: true,
                                              aimedElement: focusedEl, around: focusPoints, earlyReceipt: early) { poster, target in
                        try poster.type(part, target: target, perEvent: burst ? 20 : 1)
                    }
                }
                outcome = outcome.map { o in var o = o; o.durationMs = sent.durationMs; return o } ?? sent
                guard let reading, units > 0 else { continue }
                switch await Self.typedTaken(after: reading, inserted: units, read: { reading.element.flatMap { Self.textReading(of: $0, includeValue: includeValue) } },
                                             timeoutMs: Self.typeReceiptMs, pid: app.pid) {
                case true?: outcome?.receipt = .applied
                case false?:
                    let sentSoFar = part.count < text.count && outcome?.receipt != .applied ? "only its first character was sent" : "it was sent"
                    // Only the first key alone can be sent again: once the first character showed, a repeat would retype it.
                    throw Self.unreceived("the \(focusedRole ?? "field") with keyboard focus still reads as before after typing \"\(text.prefix(60))\" "
                                          + "(\(sentSoFar)): the keys did not reach it; they may have reached another window of \(app.name)",
                                          mode: sent.mode, sawEffect: sent.receipt == .applied, oneKey: index == 0 && part.count == 1)
                case nil: break
                }
            }
            return outcome ?? done(.foreground)
        }
    }

    private func makeDragFeedback(pid: pid_t, windowId: CGWindowID?, background: Bool) async -> EventPoster.DragFeedback {
        let pulse = windowId != nil ? await WindowStreamPool.shared.existingPulse(windowId: windowId!) : nil
        let initialDrag = EventPoster.DragFeedback.dragPasteboardCount()
        return EventPoster.DragFeedback(
            isBackground: background,
            initialDragChangeCount: initialDrag,
            uiEventCount: { AXEventCenter.shared.eventCount(pid: pid) },
            frameSequence: { pulse?.frameSequence ?? 0 }
        )
    }

    private func makeDrawFeedback(strokes: [Stroke], pacing: Int?, pid: pid_t, windowId: CGWindowID,
                                  knownBounds: CGRect?) async -> EventPoster.DrawFeedback? {
        let nonEmpty = strokes.filter { !$0.points.isEmpty }
        guard let firstPts = nonEmpty.first?.points, !firstPts.isEmpty else { return nil }
        let totalPoints = nonEmpty.reduce(0) { $0 + $1.points.count }
        let stepUs = max(EventPoster.strokePacingMicros, pacing ?? 0)
        let estimatedMs = Double(totalPoints * stepUs) / 1000.0
        guard nonEmpty.count > 1 || estimatedMs > 600 else { return nil }
        guard let pulse = await WindowStreamPool.shared.pulse(pid: pid, window: windowId, knownBounds: knownBounds) else { return nil }
        let p0 = firstPts[0]
        let tailPts = firstPts.filter { hypot($0.x - p0.x, $0.y - p0.y) >= 24.0 }
        let startOrFullRect: ScreenRect
        let tailSampler: (@Sendable () -> [Float]?)?
        if !tailPts.isEmpty {
            // Separate start-dot box around `p0` from dragged tail (`>= 24 pt` from `p0`, padded `8 pt` so `p0` stays outside)
            // so canvases that stamp on `leftMouseDown` and drop `leftMouseDragged` are caught reliably.
            startOrFullRect = ScreenRect(x: p0.x - 14.0, y: p0.y - 14.0, width: 28.0, height: 28.0)
            let txs = tailPts.map(\.x), tys = tailPts.map(\.y)
            let tailPad = 8.0
            let tailRect = ScreenRect(
                x: txs.min()! - tailPad,
                y: tys.min()! - tailPad,
                width: max(16.0, (txs.max()! - txs.min()!) + tailPad * 2),
                height: max(16.0, (tys.max()! - tys.min()!) + tailPad * 2)
            )
            tailSampler = { pulse.fineTileMeans(in: tailRect) }
        } else {
            let xs = firstPts.map(\.x), ys = firstPts.map(\.y)
            let pad = 16.0
            startOrFullRect = ScreenRect(
                x: xs.min()! - pad,
                y: ys.min()! - pad,
                width: max(32.0, (xs.max()! - xs.min()!) + pad * 2),
                height: max(32.0, (ys.max()! - ys.min()!) + pad * 2)
            )
            tailSampler = nil
        }
        return EventPoster.DrawFeedback(
            samplePixels: { pulse.fineTileMeans(in: startOrFullRect) },
            sampleDragTailPixels: tailSampler,
            uiEventCount: { AXEventCenter.shared.eventCount(pid: pid) },
            windowTitle: { WindowServer.windowTitle(id: windowId) }
        )
    }

    func pointer(_ action: PrimitiveAction, app: AppRef, preference: DeliveryPreference, window: UInt32?,
                         start: DispatchTime) async throws -> ActionOutcome {
        func elapsed() -> Double { Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6 }
        let points = Self.points(of: action)
        let kind = Self.pointerKind(action)
        let frontmost = Apps.isFrontmost(app.pid)
        let observed = preference == .backgroundFirst && kind != "hover" ? (window ?? Background.focusedWindowId(pid: app.pid)) : nil
        let observedRec = observed.flatMap { Background.window($0) }
        let shown = observedRec?.onScreen == true
        if Self.pointerRoute(preference: preference, canAddressWindows: Background.canAddressWindows, hover: kind == "hover", windowShown: shown) == .background,
           let observed {
            let sheet = self.sheet(of: observed, pid: app.pid)
            let target = sheet.flatMap { s in s.frame.map { f in !points.isEmpty && points.allSatisfy(f.contains) } == true ? s.id : nil } ?? observed
            let targetBounds = target == observed ? observedRec?.bounds : nil
            // A click acts on the key window of an active app (a first click on an inactive window is often only taken as
            // activation), so the app takes the window for key. A stroke goes to the window as it is: a canvas that
            // gains focus by the stroke's own press would take that press for the focus alone.
            let makeKey = !frontmost && kind != "draw"
            let dragFeedback = kind == "drag" ? await makeDragFeedback(pid: app.pid, windowId: target, background: true) : nil
            let drawFeedback: EventPoster.DrawFeedback?
            if case .draw(let strokes, let pacing, _) = action {
                drawFeedback = await makeDrawFeedback(strokes: strokes, pacing: pacing, pid: app.pid, windowId: target, knownBounds: targetBounds)
            } else {
                drawFeedback = nil
            }
            let unaddressedBefore = Background.unaddressedPosts
            let onStrokeStart = Self.stageStrokeEmitter(for: action, background: true, windowId: target)
            Self.emitStagePointer(action, background: true, windowId: target, emitDraw: onStrokeStart == nil)
            let seen = try await inBackground(app, window: target, around: Self.sample(points), activate: makeKey, knownBounds: targetBounds) { poster, _ in
                try Self.deliver(action, poster: poster, target: .process(app.pid), windowId: target, dragFeedback: dragFeedback, drawFeedback: drawFeedback, onStrokeStart: onStrokeStart)
            }
            let unaddressed = Self.unaddressedNote(Background.unaddressedPosts - unaddressedBefore)
            if let unaddressed { Diagnostics.write("rcu: \(unaddressed) (\(app.name))\n") }
            guard let seen else { return ActionOutcome(mode: .background, durationMs: elapsed(), note: unaddressed) }
            if !seen, StageHub.shared.hasSink, let gen = OperationContext.current?.generation {
                StageHub.shared.emit(.receiptUncertain(opGen: gen, frame: Self.gestureEnvelope(points, pad: 12),
                                                       background: true, windowId: target))
            }
            let note = [seen ? nil : "no effect of the background pointer input seen yet", unaddressed].compactMap { $0 }.joined(separator: "; ")
            return ActionOutcome(mode: .background, durationMs: elapsed(), note: note.isEmpty ? nil : note, receipt: seen ? .applied : .uncertain)
        }
        try AttentionGate.require(.physicalCursorMove, reason: "foreground pointer \(kind) on \(app.name)")
        try await yieldToUser()
        try live()
        let wasInFront = Apps.isFrontmost(app.pid)
        let shownWindow = window ?? Background.focusedWindowId(pid: app.pid)
        if !wasInFront {
            let destination = Array(points.prefix(1))
            var alreadyAnimating = false
            if let shownWindow {
                alreadyAnimating = await WindowStreamPool.shared.isAnimating(windowId: shownWindow, in: Self.gestureEnvelope(destination, pad: 80))
            }
            try live()
            try await Apps.activate(app.pid)
            try await Spaces.follow(pid: app.pid, window: shownWindow, name: app.name)
            await Self.waitOnScreen(shownWindow)
            await Self.awaitInFront(pid: app.pid, window: shownWindow, at: destination, alreadyAnimating: alreadyAnimating)
        } else if let shownWindow, Background.window(shownWindow)?.onScreen != true {
            try await Spaces.follow(pid: app.pid, window: shownWindow, name: app.name)
            await Self.waitOnScreen(shownWindow)
        }
        let dragFeedback = kind == "drag" ? await makeDragFeedback(pid: app.pid, windowId: shownWindow, background: false) : nil
        if StageHub.shared.hasSink, let env = Self.gestureEnvelope(points, pad: 24) {
            await StageHub.shared.prepareForegroundGesture(env)
        }
        defer { StageHub.shared.finishForegroundGesture() }
        let onStrokeStart = Self.stageStrokeEmitter(for: action, background: false, windowId: shownWindow)
        let onGlidePoint = Self.stageGlideEmitter(windowId: shownWindow)
        let onTipPoint = Self.stageGlideEmitter(windowId: shownWindow)
        Self.emitStagePointer(action, background: false, windowId: shownWindow, emitDraw: onStrokeStart == nil)
        try await EventPoster.shared.run(validate: { try Self.validatePointer(points, app: app, window: window) }) { poster in
            try Self.deliver(action, poster: poster, target: .hid, windowId: nil, warmForeground: wasInFront,
                             dragFeedback: dragFeedback, onGlidePoint: onGlidePoint, onTipPoint: onTipPoint,
                             onStrokeStart: onStrokeStart)
        }
        return ActionOutcome(mode: .foreground, durationMs: elapsed())
    }

    private static func gestureEnvelope(_ points: [ScreenPoint], pad: Double) -> ScreenRect? {
        guard let first = points.first else { return nil }
        var minX = first.x, maxX = first.x, minY = first.y, maxY = first.y
        for p in points {
            if p.x < minX { minX = p.x }; if p.x > maxX { maxX = p.x }
            if p.y < minY { minY = p.y }; if p.y > maxY { maxY = p.y }
        }
        return ScreenRect(x: minX - pad, y: minY - pad, width: max(2, maxX - minX + pad * 2), height: max(2, maxY - minY + pad * 2))
    }

    private static func stageGlideEmitter(windowId: CGWindowID?) -> (@Sendable (ScreenPoint) -> Void)? {
        guard StageHub.shared.hasSink, let gen = OperationContext.current?.generation else { return nil }
        return { pt in
            StageHub.shared.emit(.pointerMove(opGen: gen, point: pt, background: false, windowId: windowId))
        }
    }

    private static func stageStrokeEmitter(for action: PrimitiveAction, background: Bool, windowId: CGWindowID?) -> (@Sendable (Stroke) -> Void)? {
        guard case .draw = action, StageHub.shared.hasSink, let gen = OperationContext.current?.generation else { return nil }
        return { s in
            guard !s.points.isEmpty else { return }
            StageHub.shared.emit(.pointerDraw(opGen: gen, points: s.points, pressures: s.pressures, background: background, windowId: windowId))
        }
    }

    private static func emitStagePointer(_ action: PrimitiveAction, background: Bool, windowId: CGWindowID?, emitDraw: Bool = true) {
        guard StageHub.shared.hasSink, let gen = OperationContext.current?.generation else { return }
        switch action {
        case .click(let pt, let button, let count, _):
            StageHub.shared.emit(.pointerClick(opGen: gen, point: pt, button: button, count: count, background: background, windowId: windowId))
        case .drag(let pts, _, _, _):
            if !pts.isEmpty { StageHub.shared.emit(.pointerDrag(opGen: gen, points: pts, background: background, windowId: windowId)) }
        case .draw(let strokes, _, _):
            guard emitDraw else { return }
            for s in strokes where !s.points.isEmpty {
                StageHub.shared.emit(.pointerDraw(opGen: gen, points: s.points, pressures: s.pressures, background: background, windowId: windowId))
            }
        case .hover(let pt, _):
            StageHub.shared.emit(.pointerMove(opGen: gen, point: pt, background: background, windowId: windowId))
        case .scroll(let pt, let dx, let dy, _):
            StageHub.shared.emit(.pointerScroll(opGen: gen, point: pt, dx: dx, dy: dy, background: background, windowId: windowId))
        default:
            break
        }
    }

    /// The most the windows of an app brought to the front are waited for.
    static let inFrontCeilingMs = 1500

    /// Waits (bounded) until an app brought to the front has taken it in: the window server names it front at once, but
    /// the app orders its windows forward only once it has handled the activation, and a press that comes first lands on
    /// the window that was there (or is taken as the click that activates the app). So the app must be frontmost
    /// and own the top window at every point, and the window's repaint in its active look must have gone quiet.
    static func awaitInFront(pid: pid_t, window: CGWindowID?, at points: [ScreenPoint], alreadyAnimating: Bool = false) async {
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(inFrontCeilingMs) * 1_000_000
        // Judged as the last check before delivery judges it: the window at the point is the app's (or none is there).
        let ordinaryWindow = window.flatMap { Background.window($0)?.layer == 0 ? $0 : nil }
        func ready() -> Bool {
            guard Apps.frontmostPid() == pid else { return false }
            return points.allSatisfy { p in
                guard let top = Background.topWindow(at: CGPoint(x: p.x, y: p.y)) else { return true }
                return top.pid == pid && acceptsTopWindow(top.id, layer: top.layer, target: ordinaryWindow)
            }
        }
        var waited = false
        while !ready(), DispatchTime.now().uptimeNanoseconds < deadline, !Task.isCancelled, (try? OperationContext.checkLive()) != nil {
            // An app slow to take the activation in (one the system let idle in the background) gets its window brought
            // forward by the window server, as a click on it would.
            if !waited, let window { Background.setFrontProcess(pid, window: window) }
            waited = true
            do { try await Task.sleep(nanoseconds: 5_000_000) } catch { break }
        }
        guard waited, !alreadyAnimating, let window, ready() else { return }
        let quietEnd = DispatchTime.now().uptimeNanoseconds + UInt64(BackgroundFocus.repaintCeilingMs) * 1_000_000
        while DispatchTime.now().uptimeNanoseconds < quietEnd, !Task.isCancelled, (try? OperationContext.checkLive()) != nil {
            let probe = await EffectProbe.start(pid: pid, window: window, around: points)
            let changed = await probe.observed(withinMs: BackgroundFocus.repaintQuietMs)
            probe.cancel()
            if !changed { break }
        }
    }

    enum Route: Equatable { case background, frontmostHID, activate }

    /// How pointer input goes, from what is possible alone; nothing an earlier delivery showed or missed changes it.
    /// Addressed to the observed window, pointer input needs neither the cursor nor the front: the window may be covered,
    /// the person keeps their pointer, and a frontmost app is not interrupted either. A hover is the exception: what it
    /// reveals follows the real cursor. A window on another Space (or minimized) takes no such input: the app is brought
    /// forward, as a person would switch to it, and gets real input once the window shows.
    static func pointerRoute(preference: DeliveryPreference, canAddressWindows: Bool, hover: Bool, windowShown: Bool) -> Route {
        preference == .backgroundFirst && canAddressWindows && !hover && windowShown ? .background : .activate
    }

    static func pointerKind(_ action: PrimitiveAction) -> String {
        switch action {
        case .draw: return "draw"
        case .drag: return "drag"
        case .hover: return "hover"
        case .scroll: return "scroll"
        default: return "click"
        }
    }

    /// The points that say where an effect must show: all of a click, a spread of a long stroke.
    static func sample(_ points: [ScreenPoint]) -> [ScreenPoint] {
        guard points.count > 64 else { return points }
        let xs = points.map(\.x), ys = points.map(\.y)
        return [ScreenPoint(x: xs.min()!, y: ys.min()!), ScreenPoint(x: xs.max()!, y: ys.max()!)]
    }

    /// Sends one batch to a background app's window, which the app takes for key from here until the run settles (see
    /// `BackgroundFocus`); the person's own app is not touched. `text` marks a batch that carries text (typing, a paste).
    /// Returns whether an effect showed within the probe interval. That is a report: nothing in the desktop routes
    /// later input on it.
    func inBackground(_ app: AppRef, window target: CGWindowID, around points: [ScreenPoint] = [], activate: Bool = true,
                              text: Bool = false, knownBounds: CGRect? = nil,
                              earlyReceipt: (@Sendable () async -> Bool)? = nil,
                              _ body: @escaping @Sendable (EventPoster, _ recheck: @escaping @Sendable () throws -> Void) throws -> Void) async throws -> Bool? {
        let bounds: CGRect
        if let knownBounds {
            bounds = knownBounds
        } else {
            guard let rec = Background.window(target), rec.onScreen else {
                throw DesktopError.destinationChanged("the observed window of \(app.name) is no longer on screen")
            }
            bounds = rec.bounds
        }
        let front = activate ? FrontApp.pid() : nil
        let check: @Sendable () throws -> Void = {
            try Self.validateBackground(app: app, window: target, front: front, activated: activate, text: text)
        }
        let knownUnlisted = freshUnlisted(pid: app.pid)
        // The caller judges the effect itself: the input goes out without a probe, queued behind the records that make
        // the window key. Modifier restatement is coalesced into the same `EventPoster.run` batch ahead of validation so
        // Command from `makeKey` is always cleared even if `check()` refuses the batch.
        guard DeliveryHints.effectEvidence else {
            let engaged = activate ? await BackgroundFocus.shared.engage(pid: app.pid, window: target, wait: false,
                                                                         knownUnlisted: knownUnlisted, restateNow: false) : false
            try await EventPoster.shared.run { poster in
                if engaged { try poster.idle(target: .process(app.pid)) }
                try check()
                try body(poster, check)
            }
            return nil
        }
        let probe = activate ? await Self.keyedProbe(pid: app.pid, window: target, around: points,
                                                     knownBounds: bounds, knownUnlisted: knownUnlisted)
            : await EffectProbe.start(pid: app.pid, window: target, around: points, knownBounds: bounds)
        defer { probe.cancel() }
        try await EventPoster.shared.run(validate: check) { try body($0, check) }
        let probeTimeout = probe.noEffectTimeoutMs
        if let earlyReceipt {
            return await withTaskGroup(of: Bool?.self) { group in
                group.addTask { await probe.observed(withinMs: probeTimeout) }
                group.addTask { await earlyReceipt() ? true : nil }
                var observed: Bool?
                for await result in group {
                    if result == true {
                        group.cancelAll()
                        return true
                    }
                    if let result { observed = result }
                }
                return observed ?? false
            }
        }
        return await probe.observed(withinMs: probeTimeout)
    }

    /// The probe that judges input to a background window the app is to take for key, started once the window shows
    /// its key look (see `BackgroundFocus.engage(pid:window:baseline:quiet:)`).
    static func keyedProbe(pid: pid_t, window: CGWindowID, around points: [ScreenPoint] = [],
                                   knownBounds: CGRect? = nil, knownUnlisted: Set<CGWindowID>? = nil) async -> EffectProbe {
        // Fast path: when this process already holds background focus on `window`, skip redundant `isAnimating` and
        // `BackgroundFocus.engage` IPCs and start the probe directly against the already-key window.
        if BackgroundFocus.shared.isHolding(pid: pid, window: window), !Apps.isFrontmost(pid) {
            return await EffectProbe.start(pid: pid, window: window, around: points, knownBounds: knownBounds)
        }
        let region: ScreenRect? = points.isEmpty ? nil : {
            let xs = points.map(\.x), ys = points.map(\.y)
            return ScreenRect(x: xs.min()! - 80, y: ys.min()! - 80, width: xs.max()! - xs.min()! + 160, height: ys.max()! - ys.min()! + 160)
        }()
        let animating = await WindowStreamPool.shared.isAnimating(windowId: window, in: region)
        final class ReusableProbe: @unchecked Sendable {
            var probe: EffectProbe?
        }
        let holder = ReusableProbe()
        return await BackgroundFocus.shared.engage(
            pid: pid,
            window: window,
            baseline: {
                if let existing = holder.probe {
                    existing.resetBaseline()
                    return existing
                }
                return await EffectProbe.start(pid: pid, window: window, around: points, knownBounds: knownBounds)
            },
            quiet: { ms in
                if let existing = holder.probe {
                    existing.resetBaseline()
                    return !(await existing.observed(withinMs: ms, keepAlive: true))
                }
                let p = await EffectProbe.start(pid: pid, window: window, around: points, knownBounds: knownBounds)
                if p.hasPulse {
                    holder.probe = p
                    return !(await p.observed(withinMs: ms, keepAlive: true))
                }
                defer { p.cancel() }
                return !(await p.observed(withinMs: ms))
            },
            knownUnlisted: knownUnlisted,
            alreadyAnimating: animating
        )
    }

    /// Background input goes to the app's process, which hands it to its key window. That window must still be on
    /// screen; when the app was made to take it for key, the person must not have switched apps since (what was
    /// arranged would no longer describe the screen, and the input would reach whatever window is key now). Text never
    /// goes to a secure field.
    static func validateBackground(app: AppRef, window: CGWindowID, front: pid_t?, activated: Bool, text: Bool,
                                   facts: WindowFacts = WindowFacts()) throws {
        guard facts.onScreen(window) else {
            throw DesktopError.destinationChanged("the observed window of \(app.name) closed before the input was sent")
        }
        if activated, facts.frontmostPid() != front {
            throw DesktopError.destinationChanged("another app came to the front before the input was sent")
        }
        if text, let now = facts.focusedElement(app.pid), facts.isSecure(now) {
            throw DesktopError.refused("will not send text to a secure (password) field")
        }
    }

    /// The window-server facts destination checks read; replaced in tests.
    struct WindowFacts: Sendable {
        var frontmostPid: @Sendable () -> pid_t? = { FrontApp.pid() }
        var focusedWindow: @Sendable (pid_t) -> CGWindowID? = { Background.focusedWindowId(pid: $0) }
        var owner: @Sendable (CGWindowID) -> pid_t? = { Background.window($0)?.pid }
        var topWindow: @Sendable (CGPoint) -> (id: CGWindowID, pid: pid_t)? = { p in Background.topWindow(at: p).map { ($0.id, $0.pid) } }
        var layer: @Sendable (CGWindowID) -> Int? = { Background.window($0)?.layer }
        var onScreen: @Sendable (CGWindowID) -> Bool = { Background.window($0)?.onScreen == true }
        var focusedElement: @Sendable (pid_t) -> AXUIElement? = { AX.element(AX.app($0), kAXFocusedUIElementAttribute) }
        var isSecure: @Sendable (AXUIElement) -> Bool = { MacDesktop.isSecureField($0) }
    }

    private static func acceptsTopWindow(_ id: CGWindowID, layer: @autoclosure () -> Int?, target: CGWindowID?) -> Bool {
        guard let target, target != id else { return true }
        return (layer() ?? 0) > 0
    }

    /// The window under the first point must belong to the app (or to the process that owns its windows): a click must
    /// not land in another app that moved in front. The observed window must be on screen: activation does not show a
    /// minimized window or one on another Space of the app, and the input would reach the app's other windows.
    static func validatePointer(_ points: [ScreenPoint], app: AppRef, window: CGWindowID?, facts: WindowFacts = WindowFacts()) throws {
        guard facts.frontmostPid() == app.pid else {
            throw DesktopError.destinationChanged("another app came to the front before the input was sent")
        }
        if let window, !facts.onScreen(window) {
            throw DesktopError.destinationChanged("the observed window of \(app.name) is not on screen")
        }
        guard let first = points.first, let top = facts.topWindow(CGPoint(x: first.x, y: first.y)) else { return }
        if top.pid == app.pid, !acceptsTopWindow(top.id, layer: facts.layer(top.id), target: window) {
            throw DesktopError.destinationChanged("another window of \(app.name) is in front of the observed window at the target point")
        }
        var owners: Set<pid_t> = [app.pid]
        for w in [window, facts.focusedWindow(app.pid)].compactMap({ $0 }) {
            if let pid = facts.owner(w) { owners.insert(pid) }
        }
        guard owners.contains(top.pid) else {
            let name = NSRunningApplication(processIdentifier: top.pid)?.localizedName ?? "pid \(top.pid)"
            throw DesktopError.destinationChanged("a window of \(name) is in front of \(app.name) at the target point")
        }
    }

    /// Accessibility errors that mean the action never ran (the element is gone or cannot do it). Others, such as
    /// "cannot complete" when the app answers late, leave it open whether the action happened.
    static func surelyNotPerformed(_ e: AXError) -> Bool {
        [.invalidUIElement, .actionUnsupported, .illegalArgument, .attributeUnsupported, .noValue].contains(e)
    }

    static func points(of action: PrimitiveAction) -> [ScreenPoint] {
        switch action {
        case .click(let p, _, _, _), .hover(let p, _), .scroll(let p, _, _, _): return [p]
        case .drag(let pts, _, _, _): return pts
        case .draw(let strokes, _, _): return strokes.flatMap(\.points)
        default: return []
        }
    }

    private static func deliver(_ action: PrimitiveAction, poster: EventPoster, target: EventPoster.Target, windowId: CGWindowID?,
                                warmForeground: Bool = false,
                                dragFeedback: EventPoster.DragFeedback? = nil,
                                drawFeedback: EventPoster.DrawFeedback? = nil,
                                onGlidePoint: (@Sendable (ScreenPoint) -> Void)? = nil,
                                onTipPoint: (@Sendable (ScreenPoint) -> Void)? = nil,
                                onStrokeStart: (@Sendable (Stroke) -> Void)? = nil) throws {
        switch action {
        case .click(let p, let button, let count, let mods):
            try poster.click(p, button: button, count: count, modifiers: Set(mods), target: target, windowId: windowId, onGlidePoint: onGlidePoint)
        case .drag(let points, let pacing, let button, let mods):
            try poster.drag(points, pacingMicros: pacing, button: button, modifiers: Set(mods), target: target, windowId: windowId, feedback: dragFeedback, onGlidePoint: onGlidePoint, onTipPoint: onTipPoint)
        case .draw(let strokes, let pacing, let mods):
            try poster.draw(strokes, pacingMicros: pacing, modifiers: Set(mods), target: target, windowId: windowId, warmForeground: warmForeground, feedback: drawFeedback, onGlidePoint: onGlidePoint, onTipPoint: onTipPoint, onStrokeStart: onStrokeStart)
        case .hover(let p, let dwell):
            try poster.move(p, target: target, onGlidePoint: onGlidePoint)
            if dwell > 0 { usleep(UInt32(dwell) * 1000) }
        case .scroll(let p, let dx, let dy, let mods):
            try poster.scroll(p, dx: dx, dy: dy, modifiers: Set(mods), target: target, windowId: windowId, onGlidePoint: onGlidePoint)
        default:
            break
        }
    }

    /// Activating an app whose window is on another Space switches to that Space with an animation; input waits (bounded)
    /// until the window is on screen.
    static func waitOnScreen(_ window: CGWindowID?, timeoutMs: Int = 1500) async {
        guard let window else { return }
        for _ in 0..<(timeoutMs / 10) {
            if Background.window(window)?.onScreen == true { return }
            if Task.isCancelled || OperationContext.current?.signal.isRevoked == true { return }
            do { try await Task.sleep(nanoseconds: 10_000_000) } catch { return }
        }
    }

}
