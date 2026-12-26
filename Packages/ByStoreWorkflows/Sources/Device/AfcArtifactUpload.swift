import ByStoreDomain
import struct CryptoKit.SHA256
import Foundation

/// M10 stages one immutable M08 artifact. The operation owner supplies the existing P18
/// journal writer. A verified stage is an input to a later installation operation.
public struct AfcArtifactUpload: Sendable {
    private static let chunkBytes = 1_048_576

    public enum Entry: Hashable, Sendable, CustomDebugStringConvertible {
        case directory(DeviceRelativePath)
        case file(DeviceRelativePath, byteCount: UInt64, digest: SHA256Digest)

        public var path: DeviceRelativePath {
            switch self {
            case .directory(let path), .file(let path, _, _): path
            }
        }

        public var debugDescription: String { "AfcArtifactUpload.Entry(<redacted>)" }
    }

    public enum Layout: Hashable, Sendable {
        case ipa
        case applicationBundle([Entry])
    }

    /// The M08 owner retains this lease until the transfer has drained.
    public struct Source: Hashable, Sendable, CustomDebugStringConvertible {
        public let lease: ArtifactLease
        public let layout: Layout

        public init(lease: ArtifactLease, layout: Layout) {
            self.lease = lease
            self.layout = layout
        }

        public var debugDescription: String { "AfcArtifactUpload.Source(<redacted>)" }
    }

    /// The transport uses PublicStaging/<stagingName> exclusively. The leaf is generated
    /// from the frozen operation and attempt, and an existing stage must be reconciled.
    public struct Transfer: Sendable, CustomDebugStringConvertible {
        public let context: DeviceRequestContext
        public let source: Source
        public let deviceLease: DeviceLease
        public let stagingName: DeviceStagingName
        public let command: DeviceCommand
        public let effect: EffectIntent

        fileprivate init(context: DeviceRequestContext, source: Source, deviceLease: DeviceLease,
                         stagingName: DeviceStagingName, command: DeviceCommand, effect: EffectIntent) {
            self.context = context
            self.source = source
            self.deviceLease = deviceLease
            self.stagingName = stagingName
            self.command = command
            self.effect = effect
        }

        public var debugDescription: String { "AfcArtifactUpload.Transfer(<redacted>)" }
    }

    public struct Readback: Sendable, CustomDebugStringConvertible {
        public let operation: OperationIdentity
        public let stagingName: DeviceStagingName
        public let byteCount: UInt64
        public let layout: Layout
        public let observation: Observation

        public init(operation: OperationIdentity, stagingName: DeviceStagingName, byteCount: UInt64,
                    layout: Layout, observation: Observation) {
            self.operation = operation
            self.stagingName = stagingName
            self.byteCount = byteCount
            self.layout = layout
            self.observation = observation
        }

        public var debugDescription: String { "AfcArtifactUpload.Readback(<redacted>)" }
    }

    public enum Outcome: Sendable, CustomDebugStringConvertible {
        case staged(Transfer, DeviceObservation)
        case reconciliationRequired(Transfer, acknowledgedBytes: UInt64, readback: DeviceObservation?,
                                    primary: Failure, cleanup: Failure?)

        public var debugDescription: String { "AfcArtifactUpload.Outcome(<redacted>)" }
    }

    /// M08 resolves each range within the same retained immutable artifact. A nil path is the IPA stream.
    public typealias Read = @Sendable (ArtifactLease, DeviceRelativePath?, UInt64, Int) async throws -> Data
    /// Revalidate the authoritative M08 read lease and M10 selected service and peer before I/O.
    public typealias ValidateAuthority = @Sendable (Transfer) async throws -> Void
    /// Apply an existing M11 journal CAS event. The returned state is the committed state.
    public typealias ApplyEvent = @Sendable (OperationEvent) async throws -> OperationSnapshot

    private let clock: any MonotonicClock
    private let read: Read
    private let validateAuthority: ValidateAuthority
    private let transport: any AfcUploadTransport
    private let apply: ApplyEvent

    public init(clock: any MonotonicClock, read: @escaping Read, validateAuthority: @escaping ValidateAuthority,
                transport: any AfcUploadTransport, apply: @escaping ApplyEvent) {
        self.clock = clock
        self.read = read
        self.validateAuthority = validateAuthority
        self.transport = transport
        self.apply = apply
    }

    public func upload(ipa: Source?, bundle: Source?, configuration: M08FrozenJobConfiguration,
                       context: DeviceRequestContext, deviceLease: DeviceLease,
                       effect: EffectIntent, journal: OperationSnapshot) async throws -> Outcome {
        let transfer = try makeTransfer(ipa: ipa, bundle: bundle, configuration: configuration,
                                        context: context, deviceLease: deviceLease, effect: effect, journal: journal)
        try await checkAuthority(transfer)
        let attempt = context.operation.attemptID
        let admitted: OperationSnapshot
        do {
            admitted = try await apply(event(.effectSubmitted(effectID: effect.effectID, attemptID: attempt,
                                                                at: clock.now()), to: journal))
        } catch {
            let primary = bound(error, context, fallback: .persistenceFailure, phase: .committing)
            if primary.effectCertainty == .unknown || primary.effectCertainty == .partial {
                return .reconciliationRequired(transfer, acknowledgedBytes: 0, readback: nil, primary: primary, cleanup: nil)
            }
            throw primary
        }

        var bytesWritten: UInt64 = 0
        var attemptedOpen = false
        var drained = false
        var verified: DeviceObservation?
        do {
            try validate(admitted, after: journal, effect: effect, status: .submitted, context: context)
            guard admitted.state == .running, !admitted.cancellationRequested else {
                throw failure(.cancelled, context, phase: .transferring)
            }
            try await checkAuthority(transfer)
            attemptedOpen = true
            try await transport.openStage(transfer)
            switch transfer.source.layout {
            case .ipa:
                try await send(transfer, path: nil, count: transfer.source.lease.artifact.byteCount,
                               digest: transfer.source.lease.artifact.id.digest.digest, written: &bytesWritten)
            case .applicationBundle(let entries):
                for entry in entries {
                    try await checkAuthority(transfer)
                    try await transport.create(entry, in: transfer)
                    if case .file(let path, let count, let digest) = entry {
                        try await send(transfer, path: path, count: count, digest: digest, written: &bytesWritten)
                    }
                }
            }

            try await checkAuthority(transfer)
            let readback = try await transport.finishAndReadBack(transfer)
            try await checkAuthority(transfer)
            verified = try verify(readback, for: transfer)
            drained = true
            do {
                try await transport.drain(transfer)
            } catch {
                throw bound(error, context, fallback: .backendFailure, phase: .cleaning)
            }
            try await checkAuthority(transfer)

            let observation = readback.observation
            let observed: OperationSnapshot
            do {
                observed = try await apply(event(.effectObserved(observation, attemptID: attempt), to: admitted))
            } catch {
                throw bound(error, context, fallback: .persistenceFailure, phase: .committing)
            }
            try validate(observed, after: admitted, effect: effect, status: .observed, context: context)
            guard let savedEffect = observed.effects.first(where: { $0.intent == effect }),
                  savedEffect.observation == observation, savedEffect.certainty == .confirmed, let verified else {
                throw failure(.integrityFailure, context, phase: .committing)
            }
            try check(transfer)
            return .staged(transfer, verified)
        } catch {
            let primary = bound(error, context, fallback: .transportFailure, phase: .transferring)
            var cleanup: Failure?
            if attemptedOpen && !drained {
                do { try await transport.drain(transfer) }
                catch { cleanup = bound(error, context, fallback: .backendFailure, phase: .cleaning) }
            }
            return .reconciliationRequired(transfer, acknowledgedBytes: bytesWritten, readback: verified,
                                           primary: primary, cleanup: cleanup)
        }
    }

    private func makeTransfer(ipa: Source?, bundle: Source?, configuration: M08FrozenJobConfiguration,
                              context: DeviceRequestContext, deviceLease: DeviceLease,
                              effect: EffectIntent, journal: OperationSnapshot) throws -> Transfer {
        let operation = context.operation
        guard configuration.scope.identity.installationID == context.scope.installationID,
              configuration.revision == journal.plan.context.configurationRevision,
              journal.operationID == operation.operationID, journal.attemptID == operation.attemptID,
              journal.plan.parentOperationID == operation.parentOperationID,
              journal.plan.requestID == operation.requestID,
              journal.scope == context.scope, journal.generations == context.generations,
              journal.plan.version == effect.planVersion, effect.deadline.instant <= journal.plan.deadline.instant,
              effect.deadline.instant <= context.deadline.instant,
              journal.state == .running, journal.executionMode == .normal, !journal.cancellationRequested,
              !journal.hasUnresolvedEffects,
              journal.effects.contains(where: { $0.intent == effect && $0.status == .intended }),
              deviceLease.operation == operation, let target = context.scope.deviceID else {
            throw failure(.staleGeneration, context, phase: .validating)
        }
        // Normal profile renewal cannot route into signing, packaging or AFC.
        guard [.install, .reinstall, .update, .selfUpdate, .fullResign, .activate, .restore].contains(journal.plan.kind) else {
            throw failure(.invalidInput, context, phase: .validating)
        }

        let source: Source
        let suffix: String
        if configuration.configuration.preferResignedIPA, let ipa {
            guard ipa.layout == .ipa else { throw failure(.invalidInput, context, phase: .validating) }
            (source, suffix) = (ipa, ".ipa")
        } else {
            guard let bundle, case .applicationBundle(let entries) = bundle.layout else {
                throw failure(.invalidInput, context, phase: .validating)
            }
            try bundle.lease.validate(operation: operation, scope: context.scope, generations: context.generations, at: clock.now())
            let sorted = try validateBundle(entries, artifact: bundle.lease.artifact, context: context)
            (source, suffix) = (Source(lease: bundle.lease, layout: .applicationBundle(sorted)), ".app")
        }
        let name = try DeviceStagingName(operation.operationID.rawValue.uuidString + "-" +
                                         operation.attemptID.rawValue.uuidString + suffix)
        let command = DeviceCommand.transferArtifact(target: target, artifact: source.lease.artifact.id,
                                                      remoteStagingName: name, expectedByteCount: source.lease.artifact.byteCount)
        return Transfer(context: context, source: source, deviceLease: deviceLease, stagingName: name,
                        command: command, effect: effect)
    }

    private func validateBundle(_ entries: [Entry], artifact: ArtifactRef, context: DeviceRequestContext) throws -> [Entry] {
        let invalid = failure(.invalidInput, context, phase: .validating)
        guard artifact.manifestID != nil, !entries.isEmpty,
              UInt64(entries.count) <= ArchivePolicy.maximumEntries else { throw invalid }
        var directories: Set<String> = []
        var paths: Set<String> = []
        var total: UInt64 = 0
        let sorted = entries.sorted { $0.path.value < $1.path.value }
        for entry in sorted {
            let path = entry.path.value
            let folded = path.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            guard UInt64(path.split(separator: "/").count) <= ArchivePolicy.maximumPathDepth,
                  paths.insert(folded).inserted else { throw invalid }
            if let slash = path.lastIndex(of: "/"), !directories.contains(String(path[..<slash])) { throw invalid }
            switch entry {
            case .directory:
                directories.insert(path)
            case .file(_, let byteCount, _):
                let (next, overflow) = total.addingReportingOverflow(byteCount)
                guard !overflow, byteCount <= ArchivePolicy.maximumEntryExpandedBytes,
                      next <= artifact.byteCount else { throw invalid }
                total = next
            }
        }
        guard total == artifact.byteCount else { throw invalid }
        return sorted
    }

    private func send(_ transfer: Transfer, path: DeviceRelativePath?, count: UInt64,
                      digest: SHA256Digest, written: inout UInt64) async throws {
        var offset: UInt64 = 0
        var hash = SHA256()
        while offset < count {
            try await checkAuthority(transfer)
            let length = Int(min(count - offset, UInt64(Self.chunkBytes)))
            let bytes: Data
            do {
                bytes = try await read(transfer.source.lease, path, offset, length)
            } catch {
                throw bound(error, transfer.context, fallback: .persistenceFailure, phase: .acquiring)
            }
            guard bytes.count == length else { throw failure(.integrityFailure, transfer.context, phase: .acquiring) }
            hash.update(data: bytes)
            try await checkAuthority(transfer)
            let accepted = try await transport.write(bytes, path: path, offset: offset, in: transfer)
            guard accepted <= UInt64(length) else { throw failure(.integrityFailure, transfer.context, phase: .transferring) }
            written += accepted
            guard accepted == UInt64(length) else { throw failure(.partialEffect, transfer.context, phase: .transferring) }
            offset += accepted
        }
        guard Data(hash.finalize()) == digest.bytes else { throw failure(.integrityFailure, transfer.context, phase: .transferring) }
    }

    private func verify(_ readback: Readback, for transfer: Transfer) throws -> DeviceObservation {
        let effect = transfer.effect
        let observation = readback.observation
        let digest = transfer.source.lease.artifact.id.digest.digest
        guard readback.operation == transfer.context.operation, readback.stagingName == transfer.stagingName,
              observation.operationID == effect.operationID, observation.effectID == effect.effectID,
              observation.scope == effect.scope, observation.generations == effect.generations,
              observation.serviceGeneration == transfer.deviceLease.serviceGeneration,
              observation.subjectIDs == effect.subjectIDs else {
            throw failure(.staleGeneration, transfer.context, phase: .observing)
        }
        guard readback.byteCount == transfer.source.lease.artifact.byteCount,
              matchesReadbackLayout(readback.layout, expected: transfer.source.layout),
              observation.evidence.level == .independentlyObserved || observation.evidence.level == .cryptographicallyVerified,
              observation.evidence.expectedDigest == digest, observation.evidence.actualDigest == digest else {
            throw failure(.integrityFailure, transfer.context, phase: .observing)
        }
        let receipt = EffectReceipt(operationID: effect.operationID, effectID: effect.effectID, scope: effect.scope,
                                    generations: effect.generations, serviceGeneration: observation.serviceGeneration,
                                    subjectIDs: effect.subjectIDs, recordedAt: observation.observedAt, certainty: .confirmed,
                                    evidence: observation.evidence)
        return try DeviceObservation(result: .effect(receipt), observedSubjects: effect.subjectIDs,
                                     backendCode: observation.evidence.backendCode, evidence: .readBackVerified)
    }

    private func matchesReadbackLayout(_ actual: Layout, expected: Layout) -> Bool {
        switch (actual, expected) {
        case (.ipa, .ipa):
            return true
        case (.applicationBundle(let actual), .applicationBundle(let expected)):
            return actual.count == expected.count && actual.sorted { $0.path.value < $1.path.value } == expected
        default:
            return false
        }
    }

    private func checkAuthority(_ transfer: Transfer) async throws {
        try check(transfer)
        do {
            try await validateAuthority(transfer)
        } catch {
            throw bound(error, transfer.context, fallback: .unavailable, phase: .validating)
        }
        try check(transfer)
    }

    private func check(_ transfer: Transfer) throws {
        let context = transfer.context
        let now = clock.now()
        try context.validate(currentScope: context.scope, currentGenerations: context.generations,
                             at: now, expectedDevice: transfer.command.target)
        guard !transfer.effect.deadline.isExpired(at: now) else { throw failure(.deadlineExceeded, context, phase: .validating) }
        try transfer.source.lease.validate(operation: context.operation, scope: context.scope, generations: context.generations, at: now)
        try transfer.command.validate(lease: transfer.deviceLease, effect: transfer.effect, currentScope: context.scope,
                                      currentGenerations: context.generations, at: now)
    }

    private func event(_ payload: OperationEventPayload, to snapshot: OperationSnapshot) -> OperationEvent {
        OperationEvent(operationID: snapshot.operationID, attemptID: snapshot.attemptID,
                       expectedRevision: snapshot.revision, payload: payload)
    }

    private func validate(_ result: OperationSnapshot, after prior: OperationSnapshot, effect: EffectIntent,
                          status: OperationEffectStatus, context: DeviceRequestContext) throws {
        guard result.plan == prior.plan, result.attemptID == prior.attemptID,
              result.revision == (try prior.revision.successor()),
              result.effects.contains(where: { $0.intent == effect && $0.status == status }) else {
            throw failure(.staleGeneration, context, phase: .committing)
        }
    }

    private func bound(_ error: any Error, _ context: DeviceRequestContext, fallback: FailureCode, phase: FailurePhase) -> Failure {
        guard let value = error as? Failure else {
            return failure(error is CancellationError ? .cancelled : fallback, context, phase: phase)
        }
        guard value.operationID.map({ $0 == context.operation.operationID }) ?? true,
              value.attemptID.map({ $0 == context.operation.attemptID }) ?? true,
              value.scope.map({ $0 == context.scope }) ?? true else {
            return failure(.staleGeneration, context, phase: phase)
        }
        return Failure(classification: value.classification, operationID: context.operation.operationID,
                       attemptID: context.operation.attemptID, scope: context.scope, backendCode: value.backendCode)
    }

    private func failure(_ code: FailureCode, _ context: DeviceRequestContext, phase: FailurePhase) -> Failure {
        let certainty: EffectCertainty = code == .partialEffect ? .partial : code == .cancelled ? .cancelled : .unavailable
        let domain: FailureDomain = switch code {
        case .cancelled, .deadlineExceeded: .cancellation
        case .integrityFailure: .security
        case .persistenceFailure: .persistence
        default: .device
        }
        return Failure(classification: .init(domain: domain, code: code, phase: phase, retry: .never,
                                             effectCertainty: certainty, recoveryAction: .none),
                       operationID: context.operation.operationID, attemptID: context.operation.attemptID, scope: context.scope)
    }
}

/// M10 implements this seam on its selected, serialized AFC service. The owner confines the
/// generated path, opens a new stage exclusively, and verifies complete contents independently.
/// Each native call admits only the original authenticated service generation on its serial lane.
/// drain releases transfer borrowers while the owner retains the original device lease and staged data.
public protocol AfcUploadTransport: Sendable {
    func openStage(_ transfer: AfcArtifactUpload.Transfer) async throws
    func create(_ entry: AfcArtifactUpload.Entry, in transfer: AfcArtifactUpload.Transfer) async throws
    func write(_ bytes: Data, path: DeviceRelativePath?, offset: UInt64, in transfer: AfcArtifactUpload.Transfer) async throws -> UInt64
    func finishAndReadBack(_ transfer: AfcArtifactUpload.Transfer) async throws -> AfcArtifactUpload.Readback
    func drain(_ transfer: AfcArtifactUpload.Transfer) async throws
}
