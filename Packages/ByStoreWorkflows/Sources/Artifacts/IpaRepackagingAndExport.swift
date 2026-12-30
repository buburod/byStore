import ByStoreDomain

/// Coordinates the M08 packaging and handoff decisions. The writer owns only its private
/// candidate. M17 remains responsible for promotion, recovery holds and protected storage.
public actor IpaRepackagingAndExport {
    public enum ZIPWidth: Sendable {
        case zip32
        case zip64Allowed

        fileprivate func admits(bytes: UInt64, entries: UInt64, usesZIP64: Bool) -> Bool {
            self == .zip64Allowed || (!usesZIP64 && bytes < UInt64(UInt32.max) && entries < UInt64(UInt16.max))
        }
    }

    public enum Transfer: Sendable {
        case ipa(ArtifactLease)
        case applicationDirectory(ArtifactLease)
    }

    public struct Prepared: Sendable, CustomDebugStringConvertible {
        public let transfer: Transfer
        public let exportableIPA: ArtifactLease?
        fileprivate let context: FrozenContext

        public var debugDescription: String { "IpaRepackagingAndExport.Prepared(<redacted>)" }
    }

    public struct Readback: Sendable {
        public let report: VerificationReport
        public let entryCount: UInt64
        public let usesZIP64: Bool

        public init(report: VerificationReport, entryCount: UInt64, usesZIP64: Bool) {
            self.report = report
            self.entryCount = entryCount
            self.usesZIP64 = usesZIP64
        }
    }

    public struct Writer: Sendable {
        fileprivate let close: @Sendable () async throws -> ArtifactLease
        fileprivate let reopenAndVerify: @Sendable (ArtifactLease) async throws -> Readback
        fileprivate let promote: @Sendable (ArtifactLease) async throws -> ArtifactLease
        fileprivate let discard: @Sendable () async -> Void

        /// The owner must report close or flush errors before returning a lease. Reopen
        /// reads the closed file independently through the selected archive verifier.
        /// Discard retires only an unpublished candidate, or retains it for reconciliation.
        public init(close: @escaping @Sendable () async throws -> ArtifactLease,
                    reopenAndVerify: @escaping @Sendable (ArtifactLease) async throws -> Readback,
                    promote: @escaping @Sendable (ArtifactLease) async throws -> ArtifactLease,
                    discard: @escaping @Sendable () async -> Void) {
            self.close = close
            self.reopenAndVerify = reopenAndVerify
            self.promote = promote
            self.discard = discard
        }
    }

    public typealias CurrentContext = LocalSigningAndNestedCode.CurrentContext
    public typealias OpenWriter = @Sendable (ArtifactLease, ZIPWidth, ArchivePolicy) async throws -> Writer
    /// The effect owner journals this exact recipient and lease before dispatch and must
    /// reconcile an unresolved effect before permitting another attempt.
    public typealias Handoff = @Sendable (ArtifactLease, ArtifactExportPolicy, EffectID) async throws -> EffectReceipt

    private let clock: any MonotonicClock
    private let current: CurrentContext
    private let openWriter: OpenWriter
    private let handoff: Handoff
    private var running = false

    public init(clock: any MonotonicClock, current: @escaping CurrentContext,
                openWriter: @escaping OpenWriter, handoff: @escaping Handoff) {
        self.clock = clock
        self.current = current
        self.openWriter = openWriter
        self.handoff = handoff
    }

    public func prepare(_ signed: SigningArtifact, input: ArtifactLease, plan: SigningPlan,
                        configuration: M08FrozenJobConfiguration, width: ZIPWidth,
                        archive: ArchivePolicy, verification: VerificationPolicy) async throws -> Prepared {
        let context = plan.context
        guard configuration.scope.identity.installationID == context.scope.installationID,
              configuration.revision == context.configurationRevision,
              signed.artifact == input.artifact, signed.operation == plan.operation,
              signed.parentArtifactID == plan.sourceArtifactID, signed.inputManifestID == plan.manifestID,
              signed.signingPlanDigest == plan.artifactPlanDigest,
              signed.certificateID == plan.identitySelection.signingKey.certificateID,
              signed.profileBindings == plan.profileBindings else {
            throw failure(.staleGeneration, operation: input.operation, context: context)
        }
        guard let report = signed.verificationReport, verified(report, for: input.artifact, under: verification) else {
            throw failure(.integrityFailure, operation: input.operation, context: context)
        }
        guard !running else { throw failure(.unavailable, operation: input.operation, context: context) }
        running = true
        defer { running = false }

        try await requireCurrent(input, operation: plan.operation, context: context)
        let preferIPA = configuration.configuration.preferResignedIPA
        let allowExport = configuration.configuration.isExportResignedAppEnabled
        if !preferIPA && !allowExport {
            return Prepared(transfer: .applicationDirectory(input), exportableIPA: nil, context: context)
        }

        let writer: Writer
        do {
            writer = try await openWriter(input, width, archive)
        } catch {
            throw normalized(error, operation: input.operation, context: context)
        }

        var promotionStarted = false
        do {
            try await requireCurrent(input, operation: plan.operation, context: context)
            let candidate = try await writer.close()
            try await requireCurrent(input, operation: plan.operation, context: context)
            try validateCandidate(candidate, input: input, context: context)
            guard candidate.artifact.byteCount <= archive.compressedInputBytes else {
                throw failure(.invalidInput, operation: input.operation, context: context)
            }
            let readback = try await writer.reopenAndVerify(candidate)
            try await requireCurrent(input, operation: plan.operation, context: context)
            try validateCandidate(candidate, input: input, context: context)
            guard (1...archive.entryCount).contains(readback.entryCount),
                  width.admits(bytes: candidate.artifact.byteCount, entries: readback.entryCount, usesZIP64: readback.usesZIP64) else {
                throw failure(.invalidInput, operation: input.operation, context: context)
            }
            guard verified(readback.report, for: candidate.artifact, under: verification) else {
                throw failure(.integrityFailure, operation: input.operation, context: context)
            }
            promotionStarted = true
            let promoted = try await writer.promote(candidate)
            try await requireCurrent(input, operation: plan.operation, context: context)
            try validateCandidate(promoted, input: input, context: context)
            guard promoted.artifact == candidate.artifact else {
                throw failure(.integrityFailure, operation: input.operation, context: context)
            }
            return Prepared(transfer: preferIPA ? .ipa(promoted) : .applicationDirectory(input),
                            exportableIPA: allowExport ? promoted : nil, context: context)
        } catch {
            if promotionStarted {
                throw failure(.unknownOutcome, operation: input.operation, context: context)
            }
            await Task.detached { await writer.discard() }.value
            throw normalized(error, operation: input.operation, context: context)
        }
    }

    public func export(_ prepared: Prepared, policy: ArtifactExportPolicy, effect: EffectID) async throws -> EffectReceipt {
        guard let input = prepared.exportableIPA, policy.format == .ipa else {
            let origin: ArtifactLease
            switch prepared.transfer {
            case .ipa(let lease), .applicationDirectory(let lease): origin = lease
            }
            throw failure(.userRejected, operation: origin.operation, context: prepared.context, phase: .transferring)
        }
        let context = prepared.context
        guard !running else { throw failure(.unavailable, operation: input.operation, context: context, phase: .transferring) }
        running = true
        defer { running = false }

        try policy.validate(at: clock.now())
        try await requireCurrent(input, operation: input.operation, context: context)
        try policy.validate(at: clock.now())
        do {
            let receipt = try await handoff(input, policy, effect)
            try await requireCurrent(input, operation: input.operation, context: context)
            try policy.validate(at: clock.now())
            guard receipt.confirmsArtifactHandoff(input, effect: effect, digest: input.artifact.id.digest.digest) else {
                throw failure(.unknownOutcome, operation: input.operation, context: context, phase: .transferring)
            }
            return receipt
        } catch {
            throw failure(.unknownOutcome, operation: input.operation, context: context, phase: .transferring)
        }
    }

    private func verified(_ report: VerificationReport, for artifact: ArtifactRef, under policy: VerificationPolicy) -> Bool {
        report.artifactID == artifact.id && report.manifestID == artifact.manifestID
            && report.policyRevision == policy.revision && report.requiredDimensions == policy.requiredDimensions
            && report.satisfiesPolicy && !report.hasFailure
    }

    private func validateCandidate(_ candidate: ArtifactLease, input: ArtifactLease, context: FrozenContext) throws {
        try candidate.validate(operation: input.operation, scope: input.scope, generations: input.generations, at: clock.now())
        guard candidate.artifact.manifestID != nil, candidate.artifact.storageReferenceID != input.artifact.storageReferenceID,
              candidate.deadline.instant <= input.deadline.instant else {
            throw failure(.integrityFailure, operation: input.operation, context: context)
        }
    }

    private func requireCurrent(_ input: ArtifactLease, operation: OperationIdentity, context: FrozenContext) async throws {
        try input.validate(operation: operation, scope: context.scope, generations: context.generations, at: clock.now())
        let observed: FrozenContext
        do {
            observed = try await current(operation)
        } catch {
            throw normalized(error, operation: operation, context: context)
        }
        try input.validate(operation: operation, scope: context.scope, generations: context.generations, at: clock.now())
        guard observed == context else { throw failure(.staleGeneration, operation: operation, context: context) }
    }

    private func normalized(_ error: any Error, operation: OperationIdentity, context: FrozenContext) -> Failure {
        if let failure = error as? Failure { return failure }
        return failure(error is CancellationError ? .cancelled : .persistenceFailure, operation: operation, context: context)
    }

    private func failure(_ code: FailureCode, operation: OperationIdentity, context: FrozenContext,
                         phase: FailurePhase = .packaged) -> Failure {
        let uncertain = code == .unknownOutcome
        let domain: FailureDomain = code == .cancelled ? .cancellation : code == .userRejected ? .authorization : .artifact
        return Failure(classification: .init(domain: domain, code: code, phase: phase,
            retry: uncertain ? .afterReconciliation : .never,
            effectCertainty: uncertain ? .unknown : code == .cancelled ? .cancelled : .unavailable,
            recoveryAction: uncertain ? .reconcileEffect : .none),
            operationID: operation.operationID, attemptID: operation.attemptID, scope: context.scope)
    }
}

extension EffectReceipt {
    func confirmsArtifactHandoff(_ input: ArtifactLease, effect: EffectID, digest: SHA256Digest) -> Bool {
        effectID == effect && operationID == input.operation.operationID && scope == input.scope
            && generations == input.generations && subjectIDs == [.artifact(input.artifact.id)]
            && certainty == .confirmed && evidence.actualDigest == digest
            && (evidence.level == .independentlyObserved || evidence.level == .cryptographicallyVerified)
    }
}
