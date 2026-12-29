import CoreGraphics
import Foundation

private final class Probe: @unchecked Sendable {
    let pid: Int64
    var started: UInt64?
    var sent = false
    var extra = 0

    init(_ pid: Int64) { self.pid = pid }

    func observe(_ event: CGEvent) {
        let now = DispatchTime.now().uptimeNanoseconds
        guard event.getIntegerValueField(.eventSourceUnixProcessID) == pid else {
            if sent && event.getIntegerValueField(.eventSourceUserData) == 73428 { started = now }
            return
        }
        if let started {
            if event.type == .leftMouseUp {
                print(Double(now - started) / 1e6, extra)
                CFRunLoopStop(CFRunLoopGetCurrent())
            } else {
                extra += 1
            }
        } else if event.type == .leftMouseDragged, !sent,
                  let source = CGEventSource(stateID: .privateState) {
            var location = event.location
            location.x += 3
            source.localEventsSuppressionInterval = 0
            let move = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: location, mouseButton: .left)
            move?.setIntegerValueField(.eventSourceUserData, value: 73428)
            sent = true
            move?.post(tap: .cghidEventTap)
        }
    }
}

private let probe = Probe(Int64(CommandLine.arguments[1])!)
let mask = [CGEventType.mouseMoved, .leftMouseDown, .leftMouseDragged, .leftMouseUp].reduce(0 as UInt64) { $0 | (1 << $1.rawValue) }
guard let tap = CGEvent.tapCreate(tap: .cghidEventTap, place: .tailAppendEventTap, options: .listenOnly,
    eventsOfInterest: mask, callback: { _, _, event, user in
        if let user { Unmanaged<Probe>.fromOpaque(user).takeUnretainedValue().observe(event) }
        return Unmanaged.passUnretained(event)
    }, userInfo: Unmanaged.passUnretained(probe).toOpaque()) else { exit(2) }
CFRunLoopAddSource(CFRunLoopGetCurrent(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
CGEvent.tapEnable(tap: tap, enable: true)
FileHandle.standardOutput.write(Data("ready\n".utf8))
CFRunLoopRunInMode(.defaultMode, 6, false)
if probe.started == nil { exit(3) }
