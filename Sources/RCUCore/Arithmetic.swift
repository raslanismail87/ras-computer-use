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
    /// not evaluate (or exceeds `maxExpressionBytes` when specified) is left as written.
    public static func substitute(_ s: String, maxExpressionBytes: Int? = nil) -> String {
        var current = s
        while current.contains("{=") {
            let ns = current as NSString
            var next = current
            var changed = false
            for m in innermost.matches(in: current, range: NSRange(location: 0, length: ns.length)).reversed() {
                let body = ns.substring(with: m.range(at: 1))
                if let limit = maxExpressionBytes, body.utf8.count > limit { continue }
                guard let v = evaluate(body) else { continue }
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
            while i < chars.count, chars[i].isNumber || chars[i] == "." || chars[i] == "," { digits.append(chars[i]); i += 1 }
            return Arithmetic.number(digits)
        }
    }

    /// A number as written, with either convention for the decimal mark. A comma or point separates thousands only
    /// where it can mean nothing else ("1,234,567", "1,234.5", "1.234,5"); one comma is a decimal comma ("1,5",
    /// "0,125"), unless three digits follow a group of one to three: "1,234" may be 1234 or 1.234, so it is no number.
    static func number(_ text: String) -> Decimal? {
        func decimal(_ whole: String, _ fraction: Substring? = nil) -> Decimal? {
            guard !whole.isEmpty, fraction?.isEmpty != true else { return nil }
            return Decimal(string: whole + (fraction.map { "." + $0 } ?? ""), locale: Locale(identifier: "en_US_POSIX"))
        }
        /// "1,234,567" without its separators; nil unless groups of three follow a first group of one to three digits.
        func grouped(_ s: Substring, by separator: Character) -> String? {
            let groups = s.split(separator: separator, omittingEmptySubsequences: false)
            guard groups.count > 1, (1...3).contains(groups[0].count), groups.dropFirst().allSatisfy({ $0.count == 3 }) else { return nil }
            return groups.joined()
        }
        let commas = text.filter { $0 == "," }.count, points = text.filter { $0 == "." }.count
        switch (commas, points) {
        case (0, 0...1):
            return text.isEmpty ? nil : Decimal(string: text, locale: Locale(identifier: "en_US_POSIX"))
        case (1, 0):
            let parts = text.split(separator: ",", omittingEmptySubsequences: false)
            if parts[1].count == 3, (1...3).contains(parts[0].count), parts[0] != "0" { return nil }
            return decimal(String(parts[0]), parts[1])
        case (_, 0):
            return grouped(text[...], by: ",").flatMap { decimal($0) }
        case (0, _):
            return grouped(text[...], by: ".").flatMap { decimal($0) }
        default:
            // The mark written once and last is the decimal mark; the other one groups thousands.
            for (group, mark) in [(Character(","), Character(".")), (".", ",")] {
                guard let at = text.lastIndex(of: mark), text.filter({ $0 == mark }).count == 1, !text[at...].contains(group) else { continue }
                return grouped(text[..<at], by: group).flatMap { decimal($0, text[text.index(after: at)...]) }
            }
            return nil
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

    /// Parses a color expectation specification (`"#RRGGBB"` or `"#RRGGBB tol=<dE>"`), preserving placeholders like `"{hex}"`.
    public static func parseSpec(_ raw: String) -> (hex: String, deltaE: Double?)? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let parts = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
        guard let first = parts.first else { return nil }
        if parts.count == 1 {
            return (first, nil)
        }
        if parts.count == 2, parts[1].lowercased().hasPrefix("tol=") {
            let tolStr = String(parts[1].dropFirst(4))
            guard let tol = Double(tolStr), tol.isFinite, tol >= 0 else { return nil }
            return (first, tol)
        }
        return nil
    }

    /// Encodes a color expectation specification back into the compact string carried by `Condition.colorIs`/`regionColor`.
    public static func formatSpec(hex: String, deltaE: Double?) -> String {
        guard let deltaE else { return hex }
        let formatted = deltaE.rounded() == deltaE && abs(deltaE) < 1e9 ? String(Int(deltaE)) : "\(deltaE)"
        return "\(hex) tol=\(formatted)"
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

    /// Whether a shown colour matches `wanted` within a perceptual CIEDE2000 tolerance (`tol=<dE>`).
    public static func matches(_ shown: (r: Int, g: Int, b: Int), _ wanted: (r: Int, g: Int, b: Int), deltaETolerance: Double) -> Bool {
        deltaE2000(shown, wanted) <= deltaETolerance
    }

    public static func hex(_ c: (r: Int, g: Int, b: Int)) -> String { String(format: "#%02X%02X%02X", c.r, c.g, c.b) }

    /// Converts 8-bit sRGB channels (`0...255`) to CIE L*a*b* (D65 2° standard observer).
    public static func srgbToLab(r: UInt8, g: UInt8, b: UInt8) -> CIELAB {
        srgbUnitToLab(r: Double(r) / 255.0, g: Double(g) / 255.0, b: Double(b) / 255.0)
    }

    /// Converts integer sRGB channels (`0...255`, clamped) to CIE L*a*b* (D65 2° standard observer).
    public static func srgbToLab(_ rgb: (r: Int, g: Int, b: Int)) -> CIELAB {
        let r = Double(max(0, min(255, rgb.r))) / 255.0
        let g = Double(max(0, min(255, rgb.g))) / 255.0
        let b = Double(max(0, min(255, rgb.b))) / 255.0
        return srgbUnitToLab(r: r, g: g, b: b)
    }

    /// Converts unit sRGB channels (`0...1`) through CIE XYZ (D65) to CIE L*a*b*.
    public static func srgbUnitToLab(r: Double, g: Double, b: Double) -> CIELAB {
        func linearize(_ c: Double) -> Double {
            let v = max(0.0, min(1.0, c))
            return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        let rl = linearize(r)
        let gl = linearize(g)
        let bl = linearize(b)

        // IEC 61966-2-1 sRGB -> CIE XYZ (D65)
        let x = 0.4124564 * rl + 0.3575761 * gl + 0.1804375 * bl
        let y = 0.2126729 * rl + 0.7151522 * gl + 0.0721750 * bl
        let z = 0.0193339 * rl + 0.1191920 * gl + 0.9503041 * bl

        // D65 reference white
        let xn = 0.95047
        let yn = 1.00000
        let zn = 1.08883
        let epsilon = 216.0 / 24389.0
        let kappa = 24389.0 / 27.0

        func f(_ t: Double) -> Double {
            t > epsilon ? cbrt(t) : (kappa * t + 16.0) / 116.0
        }
        let fx = f(x / xn)
        let fy = f(y / yn)
        let fz = f(z / zn)
        return CIELAB(L: 116.0 * fy - 16.0, a: 500.0 * (fx - fy), b: 200.0 * (fy - fz))
    }

    /// Perceptual color difference CIEDE2000 (Sharma, Wu, Dalal 2005; kL = kC = kH = 1).
    public static func deltaE2000(_ lab1: CIELAB, _ lab2: CIELAB) -> Double {
        let deg2rad = Double.pi / 180.0
        let rad2deg = 180.0 / Double.pi
        let pow25_7 = 6103515625.0 // 25^7

        let c1 = hypot(lab1.a, lab1.b)
        let c2 = hypot(lab2.a, lab2.b)
        let cBar = 0.5 * (c1 + c2)
        let cBar7 = pow(cBar, 7.0)
        let g = 0.5 * (1.0 - (cBar7 / (cBar7 + pow25_7)).squareRoot())

        let a1p = (1.0 + g) * lab1.a
        let a2p = (1.0 + g) * lab2.a
        let c1p = hypot(a1p, lab1.b)
        let c2p = hypot(a2p, lab2.b)

        func huePrime(b: Double, ap: Double) -> Double {
            if b == 0.0 && ap == 0.0 { return 0.0 }
            var deg = atan2(b, ap) * rad2deg
            if deg < 0.0 { deg += 360.0 }
            return deg
        }
        let h1p = huePrime(b: lab1.b, ap: a1p)
        let h2p = huePrime(b: lab2.b, ap: a2p)

        let dLp = lab2.L - lab1.L
        let dCp = c2p - c1p
        let cProd = c1p * c2p
        let dhp: Double
        if cProd == 0.0 {
            dhp = 0.0
        } else {
            let diff = h2p - h1p
            if abs(diff) <= 180.0 {
                dhp = diff
            } else if diff > 180.0 {
                dhp = diff - 360.0
            } else {
                dhp = diff + 360.0
            }
        }
        let dHp = 2.0 * cProd.squareRoot() * sin(0.5 * dhp * deg2rad)

        let lBarp = 0.5 * (lab1.L + lab2.L)
        let cBarp = 0.5 * (c1p + c2p)
        let hBarp: Double
        if cProd == 0.0 {
            hBarp = h1p + h2p
        } else if abs(h1p - h2p) <= 180.0 {
            hBarp = 0.5 * (h1p + h2p)
        } else if h1p + h2p < 360.0 {
            hBarp = 0.5 * (h1p + h2p + 360.0)
        } else {
            hBarp = 0.5 * (h1p + h2p - 360.0)
        }

        let t = 1.0
            - 0.17 * cos((hBarp - 30.0) * deg2rad)
            + 0.24 * cos((2.0 * hBarp) * deg2rad)
            + 0.32 * cos((3.0 * hBarp + 6.0) * deg2rad)
            - 0.20 * cos((4.0 * hBarp - 63.0) * deg2rad)
        let dTheta = 30.0 * exp(-pow((hBarp - 275.0) / 25.0, 2.0))
        let cBarp7 = pow(cBarp, 7.0)
        let rC = 2.0 * (cBarp7 / (cBarp7 + pow25_7)).squareRoot()
        let l50Sq = (lBarp - 50.0) * (lBarp - 50.0)
        let sL = 1.0 + (0.015 * l50Sq) / (20.0 + l50Sq).squareRoot()
        let sC = 1.0 + 0.045 * cBarp
        let sH = 1.0 + 0.015 * cBarp * t
        let rT = -sin(2.0 * dTheta * deg2rad) * rC

        let termL = dLp / sL
        let termC = dCp / sC
        let termH = dHp / sH
        return max(0.0, termL * termL + termC * termC + termH * termH + rT * termC * termH).squareRoot()
    }

    /// Perceptual color difference CIEDE2000 directly between two 8-bit sRGB triples.
    public static func deltaE2000(_ rgb1: (r: Int, g: Int, b: Int), _ rgb2: (r: Int, g: Int, b: Int)) -> Double {
        deltaE2000(srgbToLab(rgb1), srgbToLab(rgb2))
    }
}

/// CIE L*a*b* perceptual color coordinate (D65 2° standard observer).
public struct CIELAB: Codable, Hashable, Sendable {
    public var L: Double
    public var a: Double
    public var b: Double

    public init(L: Double, a: Double, b: Double) {
        self.L = L
        self.a = a
        self.b = b
    }
}

extension Arithmetic {
    /// Perceptual color difference CIEDE2000 between two CIE L*a*b* colors.
    public static func deltaE2000(_ a: CIELAB, _ b: CIELAB) -> Double {
        ColourSample.deltaE2000(a, b)
    }

    /// Perceptual color difference CIEDE2000 between two sRGB triples.
    public static func deltaE2000(_ a: (r: Int, g: Int, b: Int), _ b: (r: Int, g: Int, b: Int)) -> Double {
        ColourSample.deltaE2000(a, b)
    }
}
