import ByStoreDomain
import Foundation
import XCTest
@testable import ByStore

final class BSTVAL0026Tests: XCTestCase {
    func testASeparateRuntimeAndEveryGrantMustMatchTheExactApprovedCell() throws {
        let fixture = try DeviceAcceptanceFixtureCell()
        let admitted = try fixture.authorize()
        XCTAssertEqual(admitted.testCase, fixture.testCase)
        XCTAssertEqual(admitted.action, .execute)
        XCTAssertEqual(admitted.deadline, fixture.approval.expiresAt)

        XCTAssertThrowsError(try fixture.authorize(runtime: fixture.runtime(physical: false))) {
            XCTAssertEqual($0 as? DeviceAcceptancePreflight.Refusal, .physicalDeviceRequired)
        }
        let substitutedGrant = "group.example.private-substitution"
        for signing in [
            fixture.signed(groups: [substitutedGrant]),
            fixture.signed(widgetGroups: [substitutedGrant]),
            fixture.signed(keychainGroups: [substitutedGrant]),
            fixture.signed(team: AppleTeamID(rawValue: "FIXTUREOTHER"))
        ] {
            XCTAssertThrowsError(try fixture.authorize(signing: signing)) {
                XCTAssertEqual($0 as? DeviceAcceptancePreflight.Refusal, .signingMismatch)
                XCTAssertFalse(String(reflecting: $0).contains(substitutedGrant))
                XCTAssertFalse($0.localizedDescription.contains("FIXTUREOTHER"))
            }
        }
        XCTAssertEqual(try fixture.authorize().approvalID, admitted.approvalID)
    }

    func testEachDeviceOSRequiresItsOwnExactApprovalAndScope() throws {
        let fixture = try DeviceAcceptanceFixtureCell()
        for version in ["15.0.0", "16.0.0", "17.0.0"] {
            let device = DeviceAcceptancePreflight.DeviceIdentity(
                vendorID: fixture.device.vendorID, osVersion: version, osBuild: fixture.device.osBuild
            )
            let runtime = fixture.runtime(device: device)
            if version == "15.0.0" {
                XCTAssertEqual(try fixture.authorize(runtime: runtime).testCase, fixture.testCase)
            } else {
                XCTAssertThrowsError(try fixture.authorize(runtime: runtime)) {
                    XCTAssertEqual($0 as? DeviceAcceptancePreflight.Refusal, .deviceMismatch)
                }
            }
        }
        let laterGenerations = ContextGenerations(device: DeviceGeneration(rawValue: 2))
        XCTAssertThrowsError(try fixture.authorize(runtime: fixture.runtime(generations: laterGenerations))) {
            XCTAssertEqual($0 as? DeviceAcceptancePreflight.Refusal, .scopeMismatch)
        }
    }

    #if os(iOS)
    func testLocalAppHostRetainsItsDeploymentFloorNoticesAndSeparatedTestRole() throws {
        let host = Bundle.main
        let info = try XCTUnwrap(host.infoDictionary)
        let product = try BuildVariantsAndEntitlements.resolve(infoDictionary: info)
        XCTAssertEqual(product.productRole, .application)
        XCTAssertEqual(product.bundleIdentifier, "com.example.bystore.local")
        XCTAssertEqual(info["MinimumOSVersion"] as? String, "15.0")
        XCTAssertEqual(product.signedGrantStatus, .notEstablished)
        XCTAssertEqual(Bundle(for: Self.self).bundleIdentifier, "com.example.bystore.local.tests")

        let plugins = try XCTUnwrap(host.builtInPlugInsURL)
        let products = try FileManager.default.contentsOfDirectory(at: plugins, includingPropertiesForKeys: nil)
        XCTAssertTrue(products.contains { $0.lastPathComponent == "ByStoreWidgets.appex" })
        XCTAssertFalse(products.contains { $0.lastPathComponent == "ByStoreDeviceAcceptanceTests.xctest" })
        for name in ["LICENSE", "THIRD_PARTY_NOTICES.md", "LICENSE.txt"] {
            let notice = try XCTUnwrap(host.resourceURL?.appendingPathComponent(name))
            XCTAssertFalse(try Data(contentsOf: notice).isEmpty)
        }
    }
    #endif
}
