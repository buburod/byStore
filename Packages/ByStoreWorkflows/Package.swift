// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ByStoreWorkflows",
    platforms: [.iOS(.v15)],
    products: [
        .library(name: "ByStoreWorkflows", targets: ["ByStoreWorkflows"])
    ],
    dependencies: [
        .package(path: "../ByStoreDomain"),
        .package(path: "../../Dependencies/SemanticVersion")
    ],
    targets: [
        .target(
            name: "ByStoreWorkflows",
            dependencies: [
                .product(name: "ByStoreDomain", package: "ByStoreDomain"),
                .product(name: "SemanticVersion", package: "SemanticVersion")
            ],
            path: "Sources"
        ),
        .testTarget(
            name: "ByStoreWorkflowsTests",
            dependencies: [
                "ByStoreWorkflows",
                .product(name: "ByStoreDomain", package: "ByStoreDomain")
            ],
            path: "Tests"
        )
    ],
    swiftLanguageModes: [.v6]
)
