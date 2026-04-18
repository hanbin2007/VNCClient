// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "VNCKit",
    platforms: [
        .iOS(.v18)
    ],
    products: [
        .library(
            name: "VNCKit",
            targets: ["VNCKit"]
        )
    ],
    dependencies: [
        // RoyalVNCKit pins a branch ref of CryptoSwift; SPM forbids a
        // stable-version consumer from depending on an unstable-version
        // package, so we pin RoyalVNCKit by branch too.
        .package(
            url: "https://github.com/royalapplications/royalvnc.git",
            branch: "main"
        )
    ],
    targets: [
        .target(
            name: "VNCKit",
            dependencies: [
                .product(name: "RoyalVNCKit", package: "royalvnc")
            ],
            path: "Sources/VNCKit",
            swiftSettings: [
                .swiftLanguageMode(.v6),
                .enableUpcomingFeature("ExistentialAny")
            ]
        )
    ]
)
