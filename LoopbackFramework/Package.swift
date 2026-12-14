// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "StikLoopback",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [.library(name: "StikLoopback", targets: ["StikLoopback"])],
    targets: [
        .binaryTarget(name: "StikLoopbackCore", path: "Artifacts/StikLoopbackCore.xcframework"),
        .target(name: "StikLoopback", dependencies: ["StikLoopbackCore"], path: "Sources/LoopbackServer")
    ]
)
