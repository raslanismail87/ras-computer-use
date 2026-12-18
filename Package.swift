// swift-tools-version:6.2
import PackageDescription

let package = Package(
    name: "RasComputerUse",
    platforms: [.macOS("15.2")],
    products: [
        .executable(name: "rcu", targets: ["rcu"]),
        .executable(name: "RCUApp", targets: ["RCUApp"]),
        .executable(name: "rcu-bench", targets: ["rcu-bench"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser", from: "1.5.0"),
    ],
    targets: [
        .target(name: "RCUCore"),
        .target(name: "RCUMac", dependencies: ["RCUCore"]),
        .target(name: "RCUModels", dependencies: ["RCUCore"]),
        .target(name: "RCUServer", dependencies: ["RCUCore"]),
        .executableTarget(
            name: "rcu",
            dependencies: [
                "RCUCore", "RCUMac", "RCUModels", "RCUServer",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]
        ),
        .executableTarget(
            name: "RCUApp",
            dependencies: ["RCUCore", "RCUMac", "RCUModels", "RCUServer"]
        ),
        .target(name: "RCUBench", dependencies: ["RCUCore"]),
        .executableTarget(
            name: "rcu-bench",
            dependencies: ["RCUBench", "RCUCore", .product(name: "ArgumentParser", package: "swift-argument-parser")]
        ),
        .testTarget(name: "RCUCoreTests", dependencies: ["RCUCore"]),
        .testTarget(name: "RCUBenchTests", dependencies: ["RCUBench", "RCUCore", "RCUServer"]),
        .testTarget(name: "RCUMacTests", dependencies: ["RCUMac", "RCUCore"]),
        .testTarget(name: "RCUModelsTests", dependencies: ["RCUModels", "RCUCore"]),
        .testTarget(name: "RCUServerTests", dependencies: ["RCUServer", "RCUCore"]),
    ]
)
