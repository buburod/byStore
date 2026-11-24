// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ByStorePersistenceIntegrationTests",
    platforms: [.iOS(.v15), .macOS(.v13)],
    dependencies: [
        .package(path: "../ByStoreDomain"),
        .package(path: "../ByStoreInfrastructure"),
        .package(path: "../ByStoreWorkflows")
    ],
    targets: [
        .testTarget(
            name: "ByStorePersistenceIntegrationTests",
            dependencies: [
                .product(name: "ByStoreDomain", package: "ByStoreDomain"),
                .product(name: "ByStoreInfrastructure", package: "ByStoreInfrastructure"),
                .product(name: "ByStoreWorkflows", package: "ByStoreWorkflows")
            ],
            path: "Tests"
        )
    ]
)
