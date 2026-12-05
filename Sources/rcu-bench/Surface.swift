import AppKit
import ArgumentParser
import QuartzCore
import RCUBench
import RCUCore

extension BenchKind: ExpressibleByArgument {}

/// The task window: draws the task, moves the handle and counts hits like a small game would, and prints every pointer
/// event it handles. Only the canvas and the labels are accessible; what is drawn on the canvas is pixels.
struct Surface: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Open one task's window and print the pointer events it handles (JSON lines).")
    @Option var task: BenchKind
    @Option var level = 1
    @Option var seed: UInt64 = 1
    @Option(help: "Optional JSONL file path to mirror pointer events to disk.") var record: String?

    @MainActor
    func run() async throws {
        let spec = try BenchTask(kind: task, level: level, seed: seed)
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        NSEvent.isMouseCoalescingEnabled = false
        let controller = SurfaceController(task: spec, recordPath: record)
        SurfaceController.shared = controller
        controller.show()
        // A window whose runner died would stay open for good.
        let parent = DispatchSource.makeProcessSource(identifier: getppid(), eventMask: .exit, queue: .main)
        parent.setEventHandler { Darwin.exit(0) }
        parent.resume()
        app.run()
        parent.cancel()
    }
}

@MainActor
final class SurfaceController: NSObject, NSWindowDelegate {
    static var shared: SurfaceController?

    let task: BenchTask
    let started = ProcessInfo.processInfo.systemUptime
    let outline: [[ScreenPoint]]
    private(set) var ink: [[ScreenPoint]] = []
    private(set) var drag: DragState?
    private(set) var chase: ChaseState?
    private(set) var regions: RegionsState?
    private var window: NSWindow!
    private var canvas: SurfaceCanvas!
    private var status: NSTextField!
    private var pressed = false
    private let encoder = JSONEncoder()
    private let recordHandle: FileHandle?

    init(task: BenchTask, recordPath: String? = nil) {
        self.task = task
        if let trace = task.trace {
            outline = BenchScoring.outline(trace)
        } else if let scene = task.scene {
            outline = BenchScoring.sceneOutlines(scene).flatMap { $0 }
        } else {
            outline = []
        }
        drag = task.drag.map(DragState.init)
        chase = task.chase.map(ChaseState.init)
        regions = task.regions.map(RegionsState.init)
        if let recordPath {
            let url = URL(fileURLWithPath: recordPath)
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: recordPath, contents: nil)
            recordHandle = try? FileHandle(forWritingTo: url)
        } else {
            recordHandle = nil
        }
    }

    var elapsed: Double { ProcessInfo.processInfo.systemUptime - started }

    func show() {
        let size = BenchTask.canvas
        let content = NSRect(x: 0, y: 0, width: size.width + 20, height: size.height + 50)
        window = NSWindow(contentRect: content, styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        window.title = "RCU Bench – \(task.kind.rawValue) \(task.level)"
        window.appearance = NSAppearance(named: .aqua)
        window.isReleasedWhenClosed = false
        window.delegate = self
        let root = NSView(frame: content)
        let instruction = NSTextField(labelWithString: task.instruction)
        instruction.frame = NSRect(x: 10, y: size.height + 18, width: size.width - 150, height: 20)
        root.addSubview(instruction)
        status = NSTextField(labelWithString: "")
        status.alignment = .right
        status.frame = NSRect(x: size.width - 140, y: size.height + 18, width: 150, height: 20)
        root.addSubview(status)
        canvas = SurfaceCanvas(frame: NSRect(x: 10, y: 10, width: size.width, height: size.height))
        canvas.controller = self
        canvas.setAccessibilityElement(true)
        canvas.setAccessibilityRole(.group)
        canvas.setAccessibilityLabel("Canvas")
        root.addSubview(canvas)
        window.contentView = root
        if let screen = NSScreen.main?.visibleFrame { window.setFrameTopLeftPoint(NSPoint(x: screen.minX + 80, y: screen.maxY - 80)) }
        updateStatus()
        // In front so the run can be watched, without taking the person's app out of the front.
        window.orderFrontRegardless()
        if task.chase != nil { canvas.animate() }
        emit(BenchEvent(kind: .ready, t: 0, pid: getpid(), window: window.windowNumber, uptime: started))
    }

    func pointer(_ kind: BenchEvent.Kind, _ p: NSPoint, pressure: Float) {
        let point = ScreenPoint(x: Double(p.x), y: Double(p.y))
        let event = BenchEvent(kind: kind, t: elapsed, x: point.x, y: point.y, pressure: Double(pressure))
        emit(event)
        switch kind {
        case .down:
            pressed = true
            ink.append([point])
        case .drag, .up:
            if pressed { ink[ink.count - 1].append(point) }
            if kind == .up { pressed = false }
        case .ready: break
        }
        drag?.apply(event)
        chase?.apply(event)
        regions?.apply(event)
        updateStatus()
        canvas.needsDisplay = true
    }

    private func updateStatus() {
        if let chase { status.stringValue = "Hits: \(chase.hits) of \(chase.task.hitsWanted)" }
        if let regions { status.stringValue = "Hits: \(regions.hits) of \(regions.task.targets.count)" }
    }

    private func emit(_ event: BenchEvent) {
        guard let data = try? encoder.encode(event) else { return }
        let line = data + Data([0x0A])
        FileHandle.standardOutput.write(line)
        recordHandle?.write(line)
    }

    func windowWillClose(_ notification: Notification) { NSApp.terminate(nil) }
}

final class SurfaceCanvas: NSView {
    weak var controller: SurfaceController?
    private var link: CADisplayLink?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func animate() {
        let link = displayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    @objc private func tick(_ link: CADisplayLink) { needsDisplay = true }

    override func mouseDown(with event: NSEvent) { controller?.pointer(.down, convert(event.locationInWindow, from: nil), pressure: event.pressure) }
    override func mouseDragged(with event: NSEvent) { controller?.pointer(.drag, convert(event.locationInWindow, from: nil), pressure: event.pressure) }
    override func mouseUp(with event: NSEvent) { controller?.pointer(.up, convert(event.locationInWindow, from: nil), pressure: event.pressure) }

    private static let grey = NSColor(srgbRed: 0.62, green: 0.62, blue: 0.62, alpha: 1)
    private static let blue = NSColor(srgbRed: 0.12, green: 0.42, blue: 0.95, alpha: 1)
    private static let red = NSColor(srgbRed: 0.88, green: 0.16, blue: 0.16, alpha: 1)
    private static let orange = NSColor(srgbRed: 1.0, green: 0.55, blue: 0.0, alpha: 1)

    override func draw(_ dirtyRect: NSRect) {
        NSColor.white.setFill()
        bounds.fill()
        guard let c = controller else { return }
        if c.task.trace != nil || c.task.scene != nil {
            Self.stroke(c.outline, Self.grey, width: 3)
            Self.stroke(c.ink, Self.blue, width: 2)
        }
        if let spec = c.task.regions, let state = c.regions {
            for target in spec.targets {
                guard let first = target.polygon.first else { continue }
                let poly = NSBezierPath()
                poly.move(to: NSPoint(x: first.x, y: first.y))
                for pt in target.polygon.dropFirst() { poly.line(to: NSPoint(x: pt.x, y: pt.y)) }
                poly.close()
                let color = state.hitIds.contains(target.id)
                    ? NSColor(srgbRed: 0.16, green: 0.68, blue: 0.28, alpha: 1)
                    : Self.red
                color.setFill()
                poly.fill()
            }
        }
        if let spec = c.task.drag, let drag = c.drag {
            let ring = NSBezierPath(ovalIn: NSRect(x: spec.target.x - spec.ringRadius, y: spec.target.y - spec.ringRadius,
                                                   width: 2 * spec.ringRadius, height: 2 * spec.ringRadius))
            ring.lineWidth = 2
            Self.red.setStroke()
            ring.stroke()
            Self.blue.setFill()
            NSRect(x: drag.center.x - spec.side / 2, y: drag.center.y - spec.side / 2, width: spec.side, height: spec.side).fill()
        }
        if let chase = c.task.chase {
            let p = chase.position(at: c.elapsed)
            Self.orange.setFill()
            NSBezierPath(ovalIn: NSRect(x: p.x - chase.radius, y: p.y - chase.radius, width: 2 * chase.radius, height: 2 * chase.radius)).fill()
        }
    }

    private static func stroke(_ lines: [[ScreenPoint]], _ color: NSColor, width: CGFloat) {
        color.setStroke()
        for line in lines {
            guard let first = line.first else { continue }
            let path = NSBezierPath()
            path.lineWidth = width
            path.lineJoinStyle = .round
            path.lineCapStyle = .round
            path.move(to: NSPoint(x: first.x, y: first.y))
            for p in line.dropFirst() { path.line(to: NSPoint(x: p.x, y: p.y)) }
            if line.count == 1 { path.line(to: NSPoint(x: first.x + 0.01, y: first.y)) }
            path.stroke()
        }
    }
}
