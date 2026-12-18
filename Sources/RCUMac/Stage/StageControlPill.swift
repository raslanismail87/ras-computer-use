import AppKit
import Foundation

/// Slim floating non-activating Control Pill shown only while an operation is active.
/// Displays a status dot, target app name, current step summary, elapsed timer, and Pause / Stop buttons.
/// Relocates (or temporarily disables hit-testing) before any foreground `.hid` gesture via `StagePillDodge`.
@MainActor
final class StageControlPill {
    let panel: NSPanel
    private let dotView = NSView()
    private let appLabel = NSTextField(labelWithString: "")
    private let stepLabel = NSTextField(labelWithString: "")
    private let elapsedLabel = NSTextField(labelWithString: "0:00")
    private let pauseButton = NSButton()
    private let stopButton = NSButton()

    private var onPause: (() -> Void)?
    private var onStop: (() -> Void)?
    private var startedAt: Date?
    private var timer: Timer?
    private var isVisible = false
    private var hitTestDisabledForGesture = false

    static let defaultSize = CGSize(width: 340, height: 36)

    init(onPause: @escaping () -> Void, onStop: @escaping () -> Void) {
        self.onPause = onPause
        self.onStop = onStop

        let p = NSPanel(
            contentRect: CGRect(origin: .zero, size: Self.defaultSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.level = .statusBar
        p.collectionBehavior = [.canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary, .transient, .ignoresCycle]
        p.ignoresMouseEvents = false
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.isMovableByWindowBackground = true

        let effect = NSVisualEffectView(frame: CGRect(origin: .zero, size: Self.defaultSize))
        effect.material = .hudWindow
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = Self.defaultSize.height / 2
        effect.layer?.masksToBounds = true
        effect.layer?.borderWidth = 1.0
        effect.layer?.borderColor = NSColor(calibratedRed: 0.14, green: 0.80, blue: 0.98, alpha: 0.35).cgColor
        effect.autoresizingMask = [.width, .height]

        dotView.wantsLayer = true
        dotView.layer?.cornerRadius = 4.5
        dotView.layer?.backgroundColor = NSColor(calibratedRed: 0.10, green: 0.80, blue: 0.98, alpha: 1.0).cgColor
        dotView.translatesAutoresizingMaskIntoConstraints = false

        appLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        appLabel.textColor = .labelColor
        appLabel.lineBreakMode = .byTruncatingTail
        appLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        appLabel.translatesAutoresizingMaskIntoConstraints = false

        stepLabel.font = .systemFont(ofSize: 11.5, weight: .regular)
        stepLabel.textColor = .secondaryLabelColor
        stepLabel.lineBreakMode = .byTruncatingTail
        stepLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        stepLabel.translatesAutoresizingMaskIntoConstraints = false

        elapsedLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        elapsedLabel.textColor = .tertiaryLabelColor
        elapsedLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        elapsedLabel.translatesAutoresizingMaskIntoConstraints = false

        pauseButton.bezelStyle = .inline
        pauseButton.isBordered = false
        pauseButton.isHidden = true
        pauseButton.isEnabled = false
        pauseButton.translatesAutoresizingMaskIntoConstraints = false

        stopButton.bezelStyle = .inline
        stopButton.isBordered = false
        stopButton.image = NSImage(systemSymbolName: "stop.fill", accessibilityDescription: "Stop")
        stopButton.contentTintColor = .systemRed
        stopButton.toolTip = "Stop operation (Ctrl+Opt+Esc)"
        stopButton.translatesAutoresizingMaskIntoConstraints = false

        effect.addSubview(dotView)
        effect.addSubview(appLabel)
        effect.addSubview(stepLabel)
        effect.addSubview(elapsedLabel)
        effect.addSubview(pauseButton)
        effect.addSubview(stopButton)

        NSLayoutConstraint.activate([
            dotView.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: 13),
            dotView.centerYAnchor.constraint(equalTo: effect.centerYAnchor),
            dotView.widthAnchor.constraint(equalToConstant: 9),
            dotView.heightAnchor.constraint(equalToConstant: 9),

            appLabel.leadingAnchor.constraint(equalTo: dotView.trailingAnchor, constant: 8),
            appLabel.centerYAnchor.constraint(equalTo: effect.centerYAnchor),
            appLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 90),

            stepLabel.leadingAnchor.constraint(equalTo: appLabel.trailingAnchor, constant: 6),
            stepLabel.centerYAnchor.constraint(equalTo: effect.centerYAnchor),
            stepLabel.trailingAnchor.constraint(lessThanOrEqualTo: elapsedLabel.leadingAnchor, constant: -8),

            elapsedLabel.trailingAnchor.constraint(equalTo: stopButton.leadingAnchor, constant: -8),
            elapsedLabel.centerYAnchor.constraint(equalTo: effect.centerYAnchor),

            stopButton.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: -10),
            stopButton.centerYAnchor.constraint(equalTo: effect.centerYAnchor),
            stopButton.widthAnchor.constraint(equalToConstant: 20),
            stopButton.heightAnchor.constraint(equalToConstant: 20),
        ])

        p.contentView = effect
        p.orderOut(nil)
        self.panel = p

        pauseButton.target = self
        pauseButton.action = #selector(handlePause)
        stopButton.target = self
        stopButton.action = #selector(handleStop)
        placeDefault()
    }

    var windowId: CGWindowID? {
        let num = panel.windowNumber
        return num > 0 ? CGWindowID(num) : nil
    }

    func placeDefault() {
        let screen = NSScreen.screens.first(where: { $0.frame.origin == .zero }) ?? NSScreen.screens.first
        guard let visible = screen?.frame else { return }
        let origin = CGPoint(x: visible.maxX - Self.defaultSize.width - 16,
                             y: visible.maxY - Self.defaultSize.height - 38)
        panel.setFrame(CGRect(origin: origin, size: Self.defaultSize), display: false)
    }

    func show(app: String, step: String = "Working…") {
        appLabel.stringValue = app
        stepLabel.stringValue = step
        dotView.layer?.backgroundColor = NSColor(calibratedRed: 0.10, green: 0.80, blue: 0.98, alpha: 1.0).cgColor
        startedAt = Date()
        elapsedLabel.stringValue = "0:00"
        startTimer()
        if !isVisible {
            panel.alphaValue = 1.0
            panel.ignoresMouseEvents = false
            panel.orderFrontRegardless()
            isVisible = true
        }
    }

    func update(step: String) {
        stepLabel.stringValue = step
    }

    func setAttentionState(_ label: String) {
        stepLabel.stringValue = label
        dotView.layer?.backgroundColor = NSColor.systemOrange.cgColor
    }

    func hide() {
        timer?.invalidate()
        timer = nil
        startedAt = nil
        hitTestDisabledForGesture = false
        panel.ignoresMouseEvents = false
        if isVisible {
            panel.orderOut(nil)
            isVisible = false
        }
    }

    /// Returns `true` when the pill actually relocated or changed hit-testing state and WindowServer needs a frame to commit.
    @discardableResult
    func prepareForGesture(envelopeAppKit: CGRect) -> Bool {
        guard isVisible else { return false }
        let display = NSScreen.screens.first(where: { $0.frame.intersects(panel.frame) })?.frame
            ?? NSScreen.screens.first?.frame ?? panel.frame
        switch StagePillDodge.plan(currentFrame: panel.frame, avoiding: envelopeAppKit, inDisplay: display) {
        case .keep:
            return false
        case .move(let target):
            panel.setFrame(target, display: true, animate: false)
            return true
        case .disableHitTesting:
            hitTestDisabledForGesture = true
            panel.ignoresMouseEvents = true
            panel.alphaValue = 0.4
            return true
        }
    }

    func finishGesture() {
        guard hitTestDisabledForGesture else { return }
        hitTestDisabledForGesture = false
        panel.ignoresMouseEvents = false
        panel.alphaValue = 1.0
    }

    func close() {
        hide()
        panel.close()
    }

    private func startTimer() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let start = self.startedAt else { return }
                let secs = max(0, Int(Date().timeIntervalSince(start)))
                self.elapsedLabel.stringValue = String(format: "%d:%02d", secs / 60, secs % 60)
            }
        }
    }

    @objc private func handlePause() { onPause?() }
    @objc private func handleStop() { onStop?() }
}
