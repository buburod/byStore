import Foundation
import XCTest
import ImageIO
import CoreGraphics
import CryptoKit
@testable import ByStore

final class BSTAPP0038Tests: XCTestCase {
    private var repositoryRoot: URL {
        if let configuredRoot = ProcessInfo.processInfo.environment["BSTAPP0038_TEST_REPOSITORY_ROOT"] {
            return URL(fileURLWithPath: configuredRoot, isDirectory: true)
        }
        return URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private let officialPalette: [String: String] = [
        "BrandCyan": "#1FE6F6",
        "BrandBlue": "#0A7CEA",
        "BrandDarkBlue": "#063D7D",
        "VeryLightGray": "#F2F2F7",
        "LightGray": "#E6E6E6",
        "Gray": "#9A9A9A",
        "DarkGray": "#1D1D1D"
    ]

    func testAppAssetCatalogContainsOnlyTheDeclaredFirstPartyAssets() throws {
        let catalog = repositoryRoot.appendingPathComponent("Apps/ByStore/Resources/Assets.xcassets")
        let children = try FileManager.default.contentsOfDirectory(atPath: catalog.path).sorted()
        let expectedChildren = Set([
            "AccentColor.colorset", "Primary.colorset", "AppIcon.appiconset", "AppIconGrayscale.appiconset", "Contents.json",
            "BrandCyan.colorset", "BrandBlue.colorset", "BrandDarkBlue.colorset",
            "VeryLightGray.colorset", "LightGray.colorset", "Gray.colorset", "DarkGray.colorset"
        ])
        XCTAssertEqual(Set(children), expectedChildren)

        let iconSet = catalog.appendingPathComponent("AppIcon.appiconset")
        let iconContents = try json(at: iconSet.appendingPathComponent("Contents.json"))
        let imageEntries = try XCTUnwrap(iconContents["images"] as? [[String: Any]])
        XCTAssertEqual(imageEntries.count, 1)
        XCTAssertEqual(imageEntries[0]["filename"] as? String, "byStore-app-icon-1024.png")
        XCTAssertEqual(imageEntries[0]["idiom"] as? String, "universal")
        XCTAssertEqual(imageEntries[0]["platform"] as? String, "ios")

        let imageURL = iconSet.appendingPathComponent("byStore-app-icon-1024.png")
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(imageURL as CFURL, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(image.width, 1024)
        XCTAssertEqual(image.height, 1024)
        let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        XCTAssertNotEqual(properties[kCGImagePropertyHasAlpha] as? Bool, true)
        XCTAssertTrue([CGImageAlphaInfo.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo))
        let pngData = try Data(contentsOf: imageURL)
        XCTAssertEqual(pngData[pngData.index(pngData.startIndex, offsetBy: 25)], 2, "The App Store icon resource must be an RGB PNG without an alpha channel.")
        XCTAssertEqual(try sha256(at: imageURL), "73aa2c6fb9bc66146f9bf88478323e4552e33aa034a398d44246a21e13b8c3e7")

        let grayscale = catalog.appendingPathComponent("AppIconGrayscale.appiconset")
        let alternate = try json(at: grayscale.appendingPathComponent("Contents.json"))
        XCTAssertEqual(alternate["images"] as? [[String: String]], [[
            "filename": "byStore-grayscale-1024.png", "idiom": "universal", "platform": "ios", "size": "1024x1024"
        ]])
        XCTAssertEqual(try sha256(at: grayscale.appendingPathComponent("byStore-grayscale-1024.png")),
                       "899bff6d2c96ca98c39cb60a4fb70941a567595ecebb7884a42d4025d0f636f5")

        let primary = catalog.appendingPathComponent("Primary.colorset/Contents.json")
        let accent = catalog.appendingPathComponent("AccentColor.colorset/Contents.json")
        XCTAssertEqual(try Data(contentsOf: primary), try Data(contentsOf: accent))
    }

    func testAccentColorIsAnExplicitOpaqueSRGBColor() throws {
        let colorset = repositoryRoot.appendingPathComponent(
            "Apps/ByStore/Resources/Assets.xcassets/AccentColor.colorset/Contents.json"
        )
        let contents = try json(at: colorset)
        let colors = try XCTUnwrap(contents["colors"] as? [[String: Any]])
        XCTAssertEqual(colors.count, 1)
        let color = try XCTUnwrap(colors[0]["color"] as? [String: Any])
        XCTAssertEqual(color["color-space"] as? String, "srgb")
        let components = try XCTUnwrap(color["components"] as? [String: String])
        XCTAssertEqual(components, ["red": "0.039216", "green": "0.486275", "blue": "0.917647", "alpha": "1.000000"])
    }

    func testEveryApprovedNamedColorIsAnOpaqueExactSRGBAsset() throws {
        let catalog = repositoryRoot.appendingPathComponent("Apps/ByStore/Resources/Assets.xcassets")
        for name in officialPalette.keys.sorted() {
            let hex = try XCTUnwrap(officialPalette[name])
            let contents = try json(at: catalog.appendingPathComponent("\(name).colorset/Contents.json"))
            let colors = try XCTUnwrap(contents["colors"] as? [[String: Any]])
            XCTAssertEqual(colors.count, 1, name)
            XCTAssertEqual(colors[0]["idiom"] as? String, "universal", name)
            let color = try XCTUnwrap(colors[0]["color"] as? [String: Any])
            XCTAssertEqual(color["color-space"] as? String, "srgb", name)
            let components = try XCTUnwrap(color["components"] as? [String: String])
            XCTAssertEqual(components["alpha"], "1.000000", name)
            let expected = try sRGBComponents(for: hex)
            for component in ["red", "green", "blue"] {
                let actual = try XCTUnwrap(components[component].flatMap(Double.init), name)
                let expectedComponent = try XCTUnwrap(expected[component], "Missing expected component \(component).")
                XCTAssertEqual(actual, expectedComponent, accuracy: 0.000001, "\(name).\(component)")
            }
        }

        let catalogAccent = try json(at: catalog.appendingPathComponent("AccentColor.colorset/Contents.json"))
        let accent = try XCTUnwrap(catalogAccent["colors"] as? [[String: Any]])
        let color = try XCTUnwrap(accent[0]["color"] as? [String: Any])
        let components = try XCTUnwrap(color["components"] as? [String: String])
        XCTAssertEqual(components, try sRGBComponents(for: "#0A7CEA").mapValues { String(format: "%.6f", $0) }
            .merging(["alpha": "1.000000"], uniquingKeysWith: { current, _ in current }))
    }

    func testOfficialIconUsesTheSuppliedPixelsAndPreservesWhiteBorder() throws {
        let sourceURL = repositoryRoot.appendingPathComponent(
            "Apps/ByStore/Resources/ArtworkSource/byStore-official-icon.png"
        )
        let productionURL = repositoryRoot.appendingPathComponent(
            "Apps/ByStore/Resources/Assets.xcassets/AppIcon.appiconset/byStore-app-icon-1024.png"
        )
        XCTAssertEqual(try sha256(at: sourceURL), "4942c807a442eafaf80583a8596e1acd9ffbcf8e2e03dd807145e0de02d8b49e")
        XCTAssertEqual(try sha256(at: productionURL), "73aa2c6fb9bc66146f9bf88478323e4552e33aa034a398d44246a21e13b8c3e7")

        let source = try decodedRGBA(at: sourceURL)
        let production = try decodedRGBA(at: productionURL)
        XCTAssertEqual(source.width, 1024)
        XCTAssertEqual(source.height, 1024)
        XCTAssertEqual(production.width, source.width)
        XCTAssertEqual(production.height, source.height)
        XCTAssertEqual(source.pixels, production.pixels, "The technical alpha-channel conversion must preserve every decoded visible pixel.")

        let width = source.width
        let height = source.height
        let isWhite = { (x: Int, y: Int) -> Bool in
            let offset = (y * width + x) * 4
            return source.pixels[offset] == 255
                && source.pixels[offset + 1] == 255
                && source.pixels[offset + 2] == 255
                && source.pixels[offset + 3] == 255
        }
        XCTAssertTrue((0..<width).allSatisfy { isWhite($0, 0) && isWhite($0, height - 1) })
        XCTAssertTrue((0..<height).allSatisfy { isWhite(0, $0) && isWhite(width - 1, $0) })
        XCTAssertTrue(stride(from: 3, to: source.pixels.count, by: 4).allSatisfy { source.pixels[$0] == 255 })
    }

    func testOfficialResourceProvenanceIsRecordedWithoutOverstatingRights() throws {
        let architecture = try String(contentsOf: repositoryRoot.appendingPathComponent("docs/ARCHITECTURE.md"), encoding: .utf8)
        XCTAssertTrue(architecture.contains("byStore-official-icon.png"))
        XCTAssertTrue(architecture.contains("4942c807a442eafaf80583a8596e1acd9ffbcf8e2e03dd807145e0de02d8b49e"))
        XCTAssertTrue(architecture.contains("73aa2c6fb9bc66146f9bf88478323e4552e33aa034a398d44246a21e13b8c3e7"))
        XCTAssertTrue(architecture.localizedCaseInsensitiveContains("product owner supplied"))
        XCTAssertTrue(architecture.localizedCaseInsensitiveContains("authorized for byStore implementation"))
        XCTAssertTrue(architecture.localizedCaseInsensitiveContains("distribution qualification remains separate"))

        let artworkSource = repositoryRoot.appendingPathComponent("Apps/ByStore/Resources/ArtworkSource")
        XCTAssertFalse(FileManager.default.fileExists(atPath: artworkSource.appendingPathComponent("ByStoreIconGenerator.swift").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: artworkSource.appendingPathComponent("byStore-app-icon-source.png").path))
    }

    func testProcessedAppIdentityResolvesWithoutGrantingSigningOrChannelAuthority() throws {
        let info = try processedApplicationInfo()
        let product = try BuildVariantsAndEntitlements.resolve(infoDictionary: info)
        XCTAssertEqual(product.productRole, .application)
        XCTAssertEqual(product.bundleIdentifier, "com.example.bystore.local")
        XCTAssertTrue([.debug, .release].contains(product.variant))
        XCTAssertEqual(product.distributionChannel, .unselected)
        XCTAssertEqual(product.declaredEntitlementKeys, [])
        XCTAssertEqual(product.signedGrantStatus, .notEstablished)
    }

    func testAllThreeProductRolesAndVariantsRemainTypedAndDisjoint() throws {
        let identities: [(BuildVariantsAndEntitlements.ProductRole, String)] = [
            (.application, "com.example.bystore.local"),
            (.backupHelper, "com.example.bystore.local.helper"),
            (.widget, "com.example.bystore.local.widgets")
        ]
        XCTAssertEqual(Set(identities.map { $0.1 }).count, identities.count)

        for (role, bundleID) in identities {
            XCTAssertEqual(role.bundleIdentifier, bundleID)
            for variant in [BuildVariantsAndEntitlements.Variant.debug, .release] {
                let product = try BuildVariantsAndEntitlements.resolve(infoDictionary: [
                    "ByStoreProductRole": role.rawValue,
                    "CFBundleIdentifier": bundleID,
                    "ByStoreBuildVariant": variant.rawValue
                ])
                XCTAssertEqual(product.productRole, role)
                XCTAssertEqual(product.bundleIdentifier, bundleID)
                XCTAssertEqual(product.variant, variant)
                XCTAssertEqual(product.signedGrantStatus, .notEstablished)
            }
        }
    }

    func testProductRoleCannotBePairedWithAnotherTargetIdentity() {
        let identities: [(BuildVariantsAndEntitlements.ProductRole, String)] = [
            (.application, "com.example.bystore.local.helper"),
            (.backupHelper, "com.example.bystore.local.widgets"),
            (.widget, "com.example.bystore.local")
        ]

        for (role, bundleIdentifier) in identities {
            XCTAssertThrowsError(try BuildVariantsAndEntitlements.resolve(infoDictionary: [
                "ByStoreProductRole": role.rawValue,
                "CFBundleIdentifier": bundleIdentifier,
                "ByStoreBuildVariant": "debug"
            ])) { error in
                XCTAssertEqual(
                    error as? BuildVariantsAndEntitlements.ValidationError,
                    .bundleIdentifierDoesNotMatchProductRole
                )
                XCTAssertFalse(String(describing: error).contains(bundleIdentifier))
                XCTAssertFalse(String(reflecting: error).contains(bundleIdentifier))
            }
        }
    }

    func testProductResolverRejectsMissingAndMalformedIdentityInputs() {
        XCTAssertThrowsError(try BuildVariantsAndEntitlements.resolve(infoDictionary: [:])) {
            XCTAssertEqual($0 as? BuildVariantsAndEntitlements.ValidationError, .missingProductRole)
        }
        XCTAssertThrowsError(try BuildVariantsAndEntitlements.resolve(infoDictionary: [
            "ByStoreProductRole": "unknown-private-role",
            "CFBundleIdentifier": "com.example.local",
            "ByStoreBuildVariant": "debug"
        ])) {
            XCTAssertEqual($0 as? BuildVariantsAndEntitlements.ValidationError, .invalidProductRole)
        }

        for invalid in ["", "single", "com..private", "com.example/private", "com.éxample.app"] {
            XCTAssertThrowsError(try BuildVariantsAndEntitlements.resolve(infoDictionary: [
                "ByStoreProductRole": "application",
                "CFBundleIdentifier": invalid,
                "ByStoreBuildVariant": "debug"
            ])) { error in
                XCTAssertEqual(error as? BuildVariantsAndEntitlements.ValidationError, .invalidBundleIdentifier)
            }
        }
    }

    func testUnknownChannelAndEntitlementDeclarationsFailClosedAndStayRedacted() {
        let info: [String: Any] = [
            "ByStoreProductRole": "application",
            "CFBundleIdentifier": "com.example.bystore.local",
            "ByStoreBuildVariant": "debug"
        ]
        let privateSentinel = "private-channel-sentinel-7d9e"

        XCTAssertThrowsError(try BuildVariantsAndEntitlements.resolve(
            infoDictionary: info,
            channelInput: privateSentinel
        )) { error in
            XCTAssertEqual(error as? BuildVariantsAndEntitlements.ValidationError, .unsupportedChannel)
            XCTAssertFalse(String(describing: error).contains(privateSentinel))
            XCTAssertFalse(String(reflecting: error).contains(privateSentinel))
        }
        XCTAssertThrowsError(try BuildVariantsAndEntitlements.resolve(
            infoDictionary: info,
            entitlementKeys: ["group.private-sentinel-7d9e"]
        )) { error in
            XCTAssertEqual(
                error as? BuildVariantsAndEntitlements.ValidationError,
                .unauthorizedEntitlementDeclaration
            )
            XCTAssertFalse(String(describing: error).contains("private-sentinel-7d9e"))
            XCTAssertFalse(String(reflecting: error).contains("private-sentinel-7d9e"))
        }
    }

    func testChannelMustBeAbsentOrEmptyUntilAChannelDecisionExists() throws {
        let base: [String: Any] = [
            "ByStoreProductRole": "application",
            "CFBundleIdentifier": "com.example.bystore.local",
            "ByStoreBuildVariant": "release"
        ]
        XCTAssertEqual(
            try BuildVariantsAndEntitlements.resolve(infoDictionary: base, channelInput: "").distributionChannel,
            .unselected
        )
        XCTAssertThrowsError(try BuildVariantsAndEntitlements.resolve(
            infoDictionary: base.merging(["ByStoreBuildChannel": "future-private-channel"], uniquingKeysWith: { _, new in new })
        )) { error in
            XCTAssertEqual(error as? BuildVariantsAndEntitlements.ValidationError, .unsupportedChannel)
            XCTAssertFalse(String(reflecting: error).contains("future-private-channel"))
        }
        XCTAssertThrowsError(try BuildVariantsAndEntitlements.resolve(
            infoDictionary: base.merging(["ByStoreBuildChannel": 42], uniquingKeysWith: { _, new in new })
        )) { error in
            XCTAssertEqual(error as? BuildVariantsAndEntitlements.ValidationError, .invalidChannelInput)
        }
    }

    func testEmptyEntitlementTemplatesDoNotInventSharedNamespaces() throws {
        let paths = [
            "Apps/ByStore/Configuration/ByStore.entitlements",
            "Extensions/ByStoreWidgets/Resources/ByStoreWidgets.entitlements"
        ]
        for path in paths {
            let url = repositoryRoot.appendingPathComponent(path)
            let data = try Data(contentsOf: url)
            let value = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
            let dictionary = try XCTUnwrap(value as? [String: Any])
            XCTAssertTrue(dictionary.isEmpty, "No unapproved app group, keychain group or capability may be declared.")
        }

        let widgetConfig = try String(contentsOf: repositoryRoot.appendingPathComponent(
            "Configuration/Targets/ByStoreWidgets.xcconfig"
        ), encoding: .utf8)
        XCTAssertTrue(widgetConfig.contains("ByStoreWidgets.entitlements"))
        XCTAssertFalse(widgetConfig.contains("group."))
    }

    func testHelperUsesItsOwnVariantPlistWithoutEntitlements() throws {
        let helperInfo = repositoryRoot.appendingPathComponent(
            "Apps/ByStoreBackupHelper/Configuration/Info.plist"
        )
        let data = try Data(contentsOf: helperInfo)
        let value = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        let info = try XCTUnwrap(value as? [String: Any])
        XCTAssertEqual(info["ByStoreProductRole"] as? String, "backup-helper")
        XCTAssertEqual(info["ByStoreBuildVariant"] as? String, "$(BYSTORE_VARIANT)")
        XCTAssertEqual(info["CFBundleIdentifier"] as? String, "$(PRODUCT_BUNDLE_IDENTIFIER)")

        let helperConfig = try String(contentsOf: repositoryRoot.appendingPathComponent(
            "Configuration/Targets/ByStoreBackupHelper.xcconfig"
        ), encoding: .utf8)
        XCTAssertTrue(helperConfig.contains("GENERATE_INFOPLIST_FILE = NO"))
        XCTAssertTrue(helperConfig.contains("Apps/ByStoreBackupHelper/Configuration/Info.plist"))
        XCTAssertFalse(helperConfig.contains("CODE_SIGN_ENTITLEMENTS"))
    }

    func testEachProductUsesItsOwnIdentityAndInfoPlistRole() throws {
        let products: [(BuildVariantsAndEntitlements.ProductRole, String, String, String)] = [
            (.application, "com.example.bystore.local", "Configuration/Targets/ByStore.xcconfig", "Apps/ByStore/Configuration/Info.plist"),
            (.backupHelper, "com.example.bystore.local.helper", "Configuration/Targets/ByStoreBackupHelper.xcconfig", "Apps/ByStoreBackupHelper/Configuration/Info.plist"),
            (.widget, "com.example.bystore.local.widgets", "Configuration/Targets/ByStoreWidgets.xcconfig", "Extensions/ByStoreWidgets/Resources/Info.plist")
        ]

        XCTAssertEqual(Set(products.map { $0.1 }).count, products.count)
        for (role, bundleIdentifier, configPath, infoPath) in products {
            let config = try String(contentsOf: repositoryRoot.appendingPathComponent(configPath), encoding: .utf8)
            XCTAssertTrue(config.contains("PRODUCT_BUNDLE_IDENTIFIER = \(bundleIdentifier)"))
            XCTAssertTrue(config.contains("INFOPLIST_FILE"))

            let info = try propertyList(at: repositoryRoot.appendingPathComponent(infoPath))
            XCTAssertEqual(info["ByStoreProductRole"] as? String, role.rawValue)
            XCTAssertEqual(info["ByStoreBuildVariant"] as? String, "$(BYSTORE_VARIANT)")
            XCTAssertEqual(info["CFBundleIdentifier"] as? String, "$(PRODUCT_BUNDLE_IDENTIFIER)")
        }

        let appInfo = try propertyList(at: repositoryRoot.appendingPathComponent(products[0].3))
        let helperInfo = try propertyList(at: repositoryRoot.appendingPathComponent(products[1].3))
        let widgetInfo = try propertyList(at: repositoryRoot.appendingPathComponent(products[2].3))
        XCTAssertEqual(appInfo["ByStorePrivateStoreWriter"] as? Bool, true)
        XCTAssertNil(helperInfo["ByStorePrivateStoreWriter"])
        XCTAssertNil(widgetInfo["ByStorePrivateStoreWriter"])
        let extensionInfo = try XCTUnwrap(widgetInfo["NSExtension"] as? [String: Any])
        XCTAssertEqual(extensionInfo["NSExtensionPointIdentifier"] as? String, "com.apple.widgetkit-extension")
    }

    func testVariantAndChannelConfigurationIsExplicitAndHasNoFallback() throws {
        let debug = try String(contentsOf: repositoryRoot.appendingPathComponent("Configuration/Variants/Debug.xcconfig"), encoding: .utf8)
        let release = try String(contentsOf: repositoryRoot.appendingPathComponent("Configuration/Variants/Release.xcconfig"), encoding: .utf8)
        let channels = try String(contentsOf: repositoryRoot.appendingPathComponent("Configuration/Variants/Channels.xcconfig"), encoding: .utf8)
        XCTAssertTrue(debug.contains("BYSTORE_VARIANT = debug"))
        XCTAssertTrue(release.contains("BYSTORE_VARIANT = release"))
        XCTAssertTrue(debug.contains("Channels.xcconfig"))
        XCTAssertTrue(release.contains("Channels.xcconfig"))
        XCTAssertFalse(channels.contains("BYSTORE_CHANNEL ="))
    }

    func testOnlyApplicationTargetOwnsAssetCatalogAndVariantResolver() throws {
        let project = try String(contentsOf: repositoryRoot.appendingPathComponent(
            "ByStore.xcodeproj/project.pbxproj"
        ), encoding: .utf8)
        XCTAssertTrue(project.contains("Assets.xcassets in Resources"))
        XCTAssertTrue(project.contains("BuildVariantsAndEntitlements.swift in Sources"))
        XCTAssertTrue(project.contains("BSTAPP0038Tests.swift in Sources"))
        let appConfig = try String(contentsOf: repositoryRoot.appendingPathComponent(
            "Configuration/Targets/ByStore.xcconfig"
        ), encoding: .utf8)
        XCTAssertTrue(appConfig.contains("ASSETCATALOG_COMPILER_APPICON_NAME = AppIcon"))
        XCTAssertTrue(appConfig.components(separatedBy: .newlines)
            .contains("ASSETCATALOG_COMPILER_ALTERNATE_APPICON_NAMES = AppIconGrayscale"))
        XCTAssertTrue(appConfig.contains("ASSETCATALOG_COMPILER_GLOBAL_ACCENT_COLOR_NAME = AccentColor"))
        let helperConfig = try String(contentsOf: repositoryRoot.appendingPathComponent(
            "Configuration/Targets/ByStoreBackupHelper.xcconfig"
        ), encoding: .utf8)
        let widgetConfig = try String(contentsOf: repositoryRoot.appendingPathComponent(
            "Configuration/Targets/ByStoreWidgets.xcconfig"
        ), encoding: .utf8)
        for config in [helperConfig, widgetConfig] {
            XCTAssertFalse(config.contains("ASSETCATALOG_COMPILER_APPICON_NAME"))
            XCTAssertFalse(config.contains("ASSETCATALOG_COMPILER_ALTERNATE_APPICON_NAMES"))
            XCTAssertFalse(config.contains("ASSETCATALOG_COMPILER_GLOBAL_ACCENT_COLOR_NAME"))
        }
        XCTAssertFalse(project.contains("ASSETCATALOG_COMPILER_APPICON_NAME = AppIcon"))
        XCTAssertFalse(project.contains("ASSETCATALOG_COMPILER_GLOBAL_ACCENT_COLOR_NAME = AccentColor"))
        XCTAssertTrue(project.contains("ByStore.entitlements"))
        XCTAssertTrue(project.contains("ByStoreWidgets.entitlements"))
        XCTAssertFalse(project.contains("ByStoreBackupHelper.entitlements"))
    }

    func testArtworkSourceIsKeptOutsideThePackagedCatalog() throws {
        let artwork = repositoryRoot.appendingPathComponent(
            "Apps/ByStore/Resources/ArtworkSource/byStore-official-icon.png"
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: artwork.path))
        XCTAssertEqual(try sha256(at: artwork), "4942c807a442eafaf80583a8596e1acd9ffbcf8e2e03dd807145e0de02d8b49e")
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(artwork as CFURL, nil))
        let sourceImage = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(sourceImage.width, 1024)
        XCTAssertEqual(sourceImage.height, 1024)
        let catalog = repositoryRoot.appendingPathComponent("Apps/ByStore/Resources/Assets.xcassets")
        let children = try FileManager.default.contentsOfDirectory(atPath: catalog.path)
        XCTAssertFalse(children.contains("ArtworkSource"))
        XCTAssertFalse(children.contains(where: { $0.hasSuffix(".ipa") }))
        XCTAssertFalse(FileManager.default.fileExists(atPath: repositoryRoot.appendingPathComponent(
            "Apps/ByStoreBackupHelper/Resources/Assets.xcassets"
        ).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: repositoryRoot.appendingPathComponent(
            "Extensions/ByStoreWidgets/Resources/Assets.xcassets"
        ).path))
    }

    private func json(at url: URL) throws -> [String: Any] {
        let data = try Data(contentsOf: url)
        let value = try JSONSerialization.jsonObject(with: data)
        return try XCTUnwrap(value as? [String: Any])
    }

    private func propertyList(at url: URL) throws -> [String: Any] {
        let data = try Data(contentsOf: url)
        let value = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        return try XCTUnwrap(value as? [String: Any])
    }

    private func sha256(at url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func processedApplicationInfo() throws -> [String: Any] {
        if let infoPath = ProcessInfo.processInfo.environment["BSTAPP0038_TEST_APP_INFO_PLIST"] {
            return try propertyList(at: URL(fileURLWithPath: infoPath))
        }
        return try XCTUnwrap(Bundle.main.infoDictionary)
    }

    private func sRGBComponents(for hex: String) throws -> [String: Double] {
        let value = String(hex.dropFirst())
        guard value.count == 6, let rgb = UInt32(value, radix: 16) else {
            throw NSError(domain: "BSTAPP0038Tests", code: 1)
        }
        return [
            "red": Double((rgb >> 16) & 0xFF) / 255,
            "green": Double((rgb >> 8) & 0xFF) / 255,
            "blue": Double(rgb & 0xFF) / 255
        ]
    }

    private func decodedRGBA(at url: URL) throws -> (width: Int, height: Int, pixels: [UInt8]) {
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        var pixels = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let colorSpace = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        let rendered = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress,
                width: image.width,
                height: image.height,
                bitsPerComponent: 8,
                bytesPerRow: image.width * 4,
                space: colorSpace,
                bitmapInfo: bitmapInfo
            ) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return true
        }
        XCTAssertTrue(rendered, "The image must decode into the supported sRGB comparison format.")
        return (image.width, image.height, pixels)
    }
}
