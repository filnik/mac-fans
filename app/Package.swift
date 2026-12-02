// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "FanMonitor",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "FanMonitor", targets: ["FanMonitor"])
    ],
    targets: [
        // Read-only wrappers around ../smc.h, the header fancurve and fans are built from.
        .target(name: "CSMC", linkerSettings: [.linkedFramework("IOKit")]),
        .executableTarget(name: "FanMonitor", dependencies: ["CSMC"]),
        .testTarget(name: "FanMonitorTests", dependencies: ["FanMonitor"])
    ]
)
