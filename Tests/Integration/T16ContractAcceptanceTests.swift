import Foundation
import XCTest
@testable import ByStore

final class T16ContractAcceptanceTests: XCTestCase {
    private let products: [(BuildVariantsAndEntitlements.ProductRole, String)] = [
        (.application, "com.example.bystore.local"),
        (.backupHelper, "com.example.bystore.local.helper"),
        (.widget, "com.example.bystore.local.widgets")
    ]

    func testEveryUnsignedRoleAndVariantRequiresItsOwnNamespace() throws {
        for (role, identifier) in products {
            for variant in ["debug", "release"] {
                let info = productInfo(role: role, identifier: identifier, variant: variant)
                let actual = try BuildVariantsAndEntitlements.resolve(infoDictionary: info)
                XCTAssertEqual(actual.productRole, role)
                XCTAssertEqual(actual.bundleIdentifier, identifier)
                XCTAssertEqual(actual.variant.rawValue, variant)
                XCTAssertEqual(actual.declaredEntitlementKeys, [])
                XCTAssertEqual(actual.signedGrantStatus, .notEstablished)
                XCTAssertEqual(actual.distributionChannel, .unselected)

                for (_, otherIdentifier) in products where otherIdentifier != identifier {
                    let foreign = productInfo(role: role, identifier: otherIdentifier, variant: variant)
                    XCTAssertThrowsError(try BuildVariantsAndEntitlements.resolve(infoDictionary: foreign)) {
                        XCTAssertEqual(
                            $0 as? BuildVariantsAndEntitlements.ValidationError,
                            .bundleIdentifierDoesNotMatchProductRole
                        )
                    }
                }
            }
        }
    }

    func testEachUnsignedRoleRejectsAnUnapprovedGrantOrReleaseChannel() {
        let grant = "group.example.private-fixture"
        let channel = "synthetic-private-release-route"
        for (role, identifier) in products {
            var info = productInfo(role: role, identifier: identifier, variant: "release")
            XCTAssertThrowsError(try BuildVariantsAndEntitlements.resolve(infoDictionary: info, entitlementKeys: [grant])) {
                self.assertRefusal($0, expected: .unauthorizedEntitlementDeclaration, privateInput: grant)
            }
            XCTAssertThrowsError(try BuildVariantsAndEntitlements.resolve(infoDictionary: info, channelInput: channel)) {
                self.assertRefusal($0, expected: .unsupportedChannel, privateInput: channel)
            }
            info["ByStoreBuildChannel"] = channel
            XCTAssertThrowsError(try BuildVariantsAndEntitlements.resolve(infoDictionary: info)) {
                self.assertRefusal($0, expected: .unsupportedChannel, privateInput: channel)
            }
        }
    }

    private func productInfo(
        role: BuildVariantsAndEntitlements.ProductRole, identifier: String, variant: String
    ) -> [String: String] {
        ["ByStoreProductRole": role.rawValue, "CFBundleIdentifier": identifier, "ByStoreBuildVariant": variant]
    }

    private func assertRefusal(_ error: Error, expected: BuildVariantsAndEntitlements.ValidationError, privateInput: String) {
        XCTAssertEqual(error as? BuildVariantsAndEntitlements.ValidationError, expected)
        XCTAssertFalse(String(describing: error).contains(privateInput))
        XCTAssertFalse(String(reflecting: error).contains(privateInput))
        XCTAssertFalse(error.localizedDescription.contains(privateInput))
    }
}
