// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ByStoreWidgetShared",
    platforms: [.iOS(.v15)],
    products: [
        .library(name: "ByStoreWidgetShared", targets: ["ByStoreWidgetShared"])
    ],
    targets: [
        .target(name: "ByStoreWidgetShared", path: "Sources"),
        .testTarget(
            name: "ByStoreWidgetSharedTests",
            dependencies: ["ByStoreWidgetShared"],
            path: "Tests"
        )
    ],
    swiftLanguageModes: [.v6]
)
