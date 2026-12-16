import ByStoreDomain
import CryptoKit
import Foundation
import Security
import Dispatch

/// Authenticates certificate trust and OCSP status with Apple's Security framework. Production
/// construction has no trust-anchor parameter: the platform trust store remains authoritative.
/// OCSP is the only selected revocation method and a positive response is mandatory for `good`.
public struct OCSPClient: CertificateStatusEvaluationPort {
    private let evaluate: @Sendable (
        IdentityCertificateMaterialRead,
        Date,
        MonotonicDeadline
    ) async -> OCSPTrustAssessment

    public init() {
        evaluate = Self.evaluateWithSecurity
    }

    /// Deterministic evaluator seam for package tests. It is module-internal and cannot be used
    /// by an app or caller to select production trust anchors or manufacture platform evidence.
    init(testEvaluator: @escaping @Sendable (IdentityCertificateMaterialRead, Date) -> OCSPTrustAssessment) {
        evaluate = { material, date, _ in testEvaluator(material, date) }
    }

    public func evaluateCertificateStatus(
        _ request: CertificateStatusEvaluationRequest
    ) async throws -> CertificateStatusEvidence {
        try request.validate(at: Self.monotonicNow())
        let assessment = await evaluate(request.material, request.requestedAt, request.deadline)
        try request.validate(at: Self.monotonicNow())

        switch assessment {
        case .good(let validUntil):
            return try CertificateStatusEvidence(
                identity: request.material.identity,
                certificateID: request.material.certificateID,
                status: .good,
                evidenceLevel: .cryptographicallyVerified,
                observedAt: request.requestedAt,
                platformValidUntil: validUntil,
                nextAction: nil
            )
        case .revoked:
            // The evaluator cannot attribute Apple's chain-level revoked result to the exact
            // requested leaf. Preserve uncertainty instead of emitting certificate-specific data.
            return try CertificateStatusEvidence(
                identity: request.material.identity,
                certificateID: request.material.certificateID,
                status: .unknown,
                evidenceLevel: nil,
                observedAt: nil,
                platformValidUntil: nil,
                nextAction: .inspectIdentity
            )
        case .unavailable:
            return try CertificateStatusEvidence(
                identity: request.material.identity,
                certificateID: request.material.certificateID,
                status: .unavailable,
                evidenceLevel: nil,
                observedAt: nil,
                platformValidUntil: nil,
                nextAction: .retryWhenAvailable
            )
        case .unknown:
            return try CertificateStatusEvidence(
                identity: request.material.identity,
                certificateID: request.material.certificateID,
                status: .unknown,
                evidenceLevel: nil,
                observedAt: nil,
                platformValidUntil: nil,
                nextAction: .inspectIdentity
            )
        }
    }

    private static func evaluateWithSecurity(
        _ material: IdentityCertificateMaterialRead,
        _ date: Date,
        _ deadline: MonotonicDeadline
    ) async -> OCSPTrustAssessment {
        await OCSPSecurityEvaluation.evaluate(material, at: date, deadline: deadline)
    }

    private static func monotonicNow() -> MonotonicInstant {
        MonotonicInstant(uptimeNanoseconds: DispatchTime.now().uptimeNanoseconds)
    }
}

/// Internal test seam for deterministic offline platform verification. Production never supplies
/// an anchor or response; Apple Security acquires OCSP by the policy-bound platform path.
enum OCSPSecurityEvaluation {
    static func evaluate(
        _ material: IdentityCertificateMaterialRead,
        at date: Date,
        deadline: MonotonicDeadline
    ) async -> OCSPTrustAssessment {
        await evaluate(material, at: date, deadline: deadline, fixtureAnchors: nil, fixtureResponse: nil)
    }

    static func evaluateFixture(
        _ material: IdentityCertificateMaterialRead,
        at date: Date,
        deadline: MonotonicDeadline,
        anchorDER: Data,
        ocspResponse: Data?
    ) async -> OCSPTrustAssessment {
        await evaluate(
            material,
            at: date,
            deadline: deadline,
            fixtureAnchors: [anchorDER],
            fixtureResponse: ocspResponse
        )
    }

    private static func evaluate(
        _ material: IdentityCertificateMaterialRead,
        at date: Date,
        deadline: MonotonicDeadline,
        fixtureAnchors: [Data]?,
        fixtureResponse: Data?
    ) async -> OCSPTrustAssessment {
        guard let digest = try? SHA256Digest(bytes: Data(SHA256.hash(data: material.leafDER))),
              CertificateID(digest: digest) == material.certificateID,
              let issuerDER = material.issuerDER else {
            return .unknown
        }
        guard let leaf = SecCertificateCreateWithData(nil, material.leafDER as CFData),
              let issuer = SecCertificateCreateWithData(nil, issuerDER as CFData),
              let revocationPolicy = SecPolicyCreateRevocation(
                Self.revocationOptions(isFixture: fixtureAnchors != nil)
              ) as SecPolicy? else {
            return .unknown
        }

        let policies = [SecPolicyCreateBasicX509(), revocationPolicy] as CFArray
        let certificates = [leaf, issuer] as CFArray
        var trust: SecTrust?
        guard SecTrustCreateWithCertificates(certificates, policies, &trust) == errSecSuccess,
              let trust else {
            return .unknown
        }
        if let fixtureAnchors {
            let anchors = fixtureAnchors.compactMap { SecCertificateCreateWithData(nil, $0 as CFData) }
            guard !anchors.isEmpty,
                  anchors.count == fixtureAnchors.count,
                  SecTrustSetAnchorCertificates(trust, anchors as CFArray) == errSecSuccess,
                  SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess else {
                return .unknown
            }
            if let fixtureResponse,
               SecTrustSetOCSPResponse(trust, fixtureResponse as CFData) != errSecSuccess {
                return .unknown
            }
        }
        guard SecTrustSetVerifyDate(trust, date as CFDate) == errSecSuccess,
              // This API controls network retrieval of missing intermediates. OCSP evidence
              // acquisition is separately controlled by the revocation policy below.
              SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess else {
            return .unavailable
        }

        let queue = DispatchQueue(label: "com.bystore.certificate-status", qos: .utility)
        let evaluation = OCSPPlatformEvaluation(
            trust: trust,
            date: date,
            expectedLeafDER: material.leafDER,
            expectedIssuerDER: issuerDER
        )
        let gate = OCSPEvaluationCompletionGate()
        let result = await gate.wait(until: deadline) { completion in
            evaluation.start(on: queue, completion: completion)
        }
        return result ?? .unavailable
    }

    private static func revocationOptions(isFixture: Bool) -> CFOptionFlags {
        var options = CFOptionFlags(kSecRevocationOCSPMethod | kSecRevocationRequirePositiveResponse)
        if isFixture {
            // Fixture verification must never contact an OCSP responder.
            options |= CFOptionFlags(kSecRevocationNetworkAccessDisabled)
        }
        return options
    }
}

/// Owns the native trust object until Security's completion callback returns, even if the
/// requesting task is cancelled or its deadline expires first.
private final class OCSPPlatformEvaluation: @unchecked Sendable {
    private let trust: SecTrust
    private let date: Date
    private let expectedLeafDER: Data
    private let expectedIssuerDER: Data

    init(trust: SecTrust, date: Date, expectedLeafDER: Data, expectedIssuerDER: Data) {
        self.trust = trust
        self.date = date
        self.expectedLeafDER = expectedLeafDER
        self.expectedIssuerDER = expectedIssuerDER
    }

    func start(
        on queue: DispatchQueue,
        completion: @escaping @Sendable (OCSPTrustAssessment) -> Void
    ) {
        queue.async { [self] in
            let status = SecTrustEvaluateAsyncWithError(trust, queue) { [self] evaluatedTrust, trusted, error in
                completion(Self.assessment(
                    trust: evaluatedTrust,
                    trusted: trusted,
                    error: error,
                    date: date,
                    expectedLeafDER: expectedLeafDER,
                    expectedIssuerDER: expectedIssuerDER
                ))
            }
            guard status == errSecSuccess else {
                completion(Self.assessment(forStartStatus: status))
                return
            }
        }
    }

    private static func assessment(
        trust: SecTrust,
        trusted: Bool,
        error: CFError?,
        date: Date,
        expectedLeafDER: Data,
        expectedIssuerDER: Data
    ) -> OCSPTrustAssessment {
        guard Self.evaluatedChainMatches(
            trust,
            expectedLeafDER: expectedLeafDER,
            expectedIssuerDER: expectedIssuerDER
        ) else {
            return .unknown
        }
        let result = SecTrustCopyResult(trust) as NSDictionary?
        let checked = result?.object(forKey: kSecTrustRevocationChecked) as? Bool ?? false
        let validUntil = result?.object(forKey: kSecTrustRevocationValidUntilDate) as? Date

        if trusted {
            guard checked, let validUntil,
                  validUntil.timeIntervalSince1970.isFinite,
                  validUntil > date else {
                return .unknown
            }
            return .good(validUntil: validUntil)
        }

        guard let error else { return .unknown }
        let code = CFErrorGetCode(error)
        if code == Int(errSecCertificateRevoked) {
            // This is a chain-level trust failure. The code does not identify which chain
            // certificate was revoked, so it cannot establish leaf-specific evidence.
            return .unknown
        }
        if code == Int(errSecOCSPUnavailable) || code == Int(errSecNetworkFailure)
            || code == Int(errSecNotAvailable) {
            return .unavailable
        }
        return .unknown
    }

    private static func evaluatedChainMatches(
        _ trust: SecTrust,
        expectedLeafDER: Data,
        expectedIssuerDER: Data
    ) -> Bool {
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              chain.count >= 2 else { return false }
        let leafDER = SecCertificateCopyData(chain[0]) as Data
        let issuerDER = SecCertificateCopyData(chain[1]) as Data
        return leafDER == expectedLeafDER && issuerDER == expectedIssuerDER
    }

    private static func assessment(forStartStatus status: OSStatus) -> OCSPTrustAssessment {
        if status == errSecOCSPUnavailable || status == errSecNetworkFailure || status == errSecNotAvailable {
            return .unavailable
        }
        return .unknown
    }
}

/// Races one platform callback against cancellation and the monotonic deadline. The lock makes
/// completion exactly once; a late native callback remains safe and is ignored after completion.
final class OCSPEvaluationCompletionGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<OCSPTrustAssessment?, Never>?
    private var finished = false
    private var result: OCSPTrustAssessment?
    private var timer: DispatchSourceTimer?

    func wait(
        until deadline: MonotonicDeadline,
        start: @escaping @Sendable (@escaping @Sendable (OCSPTrustAssessment) -> Void) -> Void
    ) async -> OCSPTrustAssessment? {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard install(continuation) else { return }
                scheduleTimer(until: deadline)
                guard canStart else { return }
                start { [weak self] result in self?.finish(result) }
            }
        } onCancel: {
            finish(nil)
        }
    }

    private var canStart: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !finished
    }

    private func install(_ continuation: CheckedContinuation<OCSPTrustAssessment?, Never>) -> Bool {
        lock.lock()
        if finished {
            let result = self.result
            lock.unlock()
            continuation.resume(returning: result)
            return false
        }
        self.continuation = continuation
        lock.unlock()
        return true
    }

    private func scheduleTimer(until deadline: MonotonicDeadline) {
        guard deadline.instant.uptimeNanoseconds != UInt64.max else { return }
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.setEventHandler { [weak self] in self?.finish(nil) }
        timer.schedule(deadline: DispatchTime(uptimeNanoseconds: deadline.instant.uptimeNanoseconds))
        timer.resume()

        lock.lock()
        let shouldCancel = finished
        if !shouldCancel { self.timer = timer }
        lock.unlock()
        if shouldCancel { timer.cancel() }
    }

    private func finish(_ result: OCSPTrustAssessment?) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        self.result = result
        let continuation = self.continuation
        self.continuation = nil
        let timer = self.timer
        self.timer = nil
        lock.unlock()

        timer?.setEventHandler {}
        timer?.cancel()
        continuation?.resume(returning: result)
    }
}

enum OCSPTrustAssessment: Sendable {
    case good(validUntil: Date)
    case revoked(validUntil: Date?)
    case unavailable
    case unknown
}
