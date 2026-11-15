// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "VirtualEchoBike",
    platforms: [
        .iOS(.v17), .tvOS(.v17), .watchOS(.v10), .macOS(.v13),
    ],
    products: [
        .library(name: "VirtualEchoBike", targets: ["VirtualEchoBike"]),
    ],
    targets: [
        .target(name: "VirtualEchoBike"),
        .testTarget(name: "VirtualEchoBikeTests", dependencies: ["VirtualEchoBike"]),
    ]
)
