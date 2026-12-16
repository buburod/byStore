import ByStoreDomain
import Foundation

/// Coordinates bounded, read-only recovery observations for M01.
///
/// The report is a preservation and admission input only. This coordinator never resolves
/// holds, reserves resources, proposes or executes cleanup, or changes journal history.
public struct ResourceRecoveryCoordinator: ResourceRecoveryCoordinatorPort, Sendable {
    /// Bounds all participant reads in one recovery view. A provider page is itself bounded to
    /// `RecoveryInventoryPage.capacity`; exhausting this limit produces an incomplete report.
    public static let maximumPageReads = 1_024
    private static let zeroUUID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))

    private let persistence: any PersistenceResourceRecoveryPort
    private let owners: [ProtectedValueOwner: any ResourceOwnerRecoveryPort]
    private let journal: any RecoveryJournalDiscoveryPort
    private let outbox: any RecoveryOutboxDiscoveryPort
    private let clock: any MonotonicClock
    private let runGate: RecoveryRunGate

    public init(
        persistence: any PersistenceResourceRecoveryPort,
        owners ownerPorts: [any ResourceOwnerRecoveryPort],
        journal: any RecoveryJournalDiscoveryPort,
        outbox: any RecoveryOutboxDiscoveryPort,
        clock: any MonotonicClock
    ) throws {
        var owners: [ProtectedValueOwner: any ResourceOwnerRecoveryPort] = [:]
        for owner in ownerPorts {
            guard owners[owner.owner] == nil else {
                throw Self.failure(.invalidInput, phase: .validating)
            }
            owners[owner.owner] = owner
        }
        self.persistence = persistence
        self.owners = owners
        self.journal = journal
        self.outbox = outbox
        self.clock = clock
        self.runGate = RecoveryRunGate()
    }

    public func recover(_ request: ResourceRecoveryRequest) async throws -> ResourceRecoveryReport {
        try check(request)
        guard await runGate.acquire() else {
            throw Self.failure(.unavailable, scope: Self.installationScope(request.installationID))
        }
        let report: ResourceRecoveryReport
        do {
            // Actor acquisition is a suspension point. Revalidate cancellation and deadline
            // before opening a recovery view so a stale waiter cannot begin new discovery.
            try check(request)
            report = try await performRecovery(request)
        } catch {
            await runGate.release()
            throw error
        }
        await runGate.release()
        // Gate release suspends. Recheck the request immediately before returning the report so
        // a cancellation or expired deadline at this publication boundary cannot publish it.
        try check(request)
        return report
    }

    private func performRecovery(_ request: ResourceRecoveryRequest) async throws -> ResourceRecoveryReport {
        let view: ResourceRecoveryView
        let report: ResourceRecoveryReport
        do {
            view = try await persistence.beginRecovery(request)
        } catch {
            try check(request)
            if error is CancellationError {
                throw Self.failure(.cancelled, scope: Self.installationScope(request.installationID))
            }
            guard let issue = Self.partialIssue(for: error) else { throw error }
            return try ResourceRecoveryReport(
                installationID: request.installationID,
                coverage: .incomplete(issue),
                findings: [],
                omittedFindingCount: 0
            )
        }

        do {
            try view.validate(at: clock.now())
            guard view.revision.scope.installationID == request.installationID,
                  view.deadline == request.deadline else {
                throw Self.failure(.staleGeneration, scope: view.revision.scope)
            }
            report = try await collect(view: view)
            try view.validate(at: clock.now())
        } catch {
            // Closing the read view is not a recovery effect. Always release it after a failed
            // or cancelled collection; preserve the primary typed failure.
            await persistence.endRecovery(view)
            if Task.isCancelled || error is CancellationError {
                throw Self.failure(.cancelled, scope: view.revision.scope)
            }
            throw error
        }
        await persistence.endRecovery(view)
        try view.validate(at: clock.now())
        if Task.isCancelled { throw Self.failure(.cancelled, scope: view.revision.scope) }
        return report
    }

    private func collect(view: ResourceRecoveryView) async throws -> ResourceRecoveryReport {
        var evidence = RecoveryEvidence()
        var pageReads = 0

        let partitionQuery = try RecoveryInventoryQuery(view: view, target: .partitions)
        let partitionPages = try await collectPages(query: partitionQuery, remainingReads: Self.maximumPageReads) {
            try await persistence.partitions($0)
        }
        pageReads += partitionPages.reads
        if let issue = partitionPages.issue {
            evidence.addIssue(.partitions, issue)
        }
        evidence.markPartitionCoverage(complete: partitionPages.issue == nil)

        var seenPartitions = Set<RecoveryPartition>()
        let partitions = partitionPages.entries.sorted { Self.partitionKey($0) < Self.partitionKey($1) }
        for partition in partitions {
            try view.validate(at: clock.now())
            guard partition.scope.installationID == view.revision.scope.installationID,
                  seenPartitions.insert(partition).inserted else {
                throw Self.failure(.integrityFailure, scope: view.revision.scope)
            }

            guard pageReads < Self.maximumPageReads else {
                evidence.addIssue(.partitions, .partial)
                break
            }

            let ownerPort = owners[partition.owner]
            let ownerTarget = RecoveryInventoryTarget.owner(partition)
            let ownerResult: PageCollection<RecoveryOwnerReference>
            if let ownerPort, ownerPort.owner == partition.owner {
                let query = try RecoveryInventoryQuery(view: view, target: ownerTarget)
                ownerResult = try await collectPages(query: query, remainingReads: Self.maximumPageReads - pageReads) {
                    try await ownerPort.inventory($0)
                }
                pageReads += ownerResult.reads
            } else {
                ownerResult = PageCollection(entries: [], issue: .unknownOwner, reads: 0)
            }
            if let issue = ownerResult.issue { evidence.addIssue(ownerTarget, issue) }
            evidence.markOwnerCoverage(partition, complete: ownerResult.issue == nil)
            for reference in ownerResult.entries {
                guard reference.resource.key.partition == partition else {
                    throw Self.failure(.integrityFailure, scope: partition.scope)
                }
                guard reference.committedRevision.schemaID == view.revision.schemaID,
                      reference.committedRevision.schemaVersion == view.revision.schemaVersion,
                      reference.committedRevision.scope.installationID == view.revision.scope.installationID,
                      reference.committedRevision.value > 0 else {
                    throw Self.failure(.staleGeneration, scope: partition.scope)
                }
                evidence.record(reference.resource)
                switch reference.source {
                case .committed, .retained:
                    evidence.recordOwnerReference(reference.resource.key, pending: false)
                case .staged, .pendingRecovery:
                    evidence.recordOwnerReference(reference.resource.key, pending: true)
                }
            }

            guard pageReads < Self.maximumPageReads else {
                evidence.addIssue(.journal(partition), .partial)
                evidence.addIssue(.outbox(partition), .partial)
                evidence.addIssue(.storage(partition), .partial)
                evidence.markStorageCoverage(partition, complete: false)
                continue
            }

            let journalTarget = RecoveryInventoryTarget.journal(partition)
            let journalQuery = try RecoveryInventoryQuery(view: view, target: journalTarget)
            let journalPages = try await collectPages(query: journalQuery, remainingReads: Self.maximumPageReads - pageReads) {
                try await journal.journalInventory($0)
            }
            pageReads += journalPages.reads
            if let issue = journalPages.issue { evidence.addIssue(journalTarget, issue) }
            evidence.markJournalCoverage(partition, complete: journalPages.issue == nil)
            for entry in journalPages.entries {
                switch entry {
                case .operationHold(let hold):
                    guard hold.resource.key.partition == partition else {
                        throw Self.failure(.integrityFailure, scope: partition.scope)
                    }
                    evidence.record(hold.resource)
                    evidence.recordHold(hold.resource.key)
                case .incompleteCleanup(let receipt):
                    guard receipt.identity.resource.key.partition == partition else {
                        throw Self.failure(.integrityFailure, scope: partition.scope)
                    }
                    guard Self.sameRevisionLane(receipt.storeRevision, view.revision),
                          receipt.storeRevision.value <= view.revision.value else {
                        throw Self.failure(.staleGeneration, scope: partition.scope)
                    }
                    evidence.record(receipt.identity.resource)
                    evidence.recordHold(receipt.identity.resource.key)
                    evidence.recordCleanup(receipt)
                case .unknownLegacy(let unknown):
                    guard unknown.scope.installationID == partition.scope.installationID else {
                        throw Self.failure(.integrityFailure, scope: partition.scope)
                    }
                    evidence.recordUnresolvedLegacyOwnership(in: partition)
                    evidence.addIssue(journalTarget, .unknownOwner)
                }
            }

            guard pageReads < Self.maximumPageReads else {
                evidence.addIssue(.outbox(partition), .partial)
                evidence.addIssue(.storage(partition), .partial)
                evidence.markStorageCoverage(partition, complete: false)
                continue
            }

            let outboxTarget = RecoveryInventoryTarget.outbox(partition)
            let outboxQuery = try RecoveryInventoryQuery(view: view, target: outboxTarget)
            let outboxPages = try await collectPages(query: outboxQuery, remainingReads: Self.maximumPageReads - pageReads) {
                try await outbox.outboxEntries($0)
            }
            pageReads += outboxPages.reads
            if let issue = outboxPages.issue { evidence.addIssue(outboxTarget, issue) }
            evidence.markOutboxCoverage(partition, complete: outboxPages.issue == nil)
            for entry in outboxPages.entries {
                switch entry {
                case .hold(let hold):
                    guard hold.resource.key.partition == partition else {
                        throw Self.failure(.integrityFailure, scope: partition.scope)
                    }
                    evidence.record(hold.resource)
                    evidence.recordHold(hold.resource.key)
                case .unknownLegacy(let unknown):
                    guard unknown.scope.installationID == partition.scope.installationID else {
                        throw Self.failure(.integrityFailure, scope: partition.scope)
                    }
                    evidence.recordUnresolvedLegacyOwnership(in: partition)
                    evidence.addIssue(outboxTarget, .unknownOwner)
                }
            }

            guard pageReads < Self.maximumPageReads else {
                evidence.addIssue(.storage(partition), .partial)
                evidence.markStorageCoverage(partition, complete: false)
                continue
            }

            let storageTarget = RecoveryInventoryTarget.storage(partition)
            let storageQuery = try RecoveryInventoryQuery(view: view, target: storageTarget)
            let storagePages = try await collectPages(query: storageQuery, remainingReads: Self.maximumPageReads - pageReads) {
                try await persistence.storageInventory($0)
            }
            pageReads += storagePages.reads
            if let issue = storagePages.issue { evidence.addIssue(storageTarget, issue) }
            evidence.markStorageCoverage(partition, complete: storagePages.issue == nil)
            for entry in storagePages.entries {
                guard entry.resource.key.partition == partition else {
                    throw Self.failure(.integrityFailure, scope: partition.scope)
                }
                evidence.record(entry.resource)
                evidence.recordStorageEntry(entry)
            }
        }

        evidence.finishResourceFindings()
        return try evidence.report(installationID: view.revision.scope.installationID)
    }

    private func collectPages<Entry: Hashable & Sendable>(
        query: RecoveryInventoryQuery,
        remainingReads: Int,
        read: @Sendable (RecoveryInventoryRequest) async throws -> RecoveryInventoryPage<Entry>
    ) async throws -> PageCollection<Entry> {
        var entries: [Entry] = []
        var uniqueEntries = Set<Entry>()
        var request = try RecoveryInventoryRequest(query: query)
        var reads = 0
        var scannedCount: UInt64 = 0
        var cursorIDs = Set<UUID>()
        var producerInventoryRevision: UInt64?

        while true {
            try query.view.validate(at: clock.now())
            guard reads < remainingReads else {
                return PageCollection(entries: entries, issue: .partial, reads: reads)
            }

            let page: RecoveryInventoryPage<Entry>
            do {
                page = try await read(request)
            } catch {
                try query.view.validate(at: clock.now())
                if error is CancellationError || Task.isCancelled {
                    throw Self.failure(.cancelled, scope: query.view.revision.scope)
                }
                guard let issue = Self.partialIssue(for: error) else { throw error }
                return PageCollection(entries: entries, issue: issue, reads: reads + 1)
            }
            reads += 1
            try query.view.validate(at: clock.now())

            guard page.request == request else {
                throw Self.failure(.staleGeneration, scope: query.view.revision.scope)
            }
            for entry in page.entries {
                guard uniqueEntries.insert(entry).inserted else {
                    throw Self.failure(.integrityFailure, scope: query.view.revision.scope)
                }
                entries.append(entry)
            }
            let (nextCount, overflow) = scannedCount.addingReportingOverflow(UInt64(page.entries.count))
            guard !overflow else { throw Self.failure(.integrityFailure, scope: query.view.revision.scope) }

            switch page.end {
            case .next(let cursor):
                guard cursor.query == query, cursor.scannedCount == nextCount,
                      cursor.scannedCount > scannedCount,
                      cursor.id != Self.zeroUUID,
                      cursorIDs.insert(cursor.id).inserted,
                      query.acceptsCursorInventoryRevision(cursor.inventoryRevision) else {
                    throw Self.failure(.staleGeneration, scope: query.view.revision.scope)
                }
                if query.usesIndependentInventoryRevision {
                    guard let revision = cursor.inventoryRevision,
                          producerInventoryRevision.map({ $0 == revision }) ?? true else {
                        throw Self.failure(.staleGeneration, scope: query.view.revision.scope)
                    }
                    producerInventoryRevision = revision
                }
                scannedCount = nextCount
                request = try RecoveryInventoryRequest(query: query, after: cursor)

            case .complete(let attestation):
                guard attestation.query == query, attestation.scannedCount == nextCount,
                      attestation.id != Self.zeroUUID,
                      query.acceptsTerminalInventoryRevision(attestation.inventoryRevision) else {
                    throw Self.failure(.staleGeneration, scope: query.view.revision.scope)
                }
                if query.usesIndependentInventoryRevision {
                    guard producerInventoryRevision.map({ $0 == attestation.inventoryRevision }) ?? true else {
                        throw Self.failure(.staleGeneration, scope: query.view.revision.scope)
                    }
                } else if attestation.inventoryRevision != query.view.revision.value {
                    throw Self.failure(.staleGeneration, scope: query.view.revision.scope)
                }
                return PageCollection(entries: entries, issue: nil, reads: reads)

            case .incomplete(let issue):
                return PageCollection(entries: entries, issue: issue, reads: reads)
            }
        }
    }

    private func check(_ request: ResourceRecoveryRequest) throws {
        if Task.isCancelled { throw Self.failure(.cancelled, scope: Self.installationScope(request.installationID)) }
        let now = clock.now()
        if Task.isCancelled { throw Self.failure(.cancelled, scope: Self.installationScope(request.installationID)) }
        if request.deadline.isExpired(at: now) {
            throw Self.failure(.deadlineExceeded, scope: Self.installationScope(request.installationID))
        }
    }

    private static func partialIssue(for error: any Error) -> RecoveryInventoryIssue? {
        guard let failure = error as? Failure else {
            return error is CancellationError ? nil : .unavailable
        }
        switch failure.code {
        case .cancelled, .deadlineExceeded, .invalidInput:
            return nil
        case .staleGeneration:
            return .stale
        case .integrityFailure, .invariantViolation:
            return .corrupt
        case .userRejected, .duplicateIdentity, .conflictingIdentity:
            return .unknownOwner
        case .partialEffect:
            return .partial
        case .unavailable, .backendFailure, .transportFailure, .persistenceFailure, .unknownOutcome:
            return .unavailable
        }
    }

    private static func installationScope(_ installationID: InstallationID) -> Scope? {
        try? Scope(installationID: installationID)
    }

    private static func sameRevisionLane(_ lhs: StoreRevision, _ rhs: StoreRevision) -> Bool {
        lhs.schemaID == rhs.schemaID
            && lhs.schemaVersion == rhs.schemaVersion
            && lhs.scope == rhs.scope
            && lhs.generations == rhs.generations
    }

    private static func failure(
        _ code: FailureCode,
        phase: FailurePhase = .inspected,
        scope: Scope? = nil
    ) -> Failure {
        let cancelled = code == .cancelled
        return Failure(classification: FailureClassification(
            domain: cancelled ? .cancellation : .persistence,
            code: code,
            phase: phase,
            retry: code == .unavailable ? .safeRead : (cancelled ? .newAttempt : .never),
            effectCertainty: cancelled ? .cancelled : .unavailable,
            recoveryAction: code == .unavailable ? .retrySafeRead : .none
        ), scope: scope)
    }

    fileprivate static func partitionKey(_ partition: RecoveryPartition) -> String {
        let scope = partition.scope
        let storage: String
        switch partition.storage {
        case .vault: storage = "vault"
        case .files(let rootID): storage = "files:\(rootID.uuidString.lowercased())"
        }
        return [
            partition.family.rawValue,
            scope.installationID.rawValue.uuidString.lowercased(),
            scope.accountID?.rawValue.uuidString.lowercased() ?? "-",
            scope.teamID?.rawValue ?? "-",
            scope.deviceID?.rawValue.uuidString.lowercased() ?? "-",
            String(reflecting: scope.appID),
            scope.sourceID?.rawValue.uuidString.lowercased() ?? "-",
            storage
        ].joined(separator: "|")
    }
}

/// ResourceRecoveryStore owns one active recovery view. Reject overlapping calls made through
/// this coordinator so one caller cannot invalidate another caller's scoped discovery session.
private actor RecoveryRunGate {
    private var isRunning = false

    func acquire() -> Bool {
        guard !isRunning else { return false }
        isRunning = true
        return true
    }

    func release() {
        isRunning = false
    }
}

private struct PageCollection<Entry: Hashable & Sendable> {
    let entries: [Entry]
    let issue: RecoveryInventoryIssue?
    let reads: Int
}

private struct RecoveryEvidence {
    private var findings = Set<ResourceRecoveryFinding>()
    private var resources: [RecoveryResourceKey: RecoveryResource] = [:]
    private var dispositions: [RecoveryResourceKey: RecoveryResourceDisposition] = [:]
    private var conflicts = Set<RecoveryResourceKey>()
    private var unresolvedLegacyOwnership = Set<RecoveryPartition>()
    private var ownerReferenced = Set<RecoveryResourceKey>()
    private var ownerPending = Set<RecoveryResourceKey>()
    private var held = Set<RecoveryResourceKey>()
    private var storageEntries: [RecoveryResourceKey: RecoveryStorageEntry] = [:]
    private var partitionCoverage = false
    private var ownerCoverage: [RecoveryPartition: Bool] = [:]
    private var journalCoverage: [RecoveryPartition: Bool] = [:]
    private var outboxCoverage: [RecoveryPartition: Bool] = [:]
    private var storageCoverage: [RecoveryPartition: Bool] = [:]
    private var complete = true

    mutating func addIssue(_ target: RecoveryInventoryTarget, _ issue: RecoveryInventoryIssue) {
        findings.insert(.inventory(target, issue))
        complete = false
    }

    mutating func record(_ resource: RecoveryResource) {
        let key = resource.key
        if let existing = resources[key], existing != resource {
            conflicts.insert(key)
            addIssue(.storage(key.partition), .conflicting)
        } else {
            resources[key] = resource
        }
    }

    mutating func markOwnerCoverage(_ partition: RecoveryPartition, complete: Bool) {
        ownerCoverage[partition] = complete
    }

    mutating func markPartitionCoverage(complete: Bool) {
        partitionCoverage = complete
    }

    mutating func markJournalCoverage(_ partition: RecoveryPartition, complete: Bool) {
        journalCoverage[partition] = complete
    }

    mutating func markOutboxCoverage(_ partition: RecoveryPartition, complete: Bool) {
        outboxCoverage[partition] = complete
    }

    mutating func recordUnresolvedLegacyOwnership(in partition: RecoveryPartition) {
        unresolvedLegacyOwnership.insert(partition)
    }

    mutating func markStorageCoverage(_ partition: RecoveryPartition, complete: Bool) {
        storageCoverage[partition] = complete
    }

    mutating func recordOwnerReference(_ key: RecoveryResourceKey, pending: Bool) {
        if pending { ownerPending.insert(key) } else { ownerReferenced.insert(key) }
    }

    mutating func recordHold(_ key: RecoveryResourceKey) {
        held.insert(key)
    }

    mutating func recordCleanup(_ receipt: ResourceCleanupReceipt) {
        findings.insert(.cleanup(receipt))
    }

    mutating func recordStorageEntry(_ entry: RecoveryStorageEntry) {
        let key = entry.resource.key
        if let prior = storageEntries[key], prior != entry {
            conflicts.insert(key)
            addIssue(.storage(key.partition), .conflicting)
        } else {
            storageEntries[key] = entry
        }
    }

    mutating func finishResourceFindings() {
        let keys = Set(resources.keys)
            .union(storageEntries.keys)
            .union(ownerPending)
            .union(ownerReferenced)
            .union(held)

        for key in keys {
            let disposition: RecoveryResourceDisposition
            if conflicts.contains(key) {
                disposition = .staleGeneration
            } else if held.contains(key) || ownerPending.contains(key) {
                disposition = .pendingRecovery
            } else if let storage = storageEntries[key] {
                switch storage.generation {
                case .stale:
                    disposition = .staleGeneration
                case .unavailable:
                    disposition = .unknownOwnership
                case .current:
                    switch storage.lease {
                    case .activeOrDraining:
                        disposition = .pendingRecovery
                    case .unavailable:
                        disposition = .unknownOwnership
                    case .unleased:
                        if storage.state == .staged {
                            disposition = .staged
                        } else if storageCoverage[key.partition] != true || ownerCoverage[key.partition] != true {
                            disposition = .unknownOwnership
                        } else if ownerReferenced.contains(key) {
                            disposition = .live
                        } else if hasCompleteOwnershipEvidence(for: key.partition) {
                            disposition = .unreferencedCandidate
                        } else {
                            disposition = .unknownOwnership
                        }
                    }
                }
            } else if storageCoverage[key.partition] == true,
                      ownerCoverage[key.partition] == true,
                      ownerReferenced.contains(key) {
                disposition = .missing
            } else {
                disposition = .unknownOwnership
            }
            dispositions[key] = disposition
        }
    }

    /// Terminal page enumeration is not enough to prove an absence when a legacy row has no
    /// authoritative resource mapping. Keep that uncertainty scoped to the queried partition.
    private func hasCompleteOwnershipEvidence(for partition: RecoveryPartition) -> Bool {
        partitionCoverage
            && ownerCoverage[partition] == true
            && journalCoverage[partition] == true
            && outboxCoverage[partition] == true
            && storageCoverage[partition] == true
            && !unresolvedLegacyOwnership.contains(partition)
    }

    func report(installationID: InstallationID) throws -> ResourceRecoveryReport {
        var all = findings
        for (key, disposition) in dispositions {
            all.insert(.resource(key, disposition))
        }
        let ordered = all.sorted { Self.findingKey($0) < Self.findingKey($1) }
        let included = Array(ordered.prefix(ResourceRecoveryReport.maximumFindings))
        let omitted = ordered.count - included.count
        let omittedCount = UInt64(omitted)
        let coverage: ResourceRecoveryReport.Coverage
        if complete && omitted == 0 {
            coverage = .allRegisteredPartitions
        } else {
            coverage = .incomplete(Self.coverageIssue(in: all))
        }
        return try ResourceRecoveryReport(
            installationID: installationID,
            coverage: coverage,
            findings: included,
            omittedFindingCount: omittedCount
        )
    }

    private static func coverageIssue(in findings: Set<ResourceRecoveryFinding>) -> RecoveryInventoryIssue {
        let issues = findings.compactMap { finding -> RecoveryInventoryIssue? in
            guard case .inventory(_, let issue) = finding else { return nil }
            return issue
        }
        return issues.min { priority($0) < priority($1) } ?? .partial
    }

    private static func priority(_ issue: RecoveryInventoryIssue) -> Int {
        switch issue {
        case .corrupt: 0
        case .stale: 1
        case .conflicting: 2
        case .accessDenied: 3
        case .locked: 4
        case .unknownOwner: 5
        case .unsupportedFamily: 6
        case .unavailable: 7
        case .partial: 8
        }
    }

    private static func findingKey(_ finding: ResourceRecoveryFinding) -> String {
        switch finding {
        case .resource(let key, let disposition):
            return "0|\(ResourceRecoveryCoordinator.partitionKey(key.partition))|\(key.id.uuidString.lowercased())|\(disposition.rawValue)"
        case .inventory(let target, let issue):
            return "1|\(targetKey(target))|\(issue.rawValue)"
        case .cleanup(let receipt):
            let key = receipt.identity.resource.key
            return "2|\(ResourceRecoveryCoordinator.partitionKey(key.partition))|\(key.id.uuidString.lowercased())|\(receipt.identity.operation.operationID.rawValue.uuidString.lowercased())|\(receipt.identity.operation.attemptID.rawValue.uuidString.lowercased())|\(receipt.journalRevision)"
        }
    }

    private static func targetKey(_ target: RecoveryInventoryTarget) -> String {
        switch target {
        case .partitions: return "0"
        case .owner(let partition): return "1|\(ResourceRecoveryCoordinator.partitionKey(partition))"
        case .journal(let partition): return "2|\(ResourceRecoveryCoordinator.partitionKey(partition))"
        case .outbox(let partition): return "3|\(ResourceRecoveryCoordinator.partitionKey(partition))"
        case .storage(let partition): return "4|\(ResourceRecoveryCoordinator.partitionKey(partition))"
        }
    }

    private static func failure(_ code: FailureCode) -> Failure {
        Failure(classification: FailureClassification(
            domain: .persistence,
            code: code,
            phase: .inspected,
            retry: .never,
            effectCertainty: .unavailable,
            recoveryAction: .none
        ))
    }
}
