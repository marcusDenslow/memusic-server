// swift-tools-version: 6.0
// The logic shared by the iPhone app, the Mac Helper and (from milestone 2) memusic-server. No AppKit, UIKit or
// SwiftUI here: the server has to build on Linux. Apple-only speedups (Accelerate, AVFoundation) sit behind
// `#if canImport` with a protocol in front, so Linux can plug in its own.
import PackageDescription

let package = Package(
    name: "MeMusicCore",
    platforms: [.macOS(.v14), .iOS(.v18)],
    products: [
        .library(name: "MeMusicCore", targets: ["MeMusicCore"]),
        // Soulseek specifics (slskd's API and result shapes, ranking its results). A separate library so the iPhone
        // app, which only needs the core, contains none of it; the server's Soulseek plugin and the Mac Helper use it.
        .library(name: "SoulseekKit", targets: ["SoulseekKit"]),
    ],
    targets: [
        .target(name: "MeMusicCore"),
        .target(name: "SoulseekKit", dependencies: ["MeMusicCore"]),
        .testTarget(name: "MeMusicCoreTests", dependencies: ["MeMusicCore", "SoulseekKit"]),
    ]
)
