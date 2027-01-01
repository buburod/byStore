import ByStoreDomain
import Foundation

/// M11's common full installation path. M08, M06, M07 and M10 perform their
/// existing owner operations; only M17 publishes installed state and the outbox.
public actor FullInstallation {
    public struct Request: Sendable, CustomDebugStringConvertible {
        public let command: AppCommand
        public let selection: SelectionContext
        public let operation: OperationPlan
        public let attempt: AttemptID
        public let acquisition: AcquisitionSpec
        public let journal: OperationSnapshot
        public let originalBundleID: OriginalBundleID
        public let customization: CustomizationPlan?
        public var identity: OperationIdentity { acquisition.operation }
        public var target: InstalledApplicationKey {
            guard case .installed(let key) = selection.scope.appID else { preconditionFailure("Validated installation target") }
            return key
        }

        public init(command: AppCommand, selection: SelectionContext, operation: OperationPlan,
                    attempt: AttemptID, acquisition: AcquisitionSpec, journal: OperationSnapshot, originalBundleID: OriginalBundleID,
                    customization: CustomizationPlan? = nil) throws {
            let identity = OperationIdentity(operationID: operation.operationID, attemptID: attempt,
                parentOperationID: operation.parentOperationID, requestID: operation.requestID)
            guard [.install, .reinstall, .update, .fullResign, .selfUpdate].contains(command),
                  command.operationKind == operation.kind, case .installed = selection.scope.appID,
                  acquisition.operation == identity, acquisition.scope == selection.scope,
                  acquisition.generations == selection.generations, acquisition.deadline == selection.deadline,
                  operation.context.scope == selection.scope, operation.context.generations == selection.generations,
                  operation.context.configurationRevision == selection.configurationRevision,
                  operation.deadline == selection.deadline, journal.plan == operation,
                  journal.attemptID == attempt, journal.state == .running, journal.executionMode == .normal,
                  journal.effects.isEmpty, !journal.cancellationRequested,
                  customization.map({ $0.operation == identity }) ?? true else { throw installFailure(.staleGeneration, operation) }
            self.command = command
            self.selection = selection
            self.operation = operation
            self.attempt = attempt
            self.acquisition = acquisition
            self.journal = journal
            self.originalBundleID = originalBundleID
            self.customization = customization
        }
        public var debugDescription: String { "FullInstallation.Request(<redacted>)" }
    }

    /// The existing M08 customization, M06 identity and M07 provisioning owners
    /// return their complete frozen proofs before signing can start.
    public struct Prepared: Sendable, CustomDebugStringConvertible {
        public let plan: AppPlan
        public let stage: StageLease
        public let identity: SigningLease
        public let version: DeviceVersionTarget
        public init(plan: AppPlan, stage: StageLease, identity: SigningLease, version: DeviceVersionTarget) {
            self.plan = plan
            self.stage = stage
            self.identity = identity
            self.version = version
        }
        public var debugDescription: String { "FullInstallation.Prepared(<redacted>)" }
    }

    /// M10 returns the upload's committed observation and an intended install.
    /// InstallationProxyCompletion remains responsible for submission, independent
    /// installed readback, drain and the atomic P08/P18/outbox publication.
    public struct Transfer: Sendable, CustomDebugStringConvertible {
        public let command: DeviceCommand
        public let lease: DeviceLease
        public let effect: EffectIntent
        public let journal: OperationSnapshot
        public init(command: DeviceCommand, lease: DeviceLease, effect: EffectIntent, journal: OperationSnapshot) {
            self.command = command
            self.lease = lease
            self.effect = effect
            self.journal = journal
        }
        public var debugDescription: String { "FullInstallation.Transfer(<redacted>)" }
    }

    public struct Resources: Sendable, CustomDebugStringConvertible {
        public fileprivate(set) var configuration: M11GlobalConfiguration?
        public fileprivate(set) var permissions: PermissionReview.Outcome?
        public fileprivate(set) var approvals: [AppDecisionApproval] = []
        public fileprivate(set) var original: ArtifactLease?
        public fileprivate(set) var manifest: BundleManifest?
        public fileprivate(set) var prepared: Prepared?
        public fileprivate(set) var signed: SigningArtifact?
        public fileprivate(set) var packaged: IpaRepackagingAndExport.Prepared?
        public fileprivate(set) var transfer: Transfer?
        public var debugDescription: String { "FullInstallation.Resources(<redacted>)" }
    }

    public struct Recovery: Sendable, CustomDebugStringConvertible {
        public let request: Request
        public let resources: Resources
        public let installation: InstallationProxyCompletion.Recovery?
        public let failure: Failure
        public let cleanupFailures: [Failure]
        public var cleanup: Failure? { cleanupFailures.first }
        public var debugDescription: String { "FullInstallation.Recovery(<redacted>)" }
    }

    public enum Result: Sendable, CustomDebugStringConvertible {
        case installed(CommittedOperationEvent, AppInstalledStateSnapshot, Resources, cleanup: Failure?)
        case recoveryRequired(Recovery)
        public var debugDescription: String { "FullInstallation.Result(<redacted>)" }
    }

    /// Revalidate the durable M17 admission, current M11 target/configuration,
    /// source presence, generations and explicit approvals at this boundary.
    public typealias Current = @Sendable (Request) async throws -> Void
    public typealias Acquire = @Sendable (AcquisitionSpec) async throws -> ArtifactLease
    public typealias Inspect = @Sendable (ArtifactLease) async throws -> BundleManifest
    public typealias Prepare = @Sendable (Request, ArtifactLease, BundleManifest, [AppDecisionApproval]) async throws -> Prepared
    public typealias Confirm = @Sendable (DecisionRequest, Request, BundleManifest) async throws -> DecisionAnswer
    public typealias Sign = @Sendable (Prepared) async throws -> SigningArtifact
    public typealias Verify = @Sendable (ArtifactRef, VerificationPolicy) async throws -> VerificationReport
    public typealias Package = @Sendable (Prepared, SigningArtifact) async throws -> IpaRepackagingAndExport.Prepared
    public typealias Upload = @Sendable (Request, Resources) async throws -> Transfer
    public typealias Readback = @Sendable (OperationSnapshot, EffectReceipt, Resources) async throws -> InstallationProxyCompletion.Readback
    public typealias Publish = @Sendable (CommittedOperationEvent, AppInstalledStateSnapshot, Resources) async throws -> JournalReceipt
    /// Release only this job's borrows after drain. Durable original, installed,
    /// profile and uncertain-operation holds remain with their authoritative owners.
    public typealias Release = @Sendable (Request, Resources) async throws -> Void
    /// M11 binds the private self-replacement handoff through M17 before submission.
    /// The returned snapshot may advance the journal revision, never its effects or plan.
    public typealias BindSelfReplacement = @Sendable (Request, Resources) async throws -> OperationSnapshot

    private let current: Current
    private let configuration: any ConfigurationPort
    private let permissionRead: PermissionReview.Read
    private let permissionDecide: PermissionReview.Decide?
    private let confirm: Confirm?
    private let acquire: Acquire
    private let inspect: Inspect
    private let prepare: Prepare
    private let sign: Sign
    private let verify: Verify
    private let package: Package
    private let upload: Upload
    private let deviceCurrent: InstallationProxyCompletion.RequireCurrent
    private let perform: InstallationProxyCompletion.Perform
    private let readback: Readback
    private let persist: InstallationProxyCompletion.Persist
    private let publish: Publish
    private let drain: @Sendable (DeviceLease) async throws -> Void
    private let release: Release
    private let policy: VerificationPolicy
    private let clock: any MonotonicClock
    private let date: @Sendable () -> Date
    private var consumed = false

    public init(configuration: any ConfigurationPort, permissionRead: @escaping PermissionReview.Read,
                permissionDecide: PermissionReview.Decide? = nil, confirm: Confirm? = nil,
                current: @escaping Current, acquire: @escaping Acquire, inspect: @escaping Inspect,
                prepare: @escaping Prepare, sign: @escaping Sign, verify: @escaping Verify,
                package: @escaping Package, upload: @escaping Upload,
                deviceCurrent: @escaping InstallationProxyCompletion.RequireCurrent,
                perform: @escaping InstallationProxyCompletion.Perform, readback: @escaping Readback,
                persist: @escaping InstallationProxyCompletion.Persist, publish: @escaping Publish,
                drain: @escaping @Sendable (DeviceLease) async throws -> Void, release: @escaping Release,
                verification: VerificationPolicy, clock: any MonotonicClock, date: @escaping @Sendable () -> Date) {
        self.configuration = configuration
        self.permissionRead = permissionRead
        self.permissionDecide = permissionDecide
        self.confirm = confirm
        self.current = current
        self.acquire = acquire
        self.inspect = inspect
        self.prepare = prepare
        self.sign = sign
        self.verify = verify
        self.package = package
        self.upload = upload
        self.deviceCurrent = deviceCurrent
        self.perform = perform
        self.readback = readback
        self.persist = persist
        self.publish = publish
        self.drain = drain
        self.release = release
        policy = verification
        self.clock = clock
        self.date = date
    }

    public func execute(_ request: Request) async throws -> Result {
        try await run(request, selfReplacement: nil)
    }

    public func executeForSelfReplacement(_ request: Request, bind: @escaping BindSelfReplacement) async throws -> Result {
        guard request.command == .selfUpdate || request.command == .install else {
            throw installFailure(.invalidInput, request.operation)
        }
        return try await run(request, selfReplacement: bind)
    }

    private func run(_ request: Request, selfReplacement: BindSelfReplacement?) async throws -> Result {
        guard !consumed else { throw installFailure(.unavailable, request.operation) }
        consumed = true
        var resources = Resources()
        var deviceStarted = false
        var workerReturned = false
        do {
            try await check(request)
            let globalScope = try SettingScope(installationID: request.selection.scope.installationID)
            let snapshot = try await configuration.snapshot(globalScope)
            try await check(request)
            let global = try M11GlobalConfiguration(snapshot: snapshot, expectedScope: globalScope,
                expectedRevision: request.selection.configurationRevision)
            resources.configuration = global
            let original = try await acquire(request.acquisition)
            resources.original = original
            try await check(request)
            try original.validate(operation: request.identity, scope: request.selection.scope,
                generations: request.selection.generations, at: clock.now())
            guard request.acquisition.expectedDigest == nil || request.acquisition.expectedDigest == original.artifact.id.digest,
                  request.acquisition.expectedByteCount == nil || request.acquisition.expectedByteCount == original.artifact.byteCount else {
                throw installFailure(.integrityFailure, request.operation)
            }
            let manifest = try await inspect(original)
            resources.manifest = manifest
            try await check(request)
            guard manifest.artifactID == original.artifact.id, manifest.originalMainBundleID == request.originalBundleID,
                  original.artifact.manifestID == nil || original.artifact.manifestID == manifest.id else {
                throw installFailure(.integrityFailure, request.operation)
            }
            guard request.customization.map({ $0.sourceManifestID == manifest.id }) ?? true else {
                throw installFailure(.staleGeneration, request.operation)
            }
            let subject = try PermissionReview.Subject(command: request.command, selection: request.selection,
                plan: request.operation, attemptID: request.attempt, acquisition: request.acquisition)
            let reviewer = PermissionReview(configuration: configuration, clock: clock, read: permissionRead)
            let reviewed = try await reviewer.evaluate(subject, decide: permissionDecide)
            resources.permissions = reviewed
            try await check(request)
            switch reviewed {
            case .deferred:
                throw interactionRequired(request)
            case .reviewed(let review):
                if let approval = review.approval { resources.approvals.append(approval) }
            case .notRequired: break
            }
            if global.isInstallConfirmationEnabled {
                guard request.selection.interactionPolicy == .foreground, let confirm else { throw interactionRequired(request) }
                let question = try DecisionRequest(id: .init(UUID()), operationID: request.identity.operationID,
                    attemptID: request.attempt, generations: request.selection.generations,
                    deadline: .init(instant: min(original.deadline.instant, request.selection.deadline.instant)),
                    choices: [.approve, .reject])
                let answer = try await confirm(question, request, manifest)
                try await check(request)
                let approval = try AppDecisionApproval(request: question, answer: answer)
                guard try approval.validate(context: request.selection, operationID: request.identity.operationID,
                    attemptID: request.attempt, consumedDecisionIDs: [], at: clock.now()) == .approve else {
                    throw installFailure(.userRejected, request.operation)
                }
                resources.approvals.append(approval)
            }
            let prepared = try await prepare(request, original, manifest, resources.approvals)
            resources.prepared = prepared
            try await check(request)
            guard prepared.plan.command == request.command, prepared.plan.selection == request.selection,
                  prepared.plan.operationPlan == request.operation, prepared.plan.identity == request.identity,
                  prepared.plan.acquisition == request.acquisition, prepared.plan.inputArtifact == original.artifact,
                  prepared.plan.manifest == manifest, let signing = prepared.plan.signingPlan,
                  prepared.plan.profileSet == signing.profileSet, prepared.plan.profileValidation?.isAuthorized == true,
                  request.customization.map({ $0.digest == signing.customizationDigest }) ?? true,
                  prepared.version.build != nil,
                  resources.approvals.allSatisfy({ prepared.plan.approvals.contains($0) }) else {
                throw installFailure(.staleGeneration, request.operation)
            }
            if case .reviewed(let review) = reviewed {
                try review.validate(for: prepared.plan, currentSourceRevision: review.sourceRevision, at: clock.now())
            }
            try signing.validate(stage: prepared.stage, identity: prepared.identity, at: clock.now())
            let signed = try await sign(prepared)
            resources.signed = signed
            try await check(request)
            guard signed.operation == request.identity, signed.parentArtifactID == original.artifact.id,
                  signed.inputManifestID == manifest.id, signed.signingPlanDigest == signing.artifactPlanDigest,
                  signed.certificateID == signing.identitySelection.signingKey.certificateID,
                  signed.profileBindings == signing.profileBindings,
                  let signedReport = signed.verificationReport, signedReport.satisfiesPolicy, !signedReport.hasFailure,
                  signedReport.policyRevision == policy.revision,
                  signedReport.requiredDimensions == policy.requiredDimensions else { throw installFailure(.integrityFailure, request.operation) }
            let verified = try await verify(signed.artifact, policy)
            try await check(request)
            guard verified.artifactID == signed.artifact.id, verified.manifestID == signed.artifact.manifestID,
                  verified.policyRevision == policy.revision, verified.requiredDimensions == policy.requiredDimensions,
                  verified.satisfiesPolicy, !verified.hasFailure else { throw installFailure(.integrityFailure, request.operation) }
            let packaged = try await package(prepared, signed)
            resources.packaged = packaged
            try await check(request)
            let payload = Self.payload(packaged)
            try payload.validate(operation: request.identity, scope: request.selection.scope,
                generations: request.selection.generations, at: clock.now())
            guard payload.artifact.id.digest == signed.artifact.id.digest else { throw installFailure(.integrityFailure, request.operation) }
            var transfer = try await upload(request, resources)
            resources.transfer = transfer
            try await check(request)
            guard transfer.journal.plan == request.operation, transfer.journal.attemptID == request.attempt,
                  transfer.lease.operation == request.identity, transfer.lease.scope == request.selection.scope,
                  transfer.lease.generations == request.selection.generations else {
                throw installFailure(.staleGeneration, request.operation)
            }
            switch (transfer.command, packaged.transfer) {
            case let (.installIPA(key, artifact, _, _, count, version), .ipa),
                 let (.installBundle(key, artifact, _, _, count, version), .applicationDirectory):
                guard key == request.target, artifact == payload.artifact.id,
                      count == payload.artifact.byteCount, version == prepared.version else {
                    throw installFailure(.staleGeneration, request.operation)
                }
            default: throw installFailure(.invalidInput, request.operation)
            }
            if let selfReplacement {
                let bound = try await selfReplacement(request, resources)
                try await check(request)
                guard bound.plan == transfer.journal.plan, bound.attemptID == transfer.journal.attemptID,
                      bound.effects == transfer.journal.effects, bound.state == .running,
                      bound.executionMode == .normal, !bound.cancellationRequested,
                      bound.revision.rawValue > transfer.journal.revision.rawValue else {
                    throw installFailure(.staleGeneration, request.operation)
                }
                transfer = Transfer(command: transfer.command, lease: transfer.lease, effect: transfer.effect, journal: bound)
                resources.transfer = transfer
            }
            let held = resources
            let needsNextLaunch = selfReplacement != nil
            let current = self.current, deviceCurrent = self.deviceCurrent
            let readback = self.readback, publish = self.publish
            let worker = InstallationProxyCompletion(current: { state, command, lease in
                try await current(request)
                try await deviceCurrent(state, command, lease)
            }, perform: perform, observe: { state, receipt in
                // The running binary cannot confirm its own replacement. Keep the
                // submitted effect and durable handoff for a fresh launch's readback.
                if needsNextLaunch { throw installFailure(.unavailable, request.operation, uncertain: true) }
                let result = try await readback(state, receipt, held)
                try Self.validate(result, request: request, resources: held)
                return result
            }, persist: persist, publish: { event, state in try await publish(event, state, held) },
                drain: drain, clock: clock, date: date)
            deviceStarted = true
            let outcome = try await worker.complete(command: transfer.command, lease: transfer.lease,
                effect: transfer.effect, journal: transfer.journal)
            workerReturned = true
            let cleanup = await finish(request, held)
            switch outcome {
            case .committed(let event, let state): return .installed(event, state, held, cleanup: cleanup)
            case .recoveryRequired(let recovery):
                return .recoveryRequired(.init(request: request, resources: held, installation: recovery,
                    failure: recovery.primary, cleanupFailures: [recovery.cleanup, cleanup].compactMap { $0 }))
            }
        } catch {
            let failure = normalized(error, request, uncertain: deviceStarted)
            var cleanupFailures: [Failure] = []
            if !workerReturned, let transfer = resources.transfer,
               transfer.lease.operation == request.identity, transfer.lease.scope == request.selection.scope,
               transfer.lease.generations == request.selection.generations {
                do { try await drain(transfer.lease) }
                catch { cleanupFailures.append(normalized(error, request, uncertain: true)) }
            }
            if let cleanup = await finish(request, resources) { cleanupFailures.append(cleanup) }
            return .recoveryRequired(.init(request: request, resources: resources, installation: nil,
                failure: failure, cleanupFailures: cleanupFailures))
        }
    }

    public static func payload(_ packaged: IpaRepackagingAndExport.Prepared) -> ArtifactLease {
        switch packaged.transfer { case .ipa(let lease), .applicationDirectory(let lease): lease }
    }

    private static func validate(_ result: InstallationProxyCompletion.Readback, request: Request, resources: Resources) throws {
        guard let original = resources.original, let manifest = resources.manifest,
              let prepared = resources.prepared, let signing = prepared.plan.signingPlan,
              let authorization = prepared.plan.provisionPlan?.authorization,
              let main = authorization.targets.first(where: { $0.kind == .application }),
              let mainProfile = signing.profileSet.profile(for: main.path),
              let record = result.installed.currentRecord, result.installed.presence == .present,
              record.key == request.target, record.scope == request.selection.scope,
              record.originalMainBundleID == request.originalBundleID, record.artifactID == original.artifact.id,
              record.manifestID == manifest.id, record.releaseID == request.acquisition.releaseID,
              record.version == prepared.version.version, record.build == prepared.version.build,
              record.mainBundlePath == main.path, record.expiresAt == mainProfile.expiresAt,
              Set(record.extensions.map(\.path)) == Set(signing.profileBindings.map(\.targetPath)).subtracting([main.path]),
              record.profileBindings.allSatisfy({ binding in
                  binding.scope == signing.profileSet.scope && binding.device == authorization.expectedDevice &&
                  binding.identity == signing.identitySelection &&
                  binding.certificateID == signing.identitySelection.signingKey.certificateID &&
                  authorization.targets.contains(binding.target) &&
                  signing.profileSet.profile(for: binding.target.path)?.profileUUID == binding.profileUUID
              }),
              record.signer?.identityID == signing.identitySelection.identityID,
              record.signer?.signingKey == signing.identitySelection.signingKey,
              Set(record.profileBindings.map { SigningProfileBinding(targetPath: $0.target.path, profileID: $0.profileID) })
                == Set(signing.profileBindings) else { throw installFailure(.integrityFailure, request.operation, uncertain: true) }
    }

    private func check(_ request: Request) async throws {
        if Task.isCancelled { throw installFailure(.cancelled, request.operation) }
        guard !request.operation.deadline.isExpired(at: clock.now()) else { throw installFailure(.deadlineExceeded, request.operation) }
        try await current(request)
        if Task.isCancelled { throw installFailure(.cancelled, request.operation) }
        guard !request.operation.deadline.isExpired(at: clock.now()) else { throw installFailure(.deadlineExceeded, request.operation) }
    }

    private func interactionRequired(_ request: Request) -> Failure {
        Failure(classification: .init(domain: .userInteraction, code: .unavailable, phase: .awaitingDecision,
            retry: .userAction, effectCertainty: .unavailable, recoveryAction: .none),
            operationID: request.identity.operationID, attemptID: request.attempt, scope: request.selection.scope)
    }

    private func finish(_ request: Request, _ resources: Resources) async -> Failure? {
        do { try await release(request, resources); return nil }
        catch { return normalized(error, request, uncertain: true) }
    }

    private func normalized(_ error: Error, _ request: Request, uncertain: Bool) -> Failure {
        let fallback = installFailure(.backendFailure, request.operation, uncertain: uncertain)
        let failure = Failure.normalized(error, as: fallback.classification)
        let value = failure.classification
        return Failure(classification: uncertain ? .init(domain: value.domain, code: value.code, phase: value.phase,
            retry: .afterReconciliation, effectCertainty: .unknown, recoveryAction: .reconcileEffect) : value,
            operationID: request.identity.operationID, attemptID: request.identity.attemptID,
            scope: request.selection.scope, backendCode: failure.backendCode)
    }
}

/// Catalog selection is frozen by M09 directly in M11's exact destination scope.
/// Source refresh/removal is revalidated by the injected owner fence at each stage.
public actor SourceBasedInstallation {
    public struct Request: Sendable, CustomDebugStringConvertible {
        public let release: ReleaseDescriptor
        public let target: TargetCompatibility
        public let selection: SelectionContext
        public let operation: OperationPlan
        public let journal: OperationSnapshot
        public init(release: ReleaseDescriptor, target: TargetCompatibility, selection: SelectionContext,
                    operation: OperationPlan, journal: OperationSnapshot) throws {
            guard case .installed = selection.scope.appID,
                  selection.scope == target.acquisitionScope, selection.generations == target.context.generations,
                  selection.deadline == target.context.deadline,
                  selection.selectedApplications == [.catalog(key: target.sourceApplication, releaseID: release.id)],
                  operation.context.scope == selection.scope, operation.kind == .install,
                  operation.operationID == target.context.operation.operationID,
                  operation.parentOperationID == target.context.operation.parentOperationID,
                  operation.requestID == target.context.operation.requestID else { throw installFailure(.staleGeneration, operation) }
            self.release = release
            self.target = target
            self.selection = selection
            guard journal.plan == operation, journal.attemptID == target.context.operation.attemptID,
                  journal.state == .running, journal.executionMode == .normal,
                  journal.effects.isEmpty, !journal.cancellationRequested else {
                throw installFailure(.staleGeneration, operation)
            }
            self.operation = operation
            self.journal = journal
        }
        public var debugDescription: String { "SourceBasedInstallation.Request(<redacted>)" }
    }

    private let select: SourceReleaseSelection.Select
    private let current: @Sendable (Request) async throws -> Void
    private let pipeline: FullInstallation
    private let clock: any MonotonicClock
    private var consumed = false
    public init(select: @escaping SourceReleaseSelection.Select,
                current: @escaping @Sendable (Request) async throws -> Void,
                pipeline: FullInstallation, clock: any MonotonicClock) {
        self.select = select
        self.current = current
        self.pipeline = pipeline
        self.clock = clock
    }

    public func execute(_ request: Request) async throws -> FullInstallation.Result {
        guard !consumed else { throw installFailure(.unavailable, request.operation) }
        consumed = true
        try request.target.validate(at: clock.now())
        try await check(request)
        try request.target.validate(at: clock.now())
        let expected = try request.release.select(for: request.target, at: clock.now())
        let frozen: AcquisitionSpec
        do { frozen = try await select(request.release.id, request.target) }
        catch {
            let failure = Failure.normalized(error, as: installFailure(.unknownOutcome, request.operation, uncertain: true).classification)
            throw Failure(classification: failure.classification, operationID: request.operation.operationID,
                attemptID: request.target.context.operation.attemptID, scope: request.selection.scope, backendCode: failure.backendCode)
        }
        try await check(request)
        try request.target.validate(at: clock.now())
        guard frozen == expected else { throw installFailure(.integrityFailure, request.operation, uncertain: true) }
        let input = try FullInstallation.Request(command: .install, selection: request.selection, operation: request.operation,
            attempt: request.target.context.operation.attemptID, acquisition: frozen, journal: request.journal,
            originalBundleID: request.target.sourceApplication.originalBundleID)
        return try await pipeline.execute(input)
    }

    private func check(_ request: Request) async throws {
        if Task.isCancelled { throw installFailure(.cancelled, request.operation) }
        do { try await current(request) }
        catch {
            let failure = Failure.normalized(error, as: installFailure(.backendFailure, request.operation).classification)
            throw Failure(classification: failure.classification, operationID: request.operation.operationID,
                attemptID: request.target.context.operation.attemptID, scope: request.selection.scope, backendCode: failure.backendCode)
        }
        if Task.isCancelled { throw installFailure(.cancelled, request.operation) }
    }
}

private func installFailure(_ code: FailureCode, _ operation: OperationPlan, uncertain: Bool = false) -> Failure {
    Failure(classification: .init(domain: code == .cancelled || code == .deadlineExceeded ? .cancellation : .application,
        code: code, phase: .acquiring, retry: uncertain ? .afterReconciliation : .never,
        effectCertainty: uncertain ? .unknown : .unavailable, recoveryAction: uncertain ? .reconcileEffect : .none),
        operationID: operation.operationID, scope: operation.context.scope)
}
