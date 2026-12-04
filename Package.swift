// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ROG-Helper",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "rog-helper", targets: ["ROGHelper"]),
        .executable(name: "rog-helperd", targets: ["ROGHelperd"])
    ],
    targets: [
        .target(name: "ROGBridgeProtocol"),
        .target(name: "ROGXPCProtocol", dependencies: ["ROGBridgeProtocol"]),
        .target(name: "ROGACPIBridgeKit", dependencies: ["ROGBridgeProtocol", "ROGXPCProtocol"]),
        .target(
            name: "ROGBridgePeer",
            path: "Sources/ROGBridgePeer",
            publicHeadersPath: "include",
            linkerSettings: [.linkedFramework("Foundation"), .linkedLibrary("bsm.0")]
        ),
        .executableTarget(
            name: "ROGHelper",
            dependencies: ["ROGBridgeProtocol", "ROGXPCProtocol", "ROGACPIBridgeKit"],
            path: "Sources/ROGHelper",
            linkerSettings: [
                .linkedFramework("IOKit"),
                .linkedFramework("CoreFoundation"),
                .linkedFramework("AppKit"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("CoreGraphics")
            ]
        ),
        .executableTarget(
            name: "ROGHelperd",
            dependencies: ["ROGBridgeProtocol", "ROGXPCProtocol", "ROGACPIBridgeKit", "ROGBridgePeer"],
            path: "Sources/ROGHelperd",
            linkerSettings: [
                .linkedFramework("IOKit"),
                .linkedFramework("CoreFoundation"),
                .linkedFramework("Security")
            ]
        ),
        .testTarget(
            name: "ROGHelperTests",
            dependencies: ["ROGHelper", "ROGHelperd", "ROGBridgeProtocol", "ROGXPCProtocol", "ROGACPIBridgeKit"]
        )
    ]
)
