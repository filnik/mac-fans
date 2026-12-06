// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "FanMonitor",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "FanMonitor", targets: ["FanMonitor"])
    ],
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.1")
    ],
    targets: [
        .target(name: "CAudioListener"),
        // Read-only wrappers around ../smc.h, the header fancurve and fans are built from.
        .target(name: "CSMC", linkerSettings: [.linkedFramework("IOKit")]),
        // The catalog is compiled into the app bundle by scripts/bundle.sh, not into a SwiftPM resource bundle: SwiftUI and
        // String(localized:) look in Bundle.main.
        .executableTarget(name: "FanMonitor", dependencies: ["CSMC", "CAudioListener", .product(name: "Sparkle", package: "Sparkle")],
                          exclude: ["Localizable.xcstrings"],
                          linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]),
        .testTarget(name: "FanMonitorTests", dependencies: ["FanMonitor"])
    ]
)
