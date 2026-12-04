// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AndroidMirrorer",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "AndroidMirrorerApp", targets: ["AndroidMirrorerApp"])
    ],
    dependencies: [
        .package(path: "Packages/ADBKit"),
        .package(path: "InputMapper"),
        .package(path: "MediaPipeline"),
        .package(path: "ScrcpyCore")
    ],
    targets: [
        .executableTarget(name: "AndroidMirrorerApp", dependencies: [
            .product(name: "ADBKit", package: "ADBKit"),
            .product(name: "InputMapper", package: "InputMapper"),
            .product(name: "MediaPipeline", package: "MediaPipeline"),
            .product(name: "ScrcpyCore", package: "ScrcpyCore")
        ]),
        .testTarget(name: "AndroidMirrorerAppTests", dependencies: [
            "AndroidMirrorerApp",
            .product(name: "ADBKit", package: "ADBKit"),
            .product(name: "InputMapper", package: "InputMapper"),
            .product(name: "MediaPipeline", package: "MediaPipeline"),
            .product(name: "ScrcpyCore", package: "ScrcpyCore")
        ])
    ]
)
