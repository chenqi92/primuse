// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PrimuseKit",
    defaultLocalization: "en",
    platforms: [.iOS(.v18), .macOS(.v15), .tvOS(.v17)],
    products: [
        .library(name: "PrimuseKit", targets: ["PrimuseKit"]),
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.0.0"),
    ],
    targets: [
        .target(
            name: "PrimuseKit",
            dependencies: [
                .product(name: "GRDB", package: "GRDB.swift"),
            ],
            resources: [
                .copy("Resources/FlyAuditoryCircuit.bin"),
                .copy("Resources/AutoEqCatalog.sqlite.lzma"),
                // 来源厂商图标 brand-<key>.png，按目录原样拷；Xcode 框架目标把它们摊平到包根上。
                .copy("Resources/SourceBrandIcons"),
            ]
        ),
        .testTarget(
            name: "PrimuseKitTests",
            dependencies: ["PrimuseKit"]
        ),
    ]
)
