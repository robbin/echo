// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Echo",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "EchoCore", targets: ["EchoCore"]),
        .executable(name: "EchoApp", targets: ["EchoApp"]),
        .executable(name: "echo-cli", targets: ["EchoCLI"]),
        .executable(name: "echo-tests", targets: ["EchoTests"])
    ],
    targets: [
        .target(
            name: "EchoCore",
            path: "Sources/EchoCore",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .executableTarget(
            name: "EchoApp",
            dependencies: ["EchoCore"],
            path: "Sources/EchoApp",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("Carbon"),
                .linkedFramework("ServiceManagement")
            ]
        ),
        .executableTarget(
            name: "EchoCLI",
            dependencies: ["EchoCore"],
            path: "Sources/EchoCLI",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .executableTarget(
            name: "EchoTests",
            dependencies: ["EchoCore"],
            path: "Tests/EchoCoreTests",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        )
    ]
)
