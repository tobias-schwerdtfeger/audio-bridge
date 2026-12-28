// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "audio-bridge",
    // 14.2 is the first macOS that reports audio use per process.
    platforms: [.macOS("14.2")],
    products: [.library(name: "AudioBridgeCore", targets: ["AudioBridgeCore"])],
    targets: [
        // Compiled into the driver by build.sh. The app uses its header, and the tests its code.
        .target(name: "AudioBridgeDriver", linkerSettings: [.linkedFramework("CoreFoundation")]),
        .target(name: "AudioBridgeCore", dependencies: ["AudioBridgeDriver"]),
        .executableTarget(name: "AudioBridge", dependencies: ["AudioBridgeCore"]),
        .testTarget(name: "AudioBridgeCoreTests", dependencies: ["AudioBridgeCore", "AudioBridgeDriver"]),
    ]
)
