// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ByStoreInfrastructure",
    platforms: [.iOS(.v15), .macOS(.v14)],
    products: [
        .library(name: "ByStoreInfrastructure", targets: ["ByStoreInfrastructure"])
    ],
    dependencies: [
        .package(path: "../ByStoreDomain"),
        .package(name: "ByStoreAnisetteKit", path: "../../Dependencies/AnisetteKit"),
        .package(path: "../../Dependencies/ZIPFoundation")
    ],
    targets: [
        .binaryTarget(
            name: "OpenSSLCrypto",
            path: "Vendor/OpenSSL/libcrypto.xcframework"
        ),
        .target(
            name: "OpenSSLShim",
            dependencies: ["OpenSSLCrypto"],
            path: "Sources/OpenSSLShim",
            publicHeadersPath: "include"
        ),
        .target(
            name: "ByStoreInfrastructure",
            dependencies: [
                .product(name: "ByStoreDomain", package: "ByStoreDomain"),
                "OpenSSLShim",
                .product(name: "ByStoreAnisetteRemote", package: "ByStoreAnisetteKit"),
                .product(name: "ZIPFoundation", package: "ZIPFoundation")
            ],
            path: "Sources",
            exclude: ["OpenSSLShim"]
        ),
        .testTarget(
            name: "ByStoreInfrastructureTests",
            dependencies: [
                "ByStoreInfrastructure", "OpenSSLShim",
                .product(name: "ByStoreAnisetteRemote", package: "ByStoreAnisetteKit")
            ],
            path: "Tests",
            resources: [
                .copy("Resources/BSTIDN0009"),
                .copy("Resources/BSTIDN0002")
            ]
        )
    ],
    swiftLanguageModes: [.v6]
)
