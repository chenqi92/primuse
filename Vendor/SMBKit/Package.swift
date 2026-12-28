// swift-tools-version: 6.0

import PackageDescription

// 纯 Swift 6 原生 SMB 2.0.2–3.1.1 客户端（无 C/LGPL 依赖，共享用于 Primuse、Viozi 与 LineBy）。
let package = Package(
    name: "SMBKit",
    platforms: [
        .iOS(.v16),
        .macOS(.v13),
        .tvOS(.v16),
        .watchOS(.v9),
        .visionOS(.v1),
    ],
    products: [
        .library(name: "SMBKit", targets: ["SMBKit"]),
    ],
    targets: [
        .target(
            name: "SMBKit",
            path: "Sources/SMBKit"
        ),
        .testTarget(
            name: "SMBKitTests",
            dependencies: ["SMBKit"],
            path: "Tests/SMBKitTests"
        ),
    ]
)
