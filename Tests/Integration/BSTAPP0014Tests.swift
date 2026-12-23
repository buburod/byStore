import ByStoreDomain
import Foundation
import XCTest

@MainActor
final class BSTAPP0014Tests: XCTestCase {
    private typealias P = DeviceAcceptancePreflight

    func testExactApprovedCellIsAdmittedForOneCaseAndAction() throws {
        let f = try Cell()
        let permit = try f.authorize()
        XCTAssertEqual(permit.approvalID, f.approval.id)
        XCTAssertEqual(permit.gate, .g01)
        XCTAssertEqual(permit.testCase, f.testCase)
        XCTAssertEqual(permit.action, .execute)
    }

    func testMissingMalformedOversizedAndUnsupportedApprovalAreRefused() throws {
        check(.missingApproval) { try P.decodeApproval(nil) }
        check(.invalidApproval) { try P.decodeApproval("private-fixture-invalid-json") }
        check(.invalidApproval) { try P.decodeApproval(String(repeating: "x", count: 64 * 1_024 + 1)) }
        let f = try Cell()
        let data = try JSONEncoder().encode(f.approval)
        let encoded = String(decoding: data, as: UTF8.self)
        XCTAssertEqual(try P.decodeApproval(encoded).id, f.approval.id)
        let rejected = f.makeApproval(version: 2)
        let unsupported = try String(decoding: JSONEncoder().encode(rejected), as: UTF8.self)
        check(.invalidApproval) { try P.decodeApproval(unsupported) }
    }

    func testAbsentSelectionRefusesBeforeRuntimeReadback() throws {
        let f = try Cell()
        check(.missingSelection) {
            try P.checkSelection(nil, approval: f.approval, testCase: f.testCase, action: .execute, now: f.now)
        }
    }

    func testExactSchemePlanAndFixtureTargetAreEnforced() throws {
        let f = try Cell()
        for selection in [
            f.selection(scheme: "ByStoreLocal"),
            f.selection(plan: "ByStoreLocal"),
            f.selection(target: "ByStoreIntegrationTests"),
        ] {
            check(.invalidSelection) { try f.authorize(selected: selection) }
        }
        check(.selectionMismatch) { try f.authorize(selected: f.selection(configuration: .release)) }
        check(.configurationMismatch) { try f.authorize(runtime: f.runtime(configuration: .release)) }
    }

    func testWholeCaseSelectionMustMatchAndWildcardsCannotAuthorize() throws {
        let f = try Cell()
        let extra = "G01AcceptanceTests/testSecondCase"
        check(.selectionMismatch) { try f.authorize(selected: f.selection(cases: [f.testCase, extra])) }
        check(.invalidSelection) { try f.authorize(selected: f.selection(cases: ["G01AcceptanceTests/*"])) }
        check(.invalidSelection) { try f.authorize(selected: f.selection(cases: ["G01AcceptanceTests"])) }
        check(.unapprovedCase) { try f.authorize(testCase: extra) }
        let approval = f.makeApproval(selected: f.selection(cases: [f.testCase, extra]))
        check(.invalidApproval) { try f.authorize(approval: approval) }
    }

    func testCleanupNeedsItsOwnExplicitAuthorization() throws {
        let f = try Cell()
        check(.unapprovedAction) { try f.authorize(action: .cleanup) }
        let approvedCleanup = f.makeApproval(permissions: [f.testCase: [.execute, .cleanup]])
        XCTAssertEqual(try f.authorize(approval: approvedCleanup, action: .cleanup).action, .cleanup)
    }

    func testApprovalExpiresAtTheExactBoundary() throws {
        let f = try Cell()
        check(.expired) { try f.authorize(now: f.approval.expiresAt) }
    }

    func testCancelDeniesARequestBeforeAdmission() async throws {
        let f = try Cell()
        let result = AsyncStream<Void>.makeStream()
        let work = Task {
            var iterator = result.stream.makeAsyncIterator()
            _ = await iterator.next()
            return try f.authorize()
        }
        work.cancel()
        result.continuation.finish()
        do {
            _ = try await work.value
            XCTFail("Cancelled device admission must fail")
        } catch {
            XCTAssertEqual(error as? P.Refusal, .cancelled)
        }
    }

    func testDestinationPlatformAndRuntimeWitnessAreIndependentFences() throws {
        let f = try Cell()
        check(.selectionMismatch) { try f.authorize(selected: f.selection(destination: "another-fixture-device")) }
        check(.physicalDeviceRequired) { try f.authorize(runtime: f.runtime(physical: false)) }
        let otherVendor = P.DeviceIdentity(vendorID: UUID(), osVersion: f.device.osVersion, osBuild: f.device.osBuild)
        check(.deviceMismatch) { try f.authorize(runtime: f.runtime(device: otherVendor)) }
        let otherOSBuild = P.DeviceIdentity(vendorID: f.device.vendorID, osVersion: f.device.osVersion, osBuild: "fixture-build-b")
        check(.deviceMismatch) { try f.authorize(runtime: f.runtime(device: otherOSBuild)) }
        let otherOSVersion = P.DeviceIdentity(vendorID: f.device.vendorID, osVersion: "17.0.0", osBuild: f.device.osBuild)
        check(.deviceMismatch) { try f.authorize(runtime: f.runtime(device: otherOSVersion)) }
    }

    func testExactCurrentScopeAndGenerationsAreRequired() throws {
        let f = try Cell()
        let scope = try Scope(installationID: f.installedScope.installationID,
                              deviceID: f.ids.device(2))
        check(.selectionMismatch) { try f.authorize(selected: f.selection(scope: scope)) }
        check(.scopeMismatch) { try f.authorize(runtime: f.runtime(scope: scope)) }
        let generations = ContextGenerations(device: DeviceGeneration(rawValue: 2))
        check(.scopeMismatch) { try f.authorize(runtime: f.runtime(generations: generations)) }
    }

    func testUnsignedProductsAndMismatchedHostWidgetTestOrProfileNeverPass() throws {
        let f = try Cell()
        check(.missingSigningEvidence) {
            try P.authorize(approval: f.approval, selection: f.approval.selection, runtime: f.runtime(),
                            signing: nil, testCase: f.testCase, action: .execute, now: f.now)
        }
        let app = f.signing.products.application
        let widget = f.signing.products.widget
        let tests = f.signing.products.tests
        let badApp = P.BundleIdentity(identifier: "org.example.foreign", executable: app.executable, profile: app.profile)
        let staleDigest = try SHA256Digest(bytes: Data(repeating: 3, count: 32))
        let otherEmbedded = P.BundleIdentity(identifier: widget.identifier, executable: staleDigest, profile: widget.profile)
        let otherTests = P.BundleIdentity(identifier: tests.identifier, executable: staleDigest, profile: tests.profile)
        let otherProfile = P.BundleIdentity(identifier: app.identifier, executable: app.executable, profile: staleDigest)
        let unsigned = P.BundleIdentity(identifier: app.identifier, executable: app.executable, profile: nil)
        for products in [
            P.InstalledProducts(application: badApp, widget: widget, tests: tests),
            P.InstalledProducts(application: app, widget: otherEmbedded, tests: tests),
            P.InstalledProducts(application: app, widget: widget, tests: otherTests),
            P.InstalledProducts(application: otherProfile, widget: widget, tests: tests),
            P.InstalledProducts(application: unsigned, widget: widget, tests: tests),
        ] {
            XCTAssertNotEqual(products, f.signing.products)
            check(.productMismatch) { try f.authorize(runtime: f.runtime(products: products)) }
        }
        check(.productMismatch) { try f.authorize(signing: f.signed(product: f.otherDigest)) }
    }

    func testDebugProductsBindCompanionExecutableCode() throws {
        let f = try Cell()
        let app = f.signing.products.application
        // Model the extra executable Xcode places alongside the Debug app stub.
        // The serialized witnesses differ only in the debug executable digest.
        func debugApp(_ digest: SHA256Digest) throws -> P.BundleIdentity {
            let encoded = try JSONEncoder().encode(app)
            var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
            fields["debugExecutable"] = digest.hex
            return try JSONDecoder().decode(P.BundleIdentity.self, from: JSONSerialization.data(withJSONObject: fields))
        }
        let expectedApp = try debugApp(f.otherDigest)
        let changedApp = try debugApp(app.executable)
        let widget = f.signing.products.widget
        let tests = f.signing.products.tests
        let expectedProducts = P.InstalledProducts(application: expectedApp, widget: widget, tests: tests)
        let signing = f.signed(products: expectedProducts)
        let approval = f.makeApproval(signing: signing)
        let admitted = try f.authorize(approval: approval, runtime: f.runtime(products: expectedProducts), signing: signing)
        XCTAssertEqual(admitted.testCase, f.testCase)
        for candidate in [app, changedApp] {
            let installed = P.InstalledProducts(application: candidate, widget: widget, tests: tests)
            check(.productMismatch) {
                try f.authorize(approval: approval, runtime: f.runtime(products: installed), signing: signing)
            }
        }
    }

    func testWrongTeamOrGroupAndMissingRequiredHelperRefuse() throws {
        let f = try Cell()
        check(.signingMismatch) {
            try f.authorize(signing: f.signed(team: AppleTeamID(rawValue: "FIXTURETEAM2")))
        }
        check(.signingMismatch) { try f.authorize(signing: f.signed(groups: [])) }
        check(.signingMismatch) { try f.authorize(signing: f.signed(widgetGroups: ["group.fixture.alternate"])) }
        check(.signingMismatch) { try f.authorize(signing: f.signed(keychainGroups: ["fixture.foreign"])) }
        let expectedHelper = f.signed(companions: ["org.example.fixture.helper": f.otherDigest])
        let approval = f.makeApproval(signing: expectedHelper)
        check(.companionMismatch) { try f.authorize(approval: approval) }
        XCTAssertEqual(try f.authorize(approval: approval, signing: expectedHelper).testCase, f.testCase)
    }

    func testFreeTeamStyleCellDoesNotNeedExtendedGroupsOrAHelper() throws {
        let f = try Cell()
        let basic = f.signed(groups: [], widgetGroups: [], keychainGroups: [], companions: [:])
        let approval = f.makeApproval(signing: basic)
        XCTAssertEqual(try f.authorize(approval: approval, signing: basic).testCase, f.testCase)
    }

    func testDiagnosticsNeverEchoTheLocallySuppliedCellOrIdentity() throws {
        let f = try Cell()
        let encoded = String(decoding: try JSONEncoder().encode(f.approval), as: UTF8.self)
        let description = String(reflecting: try P.decodeApproval(encoded))
        let admission = String(reflecting: try f.authorize())
        for diagnostic in [description, admission] {
            XCTAssertFalse(diagnostic.contains(f.approval.selection.destinationID))
            XCTAssertFalse(diagnostic.contains(f.device.vendorID.uuidString))
            XCTAssertFalse(diagnostic.contains(f.testCase))
        }
        do {
            _ = try P.decodeApproval("private-fixture-invalid-json")
            XCTFail("Malformed approval unexpectedly parsed")
        } catch {
            XCTAssertEqual(error as? P.Refusal, .invalidApproval)
            XCTAssertFalse(error.localizedDescription.contains("private-fixture-invalid-json"))
        }
    }

    private func check<T>(_ failure: P.Refusal, file: StaticString = #filePath, line: UInt = #line,
                          _ operation: () throws -> T) {
        XCTAssertThrowsError(try operation(), file: file, line: line) {
            XCTAssertEqual($0 as? P.Refusal, failure, file: file, line: line)
        }
    }
}

private typealias Cell = DeviceAcceptanceFixtureCell

struct DeviceAcceptanceFixtureCell: Sendable {
    typealias P = DeviceAcceptancePreflight
    let ids = DeterministicTestIdentifiers(namespace: 14)
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let testCase = "G01AcceptanceTests/testFirstLaunch"
    let installedScope: Scope
    let device: P.DeviceIdentity
    let signing: P.SigningEvidence
    let approval: P.Approval
    let otherDigest: SHA256Digest

    init() throws {
        installedScope = try Scope(installationID: ids.installation(), deviceID: ids.device())
        device = P.DeviceIdentity(vendorID: ids.device(11).rawValue, osVersion: "15.0.0", osBuild: "fixture-build-a")
        let digest = try SHA256Digest(bytes: Data(repeating: 1, count: 32))
        otherDigest = try SHA256Digest(bytes: Data(repeating: 2, count: 32))
        let app = P.BundleIdentity(identifier: "org.example.fixture", executable: digest, profile: otherDigest)
        let widget = P.BundleIdentity(identifier: "org.example.fixture.widget", executable: otherDigest, profile: digest)
        let test = P.BundleIdentity(identifier: "org.example.fixture.tests", executable: digest, profile: nil)
        signing = P.SigningEvidence(product: digest, products: P.InstalledProducts(application: app, widget: widget, tests: test),
            team: AppleTeamID(rawValue: "FIXTURETEAM1"), applicationGroups: ["group.fixture.app"],
            widgetGroups: ["group.fixture.widget"], applicationKeychainGroups: ["fixture.keys"],
            widgetKeychainGroups: [], companions: [:])
        let selection = P.Selection(scheme: P.plan, plan: P.plan, target: P.target, gate: .g01, matrixRevision: digest,
            configuration: .debug, destinationID: "private-fixture-device", cases: [testCase], scope: installedScope,
            generations: ContextGenerations(device: DeviceGeneration(rawValue: 1)))
        approval = P.Approval(version: 1, id: ids.request().rawValue, selection: selection, device: device, signing: signing,
            permissions: [testCase: [.execute]], expiresAt: now.addingTimeInterval(60))
    }

    func authorize(approval: P.Approval? = nil, selected: P.Selection? = nil, runtime: P.Runtime? = nil,
                   signing: P.SigningEvidence? = nil, testCase: String? = nil, action: P.Action = .execute,
                   now: Date? = nil) throws -> P.Admission {
        try P.authorize(approval: approval ?? self.approval, selection: selected ?? self.approval.selection,
            runtime: runtime ?? self.runtime(), signing: signing ?? self.signing,
            testCase: testCase ?? self.testCase, action: action, now: now ?? self.now)
    }

    func makeApproval(version: Int = 1, selected: P.Selection? = nil, signing: P.SigningEvidence? = nil,
                      permissions: [String: Set<P.Action>]? = nil) -> P.Approval {
        P.Approval(version: version, id: approval.id, selection: selected ?? approval.selection, device: device,
            signing: signing ?? self.signing, permissions: permissions ?? approval.permissions, expiresAt: approval.expiresAt)
    }

    func selection(scheme: String = P.plan, plan: String = P.plan, target: String = P.target,
                   configuration: P.Configuration = .debug, destination: String? = nil,
                   cases: Set<String>? = nil, scope: Scope? = nil) -> P.Selection {
        P.Selection(scheme: scheme, plan: plan, target: target, gate: .g01, matrixRevision: approval.selection.matrixRevision,
            configuration: configuration, destinationID: destination ?? approval.selection.destinationID,
            cases: cases ?? [testCase], scope: scope ?? installedScope, generations: approval.selection.generations)
    }

    func runtime(physical: Bool = true, configuration: P.Configuration = .debug, device: P.DeviceIdentity? = nil,
                 products: P.InstalledProducts? = nil, scope: Scope? = nil, generations: ContextGenerations? = nil) -> P.Runtime {
        P.Runtime(isPhysicalDevice: physical, configuration: configuration, device: device ?? self.device,
            products: products ?? signing.products, scope: scope ?? installedScope,
            generations: generations ?? approval.selection.generations)
    }

    func signed(product: SHA256Digest? = nil, products: P.InstalledProducts? = nil, team: AppleTeamID? = nil, groups: Set<String>? = nil,
                widgetGroups: Set<String>? = nil, keychainGroups: Set<String>? = nil,
                companions: [String: SHA256Digest]? = nil) -> P.SigningEvidence {
        P.SigningEvidence(product: product ?? signing.product, products: products ?? signing.products, team: team ?? signing.team,
            applicationGroups: groups ?? signing.applicationGroups, widgetGroups: widgetGroups ?? signing.widgetGroups,
            applicationKeychainGroups: keychainGroups ?? signing.applicationKeychainGroups,
            widgetKeychainGroups: signing.widgetKeychainGroups, companions: companions ?? signing.companions)
    }
}
