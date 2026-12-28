import ByStoreDomain
import Foundation

/// Selects and retains verified M08 inputs for one exact M13 developer-image plan.
public struct DdiAcquisition: Sendable {
    public struct Asset: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let input: AcquisitionSpec
        public let origin: DeveloperImageOrigin

        public init(input: AcquisitionSpec, origin: DeveloperImageOrigin) throws {
            guard let digest = input.expectedDigest, input.expectedByteCount != nil,
                  input.source == origin.source, origin.evidence.expectedDigest == digest.digest else {
                throw DdiAcquisition.failure(.integrityFailure, operation: input.operation, scope: input.scope)
            }
            self.input = input
            self.origin = origin
        }

        public var description: String { "DdiAcquisition.Asset(<redacted>)" }
        public var debugDescription: String { description }
    }

    public enum Inputs: Hashable, Sendable {
        /// For a legacy archive, M08's confined archive boundary supplies the
        /// exact protected DMG and signature selections.
        case legacy(image: Asset, signature: Asset)
        case personalized(image: Asset, trustcache: Asset, manifest: Asset)

        fileprivate var ordered: [Asset] {
            switch self {
            case .legacy(let image, let signature): [image, signature]
            case .personalized(let image, let trustcache, let manifest): [image, trustcache, manifest]
            }
        }

        fileprivate var personalization: DeveloperImagePersonalizationRequirement {
            switch self {
            case .legacy: .notRequired
            case .personalized: .required
            }
        }
    }

    public struct Selection: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let target: DeveloperTarget
        public let operatingSystemMajor: Int
        public let operatingSystemBuild: String
        public let architecture: DeveloperArchitecture
        public let inputs: Inputs

        public init(
            target: DeveloperTarget, operatingSystemMajor: Int, operatingSystemBuild: String,
            architecture: DeveloperArchitecture, inputs: Inputs
        ) throws {
            let context = target.capabilityRequest.context
            let assets = inputs.ordered
            guard operatingSystemMajor > 0,
                  (operatingSystemMajor >= 17) == (inputs.personalization == .required),
                  operatingSystemBuild == target.operatingSystemBuild, architecture == target.architecture,
                  inputs.personalization == target.personalization,
                  Set(assets.map { $0.input.expectedDigest }).count == assets.count,
                  Set(assets.map { $0.input.download.downloadID }).count == assets.count else {
                throw DdiAcquisition.failure(.invalidInput, operation: context.operation, scope: context.scope)
            }
            guard assets.allSatisfy({
                $0.input.operation == context.operation && $0.input.scope == context.scope
                    && $0.input.generations == context.generations && $0.input.deadline.instant <= context.deadline.instant
            }) else {
                throw DdiAcquisition.failure(.staleGeneration, operation: context.operation, scope: context.scope)
            }
            self.target = target
            self.operatingSystemMajor = operatingSystemMajor
            self.operatingSystemBuild = operatingSystemBuild
            self.architecture = architecture
            self.inputs = inputs
        }

        public var description: String { "DdiAcquisition.Selection(<redacted>)" }
        public var debugDescription: String { description }
    }

    /// The selection authority checks its authenticated image manifest and
    /// revocation data together with a current M10 target observation.
    public enum Authority: Sendable {
        case approved(selection: Selection, currentTarget: DeveloperTarget, operatingSystemMajor: Int)
        case revoked
        case unavailable
    }

    public struct Staged: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let plan: DeveloperImagePlan
        public let legacySignature: DeveloperImageArtifact?
        fileprivate let leases: [ArtifactLease]

        fileprivate init(plan: DeveloperImagePlan, legacySignature: DeveloperImageArtifact?, leases: [ArtifactLease]) {
            self.plan = plan
            self.legacySignature = legacySignature
            self.leases = leases
        }

        public var description: String { "DdiAcquisition.Staged(<redacted>)" }
        public var debugDescription: String { description }
    }

    public typealias ReadAuthority = @Sendable (Selection) async throws -> Authority
    public typealias Acquire = @Sendable (AcquisitionSpec, AcquisitionPolicy) async throws -> ArtifactLease
    public typealias Verify = @Sendable (ArtifactLease, Asset) async throws -> VerificationReport
    public typealias Release = @Sendable (ArtifactLease) async -> Void

    private let readAuthority: ReadAuthority
    private let acquire: Acquire
    private let verify: Verify
    private let release: Release
    private let clock: any MonotonicClock

    public init(
        readAuthority: @escaping ReadAuthority, acquire: @escaping Acquire, verify: @escaping Verify,
        release: @escaping Release, clock: any MonotonicClock
    ) {
        self.readAuthority = readAuthority
        self.acquire = acquire
        self.verify = verify
        self.release = release
        self.clock = clock
    }

    public func stage(_ selection: Selection, policy: AcquisitionPolicy) async throws -> Staged {
        let target = selection.target
        let context = target.capabilityRequest.context
        let assets = selection.inputs.ordered
        var borrowed: [ArtifactLease] = []
        do {
            try checkpoint(selection, policy: policy)
            try await checkAuthority(selection, policy: policy)
            var verified: [DeveloperImageArtifact] = []
            for asset in assets {
                let lease = try await acquire(asset.input, policy)
                guard !borrowed.contains(where: { $0.id == lease.id }) else {
                    throw Self.failure(.integrityFailure, operation: context.operation, scope: context.scope)
                }
                borrowed.append(lease)
                try validateLease(lease, for: asset)
                try await checkAuthority(selection, policy: policy)
                let report = try await verify(lease, asset)
                try validateLease(lease, for: asset)
                guard report.manifestID == lease.artifact.manifestID else {
                    throw Self.failure(.integrityFailure, operation: context.operation, scope: context.scope)
                }
                verified.append(try DeveloperImageArtifact(reference: lease.artifact, verification: report))
                try await checkAuthority(selection, policy: policy)
            }

            for (asset, lease) in zip(assets, borrowed) { try validateLease(lease, for: asset) }
            let signature: DeveloperImageArtifact?
            let trustcache: DeveloperImageArtifact?
            let manifest: DeveloperImageArtifact?
            switch selection.inputs {
            case .legacy:
                signature = verified[1]
                trustcache = nil
                manifest = nil
            case .personalized:
                signature = nil
                trustcache = verified[1]
                manifest = verified[2]
            }
            let image = try DeveloperImagePlan(target: target, acquisition: assets[0].input, origin: assets[0].origin,
                image: verified[0], trustcache: trustcache, manifest: manifest,
                operatingSystemBuild: selection.operatingSystemBuild, architecture: selection.architecture,
                personalization: selection.inputs.personalization)
            return Staged(plan: image, legacySignature: signature, leases: borrowed)
        } catch {
            await releaseLeases(borrowed)
            if let failure = error as? Failure { throw failure }
            let code: FailureCode = error is CancellationError ? .cancelled : (error is URLError ? .transportFailure : .unavailable)
            throw Self.failure(code, operation: context.operation, scope: context.scope)
        }
    }

    /// Returns only this borrower's claims to M08. The retained files and any
    /// distinct journal holds continue under their original owner.
    public func release(_ stage: Staged) async { await releaseLeases(stage.leases) }

    private func releaseLeases(_ leases: [ArtifactLease]) async {
        for lease in leases.reversed() { await release(lease) }
    }

    private func validateLease(_ lease: ArtifactLease, for asset: Asset) throws {
        let input = asset.input
        try lease.validate(operation: input.operation, scope: input.scope, generations: input.generations, at: clock.now())
        guard lease.deadline.instant <= input.deadline.instant, lease.artifact.id.digest == input.expectedDigest,
              lease.artifact.byteCount == input.expectedByteCount else {
            throw Self.failure(.integrityFailure, operation: input.operation, scope: input.scope)
        }
    }

    private func checkpoint(_ selection: Selection, policy: AcquisitionPolicy) throws {
        let context = selection.target.capabilityRequest.context
        let now = clock.now()
        try context.validate(currentScope: context.scope, currentGenerations: context.generations, at: now,
                             expectedDevice: selection.target.deviceID)
        for asset in selection.inputs.ordered {
            try asset.input.validate(policy: policy, operation: context.operation, scope: context.scope,
                                     generations: context.generations, at: now)
        }
    }

    private func checkAuthority(_ selection: Selection, policy: AcquisitionPolicy) async throws {
        try checkpoint(selection, policy: policy)
        let result = try await readAuthority(selection)
        try checkpoint(selection, policy: policy)
        let context = selection.target.capabilityRequest.context
        switch result {
        case .revoked:
            throw Self.failure(.userRejected, operation: context.operation, scope: context.scope)
        case .unavailable:
            throw Self.failure(.unavailable, operation: context.operation, scope: context.scope)
        case .approved(let approved, let live, let operatingSystemMajor):
            let liveContext = live.capabilityRequest.context
            try liveContext.validate(currentScope: context.scope, currentGenerations: context.generations,
                                     at: clock.now(), expectedDevice: selection.target.deviceID)
            guard approved == selection, liveContext.operation == context.operation,
                  live.identity.peer == selection.target.identity.peer,
                  live.architecture == selection.architecture, live.operatingSystemBuild == selection.operatingSystemBuild,
                  live.personalization == selection.inputs.personalization, operatingSystemMajor == selection.operatingSystemMajor,
                  live.capabilityRequest.key == selection.target.capabilityRequest.key else {
                throw Self.failure(.staleGeneration, operation: context.operation, scope: context.scope)
            }
        }
    }

    private static func failure(_ code: FailureCode, operation: OperationIdentity, scope: Scope) -> Failure {
        let domain: FailureDomain
        switch code {
        case .userRejected, .integrityFailure: domain = .security
        case .transportFailure: domain = .transport
        case .cancelled: domain = .cancellation
        default: domain = .artifact
        }
        let classification = FailureClassification(domain: domain, code: code, phase: .acquiring, retry: .never,
            effectCertainty: code == .cancelled ? .cancelled : .unavailable, recoveryAction: .none)
        return Failure(classification: classification, operationID: operation.operationID,
                       attemptID: operation.attemptID, scope: scope)
    }
}
