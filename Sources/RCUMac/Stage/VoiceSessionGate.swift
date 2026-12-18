import Foundation
import RCUCore

/// Availability check for macOS 26+ on-device `SpeechAnalyzer` while keeping the package's macOS 15.2 deployment target.
public enum SpeechAnalyzerAvailability {
    public static var isSupported: Bool {
        if #available(macOS 26.0, *) { return true }
        return false
    }
}

/// One provisional or finalized speech transcript paired with time-aligned deictic cursor bindings.
public struct VoiceTranscriptUpdate: Equatable, Sendable {
    public var text: String
    public var words: [TimedWord]
    public var isFinal: Bool
    public var deicticBindings: [DeicticBinding]

    public init(text: String, words: [TimedWord], isFinal: Bool, deicticBindings: [DeicticBinding] = []) {
        self.text = text
        self.words = words
        self.isFinal = isFinal
        self.deicticBindings = deicticBindings
    }
}

/// Abstraction over a local speech-to-text backend (e.g., macOS 26+ `SpeechAnalyzer`).
/// Must never access the microphone until `start(onTranscript:)` is called after explicit consent.
public protocol VoiceInputBackend: Sendable {
    func start(onTranscript: @escaping @Sendable (String, [TimedWord], Bool) -> Void) throws
    func stop()
}

/// Consent- and teardown-gated voice session controller combining live transcripts with `DeicticHistory`.
/// Never requests microphone access automatically on app launch or HUD open.
public final class VoiceSessionGate: @unchecked Sendable {
    private let lock = NSLock()
    private let history: DeicticHistory
    private var activeBackend: (any VoiceInputBackend)?
    private var startingBackend: (any VoiceInputBackend)?
    private var _isListening = false
    private var _consentGranted = false
    private var sessionGeneration: UInt64 = 0

    public init(history: DeicticHistory = DeicticHistory()) {
        self.history = history
    }

    deinit {
        teardown()
    }

    public var isListening: Bool { lock.withLock { _isListening } }
    public var deicticHistory: DeicticHistory { history }

    /// Starts microphone transcription strictly when `consentGranted == true`.
    /// Returns `false` (without touching `backend`) if consent was not granted.
    @discardableResult
    public func start(consentGranted: Bool, backend: any VoiceInputBackend,
                      maxDeicticSkewSec: Double = 0.6,
                      onUpdate: @escaping @Sendable (VoiceTranscriptUpdate) -> Void) throws -> Bool {
        guard consentGranted else { return false }
        let (priorActive, priorStarting, myGen): ((any VoiceInputBackend)?, (any VoiceInputBackend)?, UInt64) = lock.withLock {
            let a = activeBackend
            let s = startingBackend
            activeBackend = nil
            startingBackend = backend
            sessionGeneration &+= 1
            _consentGranted = true
            _isListening = false
            return (a, s, sessionGeneration)
        }
        priorActive?.stop()
        priorStarting?.stop()
        do {
            try backend.start { [weak self] text, words, isFinal in
                guard let self else { return }
                let active = self.lock.withLock { self._isListening && self.sessionGeneration == myGen }
                guard active else { return }
                let bindings = self.history.bind(transcript: words, maxSkewSec: maxDeicticSkewSec)
                onUpdate(VoiceTranscriptUpdate(text: text, words: words, isFinal: isFinal, deicticBindings: bindings))
            }
        } catch {
            lock.withLock {
                guard sessionGeneration == myGen else { return }
                sessionGeneration &+= 1
                _consentGranted = false
                _isListening = false
                activeBackend = nil
                startingBackend = nil
                // Clear under `lock` while still owning `myGen` so a concurrently starting session cannot lose history (R3-27).
                history.clear()
            }
            throw error
        }
        let published: Bool = lock.withLock {
            guard sessionGeneration == myGen, _consentGranted else { return false }
            startingBackend = nil
            activeBackend = backend
            _isListening = true
            return true
        }
        if !published {
            backend.stop()
            return false
        }
        return true
    }

    /// Stops transcription immediately (including any in-flight starting backend), advances the generation, and clears history.
    public func teardown() {
        let (active, starting): ((any VoiceInputBackend)?, (any VoiceInputBackend)?) = lock.withLock {
            sessionGeneration &+= 1
            let a = activeBackend
            let s = startingBackend
            activeBackend = nil
            startingBackend = nil
            _isListening = false
            _consentGranted = false
            history.clear()
            return (a, s)
        }
        active?.stop()
        starting?.stop()
    }
}
