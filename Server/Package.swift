// swift-tools-version: 6.0
// memusic: the meMusic Server daemon (`memusic serve`) and its command line, in one binary.
import PackageDescription

let package = Package(
    name: "memusic",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "memusic", targets: ["memusic"])],
    dependencies: [
        .package(path: "../Packages/MeMusicCore"),
        .package(url: "https://github.com/hummingbird-project/hummingbird.git", from: "2.29.0"),
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.8.2"),
    ],
    targets: [
        .target(name: "MemusicServer", dependencies: [
            .product(name: "MeMusicCore", package: "MeMusicCore"),
            .product(name: "Hummingbird", package: "hummingbird"),
        ]),
        // Source plugins: each its own module, so the server core never depends on any of them.
        .target(name: "MemusicSoulseek", dependencies: [
            "MemusicServer",
            .product(name: "MeMusicCore", package: "MeMusicCore"),
            .product(name: "SoulseekKit", package: "MeMusicCore"),
        ]),
        .executableTarget(name: "memusic", dependencies: [
            "MemusicServer",
            "MemusicSoulseek",
            .product(name: "MeMusicCore", package: "MeMusicCore"),
            .product(name: "SoulseekKit", package: "MeMusicCore"),
            .product(name: "ArgumentParser", package: "swift-argument-parser"),
        ]),
        .testTarget(name: "MemusicServerTests", dependencies: ["MemusicServer"]),
    ]
)
