import ByStoreDomain
import Foundation

/// Shared by the fixture and device test bundles. This validates inputs before a suite
/// constructs an effectful adapter. It does not sign, deploy or publish a result.
enum DeviceAcceptancePreflight {
    static let plan = "ByStoreDeviceAcceptance"
    static let target = "ByStoreDeviceAcceptanceTests"
    static let approvalVariable = "BST_ACCEPTANCE_APPROVED_CELL"

    enum Gate: String, Codable, Sendable {
        case g01 = "G01", g02 = "G02", g03 = "G03", g04 = "G04", g05 = "G05", g06 = "G06"
        case g07 = "G07", g08 = "G08", g09 = "G09", g10 = "G10", g11 = "G11", g12 = "G12", g14 = "G14"
    }

    enum Configuration: String, Codable, Sendable {
        case debug = "Debug"
        case release = "Release"
    }

    enum Action: String, Codable, Hashable, Sendable {
        case execute
        case cleanup
    }

    struct Selection: Codable, Equatable, Sendable {
        let scheme: String
        let plan: String
        let target: String
        let gate: Gate
        let matrixRevision: SHA256Digest
        let configuration: Configuration
        let destinationID: String
        let cases: Set<String>
        let scope: Scope
        let generations: ContextGenerations
    }

    struct BundleIdentity: Codable, Equatable, Sendable {
        let identifier: String
        let executable: SHA256Digest
        let profile: SHA256Digest?
        let debugExecutable: SHA256Digest?

        init(identifier: String, executable: SHA256Digest, profile: SHA256Digest?, debugExecutable: SHA256Digest? = nil) {
            self.identifier = identifier
            self.executable = executable
            self.profile = profile
            self.debugExecutable = debugExecutable
        }
    }

    struct InstalledProducts: Codable, Equatable, Sendable {
        let application: BundleIdentity
        let widget: BundleIdentity
        let tests: BundleIdentity
    }

    /// The authorized QA signer supplies independently verified readback of these
    /// values. Declared Info.plist values alone cannot establish signed grants.
    struct SigningEvidence: Codable, Equatable, Sendable {
        let product: SHA256Digest
        let products: InstalledProducts
        let team: AppleTeamID
        let applicationGroups: Set<String>
        let widgetGroups: Set<String>
        let applicationKeychainGroups: Set<String>
        let widgetKeychainGroups: Set<String>
        let companions: [String: SHA256Digest]
    }

    struct DeviceIdentity: Codable, Equatable, Sendable {
        // This is the runtime vendor-scoped value, independent of the selected destination ID.
        let vendorID: UUID
        let osVersion: String
        let osBuild: String
    }

    struct Approval: Codable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        let version: Int
        let id: UUID
        let selection: Selection
        let device: DeviceIdentity
        let signing: SigningEvidence
        let permissions: [String: Set<Action>]
        let expiresAt: Date

        var description: String { "DeviceAcceptanceApproval(<redacted>)" }
        var debugDescription: String { description }
    }

    struct Runtime: Sendable {
        let isPhysicalDevice: Bool
        let configuration: Configuration
        let device: DeviceIdentity
        let products: InstalledProducts
        let scope: Scope
        let generations: ContextGenerations
    }

    struct Admission: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        let approvalID: UUID
        let gate: Gate
        let testCase: String
        let action: Action
        let deadline: Date

        var description: String { "DeviceAcceptanceAdmission(\(gate.rawValue), \(action.rawValue))" }
        var debugDescription: String { description }
    }

    enum Refusal: String, Error, Equatable, Sendable, LocalizedError {
        case missingApproval
        case invalidApproval
        case missingSelection
        case invalidSelection
        case selectionMismatch
        case unapprovedCase
        case unapprovedAction
        case expired
        case cancelled
        case physicalDeviceRequired
        case deviceMismatch
        case configurationMismatch
        case scopeMismatch
        case missingSigningEvidence
        case productMismatch
        case signingMismatch
        case companionMismatch

        var errorDescription: String? { "Device acceptance refused: \(rawValue)." }
    }

    /// Only the one named, locally supplied value is read by the test harness.
    /// Decoding errors can contain private values, so they never leave this boundary.
    static func decodeApproval(_ contents: String?) throws -> Approval {
        guard let contents else { throw Refusal.missingApproval }
        guard !contents.isEmpty, contents.utf8.count <= 64 * 1_024,
              let approval = try? JSONDecoder().decode(Approval.self, from: Data(contents.utf8)) else {
            throw Refusal.invalidApproval
        }
        try checkApproval(approval)
        return approval
    }

    /// Compare the whole selected filter before reading live facts, including cases other than the current test.
    /// The selection is read from the exact externally prepared run, independently of the approval document.
    static func checkSelection(_ selection: Selection?, approval: Approval, testCase: String,
                               action: Action, now: Date) throws {
        guard !Task.isCancelled else { throw Refusal.cancelled }
        try checkApproval(approval)
        guard now < approval.expiresAt else { throw Refusal.expired }
        guard let selection else { throw Refusal.missingSelection }
        guard valid(selection) else { throw Refusal.invalidSelection }
        guard selection == approval.selection else { throw Refusal.selectionMismatch }
        guard selection.cases.contains(testCase) else { throw Refusal.unapprovedCase }
        guard approval.permissions[testCase]?.contains(action) == true else { throw Refusal.unapprovedAction }
    }

    static func authorize(approval: Approval, selection: Selection?, runtime: Runtime,
                          signing: SigningEvidence?, testCase: String, action: Action, now: Date) throws -> Admission {
        try checkSelection(selection, approval: approval, testCase: testCase, action: action, now: now)
        guard runtime.isPhysicalDevice else { throw Refusal.physicalDeviceRequired }
        guard runtime.device == approval.device else { throw Refusal.deviceMismatch }
        guard runtime.configuration == approval.selection.configuration else { throw Refusal.configurationMismatch }
        guard runtime.scope == approval.selection.scope, runtime.generations == approval.selection.generations else {
            throw Refusal.scopeMismatch
        }
        guard let signing else { throw Refusal.missingSigningEvidence }
        guard signing.product == approval.signing.product, signing.products == runtime.products,
              runtime.products == approval.signing.products else { throw Refusal.productMismatch }
        guard signing.companions == approval.signing.companions else { throw Refusal.companionMismatch }
        guard signing == approval.signing else { throw Refusal.signingMismatch }
        return Admission(approvalID: approval.id, gate: approval.selection.gate, testCase: testCase,
                         action: action, deadline: approval.expiresAt)
    }

    private static func checkApproval(_ approval: Approval) throws {
        let products = approval.signing.products
        guard approval.version == 1, approval.expiresAt.timeIntervalSinceReferenceDate.isFinite,
              valid(approval.selection), validToken(approval.device.osVersion), validToken(approval.device.osBuild),
              Set(approval.permissions.keys) == approval.selection.cases,
              approval.permissions.values.allSatisfy({ !$0.isEmpty }),
              products.application.profile != nil, products.widget.profile != nil,
              Set([products.application.identifier, products.widget.identifier, products.tests.identifier]).count == 3,
              [products.application, products.widget, products.tests].allSatisfy({ validToken($0.identifier) }),
              approval.signing.companions.keys.allSatisfy(validToken) else { throw Refusal.invalidApproval }
    }

    private static func valid(_ selection: Selection) -> Bool {
        selection.scheme == plan && selection.plan == plan && selection.target == target
            && validToken(selection.destinationID) && selection.scope.deviceID != nil
            && !selection.cases.isEmpty && selection.cases.allSatisfy(validCase)
    }

    private static func validCase(_ value: String) -> Bool {
        let components = value.split(separator: "/", omittingEmptySubsequences: false)
        guard components.count == 2, components[1].hasPrefix("test"), components[1].count > 4 else { return false }
        return components.allSatisfy {
            !$0.isEmpty && $0.utf8.allSatisfy { asciiLetterOrDigit($0) || $0 == 95 }
        }
    }

    private static func validToken(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.allSatisfy { asciiLetterOrDigit($0) || $0 == 46 || $0 == 45 || $0 == 95 }
    }

    private static func asciiLetterOrDigit(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
    }
}
