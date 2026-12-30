import CryptoKit
import Foundation
import OpenSSLShim
@_spi(PortalTransport) import ByStoreDomain

/// The original SideSign route vocabulary for iOS. Request construction has no dispatch authority.
enum SideSignPortalMutationRoute: String, CaseIterable, Codable, Hashable, Sendable {
    case addDevice = "addDevice.action"
    case updateDevice = "updateDevice.action"
    case disableDevice = "disableDevice.action"
    case addAppID = "addAppId.action"
    case updateAppID = "updateAppId.action"
    case deleteAppID = "deleteAppId.action"
    case addAppGroup = "addApplicationGroup.action"
    case updateAppGroup = "updateApplicationGroup.action"
    case deleteAppGroup = "deleteApplicationGroup.action"
    case replaceAppGroups = "assignApplicationGroupToAppId.action"
    case issueDevelopmentCertificate = "submitDevelopmentCSR.action"
    case issueDistributionCertificate = "submitDistributionCSR.action"
    case createProfile = "createProvisioningProfile.action"
    case updateProfile = "regenProvisioningProfile.action"
    case deleteProfile = "deleteProvisioningProfile.action"
    case generateTeamProfile = "downloadTeamProvisioningProfile.action"

    var assignsResourceID: Bool {
        switch self {
        case .addDevice, .addAppID, .addAppGroup, .issueDevelopmentCertificate,
             .issueDistributionCertificate, .createProfile, .generateTeamProfile: true
        default: false
        }
    }

    var requiresQuota: Bool {
        switch self {
        case .addDevice, .addAppID, .addAppGroup, .issueDevelopmentCertificate,
             .issueDistributionCertificate, .createProfile, .generateTeamProfile:
            true
        default:
            false
        }
    }

    var requiresDestructiveConsent: Bool {
        switch self {
        case .disableDevice, .deleteAppID, .deleteAppGroup,
             .deleteProfile, .updateProfile, .generateTeamProfile:
            true
        default:
            false
        }
    }
}

/// Facts derived from an authenticated observation for this operation. Existing P06
/// presentation descriptors cannot, by themselves, establish completeness.
struct SideSignPortalMutationFacts: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let resources: [PortalResourceKey: PortalResource]
    /// Present only when the authenticated observation establishes the complete current set.
    let appGroupMembership: Set<PortalResourceKey>?
    var permittedCapabilities: Set<PortalCapabilityIdentifier> = []

    var description: String { "SideSignPortalMutationFacts(<redacted>)" }
    var debugDescription: String { description }
}

struct SideSignPortalMutationRequest: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let route: SideSignPortalMutationRoute
    let wire: PortalWireRequest
    let appGroupMembership: Set<PortalResourceKey>?

    var description: String { "SideSignPortalMutationRequest(<redacted>)" }
    var debugDescription: String { description }
}

enum SideSignPortalMutations {
    static func request(for command: PortalCommand, effect: EffectIntent,
                        authority: PortalReadAuthority, facts: SideSignPortalMutationFacts,
                        now: MonotonicInstant) throws -> SideSignPortalMutationRequest {
        let scope = command.scope.scope
        try command.validateFrozenBindings(session: authority.lease, effect: effect, at: now)
        guard command.observedPolicy != nil, authority.program != .unknown,
              let team = command.scope.teamID else {
            throw PortalTransportFailure.make(.unavailable, scope: scope)
        }
        let accountTeam = AccountTeamKey(accountID: command.scope.accountID, appleTeamID: team)
        guard facts.resources.count <= 4_096,
              facts.resources.allSatisfy({ $0.key == $0.value.key && $0.key.accountTeam == accountTeam }) else {
            throw PortalTransportFailure.make(.integrityFailure, scope: scope)
        }

        let route: SideSignPortalMutationRoute
        let fields: [String: Any]
        var membership: Set<PortalResourceKey>?
        switch command.mutation {
        case .registerDevice(let key, let id, let name):
            guard key.resourceID.rawValue == id.rawValue else {
                throw PortalTransportFailure.make(.invalidInput, scope: scope)
            }
            guard !facts.resources.values.contains(where: {
                if case .device(let device) = $0 { return device.identifier.namesSameDevice(as: id) }
                return false
            }) else { throw PortalTransportFailure.make(.staleGeneration, scope: scope) }
            route = .addDevice
            fields = ["deviceNumber": id.rawValue, "name": name.rawValue, "DTDK_Platform": "ios"]
        case .updateDevice(let key, let id, let name):
            let device = try device(key, facts: facts, scope: scope)
            guard id == nil || id == device.identifier else {
                throw PortalTransportFailure.make(.unavailable, scope: scope)
            }
            route = .updateDevice
            var values = deviceFields(device)
            values["name"] = (name ?? device.displayName).rawValue
            if device.status == .disabled { values["status"] = "d" }
            fields = values
        case .disableDevice(let key):
            let device = try device(key, facts: facts, scope: scope)
            route = .disableDevice
            var values = deviceFields(device)
            values["status"] = "d"
            fields = values
        case .removeDevice:
            // Apple documents disable and membership-year reset. The pinned delete
            // symbol alone cannot qualify deletion under the current selected route.
            throw PortalTransportFailure.make(.unavailable, scope: scope)
        case .registerAppID(let key, let bundleID, let name, let capabilities):
            guard key.resourceID.rawValue == bundleID.rawValue else {
                throw PortalTransportFailure.make(.invalidInput, scope: scope)
            }
            guard !facts.resources.values.contains(where: {
                if case .appID(let app) = $0 {
                    return app.bundleIdentifier.rawValue.caseInsensitiveCompare(bundleID.rawValue) == .orderedSame
                }
                return false
            }) else { throw PortalTransportFailure.make(.staleGeneration, scope: scope) }
            guard capabilities.isEmpty else {
                // The pinned add request does not accept capability changes. They belong
                // to the separately observed update after the real App ID is known.
                throw PortalTransportFailure.make(.unavailable, scope: scope)
            }
            route = .addAppID
            fields = ["identifier": bundleID.rawValue, "name": name.rawValue]
        case .updateAppID(let key, let name, let capabilities):
            let original = try appID(key, facts: facts, scope: scope)
            guard name == nil || name == original.displayName, let capabilities, !capabilities.isEmpty else {
                throw PortalTransportFailure.make(.unavailable, scope: scope)
            }
            route = .updateAppID
            var values: [String: Any] = ["appIdId": key.resourceID.rawValue]
            let reserved: Set<String> = ["name", "identifier", "applicationGroups", "appIdId", "teamId",
                                         "clientId", "protocolVersion", "requestId"]
            for capability in capabilities {
                guard !reserved.contains(where: { $0.caseInsensitiveCompare(capability.identifier.rawValue) == .orderedSame }) else {
                    throw PortalTransportFailure.make(.invalidInput, scope: scope)
                }
                guard facts.permittedCapabilities.contains(capability.identifier) else {
                    throw PortalTransportFailure.make(.unavailable, scope: scope)
                }
                values[capability.identifier.rawValue] = capability.enabled
            }
            fields = values
        case .removeAppID(let key):
            _ = try appID(key, facts: facts, scope: scope)
            route = .deleteAppID
            fields = ["appIdId": key.resourceID.rawValue]
        case .createAppGroup(let key, let id, let name):
            guard key.resourceID.rawValue == id.rawValue else {
                throw PortalTransportFailure.make(.invalidInput, scope: scope)
            }
            guard !facts.resources.values.contains(where: {
                if case .appGroup(let group) = $0 { return group.identifier == id }
                return false
            }) else { throw PortalTransportFailure.make(.staleGeneration, scope: scope) }
            route = .addAppGroup
            fields = ["identifier": id.rawValue, "name": name.rawValue]
        case .updateAppGroup(let key, let id, let name):
            let original = try group(key, facts: facts, scope: scope)
            route = .updateAppGroup
            fields = ["applicationGroup": key.resourceID.rawValue, "identifier": (id ?? original.identifier).rawValue,
                      "name": (name ?? original.displayName).rawValue]
        case .removeAppGroup(let key):
            _ = try group(key, facts: facts, scope: scope)
            route = .deleteAppGroup
            fields = ["applicationGroup": key.resourceID.rawValue]
        case .associateAppGroup(let app, let group), .dissociateAppGroup(let app, let group):
            let result = try replacement(for: command.mutation, app: app, group: group, facts: facts, scope: scope)
            membership = result
            route = .replaceAppGroups
            fields = ["appIdId": app.resourceID.rawValue, "applicationGroups": ids(result)]
        case .submitCertificateCSR(_, let request):
            if request.usage == .distribution && authority.program != .paid {
                throw PortalTransportFailure.make(.userRejected, scope: scope)
            }
            guard let machine = request.machineName, let csr = verifiedCertificateRequest(request) else {
                throw PortalTransportFailure.make(.invalidInput, scope: scope)
            }
            route = request.usage == .development ? .issueDevelopmentCertificate : .issueDistributionCertificate
            fields = ["csrContent": csr, "machineName": machine.rawValue,
                      "machineId": command.operation.operationID.rawValue.uuidString.uppercased()]
        case .createProfile(let key, let spec), .updateProfile(let key, let spec):
            try validateProfileReferences(spec, facts: facts, scope: scope)
            if command.observedPolicy == .profileGeneration {
                route = .generateTeamProfile
                fields = ["appIdId": spec.appIDKey.resourceID.rawValue]
            } else {
                guard let name = spec.name else { throw PortalTransportFailure.make(.invalidInput, scope: scope) }
                var values: [String: Any] = [
                    "appIdId": spec.appIDKey.resourceID.rawValue, "provisioningProfileName": name.rawValue,
                    "distributionType": "limited", "certificateIds": ids(spec.certificateKeys),
                    "deviceIds": ids(spec.deviceKeys)
                ]
                if case .updateProfile = command.mutation {
                    try validateProfile(key, facts: facts, scope: scope)
                    route = .updateProfile
                    values["provisioningProfileId"] = key.resourceID.rawValue
                } else {
                    route = .createProfile
                }
                fields = values
            }
        case .removeProfile(let key):
            try validateProfile(key, facts: facts, scope: scope)
            route = .deleteProfile
            fields = ["provisioningProfileId": key.resourceID.rawValue]
        case .revokeCertificate:
            throw PortalTransportFailure.make(.unavailable, scope: scope)
        }
        let wire = try SideSignPortalAdapter.classic("ios/" + route.rawValue, fields: fields, team: team,
                                                     deadline: effect.deadline)
        return SideSignPortalMutationRequest(route: route, wire: wire, appGroupMembership: membership)
    }

    private static func verifiedCertificateRequest(_ request: CertificateSigningRequest) -> String? {
        guard let expected = request.expectedPublicKey,
              Data(SHA256.hash(data: request.bytes)) == request.digest.bytes,
              let pem = String(data: request.bytes, encoding: .utf8) else { return nil }

        let lines = pem.replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
        let frame = lines.last?.isEmpty == true ? lines.dropLast() : lines[...]
        guard frame.count >= 3, frame.first == "-----BEGIN CERTIFICATE REQUEST-----",
              frame.last == "-----END CERTIFICATE REQUEST-----" else { return nil }
        let payload = frame.dropFirst().dropLast()
        guard payload.allSatisfy({ !$0.isEmpty }), let der = Data(base64Encoded: payload.joined()) else { return nil }

        var publicKeyDigest = [UInt8](repeating: 0, count: 32)
        let verified = der.withUnsafeBytes { bytes in
            bystore_portal_csr_public_key(bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, &publicKeyDigest)
        }
        guard verified == 1, Data(publicKeyDigest) == expected.digest.bytes else { return nil }
        return pem
    }

    private static func device(_ key: PortalResourceKey, facts: SideSignPortalMutationFacts, scope: Scope)
    throws -> PortalDeviceDescriptor {
        guard case .device(let device)? = facts.resources[key] else {
            throw PortalTransportFailure.make(.staleGeneration, scope: scope)
        }
        return device
    }

    private static func deviceFields(_ device: PortalDeviceDescriptor) -> [String: Any] {
        ["deviceId": device.key.resourceID.rawValue, "deviceNumber": device.identifier.rawValue,
         "name": device.displayName.rawValue]
    }

    private static func appID(_ key: PortalResourceKey, facts: SideSignPortalMutationFacts, scope: Scope)
    throws -> PortalAppIDDescriptor {
        guard case .appID(let app)? = facts.resources[key] else {
            throw PortalTransportFailure.make(.staleGeneration, scope: scope)
        }
        return app
    }

    private static func group(_ key: PortalResourceKey, facts: SideSignPortalMutationFacts, scope: Scope)
    throws -> PortalAppGroupDescriptor {
        guard case .appGroup(let group)? = facts.resources[key] else {
            throw PortalTransportFailure.make(.staleGeneration, scope: scope)
        }
        return group
    }

    private static func replacement(for mutation: PortalMutation, app: PortalResourceKey, group: PortalResourceKey,
                                    facts: SideSignPortalMutationFacts, scope: Scope) throws -> Set<PortalResourceKey> {
        _ = try appID(app, facts: facts, scope: scope)
        _ = try self.group(group, facts: facts, scope: scope)
        guard var members = facts.appGroupMembership, members.count <= 128,
              members.allSatisfy({ $0.kind == .appGroup && $0.accountTeam == app.accountTeam && facts.resources[$0] != nil }) else {
            throw PortalTransportFailure.make(.unavailable, scope: scope)
        }
        let changed: Bool
        switch mutation {
        case .associateAppGroup: changed = members.insert(group).inserted
        case .dissociateAppGroup: changed = members.remove(group) != nil
        default: throw PortalTransportFailure.make(.invariantViolation, scope: scope)
        }
        guard changed, members.count <= 128 else {
            throw PortalTransportFailure.make(.staleGeneration, scope: scope)
        }
        return members
    }

    private static func validateProfile(_ key: PortalResourceKey, facts: SideSignPortalMutationFacts, scope: Scope)
    throws {
        guard case .profile? = facts.resources[key] else {
            throw PortalTransportFailure.make(.staleGeneration, scope: scope)
        }
    }

    private static func validateProfileReferences(_ spec: PortalProfileSpecification, facts: SideSignPortalMutationFacts,
                                                  scope: Scope) throws {
        let app = try appID(spec.appIDKey, facts: facts, scope: scope)
        guard spec.approvedEntitlements != nil, app.bundleIdentifier == spec.bundleIdentifier,
              facts.appGroupMembership == Set(spec.appGroupKeys),
              (spec.certificateKeys + spec.deviceKeys + spec.appGroupKeys).allSatisfy({ facts.resources[$0] != nil }) else {
            throw PortalTransportFailure.make(.staleGeneration, scope: scope)
        }
    }

    private static func ids(_ keys: some Sequence<PortalResourceKey>) -> [String] {
        keys.map(\.resourceID.rawValue).sorted()
    }
}
