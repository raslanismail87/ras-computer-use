import Foundation

@main struct Survey {
    static func main() throws {
        let strokes: [[ScreenPoint]] = [
            [.init(x: 10, y: 15), .init(x: 730, y: 15)],
            [.init(x: -64, y: 12), .init(x: 21, y: 37), .init(x: 80, y: 32), .init(x: 520, y: 58)],
            [.init(x: 12, y: 12), .init(x: 80, y: 120), .init(x: 190, y: 12), .init(x: 276, y: 136)],
            [
                .init(x: 40, y: 180), .init(x: 80, y: 170), .init(x: 114, y: 136), .init(x: 149, y: 99),
                .init(x: 194, y: 89), .init(x: 246, y: 104), .init(x: 309, y: 163),
            ],
        ]
        print("stroke,ms,hz,maxgap,error,bends,exact,count")
        for (i, s) in strokes.enumerated() {
            for ms in [180, 500, 950] {
                for hz in [60.0, 90, 120] {
                    let points = try Motion.drag(s, durationMs: ms, hz: hz).map(\.point)
                    let jump = zip(points, points.dropFirst()).map { $0.distance(to: $1) }.max()!
                    let errors = s.dropFirst().dropLast().map { key in points.map { key.distance(to: $0) }.min()! }
                    print(
                        "\(i),\(ms),\(hz),\(jump),\(errors.max() ?? 0),\(errors.count),\(errors.filter { $0 < 0.000001 }.count),\(points.count)"
                    )
                }
            }
        }
    }
}
