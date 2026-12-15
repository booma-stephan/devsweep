// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "DevSweep",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "DevSweep", targets: ["DevSweep"]),
    ],
    targets: [
        .target(name: "DevSweepCore"),
        .executableTarget(name: "DevSweep", dependencies: ["DevSweepCore"]),
        .testTarget(name: "DevSweepCoreTests", dependencies: ["DevSweepCore"]),
    ],
    swiftLanguageModes: [.v5]
)
