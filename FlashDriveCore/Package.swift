// swift-tools-version: 6.2
// FlashDriveCore: all FlashDrive logic. No AppKit or SwiftUI imports, no third-party dependencies.
import PackageDescription

let swiftSettings: [SwiftSetting] = [
    .swiftLanguageMode(.v6)
]

let package = Package(
    name: "FlashDriveCore",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "FlashDriveCore", targets: ["FlashDriveCore"])
    ],
    targets: [
        .target(
            name: "FlashDriveCore",
            swiftSettings: swiftSettings
        ),
        .testTarget(
            name: "FlashDriveCoreTests",
            dependencies: ["FlashDriveCore"],
            resources: [.copy("Fixtures")],
            swiftSettings: swiftSettings
        ),
        .testTarget(
            name: "FlashDriveIntegrationTests",
            dependencies: ["FlashDriveCore"],
            swiftSettings: swiftSettings
        )
    ]
)
