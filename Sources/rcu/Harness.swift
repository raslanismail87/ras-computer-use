import AppKit
import ArgumentParser
import Foundation

/// A small AppKit window that logs every mouse and keyboard event it receives (JSON lines), for verifying input fidelity.
struct Harness: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Open the input test window (logs received events).")
    @Option(help: "Event log path (JSON lines).") var log: String = "bench/tmp/harness.jsonl"
    @Flag(help: "Do not activate the window on launch.") var background = false

    @MainActor
    func run() async throws {
        FileManager.default.createFile(atPath: log, contents: nil)
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: log))
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        NSEvent.isMouseCoalescingEnabled = false
        let controller = HarnessController(log: handle)
        controller.show(activate: !background)
        objc_setAssociatedObject(app, "controller", controller, .OBJC_ASSOCIATION_RETAIN)
        app.run()
    }
}

@MainActor
final class HarnessController: NSObject, NSWindowDelegate {
    let log: FileHandle
    var window: NSWindow!
    var second: NSWindow!
    var laterCount = 0
    var laterLabel: NSTextField!

    init(log: FileHandle) { self.log = log }

    func write(_ dict: [String: Any]) {
        var d = dict
        d["t"] = Double(DispatchTime.now().uptimeNanoseconds) / 1e6
        if let data = try? JSONSerialization.data(withJSONObject: d), let line = String(data: data, encoding: .utf8) {
            log.write((line + "\n").data(using: .utf8)!)
        }
    }

    func show(activate: Bool) {
        window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 640, height: 420),
                          styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "RCU Harness"
        window.delegate = self
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 420))
        let canvas = HarnessCanvas(frame: NSRect(x: 10, y: 10, width: 400, height: 400))
        canvas.controller = self
        canvas.setAccessibilityElement(true)
        canvas.setAccessibilityRole(.group)
        canvas.setAccessibilityLabel("Canvas")
        root.addSubview(canvas)
        let label = NSTextField(labelWithString: "Name")
        label.frame = NSRect(x: 420, y: 370, width: 200, height: 20)
        root.addSubview(label)
        let name = HarnessTextField(frame: NSRect(x: 420, y: 340, width: 200, height: 24))
        name.controller = self
        name.setAccessibilityLabel("Name")
        root.addSubview(name)
        let secure = NSSecureTextField(frame: NSRect(x: 420, y: 300, width: 200, height: 24))
        secure.setAccessibilityLabel("Password")
        root.addSubview(secure)
        let button = NSButton(title: "Go", target: self, action: #selector(go))
        button.frame = NSRect(x: 420, y: 260, width: 80, height: 28)
        root.addSubview(button)
        let toggle = NSButton(checkboxWithTitle: "Toggle", target: self, action: #selector(toggled(_:)))
        toggle.frame = NSRect(x: 420, y: 230, width: 120, height: 24)
        root.addSubview(toggle)
        // An effect that shows well after the press (a slow document creation): it must not be pressed twice.
        let later = NSButton(title: "Later", target: self, action: #selector(laterPressed))
        later.frame = NSRect(x: 420, y: 190, width: 80, height: 28)
        root.addSubview(later)
        laterLabel = NSTextField(labelWithString: "Later: 0")
        laterLabel.frame = NSRect(x: 510, y: 194, width: 120, height: 20)
        laterLabel.setAccessibilityLabel("Later count")
        root.addSubview(laterLabel)
        window.contentView = root
        // A second, smaller document window of the same app, for routing input to the observed window only.
        second = NSWindow(contentRect: NSRect(x: 900, y: 200, width: 320, height: 160), styleMask: [.titled], backing: .buffered, defer: false)
        second.title = "RCU Harness 2"
        let secondRoot = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 160))
        let field = HarnessTextField(frame: NSRect(x: 20, y: 60, width: 280, height: 24))
        field.controller = self
        field.setAccessibilityLabel("Second")
        secondRoot.addSubview(field)
        second.contentView = secondRoot
        second.orderFront(nil)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(canvas)
        if activate { NSApp.activate(ignoringOtherApps: true) }
        write(["type": "ready", "frame": [window.frame.minX, window.frame.minY, window.frame.width, window.frame.height],
               "windows": [window.windowNumber, second.windowNumber]])
    }

    @objc func laterPressed() {
        write(["type": "button", "title": "Later"])
        // A run-loop timer: the harness's main thread runs the app's run loop, not the main dispatch queue.
        let timer = Timer(timeInterval: 0.7, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.laterCount += 1
                self.laterLabel.stringValue = "Later: \(self.laterCount)"
                self.write(["type": "later", "count": self.laterCount])
            }
        }
        RunLoop.main.add(timer, forMode: .common)
    }

    @objc func go() { write(["type": "button", "title": "Go"]) }
    @objc func toggled(_ sender: NSButton) { write(["type": "toggle", "state": sender.state == .on]) }

    func windowWillClose(_ notification: Notification) { NSApp.terminate(nil) }
}

final class HarnessCanvas: NSView {
    weak var controller: HarnessController?
    var marks: [NSPoint] = []

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.white.setFill()
        bounds.fill()
        NSColor.black.setFill()
        for m in marks { NSRect(x: m.x - 6, y: m.y - 6, width: 12, height: 12).fill() }
    }

    private func logMouse(_ type: String, _ event: NSEvent) {
        let screen = NSEvent.mouseLocation
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        controller?.write(["type": type, "x": screen.x, "y": primaryHeight - screen.y, "clicks": event.clickCount,
                           "mods": Int(event.modifierFlags.intersection(.deviceIndependentFlagsMask).rawValue)])
    }

    override func mouseDown(with event: NSEvent) {
        logMouse("down", event)
        marks.append(convert(event.locationInWindow, from: nil))
        needsDisplay = true
        displayIfNeeded()
        controller?.write(["type": "drawn"])
    }
    override func mouseDragged(with event: NSEvent) { logMouse("drag", event) }
    override func mouseUp(with event: NSEvent) { logMouse("up", event) }
    override func rightMouseDown(with event: NSEvent) { logMouse("rdown", event) }

    override func keyDown(with event: NSEvent) {
        controller?.write(["type": "keydown", "code": Int(event.keyCode), "chars": event.characters ?? "",
                           "base": event.charactersIgnoringModifiers ?? "",
                           "mods": Int(event.modifierFlags.intersection(.deviceIndependentFlagsMask).rawValue)])
    }
    override func keyUp(with event: NSEvent) { controller?.write(["type": "keyup", "code": Int(event.keyCode)]) }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        controller?.write(["type": "keyequiv", "code": Int(event.keyCode), "base": event.charactersIgnoringModifiers ?? "",
                           "mods": Int(event.modifierFlags.intersection(.deviceIndependentFlagsMask).rawValue)])
        return true
    }
}

final class HarnessTextField: NSTextField {
    weak var controller: HarnessController?
    override func textDidChange(_ notification: Notification) {
        super.textDidChange(notification)
        controller?.write(["type": "text", "value": stringValue, "field": accessibilityLabel() ?? ""])
    }
}
