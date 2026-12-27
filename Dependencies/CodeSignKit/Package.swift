// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ByStoreSigningPrimitives",
    platforms: [.iOS(.v15), .macOS(.v14)],
    products: [.library(name: "ByStoreSigningPrimitives", targets: ["ByStoreSigningPrimitives"])],
    targets: [
        .target(name: "ByStoreSigningPrimitives", path: "Sources"),
        .testTarget(name: "ByStoreSigningPrimitivesTests", dependencies: ["ByStoreSigningPrimitives"], path: "Tests")
    ],
    swiftLanguageModes: [.v6]
)
