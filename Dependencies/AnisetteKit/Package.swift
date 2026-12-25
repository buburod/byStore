// swift-tools-version: 6.0
import PackageDescription

// The remote and model product has no edge to a local interpreter, loader or
// native artifact. The separately qualified local adapter is outside this package.
let package = Package(
    name: "ByStoreAnisetteKit",
    platforms: [.iOS(.v15), .macOS(.v14)],
    products: [.library(name: "ByStoreAnisetteRemote", targets: ["ByStoreAnisetteRemote"])],
    dependencies: [.package(path: "../../Packages/ByStoreDomain")],
    targets: [
        .target(
            name: "ByStoreAnisetteRemote",
            dependencies: [.product(name: "ByStoreDomain", package: "ByStoreDomain")]
        )
    ],
    swiftLanguageModes: [.v6]
)
