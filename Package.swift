// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "IDM",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "IDMCore", targets: ["IDMCore"]),
        .executable(name: "IDMApp", targets: ["IDMApp"]),
        .executable(name: "idm-native-host", targets: ["idm-native-host"]),
        .executable(name: "idm-bench", targets: ["idm-bench"]),
    ],
    targets: [
        .target(name: "IDMCore"),
        // Browser ↔ app protocol: Unix socket server/client and Native Messaging framing.
        .target(name: "IDMBridge"),
        .executableTarget(name: "IDMApp", dependencies: ["IDMCore", "IDMBridge"]),
        // Launched by Chrome for the extension; relays requests to the app.
        .executableTarget(name: "idm-native-host", dependencies: ["IDMBridge"]),
        // Loopback HTTP server with per-connection throttling, for tests and benchmarks.
        .target(name: "IDMTestServer"),
        .executableTarget(name: "idm-bench", dependencies: ["IDMCore", "IDMTestServer"]),
        .testTarget(name: "IDMCoreTests", dependencies: ["IDMCore", "IDMBridge", "IDMTestServer", "IDMApp"]),
    ]
)
