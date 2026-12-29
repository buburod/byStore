import ByStoreDomain
import CryptoKit
import Foundation
import Security

/// One explicitly selected C service. A successful peer probe is not an M10
/// qualification, a service lease, or a reason to switch away from IDevice.
struct LibIMobileDeviceBackend: Sendable, CustomDebugStringConvertible {
    /// Issued by the handshake verifier for this borrowed connection only.
    /// The stock C SSL-success flag cannot supply either of these results.
    enum Channel: Sendable, CustomDebugStringConvertible {
        case lockdownTLS(leafDER: Data)
        case remotePairingTLSPSK(IDevicePeerProof)

        var debugDescription: String { "LibIMobileDeviceBackend.Channel(<redacted>)" }

        fileprivate func authenticates(_ peer: PairingPeerBinding) -> Bool {
            switch (self, peer.protocolKind) {
            case (.lockdownTLS(let der), .lockdown):
                // Same external key representation and bound as the M10 pairing file.
                guard !der.isEmpty, der.count <= 64 * 1024,
                      let certificate = SecCertificateCreateWithData(nil, der as CFData),
                      SecCertificateCopyData(certificate) as Data == der,
                      let key = SecCertificateCopyKey(certificate),
                      let bytes = SecKeyCopyExternalRepresentation(key, nil) as Data?,
                      let digest = try? SHA256Digest(bytes: Data(SHA256.hash(data: bytes))) else { return false }
                return PublicKeyFingerprint(digest: digest) == peer.publicKeyFingerprint
            case (.remotePairingTLSPSK(let verified), .remotePairing):
                return verified == .remotePairingTranscript(peer.publicKeyFingerprint)
            default:
                return false
            }
        }
    }

    let identity: DeviceIdentitySnapshot
    let request: CapabilityRequest
    private let selection: IDevicePairingSelection
    private let clock: any MonotonicClock
    var debugDescription: String { "LibIMobileDeviceBackend(<redacted>)" }

    private init(identity: DeviceIdentitySnapshot, request: CapabilityRequest,
                 selection: IDevicePairingSelection, clock: any MonotonicClock) {
        self.identity = identity
        self.request = request
        self.selection = selection
        self.clock = clock
    }

    /// The expected peer comes from M10, independently of the RP controller
    /// record. No cached UDID, facade initialization flag or raw pair response.
    /// The native owner is responsible for closing the handle after the borrow.
    static func bootstrap<Handle: Sendable>(
        preference: M10GatewayBackendPreference, request: CapabilityRequest,
        selection: IDevicePairingSelection, owner: NativeHandleOwner<Handle>, clock: any MonotonicClock,
        current: @escaping @Sendable (DeviceRequestContext) async throws -> (CapabilityRequest, IDevicePairingSelection),
        authenticate: @escaping @Sendable (Handle) -> Result<(NativeSessionBinding, Channel), Failure>,
        readLive: @escaping IDevicePairingSession<Handle>.ReadIdentity
    ) async throws -> Self {
        let key = request.key
        guard preference == .libimobiledevice, key.backend.identifier == preference.rawValue,
              request.context == selection.request, key.route == selection.session.route,
              key.protocolKind == selection.record.peer.protocolKind,
              key.protocolKind != .remotePairing || key.route != .usb,
              key.artifactDigest == selection.session.backendArtifact,
              selection.serviceGeneration.map({ $0.serviceID == key.service }) ?? true else {
            throw failure(.invalidInput, request)
        }
        let session = IDevicePairingSession(owner: owner, clock: clock, readSelection: { context in
            let (live, selected) = try await current(context)
            guard live == request else { throw failure(.staleGeneration, request) }
            return selected
        }, acknowledge: { handle, expected in
            authenticate(handle).flatMap { binding, channel in
                guard binding == expected.session else { return .failure(failure(.staleGeneration, request)) }
                guard channel.authenticates(expected.record.peer) else {
                    return .failure(failure(.integrityFailure, request))
                }
                return .success(expected)
            }
        }, readIdentity: readLive)
        let identity = try await session.verifiedIdentity(for: selection)
        try request.context.validate(currentScope: selection.session.scope,
            currentGenerations: selection.request.generations, at: clock.now(), expectedDevice: request.target)
        guard identity.operatingSystemBuild == key.osBuild else { throw failure(.staleGeneration, request) }
        return Self(identity: identity, request: request, selection: selection, clock: clock)
    }

    /// Use the exact qualified service, not an earlier probe or a lease for a
    /// different backend. AFC can acknowledge staged bytes only. Installation
    /// remains a separate journaled command following independent readback.
    func transfer(owner: NativeHandleOwner<CTransferAdapter.File>, current: IDevicePairingSelection,
                  qualification: CapabilitySnapshot, lease: DeviceLease, command: DeviceCommand,
                  effect: EffectIntent) throws -> CTransferAdapter {
        guard selection == current, selection.record.status == .authenticated,
              request.capability == .artifactTransfer, request.key.service.rawValue == "com.apple.afc",
              lease.serviceGeneration == selection.serviceGeneration,
              case .qualified = qualification.status, lease.expiresAt <= qualification.expiresAt else {
            throw Self.failure(.unavailable, request)
        }
        try qualification.validate(for: request, currentScope: current.session.scope,
                                   currentGenerations: current.request.generations, at: clock.now())
        let binding = try NativeOwnerContext(deviceID: request.target, generations: current.request.generations,
            serviceGeneration: lease.serviceGeneration, session: current.session)
        return try CTransferAdapter(owner: owner, binding: binding, request: request.context, command: command,
                                    effect: effect, lease: lease, clock: clock)
    }

    /// Consume an already decoded native response to a single profile mutation.
    /// MCInstall is not Misagent. Even success still requires profile readback.
    func mcInstallAcknowledgement(_ response: [String: Any], current: IDevicePairingSelection) throws -> RedactedEvidence {
        guard selection == current, current.record.status == .authenticated, current.serviceGeneration != nil,
              request.key.service.rawValue == "com.apple.mobile.MCInstall.shim.remote",
              request.capability == .profileInstall || request.capability == .profileRemove else {
            throw Self.failure(.staleGeneration, request, submitted: true)
        }
        guard !Task.isCancelled else { throw Self.failure(.cancelled, request, submitted: true) }
        guard !request.context.deadline.isExpired(at: clock.now()) else {
            throw Self.failure(.deadlineExceeded, request, submitted: true)
        }
        guard let status = response["Status"] as? NSNumber, CFGetTypeID(status) == CFNumberGetTypeID(),
              !CFNumberIsFloatType(status), status.compare(0) != .orderedAscending,
              response["Error"] == nil, response["ErrorChain"] == nil else {
            throw Self.failure(.integrityFailure, request, submitted: true)
        }
        guard status.compare(0) == .orderedSame else {
            throw Self.failure(.backendFailure, request, submitted: true)
        }
        return RedactedEvidence(level: .serviceAcknowledged)
    }

    private static func failure(_ code: FailureCode, _ request: CapabilityRequest, submitted: Bool = false) -> Failure {
        let context = request.context
        return Failure(classification: .init(domain: code == .cancelled ? .cancellation : .device,
            code: code, phase: .observing, retry: submitted ? .afterReconciliation : .never,
            effectCertainty: submitted ? .unknown : .unavailable, recoveryAction: submitted ? .reconcileEffect : .none),
            operationID: context.operation.operationID, attemptID: context.operation.attemptID, scope: context.scope)
    }
}
