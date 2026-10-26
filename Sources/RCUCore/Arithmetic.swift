import Foundation

/// Exact arithmetic for `{=expression}` in plans: the executor, not the model, works out an expected number, so a
/// check like `value e34 "{=1234*5678-91}"` proves the displayed result without trusting the planner's arithmetic.
public enum Arithmetic {
    /// The value of an expression of numbers, + - * / (also × ÷ −) and parentheses; nil for anything else.
    public static func evaluate(_ text: String) -> Decimal? {
        var p = Parser(Array(text.replacingOccurrences(of: "×", with: "*").replacingOccurrences(of: "÷", with: "/")
            .replacingOccurrences(of: "−", with: "-").replacingOccurrences(of: ":", with: "/").filter { !$0.isWhitespace }))
        guard let v = p.sum(), p.i == p.chars.count else { return nil }
        return v
    }

    /// A result as the parser of displayed numbers reads it: whole numbers without a fraction, others with at most ten
    /// decimals.
    public static func format(_ d: Decimal) -> String {
        var rounded = Decimal()
        var copy = d
        NSDecimalRound(&rounded, &copy, 10, .plain)
        return NSDecimalNumber(decimal: rounded).description(withLocale: Locale(identifier: "en_US_POSIX"))
    }

    /// Replaces every `{=expression}` in `s` by its value, innermost first (`{={=12+30}*2}` is 84); an expression that does
    /// not evaluate is left as written.
    public static func substitute(_ s: String) -> String {
        var current = s
        while current.contains("{=") {
            let ns = current as NSString
            var next = current
            var changed = false
            for m in innermost.matches(in: current, range: NSRange(location: 0, length: ns.length)).reversed() {
                guard let v = evaluate(ns.substring(with: m.range(at: 1))) else { continue }
                next = (next as NSString).replacingCharacters(in: m.range, with: format(v))
                changed = true
            }
            if !changed { break }
            current = next
        }
        return current
    }

    /// An expression with no other expression inside it.
    static let innermost = try! NSRegularExpression(pattern: #"\{=([^{}]*)\}"#)

    struct Parser {
        let chars: [Character]
        var i = 0
        init(_ c: [Character]) { chars = c }

        mutating func sum() -> Decimal? {
            guard var v = product() else { return nil }
            while i < chars.count, chars[i] == "+" || chars[i] == "-" {
                let op = chars[i]; i += 1
                guard let r = product() else { return nil }
                v = op == "+" ? v + r : v - r
            }
            return v
        }

        mutating func product() -> Decimal? {
            guard var v = unary() else { return nil }
            while i < chars.count, chars[i] == "*" || chars[i] == "/" {
                let op = chars[i]; i += 1
                guard let r = unary() else { return nil }
                if op == "/" {
                    guard r != 0 else { return nil }
                    v /= r
                } else {
                    v *= r
                }
            }
            return v
        }

        mutating func unary() -> Decimal? {
            if i < chars.count, chars[i] == "-" { i += 1; return unary().map { -$0 } }
            if i < chars.count, chars[i] == "+" { i += 1; return unary() }
            if i < chars.count, chars[i] == "(" {
                i += 1
                guard let v = sum(), i < chars.count, chars[i] == ")" else { return nil }
                i += 1
                return v
            }
            var digits = ""
            while i < chars.count, chars[i].isNumber || chars[i] == "." || chars[i] == "," {
                digits.append(chars[i] == "," ? "." : chars[i]); i += 1
            }
            guard !digits.isEmpty, digits.filter({ $0 == "." }).count <= 1 else { return nil }
            return Decimal(string: digits, locale: Locale(identifier: "en_US_POSIX"))
        }
    }
}

/// The colour a region of a captured window shows, for `color` checks: the per-channel median of its central part.
public enum ColourSample {
    public static func parse(_ hex: String) -> (r: Int, g: Int, b: Int)? {
        var h = hex.trimmingCharacters(in: .whitespaces)
        if h.hasPrefix("#") { h.removeFirst() }
        guard h.count == 6, let v = Int(h, radix: 16) else { return nil }
        return ((v >> 16) & 0xFF, (v >> 8) & 0xFF, v & 0xFF)
    }

    public static func median(in image: CapturedImage, rect: ScreenRect) -> (r: Int, g: Int, b: Int)? {
        let inner = rect.width >= 8 && rect.height >= 8 ? rect.insetBy(min(rect.width, rect.height) * 0.25) : rect
        let (x0, y0) = image.pixel(of: ScreenPoint(x: inner.minX, y: inner.minY))
        let (x1, y1) = image.pixel(of: ScreenPoint(x: inner.maxX, y: inner.maxY))
        let ax = max(0, Int(x0.rounded(.down))), ay = max(0, Int(y0.rounded(.down)))
        let bx = min(image.width, max(ax + 1, Int(x1.rounded(.up)))), by = min(image.height, max(ay + 1, Int(y1.rounded(.up))))
        guard ax < bx, ay < by else { return nil }
        let step = max(1, Int((Double((bx - ax) * (by - ay)) / 4096).squareRoot()))
        var rs: [Int] = [], gs: [Int] = [], bs: [Int] = []
        for y in Swift.stride(from: ay, to: by, by: step) {
            for x in Swift.stride(from: ax, to: bx, by: step) {
                let i = (y * image.width + x) * 4
                guard i + 2 < image.pixels.count else { continue }
                rs.append(Int(image.pixels[i])); gs.append(Int(image.pixels[i + 1])); bs.append(Int(image.pixels[i + 2]))
            }
        }
        guard !rs.isEmpty else { return nil }
        func med(_ a: [Int]) -> Int { a.sorted()[a.count / 2] }
        return (med(rs), med(gs), med(bs))
    }

    /// Whether a shown colour is the wanted one within capture and colour-management noise.
    public static func matches(_ shown: (r: Int, g: Int, b: Int), _ wanted: (r: Int, g: Int, b: Int), tolerance: Int = 10) -> Bool {
        abs(shown.r - wanted.r) <= tolerance && abs(shown.g - wanted.g) <= tolerance && abs(shown.b - wanted.b) <= tolerance
    }

    public static func hex(_ c: (r: Int, g: Int, b: Int)) -> String { String(format: "#%02X%02X%02X", c.r, c.g, c.b) }
}
