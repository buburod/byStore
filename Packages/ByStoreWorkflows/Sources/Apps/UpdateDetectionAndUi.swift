import ByStoreDomain
import Foundation

/// M11's revision-bound update offer for the installed list. M09 chooses compatible releases
/// and M11 binds the user's eventual choice to the existing full-install command.
public struct UpdateDetectionAndUi: Sendable {
    public enum Unavailable: Hashable, Sendable {
        case untracked, inactive, absent, installedVersionChanged, noSource, noCompatibleRelease
    }

    public enum ReviewReason: Hashable, Sendable {
        case historicalVersion, ambiguousBuild, equivalentVersion, downgrade, explicitRelease
        case catalog(SourceReleaseSelection.ReviewReason)
    }

    public struct CatalogInput: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let application: SourceApplication
        public let selection: SourceReleaseSelection

        public init(application: SourceApplication, selection: SourceReleaseSelection) {
            self.application = application
            self.selection = selection
        }

        public var description: String { "UpdateDetectionAndUi.CatalogInput(<redacted>)" }
        public var debugDescription: String { description }
    }

    public struct Offer: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let installed: InstalledApplicationRevisionBinding
        public let release: ReleaseDescriptor
        public let reviewReason: ReviewReason?
        public let presence: InstalledApplicationPresence
        /// A legacy declaration shown as metadata. It grants no source or account access.
        public let legacyPledgeRequired: Bool

        public var command: AppCommand { .update }

        fileprivate let record: InstalledApplicationRecord
        fileprivate let context: DeviceRequestContext
        fileprivate let selection: SourceReleaseSelection
        fileprivate let observedVersion: InstalledApplicationSnapshot?

        public var description: String { "UpdateDetectionAndUi.Offer(<redacted>)" }
        public var debugDescription: String { description }
    }

    public enum Result: Hashable, Sendable {
        case unavailable(Unavailable)
        case current
        case offer(Offer)
    }

    public typealias ReadCatalog = @Sendable (SourceApplicationKey, DeviceRequestContext) async throws -> CatalogInput?

    private let detector: InstalledAppDetection
    private let generations: any ConfigurationGenerationFence
    private let clock: any MonotonicClock
    private let readCatalog: ReadCatalog

    public init(detector: InstalledAppDetection, generations: any ConfigurationGenerationFence, clock: any MonotonicClock,
                readCatalog: @escaping ReadCatalog) {
        self.detector = detector
        self.generations = generations
        self.clock = clock
        self.readCatalog = readCatalog
    }

    public func inspect(
        _ installed: InstalledApplicationRevisionBinding, context: DeviceRequestContext, lease: DeviceLease? = nil,
        selectedRelease: ReleaseID? = nil
    ) async throws -> Result {
        try await check(context)
        guard context.scope.appID == .installed(installed.key) else { throw Self.failure(.staleGeneration, context) }
        let baseline = try await detector.detect(installed.installedApplicationID, context: context, lease: nil)
        try await check(context)
        guard let record = baseline.retainedRecord else { return .unavailable(.untracked) }
        guard record.revision == installed.revision else { throw Self.failure(.staleGeneration, context) }
        guard record.activity == .active else { return .unavailable(.inactive) }
        guard let source = record.scope.sourceID else { return .unavailable(.noSource) }
        let sourceApp = SourceApplicationKey(sourceID: source, originalBundleID: record.originalMainBundleID)
        let catalogScope = try Self.catalogScope(sourceApp, context)
        let input: CatalogInput?
        do {
            input = try await readCatalog(sourceApp, context)
        } catch {
            try await check(context)
            let failure = Self.bound(error, context, allowedScope: catalogScope)
            if failure.code == .unavailable, failure.effectCertainty == .unavailable {
                return .unavailable(.noCompatibleRelease)
            }
            throw failure
        }
        try await check(context)
        guard let input else { return .unavailable(.noCompatibleRelease) }
        try Self.validate(input, sourceApp: sourceApp, catalogScope: catalogScope, context: context)
        let release: ReleaseDescriptor
        if let selectedRelease {
            guard let selected = input.selection.compatibleReleases.first(where: { $0.id == selectedRelease }) else {
                throw Self.failure(.staleGeneration, context)
            }
            release = selected
        } else {
            release = input.selection.proposedRelease
        }

        let observed = try await detector.detect(installed.installedApplicationID, context: context, lease: lease)
        try await check(context)
        guard observed.retainedRecord == record else { throw Self.failure(.staleGeneration, context) }
        guard observed.presence != .absent else { return .unavailable(.absent) }
        let version = Self.observedApplication(observed)
        guard Self.matches(record, observed: version) else { return .unavailable(.installedVersionChanged) }
        let installedBuild = version?.build ?? record.build
        if release.id == record.releaseID
            || (record.releaseID == nil && selectedRelease == nil && release.key.version.rawValue == record.version
                && release.key.build?.rawValue == installedBuild) {
            return .current
        }
        let reason: ReviewReason?
        switch SourceReleaseSelection.precedence(release, relativeToVersion: record.version, build: installedBuild) {
        case .orderedAscending?:
            reason = .downgrade
        case .orderedDescending?:
            reason = Self.reviewReason(input.selection, release: release, explicit: selectedRelease != nil)
        case .orderedSame?:
            reason = .equivalentVersion
        case nil:
            if CatalogSemanticVersion(record.version) == nil || CatalogSemanticVersion(release.key.version.rawValue) == nil {
                reason = .historicalVersion
            } else {
                reason = .ambiguousBuild
            }
        }
        return .offer(Offer(installed: installed, release: release, reviewReason: reason, presence: observed.presence,
            legacyPledgeRequired: input.application.pledge.isRequired, record: record, context: context,
            selection: input.selection, observedVersion: version))
    }

    /// Called during explicit update preparation. M09 commits the choice using catalog scope;
    /// its returned immutable payload is bound to the exact installed scope for M11's AppPlan.
    /// The M08 acquisition policy still validates any origin consent in the installed scope.
    public func prepareAcquisition(
        _ offer: Offer, choice: SourceReleaseSelection.Choice, context: DeviceRequestContext, lease: DeviceLease,
        select: SourceReleaseSelection.Select
    ) async throws -> AcquisitionSpec {
        try await check(context)
        guard context == offer.context else { throw Self.failure(.staleGeneration, context) }
        switch choice {
        case .recommended:
            guard offer.reviewReason == nil, offer.release == offer.selection.proposedRelease else {
                throw Self.failure(.userRejected, context)
            }
        case .reviewed(let id):
            guard id == offer.release.id else { throw Self.failure(.staleGeneration, context) }
        }
        let observed = try await requireCurrentApp(offer, context: context, lease: lease)
        if case .recommended = choice,
           SourceReleaseSelection.precedence(offer.release, relativeToVersion: observed.version,
                                             build: observed.build ?? offer.record.build) != .orderedDescending {
            throw Self.failure(.staleGeneration, context)
        }

        let frozen = try await offer.selection.freeze(choice, clock: clock, using: select)
        do {
            let current = try await requireCurrentApp(offer, context: context, lease: lease)
            guard Self.sameVersion(current, observed) else { throw Self.failure(.staleGeneration, context) }
            return try AcquisitionSpec(download: frozen.download, operation: frozen.operation, scope: context.scope,
                generations: frozen.generations, source: frozen.source, expectedDigest: frozen.expectedDigest,
                expectedByteCount: frozen.expectedByteCount, releaseID: frozen.releaseID, deadline: frozen.deadline)
        } catch {
            let problem = Self.bound(error, context, allowedScope: context.scope)
            throw Failure(classification: .init(domain: problem.domain, code: problem.code, phase: .committing,
                retry: .afterReconciliation, effectCertainty: .confirmed, recoveryAction: .reconcileEffect),
                operationID: context.operation.operationID, attemptID: context.operation.attemptID, scope: context.scope)
        }
    }

    private func requireCurrentApp(
        _ offer: Offer, context: DeviceRequestContext, lease: DeviceLease
    ) async throws -> InstalledApplicationSnapshot {
        let read = try await detector.detect(offer.installed.installedApplicationID, context: context, lease: lease)
        try await check(context)
        guard read.retainedRecord == offer.record, read.presence == .present, let current = Self.observedApplication(read),
              Self.matches(offer.record, observed: current),
              offer.observedVersion.map({ Self.sameVersion($0, current) }) ?? true else {
            throw Self.failure(.staleGeneration, context)
        }
        return current
    }

    private static func sameVersion(_ first: InstalledApplicationSnapshot, _ second: InstalledApplicationSnapshot) -> Bool {
        first.version == second.version && first.build == second.build
    }

    private func check(_ context: DeviceRequestContext) async throws {
        try context.validate(currentScope: context.scope, currentGenerations: context.generations, at: clock.now())
        let current: ContextGenerations
        do {
            current = try await generations.currentGenerations(for: context.scope)
        } catch {
            throw Self.bound(error, context, allowedScope: context.scope)
        }
        try context.validate(currentScope: context.scope, currentGenerations: current, at: clock.now())
    }

    private static func catalogScope(_ app: SourceApplicationKey, _ context: DeviceRequestContext) throws -> Scope {
        try Scope(installationID: context.scope.installationID, accountID: context.scope.accountID, teamID: context.scope.teamID,
                  deviceID: context.scope.deviceID, appID: .catalog(app), sourceID: app.sourceID)
    }

    private static func validate(
        _ input: CatalogInput, sourceApp: SourceApplicationKey, catalogScope: Scope, context: DeviceRequestContext
    ) throws {
        let catalog = input.selection.target.context
        guard catalog.scope == catalogScope, catalog.generations == context.generations,
              catalog.operation == context.operation, catalog.deadline == context.deadline,
              input.application.key == sourceApp, input.application.revision == input.selection.target.catalogRevision,
              input.selection.target.platform == ReleasePlatformID("ios"),
              input.selection.target.sourceApplication == sourceApp, input.application.id == input.selection.proposedRelease.sourceAppID else {
            throw failure(.staleGeneration, context)
        }
    }

    private static func observedApplication(_ observation: InstalledAppDetection.Result) -> InstalledApplicationSnapshot? {
        guard let readback = observation.readback, case .installedApplications(let apps) = readback.value else { return nil }
        return apps.first
    }

    private static func matches(_ record: InstalledApplicationRecord, observed: InstalledApplicationSnapshot?) -> Bool {
        guard let observed else { return true }
        return observed.version == record.version
            && (record.build.map { expected in observed.build.map { $0 == expected } ?? true } ?? true)
    }

    private static func reviewReason(_ selection: SourceReleaseSelection, release: ReleaseDescriptor, explicit: Bool) -> ReviewReason? {
        if explicit || release != selection.proposedRelease { return .explicitRelease }
        return selection.reviewReason.map(ReviewReason.catalog)
    }

    private static func failure(_ code: FailureCode, _ context: DeviceRequestContext) -> Failure {
        Failure(classification: .init(domain: code == .userRejected ? .authorization : .application, code: code,
            phase: .validating, retry: .never, effectCertainty: .unavailable, recoveryAction: .none),
            operationID: context.operation.operationID, attemptID: context.operation.attemptID, scope: context.scope)
    }

    private static func bound(_ error: any Error, _ context: DeviceRequestContext, allowedScope: Scope) -> Failure {
        let value = Failure.normalized(error, as: failure(.persistenceFailure, context).classification,
            operationID: context.operation.operationID, attemptID: context.operation.attemptID, scope: allowedScope)
        guard value.scope.map({ $0 == allowedScope }) ?? true,
              value.operationID.map({ $0 == context.operation.operationID }) ?? true,
              value.attemptID.map({ $0 == context.operation.attemptID }) ?? true else {
            return failure(.staleGeneration, context)
        }
        return value
    }
}
