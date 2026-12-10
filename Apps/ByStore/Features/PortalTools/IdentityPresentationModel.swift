import Combine
import CryptoKit
import Foundation
import ByStoreDomain

struct IdentityPresentationRequest: Sendable {
    /// Optional route preference only. The identity must still appear in the exact M06 inventory.
    let identityID: IdentityID?
    let scope: Scope
    let generations: ContextGenerations
    let policy: IdentityPolicy

    init(
        identityID: IdentityID? = nil,
        scope: Scope,
        generations: ContextGenerations,
        policy: IdentityPolicy
    ) {
        self.identityID = identityID
        self.scope = scope
        self.generations = generations
        self.policy = policy
    }
}

struct IdentityPresentationDependencies: Sendable {
    let identities: any IdentitiesPort
    let now: @Sendable () -> Date

    init(
        identities: any IdentitiesPort,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.identities = identities
        self.now = now
    }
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

    var isCurrentReportSelectable: Bool {
        guard isActive,
              canSelectFromInventory,
              reportPresentationID != nil,
              phase == .inspected,
              !isLoading,
              activeReadID == nil,
              let report,
              let selectedReference else { return false }
        guard report.identityID == selectedReference.identityID,
              report.scope == selectedReference.scope,
              report.generations == selectedReference.generations,
              report.revision == selectedReference.identityRevision else { return false }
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
        presentationID capturedPresentationID: UUID
    ) async {
        guard isCurrent(presentationID: capturedPresentationID) else { return }
        nextCursor = nil
        pendingInventory = []
        pendingInventoryRevision = nil
        canSelectFromInventory = false
        await readInventoryPage(
            after: nil,
            capturedRequest: capturedRequest,
            presentationID: capturedPresentationID,
            preferredIdentityID: selectedReference?.identityID ?? capturedRequest.identityID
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

    /// Rebinding invalidates callbacks and scans, even when a caller later returns to an equal-looking scope.
    func replaceRequest(_ replacement: IdentityPresentationRequest) {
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
        try report.validate(selection: candidate, policy: request.policy, at: dependencies.now())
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
