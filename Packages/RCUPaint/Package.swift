// swift-tools-version:6.2
import PackageDescription

let package = Package(
    name: "RCUPaint",
    platforms: [.macOS("15.2")],
    products: [
        .library(name: "RCUPaint", targets: ["RCUPaint"]),
    ],
    targets: [
        .target(name: "RCUPaint"),
        .testTarget(name: "RCUPaintTests", dependencies: ["RCUPaint"]),
    ]
)
