import ByStoreDomain
import Foundation

/// One submitted effect on an authenticated, capability-qualified M10 service.
/// The owner holds the staged M08 inputs and the selected ABI allocations until
/// the borrow drains. No command strings, raw process selectors or image paths.
actor IDeviceDeveloperServices {
    enum Admission: Equatable, Sendable, CustomDebugStringConvertible {
        case image(DeveloperImagePlan, legacySignature: DeveloperImageArtifact?, nonceDigest: SHA256Digest?)
        case debug(DeveloperPrerequisites)

        var debugDescription: String { "DeveloperServiceAdmission(<redacted>)" }

        func validate(for binding: IDeviceCommandBinding, at now: MonotonicInstant) throws -> DeviceQuery {
            let context = binding.request.context
            let key = binding.request.key
            switch self {
            case let .image(plan, signature, nonce):
                let target = plan.target.capabilityRequest
                guard target.context == context, target.target == binding.lease.target,
                      target.key.backend == key.backend, target.key.artifactDigest == key.artifactDigest,
                      target.key.route == key.route, target.key.protocolKind == key.protocolKind,
                      target.key.deviceFamily == key.deviceFamily, plan.operatingSystemBuild == key.osBuild else {
                    throw binding.failure(.staleGeneration)
                }
                try plan.validate(currentScope: context.scope, currentGenerations: context.generations, at: now)
                switch binding.command {
                case let .mountLegacyDeveloperImage(_, artifact, _):
                    guard plan.personalization == .notRequired, artifact == plan.image.reference.id,
                          let signature, signature.digest != plan.imageDigest,
                          nonce == nil, plan.trustcache == nil, plan.manifest == nil else {
                        throw binding.failure(.invalidInput)
                    }
                case let .mountPersonalizedDeveloperImage(_, artifact, _, digest):
                    guard plan.personalization == .required, artifact == plan.image.reference.id,
                          signature == nil, nonce != nil, let trust = plan.trustcacheDigest, let manifest = plan.manifestDigest,
                          manifest.digest == digest, Set([trust, manifest, plan.imageDigest]).count == 3 else {
                        throw binding.failure(.invalidInput)
                    }
                default: throw binding.failure(.unavailable)
                }
                return .developerImage

            case .debug(let admission):
                let request = admission.request
                let process = request.process
                guard request.executionPath == .direct, request.context == context,
                      let requestID = request.requestID, request.capabilityRequest.key == key,
                      request.requiredServices.contains(binding.lease.serviceGeneration) else {
                    throw binding.failure(.staleGeneration)
                }
                try request.validateForSubmission(idempotencyKey: requestID, currentScope: context.scope,
                    currentGenerations: context.generations, currentProcess: process,
                    currentServices: request.requiredServices, at: now)
                try admission.requireReadyForSubmission(at: now)
                guard admission.capability.observedAt <= now, admission.facts.allSatisfy({ $0.observedAt <= now }) else {
                    throw binding.failure(.staleGeneration)
                }
                let application = request.application.key
                switch binding.command {
                case .launchDebug(application, process.deviceGeneration) where request.protocolKind == .lockdown,
                     .attachDebug(application, process.processID, process.deviceGeneration) where request.protocolKind == .remotePairing,
                     .detachDebug(application, process.processID, process.deviceGeneration):
                    return .process(try ProcessQuery(bundleID: application.effectiveBundleID,
                                                     processGeneration: process.deviceGeneration))
                default: throw binding.failure(.invalidInput)
                }
            }
        }
    }

    /// The selected binding normalizes the mounter or debug service response.
    /// A short, undecodable or lost status cannot mean service completion.
    enum Status: Sendable {
        case acknowledged(imageBytes: UInt64?)
        case rejected(Int32)
        case malformed, disconnected
    }

    struct Service: Sendable {
        let submit: @Sendable (DeviceCommand, Admission, MonotonicDeadline) -> Status
    }

    /// The OS process sample alone cannot prove a debug service transition.
    struct DebugConfirmation: Sendable {
        let process: JITProcessIdentity
        let effect: EffectIntent
        let command: DeviceCommand
        let service: ServiceGenerationReference
        let checkedAt: MonotonicInstant
        let evidence: RedactedEvidence
    }

    /// Returned by the selected DeviceObservationAdapter on its own query lease.
    struct Readback: Sendable {
        let selection: IDeviceQuerySelection
        let value: DeviceObservation
        let debug: DebugConfirmation?
    }

    typealias Read = @Sendable (DeviceQuery) async throws -> Readback
    typealias Current = @Sendable () async throws -> (IDeviceCommandBinding, Admission)

    private let binding: IDeviceCommandBinding
    private let admission: Admission
    private let service: NativeHandleOwner<Service>
    private let current: Current
    private let read: Read
    private let clock: any MonotonicClock
    private let date: @Sendable () -> Date
    private var consumed = false

    init(binding: IDeviceCommandBinding, admission: Admission, service: NativeHandleOwner<Service>,
         current: @escaping Current, read: @escaping Read, clock: any MonotonicClock, date: @escaping @Sendable () -> Date) {
        self.binding = binding
        self.admission = admission
        self.service = service
        self.current = current
        self.read = read
        self.clock = clock
        self.date = date
    }

    func perform() async throws -> DeviceObservation {
        guard !consumed else { throw binding.failure(.unavailable) }
        consumed = true
        let binding = self.binding
        let current = self.current
        let admission = self.admission
        let clock = self.clock
        let revalidate: IDeviceCommandBinding.Current = {
            let (live, permitted) = try await current()
            guard live == binding, permitted == admission else { throw binding.failure(.staleGeneration) }
            _ = try permitted.validate(for: live, at: clock.now())
            return live
        }
        try await binding.check(revalidate, clock: clock)
        let query = try admission.validate(for: binding, at: clock.now())
        let before = try await observe(query, after: nil)
        switch (before.value, admission) {
        case let (.developerImage(image), .image):
            let prior: SHA256Digest?
            switch image.state {
            case .notMounted: prior = nil
            case .legacyMounted(let digest), .personalizedMounted(let digest): prior = digest
            }
            guard prior == binding.command.expectedPriorDigest else { throw binding.failure(.staleGeneration) }
        case let (.process(process), .debug(facts)) where process == facts.request.process.snapshot: break
        default: throw binding.failure(.staleGeneration)
        }

        let reply = try await binding.invoke(service, current: revalidate, clock: clock) {
            $0.submit(binding.command, admission, binding.intent.deadline)
        }
        switch reply {
        case .malformed, .disconnected: throw binding.failure(.unknownOutcome, certainty: .unknown)
        case .rejected(let code):
            return try binding.observation(.serviceCompleted, certainty: .unknown, recordedAt: date(), code: Int(code))
        case .acknowledged(let count):
            let expected: UInt64?
            if case .image(let plan, _, _) = admission { expected = plan.image.reference.byteCount }
            else { expected = nil }
            guard expected == count else { throw binding.failure(.integrityFailure, certainty: .unknown) }
        }
        do {
            let after = try await observe(query, after: clock.now())
            try await binding.check(revalidate, clock: clock)
            guard before.id != after.id else { throw binding.failure(.staleGeneration) }
            let exact: Bool
            switch (after.value, admission) {
            case let (.developerImage(snapshot), .image(plan, _, _)):
                let digest = plan.imageDigest.digest
                exact = snapshot.state == (plan.personalization == .required ? .personalizedMounted(digest) : .legacyMounted(digest))
            case let (.process(snapshot), .debug(facts)):
                exact = snapshot == facts.request.process.snapshot
            default: exact = false
            }
            return try binding.observation(exact ? .readBackVerified : .serviceCompleted,
                certainty: exact ? .confirmed : .partial, recordedAt: date(), digest: exact ? binding.command.desiredDigest : nil)
        } catch {
            return try binding.observation(.serviceCompleted, certainty: .unknown, recordedAt: date())
        }
    }

    private func observe(_ query: DeviceQuery, after completion: MonotonicInstant?) async throws -> DeviceQueryObservation {
        let start = clock.now()
        do {
            let answer = try await read(query)
            let selected = answer.selection
            let now = clock.now()
            guard selected.request == binding.request.context, selected.session == binding.session,
                  selected.lease.operation == binding.lease.operation,
                  case .query(let sample) = answer.value.result, sample.observedAt >= start,
                  sample.evidence.level == .independentlyObserved,
                  completion.map({ sample.observedAt > $0 }) ?? true else { throw binding.failure(.staleGeneration) }
            try answer.value.validate(for: query, lease: selected.lease, currentScope: binding.lease.scope,
                                      currentGenerations: binding.lease.generations, at: now)
            switch (sample.value, admission) {
            case let (.developerImage(image), .image(plan, _, _)):
                guard sample.subjectIDs == [.device(binding.lease.target)], image.evidence.level == .independentlyObserved,
                      selected.lease.serviceGeneration.serviceID == plan.target.capabilityRequest.key.service else {
                    throw binding.failure(.integrityFailure)
                }
            case let (.process(snapshot), .debug(facts)):
                guard sample.subjectIDs == binding.command.subjectIDs, snapshot?.evidence.level == .independentlyObserved else {
                    throw binding.failure(.staleGeneration)
                }
                if let completion {
                    guard let proof = answer.debug, proof.checkedAt > completion, proof.checkedAt <= now,
                          proof.process == facts.request.process, proof.service == binding.lease.serviceGeneration,
                          proof.effect == binding.intent, proof.command == binding.command,
                          proof.evidence.level == .independentlyObserved else { throw binding.failure(.unavailable) }
                }
            default: throw binding.failure(.integrityFailure)
            }
            return sample
        } catch {
            throw binding.failure((error as? Failure)?.code ?? (error is CancellationError ? .cancelled : .unavailable))
        }
    }
}
