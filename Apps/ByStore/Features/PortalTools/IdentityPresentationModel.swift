import Combine
import CryptoKit
import Foundation
import ByStoreDomain
import ByStoreWorkflows

struct IdentityPresentationRequest: Hashable, Sendable {
    /// Optional route preference only. The identity must still appear in the exact M06 inventory.
    let identityID: IdentityID?
    let scope: Scope
    let generations: ContextGenerations
    let policy: IdentityPolicy
    let authority: IdentityPresentationAuthority?

    init(
        identityID: IdentityID? = nil,
        scope: Scope,
        generations: ContextGenerations,
        policy: IdentityPolicy,
        authority: IdentityPresentationAuthority? = nil
    ) {
        self.identityID = identityID
        self.scope = scope
        self.generations = generations
        self.policy = policy
        self.authority = authority
    }
}

struct IdentityPresentationDependencies: Sendable {
    let identities: any IdentitiesPort
    let now: @Sendable () -> Date
    let operations: IdentityPresentationOperations?

    init(
        identities: any IdentitiesPort,
        now: @escaping @Sendable () -> Date = { Date() },
        operations: IdentityPresentationOperations? = nil
    ) {
        self.identities = identities
        self.now = now
        self.operations = operations
    }
}

struct IdentityPresentationAuthority: Hashable, Sendable {
    let owner: AccountTeamScope
    let configurationScope: SettingScope
    let configurationRevision: ConfigurationRevision
}

struct IdentityPresentationInvocation: Sendable, CustomStringConvertible {
    let operation: OperationIdentity
    let scope: Scope
    let generations: ContextGenerations
    let deadline: MonotonicDeadline

    var description: String { "IdentityPresentationInvocation(<redacted>)" }
}

/// A selected file and password are issued through the composition-owned protected-input
/// adapter. The lifetime callback discards any input that the owner did not consume.
struct IdentityPresentationImport: Sendable {
    let workflow: P12IdentityImport
    let issue: @MainActor @Sendable (IdentityPresentationInvocation, URL, String?) throws
        -> (ProtectedIdentityInput, @Sendable () -> Void)
}

struct IdentityPresentationTransfer: Sendable {
    typealias Protection = @MainActor @Sendable (IdentityProtectedDestinationRequest, String) throws
        -> (ExportProtection, @Sendable () -> Void)

    /// Proposes a recipient through the composed selector. The return value grants no authority.
    let select: @MainActor @Sendable (IdentityPresentationInvocation, IdentityReference,
                                     IdentityProtectedTransferPurpose) async throws -> IdentityProtectedDestinationRequest?
    let issueProtection: Protection
}

struct IdentityPresentationOperations: Sendable {
    let clock: any MonotonicClock
    let deadline: @Sendable () throws -> MonotonicDeadline
    let scene: @MainActor @Sendable () -> IdentityDecisionScene?
    let inspection: any IdentityPresentationInspectionPort
    let certificateStatus: CertificateExpirationStatusService?
    let discover: (@Sendable (IdentityPresentationAuthority, MonotonicDeadline) async throws -> CertificateDiscoverySnapshot)?
    let makeRevocationRequest: (@Sendable (IdentityPresentationInvocation, IdentityReference, CertificateID,
                                           IdentityPresentationAuthority) async throws -> IdentityCertificateRevocationRequest?)?
    let protectedImport: IdentityPresentationImport?
    let protectedTransfer: IdentityPresentationTransfer?
}

enum IdentityAction: String, Hashable, Identifiable {
    case revoke, importIdentity, export, keyCopy, enableExport, disableExport, reconcileRevocation

    var id: String { rawValue }

    var title: String {
        switch self {
        case .revoke: "Revoke certificate"
        case .importIdentity: "Import protected identity"
        case .export: "Export protected identity"
        case .keyCopy: "Copy key to protected recipient"
        case .enableExport: "Allow protected export"
        case .disableExport: "Disallow protected export"
        case .reconcileRevocation: "Check revocation outcome"
        }
    }

    var transferPurpose: IdentityProtectedTransferPurpose? {
        switch self {
        case .export: .portableExport
        case .keyCopy: .protectedKeyCopy
        default: nil
        }
    }

    var decisionPurpose: IdentityDecisionPurpose {
        switch self {
        case .revoke, .reconcileRevocation: .revocation
        case .importIdentity: .importIdentity
        case .export: .export
        case .keyCopy: .keyCopy
        case .enableExport, .disableExport: .exportPolicy
        }
    }
}

struct IdentityInputPresentation: Identifiable, Equatable {
    let id: UUID
    let action: IdentityAction
}

enum IdentityActionStatus: Equatable {
    case preparing, awaitingInput, awaitingAuthorization, checking, processing
    case cancelled, notDispatched, refused, unavailable, stale, expired
    case duplicate, conflicting, malformedInput, verificationFailed, storageFailure
    case remoteRejection, localCompletionPending, partial, recoveryRequired, failed
    case imported, delivered, revoked, policyChanged

    var message: String {
        switch self {
        case .preparing: "Checking the selected identity and the operation’s prerequisites."
        case .awaitingInput: "Waiting for protected input."
        case .awaitingAuthorization: "Waiting for the identity owner’s approval. The operation may continue after approval."
        case .checking: "Checking the original revocation with the identity owner."
        case .processing: "The identity owner is processing this operation."
        case .cancelled: "Cancelled. The last verified identity selection was preserved."
        case .notDispatched: "Revocation was not sent."
        case .refused: "The request was refused. Review the current identity and authorization."
        case .unavailable: "The owner could not establish the capability required for this operation."
        case .stale: "The identity or its scope changed. Refresh before acting."
        case .expired: "The operation expired. Review the current identity before starting a new request."
        case .duplicate: "This identity is already present. The existing identity was preserved."
        case .conflicting: "This file conflicts with an existing identity. The existing identity was preserved."
        case .malformedInput: "The selected file or input is unsupported or malformed."
        case .verificationFailed: "The file could not be verified. Check the password and integrity of the original file."
        case .storageFailure: "Protected storage could not complete the operation. Review the owner’s recovery status."
        case .remoteRejection: "The Portal confirmed that it rejected this revocation."
        case .localCompletionPending: "The Portal confirmed revocation. Local retirement is pending. Check the original outcome."
        case .partial: "The owner reported a partial outcome. Reconcile this operation before repeating it."
        case .recoveryRequired: "The outcome is unresolved. Use the owning recovery flow before attempting it again."
        case .failed: "The identity owner could not complete this request."
        case .imported: "The identity owner committed the imported identity."
        case .delivered: "The owner confirmed the encrypted handoff."
        case .revoked: "The identity owner confirmed that the certificate was revoked and retired locally."
        case .policyChanged: "The identity owner confirmed the export policy change."
        }
    }

    var requiresRecovery: Bool {
        [.localCompletionPending, .partial, .recoveryRequired].contains(self)
    }
}

private struct ActiveIdentityAction {
    let presentation: IdentityInputPresentation
    let lifetime: UUID
    let request: IdentityPresentationRequest
    let invocation: IdentityPresentationInvocation
    let scene: IdentityDecisionScene
    let decisionValidity = IdentityDecisionValidity()
    let identity: IdentityReference?
    let reportID: UUID?
    var destination: IdentityProtectedDestinationRequest?
}

/// Keeps revision ordering scoped to one identity authority, independent of which request is
/// currently displayed. Retained only for the lifetime of this presentation model.
private struct IdentityRevisionAuthority: Hashable {
    let identityID: IdentityID
    let scope: Scope
    let generations: ContextGenerations

    init(_ reference: IdentityReference) {
        identityID = reference.identityID
        scope = reference.scope
        generations = reference.generations
    }
}

private struct IdentityInventoryAuthority: Hashable {
    let scope: Scope
    let generations: ContextGenerations
}

private struct AcceptedIdentityInventory {
    let revision: IdentityInventoryRevision
    let digest: Data
}

enum IdentityPresentationPhase: Equatable {
    case idle
    case listing
    case moreAvailable
    case listed
    case loading
    case inspected
    case cancelled
    case stale
    case deadlineExceeded
    case unavailable
    case partial
    case unknownOutcome
    case failed

    var message: String {
        switch self {
        case .idle: "Identity inventory has not been loaded."
        case .listing: "Loading the scoped identity inventory."
        case .moreAvailable: "The inventory is incomplete. Load the next owner-attested page."
        case .listed: "The owner reported a complete identity inventory."
        case .loading: "Inspecting the selected identity."
        case .inspected: "Identity details are from the current owner report."
        case .cancelled: "The request was cancelled. The last verified inventory and report were preserved."
        case .stale: "The identity scope, inventory revision or generation changed. Refresh before selecting it."
        case .deadlineExceeded: "The identity request exceeded its deadline. Last verified state was preserved."
        case .unavailable: "The identity owner is unavailable. No fallback authority was used."
        case .partial: "The owner returned an incomplete inventory. Last verified state was preserved."
        case .unknownOutcome: "The owner outcome is unknown. Reconcile it through the owning recovery flow."
        case .failed: "Identity inspection failed. Last verified state was preserved."
        }
    }
}

/// M01 presents only a complete, exact M06 inventory and owner-inspected references. M06 remains
/// authoritative for membership, trust, key usability and all later operations.
@MainActor
final class IdentityPresentationModel: ObservableObject {
    @Published private(set) var inventory: [IdentityReference] = []
    @Published private(set) var inventoryRevision: IdentityInventoryRevision?
    @Published private(set) var selectedReference: IdentityReference?
    @Published private(set) var report: IdentityReport?
    @Published private(set) var phase: IdentityPresentationPhase = .idle
    @Published private(set) var isLoading = false
    @Published private(set) var selectedIdentityCandidate: IdentitySelection?
    @Published private(set) var selectionMessage: String?
    @Published private(set) var keyTransfer: IdentityKeyTransferReport?
    @Published private(set) var certificateStatus: CertificateStatusSnapshot?
    @Published private(set) var statusReadFailure: IdentityPresentationPhase?
    @Published private(set) var discoveredCertificates: [CertificateDiscoveryCertificate] = []
    @Published private(set) var action: IdentityAction?
    @Published private(set) var actionStatus: IdentityActionStatus?
    @Published private(set) var inputPresentation: IdentityInputPresentation?
    @Published private(set) var isActing = false

    private let dependencies: IdentityPresentationDependencies
    private var request: IdentityPresentationRequest
    private var presentationID = UUID()
    private var activeReadID: UUID?
    private var reportPresentationID: UUID?
    private var isActive = true
    private(set) var canSelectFromInventory = false
    private var nextCursor: IdentityInventoryCursor?
    private var pendingInventory: [IdentityReference] = []
    private var pendingInventoryRevision: IdentityInventoryRevision?
    private var highestAcceptedInventories: [IdentityInventoryAuthority: AcceptedIdentityInventory] = [:]
    private var highestAcceptedReports: [IdentityRevisionAuthority: IdentityReport] = [:]
    private var evidenceTask: Task<Void, Never>?
    private var checkedReportID: UUID?
    private var actionTask: Task<Void, Never>?
    private var activeAction: ActiveIdentityAction?
    private var mostRecentAction: UUID?
    @Published private var pendingRevocations: [Scope: IdentityCertificateRevocationRequest] = [:]
    @Published private var unresolvedActions: [Scope: Set<IdentityAction>] = [:]
    @Published private var ownerCalls: [Scope: UUID] = [:]

    init(
        dependencies: IdentityPresentationDependencies,
        request: IdentityPresentationRequest
    ) {
        self.dependencies = dependencies
        self.request = request
    }

    var statusMessage: String { phase.message }

    var canLoadMore: Bool {
        isActive && !isLoading && nextCursor != nil
    }

    var isCurrentReport: Bool {
        guard isActive, canSelectFromInventory, reportPresentationID != nil, phase == .inspected,
              !isLoading, activeReadID == nil, let report, let selectedReference else { return false }
        return report.identityID == selectedReference.identityID && report.scope == selectedReference.scope
            && report.generations == selectedReference.generations && report.revision == selectedReference.identityRevision
    }

    var isCurrentReportSelectable: Bool {
        guard isCurrentReport, let report else { return false }
        do {
            _ = try selection(for: report)
            return true
        } catch {
            return false
        }
    }

    func appear() async {
        if !isActive {
            isActive = true
            presentationID = UUID()
            activeReadID = nil
        }
        await refresh()
    }

    /// Starts a new bounded scan. A previous complete inventory remains visible until a new
    /// terminal attestation is verified; partial pages never replace it.
    func refresh() async {
        guard isActive else { return }
        await startInventoryScan(capturedRequest: request, presentationID: presentationID)
    }

    func loadNextPage() async {
        guard isActive, canLoadMore, let cursor = nextCursor else { return }
        await readInventoryPage(
            after: cursor,
            capturedRequest: request,
            presentationID: presentationID,
            preferredIdentityID: selectedReference?.identityID ?? request.identityID
        )
    }

    private func startInventoryScan(
        capturedRequest: IdentityPresentationRequest,
        presentationID capturedPresentationID: UUID,
        prefer preferredIdentityID: IdentityID? = nil
    ) async {
        guard isCurrent(presentationID: capturedPresentationID) else { return }
        invalidateOperation()
        invalidateEvidence()
        reportPresentationID = nil
        nextCursor = nil
        pendingInventory = []
        pendingInventoryRevision = nil
        canSelectFromInventory = false
        await readInventoryPage(
            after: nil,
            capturedRequest: capturedRequest,
            presentationID: capturedPresentationID,
            preferredIdentityID: preferredIdentityID ?? selectedReference?.identityID ?? capturedRequest.identityID
        )
    }

    private func readInventoryPage(
        after cursor: IdentityInventoryCursor?,
        capturedRequest: IdentityPresentationRequest,
        presentationID capturedPresentationID: UUID,
        preferredIdentityID: IdentityID?
    ) async {
        guard isCurrent(presentationID: capturedPresentationID) else { return }

        let readID = UUID()
        activeReadID = readID
        phase = .listing
        isLoading = true

        defer {
            if isCurrent(readID: readID, presentationID: capturedPresentationID) {
                isLoading = false
                activeReadID = nil
            }
        }

        do {
            try Task.checkCancellation()
            let pageRequest = try IdentityInventoryRequest(
                scope: capturedRequest.scope,
                generations: capturedRequest.generations,
                after: cursor
            )
            let page = try await dependencies.identities.enumerate(pageRequest)
            try Task.checkCancellation()
            guard isCurrent(readID: readID, presentationID: capturedPresentationID) else { return }
            guard page.request == pageRequest else { throw Self.staleFailure(scope: capturedRequest.scope) }
            try accept(page, after: cursor)

            switch page.end {
            case .next(let next):
                nextCursor = next
                phase = .moreAvailable
            case .incomplete(let issue):
                pendingInventory = []
                pendingInventoryRevision = nil
                nextCursor = nil
                canSelectFromInventory = false
                phase = issue == .partial || issue == .corrupt || issue == .unsupported ? .partial : .unavailable
            case .complete(let attestation):
                let completeInventory = pendingInventory
                guard UInt64(completeInventory.count) == attestation.scannedCount else {
                    throw Self.staleFailure(scope: capturedRequest.scope)
                }
                try publishCompleteInventory(completeInventory, revision: attestation.inventoryRevision, authority: .init(
                    scope: capturedRequest.scope,
                    generations: capturedRequest.generations
                ))
                pendingInventory = []
                pendingInventoryRevision = nil
                nextCursor = nil
                canSelectFromInventory = true
                let selected = preferredIdentityID.flatMap { id in completeInventory.first(where: { $0.identityID == id }) }
                selectedReference = selected
                if let selected {
                    await inspect(selected, capturedRequest: capturedRequest, presentationID: capturedPresentationID)
                } else {
                    selectedIdentityCandidate = nil
                    selectionMessage = nil
                    reportPresentationID = nil
                    phase = .listed
                }
            }
        } catch is CancellationError {
            guard isCurrent(readID: readID, presentationID: capturedPresentationID) else { return }
            pendingInventory = []
            pendingInventoryRevision = nil
            nextCursor = nil
            canSelectFromInventory = false
            phase = .cancelled
        } catch let failure as Failure {
            guard isCurrent(readID: readID, presentationID: capturedPresentationID) else { return }
            pendingInventory = []
            pendingInventoryRevision = nil
            nextCursor = nil
            canSelectFromInventory = false
            phase = Self.phase(for: failure)
        } catch {
            guard isCurrent(readID: readID, presentationID: capturedPresentationID) else { return }
            pendingInventory = []
            pendingInventoryRevision = nil
            nextCursor = nil
            canSelectFromInventory = false
            phase = .failed
        }
    }

    private func accept(_ page: IdentityInventoryPage, after cursor: IdentityInventoryCursor?) throws {
        guard page.request.after == cursor,
              page.entries.allSatisfy({
                  $0.scope == request.scope && $0.generations == request.generations
                      && $0.inventoryRevision == page.inventoryRevision
              }),
              pendingInventoryRevision.map({ $0 == page.inventoryRevision }) ?? true else {
            throw Self.staleFailure(scope: request.scope)
        }
        let combined = pendingInventory + page.entries
        guard Set(combined.map(\.identityID)).count == combined.count,
              zip(combined, combined.dropFirst()).allSatisfy({ pair in
                  pair.0.identityID.rawValue.uuidString < pair.1.identityID.rawValue.uuidString
              }) else {
            throw Self.staleFailure(scope: request.scope)
        }
        pendingInventory = combined
        pendingInventoryRevision = page.inventoryRevision
    }

    private func publishCompleteInventory(
        _ candidate: [IdentityReference],
        revision: IdentityInventoryRevision,
        authority: IdentityInventoryAuthority
    ) throws {
        let digest = Self.inventoryDigest(candidate)
        if let previous = highestAcceptedInventories[authority] {
            guard revision.rawValue >= previous.revision.rawValue,
                  revision != previous.revision || digest == previous.digest else {
                throw Self.staleFailure(scope: authority.scope)
            }
        }
        if inventoryRevision == revision,
           inventory == candidate,
           selectedReference?.scope == authority.scope,
           selectedReference?.generations == authority.generations {
            // Same accepted owner snapshot; keep current selection and report identity.
        } else if let selectedID = selectedReference?.identityID,
                  let replacement = candidate.first(where: { $0.identityID == selectedID }) {
            if selectedReference != replacement {
                selectedIdentityCandidate = nil
                selectionMessage = nil
            }
            selectedReference = replacement
        } else {
            selectedReference = nil
            selectedIdentityCandidate = nil
            selectionMessage = nil
        }
        highestAcceptedInventories[authority] = AcceptedIdentityInventory(revision: revision, digest: digest)
        inventory = candidate
        inventoryRevision = revision
    }

    private static func inventoryDigest(_ references: [IdentityReference]) -> Data {
        let canonical = references.map {
            "\($0.identityID.rawValue.uuidString):\($0.identityRevision.rawValue)"
        }.joined(separator: "\n")
        return Data(SHA256.hash(data: Data(canonical.utf8)))
    }

    private func inspect(
        _ reference: IdentityReference,
        capturedRequest: IdentityPresentationRequest,
        presentationID capturedPresentationID: UUID
    ) async {
        guard isCurrent(presentationID: capturedPresentationID) else { return }
        let readID = UUID()
        activeReadID = readID
        phase = .loading
        isLoading = true

        defer {
            if isCurrent(readID: readID, presentationID: capturedPresentationID) {
                isLoading = false
                activeReadID = nil
                if phase == .inspected { readOwnerEvidence(for: reference) }
            }
        }

        do {
            try Task.checkCancellation()
            let candidate = try await dependencies.identities.inspect(reference)
            try Task.checkCancellation()
            guard isCurrent(readID: readID, presentationID: capturedPresentationID) else { return }
            try Self.validate(candidate, against: reference, request: capturedRequest, now: dependencies.now())
            let authority = IdentityRevisionAuthority(reference)
            try Self.validateRevision(candidate, after: highestAcceptedReports[authority])

            if candidate != report {
                selectedIdentityCandidate = nil
                selectionMessage = nil
            }
            highestAcceptedReports[authority] = candidate
            report = candidate
            reportPresentationID = UUID()
            phase = .inspected
        } catch is CancellationError {
            guard isCurrent(readID: readID, presentationID: capturedPresentationID) else { return }
            phase = .cancelled
        } catch let failure as Failure {
            guard isCurrent(readID: readID, presentationID: capturedPresentationID) else { return }
            phase = Self.phase(for: failure)
        } catch {
            guard isCurrent(readID: readID, presentationID: capturedPresentationID) else { return }
            phase = .failed
        }
    }

    func updateRequest(_ replacement: IdentityPresentationRequest) {
        if replacement != request { replaceRequest(replacement) }
    }

    /// Rebinding invalidates callbacks and scans, even when a caller later returns to an equal-looking scope.
    func replaceRequest(_ replacement: IdentityPresentationRequest) {
        invalidateOperation()
        invalidateEvidence()
        mostRecentAction = nil
        discoveredCertificates = []
        certificateStatus = nil
        action = nil
        actionStatus = nil
        presentationID = UUID()
        activeReadID = nil
        request = replacement
        inventory = []
        inventoryRevision = nil
        selectedReference = nil
        report = nil
        reportPresentationID = nil
        selectedIdentityCandidate = nil
        selectionMessage = nil
        nextCursor = nil
        pendingInventory = []
        pendingInventoryRevision = nil
        canSelectFromInventory = false
        isLoading = false
        phase = .idle
    }

    /// A dismissed screen cannot publish a late page, report or selection callback.
    func disappear() {
        invalidateOperation()
        invalidateEvidence()
        isActive = false
        presentationID = UUID()
        activeReadID = nil
        reportPresentationID = nil
        selectedIdentityCandidate = nil
        selectionMessage = nil
        isLoading = false
        nextCursor = nil
        pendingInventory = []
        pendingInventoryRevision = nil
        canSelectFromInventory = false
        if phase == .loading || phase == .listing {
            phase = .cancelled
        }
    }

    func inspectAction(for reference: IdentityReference) -> @MainActor () -> Task<Void, Never>? {
        let expectedPresentationID = presentationID
        let capturedRequest = request
        return { [weak self] in
            guard let self,
                  self.isActive,
                  self.canSelectFromInventory,
                  self.presentationID == expectedPresentationID,
                  self.inventory.contains(reference) else { return nil }
            self.invalidateOperation()
            self.invalidateEvidence()
            if self.selectedReference?.identityID != reference.identityID, self.action != .importIdentity {
                self.action = nil
                self.actionStatus = nil
            }
            self.reportPresentationID = nil
            self.selectedIdentityCandidate = nil
            self.selectedReference = reference
            self.selectionMessage = nil
            return Task { @MainActor [weak self] in
                guard let self,
                      self.isActive,
                      self.presentationID == expectedPresentationID,
                      self.selectedReference == reference else { return }
                await self.inspect(reference, capturedRequest: capturedRequest, presentationID: expectedPresentationID)
            }
        }
    }

    func paginationAction() -> @MainActor () -> Void {
        let expectedPresentationID = presentationID
        let expectedCursor = nextCursor
        return { [weak self] in
            Task { @MainActor in
                guard let self, self.presentationID == expectedPresentationID, let expectedCursor,
                      self.nextCursor == expectedCursor else { return }
                await self.loadNextPage()
            }
        }
    }

    func refreshAction() -> @MainActor () -> Task<Void, Never>? {
        let expectedPresentationID = presentationID
        let capturedRequest = request
        return { [weak self] in
            guard let self,
                  self.isActive,
                  self.presentationID == expectedPresentationID else { return nil }
            return Task { @MainActor [weak self] in
                guard let self,
                      self.isActive,
                      self.presentationID == expectedPresentationID else { return }
                await self.startInventoryScan(capturedRequest: capturedRequest, presentationID: expectedPresentationID)
            }
        }
    }

    func selectionAction(for expectedReport: IdentityReport) -> @MainActor () -> Void {
        let expectedPresentationID = presentationID
        let expectedReportPresentationID = reportPresentationID
        return { [weak self] in
            guard let self,
                  self.isActive,
                  self.canSelectFromInventory,
                  self.presentationID == expectedPresentationID,
                  let expectedReportPresentationID,
                  self.reportPresentationID == expectedReportPresentationID,
                  self.phase == .inspected,
                  !self.isLoading,
                  self.activeReadID == nil,
                  self.report == expectedReport,
                  self.selectedReference?.identityID == expectedReport.identityID,
                  self.selectedReference?.identityRevision == expectedReport.revision else { return }
            self.select(expectedReport)
        }
    }

    private func select(_ report: IdentityReport) {
        do {
            selectedIdentityCandidate = try selection(for: report)
            selectionMessage = "Selected locally for a later request. M06 must revalidate before key use."
        } catch let failure as Failure {
            selectedIdentityCandidate = nil
            selectionMessage = failure.code == .staleGeneration
                ? "The owner report is stale. Refresh before selecting."
                : "This identity does not satisfy the requested use policy."
        } catch {
            selectedIdentityCandidate = nil
            selectionMessage = "This identity does not satisfy the requested use policy."
        }
    }

    private func selection(for report: IdentityReport) throws -> IdentitySelection {
        guard let reference = selectedReference else { throw Self.staleFailure(scope: request.scope) }
        try Self.validate(report, against: reference, request: request, now: dependencies.now())
        let candidate = try IdentitySelection(
            identityID: report.identityID,
            signingKey: report.signingKey,
            keyOwner: report.keyOwner,
            keyGenerations: report.generations,
            policy: request.policy
        )
        let now = dependencies.now()
        try report.validate(selection: candidate, policy: request.policy, at: now)
        if dependencies.operations?.certificateStatus != nil {
            guard let checked = currentCertificateStatus, checked.expiration.result == .valid,
                  checked.revocation.status != .revoked,
                  !request.policy.requiresPositiveRevocationEvidence
                      || (checked.revocation.status == .good && checked.evidenceFreshUntil.map({ $0 > now }) == true) else {
                throw Failure(classification: .init(domain: .security, code: .unavailable, phase: .validating,
                    retry: .safeRead, effectCertainty: .unavailable, recoveryAction: .retrySafeRead), scope: request.scope)
            }
        }
        return candidate
    }

    private func isCurrent(readID: UUID, presentationID: UUID) -> Bool {
        self.presentationID == presentationID && activeReadID == readID
    }

    private func isCurrent(presentationID: UUID) -> Bool {
        isActive && self.presentationID == presentationID
    }

    private static func validate(
        _ report: IdentityReport,
        against reference: IdentityReference,
        request: IdentityPresentationRequest,
        now: Date
    ) throws {
        guard reference.scope == request.scope,
              reference.generations == request.generations,
              report.identityID == reference.identityID,
              report.scope == reference.scope,
              report.generations.session == nil,
              report.generations.account == reference.generations.account,
              report.generations.team == reference.generations.team,
              report.generations.device == reference.generations.device,
              report.generations.pairing == reference.generations.pairing,
              report.revision == reference.identityRevision,
              report.observedAt <= now else {
            throw Self.staleFailure(scope: request.scope)
        }
    }

    private static func validateRevision(
        _ candidate: IdentityReport,
        after current: IdentityReport?
    ) throws {
        guard let current else { return }
        guard candidate.revision.rawValue >= current.revision.rawValue else {
            throw Self.staleFailure(scope: candidate.scope)
        }
        guard candidate.revision != current.revision || candidate == current else {
            throw Self.staleFailure(scope: candidate.scope)
        }
    }

    private static func phase(for failure: Failure) -> IdentityPresentationPhase {
        switch failure.code {
        case .cancelled: .cancelled
        case .staleGeneration: .stale
        case .deadlineExceeded: .deadlineExceeded
        case .unavailable: .unavailable
        case .partialEffect: .partial
        case .unknownOutcome: .unknownOutcome
        default: .failed
        }
    }

    private static func staleFailure(scope: Scope) -> Failure {
        Failure(
            classification: FailureClassification(
                domain: .authorization,
                code: .staleGeneration,
                phase: .validating,
                retry: .newAttempt,
                effectCertainty: .unavailable,
                recoveryAction: .startNewAttempt
            ),
            scope: scope
        )
    }
}

extension IdentityPresentationModel {
    private var currentAuthority: IdentityPresentationAuthority? {
        guard let authority = request.authority, authority.owner.scope == request.scope,
              authority.owner.generations.account == request.generations.account,
              authority.owner.generations.team == request.generations.team,
              authority.configurationScope.identity.installationID == request.scope.installationID,
              authority.configurationScope.kind == .global || authority.configurationScope.identity == request.scope else {
            return nil
        }
        return authority
    }

    var currentCertificateStatus: CertificateStatusSnapshot? {
        guard isCurrentReport, let reportPresentationID, checkedReportID == reportPresentationID,
              certificateStatus?.revocation.identity == selectedReference else { return nil }
        return certificateStatus
    }

    var localIdentityLifecycle: IdentityLifecycleStatus? {
        guard isCurrentReport, keyTransfer?.identity == selectedReference else { return nil }
        return keyTransfer?.localLifecycle
    }

    private var admitsRevocationPreflight: Bool {
        if let localIdentityLifecycle { return localIdentityLifecycle.admitsNewCertificateRevocation }
        // A persisted-only inventory can report unknown while M06 checks the exact
        // owner binding. This path can only ask M06 to observe current eligibility.
        return report?.lifecycleStatus == .unknown || report?.lifecycleStatus.admitsNewCertificateRevocation == true
    }

    var pendingRevocationCertificateLabel: String? {
        pendingRevocations[request.scope].map { identityCertificateLabel($0.certificateID) }
    }

    var canReconcileRevocation: Bool {
        pendingRevocations[request.scope] != nil && unresolvedActions[request.scope]?.contains(.revoke) == true
    }

    func canStart(_ action: IdentityAction) -> Bool {
        guard isActive, !isLoading, activeAction == nil, ownerCalls[request.scope] == nil,
              unresolvedActions[request.scope]?.contains(action) != true,
              let operations = dependencies.operations, operations.scene() != nil else { return false }
        switch action {
        case .importIdentity:
            return operations.protectedImport != nil
        case .reconcileRevocation:
            return canReconcileRevocation && currentAuthority != nil
        case .revoke:
            return operations.makeRevocationRequest != nil && currentAuthority != nil && isCurrentReport
                && admitsRevocationPreflight
        case .export, .keyCopy:
            return operations.protectedTransfer != nil && isCurrentReport && keyTransfer?.identity == selectedReference
                && keyTransfer?.keyState == .transferable && keyTransfer?.policy == .exportable
        case .enableExport:
            return currentAuthority != nil && isCurrentReport && keyTransfer?.identity == selectedReference
                && keyTransfer?.keyState == .transferable && keyTransfer?.policy != .exportable
        case .disableExport:
            return currentAuthority != nil && isCurrentReport && keyTransfer?.identity == selectedReference
                && keyTransfer?.policy == .exportable && (localIdentityLifecycle ?? report?.lifecycleStatus) != .deleted
        }
    }

    func actionUnavailableReason(_ action: IdentityAction) -> String? {
        if unresolvedActions[request.scope]?.contains(action) == true {
            return "Check recovery for the existing operation."
        }
        guard !canStart(action), !isActing else { return nil }
        switch action {
        case .importIdentity:
            return dependencies.operations?.protectedImport == nil ? "Protected file input is unavailable in this session." : nil
        case .revoke:
            return !admitsRevocationPreflight
                ? "The identity owner does not admit new revocation for this lifecycle."
                : "Revocation requires the current identity and eligible Portal certificate."
        case .export, .keyCopy:
            return dependencies.operations?.protectedTransfer == nil
                ? "A protected destination selector is unavailable in this session."
                : "A current eligible key and explicit owner export policy are required."
        default: return nil
        }
    }

    func actionHandler(_ kind: IdentityAction) -> @MainActor () -> Void {
        let expectedPresentationID = presentationID
        let expectedReportID = reportPresentationID
        return { [weak self] in
            guard let self, self.presentationID == expectedPresentationID,
                  kind == .importIdentity || kind == .reconcileRevocation
                      || self.reportPresentationID == expectedReportID else { return }
            self.beginAction(kind)
        }
    }

    private func beginAction(_ kind: IdentityAction) {
        guard canStart(kind), let operations = dependencies.operations, let scene = operations.scene() else { return }
        let deadline: MonotonicDeadline
        do {
            deadline = try operations.deadline()
            guard !deadline.isExpired(at: operations.clock.now()) else {
                action = kind
                actionStatus = .expired
                return
            }
        } catch {
            action = kind
            actionStatus = .unavailable
            return
        }
        let operation = OperationIdentity(operationID: OperationID(rawValue: UUID()), attemptID: AttemptID(rawValue: UUID()))
        let invocation = IdentityPresentationInvocation(operation: operation, scope: request.scope,
            generations: request.generations, deadline: deadline)
        let presentation = IdentityInputPresentation(id: UUID(), action: kind)
        let identity = kind == .importIdentity || kind == .reconcileRevocation ? nil : selectedReference
        let capture = ActiveIdentityAction(presentation: presentation, lifetime: presentationID,
            request: request, invocation: invocation, scene: scene, identity: identity, reportID: reportPresentationID)
        activeAction = capture
        mostRecentAction = presentation.id
        isActing = true
        action = kind
        switch kind {
        case .importIdentity:
            actionStatus = .awaitingInput
            inputPresentation = presentation
        case .export, .keyCopy:
            actionStatus = .preparing
            chooseDestination(capture, with: operations)
        case .revoke:
            actionStatus = .preparing
            startRevocation(capture, with: operations)
        case .reconcileRevocation:
            actionStatus = .checking
            reconcileRevocation(capture, with: operations)
        case .enableExport, .disableExport:
            actionStatus = .awaitingAuthorization
            changeExportPolicy(capture, with: operations)
        }
    }

    func cancelInput(_ presentation: IdentityInputPresentation) {
        guard inputPresentation == presentation, let capture = activeAction,
              capture.presentation == presentation else { return }
        finish(capture, status: .cancelled)
    }

    func submitImport(_ presentation: IdentityInputPresentation, file: URL, password: String?) {
        guard let capture = claimInput(presentation, expected: .importIdentity),
              let operations = dependencies.operations, let importer = operations.protectedImport else { return }
        do {
            // The input issuer, outside presentation, owns the file and passphrase slots.
            let (input, discard) = try importer.issue(capture.invocation, file, password)
            guard input.operation == capture.invocation.operation, input.scope == capture.invocation.scope,
                  input.generations == capture.invocation.generations, input.format == .pkcs12,
                  input.deadline.instant <= capture.invocation.deadline.instant,
                  (input.password == nil) == (password == nil) else {
                discard()
                finish(capture, status: .stale)
                return
            }
            do { try input.validate(at: operations.clock.now()) }
            catch {
                discard()
                throw error
            }
            actionStatus = .awaitingAuthorization
            let origin = decisionOrigin(capture, target: .importIdentity, deadline: input.deadline)
            actionTask = Task { @MainActor [weak self] in
                defer { discard() }
                guard let self, self.beginOwnerCall(capture) else { return }
                let result = await IdentityDecisionOrigin.$current.withValue(origin) {
                    await importer.workflow.run(input, interaction: .foreground)
                }
                switch result {
                case .imported(let identity): self.finish(capture, status: .imported, refresh: true, select: identity)
                case .rejected(let failure): self.finish(capture, status: Self.actionFailure(failure, action: .importIdentity))
                case .reconciliationRequired: self.finish(capture, status: .recoveryRequired)
                }
            }
        } catch { finish(capture, status: Self.actionFailure(error, action: .importIdentity)) }
    }

    func rejectFileSelection(_ presentation: IdentityInputPresentation) {
        guard inputPresentation == presentation, let capture = activeAction,
              capture.presentation == presentation else { return }
        finish(capture, status: .malformedInput)
    }

    func submitTransfer(_ presentation: IdentityInputPresentation, password: String) {
        guard presentation.action.transferPurpose != nil,
              let capture = claimInput(presentation, expected: presentation.action),
              let proposal = capture.destination, let operations = dependencies.operations,
              let transfer = operations.protectedTransfer else { return }
        do {
            let (protection, discard) = try transfer.issueProtection(proposal, password)
            do {
                guard let passphrase = protection.passphrase,
                      protection.requiresPassphrase, passphrase.deadline.instant <= proposal.deadline.instant else {
                    throw Self.staleFailure(scope: proposal.identity.scope)
                }
                try protection.validate(operation: proposal.operation, scope: proposal.identity.scope,
                    generations: proposal.identity.generations, at: operations.clock.now())
            } catch {
                discard()
                throw error
            }
            actionStatus = .awaitingAuthorization
            let origin = decisionOrigin(capture, target: .transfer(proposal), deadline: proposal.deadline)
            actionTask = Task { @MainActor [weak self] in
                defer { discard() }
                guard let self, self.beginOwnerCall(capture) else { return }
                let status = await IdentityDecisionOrigin.$current.withValue(origin) {
                    switch proposal.purpose {
                    case .portableExport:
                        let workflow = P12IdentityExport(identities: self.dependencies.identities, clock: operations.clock)
                        switch await workflow.run(proposal, protection: protection, interaction: .foreground) {
                        case .delivered: return IdentityActionStatus.delivered
                        case .rejected(let failure): return Self.actionFailure(failure, action: .export)
                        case .reconciliationRequired(let failure): return Self.uncertainFailure(failure)
                        }
                    case .protectedKeyCopy:
                        let workflow = PrivateKeyInspectionAndEditing(identities: self.dependencies.identities, clock: operations.clock)
                        switch await workflow.copy(proposal, protection: protection, interaction: .foreground) {
                        case .delivered: return IdentityActionStatus.delivered
                        case .rejected(let failure): return Self.actionFailure(failure, action: .keyCopy)
                        case .reconciliationRequired(let failure): return Self.uncertainFailure(failure)
                        }
                    }
                }
                self.finish(capture, status: status)
            }
        } catch { finish(capture, status: Self.actionFailure(error, action: presentation.action)) }
    }

    private func chooseDestination(_ capture: ActiveIdentityAction, with operations: IdentityPresentationOperations) {
        guard let identity = capture.identity, let purpose = capture.presentation.action.transferPurpose,
              let transfer = operations.protectedTransfer else {
            finish(capture, status: .unavailable)
            return
        }
        actionTask = Task { @MainActor [weak self] in
            guard let self, self.isCurrent(capture) else { return }
            do {
                let proposed = try await transfer.select(capture.invocation, identity, purpose)
                guard self.isCurrent(capture) else { return }
                guard let proposed else {
                    self.finish(capture, status: .cancelled)
                    return
                }
                guard proposed.identity == identity, proposed.operation == capture.invocation.operation,
                      proposed.purpose == purpose, proposed.deadline.instant <= capture.invocation.deadline.instant else {
                    self.finish(capture, status: .stale)
                    return
                }
                try proposed.validate(at: operations.clock.now())
                self.activeAction?.destination = proposed
                self.inputPresentation = capture.presentation
                self.actionStatus = .awaitingInput
            } catch { self.finish(capture, status: Self.actionFailure(error, action: capture.presentation.action)) }
        }
    }

    private func startRevocation(_ capture: ActiveIdentityAction, with operations: IdentityPresentationOperations) {
        guard let identity = capture.identity, let certificate = report?.certificate.certificateID,
              let authority = currentAuthority, let makeRequest = operations.makeRevocationRequest else {
            finish(capture, status: .unavailable)
            return
        }
        actionTask = Task { @MainActor [weak self] in
            guard let self, self.isCurrent(capture) else { return }
            do {
                let proposed = try await makeRequest(capture.invocation, identity, certificate, authority)
                guard self.isCurrent(capture) else { return }
                guard let proposed else {
                    self.finish(capture, status: .unavailable)
                    return
                }
                guard proposed.identity == identity, proposed.certificateID == certificate,
                      proposed.operation == capture.invocation.operation, proposed.owner == authority.owner,
                      proposed.configurationScope == authority.configurationScope,
                      proposed.configurationRevision == authority.configurationRevision,
                      proposed.intent.deadline.instant <= capture.invocation.deadline.instant else {
                    self.finish(capture, status: .stale)
                    return
                }
                try await operations.inspection.inspectCertificateRevocation(proposed)
                guard self.beginOwnerCall(capture) else { return }
                self.pendingRevocations[capture.request.scope] = proposed
                self.actionStatus = .awaitingAuthorization
                let origin = self.decisionOrigin(capture, target: .revocation(proposed), deadline: proposed.intent.deadline)
                let workflow = CertificateRevocation(identities: self.dependencies.identities)
                let result = try await IdentityDecisionOrigin.$current.withValue(origin) {
                    try await workflow.run(proposed, interaction: .foreground)
                }
                self.finishRevocation(capture, original: proposed, result: result)
            } catch {
                let status = Self.actionFailure(error, action: .revoke)
                self.finish(capture, status: status)
            }
        }
    }

    private func reconcileRevocation(_ capture: ActiveIdentityAction, with operations: IdentityPresentationOperations) {
        guard let original = pendingRevocations[capture.request.scope], let authority = currentAuthority else {
            finish(capture, status: .unavailable)
            return
        }
        let resolution = IdentityCertificateRevocationResolution(owner: authority.owner,
            configurationRevision: authority.configurationRevision, deadline: capture.invocation.deadline)
        actionTask = Task { @MainActor [weak self] in
            guard let self, self.beginOwnerCall(capture) else { return }
            do {
                let workflow = CertificateRevocation(identities: self.dependencies.identities)
                let result = try await workflow.reconcile(original, resolution: resolution)
                self.finishRevocation(capture, original: original, result: result)
            } catch { self.finish(capture, status: Self.actionFailure(error, action: .reconcileRevocation)) }
        }
    }

    private func finishRevocation(_ capture: ActiveIdentityAction, original: IdentityCertificateRevocationRequest,
                                  result: IdentityCertificateRevocationResult) {
        let identity = result.identity, previous = original.identity
        guard result.operation == original.operation, identity.identityID == previous.identityID,
              identity.scope == previous.scope, identity.generations == previous.generations,
              result.state == .revoked ? (identity.identityRevision.rawValue > previous.identityRevision.rawValue
                  && identity.inventoryRevision.rawValue > previous.inventoryRevision.rawValue) : identity == previous else {
            finish(capture, status: .recoveryRequired)
            return
        }
        let status: IdentityActionStatus
        switch result.state {
        case .reserved, .possiblyDispatched, .unknown: status = .recoveryRequired
        case .notDispatched: status = .notDispatched
        case .confirmedRejection: status = .remoteRejection
        case .confirmedSuccessPendingOwner: status = .localCompletionPending
        case .revoked: status = .revoked
        case .partial: status = .partial
        }
        finish(capture, status: status, refresh: result.state == .revoked)
    }

    private func changeExportPolicy(_ capture: ActiveIdentityAction, with operations: IdentityPresentationOperations) {
        guard let authority = currentAuthority, let identity = capture.identity else {
            finish(capture, status: .unavailable)
            return
        }
        actionTask = Task { @MainActor [weak self] in
            guard let self, self.isCurrent(capture) else { return }
            do {
                let state: IdentityKeyExportability = capture.presentation.action == .enableExport ? .exportable : .nonExportable
                let change = try IdentityExportabilityChange(identity: identity, operation: capture.invocation.operation,
                    state: state, ownerScope: authority.owner, deadline: capture.invocation.deadline)
                guard self.beginOwnerCall(capture) else { return }
                let origin = self.decisionOrigin(capture, target: .exportPolicy(change), deadline: change.deadline)
                let updated = try await IdentityDecisionOrigin.$current.withValue(origin) {
                    try await self.dependencies.identities.changeKeyExportability(change, interaction: .foreground)
                }
                guard updated.identityID == identity.identityID, updated.scope == identity.scope,
                      updated.generations == identity.generations,
                      updated.identityRevision.rawValue > identity.identityRevision.rawValue,
                      updated.inventoryRevision.rawValue > identity.inventoryRevision.rawValue else {
                    self.finish(capture, status: .recoveryRequired)
                    return
                }
                self.finish(capture, status: .policyChanged, refresh: true)
            } catch { self.finish(capture, status: Self.actionFailure(error, action: capture.presentation.action)) }
        }
    }

    private func claimInput(_ presentation: IdentityInputPresentation, expected: IdentityAction) -> ActiveIdentityAction? {
        guard presentation.action == expected, inputPresentation == presentation,
              let capture = activeAction, capture.presentation == presentation, isCurrent(capture) else { return nil }
        guard let operations = dependencies.operations else { return nil }
        guard !capture.invocation.deadline.isExpired(at: operations.clock.now()) else {
            finish(capture, status: .expired)
            return nil
        }
        inputPresentation = nil
        return capture
    }

    private func beginOwnerCall(_ capture: ActiveIdentityAction) -> Bool {
        guard isCurrent(capture), ownerCalls[capture.request.scope] == nil else { return false }
        ownerCalls[capture.request.scope] = capture.presentation.id
        return true
    }

    private func decisionOrigin(_ capture: ActiveIdentityAction, target: IdentityDecisionTarget,
                                deadline: MonotonicDeadline) -> IdentityDecisionOrigin {
        let purpose = capture.presentation.action.decisionPurpose
        let generations = purpose == .revocation || purpose == .exportPolicy
            ? capture.request.authority?.owner.generations ?? capture.invocation.generations : capture.invocation.generations
        return IdentityDecisionOrigin(scene: capture.scene, purpose: purpose, operation: capture.invocation.operation,
            scope: capture.invocation.scope, target: target, validity: capture.decisionValidity,
            generations: generations, deadline: deadline, didAnswer: { [weak self] in
                guard let self, self.isCurrent(capture) else { return }
                self.actionStatus = .processing
            })
    }

    private func isCurrent(_ capture: ActiveIdentityAction) -> Bool {
        guard isActive, !Task.isCancelled, presentationID == capture.lifetime,
              activeAction?.presentation == capture.presentation, request == capture.request,
              capture.scene == dependencies.operations?.scene() else { return false }
        return capture.identity == nil || (capture.identity == selectedReference && capture.reportID == reportPresentationID)
    }

    private func invalidateOperation() {
        let captured = activeAction
        captured?.decisionValidity.invalidate()
        actionTask?.cancel()
        actionTask = nil
        activeAction = nil
        inputPresentation = nil
        isActing = false
        if let captured, ownerCalls[captured.request.scope] != captured.presentation.id {
            actionStatus = .cancelled
        }
    }

    private func finish(_ capture: ActiveIdentityAction, status: IdentityActionStatus, refresh: Bool = false,
                        select: IdentityID? = nil) {
        let scope = capture.request.scope
        let matchesDisplay = mostRecentAction == capture.presentation.id && request == capture.request
        let wasOwnerCall = ownerCalls[scope] == capture.presentation.id
        guard wasOwnerCall || matchesDisplay else { return }
        let current = isCurrent(capture)
        let boundTarget = capture.identity == nil || selectedReference?.identityID == capture.identity?.identityID
        let kind = capture.presentation.action
        let recoveryKind = kind == .reconcileRevocation ? .revoke : kind
        if status.requiresRecovery { unresolvedActions[scope, default: []].insert(recoveryKind) }
        if kind == .revoke || kind == .reconcileRevocation {
            if status == .revoked || status == .remoteRejection || status == .notDispatched {
                unresolvedActions[scope]?.remove(.revoke)
                pendingRevocations[scope] = nil
            } else if kind == .revoke && !status.requiresRecovery {
                pendingRevocations[scope] = nil
            }
        }
        if wasOwnerCall { ownerCalls[scope] = nil }
        guard matchesDisplay else { return }
        if activeAction?.presentation == capture.presentation {
            capture.decisionValidity.invalidate()
            activeAction = nil
            actionTask = nil
            inputPresentation = nil
            isActing = false
        }
        // An authoritative completion can still be displayed in its own scope after a view
        // disappears. Stale effects never drive selection or refresh in a new presentation.
        if boundTarget { actionStatus = status }
        if current && refresh {
            let lifetime = capture.lifetime
            Task { @MainActor [weak self] in
                guard let self, self.isCurrent(presentationID: lifetime),
                      self.mostRecentAction == capture.presentation.id, !self.isActing else { return }
                await self.startInventoryScan(capturedRequest: capture.request, presentationID: lifetime, prefer: select)
            }
        }
    }

    private static func actionFailure(_ error: any Error, action: IdentityAction) -> IdentityActionStatus {
        if error is CancellationError { return .cancelled }
        guard let failure = error as? Failure else { return .failed }
        if failure.effectCertainty == .partial || failure.code == .partialEffect { return .partial }
        if failure.effectCertainty == .unknown || failure.code == .unknownOutcome { return .recoveryRequired }
        switch failure.code {
        case .cancelled: return .cancelled
        case .deadlineExceeded: return .expired
        case .staleGeneration: return .stale
        case .unavailable: return .unavailable
        case .userRejected: return .refused
        case .duplicateIdentity: return .duplicate
        case .conflictingIdentity: return .conflicting
        case .invalidInput: return .malformedInput
        case .integrityFailure where action == .importIdentity: return .verificationFailed
        case .persistenceFailure: return .storageFailure
        default: return .failed
        }
    }

    private static func uncertainFailure(_ failure: Failure) -> IdentityActionStatus {
        failure.effectCertainty == .partial || failure.code == .partialEffect ? .partial : .recoveryRequired
    }

    private func invalidateEvidence() {
        evidenceTask?.cancel()
        evidenceTask = nil
        checkedReportID = nil
        keyTransfer = nil
        statusReadFailure = nil
    }

    private func readOwnerEvidence(for identity: IdentityReference) {
        guard let operations = dependencies.operations, let reportID = reportPresentationID,
              let certificate = report?.certificate.certificateID else { return }
        evidenceTask?.cancel()
        let expectedLifetime = presentationID
        let expectedAuthority = currentAuthority
        func stillCurrent(_ model: IdentityPresentationModel) -> Bool {
            !Task.isCancelled && model.isCurrent(presentationID: expectedLifetime)
                && model.selectedReference == identity && model.reportPresentationID == reportID
        }

        evidenceTask = Task { @MainActor [weak self] in
            guard let self, stillCurrent(self) else { return }
            let deadline: MonotonicDeadline
            do { deadline = try operations.deadline() }
            catch { self.statusReadFailure = .unavailable; return }
            let operation = OperationIdentity(operationID: OperationID(rawValue: UUID()), attemptID: AttemptID(rawValue: UUID()))
            if let status = operations.certificateStatus {
                do {
                    let result = try await status.inspect(CertificateStatusRequest(identity: identity, operation: operation,
                        deadline: deadline, policy: self.request.policy))
                    guard stillCurrent(self) else { return }
                    guard result.revocation.identity == identity, result.revocation.certificateID == certificate else {
                        throw Self.staleFailure(scope: identity.scope)
                    }
                    self.checkedReportID = reportID
                    self.certificateStatus = result
                    self.statusReadFailure = nil
                    if !self.isCurrentReportSelectable {
                        self.selectedIdentityCandidate = nil
                        self.selectionMessage = nil
                    }
                } catch {
                    guard stillCurrent(self) else { return }
                    self.statusReadFailure = (error as? Failure).map(Self.phase(for:)) ?? .failed
                }
            }
            do {
                let evidence = try await operations.inspection.inspectKeyTransfer(
                    IdentityCertificateMaterialRequest(identity: identity, operation: operation, deadline: deadline))
                guard stillCurrent(self) else { return }
                if evidence.identity == identity { self.keyTransfer = evidence }
            } catch {
                guard stillCurrent(self) else { return }
                self.keyTransfer = nil
            }
            guard let expectedAuthority, let discover = operations.discover else { return }
            do {
                let snapshot = try await discover(expectedAuthority, deadline)
                guard stillCurrent(self) else { return }
                guard snapshot.scope == expectedAuthority.owner,
                      snapshot.identityInventoryAttestation.inventoryRevision == self.inventoryRevision else { return }
                self.discoveredCertificates = snapshot.certificates
            } catch {
                // A failed observation leaves only the last, explicitly historical Portal list.
            }
        }
    }
}
