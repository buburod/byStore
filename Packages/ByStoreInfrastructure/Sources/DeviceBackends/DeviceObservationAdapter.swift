import ByStoreDomain
import CoreFoundation
import Foundation

/// A selected service's bounded reply. Process absence must come from a completed, authorized
/// process query. An unimplemented or denied service returns a Failure instead.
enum DeviceObservationPayload: Sendable, CustomDebugStringConvertible {
    case identity(DeviceIdentitySnapshot)
    case process(ProcessSnapshot?)
    case developerImage(build: String, snapshot: DeveloperImageSnapshot)
    case diagnostics(Data)
    case heartbeat(DeviceHeartbeatSnapshot)

    var debugDescription: String { "DeviceObservationPayload(<redacted>)" }
}

struct DeviceObservationSample: Sendable, CustomDebugStringConvertible {
    let checkedAt: MonotonicInstant
    let payload: DeviceObservationPayload

    var debugDescription: String { "DeviceObservationSample(<redacted>)" }
}

/// A selected, authenticated service owns transport framing and allocator-specific release.
/// The read must enforce the supplied deadline and byte limit before receiving or decoding
/// an untrusted frame. Borrowed buffers stay inside the lane. A backend without those
/// guarantees must leave the corresponding capability unavailable.
actor DeviceObservationAdapter<Handle: Sendable> {
    typealias Read = @Sendable (Handle, DeviceQuery, MonotonicDeadline, Int) -> Result<DeviceObservationSample, Failure>
    typealias ReadCurrent = @Sendable () async throws -> (DeviceLease, IDevicePairingSelection)

    static var maximumPlistBytes: Int { 16 * 1024 }

    private let request: CapabilityRequest
    private let lease: DeviceLease
    private let selection: IDevicePairingSelection
    private let native: NativeOwnerContext
    private let handle: NativeHandleOwner<Handle>
    private let process: ProcessQuery?
    private let clock: any MonotonicClock
    private let read: Read
    private let current: ReadCurrent
    private let deadline: MonotonicDeadline

    private var reading = false
    private var closed = false
    private var nextHeartbeat: MonotonicInstant?
    private(set) var cleanup: NativeCloseReceipt?

    init(
        request: CapabilityRequest, lease: DeviceLease, selection: IDevicePairingSelection,
        handle: NativeHandleOwner<Handle>, process: ProcessQuery? = nil, clock: any MonotonicClock,
        read: @escaping Read, current: @escaping ReadCurrent
    ) throws {
        let context = request.context
        guard [.discovery, .processQuery, .developerImageQuery, .diagnostics, .heartbeat].contains(request.capability),
              selection.request == context, selection.record.status == .authenticated,
              selection.record.peer.protocolKind == request.key.protocolKind,
              selection.session.backendArtifact == request.key.artifactDigest,
              selection.session.route == request.key.route,
              selection.serviceGeneration == lease.serviceGeneration,
              lease.serviceGeneration.serviceID == request.key.service,
              lease.target == request.target, lease.capability == request.capability,
              lease.operation == context.operation, lease.scope == context.scope,
              lease.generations == context.generations, lease.expiresAt <= context.deadline.instant,
              (process != nil) == (request.capability == .processQuery) else {
            throw Self.failure(.invalidInput, context)
        }

        if let process, let application = context.scope.appID {
            guard application == .installed(.init(deviceID: lease.target, effectiveBundleID: process.bundleID)) else {
                throw Self.failure(.invalidInput, context)
            }
        }

        if request.capability == .heartbeat {
            let service = request.key.protocolKind == .lockdown
                ? "com.apple.mobile.heartbeat" : "com.apple.mobile.heartbeat.shim.remote"
            guard request.key.service.rawValue == service else {
                throw Self.failure(.invalidInput, context)
            }
        }

        self.request = request
        self.lease = lease
        self.selection = selection
        self.native = try NativeOwnerContext(deviceID: lease.target, generations: lease.generations,
            serviceGeneration: lease.serviceGeneration, session: selection.session)
        self.handle = handle
        self.process = process
        self.clock = clock
        self.read = read
        self.current = current
        self.deadline = MonotonicDeadline(instant: lease.expiresAt)
    }

    func observe(_ query: DeviceQuery, lease supplied: DeviceLease) async throws -> DeviceObservation {
        guard supplied == lease, query.requiredCapability == request.capability else {
            throw failure(.staleGeneration)
        }
        if case .process(let target) = query, target != process { throw failure(.invalidInput) }
        guard !closed else { throw failure(.staleGeneration) }
        guard !reading else { throw failure(.unavailable) }
        reading = true
        defer { reading = false }

        do {
            try await requireCurrent()
        } catch {
            _ = await close()
            throw attribute(error)
        }
        if let nextHeartbeat, clock.now() < nextHeartbeat { throw failure(.unavailable) }

        do {
            let startedAt = clock.now()
            let read = self.read
            let deadline = self.deadline
            let clock = self.clock
            let receipt = await handle.withHandle(expectedContext: native, deadline: deadline, clock: clock,
                                                  semantics: .readOnly) {
                read($0, query, deadline, Self.maximumPlistBytes)
            }

            let sample: DeviceObservationSample
            switch receipt.effectiveOutcome {
            case .notInvoked(let issue), .requiresReconciliation(_, let issue): throw issue
            case .returnedWithoutIndependentEffectConfirmation(let result): sample = try result.get()
            }
            try await requireCurrent()
            let now = clock.now()
            guard startedAt <= sample.checkedAt, sample.checkedAt <= now else { throw failure(.staleGeneration) }
            let observation = try observation(for: query, sample: sample, now: now)
            try checkOpen()
            if case .heartbeat(let heartbeat) = sample.payload {
                let (next, overflow) = heartbeat.checkedAt.uptimeNanoseconds.addingReportingOverflow(heartbeat.intervalNanoseconds)
                nextHeartbeat = overflow ? deadline.instant : min(deadline.instant, .init(uptimeNanoseconds: next))
            }
            return observation
        } catch {
            // A rejected or interrupted read can leave a frame unread. Retire this lease
            // and drain borrowers before release. Preserve the primary typed failure.
            _ = await close()
            throw attribute(error)
        }
    }

    func close() async -> NativeCloseReceipt {
        closed = true
        let result = await handle.close()
        cleanup = result
        return result
    }

    private func requireCurrent() async throws {
        try checkOpen()
        let (liveLease, liveSelection) = try await current()
        try checkOpen()
        guard liveLease == lease, liveSelection == selection else { throw failure(.staleGeneration) }
    }

    private func checkOpen() throws {
        if Task.isCancelled { throw failure(.cancelled) }
        guard !deadline.isExpired(at: clock.now()) else { throw failure(.deadlineExceeded) }
        guard !closed else { throw failure(.staleGeneration) }
    }

    private func observation(
        for query: DeviceQuery, sample: DeviceObservationSample, now: MonotonicInstant
    ) throws -> DeviceObservation {
        let evidence = RedactedEvidence(level: .independentlyObserved)
        var subjects: [EvidenceSubjectID] = [.device(lease.target)]
        let result: DeviceObservedValue
        let observationEvidence: RedactedEvidence

        switch (query, sample.payload) {
        case (.deviceIdentity, .identity(let identity)):
            guard identity.peer == selection.record.peer, identity.operatingSystemBuild == request.key.osBuild,
                  identity.evidence.level == .cryptographicallyVerified else {
                throw failure(.integrityFailure)
            }
            // Only M10's independent authenticated identity read can produce this case.
            observationEvidence = identity.evidence
            result = .identity(identity)
        case (.process(let target), .process(let snapshot)):
            if let snapshot {
                guard snapshot.bundleID == target.bundleID, snapshot.generation == target.processGeneration,
                      snapshot.evidence.level == .independentlyObserved else { throw failure(.staleGeneration) }
            }
            subjects.append(.installedApplication(.init(deviceID: lease.target, effectiveBundleID: target.bundleID)))
            observationEvidence = evidence
            result = .process(snapshot)
        case (.developerImage, .developerImage(let build, let snapshot)):
            guard build == request.key.osBuild, snapshot.evidence.level == .independentlyObserved else {
                throw failure(.staleGeneration)
            }
            observationEvidence = evidence
            result = .developerImage(snapshot)
        case (.diagnostics, .diagnostics(let plist)):
            observationEvidence = evidence
            result = .diagnostics(try DeviceDiagnosticsSnapshot(codes: diagnosticsCodes(plist), evidence: evidence))
        case (.heartbeat, .heartbeat(let heartbeat)):
            guard heartbeat.checkedAt == sample.checkedAt,
                  now.uptimeNanoseconds - sample.checkedAt.uptimeNanoseconds < heartbeat.intervalNanoseconds else {
                throw failure(.staleGeneration)
            }
            observationEvidence = evidence
            result = .heartbeat(try DeviceHeartbeatSnapshot(checkedAt: heartbeat.checkedAt,
                intervalNanoseconds: heartbeat.intervalNanoseconds, reachable: heartbeat.reachable, evidence: evidence))
        default:
            throw failure(.unavailable)
        }

        let readback = try DeviceQueryObservation(id: .init(rawValue: UUID()), operation: lease.operation,
            scope: lease.scope, generations: lease.generations, observedAt: sample.checkedAt, subjectIDs: subjects,
            value: result, evidence: observationEvidence)
        try readback.validate(for: query, lease: lease, currentScope: selection.request.scope,
                              currentGenerations: selection.request.generations, at: now)
        return try DeviceObservation(result: .query(readback), observedSubjects: subjects,
                                     backendCode: nil, evidence: .readBackVerified)
    }

    /// The selected adapter supplies a binary plist of normalized service flags. Admit its
    /// size and object count before Foundation decodes it. Only Domain's explicit diagnostic
    /// keys may leave this boundary. In particular, remote authentication claims are inert.
    private func diagnosticsCodes(_ plist: Data) throws -> [DeviceDiagnosticCode] {
        let trailerSize = 32
        guard (40...Self.maximumPlistBytes).contains(plist.count), plist.starts(with: "bplist00".utf8) else {
            throw failure(.invalidInput)
        }
        let count = plist.suffix(trailerSize).dropFirst(8).prefix(8).reduce(UInt64(0)) {
            ($0 << 8) | UInt64($1)
        }
        guard (1...64).contains(count),
              let flags = try? PropertyListSerialization.propertyList(from: plist, options: [], format: nil) as? [String: Any] else {
            throw failure(.invalidInput)
        }

        var recognized = false
        var codes: [DeviceDiagnosticCode] = []
        for code in DeviceDiagnosticCode.allCases {
            guard let raw = flags[code.rawValue] else { continue }
            guard let value = raw as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else {
                throw failure(.invalidInput)
            }
            recognized = true
            if value.boolValue { codes.append(code) }
        }
        guard recognized else { throw failure(.unavailable) }
        return codes
    }

    private func failure(_ code: FailureCode) -> Failure {
        Self.failure(code, request.context)
    }

    private func attribute(_ error: any Error) -> Failure {
        if let failure = error as? Failure {
            return Failure(classification: failure.classification, operationID: lease.operation.operationID,
                           attemptID: lease.operation.attemptID, scope: lease.scope, backendCode: failure.backendCode)
        }
        return failure(error is CancellationError ? .cancelled : .backendFailure)
    }

    private nonisolated static func failure(_ code: FailureCode, _ context: DeviceRequestContext) -> Failure {
        let cancelled = code == .cancelled
        return Failure(classification: FailureClassification(domain: cancelled ? .cancellation : .device,
            code: code, phase: .observing, retry: .never, effectCertainty: cancelled ? .cancelled : .unavailable,
            recoveryAction: .none), operationID: context.operation.operationID,
            attemptID: context.operation.attemptID, scope: context.scope)
    }
}
