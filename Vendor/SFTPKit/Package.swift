// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SFTPKit",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
        .tvOS(.v17),
    ],
    products: [
        .library(name: "SFTPKit", targets: ["SFTPKit"]),
    ],
    targets: [
        .target(
            name: "SFTPKit"
        ),
        .testTarget(
            name: "SFTPKitTests",
            dependencies: ["SFTPKit"]
        ),
    ]
)
