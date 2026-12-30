// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "LanClipboard",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "LanClipboardCore", targets: ["LanClipboardCore"]),
        .executable(name: "lan-clipboard", targets: ["LanClipboardCLI"])
    ],
    targets: [
        .target(
            name: "LanClipboardCore",
            path: "Sources/LanClipboardCore",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("Foundation"),
                .linkedFramework("ImageIO"),
                .linkedFramework("UniformTypeIdentifiers"),
                .linkedFramework("CryptoKit"),
                .linkedFramework("CoreGraphics"),
            ]
        ),
        .executableTarget(
            name: "LanClipboardCLI",
            dependencies: ["LanClipboardCore"],
            path: "Sources/LanClipboardCLI"
        ),
        .testTarget(
            name: "LanClipboardCoreTests",
            dependencies: ["LanClipboardCore"],
            path: "Tests/LanClipboardCoreTests"
        )
    ]
)
