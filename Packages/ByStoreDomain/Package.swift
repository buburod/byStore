// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ByStoreDomain",
    platforms: [.iOS(.v15)],
    products: [
        .library(name: "ByStoreDomain", targets: ["ByStoreDomain"])
    ],
    targets: [
        .target(name: "ByStoreDomain", path: "Sources"),
        .testTarget(
            name: "ByStoreDomainTests",
            dependencies: ["ByStoreDomain"],
            path: "Tests"
        )
    ],
    swiftLanguageModes: [.v6]
)
