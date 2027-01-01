import ByStoreDomain
import Foundation

/// One submitted P18 intent on the exact service selected by M10. The live read
/// joins the current issued lease and peer to the owner's committed effect.
struct IDeviceCommandBinding: Equatable, Sendable, CustomDebugStringConvertible {
    typealias Current = @Sendable () async throws -> IDeviceCommandBinding

    let request: CapabilityRequest
    let lease: DeviceLease
    let session: NativeSessionBinding
    let command: DeviceCommand
    let submitted: OperationEffect

    var intent: EffectIntent { submitted.intent }
    var debugDescription: String { "IDeviceCommandBinding(<redacted>)" }

    func check(_ current: Current, clock: any MonotonicClock) async throws {
        do {
            try validate(at: clock.now())
            guard try await current() == self else { throw failure(.staleGeneration) }
            try validate(at: clock.now())
        } catch {
            throw failure((error as? Failure)?.code ?? (error is CancellationError ? .cancelled : .unavailable))
        }
    }

    private func validate(at now: MonotonicInstant) throws {
        let context = request.context
        try context.validate(currentScope: session.scope, currentGenerations: lease.generations,
                             at: now, expectedDevice: command.target)
        guard submitted.status == .submitted, context.generations.pairing != nil,
              request.key.backend.identifier == M10GatewayBackendPreference.idevice.rawValue,
              request.key.artifactDigest == session.backendArtifact, request.key.route == session.route,
              request.key.service == lease.serviceGeneration.serviceID,
              session.configuration.scope.isDeviceOwnerScope(installation: session.scope.installationID),
              session.configuration.scope.deviceID == request.target,
              session.route == .usb || session.endpoint != nil,
              request.capability == command.requiredCapability, context.operation == lease.operation,
              intent.deadline.instant <= context.deadline.instant else { throw failure(.staleGeneration) }
        guard !intent.deadline.isExpired(at: now) else { throw failure(.deadlineExceeded) }
        try command.validate(lease: lease, effect: intent, currentScope: session.scope,
                             currentGenerations: context.generations, at: now)
    }

    /// The allocator owns the handle and native error release. A synchronous
    /// return is only a service response, never independent effect evidence.
    func invoke<H: Sendable, T: Sendable>(_ owner: NativeHandleOwner<H>, current: Current,
        clock: any MonotonicClock, call: @escaping @Sendable (H) -> T) async throws -> T {
        try await check(current, clock: clock)
        let binding = try NativeOwnerContext(deviceID: lease.target, generations: lease.generations,
                                            serviceGeneration: lease.serviceGeneration, session: session)
        let result = await owner.withHandle(expectedContext: binding, deadline: intent.deadline, clock: clock) {
            .success(call($0))
        }
        guard result.wasInvoked else {
            if case .failure(let cause) = result.rawResult { throw failure(cause.code) }
            throw failure(.unavailable)
        }
        guard !result.cancellationRequested, !result.deadlineExpired, result.invalidationFailure == nil,
              case .success(let value) = result.rawResult else {
            throw failure(.unknownOutcome, certainty: .unknown)
        }
        do { try await check(current, clock: clock) }
        catch { throw failure((error as? Failure)?.code ?? .unknownOutcome, certainty: .unknown) }
        return value
    }

    func observation(_ evidence: DeviceObservationEvidence, certainty: EffectCertainty,
                     recordedAt: Date, code: Int? = nil, digest: SHA256Digest? = nil) throws -> DeviceObservation {
        let level: EvidenceLevel = evidence == .readBackVerified ? .independentlyObserved :
            (evidence == .serviceCompleted ? .serviceAcknowledged : .claim)
        let receipt = EffectReceipt(operationID: intent.operationID, effectID: intent.effectID,
            scope: intent.scope, generations: intent.generations, serviceGeneration: lease.serviceGeneration,
            subjectIDs: intent.subjectIDs, recordedAt: recordedAt, certainty: certainty,
            evidence: .init(level: level, expectedDigest: intent.desiredDigest, actualDigest: digest, backendCode: code))
        return try DeviceObservation(result: .effect(receipt), observedSubjects: intent.subjectIDs,
                                     backendCode: code, evidence: evidence)
    }

    func failure(_ code: FailureCode, certainty: EffectCertainty = .unavailable) -> Failure {
        let uncertain = certainty == .unknown || certainty == .partial
        return Failure(classification: .init(domain: code == .cancelled ? .cancellation : .device,
            code: code, phase: uncertain ? .observing : .validating, retry: uncertain ? .afterReconciliation : .never,
            effectCertainty: certainty, recoveryAction: uncertain ? .reconcileEffect : .none),
            operationID: request.context.operation.operationID, attemptID: request.context.operation.attemptID,
            scope: request.context.scope)
    }
}

/// Selected IDevice services only. AfcArtifactUpload owns range selection,
/// content hashing, layout, drain and the independent P18 stage observation.
actor IDeviceCommands {
    struct File: Sendable {
        let artifact: ArtifactLease
        let name: DeviceStagingName
        let path: DeviceRelativePath?
        let length: UInt64
        /// Borrow only for afc_file_write. Return the accepted count or a
        /// failure. A short write retires this stream without retransmission.
        let write: @Sendable (Data, MonotonicDeadline) -> Result<UInt64, Failure>
    }

    enum Terminal: Sendable, Equatable {
        case progress, complete, lost, malformed
        case rejected(Int32)
    }

    struct Proxy: Sendable {
        /// The selected ABI consumes the progress stream in the service lane.
        /// Only its validated terminal Complete maps to .complete.
        let submit: @Sendable (DeviceCommand, MonotonicDeadline) -> Terminal
    }

    struct Stage: Sendable, CustomDebugStringConvertible {
        let transfer: DeviceCommand
        let effect: OperationEffect
        let session: NativeSessionBinding
        var debugDescription: String { "IDeviceCommands.Stage(<redacted>)" }
    }

    typealias Query = @Sendable (DeviceQuery) async throws -> (IDeviceQuerySelection, DeviceObservation)

    private let binding: IDeviceCommandBinding
    private let current: IDeviceCommandBinding.Current
    private let clock: any MonotonicClock
    private let date: @Sendable () -> Date
    private var offset: UInt64 = 0
    private var busy = false
    private var retired = false
    private var stream: ObjectIdentifier?

    init(binding: IDeviceCommandBinding, current: @escaping IDeviceCommandBinding.Current,
         clock: any MonotonicClock, date: @escaping @Sendable () -> Date) {
        self.binding = binding
        self.current = current
        self.clock = clock
        self.date = date
    }

    /// One instance per scoped AFC file. The owner retains the exact lease
    /// through the final borrow, including a cancelled or interrupted write.
    func write(_ bytes: Data, path: DeviceRelativePath?, offset start: UInt64, source: ArtifactLease,
               file: NativeHandleOwner<File>) async throws -> UInt64 {
        guard !retired, !busy, stream == nil || stream == ObjectIdentifier(file) else {
            throw binding.failure(.unavailable)
        }
        guard case let .transferArtifact(_, id, name, total) = binding.command,
              binding.request.key.service.rawValue == "com.apple.afc",
              source.artifact.id == id, source.artifact.byteCount == total,
              name == (try stageName(bundle: path != nil)), path == nil || source.artifact.manifestID != nil,
              source.deadline.instant >= binding.intent.deadline.instant, start == offset,
              !bytes.isEmpty, bytes.count <= 1_048_576, start <= total, UInt64(bytes.count) <= total - start else {
            throw binding.failure(.invalidInput)
        }
        try source.validate(operation: binding.lease.operation, scope: binding.session.scope,
                            generations: binding.lease.generations, at: clock.now())
        busy = true
        defer { busy = false }
        let binding = self.binding
        stream = ObjectIdentifier(file)
        do {
            let accepted = try await binding.invoke(file, current: current, clock: clock) { service in
                guard service.artifact == source, service.name == name, service.path == path,
                      service.length <= total, path != nil || service.length == total,
                      start <= service.length, UInt64(bytes.count) <= service.length - start else {
                    return Result<UInt64, Failure>.failure(binding.failure(.invalidInput))
                }
                return service.write(bytes, binding.intent.deadline).mapError { binding.failure($0.code, certainty: .unknown) }
            }.get()
            guard accepted <= UInt64(bytes.count) else { throw binding.failure(.integrityFailure, certainty: .unknown) }
            offset += accepted
            retired = accepted != bytes.count || offset == total
            return accepted
        } catch {
            retired = true
            throw error
        }
    }

    func perform(proxy: NativeHandleOwner<Proxy>, stage: Stage?, query: Query) async throws -> DeviceObservation {
        guard !retired, !busy, binding.request.key.service.rawValue == "com.apple.mobile.installation_proxy" else {
            throw binding.failure(.unavailable)
        }
        let key: InstalledApplicationKey
        let version: DeviceVersionTarget?
        switch binding.command {
        case let .installIPA(app, id, _, name, count, desired),
             let .installBundle(app, id, _, name, count, desired):
            let bundle = binding.command.requiredCapability == .bundleInstall
            guard let stage, stage.session == binding.session, name == (try stageName(bundle: bundle)),
                  stage.transfer == .transferArtifact(target: app.deviceID, artifact: id,
                      remoteStagingName: name, expectedByteCount: count),
                  stage.effect.status == .observed, stage.effect.certainty == .confirmed,
                  stage.effect.intent.kind == .artifactWrite, stage.effect.intent.requiresObservation,
                  stage.effect.intent.effectID != binding.intent.effectID,
                  stage.effect.intent.subjectIDs == stage.transfer.subjectIDs,
                  stage.effect.intent.desiredDigest == id.digest.digest,
                  stage.effect.intent.operationID == binding.intent.operationID,
                  stage.effect.intent.attemptID == binding.intent.attemptID,
                  stage.effect.intent.planVersion == binding.intent.planVersion,
                  stage.effect.intent.scope == binding.intent.scope,
                  stage.effect.intent.generations == binding.intent.generations,
                  stage.effect.observation?.serviceGeneration?.serviceID.rawValue == "com.apple.afc",
                  stage.effect.observation?.evidence.actualDigest == id.digest.digest else {
                throw binding.failure(.staleGeneration)
            }
            key = app
            version = desired
        case let .removeApplication(app, _):
            guard stage == nil else { throw binding.failure(.invalidInput) }
            key = app
            version = nil
        default:
            throw binding.failure(.unavailable)
        }

        let identifier = key.effectiveBundleID.rawValue
        guard identifier.utf8.count <= 255,
              (try? PortalBundleIdentifier(rawValue: identifier))?.value == key.effectiveBundleID else {
            throw binding.failure(.invalidInput)
        }

        retired = true
        let binding = self.binding
        let terminal = try await binding.invoke(proxy, current: current, clock: clock) {
            $0.submit(binding.command, binding.intent.deadline)
        }
        switch terminal {
        case .progress, .lost, .malformed:
            throw binding.failure(.unknownOutcome, certainty: .unknown)
        case .rejected(let status):
            return try binding.observation(.serviceCompleted, certainty: .unknown, recordedAt: date(), code: Int(status))
        case .complete: break
        }

        let completed = clock.now()
        let lookup = try DeviceQuery.installedApplications(.init(keys: [key]))
        do {
            let (selected, result) = try await query(lookup)
            try await binding.check(current, clock: clock)
            try result.validate(for: lookup, lease: selected.lease, currentScope: binding.session.scope,
                                currentGenerations: binding.lease.generations, at: clock.now())
            guard selected.request.operation == binding.lease.operation, selected.session == binding.session,
                  selected.lease.operation == binding.lease.operation, case .query(let observed) = result.result,
                  observed.observedAt > completed, observed.evidence.level == .independentlyObserved,
                  case .installedApplications(let apps) = observed.value,
                  observed.subjectIDs == [.device(key.deviceID)] + apps.map({ .installedApplication($0.key) }) else {
                throw binding.failure(.staleGeneration)
            }
            let verified: Bool
            if let version {
                verified = version.build != nil && apps.count == 1 && apps[0].key == key
                    && apps[0].version == version.version && apps[0].build == version.build
                    && apps[0].evidence.level == .independentlyObserved
            } else {
                verified = apps.isEmpty
            }
            // The OS slot supplies version and build, never signer or package digest.
            return try binding.observation(verified ? .readBackVerified : .serviceCompleted,
                                           certainty: verified ? .confirmed : .partial, recordedAt: date())
        } catch {
            return try binding.observation(.serviceCompleted, certainty: .unknown, recordedAt: date())
        }
    }

    private func stageName(bundle: Bool) throws -> DeviceStagingName {
        try DeviceStagingName(binding.intent.operationID.rawValue.uuidString + "-" +
            binding.intent.attemptID.rawValue.uuidString + (bundle ? ".app" : ".ipa"))
    }
}
