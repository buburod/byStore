import ByStoreDomain
import CryptoKit
import Darwin
import Foundation
import UIKit
import XCTest

/// A future device suite supplies the selected Xcode run and independent product and owner
/// readback from its approved QA cell. This helper cannot create that authority.
@MainActor
enum DeviceAcceptanceHarness {
    typealias Preflight = DeviceAcceptancePreflight

    static func requireAdmission(
        selection: Preflight.Selection?,
        currentScope: Scope,
        currentGenerations: ContextGenerations,
        verifiedSigning: Preflight.SigningEvidence?,
        testCase: String,
        action: Preflight.Action
    ) throws -> Preflight.Admission {
        let approval = try Preflight.decodeApproval(ProcessInfo.processInfo.environment[Preflight.approvalVariable])
        try Preflight.checkSelection(selection, approval: approval, testCase: testCase, action: action, now: Date())
#if targetEnvironment(simulator)
        throw Preflight.Refusal.physicalDeviceRequired
#else
        guard verifiedSigning != nil else { throw Preflight.Refusal.missingSigningEvidence }
        // The observed vendor ID is only a second fence. The QA runner binds the
        // actual Xcode destination and passes its selected destination independently.
        guard let vendorID = UIDevice.current.identifierForVendor else { throw Preflight.Refusal.deviceMismatch }
        let version = ProcessInfo.processInfo.operatingSystemVersion
        let device = Preflight.DeviceIdentity(vendorID: vendorID,
            osVersion: "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)", osBuild: try osBuild())
        guard device == approval.device else { throw Preflight.Refusal.deviceMismatch }
        guard currentScope == approval.selection.scope, currentGenerations == approval.selection.generations else {
            throw Preflight.Refusal.scopeMismatch
        }

        let application = Bundle.main
        let tests = Bundle(for: DeviceAcceptanceHarnessTests.self)
        guard application.object(forInfoDictionaryKey: "ByStoreProductRole") as? String == "application",
              let widgetURL = application.builtInPlugInsURL?.appendingPathComponent("ByStoreWidgets.appex"),
              let widget = Bundle(url: widgetURL),
              widget.object(forInfoDictionaryKey: "ByStoreProductRole") as? String == "widget",
              let variant = application.object(forInfoDictionaryKey: "ByStoreBuildVariant") as? String,
              widget.object(forInfoDictionaryKey: "ByStoreBuildVariant") as? String == variant,
              let configuration = Preflight.Configuration(rawValue: variant.capitalized) else {
            throw Preflight.Refusal.productMismatch
        }
        guard configuration == approval.selection.configuration else { throw Preflight.Refusal.configurationMismatch }
        let products = try Preflight.InstalledProducts(application: identity(application, until: approval.expiresAt),
            widget: identity(widget, until: approval.expiresAt), tests: identity(tests, until: approval.expiresAt))
        let runtime = Preflight.Runtime(isPhysicalDevice: true, configuration: configuration, device: device,
            products: products, scope: currentScope, generations: currentGenerations)
        return try Preflight.authorize(approval: approval, selection: selection, runtime: runtime,
            signing: verifiedSigning, testCase: testCase, action: action, now: Date())
#endif
    }

#if !targetEnvironment(simulator)
    private static func identity(_ bundle: Bundle, until expiry: Date) throws -> Preflight.BundleIdentity {
        guard let identifier = bundle.bundleIdentifier, let executable = bundle.executableURL else {
            throw Preflight.Refusal.productMismatch
        }
        let profile = bundle.url(forResource: "embedded", withExtension: "mobileprovision")
        // Xcode can keep the actual Debug code in a sibling dylib behind the executable stub.
        let debugLibrary = executable.deletingLastPathComponent()
            .appendingPathComponent(executable.lastPathComponent + ".debug.dylib")
        let debugDigest = FileManager.default.fileExists(atPath: debugLibrary.path)
            ? try digest(debugLibrary, until: expiry) : nil
        return try Preflight.BundleIdentity(identifier: identifier, executable: digest(executable, until: expiry),
            profile: profile.map { try digest($0, until: expiry) }, debugExecutable: debugDigest)
    }

    private static func digest(_ url: URL, until expiry: Date) throws -> ByStoreDomain.SHA256Digest {
        do {
            let resource = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard resource.isRegularFile == true, resource.isSymbolicLink == false else {
                throw Preflight.Refusal.productMismatch
            }
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            var hash = SHA256()
            while true {
                guard !Task.isCancelled else { throw Preflight.Refusal.cancelled }
                guard Date() < expiry else { throw Preflight.Refusal.expired }
                guard let chunk = try file.read(upToCount: 64 * 1_024), !chunk.isEmpty else { break }
                hash.update(data: chunk)
            }
            return try ByStoreDomain.SHA256Digest(bytes: Data(hash.finalize()))
        } catch let refusal as Preflight.Refusal {
            throw refusal
        } catch {
            throw Preflight.Refusal.productMismatch
        }
    }

    private static func osBuild() throws -> String {
        var buffer = [CChar](repeating: 0, count: 64)
        var size = buffer.count
        let result = buffer.withUnsafeMutableBufferPointer {
            sysctlbyname("kern.osversion", $0.baseAddress, &size, nil, 0)
        }
        guard result == 0, size > 1, size <= buffer.count, buffer[size - 1] == 0,
              let build = String(bytes: buffer.prefix(size - 1).map(UInt8.init(bitPattern:)), encoding: .utf8) else {
            throw Preflight.Refusal.deviceMismatch
        }
        return build
    }
#endif
}

/// These two probes exercise the test wiring without asserting any G-cell behavior.
@MainActor
final class DeviceAcceptanceHarnessTests: XCTestCase {
    func testRunsInsideTheAppWithASeparateTestBundle() {
        let host = Bundle.main
        let tests = Bundle(for: Self.self)
        XCTAssertEqual(host.object(forInfoDictionaryKey: "ByStoreProductRole") as? String, "application")
        XCTAssertEqual(host.bundleURL.lastPathComponent, "ByStore.app")
        XCTAssertEqual(tests.bundleURL.lastPathComponent, "ByStoreDeviceAcceptanceTests.xctest")
        XCTAssertNotEqual(tests.bundleIdentifier, host.bundleIdentifier)
    }

    func testUnconfiguredRunCannotAcquireDeviceAdmission() throws {
        let scope = try Scope(installationID: InstallationID(rawValue: UUID()))
        // The fixture plan provides no operator approval. If an approval happens to
        // be installed, this call still lacks a selected run or signing readback.
        XCTAssertThrowsError(try DeviceAcceptanceHarness.requireAdmission(selection: nil, currentScope: scope,
            currentGenerations: ContextGenerations(), verifiedSigning: nil,
            testCase: "DeviceAcceptanceHarnessTests/testUnconfiguredRunCannotAcquireDeviceAdmission", action: .execute)) {
            if ProcessInfo.processInfo.environment[DeviceAcceptancePreflight.approvalVariable] == nil {
                XCTAssertEqual($0 as? DeviceAcceptancePreflight.Refusal, .missingApproval)
            } else {
                XCTAssertTrue($0 is DeviceAcceptancePreflight.Refusal)
            }
        }
    }
}
