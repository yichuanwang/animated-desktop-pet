// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "PawMate",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "PawMate", targets: ["PawMate"])
    ],
    targets: [
        .executableTarget(
            name: "PawMate",
            path: "Sources/PawMate",
            exclude: [
                "Resources"
            ],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("Carbon"),
                .linkedFramework("Network")
            ]
        )
    ]
)
