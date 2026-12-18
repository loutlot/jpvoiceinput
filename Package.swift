// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "JPVoiceInput",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "JPVoiceInput", targets: ["JPVoiceInput"])
    ],
    targets: [
        .target(
            name: "CTranscribe",
            path: "Sources/CTranscribe",
            publicHeadersPath: "include"
        ),
        .executableTarget(
            name: "JPVoiceInput",
            dependencies: ["CTranscribe"],
            path: "Sources/JPVoiceInput",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("ApplicationServices")
            ]
        )
    ]
)
