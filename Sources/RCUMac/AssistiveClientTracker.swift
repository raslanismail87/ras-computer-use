import AppKit
@preconcurrency import ApplicationServices
import Foundation
import RCUCore

/// Tracks per-PID assistive accessibility attributes (`AXManualAccessibility` / `AXEnhancedUserInterface`)
/// enabled by RCU vs. already enabled externally (e.g. VoiceOver or another assistive tool).
/// On Chromium/Electron, enables ONLY `AXManualAccessibility = true` initially and escalates to
/// `AXEnhancedUserInterface = true` only when `hollowContent` persists after 1,200 ms.
/// VoiceOver-safe cleanup unsets ONLY RCU-owned attributes and never touches anything while VoiceOver is active.
final class AssistiveClientTracker: @unchecked Sendable {
    enum Attribute: String, Hashable, Sendable {
        case manualAccessibility = "AXManualAccessibility"
        case enhancedUserInterface = "AXEnhancedUserInterface"
    }

    struct Record: Equatable, Sendable {
        var externallyOwned: Set<Attribute> = []
        var rcuOwned: Set<Attribute> = []
        var lastActiveNs: UInt64 = 0
    }

    struct Wiring: Sendable {
        var readBool: @Sendable (pid_t, String) -> Bool? = { pid, attr in
            AX.boolValue(AX.attribute(AX.app(pid), attr))
        }
        var writeBool: @Sendable (pid_t, String, Bool) -> Void = { pid, attr, value in
            AX.set(AX.app(pid), attr, value ? kCFBooleanTrue : kCFBooleanFalse)
        }
        var isVoiceOverEnabled: @Sendable () -> Bool = {
            NSWorkspace.shared.isVoiceOverEnabled
        }
        var nowNs: @Sendable () -> UInt64 = {
            DispatchTime.now().uptimeNanoseconds
        }
        var isProcessAlive: @Sendable (pid_t) -> Bool = { pid in
            pid > 0 && kill(pid, 0) == 0
        }
    }

    private let wiring: Wiring
    private let lock = NSLock()
    private let announceLock = NSLock()
    private var records: [pid_t: Record] = [:]

    init(wiring: Wiring = Wiring()) {
        self.wiring = wiring
    }

    var hasRCUOwned: Bool {
        lock.withLock { records.values.contains { !$0.rcuOwned.isEmpty } }
    }

    func record(for pid: pid_t) -> Record? {
        lock.withLock { records[pid] }
    }

    func touch(pid: pid_t) {
        let now = wiring.nowNs()
        lock.withLock {
            if records[pid] != nil {
                records[pid]?.lastActiveNs = now
            }
        }
    }

    func evict(pid: pid_t) {
        _ = lock.withLock { records.removeValue(forKey: pid) }
    }

    /// Announces assistive access once per PID. Returns true iff RCU newly set at least one attribute.
    /// Serialized across concurrent callers via `announceLock` so two announcements for the same PID cannot race
    /// and misrecord RCU's own write as `externallyOwned`.
    @discardableResult
    func announce(pid: pid_t, toolkit: String) -> Bool {
        let now = wiring.nowNs()
        let alreadyTracked = lock.withLock { () -> Bool in
            if records[pid] != nil {
                records[pid]?.lastActiveNs = now
                return true
            }
            return false
        }
        if alreadyTracked { return false }

        return announceLock.withLock {
            let recheckNow = wiring.nowNs()
            let tracked = lock.withLock { () -> Bool in
                if records[pid] != nil {
                    records[pid]?.lastActiveNs = recheckNow
                    return true
                }
                return false
            }
            if tracked { return false }

            var rec = Record(lastActiveNs: recheckNow)
            let isChromiumFamily = (toolkit == "chromium" || toolkit == "electron")

            if wiring.readBool(pid, Attribute.manualAccessibility.rawValue) == true {
                rec.externallyOwned.insert(.manualAccessibility)
            } else {
                wiring.writeBool(pid, Attribute.manualAccessibility.rawValue, true)
                rec.rcuOwned.insert(.manualAccessibility)
            }

            if wiring.readBool(pid, Attribute.enhancedUserInterface.rawValue) == true {
                rec.externallyOwned.insert(.enhancedUserInterface)
            } else if !isChromiumFamily {
                wiring.writeBool(pid, Attribute.enhancedUserInterface.rawValue, true)
                rec.rcuOwned.insert(.enhancedUserInterface)
            }

            lock.withLock {
                if records[pid] == nil {
                    records[pid] = rec
                }
            }
            return !rec.rcuOwned.isEmpty
        }
    }

    /// Escalates a Chromium/Electron process to `AXEnhancedUserInterface = true` if `hollowContent` persists after
    /// 1,200 ms. Still respects externally owned attributes and never overwrites them.
    @discardableResult
    func escalateIfHollow(pid: pid_t, toolkit: String) -> Bool {
        guard toolkit == "chromium" || toolkit == "electron" else { return false }
        let now = wiring.nowNs()
        let alreadyHandled = lock.withLock { () -> Bool in
            guard let rec = records[pid] else { return false }
            return rec.externallyOwned.contains(.enhancedUserInterface) || rec.rcuOwned.contains(.enhancedUserInterface)
        }
        if alreadyHandled { return false }

        if wiring.readBool(pid, Attribute.enhancedUserInterface.rawValue) == true {
            lock.withLock {
                records[pid, default: Record(lastActiveNs: now)].externallyOwned.insert(.enhancedUserInterface)
                records[pid]?.lastActiveNs = now
            }
            return false
        }
        wiring.writeBool(pid, Attribute.enhancedUserInterface.rawValue, true)
        lock.withLock {
            records[pid, default: Record(lastActiveNs: now)].rcuOwned.insert(.enhancedUserInterface)
            records[pid]?.lastActiveNs = now
        }
        return true
    }

    /// Unsets RCU-owned attributes (never externally owned ones), guarded by `!isVoiceOverEnabled()`.
    /// When `idleOnly` is true, only cleans up PIDs idle for at least `idleTTLSeconds`.
    func cleanup(idleOnly: Bool = false, idleTTLSeconds: Double = 60.0) {
        guard !wiring.isVoiceOverEnabled() else { return }
        let now = wiring.nowNs()
        let ttlNs = UInt64(max(0, idleTTLSeconds) * 1_000_000_000)

        let doomed: [(pid: pid_t, attrs: [Attribute])] = lock.withLock {
            var out: [(pid_t, [Attribute])] = []
            for (pid, rec) in records {
                if !wiring.isProcessAlive(pid) {
                    records.removeValue(forKey: pid)
                    continue
                }
                if idleOnly, now >= rec.lastActiveNs, (now - rec.lastActiveNs) < ttlNs {
                    continue
                }
                let toUnset = rec.rcuOwned.filter { !rec.externallyOwned.contains($0) }
                records.removeValue(forKey: pid)
                if !toUnset.isEmpty {
                    out.append((pid, Array(toUnset)))
                }
            }
            return out
        }
        for (pid, attrs) in doomed {
            for attr in attrs {
                wiring.writeBool(pid, attr.rawValue, false)
            }
        }
    }
}
