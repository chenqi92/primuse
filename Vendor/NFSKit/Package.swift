// swift-tools-version: 6.0

import PackageDescription

// 纯 Swift 6 原生 NFSv3 / NFSv4 客户端（ONC RPC v2 / XDR / rpcbind / MOUNT v3 / NFSv3 / NFSv4.0 & v4.1，无 C 或 LGPL 依赖）。
let package = Package(
    name: "NFSKit",
    platforms: [
        .iOS(.v16),
        .macOS(.v13),
        .tvOS(.v16),
        .watchOS(.v9),
        .visionOS(.v1),
    ],
    products: [
        .library(name: "NFSKit", targets: ["NFSKit"]),
    ],
    targets: [
        .target(
            name: "NFSKit",
            path: "Sources/NFSKit"
        ),
        .testTarget(
            name: "NFSKitTests",
            dependencies: ["NFSKit"],
            path: "Tests/NFSKitTests"
        ),
    ]
)
