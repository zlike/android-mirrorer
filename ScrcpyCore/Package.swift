// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "ScrcpyCore",
    platforms: [.macOS(.v13)],
    products: [.library(name: "ScrcpyCore", targets: ["ScrcpyCore"])],
    targets: [
        .target(name: "ScrcpyCore"),
        .testTarget(name: "ScrcpyCoreTests", dependencies: ["ScrcpyCore"])
    ]
)
