import ByStoreDomain
import Foundation

/// A bounded, read-only request to discover one team’s Portal certificates and reconcile them
/// with the exact M06 identity inventory. The optional running-application serial is an
/// observation hint only; it is never an identity, key, trust, or authorization assertion.
public struct CertificateDiscoveryRequest: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public static let defaultPageSize: UInt16 = 50

    public let session: SessionLease
    public let deadline: MonotonicDeadline
    public let pageSize: UInt16
    public let runningApplicationCertificateSerial: AppleResourceID?

    public init(
        session: SessionLease,
        deadline: MonotonicDeadline,
        pageSize: UInt16 = Self.defaultPageSize,
        runningApplicationCertificateSerial: AppleResourceID? = nil
    ) throws {
        guard session.scope.teamID != nil,
              deadline.instant <= session.deadline.instant,
              (1...PortalPageRequest.maximumPageSize).contains(Int(pageSize)) else {
            throw Self.failure(
                .invalidInput,
                domain: .authorization,
                phase: .validating,
                scope: session.scope.scope
            )
        }
        self.session = session
        self.deadline = deadline
        self.pageSize = pageSize
        self.runningApplicationCertificateSerial = runningApplicationCertificateSerial
    }

    public var description: String { "CertificateDiscoveryRequest(<redacted>)" }
    public var debugDescription: String { description }

    fileprivate static func failure(
        _ code: FailureCode,
        domain: FailureDomain = .application,
        phase: FailurePhase,
        retry: RetryDisposition = .never,
        certainty: EffectCertainty = .unavailable,
        recovery: RecoveryAction = .none,
        scope: Scope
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
            scope: scope
        )
    }
}

/// A persisted M06 identity observed during discovery. This contains no key bytes or key
/// references and deliberately makes no signing-eligibility claim.
public struct CertificateDiscoveryIdentity: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let identityID: IdentityID
    public let identityRevision: IdentityRevision
    public let lifecycleStatus: IdentityLifecycleStatus
    public let certificateID: CertificateID
    public let publicKeyFingerprint: PublicKeyFingerprint
    public let exactPortalCertificateKeys: [PortalResourceKey]
    public let remoteSerialPortalCertificateKeys: [PortalResourceKey]
    public let matchesRunningApplicationSerialHint: Bool

    fileprivate init(
        report: IdentityReport,
        exactPortalCertificateKeys: [PortalResourceKey],
        remoteSerialPortalCertificateKeys: [PortalResourceKey],
        matchesRunningApplicationSerialHint: Bool
    ) {
        identityID = report.identityID
        identityRevision = report.revision
        lifecycleStatus = report.lifecycleStatus
        certificateID = report.certificate.certificateID
        publicKeyFingerprint = report.certificate.publicKeyFingerprint
        self.exactPortalCertificateKeys = exactPortalCertificateKeys
        self.remoteSerialPortalCertificateKeys = remoteSerialPortalCertificateKeys
        self.matchesRunningApplicationSerialHint = matchesRunningApplicationSerialHint
    }

    public var description: String { "CertificateDiscoveryIdentity(<redacted>)" }
    public var debugDescription: String { description }
}

/// One public Portal certificate observation. Exact identity links require both the canonical
/// certificate digest and public-key fingerprint in the exact team scope. Serial matches remain
/// separately labeled hints. A Portal record without an identity link remains a valid discovery
/// result and is not promoted to a signing identity.
public struct CertificateDiscoveryCertificate: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let portalCertificate: PortalCertificateDescriptor
    public let exactIdentityIDs: [IdentityID]
    public let remoteSerialIdentityIDs: [IdentityID]
    public let matchesRunningApplicationSerialHint: Bool

    fileprivate init(
        portalCertificate: PortalCertificateDescriptor,
        exactIdentityIDs: [IdentityID],
        remoteSerialIdentityIDs: [IdentityID],
        matchesRunningApplicationSerialHint: Bool
    ) {
        self.portalCertificate = portalCertificate
        self.exactIdentityIDs = exactIdentityIDs
        self.remoteSerialIdentityIDs = remoteSerialIdentityIDs
        self.matchesRunningApplicationSerialHint = matchesRunningApplicationSerialHint
    }

    public var description: String { "CertificateDiscoveryCertificate(<redacted>)" }
    public var debugDescription: String { description }
}

/// Immutable, complete discovery observation. It is an ephemeral read result, not a second M06
/// registry or an authorization token. A caller may retain its own last-good value, but only M06
/// can revalidate an identity or change identity lifecycle state.
public struct CertificateDiscoverySnapshot: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let scope: AccountTeamScope
    public let portalSnapshotRevision: PortalSnapshotRevision
    public let portalPageCount: UInt32
    public let identityInventoryAttestation: IdentityInventoryAttestation
    public let certificates: [CertificateDiscoveryCertificate]
    public let identities: [CertificateDiscoveryIdentity]

    fileprivate init(
        scope: AccountTeamScope,
        portalSnapshotRevision: PortalSnapshotRevision,
        portalPageCount: UInt32,
        identityInventoryAttestation: IdentityInventoryAttestation,
        certificates: [CertificateDiscoveryCertificate],
        identities: [CertificateDiscoveryIdentity]
    ) {
        self.scope = scope
        self.portalSnapshotRevision = portalSnapshotRevision
        self.portalPageCount = portalPageCount
        self.identityInventoryAttestation = identityInventoryAttestation
        self.certificates = certificates
        self.identities = identities
    }

    public var description: String { "CertificateDiscoverySnapshot(<redacted>)" }
    public var debugDescription: String { description }
}

/// M06/M05 read orchestration for certificate discovery. It never writes owner state, selects an
/// active identity, resolves a SigningLease, or infers trust/key possession from public material.
/// Each collection is accepted only after complete revision-consistent pagination and exact M06
/// inspection of every inventoried reference. Failure returns no partial snapshot, so the caller's
/// previous value remains untouched.
public struct CertificateDiscovery: Sendable {
    /// Bounds each paginated owner read using the repository's established 1,024-read
    /// recovery-inventory ceiling. This is an execution limit, not a product cardinality.
    static let maximumPageReads = 1_024
    private static let maximumPortalResources = UInt64(PortalPageRequest.maximumPageSize)
        * UInt64(maximumPageReads)
    private static let maximumIdentityReferences = UInt64(IdentityInventoryPage.capacity)
        * UInt64(maximumPageReads)
    private static let processingCheckpointInterval = 128

    private let portal: any PortalPort
    private let identities: any IdentitiesPort
    private let clock: any MonotonicClock

    public init(
        portal: any PortalPort,
        identities: any IdentitiesPort,
        clock: any MonotonicClock
    ) {
        self.portal = portal
        self.identities = identities
        self.clock = clock
    }

    public func discover(_ request: CertificateDiscoveryRequest) async throws -> CertificateDiscoverySnapshot {
        let session = request.session
        try checkBoundary(request, phase: .validating)

        let portalResult = try await readPortalCertificates(request)
        try checkBoundary(request, phase: .observing)

        let inventoryResult = try await readIdentityInventory(request)
        try checkBoundary(request, phase: .observing)

        let reports = try await inspectIdentityReferences(
            inventoryResult.references,
            request: request
        )
        try checkBoundary(request, phase: .observing)

        guard let teamID = session.scope.teamID else {
            throw CertificateDiscoveryRequest.failure(
                .invariantViolation,
                domain: .security,
                phase: .observing,
                scope: session.scope.scope
            )
        }
        let teamKey = AccountTeamKey(accountID: session.scope.accountID, appleTeamID: teamID)
        let indexes = try makeCorrelationIndexes(
            portalResult.certificates,
            reports: reports,
            teamKey: teamKey,
            request: request
        )
        let certificates = try makeCertificateObservations(
            portalResult.certificates,
            indexes: indexes,
            request: request
        )
        let identities = try makeIdentityObservations(
            reports,
            indexes: indexes,
            runningSerial: request.runningApplicationCertificateSerial,
            request: request
        )

        try await revalidateIdentityInventory(
            inventoryResult.references,
            attestation: inventoryResult.attestation,
            request: request
        )
        try checkBoundary(request, phase: .observing)

        let result = CertificateDiscoverySnapshot(
            scope: session.scope,
            portalSnapshotRevision: portalResult.revision,
            portalPageCount: portalResult.pageCount,
            identityInventoryAttestation: inventoryResult.attestation,
            certificates: certificates,
            identities: identities
        )
        try checkBoundary(request, phase: .observing)
        return result
    }

    private func readPortalCertificates(
        _ request: CertificateDiscoveryRequest
    ) async throws -> (certificates: [PortalCertificateDescriptor], revision: PortalSnapshotRevision, pageCount: UInt32) {
        var page = try PortalPageRequest(limit: request.pageSize)
        var visitedPages: Set<PortalPageRequest> = []
        var byKey: [PortalResourceKey: PortalCertificateDescriptor] = [:]
        var revision: PortalSnapshotRevision?
        var pageCount: UInt32 = 0
        var observedResourceCount: UInt64 = 0

        while true {
            try checkBoundary(request, phase: .observing)
            guard pageCount < UInt32(Self.maximumPageReads) else {
                throw unavailableFailure(request, phase: .observing)
            }
            guard visitedPages.insert(page).inserted else {
                throw CertificateDiscoveryRequest.failure(
                    .integrityFailure,
                    domain: .security,
                    phase: .observing,
                    scope: request.session.scope.scope
                )
            }
            let query = try PortalQuery(
                scope: request.session.scope,
                kind: .certificate,
                page: page,
                deadline: request.deadline
            )
            let snapshot = try await performRead(scope: request.session.scope.scope, phase: .observing) {
                try await portal.resources(query, session: request.session)
            }
            try checkBoundary(request, phase: .observing)
            try snapshot.validate(query: query, session: request.session, at: clock.now())
            try checkBoundary(request, phase: .observing)
            guard snapshot.revision == revision ?? snapshot.revision else {
                throw staleFailure(request, phase: .observing)
            }
            if revision == nil { revision = snapshot.revision }
            let (nextCount, overflow) = pageCount.addingReportingOverflow(1)
            guard !overflow else {
                throw CertificateDiscoveryRequest.failure(
                    .invalidInput,
                    phase: .observing,
                    scope: request.session.scope.scope
                )
            }
            pageCount = nextCount

            let (nextResourceCount, resourceOverflow) = observedResourceCount.addingReportingOverflow(
                UInt64(snapshot.resources.count)
            )
            guard !resourceOverflow, nextResourceCount <= Self.maximumPortalResources else {
                throw unavailableFailure(request, phase: .observing)
            }
            observedResourceCount = nextResourceCount

            for resource in snapshot.resources {
                guard case .certificate(let certificate) = resource else {
                    throw CertificateDiscoveryRequest.failure(
                        .integrityFailure,
                        domain: .security,
                        phase: .observing,
                        scope: request.session.scope.scope
                    )
                }
                if let previous = byKey[certificate.key] {
                    guard previous == certificate else {
                        throw CertificateDiscoveryRequest.failure(
                            .integrityFailure,
                            domain: .security,
                            phase: .observing,
                            scope: request.session.scope.scope
                        )
                    }
                } else {
                    byKey[certificate.key] = certificate
                }
            }

            guard let next = snapshot.nextPage else { break }
            guard pageCount < UInt32(Self.maximumPageReads) else {
                throw unavailableFailure(request, phase: .observing)
            }
            page = next
        }

        guard let revision else {
            throw CertificateDiscoveryRequest.failure(
                .invariantViolation,
                domain: .security,
                phase: .observing,
                scope: request.session.scope.scope
            )
        }
        let certificates = byKey.values.sorted { lhs, rhs in
            if lhs.key.resourceID.rawValue != rhs.key.resourceID.rawValue {
                return lhs.key.resourceID.rawValue < rhs.key.resourceID.rawValue
            }
            return lhs.revision.rawValue < rhs.revision.rawValue
        }
        return (certificates, revision, pageCount)
    }

    private func readIdentityInventory(
        _ request: CertificateDiscoveryRequest
    ) async throws -> (references: [IdentityReference], attestation: IdentityInventoryAttestation) {
        let scope = request.session.scope.scope
        let generations = ContextGenerations(
            account: request.session.scope.generations.account,
            team: request.session.scope.generations.team
        )
        var pageRequest = try IdentityInventoryRequest(scope: scope, generations: generations)
        var visitedCursors: Set<UUID> = []
        var references: [IdentityReference] = []
        var seenIdentityIDs: Set<IdentityID> = []
        var inventoryRevision: IdentityInventoryRevision?
        var pageCount: UInt32 = 0
        var referenceCount: UInt64 = 0

        while true {
            try checkBoundary(request, phase: .observing)
            guard pageCount < UInt32(Self.maximumPageReads) else {
                throw unavailableFailure(request, phase: .observing)
            }
            let page = try await performRead(scope: scope, phase: .observing) {
                try await identities.enumerate(pageRequest)
            }
            try checkBoundary(request, phase: .observing)
            let (nextPageCount, pageOverflow) = pageCount.addingReportingOverflow(1)
            guard !pageOverflow, nextPageCount <= UInt32(Self.maximumPageReads) else {
                throw unavailableFailure(request, phase: .observing)
            }
            pageCount = nextPageCount
            guard page.request == pageRequest,
                  page.request.scope == scope,
                  page.request.generations == generations,
                  page.inventoryRevision == inventoryRevision ?? page.inventoryRevision else {
                throw staleFailure(request, phase: .observing)
            }
            if inventoryRevision == nil { inventoryRevision = page.inventoryRevision }
            guard page.entries.allSatisfy({
                $0.scope == scope
                    && $0.generations == generations
                    && $0.inventoryRevision == page.inventoryRevision
            }), page.entries.allSatisfy({ seenIdentityIDs.insert($0.identityID).inserted }) else {
                throw CertificateDiscoveryRequest.failure(
                    .integrityFailure,
                    domain: .security,
                    phase: .observing,
                    scope: scope
                )
            }
            let (nextReferenceCount, referenceOverflow) = referenceCount.addingReportingOverflow(
                UInt64(page.entries.count)
            )
            guard !referenceOverflow, nextReferenceCount <= Self.maximumIdentityReferences else {
                throw unavailableFailure(request, phase: .observing)
            }
            referenceCount = nextReferenceCount
            references.append(contentsOf: page.entries)

            switch page.end {
            case .complete(let attestation):
                guard attestation.scope == scope,
                      attestation.generations == generations,
                      attestation.inventoryRevision == page.inventoryRevision,
                      attestation.scannedCount == UInt64(references.count) else {
                    throw staleFailure(request, phase: .observing)
                }
                return (references, attestation)
            case .next(let cursor):
                guard visitedCursors.insert(cursor.id).inserted,
                      cursor.scope == scope,
                      cursor.generations == generations,
                      cursor.inventoryRevision == page.inventoryRevision else {
                    throw staleFailure(request, phase: .observing)
                }
                guard pageCount < UInt32(Self.maximumPageReads) else {
                    throw unavailableFailure(request, phase: .observing)
                }
                pageRequest = try IdentityInventoryRequest(
                    scope: scope,
                    generations: generations,
                    after: cursor
                )
            case .incomplete(let issue):
                throw inventoryFailure(issue, request: request)
            }
        }
    }

    private func inspectIdentityReferences(
        _ references: [IdentityReference],
        request: CertificateDiscoveryRequest
    ) async throws -> [IdentityReport] {
        var reports: [IdentityReport] = []
        reports.reserveCapacity(references.count)
        for reference in references {
            try checkBoundary(request, phase: .observing)
            let report = try await performRead(scope: reference.scope, phase: .observing) {
                try await identities.inspect(reference)
            }
            try checkBoundary(request, phase: .observing)
            guard report.identityID == reference.identityID,
                  report.scope == reference.scope,
                  report.generations == reference.generations,
                  report.revision == reference.identityRevision else {
                throw staleFailure(request, phase: .observing)
            }
            reports.append(report)
        }
        return reports
    }

    private func revalidateIdentityInventory(
        _ references: [IdentityReference],
        attestation: IdentityInventoryAttestation,
        request: CertificateDiscoveryRequest
    ) async throws {
        try checkBoundary(request, phase: .observing)
        let scope = request.session.scope.scope
        let generations = ContextGenerations(
            account: request.session.scope.generations.account,
            team: request.session.scope.generations.team
        )
        let validationRequest = try IdentityInventoryRequest(scope: scope, generations: generations)
        let page = try await performRead(scope: scope, phase: .observing) {
            try await identities.enumerate(validationRequest)
        }
        try checkBoundary(request, phase: .observing)

        guard page.request == validationRequest,
              page.request.scope == scope,
              page.request.generations == generations,
              page.inventoryRevision == attestation.inventoryRevision,
              page.entries.allSatisfy({
                  $0.scope == scope
                      && $0.generations == generations
                      && $0.inventoryRevision == attestation.inventoryRevision
              }),
              page.entries.count <= references.count,
              Array(references.prefix(page.entries.count)) == page.entries else {
            throw staleFailure(request, phase: .observing)
        }

        switch page.end {
        case .incomplete(let issue):
            throw inventoryFailure(issue, request: request)
        case .next(let cursor):
            guard cursor.scope == scope,
                  cursor.generations == generations,
                  cursor.inventoryRevision == attestation.inventoryRevision,
                  cursor.scannedCount == UInt64(page.entries.count) else {
                throw staleFailure(request, phase: .observing)
            }
        case .complete(let currentAttestation):
            guard currentAttestation.scope == scope,
                  currentAttestation.generations == generations,
                  currentAttestation.inventoryRevision == attestation.inventoryRevision,
                  currentAttestation.scannedCount == attestation.scannedCount else {
                throw staleFailure(request, phase: .observing)
            }
        }
    }

    private func makeCorrelationIndexes(
        _ portalCertificates: [PortalCertificateDescriptor],
        reports: [IdentityReport],
        teamKey: AccountTeamKey,
        request: CertificateDiscoveryRequest
    ) throws -> CertificateCorrelationIndexes {
        var identityIDsByExactKey: [ExactCertificateCorrelationKey: [IdentityID]] = [:]
        var identityIDsBySerial: [SerialCorrelationKey: [IdentityID]] = [:]
        // M06 references arrive in stable identity-ID order, so appending preserves order in
        // each exact-match group without a second collection pass.
        for (index, report) in reports.enumerated() {
            if index.isMultiple(of: Self.processingCheckpointInterval) {
                try checkBoundary(request, phase: .observing)
            }
            guard report.signingKey.accountTeam == teamKey else { continue }
            let exactKey = ExactCertificateCorrelationKey(
                accountTeam: teamKey,
                certificateID: report.certificate.certificateID,
                fingerprint: report.certificate.publicKeyFingerprint
            )
            identityIDsByExactKey[exactKey, default: []].append(report.identityID)
            if let serial = report.certificate.remoteCertificateID?.rawValue {
                identityIDsBySerial[SerialCorrelationKey(accountTeam: teamKey, value: serial), default: []]
                    .append(report.identityID)
            }
        }

        var portalKeysByExactKey: [ExactCertificateCorrelationKey: [PortalResourceKey]] = [:]
        var portalKeysBySerial: [SerialCorrelationKey: [PortalResourceKey]] = [:]
        // Portal certificates are sorted by canonical resource key before indexing.
        for (index, certificate) in portalCertificates.enumerated() {
            if index.isMultiple(of: Self.processingCheckpointInterval) {
                try checkBoundary(request, phase: .observing)
            }
            guard certificate.key.accountTeam == teamKey else { continue }
            if let certificateID = certificate.certificateID,
               let fingerprint = certificate.publicKeyFingerprint {
                let exactKey = ExactCertificateCorrelationKey(
                    accountTeam: teamKey,
                    certificateID: certificateID,
                    fingerprint: fingerprint
                )
                portalKeysByExactKey[exactKey, default: []].append(certificate.key)
            }
            portalKeysBySerial[
                SerialCorrelationKey(accountTeam: teamKey, value: certificate.key.resourceID.rawValue),
                default: []
            ].append(certificate.key)
        }

        try checkBoundary(request, phase: .observing)

        return CertificateCorrelationIndexes(
            identityIDsByExactKey: identityIDsByExactKey,
            identityIDsBySerial: identityIDsBySerial,
            portalKeysByExactKey: portalKeysByExactKey,
            portalKeysBySerial: portalKeysBySerial
        )
    }

    private func makeCertificateObservations(
        _ portalCertificates: [PortalCertificateDescriptor],
        indexes: CertificateCorrelationIndexes,
        request: CertificateDiscoveryRequest
    ) throws -> [CertificateDiscoveryCertificate] {
        var observations: [CertificateDiscoveryCertificate] = []
        observations.reserveCapacity(portalCertificates.count)
        for (index, certificate) in portalCertificates.enumerated() {
            if index.isMultiple(of: Self.processingCheckpointInterval) {
                try checkBoundary(request, phase: .observing)
            }
            let exact: [IdentityID]
            if let certificateID = certificate.certificateID,
               let fingerprint = certificate.publicKeyFingerprint {
                let key = ExactCertificateCorrelationKey(
                    accountTeam: certificate.key.accountTeam,
                    certificateID: certificateID,
                    fingerprint: fingerprint
                )
                exact = indexes.identityIDsByExactKey[key, default: []]
            } else {
                exact = []
            }
            let serial = indexes.identityIDsBySerial[
                SerialCorrelationKey(accountTeam: certificate.key.accountTeam, value: certificate.key.resourceID.rawValue),
                default: []
            ]
            observations.append(CertificateDiscoveryCertificate(
                portalCertificate: certificate,
                exactIdentityIDs: exact,
                remoteSerialIdentityIDs: serial,
                matchesRunningApplicationSerialHint: request.runningApplicationCertificateSerial?.rawValue
                    == certificate.key.resourceID.rawValue
            ))
        }
        return observations
    }

    private func makeIdentityObservations(
        _ reports: [IdentityReport],
        indexes: CertificateCorrelationIndexes,
        runningSerial: AppleResourceID?,
        request: CertificateDiscoveryRequest
    ) throws -> [CertificateDiscoveryIdentity] {
        var observations: [CertificateDiscoveryIdentity] = []
        observations.reserveCapacity(reports.count)
        for (index, report) in reports.enumerated() {
            if index.isMultiple(of: Self.processingCheckpointInterval) {
                try checkBoundary(request, phase: .observing)
            }
            let exactKeys: [PortalResourceKey]
            let serialKeys: [PortalResourceKey]
            if let accountTeam = report.signingKey.accountTeam {
                let exactKey = ExactCertificateCorrelationKey(
                    accountTeam: accountTeam,
                    certificateID: report.certificate.certificateID,
                    fingerprint: report.certificate.publicKeyFingerprint
                )
                exactKeys = indexes.portalKeysByExactKey[exactKey, default: []]
                if let serial = report.certificate.remoteCertificateID?.rawValue {
                    serialKeys = indexes.portalKeysBySerial[
                        SerialCorrelationKey(accountTeam: accountTeam, value: serial),
                        default: []
                    ]
                } else {
                    serialKeys = []
                }
            } else {
                exactKeys = []
                serialKeys = []
            }
            observations.append(CertificateDiscoveryIdentity(
                report: report,
                exactPortalCertificateKeys: exactKeys,
                remoteSerialPortalCertificateKeys: serialKeys,
                matchesRunningApplicationSerialHint: runningSerial != nil
                    && report.certificate.remoteCertificateID == runningSerial
            ))
        }
        try checkBoundary(request, phase: .observing)
        observations.sort { Self.identityIDOrder($0.identityID, $1.identityID) }
        try checkBoundary(request, phase: .observing)
        return observations
    }

    private static func identityIDOrder(_ lhs: IdentityID, _ rhs: IdentityID) -> Bool {
        lhs.rawValue.uuidString < rhs.rawValue.uuidString
    }

    private static func portalKeyOrder(_ lhs: PortalResourceKey, _ rhs: PortalResourceKey) -> Bool {
        if lhs.resourceID.rawValue != rhs.resourceID.rawValue {
            return lhs.resourceID.rawValue < rhs.resourceID.rawValue
        }
        return lhs.accountTeam.appleTeamID.rawValue < rhs.accountTeam.appleTeamID.rawValue
    }

    private func checkBoundary(_ request: CertificateDiscoveryRequest, phase: FailurePhase) throws {
        try checkCancellation(request, phase: phase)
        let now = clock.now()
        try checkCancellation(request, phase: phase)
        guard !request.deadline.isExpired(at: now) else {
            throw CertificateDiscoveryRequest.failure(
                .deadlineExceeded,
                domain: .cancellation,
                phase: phase,
                retry: .newAttempt,
                recovery: .startNewAttempt,
                scope: request.session.scope.scope
            )
        }
        do {
            try request.session.validate(scope: request.session.scope, purpose: .portalRead, at: now)
        } catch let failure as Failure {
            throw failure
        } catch {
            throw CertificateDiscoveryRequest.failure(
                .staleGeneration,
                domain: .authorization,
                phase: phase,
                retry: .newAttempt,
                recovery: .startNewAttempt,
                scope: request.session.scope.scope
            )
        }
        try checkCancellation(request, phase: phase)
    }

    private func checkCancellation(_ request: CertificateDiscoveryRequest, phase: FailurePhase) throws {
        guard Task.isCancelled else { return }
        throw CertificateDiscoveryRequest.failure(
            .cancelled,
            domain: .cancellation,
            phase: phase,
            retry: .newAttempt,
            certainty: .cancelled,
            recovery: .startNewAttempt,
            scope: request.session.scope.scope
        )
    }

    private func unavailableFailure(
        _ request: CertificateDiscoveryRequest,
        phase: FailurePhase
    ) -> Failure {
        CertificateDiscoveryRequest.failure(
            .unavailable,
            domain: .application,
            phase: phase,
            retry: .safeRead,
            certainty: .unavailable,
            recovery: .retrySafeRead,
            scope: request.session.scope.scope
        )
    }

    private func performRead<T>(scope: Scope, phase: FailurePhase, operation: () async throws -> T) async throws -> T {
        do {
            return try await operation()
        } catch let failure as Failure {
            throw failure
        } catch is CancellationError {
            throw CertificateDiscoveryRequest.failure(
                .cancelled,
                domain: .cancellation,
                phase: phase,
                retry: .newAttempt,
                certainty: .cancelled,
                recovery: .startNewAttempt,
                scope: scope
            )
        } catch {
            throw CertificateDiscoveryRequest.failure(
                .backendFailure,
                domain: .system,
                phase: phase,
                retry: .safeRead,
                certainty: .unavailable,
                recovery: .retrySafeRead,
                scope: scope
            )
        }
    }

    private func staleFailure(_ request: CertificateDiscoveryRequest, phase: FailurePhase) -> Failure {
        CertificateDiscoveryRequest.failure(
            .staleGeneration,
            domain: .authorization,
            phase: phase,
            retry: .newAttempt,
            recovery: .startNewAttempt,
            scope: request.session.scope.scope
        )
    }

    private func inventoryFailure(
        _ issue: IdentityInventoryIssue,
        request: CertificateDiscoveryRequest
    ) -> Failure {
        switch issue {
        case .stale:
            staleFailure(request, phase: .observing)
        case .conflicting, .corrupt:
            CertificateDiscoveryRequest.failure(
                .integrityFailure,
                domain: .security,
                phase: .observing,
                scope: request.session.scope.scope
            )
        case .accessDenied:
            CertificateDiscoveryRequest.failure(
                .backendFailure,
                domain: .authorization,
                phase: .observing,
                retry: .userAction,
                recovery: .reauthenticate,
                scope: request.session.scope.scope
            )
        case .partial, .unavailable, .unsupported:
            CertificateDiscoveryRequest.failure(
                .unavailable,
                domain: .application,
                phase: .observing,
                retry: .safeRead,
                certainty: .unavailable,
                recovery: issue == .unsupported ? .chooseSupportedCapability : .retrySafeRead,
                scope: request.session.scope.scope
            )
        }
    }
}

private struct ExactCertificateCorrelationKey: Hashable {
    let accountTeam: AccountTeamKey
    let certificateID: CertificateID
    let fingerprint: PublicKeyFingerprint
}

private struct SerialCorrelationKey: Hashable {
    let accountTeam: AccountTeamKey
    let value: String
}

private struct CertificateCorrelationIndexes {
    let identityIDsByExactKey: [ExactCertificateCorrelationKey: [IdentityID]]
    let identityIDsBySerial: [SerialCorrelationKey: [IdentityID]]
    let portalKeysByExactKey: [ExactCertificateCorrelationKey: [PortalResourceKey]]
    let portalKeysBySerial: [SerialCorrelationKey: [PortalResourceKey]]
}
