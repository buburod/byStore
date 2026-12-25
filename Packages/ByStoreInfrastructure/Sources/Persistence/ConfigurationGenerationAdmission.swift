import CoreData
import Foundation
import ByStoreDomain

enum ConfigurationGenerationOwner: String, Codable, Hashable, Sendable {
    case accounts, devices

    static func responsible(for batch: OwnerMutationBatch) -> Self? {
        switch batch {
        case .ownerChanges(let plan) where plan.owner == .accounts: .accounts
        case .ownerChanges(let plan) where plan.owner == .devices: .devices
        case .transfer: .accounts
        default: nil
        }
    }
}

struct ConfigurationGenerationRegistration: Codable, Hashable, Sendable {
    let owner: ConfigurationGenerationOwner
    let authorityID: UUID
    let instanceID: UUID
}

struct ConfigurationGenerationOwnerState: Codable, Hashable, Sendable {
    let scope: Scope
    let generations: ContextGenerations
    let ownerRevision: UInt64

    /// Each registered owner can corroborate the portion of an M02 context it owns.
    /// Independent per-scope evidence still covers different accounts, teams and devices.
    func corroborates(_ requested: ContextGenerations, in scope: Scope, owner: ConfigurationGenerationOwner) -> Bool {
        switch owner {
        case .accounts:
            guard self.scope.accountID != nil, self.scope.accountID == scope.accountID else { return true }
            return requested.account == generations.account && requested.session == generations.session
                && (self.scope.teamID != scope.teamID || requested.team == generations.team)
        case .devices:
            guard self.scope.deviceID != nil, self.scope.deviceID == scope.deviceID else { return true }
            return requested.device == generations.device && requested.pairing == generations.pairing
        }
    }

    fileprivate func fits(_ registration: ConfigurationGenerationRegistration, installation: InstallationID) -> Bool {
        guard scope.installationID == installation, scope.appID == nil, scope.sourceID == nil else { return false }
        switch registration.owner {
        case .accounts:
            return scope.deviceID == nil && generations.device == nil && generations.pairing == nil
                && ((scope.accountID == nil) == (generations.account == nil))
        case .devices:
            return scope.accountID == nil && generations.account == nil
                && generations.team == nil && generations.session == nil
        }
    }
}

/// A validated M03 row incarnation. The digest covers the scoped metadata and
/// its existing protected-reference bindings without copying them into the receipt.
struct AccountSelectionRow: Codable, Hashable, Sendable {
    let scope: Scope
    let generations: ContextGenerations
    let accountRevision: UInt64
    let scopedRevision: UInt64
    let fingerprint: String

    func matches(_ reference: AccountReference) -> Bool {
        scope.accountID == reference.accountID && generations.account == reference.generation
            && accountRevision == reference.revision.rawValue
    }

    fileprivate func fits(_ installation: InstallationID) -> Bool {
        scope.installationID == installation && scope.accountID != nil
            && scope.deviceID == nil && scope.appID == nil && scope.sourceID == nil
            && generations.account != nil && generations.device == nil && generations.pairing == nil
            && accountRevision > 0 && scopedRevision > 0 && PrivatePersistenceKey.isFingerprint(fingerprint)
    }
}

/// The exact approved retention choices survive an uncertain local publication.
struct AccountUnselectionApproval: Codable, Hashable, Sendable {
    let decisionID: UUID
    let retention: LogoutRetention
    // Older unselection witnesses did not bind any credential disposition.
    var retainedCredentials: [SecretRef]? = nil
    var credentialCoverageComplete: Bool? = nil
}

/// The source selection and the affected account's own prior row are independent.
/// The authentication fingerprint covers the exact accepted session to be published.
struct AccountSelectionAdmission: Codable, Hashable, Sendable {
    enum Kind: String, Codable, Hashable, Sendable {
        case select, retireInactive, unselect
    }

    let kind: Kind
    let source: AccountSelectionRow?
    let subject: AccountSelectionRow?
    let authenticationFingerprint: String?
    let commitFingerprint: String
    var logout: AccountUnselectionApproval? = nil

    func unselectedGenerations() throws -> ContextGenerations {
        guard kind == .unselect, let prior = source?.generations, let account = prior.account else {
            throw ConfigurationGenerationAdmissionStorage.failure(.invalidInput)
        }
        // Keep per-team lineage. Successor session generation is only a retirement fence.
        return ContextGenerations(account: try account.successor(), session: try prior.session?.successor(), team: prior.team)
    }

    fileprivate func fits(_ intent: ConfigurationGenerationIntent) -> Bool {
        guard intent.registration.owner == .accounts, intent.localAccountCAS == true,
              intent.pendingImportOperation == nil,
              intent.writerVersion >= PrivateStore.accountSelectionWriterSchemaVersion,
              PrivatePersistenceKey.isFingerprint(commitFingerprint),
              subject?.fits(intent.previous.scope.installationID) ?? true else { return false }
        if let source {
            guard source.fits(intent.previous.scope.installationID),
                  source.scope == intent.previous.scope, source.generations == intent.previous.generations else { return false }
        } else {
            guard kind == .select, intent.writerVersion >= PrivateStore.ownerContinuityWriterSchemaVersion,
                  intent.previous.scope.accountID == nil, intent.previous.generations == ContextGenerations() else { return false }
        }
        let (nextSelection, overflow) = intent.previous.ownerRevision.addingReportingOverflow(1)
        switch kind {
        case .select:
            guard logout == nil, let authenticationFingerprint, PrivatePersistenceKey.isFingerprint(authenticationFingerprint),
                  !overflow, intent.proposed.ownerRevision == nextSelection,
                  let target = intent.proposed.scope.accountID, target != source?.scope.accountID else { return false }
            return subject.map { $0.scope.accountID == target } ?? true
        case .retireInactive:
            return logout == nil && authenticationFingerprint == nil && intent.proposed == intent.previous
                && subject != nil && subject?.scope.accountID != source?.scope.accountID
        case .unselect:
            return intent.writerVersion >= PrivateStore.ownerContinuityWriterSchemaVersion
                && logout != nil && authenticationFingerprint == nil && subject == nil && !overflow
                && intent.proposed.scope.accountID == nil && intent.proposed.generations == ContextGenerations()
                && intent.proposed.ownerRevision == nextSelection && (try? unselectedGenerations()) != nil
        }
    }
}

struct ConfigurationGenerationIntent: Codable, Hashable, Sendable, CustomDebugStringConvertible {
    let schemaID: UUID
    let writerVersion: UInt32
    let registration: ConfigurationGenerationRegistration
    let operation: OperationIdentity
    let previous: ConfigurationGenerationOwnerState
    let proposed: ConfigurationGenerationOwnerState
    let expectedStoreRevision: UInt64
    let expectedAdmissionRevision: UInt64
    var localAccountCAS: Bool? = nil
    var pendingImportOperation: OperationIdentity? = nil
    var accountSelection: AccountSelectionAdmission? = nil
    var deviceLifecycle: DeviceGenerationAdmission? = nil

    func containsMutationScope(_ scope: Scope, _ generations: ContextGenerations) -> Bool {
        if let deviceLifecycle {
            return scope == deviceLifecycle.scope && generations == deviceLifecycle.generations
        }
        if let accountSelection {
            switch accountSelection.kind {
            case .retireInactive:
                return scope == accountSelection.subject?.scope && generations == accountSelection.subject?.generations
            case .unselect:
                return scope == previous.scope && generations == (try? accountSelection.unselectedGenerations())
            case .select:
                return scope == proposed.scope && generations == proposed.generations
            }
        }
        return (scope == previous.scope && generations == previous.generations)
            || (scope == proposed.scope && generations == proposed.generations)
    }

    var mutationOperation: OperationIdentity { pendingImportOperation ?? operation }

    var debugDescription: String { "ConfigurationGenerationIntent(<redacted>)" }

    func digest() throws -> String {
        PrivatePersistenceKey.fingerprint(try PrivatePersistenceKey.encode(self))
    }

    private var accountGenerationDoesNotRegress: Bool {
        guard registration.owner == .accounts,
              let accountID = previous.scope.accountID,
              accountID == proposed.scope.accountID else {
            return true
        }
        guard let previousGeneration = previous.generations.account,
              let proposedGeneration = proposed.generations.account else {
            return false
        }
        return proposedGeneration.rawValue >= previousGeneration.rawValue
    }

    private var deviceGenerationDoesNotRegress: Bool {
        guard writerVersion >= PrivateStore.ownerContinuityWriterSchemaVersion,
              registration.owner == .devices,
              let id = previous.scope.deviceID, id == proposed.scope.deviceID else { return true }
        return (proposed.generations.device?.rawValue ?? 0) >= (previous.generations.device?.rawValue ?? 0)
            && (proposed.generations.pairing?.rawValue ?? 0) >= (previous.generations.pairing?.rawValue ?? 0)
    }

    func validate(schema: StoreSchema, installation: InstallationID) throws {
        guard schemaID == schema.id.rawValue,
              writerVersion >= PrivateStore.generationAdmissionWriterSchemaVersion,
              writerVersion <= schema.version,
              writerVersion <= PrivateStore.configurationWriterSchemaVersion,
              previous.fits(registration, installation: installation),
              proposed.fits(registration, installation: installation),
              proposed.ownerRevision > previous.ownerRevision || accountSelection?.kind == .retireInactive
                || (deviceLifecycle != nil && previous == proposed),
              localAccountCAS == nil || (localAccountCAS == true && registration.owner == .accounts
                  && writerVersion >= PrivateStore.accountImportWriterSchemaVersion),
              pendingImportOperation == nil || (localAccountCAS == true
                  && pendingImportOperation?.operationID == operation.operationID
                  && pendingImportOperation?.attemptID != operation.attemptID),
              previous.scope != proposed.scope || previous.generations != proposed.generations
                || localAccountCAS == true || deviceLifecycle != nil,
              accountGenerationDoesNotRegress, deviceGenerationDoesNotRegress,
              accountSelection?.fits(self) ?? true,
              deviceLifecycle?.fits(self) ?? true,
              registration.owner != .devices || writerVersion < PrivateStore.deviceLifecycleWriterSchemaVersion
                || deviceLifecycle != nil,
              expectedAdmissionRevision <= expectedStoreRevision else {
            throw ConfigurationGenerationAdmissionStorage.failure(.invalidInput)
        }
        for state in [previous, proposed] {
            _ = try StoreRevision(
                schemaID: schema.id, schemaVersion: schema.version, scope: state.scope,
                generations: state.generations, value: state.ownerRevision
            )
        }
    }

    func permits(_ batch: OwnerMutationBatch) -> Bool {
        if pendingImportOperation != nil {
            guard case .transfer(let transfer) = batch, transfer.source.pendingReference != nil else { return false }
        }
        return mutationOperation == batch.operation && ConfigurationGenerationOwner.responsible(for: batch) == registration.owner
            && containsMutationScope(batch.scope, batch.generations)
    }
}

struct ConfigurationGenerationCommitWitness: Codable, Hashable, Sendable, CustomDebugStringConvertible {
    let batchID: UUID
    let scope: Scope
    let generations: ContextGenerations
    let scopedRevision: UInt64
    let storeRevision: UInt64
    let mutationDigest: String

    var debugDescription: String { "ConfigurationGenerationCommitWitness(<redacted>)" }

    fileprivate func fits(_ intent: ConfigurationGenerationIntent, at revision: UInt64) -> Bool {
        scopedRevision > 0 && storeRevision > intent.expectedStoreRevision && storeRevision <= revision
            && PrivatePersistenceKey.isFingerprint(mutationDigest)
            && intent.containsMutationScope(scope, generations)
            && (intent.accountSelection.map { $0.commitFingerprint == mutationDigest } ?? true)
            && (intent.deviceLifecycle.map { $0.commitDigest == mutationDigest } ?? true)
    }
}

enum ConfigurationGenerationReadback: Hashable, Sendable, CustomDebugStringConvertible {
    case notStarted(intentDigest: String, state: ConfigurationGenerationOwnerState, observationDigest: String)
    case committed(intentDigest: String, state: ConfigurationGenerationOwnerState,
                   witness: ConfigurationGenerationCommitWitness, observationDigest: String)
    case partial, unavailable, unknown

    var debugDescription: String { "ConfigurationGenerationReadback(<redacted>)" }
}

/// The owning module supplies a durable, attempt-specific readback and the current owner state.
/// A replacement instance must prove continuity with the original intent it is asked to recover.
protocol ConfigurationGenerationOwnerAuthority: Sendable {
    var registration: ConfigurationGenerationRegistration { get }
    func readback(of intent: ConfigurationGenerationIntent) async throws -> ConfigurationGenerationReadback
}

struct ConfigurationGenerationPending: Codable, Hashable, Sendable {
    enum Phase: String, Codable, Sendable {
        case pending, dispatched, unknown
    }
    let intent: ConfigurationGenerationIntent
    var phase: Phase
    var dispatchRevision: UInt64?
    var ownerCommit: ConfigurationGenerationCommitWitness?

    fileprivate func validate(at revision: UInt64) -> Bool {
        guard intent.expectedStoreRevision < revision else { return false }
        switch phase {
        case .pending:
            return dispatchRevision == nil && ownerCommit == nil
        case .dispatched, .unknown:
            guard let dispatchRevision,
                  dispatchRevision > intent.expectedStoreRevision + 1, dispatchRevision <= revision else { return false }
            guard let ownerCommit else { return true }
            return ownerCommit.storeRevision > dispatchRevision && ownerCommit.fits(intent, at: revision)
        }
    }
}

struct ConfigurationGenerationReceipt: Codable, Hashable, Sendable, CustomDebugStringConvertible {
    let intent: ConfigurationGenerationIntent
    let ownerCommit: ConfigurationGenerationCommitWitness?
    let observationDigest: String
    let admissionRevision: UInt64
    let recordedAtStoreRevision: UInt64

    var debugDescription: String { "ConfigurationGenerationReceipt(<redacted>)" }

    func validates(_ readback: ConfigurationGenerationReadback) throws -> Bool {
        guard let ownerCommit else { return false }
        return try .committed(
            intentDigest: intent.digest(), state: intent.proposed, witness: ownerCommit,
            observationDigest: observationDigest
        ) == readback
    }
}

/// There is one active attempt per installation. Completed attempts have their own immutable keys;
/// the last committed receipt for each owner is reread through its registered authority on restart.
struct ConfigurationGenerationAdmissionState: Codable, Hashable, Sendable {
    let version = 1
    let installationID: InstallationID
    let schemaID: UUID
    let writerVersion: UInt32
    var admissionRevision: UInt64 = 0
    var recordedAtStoreRevision: UInt64
    var pending: ConfigurationGenerationPending?
    var accountsReceipt: AttemptID?
    var devicesReceipt: AttemptID?

    private enum CodingKeys: String, CodingKey {
        case version, installationID, schemaID, writerVersion, admissionRevision, recordedAtStoreRevision
        case pending, accountsReceipt, devicesReceipt
    }

    init(schema: StoreSchema, installationID: InstallationID, storeRevision: UInt64) {
        self.installationID = installationID
        schemaID = schema.id.rawValue
        writerVersion = schema.version
        recordedAtStoreRevision = storeRevision
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        guard try values.decode(Int.self, forKey: .version) == version else {
            throw ConfigurationGenerationAdmissionStorage.failure(.integrityFailure)
        }
        installationID = try values.decode(InstallationID.self, forKey: .installationID)
        schemaID = try values.decode(UUID.self, forKey: .schemaID)
        writerVersion = try values.decode(UInt32.self, forKey: .writerVersion)
        admissionRevision = try values.decode(UInt64.self, forKey: .admissionRevision)
        recordedAtStoreRevision = try values.decode(UInt64.self, forKey: .recordedAtStoreRevision)
        pending = try values.decodeIfPresent(ConfigurationGenerationPending.self, forKey: .pending)
        accountsReceipt = try values.decodeIfPresent(AttemptID.self, forKey: .accountsReceipt)
        devicesReceipt = try values.decodeIfPresent(AttemptID.self, forKey: .devicesReceipt)
    }

    mutating func advance(to revision: UInt64) throws {
        let (next, overflow) = admissionRevision.addingReportingOverflow(1)
        guard !overflow, recordedAtStoreRevision < revision else {
            throw ConfigurationGenerationAdmissionStorage.failure(.invariantViolation)
        }
        admissionRevision = next
        recordedAtStoreRevision = revision
    }
}

enum ConfigurationGenerationAdmissionStorage {
    static let stateKey = "!bystore-configuration-generation-v1"
    static let receiptKeyPrefix = "!bystore-configuration-generation-receipt-v1!"
    static let stateCode: Int16 = 117
    static let receiptCode: Int16 = 118
    private static let codecVersion: Int64 = 1
    private static let maximumBytes = 16_384
    /// Matches the bounded OwnerRecord inventory accepted by the store migration contract.
    /// Generation admission fails closed if immutable receipt history exceeds this scan bound.
    private static let maximumReceiptRows = 100_000

    private struct Envelope: Codable {
        let bytes: Data
        let digest: String
    }

    static func verifyGenesis(
        schema: StoreSchema, installation: InstallationID, storeRevision: UInt64, in context: NSManagedObjectContext
    ) throws {
        let request = NSFetchRequest<NSManagedObject>(entityName: "OwnerRecord")
        request.fetchLimit = 1
        request.predicate = NSPredicate(
            format: "recordTypeCode == %d OR keyFingerprint BEGINSWITH %@", receiptCode, receiptKeyPrefix
        )
        if schema.version < PrivateStore.generationAdmissionWriterSchemaVersion {
            guard try context.count(for: request) == 0,
                  try findState(in: context) == nil else { throw failure(.integrityFailure) }
            return
        }
        // V3 introduced durable generation-admission evidence. V3->V4 is a format-marker
        // transition only: preserve and validate the existing state and receipts rather than
        // requiring genesis or resetting unresolved attempts.
        let state = try read(schema: schema, installation: installation, storeRevision: storeRevision, in: context)
        _ = try committedReceipts(in: state, schema: schema, context: context)
    }

    static func read(
        schema: StoreSchema, installation: InstallationID, storeRevision: UInt64, in context: NSManagedObjectContext
    ) throws -> ConfigurationGenerationAdmissionState {
        guard let row = try findState(in: context) else { throw failure(.integrityFailure) }
        let value = try decode(
            ConfigurationGenerationAdmissionState.self, from: row, key: stateKey, code: stateCode,
            installation: installation, bindOperation: nil
        )
        guard value.installationID == installation, value.schemaID == schema.id.rawValue,
              value.writerVersion >= PrivateStore.generationAdmissionWriterSchemaVersion,
              value.writerVersion <= schema.version,
              (schema.version != PrivateStore.generationAdmissionWriterSchemaVersion
                || value.writerVersion == PrivateStore.generationAdmissionWriterSchemaVersion),
              value.writerVersion <= PrivateStore.configurationWriterSchemaVersion,
              value.admissionRevision <= value.recordedAtStoreRevision,
              value.recordedAtStoreRevision <= storeRevision,
              row.value(forKey: "recordRevision") as? String == String(value.recordedAtStoreRevision),
              value.admissionRevision > 0 || (value.pending == nil && value.accountsReceipt == nil && value.devicesReceipt == nil)
        else { throw failure(.integrityFailure) }
        if let pending = value.pending {
            guard (try? pending.intent.validate(schema: schema, installation: installation)) != nil,
                  pending.intent.expectedAdmissionRevision < value.admissionRevision,
                  pending.validate(at: value.recordedAtStoreRevision),
                  try receipt(
                      of: pending.intent.operation.attemptID, schema: schema,
                      installation: installation, maximumRevision: storeRevision, in: context
                  ) == nil else { throw failure(.integrityFailure) }
        }
        return value
    }

    static func committedReceipts(
        in state: ConfigurationGenerationAdmissionState, schema: StoreSchema, context: NSManagedObjectContext
    ) throws -> [ConfigurationGenerationReceipt] {
        try [(ConfigurationGenerationOwner.accounts, state.accountsReceipt), (.devices, state.devicesReceipt)]
            .compactMap { owner, attempt in
                guard let attempt else { return nil }
                guard let receipt = try receipt(
                    of: attempt, schema: schema, installation: state.installationID,
                    maximumRevision: state.recordedAtStoreRevision, in: context
                ), receipt.intent.registration.owner == owner, receipt.ownerCommit != nil,
                   receipt.admissionRevision <= state.admissionRevision else { throw failure(.integrityFailure) }
                return receipt
            }
    }

    /// Returns the highest committed account generation recorded by the immutable M17 receipt
    /// history for one stable AccountID. Receipt rows are append-only and survive writer-format
    /// transitions; the latest-per-owner pointers alone are intentionally not used as lineage.
    static func validateAccountGenerationLineage(
        for intent: ConfigurationGenerationIntent,
        schema: StoreSchema,
        maximumRevision: UInt64,
        in context: NSManagedObjectContext
    ) throws {
        guard intent.registration.owner == .accounts,
              let accountID = intent.proposed.scope.accountID else { return }
        guard let proposedGeneration = intent.proposed.generations.account else {
            throw failure(.invalidInput)
        }

        let request = NSFetchRequest<NSManagedObject>(entityName: "OwnerRecord")
        request.fetchLimit = maximumReceiptRows + 1
        request.fetchBatchSize = 128
        request.returnsObjectsAsFaults = true
        request.sortDescriptors = [NSSortDescriptor(key: "keyFingerprint", ascending: true)]
        request.predicate = NSPredicate(
            format: "recordTypeCode == %d OR keyFingerprint BEGINSWITH %@", receiptCode, receiptKeyPrefix
        )
        let rows = try context.fetch(request)
        guard rows.count <= maximumReceiptRows else { throw failure(.integrityFailure) }

        var seenKeys = Set<String>()
        let selecting = intent.accountSelection?.kind == .select
        var highWater = selecting ? intent.accountSelection?.subject?.generations.account?.rawValue : nil
        var sessionHighWater = intent.accountSelection?.subject?.generations.session?.rawValue ?? 0
        var teamHighWater: UInt64 = 0
        if let subject = intent.accountSelection?.subject, subject.scope.teamID == intent.proposed.scope.teamID {
            teamHighWater = subject.generations.team?.rawValue ?? 0
        }
        for row in rows {
            guard let key = row.value(forKey: "keyFingerprint") as? String,
                  key.hasPrefix(receiptKeyPrefix), seenKeys.insert(key).inserted else {
                throw failure(.integrityFailure)
            }
            let suffix = String(key.dropFirst(receiptKeyPrefix.count))
            guard let uuid = UUID(uuidString: suffix), uuid.uuidString.lowercased() == suffix else {
                throw failure(.integrityFailure)
            }
            let attempt = AttemptID(rawValue: uuid)
            let receipt = try validatedReceipt(
                row, key: key, attempt: attempt, schema: schema,
                installation: intent.proposed.scope.installationID, maximumRevision: maximumRevision
            )
            if let witness = receipt.ownerCommit, receipt.intent.registration.owner == .accounts {
                if receipt.intent.accountSelection?.kind == .unselect, witness.scope.accountID == accountID,
                   let generation = witness.generations.account {
                    highWater = max(highWater ?? 0, generation.rawValue)
                    sessionHighWater = max(sessionHighWater, witness.generations.session?.rawValue ?? 0)
                }
                for state in [receipt.intent.previous, receipt.intent.proposed] where state.scope.accountID == accountID {
                    guard let generation = state.generations.account else { throw failure(.integrityFailure) }
                    highWater = max(highWater ?? generation.rawValue, generation.rawValue)
                    sessionHighWater = max(sessionHighWater, state.generations.session?.rawValue ?? 0)
                    if state.scope.teamID == intent.proposed.scope.teamID {
                        teamHighWater = max(teamHighWater, state.generations.team?.rawValue ?? 0)
                    }
                }
            }
            context.refresh(row, mergeChanges: false)
        }

        if selecting {
            guard proposedGeneration.rawValue > (highWater ?? 0),
                  let session = intent.proposed.generations.session, session.rawValue > sessionHighWater,
                  intent.proposed.scope.teamID == nil
                    || (intent.proposed.generations.team?.rawValue ?? 0) > teamHighWater else {
                throw failure(.staleGeneration)
            }
        } else if let highWater, proposedGeneration.rawValue < highWater {
            throw failure(.staleGeneration)
        }
    }

    static func write(_ state: ConfigurationGenerationAdmissionState, in context: NSManagedObjectContext) throws {
        let row = try findState(in: context)
            ?? NSEntityDescription.insertNewObject(forEntityName: "OwnerRecord", into: context)
        try encode(
            state, row: row, key: stateKey, code: stateCode, installation: state.installationID,
            revision: state.recordedAtStoreRevision, operation: nil
        )
    }

    /// The latest selection pointer is installation-wide. Retained devices keep
    /// their own generation high water and exact retirement evidence in the
    /// immutable receipt history, including after switching away or reopening.
    static func deviceHistory(
        scope: Scope, schema: StoreSchema, maximumRevision: UInt64, in context: NSManagedObjectContext
    ) throws -> DeviceOwnerHistory {
        let query = NSFetchRequest<NSManagedObject>(entityName: "OwnerRecord")
        query.fetchLimit = maximumReceiptRows + 1
        query.fetchBatchSize = 128
        query.predicate = NSPredicate(format: "recordTypeCode == %d OR keyFingerprint BEGINSWITH %@",
                                      receiptCode, receiptKeyPrefix)
        let rows = try context.fetch(query)
        guard rows.count <= maximumReceiptRows else { throw failure(.unavailable) }
        var history = DeviceOwnerHistory()
        var attempts = Set<AttemptID>()
        var authorizations = Set<UUID>()
        for row in rows {
            guard let key = row.value(forKey: "keyFingerprint") as? String, key.hasPrefix(receiptKeyPrefix),
                  let id = UUID(uuidString: String(key.dropFirst(receiptKeyPrefix.count))) else {
                throw failure(.integrityFailure)
            }
            let attempt = AttemptID(rawValue: id)
            guard key == receiptKey(attempt), attempts.insert(attempt).inserted else { throw failure(.integrityFailure) }
            let receipt = try validatedReceipt(row, key: key, attempt: attempt, schema: schema,
                installation: scope.installationID, maximumRevision: maximumRevision)
            guard receipt.ownerCommit != nil, receipt.intent.registration.owner == .devices else { continue }
            for state in [receipt.intent.previous, receipt.intent.proposed] where state.scope == scope {
                history.deviceGeneration = max(history.deviceGeneration, state.generations.device?.rawValue ?? 0)
                history.pairingGeneration = max(history.pairingGeneration, state.generations.pairing?.rawValue ?? 0)
            }
            if let lifecycle = receipt.intent.deviceLifecycle, lifecycle.scope == scope {
                if lifecycle.kind == .forget { history.forgotten = true }
                if let retirement = lifecycle.retirement {
                    guard authorizations.insert(retirement.authorizationID).inserted else { throw failure(.integrityFailure) }
                    history.retirements.append(retirement)
                }
            }
        }
        history.retirements.sort { $0.resource.stableIdentity < $1.resource.stableIdentity }
        return history
    }

    static func receipt(
        of attempt: AttemptID, schema: StoreSchema, installation: InstallationID, maximumRevision: UInt64,
        in context: NSManagedObjectContext
    ) throws -> ConfigurationGenerationReceipt? {
        let key = receiptKey(attempt)
        guard let row = try find(NSPredicate(format: "keyFingerprint == %@", key), in: context) else { return nil }
        return try validatedReceipt(row, key: key, attempt: attempt, schema: schema,
                                    installation: installation, maximumRevision: maximumRevision)
    }

    private static func validatedReceipt(
        _ row: NSManagedObject,
        key: String,
        attempt: AttemptID,
        schema: StoreSchema,
        installation: InstallationID,
        maximumRevision: UInt64
    ) throws -> ConfigurationGenerationReceipt {
        let receipt = try decode(
            ConfigurationGenerationReceipt.self, from: row, key: key, code: receiptCode, installation: installation,
            bindOperation: { $0.intent.operation }
        )
        guard (try? receipt.intent.validate(schema: schema, installation: installation)) != nil,
              receipt.intent.operation.attemptID == attempt,
              receipt.intent.expectedStoreRevision < receipt.recordedAtStoreRevision,
              receipt.recordedAtStoreRevision <= maximumRevision,
              receipt.intent.expectedAdmissionRevision < receipt.admissionRevision,
              receipt.admissionRevision <= receipt.recordedAtStoreRevision,
              row.value(forKey: "recordRevision") as? String == String(receipt.recordedAtStoreRevision),
              receipt.ownerCommit.map({ $0.fits(receipt.intent, at: receipt.recordedAtStoreRevision - 1) }) ?? true,
              PrivatePersistenceKey.isFingerprint(receipt.observationDigest) else { throw failure(.integrityFailure) }
        return receipt
    }

    static func insert(_ receipt: ConfigurationGenerationReceipt, in context: NSManagedObjectContext) throws {
        let key = receiptKey(receipt.intent.operation.attemptID)
        guard try find(NSPredicate(format: "keyFingerprint == %@", key), in: context) == nil else {
            throw failure(.staleGeneration)
        }
        let row = NSEntityDescription.insertNewObject(forEntityName: "OwnerRecord", into: context)
        try encode(
            receipt, row: row, key: key, code: receiptCode, installation: receipt.intent.previous.scope.installationID,
            revision: receipt.recordedAtStoreRevision, operation: receipt.intent.operation
        )
    }

    private static func receiptKey(_ attempt: AttemptID) -> String {
        receiptKeyPrefix + attempt.rawValue.uuidString.lowercased()
    }

    private static func findState(in context: NSManagedObjectContext) throws -> NSManagedObject? {
        try find(NSPredicate(format: "keyFingerprint == %@ OR recordTypeCode == %d", stateKey, stateCode), in: context)
    }

    private static func find(_ predicate: NSPredicate, in context: NSManagedObjectContext) throws -> NSManagedObject? {
        let request = NSFetchRequest<NSManagedObject>(entityName: "OwnerRecord")
        request.fetchLimit = 2
        request.predicate = predicate
        let rows = try context.fetch(request)
        guard rows.count <= 1 else { throw failure(.integrityFailure) }
        return rows.first
    }

    private static func encode<Value: Encodable>(
        _ value: Value, row: NSManagedObject, key: String, code: Int16, installation: InstallationID,
        revision: UInt64, operation: OperationIdentity?
    ) throws {
        let bytes = try PrivatePersistenceKey.encode(value)
        let payload = try PrivatePersistenceKey.encode(Envelope(bytes: bytes, digest: PrivatePersistenceKey.fingerprint(bytes)))
        guard payload.count <= maximumBytes else { throw failure(.integrityFailure) }
        row.setValue(key, forKey: "keyFingerprint")
        row.setValue(Int16.min, forKey: "ownerCode")
        row.setValue(code, forKey: "recordTypeCode")
        row.setValue(codecVersion, forKey: "codecVersion")
        row.setValue(try PrivatePersistenceKey.encode(Scope(installationID: installation)), forKey: "scopeData")
        row.setValue(try PrivatePersistenceKey.encode(ContextGenerations()), forKey: "generationsData")
        row.setValue(
            try PrivatePersistenceKey.encode(operation ?? controlRowIdentity(installation)), forKey: "operationData"
        )
        row.setValue(String(revision), forKey: "recordRevision")
        row.setValue(payload, forKey: "payload")
    }

    private static func decode<Value: Codable>(
        _ type: Value.Type, from row: NSManagedObject, key: String, code: Int16, installation: InstallationID,
        bindOperation: ((Value) -> OperationIdentity)?
    ) throws -> Value {
        do {
            guard row.value(forKey: "keyFingerprint") as? String == key,
                  row.value(forKey: "ownerCode") as? Int16 == Int16.min,
                  row.value(forKey: "recordTypeCode") as? Int16 == code,
                  row.value(forKey: "codecVersion") as? Int64 == codecVersion,
                  row.value(forKey: "scopeData") as? Data == (try PrivatePersistenceKey.encode(Scope(installationID: installation))),
                  row.value(forKey: "generationsData") as? Data == (try PrivatePersistenceKey.encode(ContextGenerations())),
                  let payload = row.value(forKey: "payload") as? Data, payload.count <= maximumBytes
            else { throw failure(.integrityFailure) }
            let envelope = try PrivatePersistenceKey.decode(Envelope.self, from: payload)
            guard PrivatePersistenceKey.fingerprint(envelope.bytes) == envelope.digest else { throw failure(.integrityFailure) }
            let value = try PrivatePersistenceKey.decode(type, from: envelope.bytes)
            let operation = bindOperation?(value) ?? controlRowIdentity(installation)
            guard row.value(forKey: "operationData") as? Data == (try PrivatePersistenceKey.encode(operation)) else {
                throw failure(.integrityFailure)
            }
            return value
        } catch {
            throw failure(.integrityFailure)
        }
    }

    private static func controlRowIdentity(_ installation: InstallationID) -> OperationIdentity {
        OperationIdentity(operationID: OperationID(installation.rawValue), attemptID: AttemptID(installation.rawValue))
    }

    static func failure(_ code: FailureCode) -> Failure {
        Failure(classification: FailureClassification(
            domain: (code == .cancelled || code == .deadlineExceeded) ? .cancellation : .persistence,
            code: code, phase: .committing,
            retry: code == .unknownOutcome ? .afterReconciliation : .never,
            effectCertainty: code == .unknownOutcome ? .unknown : (code == .cancelled ? .cancelled : .unavailable),
            recoveryAction: code == .unknownOutcome ? .reconcileEffect : .none
        ))
    }
}
