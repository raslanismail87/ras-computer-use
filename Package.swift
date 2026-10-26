// swift-tools-version:6.2
import PackageDescription

let package = Package(
    name: "RasComputerUse",
    platforms: [.macOS("15.2")],
    products: [
        .executable(name: "rcu", targets: ["rcu"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser", from: "1.5.0"),
        .package(path: "Packages/RCUPaint"),
    ],
    targets: [
        .target(name: "RCUCore"),
        .target(name: "RCUMac", dependencies: ["RCUCore"]),
        .target(name: "RCUModels", dependencies: ["RCUCore"]),
        .target(
            name: "RCUCanvas",
            dependencies: ["RCUCore", .product(name: "RCUPaint", package: "RCUPaint")]
        ),
        .target(name: "RCUServer", dependencies: ["RCUCore"]),
        .executableTarget(
            name: "rcu",
            dependencies: [
                "RCUCore", "RCUMac", "RCUModels", "RCUCanvas", "RCUServer",
                .product(name: "RCUPaint", package: "RCUPaint"),
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]
        ),
        .testTarget(name: "RCUCoreTests", dependencies: ["RCUCore"], exclude: ["Fixtures"]),
        .testTarget(name: "RCUMacTests", dependencies: ["RCUMac", "RCUCore"]),
        .testTarget(name: "RCUModelsTests", dependencies: ["RCUModels", "RCUCore"]),
        .testTarget(name: "RCUServerTests", dependencies: ["RCUServer", "RCUCore"]),
        .testTarget(
            name: "RCUCanvasTests",
            dependencies: ["RCUCanvas", "RCUCore", .product(name: "RCUPaint", package: "RCUPaint")]
        ),
    ]
)
