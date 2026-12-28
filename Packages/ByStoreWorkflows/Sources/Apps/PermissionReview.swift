import ByStoreDomain
import Foundation

/// M11 compares the permissions observed by M08 with declarations from the exact selected
/// M09 release. The result is a preflight decision. It supplies no installation authority.
public struct PermissionReview: Sendable {
    public enum Mode: String, CaseIterable, Hashable, Sendable {
        case all, added, none

        public init(command: AppCommand) {
            switch command {
            case .install, .reinstall, .reinstallOriginal: self = .all
            case .update, .selfUpdate: self = .added
            case .profileRefresh, .fullResign, .remove, .installHelper: self = .none
            }
        }
    }

    /// The plan under review can be assembled before provisioning. Downstream admission still
    /// uses AppPlan and checks that the permission result is for that exact frozen selection.
    public struct Subject: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let command: AppCommand
        public let selection: SelectionContext
        public let plan: OperationPlan
        public let attemptID: AttemptID
        public let acquisition: AcquisitionSpec?

        public var identity: OperationIdentity {
            OperationIdentity(operationID: plan.operationID, attemptID: attemptID,
                              parentOperationID: plan.parentOperationID, requestID: plan.requestID)
        }

        public init(command: AppCommand, selection: SelectionContext, plan: OperationPlan,
                    attemptID: AttemptID, acquisition: AcquisitionSpec? = nil) throws {
            guard command.operationKind == plan.kind, plan.context.scope == selection.scope,
                  plan.context.configurationRevision == selection.configurationRevision,
                  plan.context.generations == selection.generations,
                  plan.context.interactionPolicy == selection.interactionPolicy, plan.deadline == selection.deadline,
                  selection.selectedApplications.count == 1 || Mode(command: command) == .none else {
                throw PermissionReview.failure(.invalidInput, plan: plan, attempt: attemptID)
            }
            if let acquisition {
                let identity = OperationIdentity(operationID: plan.operationID, attemptID: attemptID,
                    parentOperationID: plan.parentOperationID, requestID: plan.requestID)
                guard acquisition.operation == identity, acquisition.scope == selection.scope,
                      acquisition.generations == selection.generations, acquisition.deadline == selection.deadline else {
                    throw PermissionReview.failure(.staleGeneration, plan: plan, attempt: attemptID)
                }
            }
            self.command = command
            self.selection = selection
            self.plan = plan
            self.attemptID = attemptID
            self.acquisition = acquisition
        }

        public var description: String { "PermissionReview.Subject(<redacted>)" }
        public var debugDescription: String { description }
    }

    public enum Kind: String, Hashable, Sendable {
        case entitlement, privacy
    }

    public struct Permission: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let target: OriginalBundleID
        public let kind: Kind
        public let identifier: CatalogText

        fileprivate init(target: OriginalBundleID, kind: Kind, identifier: CatalogText) {
            self.target = target
            self.kind = kind
            self.identifier = identifier
        }

        fileprivate static func ordered(_ left: Self, _ right: Self) -> Bool {
            (left.target.rawValue, left.kind.rawValue, left.identifier.value)
                < (right.target.rawValue, right.kind.rawValue, right.identifier.value)
        }

        public var description: String { "PermissionReview.Permission(<redacted>)" }
        public var debugDescription: String { description }
    }

    public struct TargetPermissions: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let path: BundleRelativePath
        public let entitlements: ProvisioningEntitlements
        public let privacyKeys: Set<CatalogText>

        public init(path: BundleRelativePath, entitlements: ProvisioningEntitlements, privacyKeys: Set<CatalogText>) throws {
            guard privacyKeys.count <= SourceApplication.maximumPermissions,
                  privacyKeys.allSatisfy({ Self.isUsageKey($0.value) && $0.value.utf8.count <= 512 }) else {
                throw PermissionReview.failure(.invalidInput)
            }
            self.path = path
            self.entitlements = entitlements
            self.privacyKeys = privacyKeys
        }

        fileprivate static func isUsageKey(_ key: String) -> Bool {
            guard let usage = key.range(of: "UsageDescription"), usage.lowerBound != key.startIndex else { return false }
            return key[..<usage.lowerBound] != "NS"
        }

        public var description: String { "PermissionReview.TargetPermissions(<redacted>)" }
        public var debugDescription: String { description }
    }

    /// M08 combines typed permissions from the protected source with its exact manifest.
    /// Coverage is required for every app and extension, including a target with no permissions.
    public struct Inspection: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let metadata: BundleMetadata
        public let lease: ArtifactLease
        public let permissions: [Permission]

        public init(metadata: BundleMetadata, lease: ArtifactLease, targets: [TargetPermissions]) throws {
            let manifest = metadata.manifest
            guard manifest.artifactID == lease.artifact.id,
                  lease.artifact.manifestID.map({ $0 == manifest.id }) ?? true,
                  targets.count <= BundleManifest.maximumTargets else { throw PermissionReview.failure(.integrityFailure) }
            let reviewable = manifest.targets.filter { $0.kind != .nestedCode }
            let paths = targets.map(\.path)
            guard paths.count == Set(paths).count, Set(paths) == Set(reviewable.map(\.path)) else {
                throw PermissionReview.failure(.integrityFailure)
            }
            let byPath = Dictionary(uniqueKeysWithValues: targets.map { ($0.path, $0) })
            var result: [Permission] = []
            var bytes = 0
            for target in reviewable {
                guard let original = target.originalBundleID, let values = byPath[target.path] else {
                    throw PermissionReview.failure(.integrityFailure)
                }
                for entitlement in values.entitlements.entries {
                    if entitlement.key == "application-identifier" || entitlement.key == "com.apple.developer.team-identifier"
                        || (entitlement.key == "get-task-allow" && entitlement.value == .boolean(false)) { continue }
                    let name = try CatalogText(entitlement.key, maximumUTF8Count: 512)
                    try Self.append(Permission(target: original, kind: .entitlement, identifier: name), to: &result, bytes: &bytes)
                }
                for name in values.privacyKeys {
                    try Self.append(Permission(target: original, kind: .privacy, identifier: name), to: &result, bytes: &bytes)
                }
            }
            self.metadata = metadata
            self.lease = lease
            permissions = result.sorted(by: Permission.ordered)
        }

        private static func append(_ item: Permission, to result: inout [Permission], bytes: inout Int) throws {
            let (total, overflow) = bytes.addingReportingOverflow(item.identifier.value.utf8.count + item.target.rawValue.utf8.count)
            guard !overflow, total <= Int(ArchivePolicy.maximumStreamingBufferBytes) else {
                throw PermissionReview.failure(.invalidInput)
            }
            bytes = total
            result.append(item)
        }

        public var description: String { "PermissionReview.Inspection(<redacted>)" }
        public var debugDescription: String { description }
    }

    /// The M09 adapter supplies the declarations from the verified corpus, with separate
    /// entitlement and privacy namespaces and the exact selected release.
    public struct Declarations: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let release: ReleaseDescriptor
        public let schemaVersion: UInt32
        fileprivate let installationID: InstallationID
        fileprivate let entitlements: Set<CatalogText>
        fileprivate let privacy: Set<CatalogText>

        public init(release: ReleaseDescriptor, source: DecodedCatalogSource) throws {
            let revision = release.catalogRevision
            guard revision.revision > 0, source.payloadDigest == revision.corpusDigest,
                  source.context.scope.sourceID.map({ $0 == revision.sourceID }) ?? true,
                  source.context.sourceGeneration == revision.sourceGeneration, source.validation.isAdmissible,
                  let app = source.apps.first(where: { $0.bundleID == release.key.sourceApplication.originalBundleID }),
                  app.releases.contains(where: {
                      $0.track == release.key.trackID && $0.version == release.key.version && $0.build == release.key.build
                          && $0.downloadURL == release.artifactURL && $0.contentDigest == release.contentDigest
                          && $0.descriptorDigest == release.key.artifactDescriptorDigest && $0.byteCount == release.expectedByteCount
                  }) else { throw PermissionReview.failure(.staleGeneration) }
            self.release = release
            schemaVersion = source.schemaVersion
            installationID = source.context.scope.installationID
            entitlements = Set(app.entitlements.map(\.identifier))
            privacy = Set(app.privacy.map(\.identifier))
        }

        public var description: String { "PermissionReview.Declarations(<redacted>)" }
        public var debugDescription: String { description }
    }

    public struct InstalledBaseline: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let record: InstalledApplicationRecord
        public let inspection: Inspection

        public init(record: InstalledApplicationRecord, inspection: Inspection) throws {
            let manifest = inspection.metadata.manifest
            guard record.artifactID == manifest.artifactID, record.manifestID == manifest.id,
                  record.originalMainBundleID == manifest.originalMainBundleID else {
                throw PermissionReview.failure(.integrityFailure)
            }
            self.record = record
            self.inspection = inspection
        }

        public var description: String { "PermissionReview.InstalledBaseline(<redacted>)" }
        public var debugDescription: String { description }
    }

    /// Returned only by the injected owner reads. The second sample must match the first
    /// after a foreground decision, including scope, revisions and both artifact incarnations.
    public struct Observed: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let subject: Subject
        public let candidate: Inspection
        public let declarations: Declarations
        public let baseline: InstalledBaseline?

        public init(subject: Subject, candidate: Inspection, declarations: Declarations, baseline: InstalledBaseline? = nil) {
            self.subject = subject
            self.candidate = candidate
            self.declarations = declarations
            self.baseline = baseline
        }

        public var description: String { "PermissionReview.Observed(<redacted>)" }
        public var debugDescription: String { description }
    }

    public struct Delta: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let all: [Permission]
        public let added: [Permission]
        public let removed: [Permission]
        public let reviewable: [Permission]

        public var description: String { "PermissionReview.Delta(<redacted>)" }
        public var debugDescription: String { description }
    }

    public struct Prompt: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let request: DecisionRequest
        public let mode: Mode
        public let delta: Delta
        public let manifestID: ManifestID
        public let releaseID: ReleaseID

        public var description: String { "PermissionReview.Prompt(<redacted>)" }
        public var debugDescription: String { description }
    }

    public enum Outcome: Hashable, Sendable {
        case notRequired
        case deferred(Delta)
        case reviewed(Review)
    }

    public struct Review: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let subject: Subject
        public let mode: Mode
        public let delta: Delta
        public let artifact: ArtifactRef
        public let manifest: BundleManifest
        public let sourceRevision: CatalogRevision
        public let approval: AppDecisionApproval?

        /// Binds the preflight receipt to the exact final plan. The owner still verifies
        /// mandatory safety checks and consumes one-use approvals at admission.
        public func validate(for plan: AppPlan, currentSourceRevision: CatalogRevision, at now: MonotonicInstant) throws {
            let actual = try Subject(command: plan.command, selection: plan.selection, plan: plan.operationPlan,
                                     attemptID: plan.attemptID, acquisition: plan.acquisition)
            guard actual == subject, currentSourceRevision == sourceRevision, plan.inputArtifact == artifact,
                  plan.manifest == manifest,
                  approval.map({ plan.approvals.contains($0) }) ?? true else {
                throw PermissionReview.failure(.staleGeneration, subject)
            }
            try PermissionReview.check(subject, at: now)
            if let approval {
                guard try approval.validate(context: plan.selection, operationID: plan.operationID, attemptID: plan.attemptID,
                                            consumedDecisionIDs: [], at: now) == .approve else {
                    throw PermissionReview.failure(.userRejected, subject)
                }
            }
        }

        public var description: String { "PermissionReview.Review(<redacted>)" }
        public var debugDescription: String { description }
    }

    public typealias Read = @Sendable (Subject) async throws -> Observed
    public typealias Decide = @Sendable (Prompt) async throws -> DecisionAnswer

    private let configuration: any ConfigurationPort
    private let clock: any MonotonicClock
    private let read: Read

    public init(configuration: any ConfigurationPort, clock: any MonotonicClock, read: @escaping Read) {
        self.configuration = configuration
        self.clock = clock
        self.read = read
    }

    public func evaluate(_ subject: Subject, decide: Decide? = nil) async throws -> Outcome {
        let configuration = try await globalConfiguration(subject)
        let mode = Mode(command: subject.command)
        guard mode != .none, !configuration.permissionCheckingDisabled else { return .notRequired }
        guard subject.acquisition?.releaseID != nil else {
            guard mode != .added,
                  !subject.selection.selectedApplications.contains(where: { $0.sourceApplicationKey != nil }) else {
                throw Self.failure(.invalidInput, subject)
            }
            return .notRequired
        }

        let observed = try await current(subject)
        guard try await globalConfiguration(subject) == configuration else { throw Self.failure(.staleGeneration, subject) }
        guard observed.declarations.schemaVersion >= 2 else { return .notRequired }
        let delta = try Self.compare(observed, mode: mode)
        var approval: AppDecisionApproval?
        if !delta.reviewable.isEmpty {
            guard subject.selection.interactionPolicy == .foreground, let decide else { return .deferred(delta) }
            let expiry = min(subject.selection.deadline.instant, observed.candidate.lease.deadline.instant,
                             observed.baseline?.inspection.lease.deadline.instant ?? subject.selection.deadline.instant)
            let request = try DecisionRequest(id: .init(UUID()), operationID: subject.plan.operationID,
                attemptID: subject.attemptID, generations: subject.selection.generations,
                deadline: .init(instant: expiry), choices: [.approve, .reject])
            let prompt = Prompt(request: request, mode: mode, delta: delta,
                manifestID: observed.candidate.metadata.manifest.id, releaseID: observed.declarations.release.id)
            let answer: DecisionAnswer
            do { answer = try await decide(prompt) }
            catch { throw Self.normalized(error, subject) }
            guard try await current(subject) == observed,
                  try await globalConfiguration(subject) == configuration else { throw Self.failure(.staleGeneration, subject) }
            let decision = try AppDecisionApproval(request: request, answer: answer)
            guard try decision.validate(context: subject.selection, operationID: subject.plan.operationID,
                attemptID: subject.attemptID, consumedDecisionIDs: [], at: clock.now()) == .approve else {
                throw Self.failure(.userRejected, subject)
            }
            approval = decision
        }
        try Self.check(subject, at: clock.now())
        let manifest = observed.candidate.metadata.manifest
        return .reviewed(Review(subject: subject, mode: mode, delta: delta, artifact: observed.candidate.lease.artifact,
            manifest: manifest, sourceRevision: observed.declarations.release.catalogRevision, approval: approval))
    }

    private func globalConfiguration(_ subject: Subject) async throws -> M11GlobalConfiguration {
        try Self.check(subject, at: clock.now())
        let scope = try SettingScope(installationID: subject.selection.scope.installationID)
        let snapshot: ConfigSnapshot
        do { snapshot = try await configuration.snapshot(scope) }
        catch { throw Self.normalized(error, subject) }
        try Self.check(subject, at: clock.now())
        return try M11GlobalConfiguration(snapshot: snapshot, expectedScope: scope,
                                          expectedRevision: subject.selection.configurationRevision)
    }

    private func current(_ subject: Subject) async throws -> Observed {
        try Self.check(subject, at: clock.now())
        let value: Observed
        do { value = try await read(subject) }
        catch { throw Self.normalized(error, subject) }
        let now = clock.now()
        try Self.check(subject, at: now)
        guard value.subject == subject else { throw Self.failure(.staleGeneration, subject) }
        let release = value.declarations.release
        let candidate = value.candidate
        try candidate.lease.validate(operation: subject.identity, scope: subject.selection.scope,
                                     generations: subject.selection.generations, at: now)
        if let prior = value.baseline?.inspection {
            try prior.lease.validate(operation: subject.identity, scope: subject.selection.scope,
                                     generations: subject.selection.generations, at: now)
        }
        guard value.declarations.installationID == subject.selection.scope.installationID,
              let acquisition = subject.acquisition, acquisition.releaseID == release.id,
              acquisition.source == .remote(release.artifactURL),
              release.key.sourceApplication.originalBundleID == candidate.metadata.manifest.originalMainBundleID,
              subject.selection.scope.sourceID.map({ $0 == release.key.sourceApplication.sourceID }) ?? true,
              subject.selection.selectedApplications.allSatisfy({ selection in
                  guard case .catalog(let key, let releaseID) = selection else { return true }
                  return key == release.key.sourceApplication && (releaseID == nil || releaseID == release.id)
              }) else { throw Self.failure(.staleGeneration, subject) }
        guard acquisition.expectedDigest == release.contentDigest,
              release.contentDigest.map({ $0 == candidate.lease.artifact.id.digest }) ?? true,
              acquisition.expectedByteCount == release.expectedByteCount,
              release.expectedByteCount.map({ $0 == candidate.lease.artifact.byteCount }) ?? true else {
            throw Self.failure(.integrityFailure, subject)
        }
        return value
    }

    private static func compare(_ observed: Observed, mode: Mode) throws -> Delta {
        let declared = observed.declarations
        let subject = observed.subject
        let candidate = observed.candidate.permissions
        guard candidate.allSatisfy({ observed in
            switch observed.kind {
            case .entitlement: return declared.entitlements.contains(observed.identifier)
            case .privacy: return matchesUsage(observed.identifier, to: declared.privacy)
            }
        }) else { throw failure(.integrityFailure, subject) }

        let previous: Set<Permission>
        if mode == .added {
            guard let baseline = observed.baseline else { throw failure(.unavailable, subject) }
            let record = baseline.record
            guard subject.selection.expectedInstalledRevisions == [
                InstalledApplicationRevisionBinding(installedApplicationID: record.installedApplicationID,
                                                    key: record.key, revision: record.revision)
            ], record.scope.installationID == subject.selection.scope.installationID,
                record.scope.accountID == subject.selection.scope.accountID,
                record.scope.teamID == subject.selection.scope.teamID,
                record.key.deviceID == subject.selection.scope.deviceID,
                record.originalMainBundleID == observed.candidate.metadata.manifest.originalMainBundleID else {
                throw failure(.staleGeneration, subject)
            }
            previous = Set(baseline.inspection.permissions)
        } else {
            previous = []
        }
        let all = Set(candidate)
        let added = all.subtracting(previous).sorted(by: Permission.ordered)
        let removed = previous.subtracting(all).sorted(by: Permission.ordered)
        return Delta(all: candidate, added: added, removed: removed,
                     reviewable: (mode == .all ? candidate : added).filter { $0.kind == .entitlement })
    }

    private static func matchesUsage(_ permission: CatalogText, to declarations: Set<CatalogText>) -> Bool {
        if declarations.contains(permission) { return true }
        guard let range = permission.value.range(of: "UsageDescription") else { return false }
        let prefix = permission.value[..<range.lowerBound]
        let shortName = prefix.hasPrefix("NS") ? String(prefix.dropFirst(2)) : String(prefix)
        return declarations.contains { $0.value == shortName || $0.value == "NS" + shortName + "UsageDescription" }
    }

    private static func check(_ subject: Subject, at now: MonotonicInstant) throws {
        if Task.isCancelled { throw failure(.cancelled, subject) }
        if subject.selection.deadline.isExpired(at: now) { throw failure(.deadlineExceeded, subject) }
    }

    private static func normalized(_ error: any Error, _ subject: Subject) -> Failure {
        Failure.normalized(error, as: failure(.unavailable, subject).classification,
            operationID: subject.plan.operationID, attemptID: subject.attemptID, scope: subject.selection.scope)
    }

    private static func failure(_ code: FailureCode, _ subject: Subject) -> Failure {
        failure(code, plan: subject.plan, attempt: subject.attemptID)
    }

    private static func failure(_ code: FailureCode, plan: OperationPlan? = nil, attempt: AttemptID? = nil) -> Failure {
        Failure(classification: .init(domain: code == .cancelled || code == .deadlineExceeded ? .cancellation : .application,
            code: code, phase: .validating, retry: .never, effectCertainty: code == .cancelled ? .cancelled : .unavailable,
            recoveryAction: .none), operationID: plan?.operationID, attemptID: attempt, scope: plan?.context.scope)
    }
}
