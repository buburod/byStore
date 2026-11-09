import Foundation

public enum DeveloperToolsGenerationTag {
    public enum Process: Sendable {}
    public enum Session: Sendable {}
}

public typealias JITProcessGeneration = Generation<DeveloperToolsGenerationTag.Process>
public typealias JITSessionGeneration = Generation<DeveloperToolsGenerationTag.Session>

private enum DeveloperToolsContractFailure {
    static func make(
        _ code: FailureCode,
        domain: FailureDomain = .device,
        certainty: EffectCertainty = .unavailable,
        retry: RetryDisposition = .never,
        recovery: RecoveryAction = .none,
        context: DeviceRequestContext? = nil
    ) -> Failure {
        Failure(
            classification: FailureClassification(
                domain: domain,
                code: code,
                phase: .validating,
                retry: retry,
                effectCertainty: certainty,
                recoveryAction: recovery
            ),
            operationID: context?.operation.operationID,
            attemptID: context?.operation.attemptID,
            scope: context?.scope
        )
    }

    static func invalid(_ context: DeviceRequestContext? = nil) -> Failure {
        make(.invalidInput, context: context)
    }

    static func stale(_ context: DeviceRequestContext? = nil) -> Failure {
        make(
            .staleGeneration,
            domain: .authorization,
            retry: .newAttempt,
            recovery: .startNewAttempt,
            context: context
        )
    }

    static func unavailable(_ context: DeviceRequestContext? = nil) -> Failure {
        make(
            .unavailable,
            domain: .device,
            retry: .userAction,
            recovery: .chooseSupportedCapability,
            context: context
        )
    }
}

private func developerTextIsValid(_ value: String, maximumUTF8Count: Int) -> Bool {
    !value.isEmpty
        && value.utf8.count <= maximumUTF8Count
        && !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
}

/// A bounded architecture token from a qualified device or image manifest.
public struct DeveloperArchitecture: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let value: String

    public init(_ value: String) throws {
        guard developerTextIsValid(value, maximumUTF8Count: 32),
              value.utf8.allSatisfy({
                  (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                      || $0 == 45 || $0 == 46 || $0 == 95
              }) else {
            throw DeveloperToolsContractFailure.invalid()
        }
        self.value = value
    }

    public var description: String { "DeveloperArchitecture(<redacted>)" }
    public var debugDescription: String { description }
}

public enum DeveloperImagePersonalizationRequirement: String, CaseIterable, Hashable, Sendable {
    case notRequired
    case required
}

/// A running application identity includes independently observed process-start evidence.
/// Device and process generations are separate so a PID reuse cannot revive an old JIT session.
public struct JITProcessIdentity: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let deviceID: DeviceID
    public let application: InstalledApplicationRevisionBinding
    public let snapshot: ProcessSnapshot
    public let processStartObservationID: ObservationID
    public let processGeneration: JITProcessGeneration

    public var processID: UInt32 { snapshot.processID }
    public var deviceGeneration: DeviceGeneration { snapshot.generation }
    public var startEvidence: RedactedEvidence { snapshot.evidence }

    public init(
        deviceID: DeviceID,
        application: InstalledApplicationRevisionBinding,
        snapshot: ProcessSnapshot,
        processStartObservationID: ObservationID,
        processGeneration: JITProcessGeneration
    ) throws {
        guard deviceID == application.key.deviceID,
              snapshot.bundleID == application.key.effectiveBundleID,
              processGeneration.rawValue > 0,
              snapshot.generation.rawValue > 0,
              snapshot.evidence.level == .independentlyObserved
                  || snapshot.evidence.level == .cryptographicallyVerified else {
            throw DeveloperToolsContractFailure.invalid()
        }
        self.deviceID = deviceID
        self.application = application
        self.snapshot = snapshot
        self.processStartObservationID = processStartObservationID
        self.processGeneration = processGeneration
    }

    public var description: String { "JITProcessIdentity(<redacted>)" }
    public var debugDescription: String { description }
}

/// A network origin only. Credentials, paths, query values, and fragments are rejected.
public struct JITServerOrigin: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let url: URL
    public let isPlaintextHTTP: Bool

    public init(_ url: URL) throws {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              components.path.isEmpty || components.path == "/",
              components.port.map({ (1...65_535).contains($0) }) ?? true else {
            throw DeveloperToolsContractFailure.invalid()
        }
        var origin = URLComponents()
        origin.scheme = scheme
        origin.host = host.lowercased()
        origin.port = components.port
        guard let normalized = origin.url else { throw DeveloperToolsContractFailure.invalid() }
        self.url = normalized
        isPlaintextHTTP = scheme == "http"
    }

    public var description: String { "JITServerOrigin(<redacted>)" }
    public var debugDescription: String { description }
}

/// One explicit, attempt-bound approval for the legacy plaintext server exception.
/// Validation is pure; the caller still consumes the shared DecisionID atomically.
public struct JITServerConsent: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let origin: JITServerOrigin
    public let request: DecisionRequest
    public let answer: DecisionAnswer

    public init(origin: JITServerOrigin, request: DecisionRequest, answer: DecisionAnswer) throws {
        guard origin.isPlaintextHTTP,
              request.choices.contains(.approve), answer.choice == .approve,
              request.id == answer.requestID,
              request.operationID == answer.operationID,
              request.attemptID == answer.attemptID,
              request.generations == answer.generations else {
            throw DeveloperToolsContractFailure.invalid()
        }
        self.origin = origin
        self.request = request
        self.answer = answer
    }

    public func validate(
        for context: DeviceRequestContext,
        currentScope: Scope,
        currentGenerations: ContextGenerations,
        decisionContext: DecisionValidationContext,
        at now: MonotonicInstant
    ) throws {
        guard request.deadline.instant.uptimeNanoseconds <= context.deadline.instant.uptimeNanoseconds,
              request.operationID == context.operation.operationID,
              request.attemptID == context.operation.attemptID,
              request.generations == context.generations else {
            throw DeveloperToolsContractFailure.stale(context)
        }
        try context.validate(currentScope: currentScope, currentGenerations: currentGenerations, at: now)
        do {
            guard try request.validate(answer, in: decisionContext, at: now) == .approve else {
                throw DeveloperToolsContractFailure.invalid(context)
            }
        } catch let failure as Failure {
            throw failure
        } catch {
            throw DeveloperToolsContractFailure.make(
                .userRejected,
                domain: .authorization,
                certainty: .cancelled,
                retry: .userAction,
                context: context
            )
        }
    }

    public var description: String { "JITServerConsent(<redacted>)" }
    public var debugDescription: String { description }
}

public enum JITExecutionPath: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case direct
    case server(JITServerOrigin)

    public var description: String { "JITExecutionPath(<redacted>)" }
    public var debugDescription: String { description }
}

/// Immutable authority and process binding for one JIT attempt. It contains no native handle,
/// server response, credential, or reusable grant.
public struct JITRequest: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let context: DeviceRequestContext
    public let application: InstalledApplicationRevisionBinding
    public let process: JITProcessIdentity
    public let protocolKind: PairingProtocol
    public let executionPath: JITExecutionPath
    public let consent: JITServerConsent?
    public let interactionPolicy: InteractionPolicy
    public let capabilityRequest: CapabilityRequest
    public let requiredServices: [ServiceGenerationReference]

    public var deviceID: DeviceID { process.deviceID }
    public var requestID: RequestID? { context.operation.requestID }

    public init(
        context: DeviceRequestContext,
        application: InstalledApplicationRevisionBinding,
        process: JITProcessIdentity,
        protocolKind: PairingProtocol,
        executionPath: JITExecutionPath,
        consent: JITServerConsent? = nil,
        interactionPolicy: InteractionPolicy,
        capabilityRequest: CapabilityRequest,
        requiredServices: [ServiceGenerationReference]
    ) throws {
        let expectedCapability: DeviceCapability
        switch (executionPath, protocolKind) {
        case (.direct, .lockdown): expectedCapability = .debugLaunch
        case (.direct, .remotePairing): expectedCapability = .debugAttach
        case (.server, _): expectedCapability = .processQuery
        }
        let requiredServiceIDs = requiredServices.map(\.serviceID)
        let isPlaintextServer: Bool
        if case .server(let origin) = executionPath { isPlaintextServer = origin.isPlaintextHTTP }
        else { isPlaintextServer = false }

        guard context.scope.deviceID == process.deviceID,
              context.scope.appID == .installed(application.key),
              context.generations.device == process.deviceGeneration,
              application == process.application,
              context.operation.requestID != nil,
              capabilityRequest.target == process.deviceID,
              capabilityRequest.context == context,
              capabilityRequest.key.protocolKind == protocolKind,
              capabilityRequest.capability == expectedCapability,
              requiredServices.count <= 32,
              Set(requiredServiceIDs).count == requiredServiceIDs.count,
              requiredServices.allSatisfy({ $0.generation.rawValue > 0 }),
              (isPlaintextServer && consent != nil && interactionPolicy == .foreground
                  && consent?.origin == (executionPath.serverOrigin))
                  || (!isPlaintextServer && consent == nil) else {
            throw DeveloperToolsContractFailure.invalid(context)
        }
        if let consent {
            guard consent.request.operationID == context.operation.operationID,
                  consent.request.attemptID == context.operation.attemptID,
                  consent.request.generations == context.generations,
                  consent.request.deadline.instant.uptimeNanoseconds <= context.deadline.instant.uptimeNanoseconds else {
                throw DeveloperToolsContractFailure.invalid(context)
            }
        }
        self.context = context
        self.application = application
        self.process = process
        self.protocolKind = protocolKind
        self.executionPath = executionPath
        self.consent = consent
        self.interactionPolicy = interactionPolicy
        self.capabilityRequest = capabilityRequest
        self.requiredServices = requiredServices.sorted { $0.serviceID.rawValue < $1.serviceID.rawValue }
    }

    /// Revalidates all frozen identities after an await. The live process and service generations
    /// must still be exactly those observed when the operation was planned.
    public func validateFrozenContext(
        currentScope: Scope,
        currentGenerations: ContextGenerations,
        currentProcess: JITProcessIdentity,
        currentServices: [ServiceGenerationReference],
        at now: MonotonicInstant
    ) throws {
        try context.validate(currentScope: currentScope, currentGenerations: currentGenerations, at: now, expectedDevice: deviceID)
        guard currentProcess == process,
              currentServices.sorted(by: { $0.serviceID.rawValue < $1.serviceID.rawValue }) == requiredServices else {
            throw DeveloperToolsContractFailure.stale(context)
        }
    }

    /// Validates a submit idempotency key and any required plaintext consent before an effect.
    public func validateForSubmission(
        idempotencyKey: RequestID,
        currentScope: Scope,
        currentGenerations: ContextGenerations,
        currentProcess: JITProcessIdentity,
        currentServices: [ServiceGenerationReference],
        decisionContext: DecisionValidationContext? = nil,
        at now: MonotonicInstant
    ) throws {
        try validateFrozenContext(
            currentScope: currentScope,
            currentGenerations: currentGenerations,
            currentProcess: currentProcess,
            currentServices: currentServices,
            at: now
        )
        guard context.operation.requestID == idempotencyKey,
              interactionPolicy == .foreground else {
            throw DeveloperToolsContractFailure.invalid(context)
        }
        if case .server(let origin) = executionPath, origin.isPlaintextHTTP {
            guard let consent, let decisionContext else { throw DeveloperToolsContractFailure.invalid(context) }
            try consent.validate(
                for: context,
                currentScope: currentScope,
                currentGenerations: currentGenerations,
                decisionContext: decisionContext,
                at: now
            )
        }
    }

    public var description: String { "JITRequest(<redacted>)" }
    public var debugDescription: String { description }
}

private extension JITExecutionPath {
    var serverOrigin: JITServerOrigin? {
        if case .server(let origin) = self { return origin }
        return nil
    }
}

/// Developer-image inspection is a bounded query capability, never authority to mount an image.
public struct DeveloperTarget: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let identity: DeviceIdentitySnapshot
    public let architecture: DeveloperArchitecture
    public let personalization: DeveloperImagePersonalizationRequirement
    public let capabilityRequest: CapabilityRequest

    public var deviceID: DeviceID { identity.peer.deviceID }
    public var operatingSystemBuild: String { identity.operatingSystemBuild }

    public init(
        identity: DeviceIdentitySnapshot,
        architecture: DeveloperArchitecture,
        personalization: DeveloperImagePersonalizationRequirement,
        capabilityRequest: CapabilityRequest
    ) throws {
        guard capabilityRequest.target == identity.peer.deviceID,
              capabilityRequest.capability == .developerImageQuery,
              capabilityRequest.key.protocolKind == identity.peer.protocolKind,
              capabilityRequest.key.osBuild == identity.operatingSystemBuild,
              capabilityRequest.context.generations.device != nil else {
            throw DeveloperToolsContractFailure.invalid(capabilityRequest.context)
        }
        self.identity = identity
        self.architecture = architecture
        self.personalization = personalization
        self.capabilityRequest = capabilityRequest
    }

    public var description: String { "DeveloperTarget(<redacted>)" }
    public var debugDescription: String { description }
}

/// A support artifact is admitted only when M08 verified its exact bytes and external trust.
public struct DeveloperImageArtifact: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let reference: ArtifactRef
    public let verification: VerificationReport

    public init(reference: ArtifactRef, verification: VerificationReport) throws {
        let trust = verification.findings.first(where: { $0.dimension == .externalTrust })
        guard verification.artifactID == reference.id,
              verification.satisfiesPolicy,
              verification.requiredDimensions.contains(.externalTrust),
              trust?.status == .passed,
              trust?.evidence?.level == .cryptographicallyVerified else {
            throw DeveloperToolsContractFailure.make(.integrityFailure, domain: .security)
        }
        self.reference = reference
        self.verification = verification
    }

    public var digest: ArtifactContentDigest { reference.id.digest }
    public var description: String { "DeveloperImageArtifact(<verified>)" }
    public var debugDescription: String { description }
}

/// Provenance binding for one image source. HTTPS is required for remote inputs; verified hashes
/// and M08's external-trust report remain necessary because transport identity alone is not trust.
public struct DeveloperImageOrigin: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let source: AcquisitionSource
    public let evidence: RedactedEvidence

    public init(source: AcquisitionSource, evidence: RedactedEvidence, expectedDigest: ArtifactContentDigest) throws {
        if case .remote(let url) = source {
            guard URLComponents(url: url, resolvingAgainstBaseURL: false)?.scheme?.lowercased() == "https" else {
                throw DeveloperToolsContractFailure.make(.integrityFailure, domain: .security)
            }
        }
        guard evidence.level == .cryptographicallyVerified,
              evidence.expectedDigest == expectedDigest.digest,
              evidence.actualDigest == expectedDigest.digest else {
            throw DeveloperToolsContractFailure.make(.integrityFailure, domain: .security)
        }
        self.source = source
        self.evidence = evidence
    }

    public var description: String { "DeveloperImageOrigin(<verified>)" }
    public var debugDescription: String { description }
}

/// Immutable acquisition and artifact plan for one exact OS build and architecture.
public struct DeveloperImagePlan: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let target: DeveloperTarget
    public let acquisition: AcquisitionSpec
    public let origin: DeveloperImageOrigin
    public let image: DeveloperImageArtifact
    public let trustcache: DeveloperImageArtifact?
    public let manifest: DeveloperImageArtifact?
    public let operatingSystemBuild: String
    public let architecture: DeveloperArchitecture
    public let personalization: DeveloperImagePersonalizationRequirement

    public init(
        target: DeveloperTarget,
        acquisition: AcquisitionSpec,
        origin: DeveloperImageOrigin,
        image: DeveloperImageArtifact,
        trustcache: DeveloperImageArtifact?,
        manifest: DeveloperImageArtifact?,
        operatingSystemBuild: String,
        architecture: DeveloperArchitecture,
        personalization: DeveloperImagePersonalizationRequirement
    ) throws {
        let context = target.capabilityRequest.context
        guard developerTextIsValid(operatingSystemBuild, maximumUTF8Count: 128),
              operatingSystemBuild == target.operatingSystemBuild,
              architecture == target.architecture,
              personalization == target.personalization,
              (personalization == .notRequired || (trustcache != nil && manifest != nil)),
              acquisition.operation == context.operation,
              acquisition.scope == context.scope,
              acquisition.generations == context.generations,
              acquisition.deadline.instant.uptimeNanoseconds <= context.deadline.instant.uptimeNanoseconds,
              acquisition.source == origin.source,
              acquisition.expectedDigest == image.digest,
              acquisition.expectedByteCount == image.reference.byteCount,
              origin.evidence.expectedDigest == image.digest.digest,
              image.digest == image.reference.id.digest,
              trustcache.map({ $0.reference.id != image.reference.id }) ?? true,
              manifest.map({ $0.reference.id != image.reference.id }) ?? true else {
            throw DeveloperToolsContractFailure.invalid(context)
        }
        self.target = target
        self.acquisition = acquisition
        self.origin = origin
        self.image = image
        self.trustcache = trustcache
        self.manifest = manifest
        self.operatingSystemBuild = operatingSystemBuild
        self.architecture = architecture
        self.personalization = personalization
    }

    public func validate(
        currentScope: Scope,
        currentGenerations: ContextGenerations,
        at now: MonotonicInstant
    ) throws {
        let context = target.capabilityRequest.context
        try context.validate(
            currentScope: currentScope,
            currentGenerations: currentGenerations,
            at: now,
            expectedDevice: target.deviceID
        )
        try acquisition.validate(
            policy: AcquisitionPolicy(),
            operation: context.operation,
            scope: currentScope,
            generations: currentGenerations,
            at: now
        )
    }

    public var imageDigest: ArtifactContentDigest { image.digest }
    public var trustcacheDigest: ArtifactContentDigest? { trustcache?.digest }
    public var manifestDigest: ArtifactContentDigest? { manifest?.digest }
    public var description: String { "DeveloperImagePlan(<redacted>)" }
    public var debugDescription: String { description }
}

public enum DeveloperPrerequisiteKind: Hashable, Sendable {
    case deviceUnlocked
    case developerModeEnabled
    case applicationRunning
    case compatibleDeveloperImage
    case trustcacheAvailable
    case manifestAvailable
    case requiredService(DeviceServiceID)
}

public enum DeveloperPrerequisiteState: String, CaseIterable, Hashable, Sendable {
    case satisfied
    case notSatisfied
    case unknown
}

/// One independent, expiring fact. A service-generation or process binding is required where
/// relevant, so a cached reply cannot be treated as current after a route or process change.
public struct DeveloperPrerequisiteFact: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let kind: DeveloperPrerequisiteKind
    public let state: DeveloperPrerequisiteState
    public let observationID: ObservationID
    public let evidence: RedactedEvidence
    public let generations: ContextGenerations
    public let process: JITProcessIdentity?
    public let service: ServiceGenerationReference?
    public let observedAt: MonotonicInstant
    public let expiresAt: MonotonicInstant

    public init(
        kind: DeveloperPrerequisiteKind,
        state: DeveloperPrerequisiteState,
        observationID: ObservationID,
        evidence: RedactedEvidence,
        generations: ContextGenerations,
        process: JITProcessIdentity? = nil,
        service: ServiceGenerationReference? = nil,
        observedAt: MonotonicInstant,
        expiresAt: MonotonicInstant
    ) throws {
        let needsProcess: Bool
        let serviceID: DeviceServiceID?
        switch kind {
        case .applicationRunning:
            needsProcess = true
            serviceID = nil
        case .requiredService(let id):
            needsProcess = false
            serviceID = id
        default:
            needsProcess = false
            serviceID = nil
        }
        let evidenceIsIndependent = evidence.level == .independentlyObserved
            || evidence.level == .cryptographicallyVerified
        guard observedAt < expiresAt,
              (state == .unknown || evidenceIsIndependent),
              needsProcess == (process != nil),
              (serviceID == nil && service == nil)
                  || (serviceID != nil && service?.serviceID == serviceID && (service?.generation.rawValue ?? 0) > 0) else {
            throw DeveloperToolsContractFailure.invalid()
        }
        self.kind = kind
        self.state = state
        self.observationID = observationID
        self.evidence = evidence
        self.generations = generations
        self.process = process
        self.service = service
        self.observedAt = observedAt
        self.expiresAt = expiresAt
    }

    public var description: String { "DeveloperPrerequisiteFact(<redacted>)" }
    public var debugDescription: String { description }
}

/// Fact-based prerequisite snapshot. `isReadyForSubmission` is only a transient prerequisite
/// summary; it is not a JIT grant and expires with the underlying facts and capability evidence.
public struct DeveloperPrerequisites: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let maximumFacts = 38

    public let request: JITRequest
    public let capability: CapabilitySnapshot
    public let facts: [DeveloperPrerequisiteFact]

    public init(request: JITRequest, capability: CapabilitySnapshot, facts: [DeveloperPrerequisiteFact]) throws {
        let serviceIDs = Set(request.requiredServices.map(\.serviceID))
        var requiredKinds: Set<DeveloperPrerequisiteKind> = [
            .deviceUnlocked, .developerModeEnabled, .applicationRunning,
            .compatibleDeveloperImage, .trustcacheAvailable, .manifestAvailable
        ]
        requiredKinds.formUnion(serviceIDs.map(DeveloperPrerequisiteKind.requiredService))
        let actualKinds = facts.map(\.kind)
        let requestContext = request.context
        guard facts.count <= Self.maximumFacts,
              Set(actualKinds).count == actualKinds.count,
              Set(actualKinds) == requiredKinds,
              capability.target == request.deviceID,
              capability.capability == request.capabilityRequest.capability,
              capability.key == request.capabilityRequest.key,
              capability.generations == request.context.generations,
              facts.allSatisfy({ $0.generations == request.context.generations
                  && $0.expiresAt <= request.context.deadline.instant
                  && ($0.process == nil || $0.process == request.process) }),
              facts.compactMap(\.service).sorted(by: { $0.serviceID.rawValue < $1.serviceID.rawValue }) == request.requiredServices else {
            throw DeveloperToolsContractFailure.invalid(requestContext)
        }
        try capability.validate(
            for: request.capabilityRequest,
            currentScope: request.context.scope,
            currentGenerations: request.context.generations,
            at: capability.observedAt
        )
        self.request = request
        self.capability = capability
        self.facts = facts.sorted { Self.sortKey($0.kind) < Self.sortKey($1.kind) }
    }

    public func isReadyForSubmission(at now: MonotonicInstant) -> Bool {
        guard !request.context.deadline.isExpired(at: now), now < capability.expiresAt,
              case .qualified = capability.status else { return false }
        return facts.allSatisfy { now < $0.expiresAt && $0.state == .satisfied }
    }

    public func validate(
        for expectedRequest: JITRequest,
        currentScope: Scope,
        currentGenerations: ContextGenerations,
        currentProcess: JITProcessIdentity,
        currentServices: [ServiceGenerationReference],
        at now: MonotonicInstant
    ) throws {
        guard request == expectedRequest else { throw DeveloperToolsContractFailure.stale(request.context) }
        try request.validateFrozenContext(
            currentScope: currentScope,
            currentGenerations: currentGenerations,
            currentProcess: currentProcess,
            currentServices: currentServices,
            at: now
        )
        try capability.validate(
            for: request.capabilityRequest,
            currentScope: currentScope,
            currentGenerations: currentGenerations,
            at: now
        )
        guard facts.allSatisfy({ now < $0.expiresAt }) else {
            throw DeveloperToolsContractFailure.make(.deadlineExceeded, domain: .cancellation, context: request.context)
        }
    }

    public func requireReadyForSubmission(at now: MonotonicInstant) throws {
        if request.context.deadline.isExpired(at: now) || now >= capability.expiresAt
            || facts.contains(where: { now >= $0.expiresAt }) {
            throw DeveloperToolsContractFailure.make(.deadlineExceeded, domain: .cancellation, context: request.context)
        }
        guard isReadyForSubmission(at: now) else {
            throw DeveloperToolsContractFailure.unavailable(request.context)
        }
    }

    public var description: String { "DeveloperPrerequisites(<fact-based>)" }
    public var debugDescription: String { description }

    private static func sortKey(_ kind: DeveloperPrerequisiteKind) -> String {
        switch kind {
        case .deviceUnlocked: "01-unlock"
        case .developerModeEnabled: "02-developer-mode"
        case .applicationRunning: "03-process"
        case .compatibleDeveloperImage: "04-image"
        case .trustcacheAvailable: "05-trustcache"
        case .manifestAvailable: "06-manifest"
        case .requiredService(let id): "07-service-\(id.rawValue)"
        }
    }
}

public enum JITInvalidationReason: String, CaseIterable, Hashable, Sendable {
    case processChanged
    case deviceChanged
    case serviceChanged
    case expired
}

/// A tagged observation prevents service text or a server response from becoming a verified grant.
public enum JITObservationState: Hashable, Sendable {
    case notObserved
    case serverAcknowledged(RedactedEvidence)
    case attachmentAcknowledged(RedactedEvidence)
    case independentlyVerified(RedactedEvidence)
    case unknown(RecoveryPlan)
    case invalidated(JITInvalidationReason)
    case failed(Failure)
}

/// Ephemeral JIT-session observation bound to one process, device, attempt and service generation.
/// No case means a durable/global enabled state; callers must query again after relaunch.
public struct JITObservation: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let sessionID: JITSessionID
    public let sessionGeneration: JITSessionGeneration
    public let request: JITRequest
    public let serviceGenerations: [ServiceGenerationReference]
    public let state: JITObservationState
    public let observedAt: MonotonicInstant
    public let expiresAt: MonotonicInstant

    public init(
        sessionID: JITSessionID,
        sessionGeneration: JITSessionGeneration,
        request: JITRequest,
        serviceGenerations: [ServiceGenerationReference],
        state: JITObservationState,
        observedAt: MonotonicInstant,
        expiresAt: MonotonicInstant
    ) throws {
        let effectIsValid: Bool
        switch state {
        case .notObserved, .invalidated, .failed:
            effectIsValid = true
        case .serverAcknowledged(let evidence):
            if case .server = request.executionPath {
                effectIsValid = evidence.level == .serviceAcknowledged
            } else { effectIsValid = false }
        case .attachmentAcknowledged(let evidence):
            if case .direct = request.executionPath {
                effectIsValid = evidence.level == .serviceAcknowledged
            } else { effectIsValid = false }
        case .independentlyVerified(let evidence):
            effectIsValid = evidence.level == .independentlyObserved
                || evidence.level == .cryptographicallyVerified
        case .unknown(let recovery):
            effectIsValid = recovery.owner == .developerTools
                && recovery.operationID == request.context.operation.operationID
                && recovery.attemptID == request.context.operation.attemptID
                && recovery.scope == request.context.scope
                && recovery.generations == request.context.generations
                && recovery.action == .reconcileEffects
                && recovery.effectCertainty == .unknown
        }
        let failureMatchesRequest: Bool
        if case .failed(let failure) = state {
            failureMatchesRequest = (failure.operationID == nil || failure.operationID == request.context.operation.operationID)
                && (failure.attemptID == nil || failure.attemptID == request.context.operation.attemptID)
                && (failure.scope == nil || failure.scope == request.context.scope)
        } else {
            failureMatchesRequest = true
        }
        let sortedServices = serviceGenerations.sorted { $0.serviceID.rawValue < $1.serviceID.rawValue }
        guard sessionGeneration.rawValue > 0,
              observedAt < expiresAt,
              expiresAt <= request.context.deadline.instant,
              sortedServices == request.requiredServices,
              effectIsValid,
              failureMatchesRequest else {
            throw DeveloperToolsContractFailure.invalid(request.context)
        }
        self.sessionID = sessionID
        self.sessionGeneration = sessionGeneration
        self.request = request
        self.serviceGenerations = sortedServices
        self.state = state
        self.observedAt = observedAt
        self.expiresAt = expiresAt
    }

    public var effectCertainty: EffectCertainty {
        switch state {
        case .notObserved, .invalidated: .unavailable
        case .serverAcknowledged, .attachmentAcknowledged: .partial
        case .independentlyVerified: .confirmed
        case .unknown: .unknown
        case .failed(let failure): failure.effectCertainty
        }
    }

    public func validate(
        for expectedRequest: JITRequest,
        currentScope: Scope,
        currentGenerations: ContextGenerations,
        currentProcess: JITProcessIdentity,
        currentServices: [ServiceGenerationReference],
        currentSessionGeneration: JITSessionGeneration,
        at now: MonotonicInstant
    ) throws {
        guard request == expectedRequest,
              sessionGeneration == currentSessionGeneration else {
            throw DeveloperToolsContractFailure.stale(request.context)
        }
        guard now < expiresAt else {
            throw DeveloperToolsContractFailure.make(.deadlineExceeded, domain: .cancellation, context: request.context)
        }
        try request.validateFrozenContext(
            currentScope: currentScope,
            currentGenerations: currentGenerations,
            currentProcess: currentProcess,
            currentServices: currentServices,
            at: now
        )
    }

    public var description: String { "JITObservation(<redacted>)" }
    public var debugDescription: String { description }
}

public protocol DeveloperToolsPort: OperationObservationPort {
    func prerequisites(_ request: JITRequest) async throws -> DeveloperPrerequisites
    func prepareImage(_ target: DeveloperTarget) async throws -> DeveloperImagePlan
    func submit(_ request: JITRequest, idempotencyKey: RequestID) async throws -> OperationHandle
    func session(_ id: JITSessionID) async throws -> JITObservation
}
