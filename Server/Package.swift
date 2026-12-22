// swift-tools-version: 6.0
// memusic: the meMusic Server daemon (`memusic serve`) and its command line, in one binary. Source-agnostic: the only
// source built in is a music folder; every other source is a plugin, a program of its own that speaks the plugin
// protocol (MemusicPluginKit) and usually runs in its own container. See Plugins/ in the repository for examples.
import PackageDescription

let package = Package(
    name: "memusic",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "memusic", targets: ["memusic"]),
        // What a source plugin builds against: the Source protocol, the plugin protocol and PluginHost.
        .library(name: "MemusicPluginKit", targets: ["MemusicPluginKit"]),
    ],
    dependencies: [
        .package(path: "../Packages/MeMusicCore"),
        .package(url: "https://github.com/hummingbird-project/hummingbird.git", from: "2.29.0"),
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.8.2"),
    ],
    targets: [
        .target(name: "MemusicPluginKit", dependencies: [
            .product(name: "MeMusicCore", package: "MeMusicCore"),
            .product(name: "Hummingbird", package: "hummingbird"),
        ]),
        .target(name: "MemusicServer", dependencies: [
            "MemusicPluginKit",
            .product(name: "MeMusicCore", package: "MeMusicCore"),
            .product(name: "Hummingbird", package: "hummingbird"),
        ]),
        .executableTarget(name: "memusic", dependencies: [
            "MemusicServer",
            .product(name: "MeMusicCore", package: "MeMusicCore"),
            .product(name: "ArgumentParser", package: "swift-argument-parser"),
        ]),
        .testTarget(name: "MemusicServerTests", dependencies: [
            "MemusicServer", "MemusicPluginKit",
            .product(name: "Hummingbird", package: "hummingbird"),
            .product(name: "HummingbirdTesting", package: "hummingbird"),
        ]),
    ]
)
