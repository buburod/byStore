// swift-tools-version: 6.0
// DEP-014 · https://github.com/weichsel/ZIPFoundation.git 0.9.21 @ e7048f0569f0ba37df26f8357f560b9d25e9a284
// Unmodified Apple sources. The local manifest packages the MIT notice and upstream privacy manifest.
import PackageDescription

let package = Package(
    name: "ZIPFoundation",
    platforms: [.iOS(.v15), .macOS(.v14)],
    products: [.library(name: "ZIPFoundation", targets: ["ZIPFoundation"])],
    targets: [
        .target(
            name: "ZIPFoundation",
            path: ".",
            resources: [.copy("LICENSE"), .copy("Sources/ZIPFoundation/Resources/PrivacyInfo.xcprivacy")]
        )
    ],
    swiftLanguageModes: [.v5]
)
