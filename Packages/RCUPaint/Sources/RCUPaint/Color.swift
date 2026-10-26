import Foundation

/// CIELAB (D65 white, 2° observer).
public struct Lab: Hashable, Codable, Sendable {
    public var L: Double
    public var a: Double
    public var b: Double

    public init(_ L: Double, _ a: Double, _ b: Double) {
        self.L = L
        self.a = a
        self.b = b
    }
}

/// Björn Ottosson's Oklab.
public struct Oklab: Hashable, Codable, Sendable {
    public var L: Double
    public var a: Double
    public var b: Double

    public init(_ L: Double, _ a: Double, _ b: Double) {
        self.L = L
        self.a = a
        self.b = b
    }
}

public struct XYZ: Hashable, Codable, Sendable {
    public var x: Double
    public var y: Double
    public var z: Double

    public init(_ x: Double, _ y: Double, _ z: Double) {
        self.x = x
        self.y = y
        self.z = z
    }
}

/// Linear-light RGB in [0, 1] with sRGB primaries.
public struct LinearRGB: Hashable, Codable, Sendable {
    public var r: Double
    public var g: Double
    public var b: Double

    public init(_ r: Double, _ g: Double, _ b: Double) {
        self.r = r
        self.g = g
        self.b = b
    }
}

public enum ColorMath {
    public static let whiteD65 = XYZ(0.95047, 1.0, 1.08883)

    public static func linearize(_ encoded: Double) -> Double {
        encoded <= 0.04045 ? encoded / 12.92 : pow((encoded + 0.055) / 1.055, 2.4)
    }

    public static func encode(_ linear: Double) -> Double {
        linear <= 0.0031308 ? linear * 12.92 : 1.055 * pow(linear, 1 / 2.4) - 0.055
    }

    public static func linear(_ c: SRGB8) -> LinearRGB {
        LinearRGB(linearTable[Int(c.r)], linearTable[Int(c.g)], linearTable[Int(c.b)])
    }

    public static func srgb(_ c: LinearRGB) -> SRGB8 {
        func channel(_ v: Double) -> UInt8 { UInt8(max(0, min(255, (encode(max(0, min(1, v))) * 255).rounded()))) }
        return SRGB8(channel(c.r), channel(c.g), channel(c.b))
    }

    public static func xyz(_ c: LinearRGB) -> XYZ {
        XYZ(0.4124564 * c.r + 0.3575761 * c.g + 0.1804375 * c.b,
            0.2126729 * c.r + 0.7151522 * c.g + 0.0721750 * c.b,
            0.0193339 * c.r + 0.1191920 * c.g + 0.9503041 * c.b)
    }

    public static func linear(_ c: XYZ) -> LinearRGB {
        LinearRGB(3.2404542 * c.x - 1.5371385 * c.y - 0.4985314 * c.z,
                  -0.9692660 * c.x + 1.8760108 * c.y + 0.0415560 * c.z,
                  0.0556434 * c.x - 0.2040259 * c.y + 1.0572252 * c.z)
    }

    public static func lab(_ c: XYZ) -> Lab {
        func f(_ t: Double) -> Double { t > 216.0 / 24389.0 ? cbrt(t) : (24389.0 / 27.0 * t + 16) / 116 }
        let fx = f(c.x / whiteD65.x), fy = f(c.y / whiteD65.y), fz = f(c.z / whiteD65.z)
        return Lab(116 * fy - 16, 500 * (fx - fy), 200 * (fy - fz))
    }

    public static func xyz(_ c: Lab) -> XYZ {
        let fy = (c.L + 16) / 116, fx = fy + c.a / 500, fz = fy - c.b / 200
        func inverse(_ t: Double) -> Double { t > 6.0 / 29.0 ? t * t * t : (116 * t - 16) * 27.0 / 24389.0 }
        return XYZ(inverse(fx) * whiteD65.x, inverse(fy) * whiteD65.y, inverse(fz) * whiteD65.z)
    }

    public static func lab(_ c: SRGB8) -> Lab { lab(xyz(linear(c))) }
    public static func srgb(_ c: Lab) -> SRGB8 { srgb(linear(xyz(c))) }

    public static func oklab(_ c: LinearRGB) -> Oklab {
        let l = cbrt(0.4122214708 * c.r + 0.5363325363 * c.g + 0.0514459929 * c.b)
        let m = cbrt(0.2119034982 * c.r + 0.6806995451 * c.g + 0.1073969566 * c.b)
        let s = cbrt(0.0883024619 * c.r + 0.2817188376 * c.g + 0.6299787005 * c.b)
        return Oklab(0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
                     1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
                     0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s)
    }

    public static func linear(_ c: Oklab) -> LinearRGB {
        let l = pow(c.L + 0.3963377774 * c.a + 0.2158037573 * c.b, 3)
        let m = pow(c.L - 0.1055613458 * c.a - 0.0638541728 * c.b, 3)
        let s = pow(c.L - 0.0894841775 * c.a - 1.2914855480 * c.b, 3)
        return LinearRGB(4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s,
                         -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s,
                         -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s)
    }

    public static func oklab(_ c: SRGB8) -> Oklab { oklab(linear(c)) }
    public static func srgb(_ c: Oklab) -> SRGB8 { srgb(linear(c)) }

    /// Rec. 601 luma of gamma-encoded values (0–255), the quantity SSIM is computed on.
    public static func luma(_ c: SRGB8) -> Double {
        0.299 * Double(c.r) + 0.587 * Double(c.g) + 0.114 * Double(c.b)
    }

    /// CIEDE2000 colour difference (Sharma, Wu, Dalal 2005) with kL = kC = kH = 1.
    public static func deltaE2000(_ x: Lab, _ y: Lab) -> Double {
        let pow25to7 = 6_103_515_625.0
        let c1 = hypot(x.a, x.b), c2 = hypot(y.a, y.b)
        let cBar7 = pow((c1 + c2) / 2, 7)
        let g = 0.5 * (1 - sqrt(cBar7 / (cBar7 + pow25to7)))
        let a1 = (1 + g) * x.a, a2 = (1 + g) * y.a
        let c1p = hypot(a1, x.b), c2p = hypot(a2, y.b)
        func hue(_ b: Double, _ a: Double) -> Double {
            guard a != 0 || b != 0 else { return 0 }
            let h = atan2(b, a) * 180 / .pi
            return h < 0 ? h + 360 : h
        }
        let h1 = hue(x.b, a1), h2 = hue(y.b, a2)
        let dL = y.L - x.L, dC = c2p - c1p
        var dh = 0.0
        if c1p * c2p != 0 {
            dh = h2 - h1
            if dh > 180 { dh -= 360 } else if dh < -180 { dh += 360 }
        }
        let dH = 2 * sqrt(c1p * c2p) * sin(dh * .pi / 360)
        let lBar = (x.L + y.L) / 2, cBar = (c1p + c2p) / 2
        var hBar = h1 + h2
        if c1p * c2p != 0 {
            if abs(h1 - h2) <= 180 { hBar /= 2 } else if h1 + h2 < 360 { hBar = (hBar + 360) / 2 } else { hBar = (hBar - 360) / 2 }
        }
        let rad = Double.pi / 180
        let t = 1 - 0.17 * cos((hBar - 30) * rad) + 0.24 * cos(2 * hBar * rad)
            + 0.32 * cos((3 * hBar + 6) * rad) - 0.20 * cos((4 * hBar - 63) * rad)
        let dTheta = 30 * exp(-pow((hBar - 275) / 25, 2))
        let cBar7p = pow(cBar, 7)
        let rC = 2 * sqrt(cBar7p / (cBar7p + pow25to7))
        let lTerm = (lBar - 50) * (lBar - 50)
        let sL = 1 + 0.015 * lTerm / sqrt(20 + lTerm)
        let sC = 1 + 0.045 * cBar
        let sH = 1 + 0.015 * cBar * t
        let rT = -sin(2 * dTheta * rad) * rC
        let l = dL / sL, c = dC / sC, h = dH / sH
        return sqrt(l * l + c * c + h * h + rT * c * h)
    }

    public static func deltaE2000(_ x: SRGB8, _ y: SRGB8) -> Double { deltaE2000(lab(x), lab(y)) }

    static let linearTable: [Double] = (0..<256).map { linearize(Double($0) / 255) }

    /// Float-precision CIEDE2000 for bulk metric evaluation (agrees with the Double version to ~1e-4).
    static func deltaE2000(_ l1: Float, _ a1: Float, _ b1: Float, _ l2: Float, _ a2: Float, _ b2: Float) -> Float {
        let pow25to7: Float = 6.1035156e9
        let c1 = (a1 * a1 + b1 * b1).squareRoot(), c2 = (a2 * a2 + b2 * b2).squareRoot()
        let cMean = (c1 + c2) / 2
        let cBar7 = cMean * cMean * cMean * cMean * cMean * cMean * cMean
        let g = 0.5 * (1 - (cBar7 / (cBar7 + pow25to7)).squareRoot())
        let a1p = (1 + g) * a1, a2p = (1 + g) * a2
        let c1p = (a1p * a1p + b1 * b1).squareRoot(), c2p = (a2p * a2p + b2 * b2).squareRoot()
        let degrees: Float = 180 / .pi
        var h1: Float = (a1p == 0 && b1 == 0) ? 0 : atan2f(b1, a1p) * degrees
        if h1 < 0 { h1 += 360 }
        var h2: Float = (a2p == 0 && b2 == 0) ? 0 : atan2f(b2, a2p) * degrees
        if h2 < 0 { h2 += 360 }
        let dL = l2 - l1, dC = c2p - c1p
        let product = c1p * c2p
        var dh: Float = 0
        if product != 0 {
            dh = h2 - h1
            if dh > 180 { dh -= 360 } else if dh < -180 { dh += 360 }
        }
        let radians: Float = .pi / 180
        let dH = 2 * product.squareRoot() * sinf(dh * radians / 2)
        let lBar = (l1 + l2) / 2, cBar = (c1p + c2p) / 2
        var hBar = h1 + h2
        if product != 0 {
            if abs(h1 - h2) <= 180 { hBar /= 2 } else if hBar < 360 { hBar = (hBar + 360) / 2 } else { hBar = (hBar - 360) / 2 }
        }
        let t = 1 - 0.17 * cosf((hBar - 30) * radians) + 0.24 * cosf(2 * hBar * radians)
            + 0.32 * cosf((3 * hBar + 6) * radians) - 0.20 * cosf((4 * hBar - 63) * radians)
        let q = (hBar - 275) / 25
        let dTheta = 30 * expf(-q * q)
        let cBar7p = cBar * cBar * cBar * cBar * cBar * cBar * cBar
        let rC = 2 * (cBar7p / (cBar7p + pow25to7)).squareRoot()
        let lTerm = (lBar - 50) * (lBar - 50)
        let sL = 1 + 0.015 * lTerm / (20 + lTerm).squareRoot()
        let sC = 1 + 0.045 * cBar
        let sH = 1 + 0.015 * cBar * t
        let rT = -sinf(2 * dTheta * radians) * rC
        let l = dL / sL, c = dC / sC, h = dH / sH
        return (l * l + c * c + h * h + rT * c * h).squareRoot()
    }
}

/// Planar per-pixel colour data derived from an image composited over an opaque background.
struct ColorPlanes: Sendable {
    let width: Int
    let height: Int
    /// CIELAB planes.
    var labL: [Float]
    var labA: [Float]
    var labB: [Float]
    /// Oklab planes.
    var okL: [Float]
    var okA: [Float]
    var okB: [Float]
    /// Rec. 601 luma, 0–255.
    var luma: [Float]
    /// Composited RGB (3 bytes per pixel).
    var rgb: [UInt8]

    init(image: RGBAImage, over background: SRGB8 = .white) {
        let composite = image.composited(over: background)
        width = image.width
        height = image.height
        let n = image.pixelCount
        let planes = (0..<7).map { _ in Buffer<Float>(count: n, value: 0) }
        let rgb = Buffer<UInt8>(count: n * 3, value: 0)
        let table = ColorMath.linearTable.map { Float($0) }
        let source = Buffer<UInt8>(composite.pixels)
        Parallel.forEachChunk(n) { range in
            for i in range {
                let r = source[i * 4], g = source[i * 4 + 1], b = source[i * 4 + 2]
                rgb[i * 3] = r; rgb[i * 3 + 1] = g; rgb[i * 3 + 2] = b
                let lab = ColorPlanes.lab(r, g, b, table)
                planes[0][i] = lab.0; planes[1][i] = lab.1; planes[2][i] = lab.2
                let ok = ColorPlanes.oklab(r, g, b, table)
                planes[3][i] = ok.0; planes[4][i] = ok.1; planes[5][i] = ok.2
                planes[6][i] = 0.299 * Float(r) + 0.587 * Float(g) + 0.114 * Float(b)
            }
        }
        labL = planes[0].array; labA = planes[1].array; labB = planes[2].array
        okL = planes[3].array; okA = planes[4].array; okB = planes[5].array
        luma = planes[6].array
        self.rgb = rgb.array
    }

    static func lab(_ r: UInt8, _ g: UInt8, _ b: UInt8, _ table: [Float]) -> (Float, Float, Float) {
        let lr = table[Int(r)], lg = table[Int(g)], lb = table[Int(b)]
        let x = (0.4124564 * lr + 0.3575761 * lg + 0.1804375 * lb) / 0.95047
        let y = 0.2126729 * lr + 0.7151522 * lg + 0.0721750 * lb
        let z = (0.0193339 * lr + 0.1191920 * lg + 0.9503041 * lb) / 1.08883
        func f(_ t: Float) -> Float { t > 216.0 / 24389.0 ? cbrtf(t) : (24389.0 / 27.0 * t + 16) / 116 }
        let fx = f(x), fy = f(y), fz = f(z)
        return (116 * fy - 16, 500 * (fx - fy), 200 * (fy - fz))
    }

    static func oklab(_ r: UInt8, _ g: UInt8, _ b: UInt8, _ table: [Float]) -> (Float, Float, Float) {
        let lr = table[Int(r)], lg = table[Int(g)], lb = table[Int(b)]
        let l = cbrtf(0.4122214708 * lr + 0.5363325363 * lg + 0.0514459929 * lb)
        let m = cbrtf(0.2119034982 * lr + 0.6806995451 * lg + 0.1073969566 * lb)
        let s = cbrtf(0.0883024619 * lr + 0.2817188376 * lg + 0.6299787005 * lb)
        return (0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
                1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
                0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s)
    }
}
