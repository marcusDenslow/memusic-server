// swift-tools-version: 6.0
// The logic shared by the iPhone app, the Mac Helper and memusic-server. Nothing specific to any source. No AppKit,
// UIKit or SwiftUI here: the server has to build on Linux. Apple-only speedups (Accelerate, AVFoundation) sit behind
// `#if canImport` with a protocol in front, so Linux can plug in its own.
import PackageDescription

let package = Package(
    name: "MeMusicCore",
    platforms: [.macOS(.v14), .iOS(.v18)],
    products: [
        .library(name: "MeMusicCore", targets: ["MeMusicCore"]),
    ],
    targets: [
        .target(name: "MeMusicCore"),
        .testTarget(name: "MeMusicCoreTests", dependencies: ["MeMusicCore"]),
    ]
)
