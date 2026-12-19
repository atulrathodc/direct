// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "Direct",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "Direct", targets: ["Direct"])
    ],
    targets: [
        .executableTarget(
            name: "Direct",
            path: "Sources/Direct",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("Carbon"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("Network"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("Speech"),
                .linkedFramework("SwiftUI")
            ]
        )
    ]
)
