import Foundation

enum IdentityContractFailure {
    static func make(
        _ code: FailureCode,
        domain: FailureDomain = .security,
        phase: FailurePhase = .validating,
        certainty: EffectCertainty = .unavailable,
        retry: RetryDisposition = .never,
        recovery: RecoveryAction = .none,
        operation: OperationIdentity? = nil,
        scope: Scope? = nil
    ) -> Failure {
        Failure(
            classification: FailureClassification(
                domain: domain,
                code: code,
                phase: phase,
                retry: retry,
                effectCertainty: certainty,
                recoveryAction: recovery
            ),
            operationID: operation?.operationID,
            attemptID: operation?.attemptID,
            scope: scope
        )
    }

    static func invalid(operation: OperationIdentity? = nil, scope: Scope? = nil) -> Failure {
        make(.invalidInput, operation: operation, scope: scope)
    }

    static func stale(operation: OperationIdentity? = nil, scope: Scope? = nil) -> Failure {
        make(
            .staleGeneration,
            domain: .authorization,
            retry: .newAttempt,
            recovery: .startNewAttempt,
            operation: operation,
            scope: scope
        )
    }

    static func expired(operation: OperationIdentity? = nil, scope: Scope? = nil) -> Failure {
        make(
            .deadlineExceeded,
            domain: .cancellation,
            retry: .newAttempt,
            recovery: .startNewAttempt,
            operation: operation,
            scope: scope
        )
    }

    static func cancelled(operation: OperationIdentity? = nil, scope: Scope? = nil) -> Failure {
        make(
            .cancelled,
            domain: .cancellation,
            certainty: .cancelled,
            retry: .newAttempt,
            recovery: .startNewAttempt,
            operation: operation,
            scope: scope
        )
    }

    static func rejected(operation: OperationIdentity? = nil, scope: Scope? = nil) -> Failure {
        make(.userRejected, domain: .userInteraction, operation: operation, scope: scope)
    }

    static func unavailable(scope: Scope? = nil) -> Failure {
        make(.unavailable, phase: .observing, scope: scope)
    }
}

func isSafeIdentityTeam(_ value: AppleTeamID) -> Bool {
    let bytes = value.rawValue.utf8
    return (1...128).contains(bytes.count) && bytes.allSatisfy {
        (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
            || $0 == 45 || $0 == 46 || $0 == 58 || $0 == 95
    }
}

private func protectedIdentityScope(
    installationID: InstallationID,
    owner: KeyOwnerScope
) throws -> Scope {
    switch owner {
    case .installation(let ownerInstallationID):
        guard ownerInstallationID == installationID else {
            throw IdentityContractFailure.stale()
        }
        return try Scope(installationID: installationID)
    case .account(let accountID):
        return try Scope(installationID: installationID, accountID: accountID)
    case .team(let accountTeam):
        return try Scope(
            installationID: installationID,
            accountID: accountTeam.accountID,
            teamID: accountTeam.appleTeamID
        )
    }
}

private func validateKeyOwner(
    _ owner: KeyOwnerScope,
    signingKey: SigningIdentityKey,
    scope: Scope
) throws {
    switch owner {
    case .installation(let installationID):
        guard installationID == scope.installationID,
              signingKey.accountTeam == nil else {
            throw IdentityContractFailure.stale(scope: scope)
        }
    case .account(let accountID):
        guard signingKey.accountTeam.map({ $0.accountID == accountID }) ?? true,
              scope.accountID == nil || scope.accountID == accountID else {
            throw IdentityContractFailure.stale(scope: scope)
        }
    case .team(let accountTeam):
        guard isSafeIdentityTeam(accountTeam.appleTeamID),
              signingKey.accountTeam == accountTeam,
              scope.accountID == nil || scope.accountID == accountTeam.accountID,
              scope.teamID == nil || scope.teamID == accountTeam.appleTeamID else {
            throw IdentityContractFailure.stale(scope: scope)
        }
    }
}

private func validateIdentityKeyOwnerBinding(
    _ owner: KeyOwnerScope,
    signingKey: SigningIdentityKey,
    generations: ContextGenerations
) throws {
    switch owner {
    case .installation:
        guard signingKey.accountTeam == nil,
              generations.account == nil,
              generations.session == nil,
              generations.team == nil else { throw IdentityContractFailure.invalid() }
    case .account(let accountID):
        guard signingKey.accountTeam.map({ $0.accountID == accountID }) ?? true,
              generations.account != nil,
              generations.session == nil,
              (signingKey.accountTeam?.appleTeamID == nil) == (generations.team == nil) else {
            throw IdentityContractFailure.invalid()
        }
    case .team(let accountTeam):
        guard isSafeIdentityTeam(accountTeam.appleTeamID),
              signingKey.accountTeam == accountTeam,
              generations.account != nil,
              generations.session == nil,
              generations.team != nil else { throw IdentityContractFailure.invalid() }
    }
}

public struct IdentityRevision: Hashable, Sendable {
    public let rawValue: UInt64

    public init(rawValue: UInt64) throws {
        guard rawValue > 0 else { throw IdentityContractFailure.invalid() }
        self.rawValue = rawValue
    }
}

/// Monotonic revision of one exact identity-owner inventory. It is separate from per-identity
/// revisions so page traversal can detect membership changes without conflating record versions.
public struct IdentityInventoryRevision: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let rawValue: UInt64

    public init(rawValue: UInt64) throws {
        guard rawValue > 0 else { throw IdentityContractFailure.invalid() }
        self.rawValue = rawValue
    }

    public var description: String { "IdentityInventoryRevision(\(rawValue))" }
    public var debugDescription: String { description }
}

private func isValidIdentityInventoryBinding(scope: Scope, generations: ContextGenerations) -> Bool {
    let hasAccount = scope.accountID != nil
    let hasTeam = scope.teamID != nil
    return scope.deviceID == nil
        && scope.appID == nil
        && scope.sourceID == nil
        && generations.session == nil
        && generations.device == nil
        && generations.pairing == nil
        && (!hasTeam || hasAccount)
        && (hasAccount == (generations.account != nil))
        && (hasTeam == (generations.team != nil))
}

/// A selected entry from one revision-pinned M06 inventory. The value identifies a candidate for
/// exact owner inspection; it is not proof of trust, key availability or signing authority.
public struct IdentityReference: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let identityID: IdentityID
    public let scope: Scope
    public let generations: ContextGenerations
    public let inventoryRevision: IdentityInventoryRevision
    public let identityRevision: IdentityRevision

    public init(
        identityID: IdentityID,
        scope: Scope,
        generations: ContextGenerations,
        inventoryRevision: IdentityInventoryRevision,
        identityRevision: IdentityRevision
    ) throws {
        guard isValidIdentityInventoryBinding(scope: scope, generations: generations) else {
            throw IdentityContractFailure.invalid(scope: scope)
        }
        self.identityID = identityID
        self.scope = scope
        self.generations = generations
        self.inventoryRevision = inventoryRevision
        self.identityRevision = identityRevision
    }

    public var description: String { "IdentityReference(<redacted>)" }
    public var debugDescription: String { description }
}

/// A bounded M06-authorized read of the exact leaf and, when retained, issuer bytes associated
/// with one revision-pinned identity. A missing issuer remains unavailable to revocation checks.
/// Certificate bytes are public material, but the owner
/// keeps them in M17 and returns them only for this exact scoped status operation.
public struct IdentityCertificateMaterialRequest: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let identity: IdentityReference
    public let operation: OperationIdentity
    public let deadline: MonotonicDeadline

    public init(identity: IdentityReference, operation: OperationIdentity, deadline: MonotonicDeadline) {
        self.identity = identity
        self.operation = operation
        self.deadline = deadline
    }

    public func validate(at now: MonotonicInstant) throws {
        guard !Task.isCancelled else {
            throw IdentityContractFailure.cancelled(operation: operation, scope: identity.scope)
        }
        guard !deadline.isExpired(at: now) else {
            throw IdentityContractFailure.expired(operation: operation, scope: identity.scope)
        }
    }

    public var description: String { "IdentityCertificateMaterialRequest(<redacted>)" }
    public var debugDescription: String { description }
}

/// The byte payload returned by the M06-owned material boundary. It is not a trust decision,
/// issuer authorization, revocation result, or signing capability. The exact identity binding
/// and all byte contents are redacted from textual diagnostics.
public struct IdentityCertificateMaterialRead: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public static let maximumTotalBytes = 1_048_576

    public let identity: IdentityReference
    public let certificateID: CertificateID
    public let leafDER: Data
    public let issuerDER: Data?
    /// Ordered intermediates following `issuerDER`; these are chain material, not trust evidence.
    public let chainDER: [Data]

    public init(
        identity: IdentityReference,
        certificateID: CertificateID,
        leafDER: Data,
        issuerDER: Data?,
        chainDER: [Data] = []
    ) throws {
        guard chainDER.count <= 8,
              !leafDER.isEmpty, issuerDER.map({ !$0.isEmpty }) ?? true,
              chainDER.allSatisfy({ !$0.isEmpty && $0.count <= Self.maximumTotalBytes }) else {
            throw IdentityContractFailure.invalid(scope: identity.scope)
        }
        var total = 0
        var lengths = [leafDER.count]
        if let issuerDER { lengths.append(issuerDER.count) }
        lengths.append(contentsOf: chainDER.map(\.count))
        for count in lengths {
            let (next, overflow) = total.addingReportingOverflow(count)
            guard !overflow, next <= Self.maximumTotalBytes else {
                throw IdentityContractFailure.invalid(scope: identity.scope)
            }
            total = next
        }
        self.identity = identity
        self.certificateID = certificateID
        self.leafDER = leafDER
        self.issuerDER = issuerDER
        self.chainDER = chainDER
    }

    public var description: String { "IdentityCertificateMaterialRead(<redacted>)" }
    public var debugDescription: String { description }
}

/// Bounded M17 payload containing a leaf, an optional exact issuer, and ordered chain
/// intermediates. The framing is versioned and length-delimited; it does not interpret X.509.
public struct IdentityCertificateMaterialBundle: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public static let maximumEncodedBytes = 1_048_576
    private static let v1Header = Data([0x42, 0x53, 0x54, 0x43, 0x45, 0x52, 0x54, 0x01]) // BSTCERT v1
    private static let v2Header = Data([0x42, 0x53, 0x54, 0x43, 0x45, 0x52, 0x54, 0x02]) // BSTCERT v2
    private static let v1FixedHeaderByteCount = 8 + 4 + 4 + 32
    private static let v2FixedHeaderByteCount = 8 + 4 + 4 + 32 + 4

    public let certificateID: CertificateID
    public let leafDER: Data
    public let issuerDER: Data?
    public let chainDER: [Data]

    public init(certificateID: CertificateID, leafDER: Data, issuerDER: Data?, chainDER: [Data] = []) throws {
        guard !leafDER.isEmpty, issuerDER.map({ !$0.isEmpty && $0.count <= Int(UInt32.max) }) ?? true,
              chainDER.count <= 8, leafDER.count <= Int(UInt32.max),
              chainDER.allSatisfy({ !$0.isEmpty && $0.count <= Int(UInt32.max) }) else {
            throw IdentityContractFailure.invalid()
        }
        var encodedSize = Self.v2FixedHeaderByteCount
        var lengths = [leafDER.count]
        if let issuerDER { lengths.append(issuerDER.count) }
        for count in lengths {
            let (nextSize, overflow) = encodedSize.addingReportingOverflow(count)
            guard !overflow, nextSize <= Self.maximumEncodedBytes else {
                throw IdentityContractFailure.invalid()
            }
            encodedSize = nextSize
        }
        for certificate in chainDER {
            let (framedSize, framingOverflow) = certificate.count.addingReportingOverflow(4)
            let (nextSize, totalOverflow) = encodedSize.addingReportingOverflow(framedSize)
            guard !framingOverflow, !totalOverflow, nextSize <= Self.maximumEncodedBytes else {
                throw IdentityContractFailure.invalid()
            }
            encodedSize = nextSize
        }
        self.certificateID = certificateID
        self.leafDER = leafDER
        self.issuerDER = issuerDER
        self.chainDER = chainDER
    }

    public init(encoded: Data) throws {
        guard encoded.count <= Self.maximumEncodedBytes,
              encoded.count >= Self.v1FixedHeaderByteCount,
              encoded.prefix(7) == Self.v1Header.prefix(7) else {
            throw IdentityContractFailure.invalid()
        }
        let version = encoded[7]
        let fixedHeaderByteCount: Int
        switch version {
        case 1: fixedHeaderByteCount = Self.v1FixedHeaderByteCount
        case 2: fixedHeaderByteCount = Self.v2FixedHeaderByteCount
        default: throw IdentityContractFailure.invalid()
        }
        guard encoded.count >= fixedHeaderByteCount else { throw IdentityContractFailure.invalid() }
        let leafLength = Self.readUInt32(encoded, at: 8)
        let issuerLength = Self.readUInt32(encoded, at: 12)
        let chainCount = version == 2 ? Int(Self.readUInt32(encoded, at: 48)) : 0
        guard chainCount <= 8 else { throw IdentityContractFailure.invalid() }
        let (bodyLength, overflow) = Int(leafLength).addingReportingOverflow(Int(issuerLength))
        let (expectedLength, headerOverflow) = bodyLength.addingReportingOverflow(fixedHeaderByteCount)
        guard !overflow, !headerOverflow, leafLength > 0,
              version == 2 || issuerLength > 0,
              expectedLength <= encoded.count else {
            throw IdentityContractFailure.invalid()
        }
        let digestBytes = encoded.subdata(in: 16..<48)
        let digest = try SHA256Digest(bytes: digestBytes)
        let leafStart = fixedHeaderByteCount
        let leafEnd = leafStart + Int(leafLength)
        let issuerEnd = leafEnd + Int(issuerLength)
        var cursor = issuerEnd
        var chain: [Data] = []
        if version == 2 {
            chain.reserveCapacity(chainCount)
            for _ in 0..<chainCount {
                guard cursor <= encoded.count - 4 else { throw IdentityContractFailure.invalid() }
                let length = Self.readUInt32(encoded, at: cursor)
                cursor += 4
                let (end, endOverflow) = cursor.addingReportingOverflow(Int(length))
                guard !endOverflow, length > 0, end <= encoded.count else {
                    throw IdentityContractFailure.invalid()
                }
                chain.append(encoded.subdata(in: cursor..<end))
                cursor = end
            }
        }
        guard cursor == encoded.count else { throw IdentityContractFailure.invalid() }
        self.certificateID = CertificateID(digest: digest)
        self.leafDER = encoded.subdata(in: leafStart..<leafEnd)
        self.issuerDER = issuerLength == 0 ? nil : encoded.subdata(in: leafEnd..<issuerEnd)
        self.chainDER = chain
    }

    public func encodedForVault() -> Data {
        var result = Self.v2Header
        Self.appendUInt32(UInt32(leafDER.count), to: &result)
        Self.appendUInt32(UInt32(issuerDER?.count ?? 0), to: &result)
        result.append(certificateID.digest.bytes)
        Self.appendUInt32(UInt32(chainDER.count), to: &result)
        result.append(leafDER)
        if let issuerDER { result.append(issuerDER) }
        for certificate in chainDER {
            Self.appendUInt32(UInt32(certificate.count), to: &result)
            result.append(certificate)
        }
        return result
    }

    public var description: String { "IdentityCertificateMaterialBundle(<redacted>)" }
    public var debugDescription: String { description }

    private static func appendUInt32(_ value: UInt32, to data: inout Data) {
        data.append(UInt8((value >> 24) & 0xff))
        data.append(UInt8((value >> 16) & 0xff))
        data.append(UInt8((value >> 8) & 0xff))
        data.append(UInt8(value & 0xff))
    }

    private static func readUInt32(_ data: Data, at offset: Int) -> UInt32 {
        (UInt32(data[offset]) << 24)
            | (UInt32(data[offset + 1]) << 16)
            | (UInt32(data[offset + 2]) << 8)
            | UInt32(data[offset + 3])
    }
}

/// Distinguishes making an encrypted portable identity artifact available to the user from a
/// one-operation delivery to an M06-admitted protected recipient. Both paths use the existing
/// encrypted PKCS#12 and M17 export-lease machinery; neither represents plaintext key copying.
public enum IdentityProtectedTransferPurpose: String, CaseIterable, Hashable, Sendable {
    case portableExport
    case protectedKeyCopy

    /// A lease for one operation purpose cannot authorize the other.
    public var protectionPurpose: ProtectedValuePurpose {
        switch self {
        case .portableExport: .identityExport
        case .protectedKeyCopy: .identityKeyCopy
        }
    }
}

/// A presentation-proposed destination. The enum and opaque recipient ID are inputs to M06's
/// policy; neither this value nor an OS picker result classifies a destination as protected.
public struct IdentityProtectedDestinationRequest: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let identity: IdentityReference
    public let operation: OperationIdentity
    public let purpose: IdentityProtectedTransferPurpose
    public let destination: ExportProtection.Destination
    public let recipientID: UUID
    public let format: ExportProtection.Format
    public let deadline: MonotonicDeadline

    public init(
        identity: IdentityReference,
        operation: OperationIdentity,
        purpose: IdentityProtectedTransferPurpose,
        destination: ExportProtection.Destination,
        recipientID: UUID,
        format: ExportProtection.Format = .pkcs12Identity,
        deadline: MonotonicDeadline
    ) throws {
        guard format == .pkcs12Identity else {
            throw IdentityContractFailure.invalid(operation: operation, scope: identity.scope)
        }
        self.identity = identity
        self.operation = operation
        self.purpose = purpose
        self.destination = destination
        self.recipientID = recipientID
        self.format = format
        self.deadline = deadline
    }

    public func validate(at now: MonotonicInstant) throws {
        guard !Task.isCancelled else {
            throw IdentityContractFailure.cancelled(operation: operation, scope: identity.scope)
        }
        guard !deadline.isExpired(at: now) else {
            throw IdentityContractFailure.expired(operation: operation, scope: identity.scope)
        }
    }

    public var description: String { "IdentityProtectedDestinationRequest(<redacted>)" }
    public var debugDescription: String { description }
}

/// An admission returned only by the M06 owner policy for one exact request. It is an
/// observation of owner admission, not a bearer capability or proof that the recipient is trusted.
/// M06 must look up and revalidate this admission against its live operation before transfer.
public struct IdentityProtectedDestinationAdmission: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let id: UUID
    public let request: IdentityProtectedDestinationRequest

    public init(id: UUID, request: IdentityProtectedDestinationRequest) {
        self.id = id
        self.request = request
    }

    public var description: String { "IdentityProtectedDestinationAdmission(<redacted>)" }
    public var debugDescription: String { description }
}

/// Explicit, operation-specific consent returned by the existing DecisionPort. The M06 owner
/// still verifies that this request is its live pending decision for this exact admission and
/// atomically consumes it; constructing this value does not create owner authority.
public struct IdentityProtectedTransferApproval: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let admission: IdentityProtectedDestinationAdmission
    public let decisionRequest: DecisionRequest
    public let answer: DecisionAnswer

    public init(
        admission: IdentityProtectedDestinationAdmission,
        decisionRequest: DecisionRequest,
        answer: DecisionAnswer
    ) throws {
        let binding = admission.request
        guard decisionRequest.operationID == binding.operation.operationID,
              decisionRequest.attemptID == binding.operation.attemptID,
              decisionRequest.generations == binding.identity.generations,
              decisionRequest.deadline == binding.deadline,
              answer.requestID == decisionRequest.id,
              answer.operationID == decisionRequest.operationID,
              answer.attemptID == decisionRequest.attemptID,
              answer.generations == decisionRequest.generations else {
            throw IdentityContractFailure.stale(operation: binding.operation, scope: binding.identity.scope)
        }
        guard decisionRequest.choices.contains(.approve), answer.choice == .approve else {
            throw IdentityContractFailure.rejected(operation: binding.operation, scope: binding.identity.scope)
        }
        self.admission = admission
        self.decisionRequest = decisionRequest
        self.answer = answer
    }

    public func validate(at now: MonotonicInstant) throws {
        try admission.request.validate(at: now)
        guard decisionRequest.deadline == admission.request.deadline,
              answer.requestID == decisionRequest.id,
              answer.operationID == admission.request.operation.operationID,
              answer.attemptID == admission.request.operation.attemptID,
              answer.generations == admission.request.identity.generations else {
            throw IdentityContractFailure.stale(
                operation: admission.request.operation,
                scope: admission.request.identity.scope
            )
        }
        guard answer.choice == .approve, decisionRequest.choices.contains(.approve) else {
            throw IdentityContractFailure.rejected(
                operation: admission.request.operation,
                scope: admission.request.identity.scope
            )
        }
    }

    public var description: String { "IdentityProtectedTransferApproval(<redacted>)" }
    public var debugDescription: String { description }
}

/// M06 request for one encrypted identity transfer. M06 owns destination admission and verifies
/// the live consent, identity revision, scope, generations and policy. `explicitConsent` on the
/// generic ExportProtection is necessary for M17 but is never sufficient owner consent by itself.
public struct IdentityProtectedTransferRequest: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let approval: IdentityProtectedTransferApproval
    public let protection: ExportProtection

    public var identity: IdentityReference { approval.admission.request.identity }
    public var operation: OperationIdentity { approval.admission.request.operation }
    public var purpose: IdentityProtectedTransferPurpose { approval.admission.request.purpose }
    public var destinationAdmission: IdentityProtectedDestinationAdmission { approval.admission }

    public init(approval: IdentityProtectedTransferApproval, protection: ExportProtection) throws {
        let binding = approval.admission.request
        guard protection.owner == .identities,
              protection.purpose == binding.purpose.protectionPurpose,
              protection.recipientID == binding.recipientID,
              protection.destination == binding.destination,
              protection.format == binding.format,
              protection.mode == .encrypted else {
            throw IdentityContractFailure.invalid(operation: binding.operation, scope: binding.identity.scope)
        }
        guard protection.explicitConsent else {
            throw IdentityContractFailure.rejected(operation: binding.operation, scope: binding.identity.scope)
        }
        self.approval = approval
        self.protection = protection
    }

    public func validate(at now: MonotonicInstant) throws {
        try approval.validate(at: now)
        try protection.validate(
            operation: operation,
            scope: identity.scope,
            generations: identity.generations,
            at: now
        )
        let binding = approval.admission.request
        guard protection.owner == .identities,
              protection.purpose == binding.purpose.protectionPurpose,
              protection.recipientID == binding.recipientID,
              protection.destination == binding.destination,
              protection.format == .pkcs12Identity,
              protection.mode == .encrypted,
              protection.explicitConsent else {
            throw IdentityContractFailure.stale(operation: operation, scope: identity.scope)
        }
    }

    public var description: String { "IdentityProtectedTransferRequest(<redacted>)" }
    public var debugDescription: String { description }
}

/// A disclosure for one M06-owned export decision. It contains no password or key material.
/// The owner retains the exact request and consumes its answer before authorizing an export.
public struct IdentityExportConsentPrompt: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let request: DecisionRequest
    public let admission: IdentityProtectedDestinationAdmission
    public let protection: ExportProtection

    public init(request: DecisionRequest, admission: IdentityProtectedDestinationAdmission,
                protection: ExportProtection) throws {
        let binding = admission.request
        guard binding.purpose == .portableExport,
              request.operationID == binding.operation.operationID,
              request.attemptID == binding.operation.attemptID,
              request.generations == binding.identity.generations,
              request.deadline == binding.deadline,
              request.choices == [.approve, .reject] else {
            throw IdentityContractFailure.stale(operation: binding.operation, scope: binding.identity.scope)
        }
        _ = try IdentityProtectedTransferRequest(
            approval: IdentityProtectedTransferApproval(admission: admission, decisionRequest: request,
                answer: DecisionAnswer(requestID: request.id, operationID: request.operationID,
                    attemptID: request.attemptID, generations: request.generations, choice: .approve)),
            protection: protection)
        self.request = request
        self.admission = admission
        self.protection = protection
    }

    public var description: String { "IdentityExportConsentPrompt(<redacted>)" }
    public var debugDescription: String { description }
}

/// A distinct disclosure for one protected key-copy. The policy binds the exact key,
/// protected reference, fingerprint and policy revision to the owner's pending decision.
public struct IdentityKeyCopyConsentPrompt: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let request: DecisionRequest
    public let admission: IdentityProtectedDestinationAdmission
    public let protection: ExportProtection
    public let keyPolicy: IdentityKeyExportPolicy

    public init(request: DecisionRequest, admission: IdentityProtectedDestinationAdmission,
                protection: ExportProtection, keyPolicy: IdentityKeyExportPolicy) throws {
        let binding = admission.request
        guard binding.purpose == .protectedKeyCopy,
              request.operationID == binding.operation.operationID,
              request.attemptID == binding.operation.attemptID,
              request.generations == binding.identity.generations,
              request.deadline == binding.deadline, request.choices == [.approve, .reject],
              keyPolicy.state == .exportable, keyPolicy.revision > 0,
              keyPolicy.identityID == binding.identity.identityID,
              keyPolicy.authorizedIdentityRevision <= binding.identity.identityRevision.rawValue else {
            throw IdentityContractFailure.stale(operation: binding.operation, scope: binding.identity.scope)
        }
        try keyPolicy.keyReference.validate(owner: .identities, purpose: .signingKey, scope: binding.identity.scope,
                                            generations: binding.identity.generations, protectionClass: .signingKey)
        _ = try IdentityProtectedTransferRequest(
            approval: IdentityProtectedTransferApproval(admission: admission, decisionRequest: request,
                answer: DecisionAnswer(requestID: request.id, operationID: request.operationID,
                    attemptID: request.attemptID, generations: request.generations, choice: .approve)),
            protection: protection)
        self.request = request
        self.admission = admission
        self.protection = protection
        self.keyPolicy = keyPolicy
    }

    public var description: String { "IdentityKeyCopyConsentPrompt(<redacted>)" }
    public var debugDescription: String { description }
}

/// The protected-export subset of M06. Authorization is issued by the owner after a live,
/// operation-specific decision; constructing an approval value never grants authority.
public protocol IdentityProtectedExportPort: Sendable {
    func admitProtectedDestination(_ request: IdentityProtectedDestinationRequest) async throws -> IdentityProtectedDestinationAdmission
    func authorizeProtectedTransfer(_ admission: IdentityProtectedDestinationAdmission,
        protection: ExportProtection, interaction: InteractionPolicy) async throws -> IdentityProtectedTransferRequest
    func transferProtectedIdentity(_ request: IdentityProtectedTransferRequest) async throws -> IdentityProtectedHandoffReceipt
}

public extension IdentityProtectedExportPort {
    func authorizeProtectedTransfer(_ admission: IdentityProtectedDestinationAdmission,
        protection: ExportProtection, interaction: InteractionPolicy) async throws -> IdentityProtectedTransferRequest {
        throw IdentityContractFailure.unavailable(scope: admission.request.identity.scope)
    }
}

/// Receipt returned after M06 has revalidated and completed a protected handoff using the
/// existing M17 ExportLease and protected-file output path. It carries no key or file bytes.
public struct IdentityProtectedHandoffReceipt: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let id: UUID
    public let identity: IdentityReference
    public let operation: OperationIdentity
    public let purpose: IdentityProtectedTransferPurpose
    public let destination: ExportProtection.Destination
    public let recipientID: UUID
    public let exportLeaseID: UUID
    public let completedAt: MonotonicInstant

    public init(
        id: UUID,
        request: IdentityProtectedTransferRequest,
        exportLeaseID: UUID,
        completedAt: MonotonicInstant
    ) {
        self.id = id
        self.identity = request.identity
        self.operation = request.operation
        self.purpose = request.purpose
        self.destination = request.destinationAdmission.request.destination
        self.recipientID = request.destinationAdmission.request.recipientID
        self.exportLeaseID = exportLeaseID
        self.completedAt = completedAt
    }

    public var description: String { "IdentityProtectedHandoffReceipt(<redacted>)" }
    public var debugDescription: String { description }
}

/// Exact account/team/installation partition and current durable generations to enumerate.
/// Session and device generations are intentionally excluded: this is a durable owner view.
public struct IdentityInventoryRequest: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let scope: Scope
    public let generations: ContextGenerations
    public let after: IdentityInventoryCursor?

    public init(scope: Scope, generations: ContextGenerations, after: IdentityInventoryCursor? = nil) throws {
        guard isValidIdentityInventoryBinding(scope: scope, generations: generations) else {
            throw IdentityContractFailure.invalid(scope: scope)
        }
        guard after.map({ $0.scope == scope && $0.generations == generations }) ?? true else {
            throw IdentityContractFailure.stale(scope: scope)
        }
        self.scope = scope
        self.generations = generations
        self.after = after
    }

    public var description: String { "IdentityInventoryRequest(<redacted>)" }
    public var debugDescription: String { description }
}

/// Opaque continuation owned by the M06 inventory producer. It is bound to the exact partition,
/// durable generations and collection revision; it is not a reusable authorization token.
public struct IdentityInventoryCursor: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let id: UUID
    public let scope: Scope
    public let generations: ContextGenerations
    public let inventoryRevision: IdentityInventoryRevision
    public let scannedCount: UInt64
    public let lastIdentityID: IdentityID

    public init(
        id: UUID,
        scope: Scope,
        generations: ContextGenerations,
        inventoryRevision: IdentityInventoryRevision,
        scannedCount: UInt64,
        lastIdentityID: IdentityID
    ) throws {
        guard id != Self.zeroUUID,
              scannedCount > 0,
              isValidIdentityInventoryBinding(scope: scope, generations: generations) else {
            throw IdentityContractFailure.invalid(scope: scope)
        }
        self.id = id
        self.scope = scope
        self.generations = generations
        self.inventoryRevision = inventoryRevision
        self.scannedCount = scannedCount
        self.lastIdentityID = lastIdentityID
    }

    public var description: String { "IdentityInventoryCursor(<redacted>)" }
    public var debugDescription: String { description }

    private static var zeroUUID: UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
    }
}

/// Owner-issued terminal proof that every page for this exact inventory revision was traversed.
/// This immutable value does not independently grant an operation or resource authority.
public struct IdentityInventoryAttestation: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let id: UUID
    public let scope: Scope
    public let generations: ContextGenerations
    public let inventoryRevision: IdentityInventoryRevision
    public let scannedCount: UInt64

    public init(
        id: UUID,
        scope: Scope,
        generations: ContextGenerations,
        inventoryRevision: IdentityInventoryRevision,
        scannedCount: UInt64
    ) {
        self.id = id
        self.scope = scope
        self.generations = generations
        self.inventoryRevision = inventoryRevision
        self.scannedCount = scannedCount
    }

    public var description: String { "IdentityInventoryAttestation(<redacted>)" }
    public var debugDescription: String { description }
}

public enum IdentityInventoryIssue: String, Hashable, Sendable {
    case partial
    case unavailable
    case stale
    case conflicting
    case accessDenied
    case corrupt
    case unsupported
}

public enum IdentityInventoryPageEnd: Hashable, Sendable {
    case next(IdentityInventoryCursor)
    case complete(IdentityInventoryAttestation)
    case incomplete(IdentityInventoryIssue)
}

/// Bounded, deterministic pages from one exact owner inventory. Only `.complete` attests that the
/// entire collection, including an empty collection, was traversed. Incomplete pages are not
/// accepted as a replacement for a prior complete presentation.
public struct IdentityInventoryPage: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let capacity = 128

    public let request: IdentityInventoryRequest
    public let inventoryRevision: IdentityInventoryRevision
    public let entries: [IdentityReference]
    public let end: IdentityInventoryPageEnd

    public init(
        request: IdentityInventoryRequest,
        inventoryRevision: IdentityInventoryRevision,
        entries: [IdentityReference],
        end: IdentityInventoryPageEnd
    ) throws {
        let scope = request.scope
        guard entries.count <= Self.capacity,
              Set(entries.map(\.identityID)).count == entries.count,
              zip(entries, entries.dropFirst()).allSatisfy({ pair in
                  pair.0.identityID.rawValue.uuidString < pair.1.identityID.rawValue.uuidString
              }) else {
            throw IdentityContractFailure.invalid(scope: scope)
        }
        guard entries.allSatisfy({ $0.scope == scope }) else {
            throw IdentityContractFailure.stale(scope: scope)
        }
        guard entries.allSatisfy({ $0.generations == request.generations }) else {
            throw IdentityContractFailure.stale(scope: scope)
        }
        guard entries.allSatisfy({ $0.inventoryRevision == inventoryRevision }) else {
            throw IdentityContractFailure.stale(scope: scope)
        }
        if let after = request.after {
            guard after.inventoryRevision == inventoryRevision,
                  entries.first.map({ $0.identityID.rawValue.uuidString > after.lastIdentityID.rawValue.uuidString }) ?? true else {
                throw IdentityContractFailure.stale(scope: scope)
            }
        }
        let (total, overflow) = (request.after?.scannedCount ?? 0).addingReportingOverflow(UInt64(entries.count))
        guard !overflow else { throw IdentityContractFailure.invalid(scope: scope) }
        switch end {
        case .next(let cursor):
            guard !entries.isEmpty,
                  cursor.scope == scope,
                  cursor.generations == request.generations,
                  cursor.inventoryRevision == inventoryRevision,
                  cursor.scannedCount == total,
                  cursor.lastIdentityID == entries.last?.identityID,
                  cursor.id != request.after?.id else {
                throw IdentityContractFailure.stale(scope: scope)
            }
        case .complete(let attestation):
            guard attestation.id != Self.zeroUUID,
                  attestation.scope == scope,
                  attestation.generations == request.generations,
                  attestation.inventoryRevision == inventoryRevision,
                  attestation.scannedCount == total else {
                throw IdentityContractFailure.stale(scope: scope)
            }
        case .incomplete:
            break
        }
        self.request = request
        self.inventoryRevision = inventoryRevision
        self.entries = entries
        self.end = end
    }

    public var description: String { "IdentityInventoryPage(<redacted>)" }
    public var debugDescription: String { description }

    private static var zeroUUID: UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
    }
}

public enum IdentityUse: String, CaseIterable, Hashable, Sendable {
    case appleService
    case localSigning
}

/// A caller-selected policy. It records requirements; constructing it is not evidence that
/// the identity satisfies those requirements.
public struct IdentityPolicy: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let maximumRevocationEvidenceAgeSeconds: UInt64 = 365 * 24 * 60 * 60

    public let use: IdentityUse
    public let requiresTrustedIssuer: Bool
    public let requiresPositiveRevocationEvidence: Bool
    public let maximumRevocationEvidenceAgeSeconds: UInt64?

    public init(
        use: IdentityUse,
        requiresTrustedIssuer: Bool,
        requiresPositiveRevocationEvidence: Bool,
        maximumRevocationEvidenceAgeSeconds: UInt64?
    ) throws {
        guard (requiresPositiveRevocationEvidence == (maximumRevocationEvidenceAgeSeconds != nil)),
              maximumRevocationEvidenceAgeSeconds.map({ (1...Self.maximumRevocationEvidenceAgeSeconds).contains($0) }) ?? true else {
            throw IdentityContractFailure.invalid()
        }
        self.use = use
        self.requiresTrustedIssuer = requiresTrustedIssuer
        self.requiresPositiveRevocationEvidence = requiresPositiveRevocationEvidence
        self.maximumRevocationEvidenceAgeSeconds = maximumRevocationEvidenceAgeSeconds
    }

    /// A current M06 observation can supply the evidence for this selection. The inventory
    /// report remains immutable. Callers must still bind the observation to the selected inventory row.
    public func validate(_ report: IdentityReport, at now: Date,
                         statusEvidence: CertificateStatusEvidence? = nil) throws {
        let lifecycleAllowsUse: Bool
        switch (use, report.lifecycleStatus) {
        case (.appleService, .active), (.localSigning, .active), (.localSigning, .retainedLocalOnly):
            lifecycleAllowsUse = true
        default:
            lifecycleAllowsUse = false
        }
        guard lifecycleAllowsUse,
              report.keyAvailability == .available,
              report.keyCorrespondence == .verified,
              report.certificate.validity.notBefore <= now,
              now < report.certificate.validity.notAfter,
              report.observedAt <= now else {
            throw IdentityContractFailure.stale(scope: report.scope)
        }
        if use == .appleService, report.signingKey.accountTeam == nil {
            throw IdentityContractFailure.stale(scope: report.scope)
        }
        if requiresTrustedIssuer, report.certificate.issuerTrust != .trusted {
            throw IdentityContractFailure.invalid(scope: report.scope)
        }
        let storedStatus = report.certificate.revocation
        guard storedStatus.status != .revoked else {
            throw IdentityContractFailure.stale(scope: report.scope)
        }
        let status: CertificateRevocationStatus
        let observationTime: Date?
        let level: EvidenceLevel?
        if let statusEvidence {
            guard statusEvidence.identity.identityID == report.identityID,
                  statusEvidence.identity.scope == report.scope,
                  statusEvidence.identity.generations == report.generations,
                  statusEvidence.identity.identityRevision == report.revision,
                  statusEvidence.certificateID == report.certificate.certificateID,
                  statusEvidence.status != .revoked else {
                throw IdentityContractFailure.stale(scope: report.scope)
            }
            if requiresPositiveRevocationEvidence, statusEvidence.platformValidUntil.map({ now < $0 }) != true {
                throw IdentityContractFailure.stale(scope: report.scope)
            }
            status = statusEvidence.status
            observationTime = statusEvidence.observedAt
            level = statusEvidence.evidenceLevel
        } else {
            status = storedStatus.status
            observationTime = storedStatus.observedAt
            level = storedStatus.evidenceLevel
        }
        if requiresPositiveRevocationEvidence {
            guard status == .good, let level, level != .claim,
                  let observationTime, let maximumAge = maximumRevocationEvidenceAgeSeconds,
                  observationTime <= now, now.timeIntervalSince(observationTime) <= TimeInterval(maximumAge) else {
                throw IdentityContractFailure.stale(scope: report.scope)
            }
        }
    }

    public var description: String { "IdentityPolicy(<redacted>)" }
    public var debugDescription: String { description }
}

/// A frozen certificate/key selection. Exact certificate and key fingerprints are both required;
/// neither a serial number nor a certificate by itself grants signing authority.
public struct IdentitySelection: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let identityID: IdentityID
    public let signingKey: SigningIdentityKey
    public let keyOwner: KeyOwnerScope
    public let keyGenerations: ContextGenerations
    public let policy: IdentityPolicy

    public init(
        identityID: IdentityID,
        signingKey: SigningIdentityKey,
        keyOwner: KeyOwnerScope,
        keyGenerations: ContextGenerations,
        policy: IdentityPolicy
    ) throws {
        try validateIdentityKeyOwnerBinding(
            keyOwner,
            signingKey: signingKey,
            generations: keyGenerations
        )
        self.identityID = identityID
        self.signingKey = signingKey
        self.keyOwner = keyOwner
        self.keyGenerations = keyGenerations
        self.policy = policy
    }

    public func validate(context: FrozenContext) throws {
        if Task.isCancelled {
            throw IdentityContractFailure.cancelled(scope: context.scope)
        }
        try validateKeyOwner(keyOwner, signingKey: signingKey, scope: context.scope)
        if let accountID = context.scope.accountID {
            let identityAccountID: AccountID?
            switch keyOwner {
            case .installation:
                identityAccountID = nil
            case .account(let ownerAccountID):
                identityAccountID = ownerAccountID
            case .team(let accountTeam):
                identityAccountID = accountTeam.accountID
            }
            guard identityAccountID == accountID else {
                throw IdentityContractFailure.stale(scope: context.scope)
            }
        }
        if let teamID = context.scope.teamID,
           signingKey.accountTeam?.appleTeamID != teamID {
            throw IdentityContractFailure.stale(scope: context.scope)
        }
        if let accountGeneration = context.generations.account,
           keyGenerations.account != accountGeneration {
            throw IdentityContractFailure.stale(scope: context.scope)
        }
        if let teamGeneration = context.generations.team,
           keyGenerations.team != teamGeneration {
            throw IdentityContractFailure.stale(scope: context.scope)
        }
        if policy.use == .appleService {
            guard let accountTeam = signingKey.accountTeam,
                  context.scope.accountID == accountTeam.accountID,
                  context.scope.teamID == accountTeam.appleTeamID,
                  context.generations.account != nil,
                  context.generations.session != nil,
                  context.generations.team != nil else {
                throw IdentityContractFailure.stale(scope: context.scope)
            }
        }
    }

    public var description: String { "IdentitySelection(<redacted>)" }
    public var debugDescription: String { description }
}

public struct IdentityAcquisition: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let operation: OperationIdentity
    public let scope: AccountTeamScope
    public let keyOwner: KeyOwnerScope
    public let deadline: MonotonicDeadline

    public init(
        operation: OperationIdentity,
        scope: AccountTeamScope,
        keyOwner: KeyOwnerScope,
        deadline: MonotonicDeadline
    ) throws {
        guard let teamID = scope.teamID, isSafeIdentityTeam(teamID) else {
            throw IdentityContractFailure.invalid(operation: operation, scope: scope.scope)
        }
        switch keyOwner {
        case .account(let accountID) where accountID == scope.accountID:
            break
        case .team(let accountTeam) where accountTeam.accountID == scope.accountID
            && accountTeam.appleTeamID == teamID:
            break
        default:
            throw IdentityContractFailure.stale(operation: operation, scope: scope.scope)
        }
        self.operation = operation
        self.scope = scope
        self.keyOwner = keyOwner
        self.deadline = deadline
    }

    public func validate(session: SessionLease, at now: MonotonicInstant) throws {
        if Task.isCancelled { throw IdentityContractFailure.cancelled(operation: operation, scope: scope.scope) }
        guard !deadline.isExpired(at: now) else {
            throw IdentityContractFailure.expired(operation: operation, scope: scope.scope)
        }
        try session.validate(scope: scope, purpose: .signingIdentity, at: now)
        guard deadline.instant <= session.deadline.instant else {
            throw IdentityContractFailure.invalid(operation: operation, scope: scope.scope)
        }
    }

    public var description: String { "IdentityAcquisition(<redacted>)" }
    public var debugDescription: String { description }
}

public struct CertificateValidity: Hashable, Sendable {
    public let notBefore: Date
    public let notAfter: Date

    public init(notBefore: Date, notAfter: Date) throws {
        guard notBefore.timeIntervalSince1970.isFinite,
              notAfter.timeIntervalSince1970.isFinite,
              notBefore < notAfter else { throw IdentityContractFailure.invalid() }
        self.notBefore = notBefore
        self.notAfter = notAfter
    }

    public func contains(_ date: Date) -> Bool {
        notBefore <= date && date < notAfter
    }
}

/// Bounded X.509 name text for display and inspection. It is not a trust decision.
public struct CertificateDistinguishedName: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let rawValue: String

    public init(rawValue: String) throws {
        guard !rawValue.isEmpty,
              rawValue.utf8.count <= 512,
              !rawValue.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw IdentityContractFailure.invalid()
        }
        self.rawValue = rawValue
    }

    public var description: String { "CertificateDistinguishedName(<redacted>)" }
    public var debugDescription: String { description }
}

public enum IdentityKeyAvailability: String, CaseIterable, Hashable, Sendable {
    case available
    case missing
    case locked
    case unknown
}

/// Owner observation of signing-identity lifecycle, separate from certificate trust and key
/// availability. A retained identity is usable locally only under an explicit local policy.
public enum IdentityLifecycleStatus: String, CaseIterable, Hashable, Sendable {
    case active
    case retainedLocalOnly
    case unavailable
    case revoked
    case expired
    case deleted
    case unknown
}

public enum IdentityKeyCorrespondence: String, CaseIterable, Hashable, Sendable {
    case verified
    case mismatch
    case unknown
}

public enum IdentityIssuerTrust: String, CaseIterable, Hashable, Sendable {
    case trusted
    case untrusted
    case unknown
}

public enum CertificateRevocationStatus: String, CaseIterable, Hashable, Sendable {
    case good
    case revoked
    case unknown
    case unavailable
}

/// Redacted evidence metadata only; raw OCSP, certificate and backend responses remain outside Domain.
public struct CertificateRevocationEvidence: Hashable, Sendable {
    public let status: CertificateRevocationStatus
    public let evidenceLevel: EvidenceLevel?
    public let observedAt: Date?

    public init(
        status: CertificateRevocationStatus,
        evidenceLevel: EvidenceLevel?,
        observedAt: Date?
    ) throws {
        let hasObservation = evidenceLevel != nil && observedAt != nil
        let requiresObservation = status == .good || status == .revoked
        let hasNoObservation = evidenceLevel == nil && observedAt == nil
        guard (requiresObservation && hasObservation) || (!requiresObservation && hasNoObservation) else {
            throw IdentityContractFailure.invalid()
        }
        if let observedAt, !observedAt.timeIntervalSince1970.isFinite {
            throw IdentityContractFailure.invalid()
        }
        self.status = status
        self.evidenceLevel = evidenceLevel
        self.observedAt = observedAt
    }
}

/// A next step for a transient certificate-status observation. These are recovery hints only;
/// none of them changes M06 identity state or authorizes signing.
public enum CertificateStatusNextAction: String, CaseIterable, Hashable, Sendable {
    case retryWhenAvailable
    case inspectIdentity
    case replaceCertificate
}

/// Transient authenticated certificate-status evidence. This value is returned to the caller and
/// is deliberately not part of IdentityReport persistence. Raw OCSP responses and Security
/// diagnostics remain inside Infrastructure.
public struct CertificateStatusEvidence: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let identity: IdentityReference
    public let certificateID: CertificateID
    public let status: CertificateRevocationStatus
    public let evidenceLevel: EvidenceLevel?
    public let observedAt: Date?
    public let platformValidUntil: Date?
    public let nextAction: CertificateStatusNextAction?

    public init(
        identity: IdentityReference,
        certificateID: CertificateID,
        status: CertificateRevocationStatus,
        evidenceLevel: EvidenceLevel?,
        observedAt: Date?,
        platformValidUntil: Date?,
        nextAction: CertificateStatusNextAction?
    ) throws {
        let hasAuthenticatedObservation = evidenceLevel == .cryptographicallyVerified
            && observedAt?.timeIntervalSince1970.isFinite == true
        let hasNoObservation = evidenceLevel == nil && observedAt == nil && platformValidUntil == nil
        let validUntilIsFinite = platformValidUntil.map { $0.timeIntervalSince1970.isFinite } ?? true
        switch status {
        case .good:
            guard hasAuthenticatedObservation,
                  let observedAt,
                  let platformValidUntil,
                  platformValidUntil.timeIntervalSince1970.isFinite,
                  observedAt <= platformValidUntil,
                  nextAction == nil else {
                throw IdentityContractFailure.invalid(scope: identity.scope)
            }
        case .revoked:
            guard let observedAt, let platformValidUntil else {
                throw IdentityContractFailure.invalid(scope: identity.scope)
            }
            guard hasAuthenticatedObservation,
                  validUntilIsFinite,
                  observedAt <= platformValidUntil,
                  nextAction == .replaceCertificate else {
                throw IdentityContractFailure.invalid(scope: identity.scope)
            }
        case .unknown:
            guard hasNoObservation, nextAction != nil else {
                throw IdentityContractFailure.invalid(scope: identity.scope)
            }
        case .unavailable:
            guard hasNoObservation, nextAction == .retryWhenAvailable else {
                throw IdentityContractFailure.invalid(scope: identity.scope)
            }
        }
        self.identity = identity
        self.certificateID = certificateID
        self.status = status
        self.evidenceLevel = evidenceLevel
        self.observedAt = observedAt
        self.platformValidUntil = platformValidUntil
        self.nextAction = nextAction
    }

    public var description: String { "CertificateStatusEvidence(<redacted>)" }
    public var debugDescription: String { description }
}

/// Exact input to the platform-backed certificate-status evaluator. M06 supplies certificate
/// material only after checking the identity binding; the evaluator returns metadata, never DER
/// or the raw OCSP response.
public struct CertificateStatusEvaluationRequest: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let material: IdentityCertificateMaterialRead
    public let operation: OperationIdentity
    public let deadline: MonotonicDeadline
    public let requestedAt: Date

    public init(
        material: IdentityCertificateMaterialRead,
        operation: OperationIdentity,
        deadline: MonotonicDeadline,
        requestedAt: Date
    ) throws {
        guard requestedAt.timeIntervalSince1970.isFinite else {
            throw IdentityContractFailure.invalid(operation: operation, scope: material.identity.scope)
        }
        self.material = material
        self.operation = operation
        self.deadline = deadline
        self.requestedAt = requestedAt
    }

    public func validate(at now: MonotonicInstant) throws {
        guard !Task.isCancelled else {
            throw IdentityContractFailure.cancelled(operation: operation, scope: material.identity.scope)
        }
        guard !deadline.isExpired(at: now) else {
            throw IdentityContractFailure.expired(operation: operation, scope: material.identity.scope)
        }
    }

    public var description: String { "CertificateStatusEvaluationRequest(<redacted>)" }
    public var debugDescription: String { description }
}

/// Infrastructure uses the operating-system trust implementation and returns only a redacted,
/// identity-bound status result. Workflows cannot parse OCSP or choose trust anchors.
public protocol CertificateStatusEvaluationPort: Sendable {
    func evaluateCertificateStatus(
        _ request: CertificateStatusEvaluationRequest
    ) async throws -> CertificateStatusEvidence
}

/// Public certificate metadata stays distinct from the private-key reference and signing-identity
/// binding. Certificate DER bytes remain protected in the owning adapter.
public struct CertificateMetadata: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let certificateID: CertificateID
    public let publicKeyFingerprint: PublicKeyFingerprint
    public let subject: CertificateDistinguishedName?
    public let issuer: CertificateDistinguishedName?
    public let teamClaim: AccountTeamKey?
    public let remoteCertificateID: AppleResourceID?
    public let validity: CertificateValidity
    public let issuerTrust: IdentityIssuerTrust
    public let revocation: CertificateRevocationEvidence

    public init(
        certificateID: CertificateID,
        publicKeyFingerprint: PublicKeyFingerprint,
        subject: CertificateDistinguishedName?,
        issuer: CertificateDistinguishedName?,
        teamClaim: AccountTeamKey?,
        remoteCertificateID: AppleResourceID?,
        validity: CertificateValidity,
        issuerTrust: IdentityIssuerTrust,
        revocation: CertificateRevocationEvidence
    ) throws {
        if let teamClaim, !isSafeIdentityTeam(teamClaim.appleTeamID) {
            throw IdentityContractFailure.invalid()
        }
        if let remoteCertificateID {
            let bytes = remoteCertificateID.rawValue.utf8
            guard (1...128).contains(bytes.count), bytes.allSatisfy({
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                    || $0 == 45 || $0 == 46 || $0 == 58 || $0 == 95
            }) else {
                throw IdentityContractFailure.invalid()
            }
        }
        self.certificateID = certificateID
        self.publicKeyFingerprint = publicKeyFingerprint
        self.subject = subject
        self.issuer = issuer
        self.teamClaim = teamClaim
        self.remoteCertificateID = remoteCertificateID
        self.validity = validity
        self.issuerTrust = issuerTrust
        self.revocation = revocation
    }

    public var description: String { "CertificateMetadata(<redacted>)" }
    public var debugDescription: String { description }
}

public enum ProfileMembershipStatus: String, CaseIterable, Hashable, Sendable {
    case unknown
    case none
    case present
}

/// M07 profile references are observations, never an authorization decision owned by M06.
public struct IdentityProfileMembership: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let maximumProfiles = 256

    public let status: ProfileMembershipStatus
    public let profileIDs: [ProfileID]

    public init(status: ProfileMembershipStatus, profileIDs: [ProfileID]) throws {
        guard profileIDs.count <= Self.maximumProfiles,
              Set(profileIDs).count == profileIDs.count,
              (status == .present) == !profileIDs.isEmpty,
              status != .unknown || profileIDs.isEmpty else {
            throw IdentityContractFailure.invalid()
        }
        self.status = status
        self.profileIDs = profileIDs.sorted { $0.digest.hex < $1.digest.hex }
    }

    public var description: String { "IdentityProfileMembership(<redacted>)" }
    public var debugDescription: String { description }
}

/// Immutable last-good inspection result. A partial, stale or failed read must not replace it.
public struct IdentityReport: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let identityID: IdentityID
    public let signingKey: SigningIdentityKey
    public let keyOwner: KeyOwnerScope
    public let scope: Scope
    public let generations: ContextGenerations
    public let revision: IdentityRevision
    public let lifecycleStatus: IdentityLifecycleStatus
    public let keyAvailability: IdentityKeyAvailability
    public let keyCorrespondence: IdentityKeyCorrespondence
    public let certificate: CertificateMetadata
    public let profileMembership: IdentityProfileMembership
    public let observedAt: Date

    public init(
        identityID: IdentityID,
        signingKey: SigningIdentityKey,
        keyOwner: KeyOwnerScope,
        scope: Scope,
        generations: ContextGenerations,
        revision: IdentityRevision,
        lifecycleStatus: IdentityLifecycleStatus,
        keyAvailability: IdentityKeyAvailability,
        keyCorrespondence: IdentityKeyCorrespondence,
        certificate: CertificateMetadata,
        profileMembership: IdentityProfileMembership,
        observedAt: Date
    ) throws {
        try validateIdentityKeyOwnerBinding(
            keyOwner,
            signingKey: signingKey,
            generations: generations
        )
        try validateKeyOwner(keyOwner, signingKey: signingKey, scope: scope)
        guard signingKey.certificateID == certificate.certificateID,
              signingKey.publicKeyFingerprint == certificate.publicKeyFingerprint,
              certificate.teamClaim == nil || certificate.teamClaim == signingKey.accountTeam,
              observedAt.timeIntervalSince1970.isFinite,
              (scope.accountID == nil) == (generations.account == nil),
              (scope.teamID == nil) == (generations.team == nil) else {
            throw IdentityContractFailure.invalid(scope: scope)
        }
        self.identityID = identityID
        self.signingKey = signingKey
        self.keyOwner = keyOwner
        self.scope = scope
        self.generations = generations
        self.revision = revision
        self.lifecycleStatus = lifecycleStatus
        self.keyAvailability = keyAvailability
        self.keyCorrespondence = keyCorrespondence
        self.certificate = certificate
        self.profileMembership = profileMembership
        self.observedAt = observedAt
    }

    /// Rebuilds the same report at a new revision without changing its identity or material.
    public func revised(to revision: IdentityRevision) throws -> IdentityReport {
        try IdentityReport(identityID: identityID, signingKey: signingKey, keyOwner: keyOwner,
            scope: scope, generations: generations, revision: revision, lifecycleStatus: lifecycleStatus,
            keyAvailability: keyAvailability, keyCorrespondence: keyCorrespondence, certificate: certificate,
            profileMembership: profileMembership, observedAt: observedAt)
    }

    public func validate(selection: IdentitySelection, policy: IdentityPolicy, at now: Date,
                         statusEvidence: CertificateStatusEvidence? = nil) throws {
        guard identityID == selection.identityID,
              signingKey == selection.signingKey,
              keyOwner == selection.keyOwner,
              generations.account == selection.keyGenerations.account,
              generations.team == selection.keyGenerations.team else {
            throw IdentityContractFailure.stale(scope: scope)
        }
        try policy.validate(self, at: now, statusEvidence: statusEvidence)
    }

    public var description: String { "IdentityReport(<redacted>)" }
    public var debugDescription: String { description }
}

/// Owner policy is independent of intrinsic key capability and of consent for an export.
/// A missing policy on a historical binding is unestablished.
public enum IdentityKeyExportability: String, Codable, Hashable, Sendable {
    case unestablished
    case nonExportable
    case exportable
}

/// The exact M06 decision persisted alongside its key. It is not a bearer capability.
public struct IdentityKeyExportPolicy: Codable, Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let state: IdentityKeyExportability
    public let revision: UInt64
    public let identityID: IdentityID
    public let signingKey: SigningIdentityKey
    public let keyOwner: KeyOwnerScope
    public let keyReference: SecretRef
    public let authorizedIdentityRevision: UInt64

    public init(state: IdentityKeyExportability, revision: UInt64, identity: IdentityReport, keyReference: SecretRef) throws {
        guard state != .unestablished, revision > 0 else { throw IdentityContractFailure.invalid(scope: identity.scope) }
        self.state = state
        self.revision = revision
        self.identityID = identity.identityID
        self.signingKey = identity.signingKey
        self.keyOwner = identity.keyOwner
        self.keyReference = keyReference
        self.authorizedIdentityRevision = identity.revision.rawValue
        try validate(identity: identity, keyReference: keyReference)
    }

    public func validate(identity: IdentityReport, keyReference: SecretRef) throws {
        guard state != .unestablished, revision > 0, authorizedIdentityRevision > 0,
              authorizedIdentityRevision <= identity.revision.rawValue,
              identityID == identity.identityID, signingKey == identity.signingKey,
              keyOwner == identity.keyOwner, self.keyReference == keyReference,
              keyReference.scope == identity.scope, keyReference.generations == identity.generations else {
            throw IdentityContractFailure.stale(scope: identity.scope)
        }
    }

    public var description: String { "IdentityKeyExportPolicy(<redacted>)" }
    public var debugDescription: String { description }
}

/// A separate M06 policy-change request. An export consent cannot satisfy this request.
public struct IdentityExportabilityChange: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let identity: IdentityReference
    public let operation: OperationIdentity
    public let state: IdentityKeyExportability
    public let ownerScope: AccountTeamScope
    public let deadline: MonotonicDeadline

    public init(identity: IdentityReference, operation: OperationIdentity, state: IdentityKeyExportability,
                ownerScope: AccountTeamScope, deadline: MonotonicDeadline) throws {
        guard state != .unestablished, ownerScope.scope == identity.scope,
              ownerScope.generations.account == identity.generations.account,
              ownerScope.generations.team == identity.generations.team,
              ownerScope.generations.session != nil else {
            throw IdentityContractFailure.invalid(operation: operation, scope: identity.scope)
        }
        self.identity = identity
        self.operation = operation
        self.state = state
        self.ownerScope = ownerScope
        self.deadline = deadline
    }

    public var description: String { "IdentityExportabilityChange(<redacted>)" }
    public var debugDescription: String { description }
}

public struct IdentityExportabilityConsentPrompt: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let request: DecisionRequest
    public let change: IdentityExportabilityChange
    public let keyReference: SecretRef
    public let priorPolicyRevision: UInt64

    public init(request: DecisionRequest, change: IdentityExportabilityChange, keyReference: SecretRef,
                priorPolicyRevision: UInt64) throws {
        guard request.operationID == change.operation.operationID, request.attemptID == change.operation.attemptID,
              request.generations == change.ownerScope.generations, request.deadline == change.deadline,
              request.choices == [.approve, .reject] else {
            throw IdentityContractFailure.stale(operation: change.operation, scope: change.identity.scope)
        }
        try keyReference.validate(owner: .identities, purpose: .signingKey, scope: change.identity.scope,
                                  generations: change.identity.generations, protectionClass: .signingKey)
        self.request = request
        self.change = change
        self.keyReference = keyReference
        self.priorPolicyRevision = priorPolicyRevision
    }

    public var description: String { "IdentityExportabilityConsentPrompt(<redacted>)" }
    public var debugDescription: String { description }
}

/// Private M06-to-M17 persistence binding for one identity's protected signing key.
/// `IdentityReport` intentionally remains free of vault references; this record keeps the exact
/// SecretRef beside that report in the same owner transaction. It contains no key bytes and is
/// not signing authority. M06 must still revalidate current identity and vault state before use.
public struct IdentityKeyBindingRecord: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let identity: IdentityReport
    public let keyReference: SecretRef
    public let certificateMaterialReference: SecretRef?
    public let exportPolicy: IdentityKeyExportPolicy?

    public var exportability: IdentityKeyExportability { exportPolicy?.state ?? .unestablished }

    public init(
        identity: IdentityReport,
        keyReference: SecretRef,
        certificateMaterialReference: SecretRef? = nil,
        exportPolicy: IdentityKeyExportPolicy? = nil
    ) throws {
        try keyReference.validate(
            owner: .identities,
            purpose: .signingKey,
            scope: identity.scope,
            generations: identity.generations,
            protectionClass: .signingKey
        )
        if let certificateMaterialReference {
            try certificateMaterialReference.validate(
                owner: .identities,
                purpose: .identityCertificateMaterial,
                scope: identity.scope,
                generations: identity.generations,
                protectionClass: .identityCertificateMaterial
            )
        }
        self.identity = identity
        self.keyReference = keyReference
        try exportPolicy?.validate(identity: identity, keyReference: keyReference)
        self.certificateMaterialReference = certificateMaterialReference
        self.exportPolicy = exportPolicy
    }

    public var description: String { "IdentityKeyBindingRecord(<redacted>)" }
    public var debugDescription: String { description }
}

/// Short-lived, operation-bound borrowing capability. It contains a SecretRef only; private-key
/// bytes, handles, pointers and Codable representations never cross the Domain boundary. A signer
/// retains the lease until its key borrow drains; cancellation does not authorize early release.
public struct SigningLease: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let selection: IdentitySelection
    public let keyReference: SecretRef
    public let operation: OperationIdentity
    public let context: FrozenContext
    public let deadline: MonotonicDeadline

    public init(
        selection: IdentitySelection,
        keyReference: SecretRef,
        operation: OperationIdentity,
        context: FrozenContext,
        deadline: MonotonicDeadline,
        issuedAt now: MonotonicInstant
    ) throws {
        try selection.validate(context: context)
        guard context.operationID == operation.operationID else {
            throw IdentityContractFailure.stale(operation: operation, scope: context.scope)
        }
        guard !deadline.isExpired(at: now) else {
            throw IdentityContractFailure.expired(operation: operation, scope: context.scope)
        }
        let expectedScope = try protectedIdentityScope(
            installationID: context.scope.installationID,
            owner: selection.keyOwner
        )
        try keyReference.validate(
            owner: .identities,
            purpose: .signingKey,
            scope: expectedScope,
            generations: selection.keyGenerations,
            protectionClass: .signingKey
        )
        self.selection = selection
        self.keyReference = keyReference
        self.operation = operation
        self.context = context
        self.deadline = deadline
    }

    public func validate(
        selection expectedSelection: IdentitySelection,
        operation expectedOperation: OperationIdentity,
        context expectedContext: FrozenContext,
        at now: MonotonicInstant
    ) throws {
        if Task.isCancelled {
            throw IdentityContractFailure.cancelled(operation: operation, scope: context.scope)
        }
        guard !deadline.isExpired(at: now) else {
            throw IdentityContractFailure.expired(operation: operation, scope: context.scope)
        }
        guard selection == expectedSelection,
              operation == expectedOperation,
              context == expectedContext,
              context.operationID == operation.operationID else {
            throw IdentityContractFailure.stale(operation: expectedOperation, scope: expectedContext.scope)
        }
        try selection.validate(context: context)
        try keyReference.validate(
            owner: .identities,
            purpose: .signingKey,
            scope: protectedIdentityScope(installationID: context.scope.installationID, owner: selection.keyOwner),
            generations: selection.keyGenerations,
            protectionClass: .signingKey
        )
    }

    public var description: String { "SigningLease(<redacted>)" }
    public var debugDescription: String { description }
}

/// Owner-specific preconditions joined to the shared write-ahead effect identity. Adapters
/// validate this value before submitting a remote revocation.
public struct IdentityEffectPrecondition: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let operation: OperationIdentity
    public let effectID: EffectID
    public let identityID: IdentityID
    public let signingKey: SigningIdentityKey
    public let scope: AccountTeamScope
    public let revision: IdentityRevision
    public let priorStateDigest: SHA256Digest
    public let desiredStateDigest: SHA256Digest
    public let deadline: MonotonicDeadline

    public init(
        operation: OperationIdentity,
        effectID: EffectID,
        identityID: IdentityID,
        signingKey: SigningIdentityKey,
        scope: AccountTeamScope,
        revision: IdentityRevision,
        priorStateDigest: SHA256Digest,
        desiredStateDigest: SHA256Digest,
        deadline: MonotonicDeadline
    ) throws {
        guard let teamID = scope.teamID,
              signingKey.accountTeam == AccountTeamKey(accountID: scope.accountID, appleTeamID: teamID),
              isSafeIdentityTeam(teamID) else {
            throw IdentityContractFailure.invalid(operation: operation, scope: scope.scope)
        }
        self.operation = operation
        self.effectID = effectID
        self.identityID = identityID
        self.signingKey = signingKey
        self.scope = scope
        self.revision = revision
        self.priorStateDigest = priorStateDigest
        self.desiredStateDigest = desiredStateDigest
        self.deadline = deadline
    }

    public func validate(session: SessionLease, effect: EffectIntent, at now: MonotonicInstant) throws {
        if Task.isCancelled { throw IdentityContractFailure.cancelled(operation: operation, scope: scope.scope) }
        guard !deadline.isExpired(at: now) else {
            throw IdentityContractFailure.expired(operation: operation, scope: scope.scope)
        }
        try session.validate(scope: scope, purpose: .signingIdentity, at: now)
        let team = AccountTeamKey(accountID: scope.accountID, appleTeamID: scope.teamID!)
        let expectedSubjects: Set<EvidenceSubjectID> = [.team(team), .certificate(signingKey.certificateID)]
        guard deadline.instant <= session.deadline.instant,
              effect.operationID == operation.operationID,
              effect.attemptID == operation.attemptID,
              effect.effectID == effectID,
              effect.kind == .portalMutation,
              effect.scope == scope.scope,
              effect.generations == scope.generations,
              effect.subjectIDs.count == 2,
              Set(effect.subjectIDs) == expectedSubjects,
              effect.priorDigest == priorStateDigest,
              effect.desiredDigest == desiredStateDigest,
              effect.deadline == deadline,
              effect.requiresObservation else {
            throw IdentityContractFailure.stale(operation: operation, scope: scope.scope)
        }
    }

    public var description: String { "IdentityEffectPrecondition(<redacted>)" }
    public var debugDescription: String { description }
}

public enum IdentityRevocationOutcome: String, CaseIterable, Hashable, Sendable {
    case revoked
    case unknown
}

/// Exact outcome of an identity revocation effect. Unknown and partial outcomes require
/// reconciliation and cannot be treated as a successful revocation.
public struct IdentityReceipt: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let precondition: IdentityEffectPrecondition
    public let effectReceipt: EffectReceipt
    public let outcome: IdentityRevocationOutcome

    public var certainty: EffectCertainty { effectReceipt.certainty }
    public var requiresReconciliation: Bool { certainty == .partial || certainty == .unknown }

    public init(
        precondition: IdentityEffectPrecondition,
        effect: EffectIntent,
        effectReceipt: EffectReceipt,
        outcome: IdentityRevocationOutcome
    ) throws {
        let team = AccountTeamKey(accountID: precondition.scope.accountID, appleTeamID: precondition.scope.teamID!)
        let expectedSubjects: Set<EvidenceSubjectID> = [.team(team), .certificate(precondition.signingKey.certificateID)]
        guard effect.operationID == precondition.operation.operationID,
              effect.attemptID == precondition.operation.attemptID,
              effect.effectID == precondition.effectID,
              effect.scope == precondition.scope.scope,
              effect.generations == precondition.scope.generations,
              effect.kind == .portalMutation,
              effect.subjectIDs.count == 2,
              Set(effect.subjectIDs) == expectedSubjects,
              effect.priorDigest == precondition.priorStateDigest,
              effect.desiredDigest == precondition.desiredStateDigest,
              effect.deadline == precondition.deadline,
              effect.requiresObservation,
              effectReceipt.operationID == effect.operationID,
              effectReceipt.effectID == effect.effectID,
              effectReceipt.scope == effect.scope,
              effectReceipt.generations == effect.generations,
              effectReceipt.subjectIDs == effect.subjectIDs,
              effectReceipt.evidence.expectedDigest == effect.desiredDigest,
              effectReceipt.certainty == .confirmed || effectReceipt.certainty == .partial
                  || effectReceipt.certainty == .unknown,
              (effectReceipt.certainty == .confirmed) == (outcome == .revoked),
              effectReceipt.certainty == .confirmed
                  ? effectReceipt.evidence.actualDigest == effect.desiredDigest
                  : effectReceipt.evidence.actualDigest != effect.desiredDigest else {
            throw IdentityContractFailure.stale(operation: precondition.operation, scope: precondition.scope.scope)
        }
        self.precondition = precondition
        self.effectReceipt = effectReceipt
        self.outcome = outcome
    }

    public var description: String { "IdentityReceipt(<redacted>)" }
    public var debugDescription: String { description }
}

public enum IdentityImportFormat: String, CaseIterable, Hashable, Sendable {
    case pkcs12
}

/// Explicitly disclosed compatibility risks detected in one exact PKCS#12 container.
/// A risk is a user-visible warning, never a request to weaken validation or export policy.
public enum IdentityImportRisk: String, CaseIterable, Hashable, Codable, Sendable {
    case missingMacData
    case plaintextKeyBag
    case emptyPassword
    case sha1Protection
    /// A MAC or PBKDF2 derivation below the approved modern work factor.
    case reducedProtection
    /// AES-128-CBC is admitted only as an explicitly acknowledged legacy import.
    case aes128Protection
    case tripleDESProtection
    case rc2_40Protection
}

/// Redacted source evidence produced by the bounded PKCS#12 admission scanner.
public struct IdentityImportEvidence: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let inputDigest: SHA256Digest
    public let risks: Set<IdentityImportRisk>

    public init(inputDigest: SHA256Digest, risks: Set<IdentityImportRisk>) {
        self.inputDigest = inputDigest
        self.risks = risks
    }

    public var description: String { "IdentityImportEvidence(<redacted>)" }
    public var debugDescription: String { description }
}

/// A transient per-import disclosure for the existing DecisionPort. The UI can render every
/// detected risk but receives neither source bytes nor a reusable authorization. M06 still
/// validates and consumes the matching DecisionID against its live import attempt.
public struct IdentityImportRiskPrompt: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let request: DecisionRequest
    public let inputDigest: SHA256Digest
    public let risks: Set<IdentityImportRisk>
    public let operation: OperationIdentity
    public let candidateID: UUID
    public let candidateRevision: IdentityCandidateRevision
    public let scope: Scope
    public let generations: ContextGenerations

    public init(request: DecisionRequest, candidate: IdentityCandidate) throws {
        guard candidate.origin == .imported,
              let evidence = candidate.importEvidence,
              !evidence.risks.isEmpty,
              request.operationID == candidate.operation.operationID,
              request.attemptID == candidate.operation.attemptID,
              request.generations == candidate.generations,
              request.deadline.instant <= candidate.deadline.instant,
              request.choices == [.approve, .reject] else {
            throw IdentityContractFailure.invalid(operation: candidate.operation, scope: candidate.scope)
        }
        self.request = request
        inputDigest = evidence.inputDigest
        risks = evidence.risks
        operation = candidate.operation
        candidateID = candidate.id
        candidateRevision = candidate.revision
        scope = candidate.scope
        generations = candidate.generations
    }

    public var description: String { "IdentityImportRiskPrompt(<redacted>)" }
    public var debugDescription: String { description }
}

/// Acknowledges every warning for one exact staged import candidate. The existing M06 decision
/// ID is consumed once by the owner as part of the identity lifecycle transition; this value is
/// evidence for that transition, not an independent authorization registry.
public struct IdentityImportRiskAcknowledgement: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let decisionID: DecisionID
    public let inputDigest: SHA256Digest
    public let operation: OperationIdentity
    public let candidateID: UUID
    public let candidateRevision: IdentityCandidateRevision
    public let scope: Scope
    public let generations: ContextGenerations
    public let risks: Set<IdentityImportRisk>
    public let deadline: MonotonicDeadline

    public init(
        decisionID: DecisionID,
        inputDigest: SHA256Digest,
        operation: OperationIdentity,
        candidateID: UUID,
        candidateRevision: IdentityCandidateRevision,
        scope: Scope,
        generations: ContextGenerations,
        risks: Set<IdentityImportRisk>,
        deadline: MonotonicDeadline
    ) throws {
        guard !risks.isEmpty else { throw IdentityContractFailure.invalid(operation: operation, scope: scope) }
        self.decisionID = decisionID
        self.inputDigest = inputDigest
        self.operation = operation
        self.candidateID = candidateID
        self.candidateRevision = candidateRevision
        self.scope = scope
        self.generations = generations
        self.risks = risks
        self.deadline = deadline
    }

    public var description: String { "IdentityImportRiskAcknowledgement(<redacted>)" }
    public var debugDescription: String { description }
}

/// One-use protected input staged by the application boundary. The referenced bytes and password
/// never enter this DTO, Codable state, diagnostics or port snapshots.
public struct ProtectedIdentityInput: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let maximumInputBytes = 8 * 1024 * 1024

    public let operation: OperationIdentity
    public let scope: Scope
    public let generations: ContextGenerations
    public let material: SecretInput
    /// Optional one-use password input. A missing password is treated as empty only by the
    /// bounded format inspector, which records `.emptyPassword` before M06 admission.
    public let password: SecretInput?
    public let format: IdentityImportFormat
    public let maximumByteCount: Int
    public let deadline: MonotonicDeadline

    public init(
        operation: OperationIdentity,
        scope: Scope,
        generations: ContextGenerations,
        material: SecretInput,
        password: SecretInput? = nil,
        format: IdentityImportFormat,
        maximumByteCount: Int,
        deadline: MonotonicDeadline
    ) throws {
        guard (1...Self.maximumInputBytes).contains(maximumByteCount) else {
            throw IdentityContractFailure.invalid(operation: operation, scope: scope)
        }
        self.operation = operation
        self.scope = scope
        self.generations = generations
        self.material = material
        self.password = password
        self.format = format
        self.maximumByteCount = maximumByteCount
        self.deadline = deadline
    }

    public func validate(at now: MonotonicInstant) throws {
        if Task.isCancelled { throw IdentityContractFailure.cancelled(operation: operation, scope: scope) }
        guard !deadline.isExpired(at: now) else {
            throw IdentityContractFailure.expired(operation: operation, scope: scope)
        }
        try material.validate(
            issuer: .appPresentation,
            consumer: .identities,
            purpose: .signingKey,
            operation: operation,
            scope: scope,
            generations: generations,
            at: now
        )
        if let password {
            try password.validate(
                issuer: .appPresentation,
                consumer: .identities,
                purpose: .identityImportPassword,
                operation: operation,
                scope: scope,
                generations: generations,
                at: now
            )
            guard password.deadline.instant <= deadline.instant else {
                throw IdentityContractFailure.invalid(operation: operation, scope: scope)
            }
        }
    }

    public var description: String { "ProtectedIdentityInput(<redacted>)" }
    public var debugDescription: String { description }
}

public struct IdentityCandidateRevision: Hashable, Sendable {
    public let rawValue: UInt64

    public init(rawValue: UInt64) throws {
        guard rawValue > 0 else { throw IdentityContractFailure.invalid() }
        self.rawValue = rawValue
    }
}

public enum IdentityOrigin: String, CaseIterable, Hashable, Sendable {
    case acquired
    case imported
}

/// Fully parsed but not yet committed identity material. The protected reference is scoped to the
/// candidate operation; import does not change the active or last-good identity.
public struct IdentityCandidate: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let id: UUID
    public let revision: IdentityCandidateRevision
    public let operation: OperationIdentity
    public let scope: Scope
    public let generations: ContextGenerations
    public let signingKey: SigningIdentityKey
    public let stagedKey: SecretRef
    /// Optional M17-staged public certificate bundle. Its reference becomes visible only as
    /// part of the same M06-approved identity promotion; it never grants signing authority.
    public let stagedCertificateMaterial: SecretRef?
    /// Present only for an imported candidate; binds the exact source bytes and detected risks.
    public let importEvidence: IdentityImportEvidence?
    public let validity: CertificateValidity
    public let origin: IdentityOrigin
    public let deadline: MonotonicDeadline

    public init(
        id: UUID,
        revision: IdentityCandidateRevision,
        operation: OperationIdentity,
        scope: Scope,
        generations: ContextGenerations,
        signingKey: SigningIdentityKey,
        stagedKey: SecretRef,
        stagedCertificateMaterial: SecretRef? = nil,
        importEvidence: IdentityImportEvidence? = nil,
        validity: CertificateValidity,
        origin: IdentityOrigin,
        deadline: MonotonicDeadline
    ) throws {
        try stagedKey.validate(
            owner: .identities,
            purpose: .signingKey,
            scope: scope,
            generations: generations,
            protectionClass: .signingKey
        )
        if let stagedCertificateMaterial {
            try stagedCertificateMaterial.validate(
                owner: .identities,
                purpose: .identityCertificateMaterial,
                scope: scope,
                generations: generations,
                protectionClass: .identityCertificateMaterial
            )
        }
        self.id = id
        self.revision = revision
        self.operation = operation
        self.scope = scope
        self.generations = generations
        self.signingKey = signingKey
        self.stagedKey = stagedKey
        self.stagedCertificateMaterial = stagedCertificateMaterial
        self.importEvidence = importEvidence
        self.validity = validity
        self.origin = origin
        self.deadline = deadline
    }

    public func validate(at now: MonotonicInstant) throws {
        if Task.isCancelled { throw IdentityContractFailure.cancelled(operation: operation, scope: scope) }
        guard !deadline.isExpired(at: now) else {
            throw IdentityContractFailure.expired(operation: operation, scope: scope)
        }
        try stagedKey.validate(
            owner: .identities,
            purpose: .signingKey,
            scope: scope,
            generations: generations,
            protectionClass: .signingKey
        )
        if let stagedCertificateMaterial {
            try stagedCertificateMaterial.validate(
                owner: .identities,
                purpose: .identityCertificateMaterial,
                scope: scope,
                generations: generations,
                protectionClass: .identityCertificateMaterial
            )
        }
    }

    public var description: String { "IdentityCandidate(<redacted>)" }
    public var debugDescription: String { description }
}

/// Explicit owner approval to promote one exact candidate. Authorization cannot be replayed across
/// candidate revisions, account/team scope, operation attempts or expiry.
public struct ImportAuthorization: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let authorizationID: UUID
    public let decisionID: DecisionID
    public let operation: OperationIdentity
    public let candidateID: UUID
    public let candidateRevision: IdentityCandidateRevision
    public let scope: Scope
    public let generations: ContextGenerations
    public let keyOwner: KeyOwnerScope
    public let explicitApproval: Bool
    /// Required for any imported candidate with detected risks. It must identify every risk;
    /// M06 consumes its existing `decisionID` once with the lifecycle transition.
    public let riskAcknowledgement: IdentityImportRiskAcknowledgement?
    public let expectedIdentityRevision: IdentityRevision?
    public let deadline: MonotonicDeadline

    public init(
        authorizationID: UUID,
        decisionID: DecisionID,
        operation: OperationIdentity,
        candidateID: UUID,
        candidateRevision: IdentityCandidateRevision,
        scope: Scope,
        generations: ContextGenerations,
        keyOwner: KeyOwnerScope,
        explicitApproval: Bool,
        expectedIdentityRevision: IdentityRevision?,
        deadline: MonotonicDeadline,
        riskAcknowledgement: IdentityImportRiskAcknowledgement? = nil
    ) {
        self.authorizationID = authorizationID
        self.decisionID = decisionID
        self.operation = operation
        self.candidateID = candidateID
        self.candidateRevision = candidateRevision
        self.scope = scope
        self.generations = generations
        self.keyOwner = keyOwner
        self.explicitApproval = explicitApproval
        self.riskAcknowledgement = riskAcknowledgement
        self.expectedIdentityRevision = expectedIdentityRevision
        self.deadline = deadline
    }

    public func validate(candidate: IdentityCandidate, at now: MonotonicInstant) throws {
        if Task.isCancelled { throw IdentityContractFailure.cancelled(operation: operation, scope: scope) }
        guard !deadline.isExpired(at: now) else {
            throw IdentityContractFailure.expired(operation: operation, scope: scope)
        }
        guard explicitApproval else {
            throw IdentityContractFailure.rejected(operation: operation, scope: scope)
        }
        try candidate.validate(at: now)
        guard operation == candidate.operation,
              candidateID == candidate.id,
              candidateRevision == candidate.revision,
              scope == candidate.scope,
              generations == candidate.generations else {
            throw IdentityContractFailure.stale(operation: operation, scope: scope)
        }
        switch candidate.origin {
        case .imported:
            guard let evidence = candidate.importEvidence else {
                throw IdentityContractFailure.stale(operation: operation, scope: scope)
            }
            if evidence.risks.isEmpty {
                guard riskAcknowledgement == nil else {
                    throw IdentityContractFailure.stale(operation: operation, scope: scope)
                }
            } else {
                guard let riskAcknowledgement else {
                    throw IdentityContractFailure.rejected(operation: operation, scope: scope)
                }
                guard riskAcknowledgement.decisionID == decisionID,
                      riskAcknowledgement.inputDigest == evidence.inputDigest,
                      riskAcknowledgement.operation == operation,
                      riskAcknowledgement.candidateID == candidate.id,
                      riskAcknowledgement.candidateRevision == candidate.revision,
                      riskAcknowledgement.scope == scope,
                      riskAcknowledgement.generations == generations,
                      riskAcknowledgement.risks == evidence.risks,
                      riskAcknowledgement.deadline.instant <= deadline.instant,
                      riskAcknowledgement.deadline.instant <= candidate.deadline.instant else {
                    throw IdentityContractFailure.stale(operation: operation, scope: scope)
                }
                guard !riskAcknowledgement.deadline.isExpired(at: now) else {
                    throw IdentityContractFailure.expired(operation: operation, scope: scope)
                }
            }
        case .acquired:
            guard candidate.importEvidence == nil, riskAcknowledgement == nil else {
                throw IdentityContractFailure.stale(operation: operation, scope: scope)
            }
        }
        try validateKeyOwner(keyOwner, signingKey: candidate.signingKey, scope: scope)
    }

    public var description: String { "ImportAuthorization(<redacted>)" }
    public var debugDescription: String { description }
}

/// M06-authorized metadata for M17's later compare-and-swap commit. It contains protected
/// references only; possession is not a persistence or key-use capability.
public struct OwnerApprovedIdentityBatch: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let id: UUID
    public let candidateID: UUID
    public let candidateRevision: IdentityCandidateRevision
    public let operation: OperationIdentity
    public let scope: Scope
    public let generations: ContextGenerations
    /// Exact M06-issued identity state that M17 will publish after transfer staging.
    public let destinationReport: IdentityReport
    public let signingKey: SigningIdentityKey
    public let keyOwner: KeyOwnerScope
    public let decisionID: DecisionID
    public let riskAcknowledgement: IdentityImportRiskAcknowledgement?
    public let stagedKey: SecretRef
    public let stagedCertificateMaterial: SecretRef?
    public let expectedIdentityRevision: IdentityRevision?
    /// The approval expires with the earlier of its candidate and explicit authorization.
    public let deadline: MonotonicDeadline

    public init(
        id: UUID,
        candidate: IdentityCandidate,
        authorization: ImportAuthorization,
        at now: MonotonicInstant,
        destinationReport: IdentityReport
    ) throws {
        try authorization.validate(candidate: candidate, at: now)
        try Self.validateDestinationReport(
            destinationReport,
            candidate: candidate,
            keyOwner: authorization.keyOwner,
            expectedRevision: authorization.expectedIdentityRevision
        )
        self.id = id
        candidateID = candidate.id
        candidateRevision = candidate.revision
        operation = candidate.operation
        scope = candidate.scope
        generations = candidate.generations
        self.destinationReport = destinationReport
        signingKey = candidate.signingKey
        keyOwner = authorization.keyOwner
        decisionID = authorization.decisionID
        riskAcknowledgement = authorization.riskAcknowledgement
        stagedKey = candidate.stagedKey
        stagedCertificateMaterial = candidate.stagedCertificateMaterial
        expectedIdentityRevision = authorization.expectedIdentityRevision
        deadline = MonotonicDeadline(instant: min(
            candidate.deadline.instant,
            authorization.deadline.instant
        ))
    }

    public func validate(candidate: IdentityCandidate, authorization: ImportAuthorization, at now: MonotonicInstant) throws {
        try authorization.validate(candidate: candidate, at: now)
        try validate(at: now)
        try Self.validateDestinationReport(
            destinationReport,
            candidate: candidate,
            keyOwner: authorization.keyOwner,
            expectedRevision: authorization.expectedIdentityRevision
        )
        guard candidateID == candidate.id,
              candidateRevision == candidate.revision,
              operation == candidate.operation,
              scope == candidate.scope,
              generations == candidate.generations,
              destinationReport.scope == candidate.scope,
              Self.destinationGenerations(
                  destinationReport.generations,
                  matchCandidate: candidate.generations
              ),
              signingKey == candidate.signingKey,
              keyOwner == authorization.keyOwner,
              decisionID == authorization.decisionID,
              riskAcknowledgement == authorization.riskAcknowledgement,
              stagedKey == candidate.stagedKey,
              stagedCertificateMaterial == candidate.stagedCertificateMaterial,
              expectedIdentityRevision == authorization.expectedIdentityRevision,
              deadline.instant == min(candidate.deadline.instant, authorization.deadline.instant) else {
            throw IdentityContractFailure.stale(operation: operation, scope: scope)
        }
    }

    public func validate(at now: MonotonicInstant) throws {
        if Task.isCancelled {
            throw IdentityContractFailure.cancelled(operation: operation, scope: scope)
        }
        guard !deadline.isExpired(at: now) else {
            throw IdentityContractFailure.expired(operation: operation, scope: scope)
        }
        try stagedKey.validate(
            owner: .identities,
            purpose: .signingKey,
            scope: scope,
            generations: generations,
            protectionClass: .signingKey
        )
        if let stagedCertificateMaterial {
            try stagedCertificateMaterial.validate(
                owner: .identities,
                purpose: .identityCertificateMaterial,
                scope: scope,
                generations: generations,
                protectionClass: .identityCertificateMaterial
            )
        }
    }

    private static func validateDestinationReport(
        _ report: IdentityReport,
        candidate: IdentityCandidate,
        keyOwner: KeyOwnerScope,
        expectedRevision: IdentityRevision?
    ) throws {
        let (nextRevision, overflow) = (expectedRevision?.rawValue ?? 0).addingReportingOverflow(1)
        guard !overflow,
              report.scope == candidate.scope,
              destinationGenerations(report.generations, matchCandidate: candidate.generations),
              report.signingKey == candidate.signingKey,
              report.keyOwner == keyOwner,
              report.revision.rawValue == nextRevision else {
            throw IdentityContractFailure.stale(operation: candidate.operation, scope: candidate.scope)
        }
    }

    /// Candidate approval may be bound to the live account session that authorized import.
    /// The published IdentityReport is durable owner state and therefore cannot retain that
    /// session generation. All durable generations must still match exactly.
    private static func destinationGenerations(
        _ reportGenerations: ContextGenerations,
        matchCandidate candidateGenerations: ContextGenerations
    ) -> Bool {
        reportGenerations.session == nil
            && reportGenerations.account == candidateGenerations.account
            && reportGenerations.team == candidateGenerations.team
            && reportGenerations.device == candidateGenerations.device
            && reportGenerations.pairing == candidateGenerations.pairing
    }

    public var description: String { "OwnerApprovedIdentityBatch(<redacted>)" }
    public var debugDescription: String { description }
}

/// M06 public boundary. Implementations serialize key mutations, validate frozen bindings before
/// effects and retain last-good state until a complete, validated result is available.
public protocol IdentitiesPort: IdentityProtectedExportPort, IdentityCertificateRevocationPort {
    /// Enumerates one exact account/team/installation partition in bounded pages. The owner pins
    /// every page to the same collection revision and durable generations.
    func enumerate(_ request: IdentityInventoryRequest) async throws -> IdentityInventoryPage
    /// Inspects the exact listing entry. Implementations reject a stale inventory or identity
    /// revision rather than silently following a changed record.
    func inspect(_ reference: IdentityReference) async throws -> IdentityReport
    /// Reads the exact leaf/issuer bytes bound to a current M06 identity. Implementations must
    /// revalidate identity revision, certificate digest, scope and generations after vault access.
    func readCertificateMaterial(
        _ request: IdentityCertificateMaterialRequest
    ) async throws -> IdentityCertificateMaterialRead
    func acquire(_ request: IdentityAcquisition, session: SessionLease) async throws -> IdentityID
    func resolve(_ selection: IdentitySelection, context: FrozenContext) async throws -> SigningLease
    func inspect(_ id: IdentityID, policy: IdentityPolicy) async throws -> IdentityReport
    func revoke(_ id: IdentityID, session: SessionLease, effect: EffectIntent) async throws -> IdentityReceipt
    func importCandidate(_ input: ProtectedIdentityInput) async throws -> IdentityCandidate
    func stageTransfer(_ candidate: IdentityCandidate, authorization: ImportAuthorization) async throws -> OwnerApprovedIdentityBatch
    func commit(_ candidate: IdentityCandidate, authorization: ImportAuthorization) async throws -> IdentityID
    /// Changes a key's persisted export policy using separate verified-owner consent.
    func changeKeyExportability(_ change: IdentityExportabilityChange, interaction: InteractionPolicy) async throws -> IdentityReference
    /// M06 is the sole authority that admits a proposed protected recipient. A destination enum,
    /// picker result, caller assertion, or recipient UUID is not itself a safe-destination decision.
    func admitProtectedDestination(
        _ request: IdentityProtectedDestinationRequest
    ) async throws -> IdentityProtectedDestinationAdmission
    /// Completes either a portable encrypted export or a protected key-copy handoff. Implementations
    /// reuse ExportProtection, M17 ExportLease and protected-file output internally. Immediately
    /// before the first irreversible handoff they revalidate the exact identity/inventory revisions,
    /// scope, live generations, destination admission and recipient, owner-consumed consent, export
    /// lease authority and deadline. M06 serializes this with key mutation. There is no plaintext or
    /// general-clipboard path, no second key store/codec, and unknown outcomes reconcile by operation
    /// without producing a second copy.
    func transferProtectedIdentity(
        _ request: IdentityProtectedTransferRequest
    ) async throws -> IdentityProtectedHandoffReceipt
}

public extension IdentitiesPort {
    /// Legacy conformers remain source compatible, but must explicitly implement scoped listing
    /// and exact-reference inspection before those capabilities can be used.
    func enumerate(_ request: IdentityInventoryRequest) async throws -> IdentityInventoryPage {
        if Task.isCancelled { throw IdentityContractFailure.cancelled(scope: request.scope) }
        throw IdentityContractFailure.unavailable(scope: request.scope)
    }

    /// The ID-only inspection method cannot prove that a page selection still names the same
    /// owner revision. Fail closed instead of silently degrading this stronger request.
    func inspect(_ reference: IdentityReference) async throws -> IdentityReport {
        if Task.isCancelled { throw IdentityContractFailure.cancelled(scope: reference.scope) }
        throw IdentityContractFailure.unavailable(scope: reference.scope)
    }

    func readCertificateMaterial(
        _ request: IdentityCertificateMaterialRequest
    ) async throws -> IdentityCertificateMaterialRead {
        try request.validate(at: MonotonicInstant(uptimeNanoseconds: 0))
        throw IdentityContractFailure.unavailable(scope: request.identity.scope)
    }

    func changeKeyExportability(_ change: IdentityExportabilityChange, interaction: InteractionPolicy) async throws -> IdentityReference {
        if Task.isCancelled { throw IdentityContractFailure.cancelled(operation: change.operation, scope: change.identity.scope) }
        throw IdentityContractFailure.unavailable(scope: change.identity.scope)
    }

    func admitProtectedDestination(
        _ request: IdentityProtectedDestinationRequest
    ) async throws -> IdentityProtectedDestinationAdmission {
        if Task.isCancelled {
            throw IdentityContractFailure.cancelled(operation: request.operation, scope: request.identity.scope)
        }
        throw IdentityContractFailure.unavailable(scope: request.identity.scope)
    }

    func transferProtectedIdentity(
        _ request: IdentityProtectedTransferRequest
    ) async throws -> IdentityProtectedHandoffReceipt {
        if Task.isCancelled {
            throw IdentityContractFailure.cancelled(operation: request.operation, scope: request.identity.scope)
        }
        throw IdentityContractFailure.unavailable(scope: request.identity.scope)
    }
}
