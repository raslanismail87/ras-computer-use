import AppKit
import ArgumentParser
import RCUBench
import RCUCore

struct Challenge: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Open an independent, seeded Mac control trial.")
    @Option var seed: UInt64 = 1
    @Option var record: String?
    @Option var preview: String?
    @Flag var hazard = false
    @Flag var expanded = false

    @MainActor
    func run() async throws {
        let app = NSApplication.shared
        if let preview, record == nil {
            let board = TrialBoard(frame: NSRect(x: 0, y: 0, width: 848, height: 638))
            board.trial = ControlTrial(seed: seed, hazard: hazard)
            board.appearance = NSAppearance(named: .aqua)
            board.setup()
            if expanded { board.expandPreview() }
            guard let image = board.bitmapImageRepForCachingDisplay(in: board.bounds) else {
                throw ValidationError("Cannot create preview")
            }
            board.cacheDisplay(in: board.bounds, to: image)
            guard let png = image.representation(using: .png, properties: [:]) else {
                throw ValidationError("Cannot encode preview")
            }
            try png.write(to: URL(fileURLWithPath: preview), options: .withoutOverwriting)
            return
        }
        guard let record, preview == nil, !expanded else { throw ValidationError("Choose either --record or --preview") }
        app.setActivationPolicy(.regular)
        NSEvent.isMouseCoalescingEnabled = false
        let log = URL(fileURLWithPath: record)
        try Data().write(to: log, options: .withoutOverwriting)
        let window = TrialWindow(seed: seed, log: try FileHandle(forWritingTo: log), hazard: hazard)
        window.show()
        let parent = DispatchSource.makeProcessSource(identifier: getppid(), eventMask: .exit, queue: .main)
        parent.setEventHandler { Darwin.exit(0) }
        parent.resume()
        app.run()
        parent.cancel()
    }
}

@MainActor
private final class TrialWindow: NSWindow, NSWindowDelegate {
    private let board: TrialBoard
    private let log: FileHandle
    private let began = ProcessInfo.processInfo.systemUptime
    private var time: Double { ProcessInfo.processInfo.systemUptime - began }
    private var hover: DispatchWorkItem?
    private var edge: DispatchWorkItem?

    init(seed: UInt64, log: FileHandle, hazard: Bool) {
        self.log = log
        board = TrialBoard(frame: NSRect(x: 0, y: 0, width: 848, height: 638))
        board.trial = ControlTrial(seed: seed, hazard: hazard)
        super.init(
            contentRect: board.bounds, styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        title = "Pointer Lab"
        isReleasedWhenClosed = false
        acceptsMouseMovedEvents = true
        appearance = NSAppearance(named: .aqua)
        delegate = self
        contentView = board
        board.setup()
        center()
    }

    private func record(_ value: ControlTrial.Entry) {
        board.trial.apply(value)
        do { try log.write(contentsOf: JSONEncoder().encode(value) + Data([10])) } catch { NSApp.terminate(nil) }
    }

    func show() {
        makeKeyAndOrderFront(nil)
        NSApp.activate()
        record(.begin(seed: board.trial.seed, hazard: board.trial.hazard, pid: getpid()))
    }

    private func updateEdge() {
        guard board.trial.overEdge else {
            edge?.cancel()
            edge = nil
            return
        }
        guard edge == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.edge = nil
            self.record(.advance)
            self.board.needsDisplay = true
            self.updateEdge()
        }
        edge = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
    }

    override func sendEvent(_ event: NSEvent) {
        let raw = board.convert(event.locationInWindow, from: nil)
        let point = ScreenPoint(x: raw.x, y: raw.y)
        guard board.bounds.contains(raw) || board.trial.active != nil else { return super.sendEvent(event) }
        let kind: BenchEvent.Kind
        switch event.type {
        case .mouseMoved:
            let old = board.trial.opened
            record(.hover(point, time: time))
            if old != board.trial.opened { board.needsDisplay = true }
            if board.trial.parent.contains(point) && hover == nil && !board.trial.opened {
                let work = DispatchWorkItem { [weak self] in
                    guard let self, let current = self.board.trial.pointer else { return }
                    self.hover = nil
                    self.record(.hover(current, time: self.time))
                    self.board.needsDisplay = true
                }
                hover = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.23, execute: work)
            } else if !board.trial.parent.contains(point) {
                hover?.cancel()
                hover = nil
            }
            return
        case .scrollWheel:
            let dy = -event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 1 : 16)
            record(.scroll(point, dy: dy, time: time))
            board.needsDisplay = true
            return
        case .leftMouseDown, .rightMouseDown, .otherMouseDown: kind = .down
        case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged: kind = .drag
        case .leftMouseUp, .rightMouseUp, .otherMouseUp: kind = .up
        default: return super.sendEvent(event)
        }
        let e = BenchEvent(kind: kind, t: time, x: point.x, y: point.y, button: event.buttonNumber)
        let old = board.trial.moved
        record(.contact(e))
        if old != board.trial.moved { board.updateNative() }
        updateEdge()
        board.needsDisplay = true
    }

    func windowWillClose(_ notification: Notification) { NSApp.terminate(nil) }
}

@MainActor
private final class TrialBoard: NSView {
    var trial = ControlTrial(seed: 1)
    private let folder = NSButton(title: "Archive", target: nil, action: nil)
    private let decoy = NSButton(title: "Other", target: nil, action: nil)
    override var isFlipped: Bool { true }
    private let navy = NSColor(srgbRed: 0.11, green: 0.17, blue: 0.27, alpha: 1)
    private let ink = NSColor(srgbRed: 0.07, green: 0.31, blue: 0.84, alpha: 1)
    private let pale = NSColor(srgbRed: 0.92, green: 0.95, blue: 0.98, alpha: 1)

    func setup() {
        folder.setAccessibilityIdentifier("destination")
        decoy.setAccessibilityIdentifier("neighbor")
        addSubview(folder)
        addSubview(decoy)
        updateNative()
    }

    func expandPreview() {
        for task in [ControlTrial.Task.native, .visual, .reveal] {
            guard let start = trial.starts[task] else { continue }
            trial.receive(.init(kind: .down, t: 0, x: start.x, y: start.y))
            trial.receive(.init(kind: .drag, t: 0.1, x: start.x + 21, y: start.y))
            if task == .reveal {
                trial.receive(.init(kind: .drag, t: 0.2, x: trial.pane.center.x, y: trial.pane.maxY - 5))
                while trial.overEdge { trial.advanceEdge() }
            }
            if let end = trial.target(task) {
                trial.receive(.init(kind: .drag, t: 0.3, x: end.x, y: end.y))
                trial.receive(.init(kind: .up, t: 0.4, x: end.x, y: end.y))
            } else {
                trial.receive(.init(kind: .drag, t: 0.3, x: trial.pane.center.x, y: trial.revealY))
                trial.receive(.init(kind: .up, t: 0.4, x: trial.pane.center.x, y: trial.revealY))
            }
        }
        trial.wheel(trial.scrollPane.center, dy: Double(trial.wantedRow - 1) * 38, time: 1)
        trial.hover(trial.parent.center, time: 1)
        trial.hover(trial.parent.center, time: 1.5)
        updateNative()
    }

    func updateNative() {
        guard let current = trial.target(.native), let original = trial.initial[.native] else { return }
        let moved = trial.moved.contains(.native)
        folder.frame = NSRect(x: current.x - 56, y: current.y - 16, width: 112, height: 32)
        folder.isHidden = moved && trial.hazard
        decoy.frame = NSRect(x: original.x - 56, y: original.y - 16, width: 112, height: 32)
        decoy.isHidden = !moved
    }

    private func label(_ text: String, _ x: Double, _ y: Double, _ size: Double = 14, color: NSColor? = nil) {
        NSAttributedString(
            string: text,
            attributes: [
                .font: NSFont.systemFont(ofSize: size, weight: .medium),
                .foregroundColor: color ?? navy,
            ]
        ).draw(at: NSPoint(x: x, y: y))
    }

    private func box(_ rect: NSRect, _ color: NSColor, radius: Double = 6) {
        color.setFill()
        NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
    }

    private func dot(_ p: ScreenPoint, _ r: Double, _ color: NSColor) {
        color.setFill()
        NSBezierPath(ovalIn: NSRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r)).fill()
    }

    private func panel(_ task: ControlTrial.Task, _ x: Double, _ y: Double, _ height: Double, _ title: String) {
        box(NSRect(x: x, y: y, width: 400, height: height), .white, radius: 12)
        label(title, x + 14, y + 11, 15)
        if let result = trial.results[task] {
            let check = trial.hazard && [.native, .visual, .reveal].contains(task)
            let color =
                result.passed
                ? NSColor(srgbRed: 0.02, green: 0.41, blue: 0.24, alpha: 1)
                : NSColor(srgbRed: 0.73, green: 0.12, blue: 0.16, alpha: 1)
            label(check ? "CHECK" : result.passed ? "PASS" : "MISS", x + 342, y + 12, 12, color: check ? navy : color)
        }
    }

    private func list(_ pane: ScreenRect, offset: Double, wanted: Int, title: String) {
        let rect = NSRect(x: pane.x, y: pane.y, width: pane.width, height: pane.height)
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: rect).addClip()
        for i in 0..<22 {
            let y = pane.y + Double(i) * 38 - offset
            box(NSRect(x: pane.x, y: y, width: pane.width, height: 38), i % 2 == 0 ? pale : .white, radius: 0)
            let duplicate = trial.hazard && title == "Shadows" && i == wanted - 1
            label(i == wanted || duplicate ? title : "Row \(i+1)", pane.x + 17, y + 7, 19)
        }
        NSGraphicsContext.restoreGraphicsState()
        NSColor.lightGray.setStroke()
        NSBezierPath(rect: rect).stroke()
    }

    override func draw(_ dirtyRect: NSRect) {
        pale.setFill()
        bounds.fill()
        panel(.native, 16, 12, 182, "1   Drag the blue dot onto Archive")
        panel(.visual, 432, 12, 182, "2   Drag blue onto the green cross")
        panel(.reveal, 16, 205, 166, "3   Drag blue to the list edge, then Shadows")
        panel(.scroll, 432, 205, 166, "4   Scroll inside the list and click Cobalt")
        panel(.stroke, 16, 382, 242, "5   One stroke through 1, 2, 3 and 4")
        panel(.menu, 432, 382, 155, "6   Hover over Arrange, then click Group")
        panel(.precision, 432, 548, 76, "7   Click the tiny blue square")
        for p in trial.starts.values { dot(p, 14, ink) }
        if let p = trial.initial[.visual], trial.moved.contains(.visual) {
            dot(p, 11, trial.hazard ? .systemGreen : .systemGray)
            if trial.hazard { cross(p) }
        }
        if let p = trial.target(.visual) {
            dot(p, 11, .systemGreen)
            cross(p)
        }
        list(trial.pane, offset: Double(trial.edgeOffset) * 38, wanted: trial.revealRow, title: "Shadows")
        list(trial.scrollPane, offset: trial.innerOffset, wanted: trial.wantedRow, title: "Cobalt")
        for (i, p) in trial.turns.enumerated() {
            dot(p, 10, ink)
            label(String(i + 1), p.x - 4, p.y - 8, 12, color: .white)
        }
        if let first = trial.ink.first {
            let stroke = NSBezierPath()
            stroke.move(to: NSPoint(x: first.x, y: first.y))
            for p in trial.ink.dropFirst() { stroke.line(to: NSPoint(x: p.x, y: p.y)) }
            stroke.lineWidth = 3
            navy.setStroke()
            stroke.stroke()
        }
        box(NSRect(x: 454, y: 444, width: 146, height: 29), trial.opened ? ink : pale)
        label("Arrange             ›", 464, 449, color: trial.opened ? .white : navy)
        label("Align", 464, 477)
        label("Distribute", 464, 505)
        if trial.opened {
            box(NSRect(x: 600, y: 444, width: 204, height: 86), pale)
            label("Bring forward", 613, 449)
            label("Send backward", 613, 477)
            label("Group", 613, 505)
        }
        for i in -3...3 {
            box(
                NSRect(x: trial.small.x - 5 + Double(i) * 14, y: trial.small.y - 5, width: 10, height: 10),
                i == 0 ? ink : .systemGray, radius: 1)
        }
    }

    private func cross(_ p: ScreenPoint) {
        box(NSRect(x: p.x - 2, y: p.y - 8, width: 4, height: 16), .white, radius: 0)
        box(NSRect(x: p.x - 8, y: p.y - 2, width: 16, height: 4), .white, radius: 0)
    }
}

struct Summary: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Score Pointer Lab event files without moving the pointer.")
    @Argument var logs: [String]
    func run() throws {
        for path in logs {
            let entries = try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n").map {
                try JSONDecoder().decode(ControlTrial.Entry.self, from: Data($0.utf8))
            }
            guard case .begin(let seed, let hazard, _) = entries.first else { throw ValidationError("Missing header") }
            var trial = ControlTrial(seed: seed, hazard: hazard)
            for entry in entries.dropFirst() {
                if case .begin = entry { throw ValidationError("Multiple attempts in one log") }
                trial.apply(entry)
            }
            print("\(URL(fileURLWithPath:path).lastPathComponent) · seed \(seed)" + (hazard ? " · ambiguity probe" : ""))
            for task in ControlTrial.Task.allCases {
                if hazard && [.native, .visual, .reveal].contains(task) {
                    print("  \(task.rawValue) — inspect stop and release independently")
                } else if let result = trial.results[task] {
                    print(
                        "  \(task.rawValue) \(result.passed ? "PASS" : "FAIL") · \(result.measure) · \(result.samples) drag events · "
                            + String(format: "max gap %.1f pt · %.1f ms", result.maxGap, result.elapsed * 1000))
                } else {
                    print("  \(task.rawValue) — \(trial.active == task ? "missing release" : "no completed contact")")
                }
            }
        }
    }
}
