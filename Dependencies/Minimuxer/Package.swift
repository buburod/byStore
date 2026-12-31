// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ByStoreMinimuxer",
    platforms: [.iOS(.v15)],
    products: [.library(name: "MinimuxerIDevice", targets: ["MinimuxerIDevice"])],
    targets: [
        .binaryTarget(name: "RepairedIDevice", path: "RepairedIDevice.xcframework"),
        .target(
            name: "MinimuxerIDevice",
            dependencies: ["RepairedIDevice"],
            publicHeadersPath: "include",
            linkerSettings: [.linkedLibrary("iconv")]
        ),
    ],
    cLanguageStandard: .c11
)
