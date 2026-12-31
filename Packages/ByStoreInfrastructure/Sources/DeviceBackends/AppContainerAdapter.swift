import ByStoreDomain
import struct CryptoKit.SHA256
import Foundation

enum AppContainerRoot: Sendable {
    case container
    case documents
}

/// An M10 registration for one authorized file in a vended bundle root.
struct AppContainerBinding: Equatable, Sendable, CustomDebugStringConvertible {
    let request: CapabilityRequest
    let lease: DeviceLease
    let native: NativeOwnerContext
    let application: InstalledApplicationKey
    let root: AppContainerRoot
    let path: DeviceRelativePath

    init(
        request: CapabilityRequest, lease: DeviceLease, native: NativeOwnerContext,
        application: InstalledApplicationKey, root: AppContainerRoot, path: DeviceRelativePath
    ) throws {
        let expectedService = switch request.key.protocolKind {
        case .lockdown: "com.apple.mobile.house_arrest"
        case .remotePairing: "com.apple.mobile.house_arrest.shim.remote"
        }
        let context = request.context
        guard request.capability == .appContainerRead || request.capability == .appContainerWrite,
              request.key.service.rawValue == expectedService,
              lease.serviceGeneration.serviceID == request.key.service,
              lease.capability == request.capability, lease.operation == context.operation,
              lease.scope == context.scope, lease.generations == context.generations,
              lease.target == request.target, lease.target == context.scope.deviceID,
              lease.target == native.deviceID, lease.target == application.deviceID,
              context.scope.appID.map({ $0 == .installed(application) }) ?? true,
              lease.expiresAt <= context.deadline.instant,
              native.generations == lease.generations, native.serviceGeneration == lease.serviceGeneration,
              let session = native.session, session.scope == lease.scope,
              session.backendArtifact == request.key.artifactDigest, session.route == request.key.route else {
            throw AppContainerFailure.make(.invalidInput, context)
        }
        self.request = request
        self.lease = lease
        self.native = native
        self.application = application
        self.root = root
        self.path = path
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.request == rhs.request && lhs.lease == rhs.lease && lhs.native == rhs.native
            && lhs.root == rhs.root && lhs.matches(rhs.application, rhs.path)
    }

    func matches(_ application: InstalledApplicationKey, _ path: DeviceRelativePath) -> Bool {
        self.application == application && self.path.value.utf8.elementsEqual(path.value.utf8)
    }

    var debugDescription: String { "AppContainerBinding(<redacted>)" }
}

enum AppContainerCommit: Sendable {
    case priorStateChanged
    case acknowledged
}

/// Only a confined, regular-file service can register this channel. Open and replacement
/// must enforce confinement on the service side, including intermediate components, without
/// following links or reopening a previously checked name. A staged replacement is private
/// to the lease until atomic comparison and promotion. Closing discards unpublished staging.
/// AFC path-based open/rename alone cannot supply this contract.
protocol ConfinedAppContainerChannel: Sendable {
    var binding: AppContainerBinding { get }
    func openRegularFile() throws(Failure) -> UInt64
    func read(maximumCount: Int) throws(Failure) -> Data
    func beginStagedReplacement() throws(Failure)
    func write(_ chunk: Data) throws(Failure) -> Int
    func compareAndPromote(
        prior: DeviceExpectedPriorState, byteCount: UInt64, digest: SHA256Digest
    ) throws(Failure) -> AppContainerCommit
}

struct AppContainerWriteRequest: Sendable, CustomDebugStringConvertible {
    let binding: AppContainerBinding
    let command: DeviceCommand
    let effect: EffectIntent

    var debugDescription: String { "AppContainerWriteRequest(<redacted>)" }
}

struct AppContainerWriteInput: Sendable, CustomDebugStringConvertible {
    enum Purpose: Sendable {
        case restore
        case maintenance

        var owner: ProtectedValueOwner {
            switch self {
            case .restore: .backup
            case .maintenance: .diagnostics
            }
        }
    }

    let purpose: Purpose
    let lease: ProtectedFileReadLease
    let authorization: FileScope
    // The protected owner resolves and verifies this exact leased source before lending bytes.
    let read: @Sendable (UInt64, Int) async throws -> Data

    var debugDescription: String { "AppContainerWriteInput(<redacted>)" }
}

/// The restore or maintenance owner claims its decision for the exact request. It rechecks
/// that decision and protected input synchronously on the device lane at the promotion boundary.
struct AppContainerWriteAuthority: Sendable {
    let claim: @Sendable (AppContainerWriteRequest) async throws -> AppContainerWriteInput
    let revalidate: @Sendable (AppContainerWriteRequest, AppContainerWriteInput) throws(Failure) -> Void
}

/// One scoped file operation on M10's selected service lane. Domain callers still use
/// DeviceConnectivityPort; no path, device handle, or protected input bytes are exported.
actor AppContainerAdapter<Channel: ConfinedAppContainerChannel> {
    private enum Promotion: Sendable {
        case denied(Failure)
        case returned(AppContainerCommit)
        case lost(Failure)
    }

    static var chunkBytes: Int { 64 * 1_024 }

    private let binding: AppContainerBinding
    private let channel: NativeHandleOwner<Channel>?
    private let current: @Sendable () async throws -> AppContainerBinding
    private let writeAuthority: AppContainerWriteAuthority?
    private let clock: any MonotonicClock
    private let recordedAt: @Sendable () -> Date

    private var used = false
    private var revoked = false
    private(set) var cleanup: NativeCloseReceipt?

    init(
        binding: AppContainerBinding, channel: NativeHandleOwner<Channel>?,
        current: @escaping @Sendable () async throws -> AppContainerBinding,
        writeAuthority: AppContainerWriteAuthority? = nil,
        clock: any MonotonicClock, recordedAt: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.binding = binding
        self.channel = channel
        self.current = current
        self.writeAuthority = writeAuthority
        self.clock = clock
        self.recordedAt = recordedAt
    }

    func observe(_ query: DeviceQuery, lease: DeviceLease) async throws -> DeviceObservation {
        guard case .applicationContainerRead(let application, let path) = query,
              binding.matches(application, path) else {
            throw failure(.invalidInput, .validating)
        }
        let channel = try admit(lease, capability: .appContainerRead)
        let deadline = MonotonicDeadline(instant: lease.expiresAt)
        let bytes: UInt64
        let digest: SHA256Digest
        do {
            (bytes, digest) = try await digestFile(on: channel, deadline: deadline)
        } catch {
            _ = await release(channel)
            throw scoped(error, phase: .observing)
        }
        try await finishRead(channel, deadline: deadline)

        let evidence = RedactedEvidence(level: .independentlyObserved, actualDigest: digest)
        let snapshot = try ContainerReadSnapshot(
            application: binding.application, path: binding.path, byteCount: bytes,
            digest: digest, evidence: evidence
        )
        let subjects: [EvidenceSubjectID] = [.device(lease.target), .installedApplication(binding.application)]
        let observedAt = clock.now()
        let observation = try DeviceQueryObservation(
            id: .init(rawValue: UUID()), operation: lease.operation, scope: lease.scope,
            generations: lease.generations, observedAt: observedAt,
            subjectIDs: subjects, value: .applicationContainer(snapshot), evidence: evidence
        )
        return try DeviceObservation(result: .query(observation), observedSubjects: subjects,
                                     backendCode: nil, evidence: .readBackVerified)
    }

    func perform(_ command: DeviceCommand, lease: DeviceLease, effect: EffectIntent) async throws -> DeviceObservation {
        guard case .writeApplicationContainer(let application, let path, let prior, let digest, let count) = command,
              binding.matches(application, path) else {
            throw failure(.invalidInput, .validating)
        }
        do {
            try command.validate(lease: lease, effect: effect, currentScope: binding.lease.scope,
                                 currentGenerations: binding.lease.generations, at: clock.now())
        } catch {
            throw scoped(error, phase: .validating)
        }
        let channel = try admit(lease, capability: .appContainerWrite)
        let request = AppContainerWriteRequest(binding: binding, command: command, effect: effect)
        var submitted = false
        var acknowledged = false
        do {
            guard let writeAuthority else { throw failure(.userRejected, .awaitingDecision) }
            try await requireCurrent(until: effect.deadline)
            let input = try await writeAuthority.claim(request)
            try validate(input, expectedDigest: digest, byteCount: count, lease: lease)
            let deadline = MonotonicDeadline(instant: min(input.lease.deadline.instant, effect.deadline.instant))
            try await call(channel, deadline: deadline) { service throws(Failure) in
                try service.beginStagedReplacement()
            }
            try await stage(input, count: count, digest: digest, on: channel, deadline: deadline)
            try await requireCurrent(until: deadline)
            let clock = self.clock
            let receipt = await channel.withHandle(
                expectedContext: binding.native, deadline: deadline, clock: clock, semantics: .potentiallyMutating
            ) { service -> Result<Promotion, Failure> in
                do throws(Failure) {
                    try writeAuthority.revalidate(request, input)
                } catch {
                    return .success(.denied(error))
                }
                guard !deadline.isExpired(at: clock.now()) else {
                    return .success(.denied(AppContainerFailure.make(
                        .deadlineExceeded, request.binding.request.context, phase: .committing
                    )))
                }
                guard service.binding == request.binding else {
                    return .success(.denied(AppContainerFailure.make(
                        .staleGeneration, request.binding.request.context, phase: .committing
                    )))
                }
                do throws(Failure) {
                    return .success(.returned(try service.compareAndPromote(
                        prior: prior, byteCount: count, digest: digest
                    )))
                } catch {
                    return .success(.lost(error))
                }
            }
            switch receipt.rawResult {
            case .success(.returned(.priorStateChanged)):
                throw failure(.staleGeneration, .committing)
            case .success(.returned(.acknowledged)):
                acknowledged = true
            case .success(.lost(let failure)):
                submitted = true
                throw failure
            case .failure(let failure), .success(.denied(let failure)):
                throw failure
            }
            let observed = try await digestFile(on: channel, deadline: deadline)
            guard observed == (count, digest) else { throw failure(.integrityFailure, .observing) }
            _ = await release(channel)
            try await requireCurrent(until: deadline)
            return try effectObservation(effect, certainty: .confirmed, digest: digest)
        } catch {
            _ = await release(channel)
            if acknowledged {
                return try effectObservation(effect, certainty: .unknown, digest: nil)
            }
            if submitted {
                throw failure(.unknownOutcome, .observing, certainty: .unknown)
            }
            throw scoped(error, phase: .transferring)
        }
    }

    /// The caller can revoke the lease while a borrow is in flight. Native close drains first.
    func close() async -> NativeCloseReceipt {
        revoked = true
        guard let channel else { return NativeCloseReceipt(failures: []) }
        return await release(channel)
    }

    private func admit(_ lease: DeviceLease, capability: DeviceCapability) throws -> NativeHandleOwner<Channel> {
        guard binding.lease == lease, lease.capability == capability, !revoked, !used else {
            throw failure(.staleGeneration, .acquiring)
        }
        try checkDeadline(.init(instant: lease.expiresAt))
        guard let channel else { throw failure(.unavailable, .acquiring) }
        used = true
        return channel
    }

    private func checkDeadline(_ deadline: MonotonicDeadline) throws {
        if Task.isCancelled { throw failure(.cancelled, .acquiring, certainty: .cancelled) }
        guard !deadline.isExpired(at: clock.now()) else { throw failure(.deadlineExceeded, .acquiring) }
        guard !revoked else { throw failure(.staleGeneration, .acquiring) }
    }

    private func requireCurrent(until deadline: MonotonicDeadline) async throws {
        try checkDeadline(deadline)
        let observed = try await current()
        try checkDeadline(deadline)
        guard observed == binding else { throw failure(.staleGeneration, .acquiring) }
    }

    private nonisolated static func invoke<Value: Sendable>(
        _ channel: Channel, binding: AppContainerBinding,
        _ operation: @Sendable (Channel) throws(Failure) -> Value
    ) -> Result<Value, Failure> {
        guard channel.binding == binding else {
            return .failure(AppContainerFailure.make(.staleGeneration, binding.request.context, phase: .acquiring))
        }
        do { return .success(try operation(channel)) }
        catch { return .failure(error) }
    }

    private func call<Value: Sendable>(
        _ channel: NativeHandleOwner<Channel>, deadline: MonotonicDeadline,
        _ operation: @escaping @Sendable (Channel) throws(Failure) -> Value
    ) async throws -> Value {
        try await requireCurrent(until: deadline)
        let expected = binding
        let receipt = await channel.withHandle(
            expectedContext: expected.native, deadline: deadline, clock: clock, semantics: .readOnly
        ) { Self.invoke($0, binding: expected, operation) }
        let value: Value
        switch receipt.effectiveOutcome {
        case .notInvoked(let failure), .requiresReconciliation(_, let failure): throw failure
        case .returnedWithoutIndependentEffectConfirmation(let result): value = try result.get()
        }
        try await requireCurrent(until: deadline)
        return value
    }

    private func release(_ channel: NativeHandleOwner<Channel>) async -> NativeCloseReceipt {
        let receipt = await channel.close()
        cleanup = receipt
        return receipt
    }

    private func finishRead(_ channel: NativeHandleOwner<Channel>, deadline: MonotonicDeadline) async throws {
        let receipt = await release(channel)
        if let failure = receipt.failures.first { throw scoped(failure, phase: .cleaning) }
        do { try await requireCurrent(until: deadline) }
        catch { throw scoped(error, phase: .observing) }
    }

    private func digestFile(
        on channel: NativeHandleOwner<Channel>, deadline: MonotonicDeadline
    ) async throws -> (UInt64, SHA256Digest) {
        let count = try await call(channel, deadline: deadline) { service throws(Failure) in
            try service.openRegularFile()
        }
        guard (1...ArchivePolicy.maximumEntryExpandedBytes).contains(count) else {
            throw failure(.integrityFailure, .observing)
        }
        var offset: UInt64 = 0
        var hasher = SHA256()
        while offset < count {
            let size = Int(min(UInt64(Self.chunkBytes), count - offset))
            let chunk = try await call(channel, deadline: deadline) { service throws(Failure) in
                try service.read(maximumCount: size)
            }
            guard chunk.count == size else { throw failure(.integrityFailure, .observing) }
            hasher.update(data: chunk)
            offset += UInt64(size)
        }
        let end = try await call(channel, deadline: deadline) { service throws(Failure) in
            try service.read(maximumCount: 1)
        }
        guard end.isEmpty else { throw failure(.integrityFailure, .observing) }
        return (count, try SHA256Digest(bytes: Data(hasher.finalize())))
    }

    private func validate(
        _ input: AppContainerWriteInput, expectedDigest: SHA256Digest, byteCount: UInt64, lease: DeviceLease
    ) throws {
        let file = input.lease.file
        let authorization = input.authorization
        try authorization.validate(action: .read, owner: input.purpose.owner, operation: lease.operation,
                                   scope: lease.scope, generations: lease.generations, at: clock.now())
        guard file.rootID == authorization.rootID, file.owner == input.purpose.owner,
              file.operation == lease.operation, file.scope == lease.scope, file.generations == lease.generations,
              file.digest == expectedDigest, file.byteCount == byteCount,
              input.lease.deadline.instant <= authorization.deadline.instant else {
            throw failure(.userRejected, .awaitingDecision)
        }
    }

    private func stage(
        _ input: AppContainerWriteInput, count: UInt64, digest: SHA256Digest,
        on channel: NativeHandleOwner<Channel>, deadline: MonotonicDeadline
    ) async throws {
        var offset: UInt64 = 0
        var hasher = SHA256()
        while offset < count {
            try await requireCurrent(until: deadline)
            let size = Int(min(UInt64(Self.chunkBytes), count - offset))
            let chunk = try await input.read(offset, size)
            guard chunk.count == size else { throw failure(.integrityFailure, .transferring) }
            let written = try await call(channel, deadline: deadline) { service throws(Failure) in
                try service.write(chunk)
            }
            guard written == size else { throw failure(.integrityFailure, .transferring) }
            hasher.update(data: chunk)
            offset += UInt64(size)
        }
        let actual = try SHA256Digest(bytes: Data(hasher.finalize()))
        guard actual == digest else { throw failure(.integrityFailure, .transferring) }
    }

    private func effectObservation(
        _ effect: EffectIntent, certainty: EffectCertainty, digest: SHA256Digest?
    ) throws -> DeviceObservation {
        let confirmed = certainty == .confirmed
        let receipt = EffectReceipt(
            operationID: effect.operationID, effectID: effect.effectID, scope: effect.scope,
            generations: effect.generations, serviceGeneration: binding.lease.serviceGeneration,
            subjectIDs: effect.subjectIDs, recordedAt: recordedAt(), certainty: certainty,
            evidence: RedactedEvidence(level: confirmed ? .independentlyObserved : .serviceAcknowledged,
                                       expectedDigest: effect.desiredDigest, actualDigest: digest)
        )
        return try DeviceObservation(result: .effect(receipt), observedSubjects: effect.subjectIDs,
                                     backendCode: nil, evidence: confirmed ? .readBackVerified : .transportAcknowledged)
    }

    private func failure(
        _ code: FailureCode, _ phase: FailurePhase, certainty: EffectCertainty = .unavailable
    ) -> Failure {
        AppContainerFailure.make(code, binding.request.context, phase: phase, certainty: certainty)
    }

    private func scoped(_ error: any Error, phase: FailurePhase) -> Failure {
        if let prior = error as? Failure {
            return Failure(classification: prior.classification, operationID: binding.lease.operation.operationID,
                           attemptID: binding.lease.operation.attemptID, scope: binding.lease.scope,
                           backendCode: prior.backendCode)
        }
        if error is CancellationError { return failure(.cancelled, phase, certainty: .cancelled) }
        return failure(.backendFailure, phase)
    }
}

private enum AppContainerFailure {
    static func make(
        _ code: FailureCode, _ context: DeviceRequestContext, phase: FailurePhase = .validating,
        certainty: EffectCertainty = .unavailable
    ) -> Failure {
        let unknown = certainty == .unknown
        return Failure(classification: FailureClassification(
            domain: code == .cancelled ? .cancellation : .device, code: code, phase: phase,
            retry: unknown ? .afterReconciliation : .never,
            effectCertainty: certainty, recoveryAction: unknown ? .reconcileEffect : .none
        ), operationID: context.operation.operationID, attemptID: context.operation.attemptID, scope: context.scope)
    }
}
