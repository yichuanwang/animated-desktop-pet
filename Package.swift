// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "ZhumiPet",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "ZhumiPet", targets: ["ZhumiPet"])
    ],
    targets: [
        .executableTarget(
            name: "ZhumiPet",
            path: "Sources/ZhumiPet",
            resources: [
                .copy("Resources")
            ],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("Carbon")
            ]
        )
    ]
)
