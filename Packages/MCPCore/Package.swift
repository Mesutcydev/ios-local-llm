// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "MCPCore",
    platforms: [
        .iOS(.v18),
        .macOS(.v15),
        .macCatalyst(.v18)
    ],
    products: [
        .library(
            name: "MCPCore",
            targets: ["MCPCore"]
        )
    ],
    targets: [
        .target(
            name: "MCPCore",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .testTarget(
            name: "MCPCoreTests",
            dependencies: ["MCPCore"],
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        )
    ]
)
