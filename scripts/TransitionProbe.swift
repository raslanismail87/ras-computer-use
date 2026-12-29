import AppKit

@MainActor
private final class TransitionProbe: NSObject {
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 200),
                          styleMask: [.titled], backing: .buffered, defer: false)
    let field = NSTextField(string: "")
    private let alert = NSAlert()
    private var retainedFocus = false
    private var holds = 0
    private var marks = 0
    private var triggers = 0
    private var delayMs = 0

    func show() {
        window.title = "RCU · Übergänge"
        let label = NSTextField(labelWithString: "Prüfwert")
        label.frame = NSRect(x: 24, y: 143, width: 200, height: 20)
        window.contentView?.addSubview(label)
        field.frame = NSRect(x: 24, y: 107, width: 572, height: 26)
        field.setAccessibilityLabel("Prüfwert")
        window.contentView?.addSubview(field)
        window.initialFirstResponder = field
        let buttons = [("Fokus halten", #selector(hold)), ("Dialog öffnen", #selector(trigger)),
                       ("Punkt wählen", #selector(mark))]
        for (i, item) in buttons.enumerated() {
            let button = NSButton(title: item.0, target: self, action: item.1)
            button.refusesFirstResponder = true
            button.frame = NSRect(x: 17 + 202 * i, y: 35, width: 182, height: 36)
            window.contentView?.addSubview(button)
        }
        window.center()
        window.orderFrontRegardless()
    }

    @objc private func hold() {
        holds += 1
        retainedFocus = field.currentEditor() != nil && window.firstResponder === field.currentEditor()
    }

    @objc private func mark() { marks += 1 }

    @objc private func trigger() {
        triggers += 1
        guard triggers == 1 else { return }
        let started = ProcessInfo.processInfo.systemUptime
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(400)) { [self] in
            delayMs = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
            alert.messageText = "Prüfung beendet"
            alert.addButton(withTitle: "Fertig")
            alert.beginSheetModal(for: window)
        }
    }

    func report() {
        let value = field.currentEditor()?.string ?? field.stringValue
        let result: [String: Any] = [
            "pid": getpid(), "window": window.windowNumber,
            "holds": holds, "retainedFocus": retainedFocus, "marks": marks,
            "empty": value.isEmpty, "correct": value == "München 42",
            "triggers": triggers, "sheet": window.attachedSheet != nil, "delayMs": delayMs
        ]
        let data = try! JSONSerialization.data(withJSONObject: result)
        FileHandle.standardOutput.write(data + Data([10]))
    }
}

private let app = NSApplication.shared
app.setActivationPolicy(.regular)
private let probe = TransitionProbe()
probe.show()
FileHandle.standardInput.readabilityHandler = { handle in
    if handle.availableData.isEmpty { exit(0) }
    DispatchQueue.main.async { probe.report() }
}
app.run()
