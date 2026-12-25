import ByStoreDomain
import Foundation

/// One observed M10 route and native provider lifetime. The selected endpoint is meaningful
/// only under the exact configuration, device and account that established it.
struct NativeSessionBinding: Hashable, Sendable, CustomDebugStringConvertible {
    let scope: Scope
    let id: UUID
    let configuration: ConfigSnapshotID
    let route: DeviceRouteKind
    let endpoint: DeviceEndpoint?
    let routeGeneration: ScopeGeneration
    let providerGeneration: ScopeGeneration
    let backendArtifact: SHA256Digest

    var debugDescription: String { "NativeSessionBinding(<redacted>)" }
}

struct IDevicePairingSelection: Hashable, Sendable, CustomDebugStringConvertible {
    let request: DeviceRequestContext
    let record: PairingRecordRef
    let session: NativeSessionBinding
    let serviceGeneration: ServiceGenerationReference?

    init(request: DeviceRequestContext, record: PairingRecordRef, session: NativeSessionBinding,
         serviceGeneration: ServiceGenerationReference? = nil) throws {
        let scope = request.scope
        let generations = request.generations
        guard let device = scope.deviceID, session.scope == scope,
              record.scope.isDeviceOwnerScope(installation: scope.installationID),
              record.scope.deviceID == device, session.configuration.scope == record.scope,
              record.generations.isDeviceOwnerGeneration,
              record.generations.device == generations.device, record.generations.pairing == generations.pairing,
              (scope.accountID == nil) == (generations.account == nil),
              (scope.teamID == nil) == (generations.team == nil),
              generations.session == nil || scope.accountID != nil,
              session.route == .usb || session.endpoint != nil else {
            throw IDevicePairingFailure.make(.invalidInput, request)
        }
        try record.validate(expectedDevice: device, currentScope: record.scope, currentGenerations: record.generations)
        self.request = request
        self.record = record
        self.session = session
        self.serviceGeneration = serviceGeneration
    }

    var debugDescription: String { "IDevicePairingSelection(<redacted>)" }
}

/// The verifying adapter issues this proof after it matches the trusted peer key to the same
/// connection. Remote Pairing also requires the authenticated TLS-PSK transcript. Socket status,
/// a cached identifier and a handshake acknowledgement supply no peer proof.
enum IDevicePeerProof: Hashable, Sendable, CustomDebugStringConvertible {
    case lockdownSignature(PublicKeyFingerprint)
    case remotePairingTranscript(PublicKeyFingerprint)

    var debugDescription: String { "IDevicePeerProof(<redacted>)" }
}

struct IDevicePairingIdentityReadback: Sendable, CustomDebugStringConvertible {
    let selection: IDevicePairingSelection
    let proof: IDevicePeerProof
    let identity: DeviceIdentitySnapshot

    var debugDescription: String { "IDevicePairingIdentityReadback(<redacted>)" }
}

/// An identity read borrows the existing native owner and therefore uses its existing serialized
/// lane and cleanup discipline. The M10/M17 writer retains promotion and repair authority.
struct IDevicePairingSession<Handle: Sendable>: Sendable {
    typealias ReadSelection = @Sendable (DeviceRequestContext) async throws -> IDevicePairingSelection
    typealias Acknowledge = @Sendable (Handle, IDevicePairingSelection) -> Result<IDevicePairingSelection, Failure>
    typealias ReadIdentity = @Sendable (Handle, IDevicePairingSelection) -> Result<IDevicePairingIdentityReadback, Failure>

    private let owner: NativeHandleOwner<Handle>
    private let clock: any MonotonicClock
    private let readSelection: ReadSelection
    private let acknowledge: Acknowledge
    private let readIdentity: ReadIdentity

    init(owner: NativeHandleOwner<Handle>, clock: any MonotonicClock, readSelection: @escaping ReadSelection,
         acknowledge: @escaping Acknowledge, readIdentity: @escaping ReadIdentity) {
        self.owner = owner
        self.clock = clock
        self.readSelection = readSelection
        self.acknowledge = acknowledge
        self.readIdentity = readIdentity
    }

    func verifiedIdentity(for expected: IDevicePairingSelection) async throws -> DeviceIdentitySnapshot {
        let request = expected.request
        guard expected.record.status == .authenticated || expected.record.status == .unverified,
              let device = request.scope.deviceID else {
            throw IDevicePairingFailure.make(.userRejected, request)
        }
        let native = try NativeOwnerContext(deviceID: device, generations: request.generations,
            serviceGeneration: expected.serviceGeneration, session: expected.session)
        try await checkCurrent(expected)

        let acknowledgement = acknowledge
        let continuation = await owner.withHandle(expectedContext: native, deadline: request.deadline,
            clock: clock, semantics: .readOnly) { acknowledgement($0, expected) }
        guard try usable(continuation, request) == expected else {
            throw IDevicePairingFailure.make(.staleGeneration, request)
        }
        try await checkCurrent(expected)

        let observe = readIdentity
        let observed = await owner.withHandle(expectedContext: native, deadline: request.deadline,
            clock: clock, semantics: .readOnly) { observe($0, expected) }
        let result = try usable(observed, request)
        try await checkCurrent(expected)
        guard result.selection == expected else {
            throw IDevicePairingFailure.make(.staleGeneration, request)
        }

        let peer = expected.record.peer
        let proof: IDevicePeerProof = peer.protocolKind == .lockdown
            ? .lockdownSignature(peer.publicKeyFingerprint) : .remotePairingTranscript(peer.publicKeyFingerprint)
        let evidence = result.identity.evidence
        guard result.proof == proof, result.identity.peer == peer,
              evidence.expectedDigest.map({ evidence.actualDigest == $0 }) ?? true else {
            throw IDevicePairingFailure.make(.integrityFailure, request)
        }
        return result.identity
    }

    private func checkCurrent(_ expected: IDevicePairingSelection) async throws {
        let request = expected.request
        try request.validate(currentScope: request.scope, currentGenerations: request.generations, at: clock.now())
        let current: IDevicePairingSelection
        do {
            current = try await readSelection(request)
        } catch {
            try request.validate(currentScope: request.scope, currentGenerations: request.generations, at: clock.now())
            if let failure = error as? Failure {
                throw IDevicePairingFailure.attribute(failure, request)
            }
            throw IDevicePairingFailure.make(error is CancellationError ? .cancelled : .unavailable, request)
        }
        try request.validate(currentScope: current.request.scope, currentGenerations: current.request.generations, at: clock.now())
        guard current == expected else { throw IDevicePairingFailure.make(.staleGeneration, request) }
    }

    private func usable<Value>(_ receipt: NativeExecutionReceipt<Value>, _ request: DeviceRequestContext) throws -> Value {
        switch receipt.effectiveOutcome {
        case .notInvoked(let failure), .requiresReconciliation(_, let failure),
             .returnedWithoutIndependentEffectConfirmation(.failure(let failure)):
            throw IDevicePairingFailure.attribute(failure, request)
        case .returnedWithoutIndependentEffectConfirmation(.success(let value)):
            return value
        }
    }
}

private enum IDevicePairingFailure {
    static func make(_ code: FailureCode, _ request: DeviceRequestContext) -> Failure {
        let cancelled = code == .cancelled
        let classification = FailureClassification(domain: cancelled ? .cancellation : .device, code: code,
            phase: .observing, retry: .never, effectCertainty: cancelled ? .cancelled : .unavailable, recoveryAction: .none)
        return Failure(classification: classification, operationID: request.operation.operationID,
                       attemptID: request.operation.attemptID, scope: request.scope)
    }

    static func attribute(_ failure: Failure, _ request: DeviceRequestContext) -> Failure {
        guard failure.scope.map({ $0 == request.scope }) ?? true,
              failure.operationID.map({ $0 == request.operation.operationID }) ?? true,
              failure.attemptID.map({ $0 == request.operation.attemptID }) ?? true else {
            return make(.staleGeneration, request)
        }
        return Failure(classification: failure.classification, operationID: request.operation.operationID,
                       attemptID: request.operation.attemptID, scope: request.scope)
    }
}
