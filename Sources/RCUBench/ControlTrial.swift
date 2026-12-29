import Foundation
import RCUCore

public struct ControlTrial: Sendable {
    public enum Task: String, Codable, CaseIterable, Sendable {
        case native, visual, reveal, scroll, stroke, menu, precision
    }

    public struct Result: Codable, Equatable, Sendable {
        public let task: Task
        public let passed: Bool
        public let measure: String
        public let elapsed: Double
        public let samples: Int
        public let maxGap: Double
    }

    public let seed: UInt64
    public let hazard: Bool
    public let starts: [Task: ScreenPoint]
    public let initial: [Task: ScreenPoint]
    public let shifted: [Task: ScreenPoint]
    public let turns: [ScreenPoint]
    public let small: ScreenPoint
    public let pane = ScreenRect(x: 152, y: 242, width: 244, height: 114)
    public let scrollPane = ScreenRect(x: 452, y: 242, width: 362, height: 114)
    public let parent = ScreenRect(x: 454, y: 444, width: 146, height: 29)
    public let submenu = ScreenRect(x: 600, y: 444, width: 204, height: 86)
    public let item = ScreenRect(x: 600, y: 499, width: 204, height: 31)
    public private(set) var moved = Set<Task>()
    public private(set) var results = [Task: Result]()
    public private(set) var active: Task?
    public private(set) var pointer: ScreenPoint?
    public private(set) var ink = [ScreenPoint]()
    public private(set) var opened = false
    public private(set) var outerOffset = 0.0
    private var outerMoved = false
    public private(set) var innerOffset = 0.0
    public private(set) var edgeOffset = 0
    public let wantedRow: Int
    public let revealRow: Int
    public var revealY: Double { pane.y + 19 + Double(revealRow - edgeOffset) * 38 }
    public var scrollY: Double { scrollPane.y + 19 + Double(wantedRow) * 38 - innerOffset }
    public var scrollReady: Bool { scrollY >= scrollPane.y + 18 && scrollY <= scrollPane.maxY - 18 }
    public var overEdge: Bool {
        guard active == .reveal, let pointer else { return false }
        return pane.contains(pointer) && pointer.y >= pane.maxY - 18 && edgeOffset < revealRow - 1
    }
    private var contacts = [BenchEvent]()
    private var began = 0.0
    private var hoverStart: Double?
    private var scrollStart: Double?
    private var crossedSibling = false
    private var pickup = false
    private var movedAt: Int?
    private var invalid = false

    public init(seed: UInt64, hazard: Bool = false) {
        self.seed = seed
        self.hazard = hazard
        var rng = SeededRandom(seed: seed)
        func jitter(_ span: Double) -> Double { rng.range(-span, span).rounded() }
        starts = [
            .native: .init(x: 73 + jitter(16), y: 123 + jitter(22)),
            .visual: .init(x: 495 + jitter(16), y: 123 + jitter(22)),
            .reveal: .init(x: 76 + jitter(12), y: 291 + jitter(20)),
        ]
        var old = [Task: ScreenPoint]()
        var new = old
        for (task, x) in [(Task.native, 321.0), (.visual, 732.0)] {
            let y = 124 + jitter(4)
            old[task] = ScreenPoint(x: x + jitter(12), y: y)
            new[task] = ScreenPoint(x: x + jitter(14), y: y + (rng.next() % 2 == 0 ? 46 : -46))
        }
        initial = old
        shifted = new
        small = .init(x: 556 + jitter(79), y: 601 + jitter(6))
        turns = [
            .init(x: 53 + jitter(4), y: 551 + jitter(24)), .init(x: 155 + jitter(12), y: 461 + jitter(9)),
            .init(x: 252 + jitter(15), y: 560 + jitter(12)), .init(x: 371 + jitter(7), y: 463 + jitter(14)),
        ]
        wantedRow = 7 + Int(rng.next() % 4)
        revealRow = 5 + Int(rng.next() % 3)
    }

    public func target(_ task: Task) -> ScreenPoint? { moved.contains(task) ? shifted[task] : initial[task] }

    public mutating func hover(_ point: ScreenPoint, time: Double) {
        pointer = point
        guard results[.menu] == nil else { return }
        if parent.contains(point) {
            if hoverStart == nil { hoverStart = time }
            if let start = hoverStart, time - start >= 0.22 { opened = true }
        } else if !(opened && submenu.contains(point)) {
            if opened && (454..<600).contains(point.x) && (473..<530).contains(point.y) { crossedSibling = true }
            opened = false
            hoverStart = nil
        }
    }

    public mutating func advanceEdge() {
        if overEdge {
            edgeOffset += 1
            movedAt = contacts.count
        }
    }

    public mutating func wheel(_ point: ScreenPoint, dy: Double, time: Double) {
        guard dy.isFinite, dy != 0, results[.scroll] == nil else { return }
        if scrollStart == nil { scrollStart = time }
        let oldOuter = outerOffset
        if scrollPane.contains(point) {
            let proposed = innerOffset + dy
            innerOffset = min(620, max(0, proposed))
            outerOffset += proposed - innerOffset
        } else if (432..<835).contains(point.x) && (204..<370).contains(point.y) {
            outerOffset += dy
        }
        outerMoved = outerMoved || abs(outerOffset - oldOuter) >= 0.5
    }

    private func task(at point: ScreenPoint) -> Task? {
        switch (point.x, point.y) {
        case (0..<424, 0..<197): .native
        case (424..<848, 0..<197): .visual
        case (0..<424, 197..<379): .reveal
        case (424..<848, 197..<379): .scroll
        case (0..<424, 379..<630): .stroke
        case (424..<848, 379..<542): .menu
        case (424..<848, 542..<630): .precision
        default: nil
        }
    }

    public enum Entry: Codable, Sendable {
        case begin(seed: UInt64, hazard: Bool, pid: Int32)
        case contact(BenchEvent)
        case hover(ScreenPoint, time: Double)
        case scroll(ScreenPoint, dy: Double, time: Double)
        case advance
    }

    public mutating func apply(_ entry: Entry) {
        switch entry {
        case .begin: break
        case .contact(let event): receive(event)
        case .hover(let p, let t): hover(p, time: t)
        case .scroll(let p, let dy, let t): wheel(p, dy: dy, time: t)
        case .advance: advanceEdge()
        }
    }

    public mutating func receive(_ event: BenchEvent) {
        guard let p = event.point, event.t.isFinite, p.x.isFinite, p.y.isFinite else { return }
        pointer = p
        switch event.kind {
        case .ready: return
        case .down:
            if active != nil {
                invalid = true
                return
            }
            guard let task = task(at: p) else { return }
            if let prior = results[task] {
                results[task] = Result(
                    task: task, passed: false, measure: "extra contact", elapsed: prior.elapsed,
                    samples: prior.samples, maxGap: prior.maxGap)
                return
            }
            active = task
            began = (task == .menu ? hoverStart : task == .scroll ? scrollStart : nil) ?? event.t
            contacts = [event]
            movedAt = nil
            invalid = (event.button ?? 0) != 0
            pickup = starts[task].map { $0.distance(to: p) <= 14 } ?? true
            if task == .stroke { ink = [p] }
        case .drag:
            guard let task = active else { return }
            contacts.append(event)
            if task == .stroke { ink.append(p) }
            if pickup, let origin = starts[task], initial[task] != nil,
                movedAt == nil, p.distance(to: origin) > 16
            {
                movedAt = contacts.count
                moved.insert(task)
            }
        case .up:
            guard let task = active, let down = contacts.first?.point else { return }
            defer { active = nil }
            contacts.append(event)
            let trace = contacts.compactMap(\.point)
            let stats = KinematicReport.analyze(contacts)
            let dragged = contacts.count > 2 && trace[trace.count - 2].distance(to: p) <= 3
            let hit: Bool
            let note: String
            switch task {
            case .native, .visual:
                let distance = shifted[task]!.distance(to: p)
                let reacted =
                    movedAt.map { moved in
                        trace.dropFirst(moved).dropLast().contains { $0.distance(to: shifted[task]!) <= 9 }
                    } ?? false
                hit = !hazard && pickup && reacted && dragged && distance <= 9
                note = String(
                    format: "live error %.2f pt, picked up %@, moved %@", distance, String(pickup), String(reacted))
            case .reveal:
                let corrected = movedAt.map { index in
                    index > 0 && trace.count > index + 1 && trace[index - 1].distance(to: p) > 3
                } ?? false
                hit = !hazard && pickup && dragged && corrected && edgeOffset > 0 && pane.contains(p) && abs(p.y - revealY) < 18
                let row = pane.contains(p) ? String(edgeOffset + Int(floor((p.y - pane.y) / 38))) : "outside"
                note = "row offset \(edgeOffset), dropped on row \(row) of \(revealRow)"
            case .stroke:
                var index = 0
                for sample in trace where index < turns.count && turns[index].distance(to: sample) <= 10 { index += 1 }
                hit =
                    dragged && index == turns.count && down.distance(to: turns[0]) <= 10 && p.distance(to: turns[3]) <= 10
                    && stats.maxJumpPt <= 18
                note = "visited \(index)/4 in order"
            case .scroll:
                hit =
                    scrollStart != nil && scrollReady && !outerMoved && abs(outerOffset) < 0.5
                    && [down, p].allSatisfy {
                        scrollPane.contains($0) && abs($0.y - scrollY) < 18
                    }
                note = "inner \(innerOffset), outer \(outerOffset)"
            case .menu:
                hit = opened && !crossedSibling && item.contains(down) && item.contains(p)
                note = "submenu open \(opened), crossed sibling \(crossedSibling)"
            case .precision:
                hit = [down, p].allSatisfy { abs($0.x - small.x) < 5 && abs($0.y - small.y) < 5 }
                note = String(format: "press error %.2f pt", down.distance(to: small))
            }
            let valid =
                !invalid && (starts[task] != nil || task == .stroke || contacts.count == 2)
                && contacts.allSatisfy { ($0.button ?? 0) == 0 }
                && zip(contacts, contacts.dropFirst()).allSatisfy { $0.t <= $1.t }
            results[task] = Result(
                task: task, passed: hit && valid, measure: note, elapsed: event.t - began,
                samples: contacts.count - 2, maxGap: stats.maxJumpPt)
        }
    }
}
