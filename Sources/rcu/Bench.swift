import ArgumentParser
import Foundation
import RCUCore
import RCUMac

struct Bench: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Benchmarks.", subcommands: [BenchCapture.self])
}

struct BenchCapture: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "capture", abstract: "Capture and encode latency (p50/p95).")
    @Option var n = 100
    @Option(help: "Also time window capture of this app.") var app: String?

    func run() async throws {
        var display: [Double] = [], jpeg: [Double] = [], window: [Double] = []
        var last: CapturedImage?
        for _ in 0..<n {
            let t0 = DispatchTime.now()
            let cap = try await desktop.capture(.display)
            display.append(ms(since: t0))
            let t1 = DispatchTime.now()
            _ = try desktop.encodeJPEG(cap, maxSide: Int(Double(max(cap.width, cap.height)) / cap.scale), quality: 0.8)
            jpeg.append(ms(since: t1))
            last = cap
        }
        if let app {
            let target = try await desktop.resolveApp(app)
            for _ in 0..<n {
                let t0 = DispatchTime.now()
                _ = try await desktop.capture(.window(target, windowId: nil))
                window.append(ms(since: t0))
            }
        }
        if let last { print("display capture: \(last.width)×\(last.height) px") }
        print(String(format: "display capture  p50 %.1f ms  p95 %.1f ms", percentile(display, 0.5), percentile(display, 0.95)))
        print(String(format: "JPEG encode (1x) p50 %.1f ms  p95 %.1f ms", percentile(jpeg, 0.5), percentile(jpeg, 0.95)))
        if !window.isEmpty {
            print(String(format: "window capture   p50 %.1f ms  p95 %.1f ms", percentile(window, 0.5), percentile(window, 0.95)))
        }
    }
}
