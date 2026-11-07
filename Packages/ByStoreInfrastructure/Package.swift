// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ByStoreInfrastructure",
    platforms: [.iOS(.v15)],
    products: [
        .library(name: "ByStoreInfrastructure", targets: ["ByStoreInfrastructure"])
    ],
    dependencies: [
        .package(path: "../ByStoreDomain")
    ],
    targets: [
        .target(
            name: "ByStoreInfrastructure",
            dependencies: [
                .product(name: "ByStoreDomain", package: "ByStoreDomain")
            ],
            path: "Sources"
        ),
        .testTarget(
            name: "ByStoreInfrastructureTests",
            dependencies: ["ByStoreInfrastructure"],
            path: "Tests"
        )
    ],
    swiftLanguageModes: [.v6]
)
