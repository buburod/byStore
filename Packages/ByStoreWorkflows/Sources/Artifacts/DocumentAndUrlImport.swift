import ByStoreDomain

/// The caller constructs an acquisition from an explicit file or URL selection. SET-049
/// chooses the default entry point. It does not reinterpret an explicit selection.
public struct DocumentImportIntent: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let acquisition: AcquisitionSpec
    public let configuration: M08FrozenJobConfiguration
    public let acquisitionPolicy: AcquisitionPolicy
    public let archivePolicy: ArchivePolicy

    public init(
        acquisition: AcquisitionSpec, configuration: M08FrozenJobConfiguration,
        acquisitionPolicy: AcquisitionPolicy, archivePolicy: ArchivePolicy
    ) throws {
        guard configuration.scope.identity.installationID == acquisition.scope.installationID else {
            throw documentImportFailure(.staleGeneration, acquisition)
        }
        self.acquisition = acquisition
        self.configuration = configuration
        self.acquisitionPolicy = acquisitionPolicy
        self.archivePolicy = archivePolicy
    }

    public var defaultSource: M08AppImportSourceMode { configuration.configuration.appImportSourceMode }
    public var description: String { "DocumentImportIntent(<redacted>)" }
    public var debugDescription: String { description }
}

public struct InspectedDocumentImport: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    /// The caller takes responsibility for releasing this lease upon receiving a ready result.
    public let lease: ArtifactLease
    public let manifest: BundleManifest

    fileprivate init(lease: ArtifactLease, manifest: BundleManifest) {
        self.lease = lease
        self.manifest = manifest
    }

    public var description: String { "InspectedDocumentImport(<redacted>)" }
    public var debugDescription: String { description }
}

public enum DocumentImportDelivery: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case waitingForActivation
    case ready(InspectedDocumentImport)

    public var description: String { "DocumentImportDelivery(<redacted>)" }
    public var debugDescription: String { description }
}

/// One transient import slot per scene. M08's owner handles durable acquisition and immutable
/// file identity. The slot holds no raw path, credentials or installation authority.
public actor DocumentAndURLImport {
    public typealias CurrentContext = @Sendable () async throws -> (scope: Scope, generations: ContextGenerations)

    private enum Pending {
        case remote(DocumentImportIntent)
        case inspected(DocumentImportIntent, InspectedDocumentImport)
    }

    private let current: CurrentContext
    private let clock: any MonotonicClock
    private let acquire: @Sendable (AcquisitionSpec, AcquisitionPolicy) async throws -> ArtifactLease
    private let inspect: @Sendable (ArtifactRef, ArchivePolicy) async throws -> BundleManifest
    private let release: @Sendable (ArtifactLease) async -> Void
    private var pending: Pending?
    private var running = false
    private var sceneIsActive = false

    public init(owner: any ArtifactsPort, clock: any MonotonicClock, current: @escaping CurrentContext) {
        self.init(clock: clock, current: current, acquire: { try await owner.acquire($0, policy: $1) },
                  inspect: { try await owner.inspect($0, policy: $1) }, release: { await owner.release($0) })
    }

    init(
        clock: any MonotonicClock, current: @escaping CurrentContext,
        acquire: @escaping @Sendable (AcquisitionSpec, AcquisitionPolicy) async throws -> ArtifactLease,
        inspect: @escaping @Sendable (ArtifactRef, ArchivePolicy) async throws -> BundleManifest,
        release: @escaping @Sendable (ArtifactLease) async -> Void
    ) {
        self.clock = clock
        self.current = current
        self.acquire = acquire
        self.inspect = inspect
        self.release = release
    }

    /// A file selection is handed to the app's retained-file adapter immediately while the
    /// selection is valid. Presentation may be deferred. Cold URL ingress waits without an
    /// acquisition attempt until the scene invokes activation.
    public func accept(_ intent: DocumentImportIntent, sceneIsActive: Bool) async throws -> DocumentImportDelivery {
        guard !running, pending == nil else { throw documentImportFailure(.unavailable, intent.acquisition) }
        running = true
        self.sceneIsActive = sceneIsActive
        defer { running = false }
        try await check(intent)
        if !self.sceneIsActive, case .remote = intent.acquisition.source {
            pending = .remote(intent)
            return .waitingForActivation
        }
        let result = try await perform(intent)
        if self.sceneIsActive { return .ready(result) }
        pending = .inspected(intent, result)
        return .waitingForActivation
    }

    /// Claim the pending item once. A new scene after process death has no pending item.
    /// Durable effects are reconciled by the acquisition owner using the original identity.
    public func activate() async throws -> InspectedDocumentImport? {
        sceneIsActive = true
        guard !running, let item = pending else { return nil }
        running = true
        pending = nil
        defer { running = false }
        switch item {
        case .remote(let intent):
            try await check(intent)
            let result = try await perform(intent)
            if sceneIsActive { return result }
            pending = .inspected(intent, result)
            return nil
        case .inspected(let intent, let result):
            do {
                try await check(intent)
                try validate(result.lease, against: intent)
                if sceneIsActive { return result }
                pending = item
                return nil
            } catch {
                await release(result.lease)
                throw error
            }
        }
    }

    public func deactivate() { sceneIsActive = false }

    public func discardPending() async {
        guard !running, let item = pending else { return }
        running = true
        pending = nil
        defer { running = false }
        if case .inspected(_, let result) = item { await release(result.lease) }
    }

    private func perform(_ intent: DocumentImportIntent) async throws -> InspectedDocumentImport {
        let input = intent.acquisition
        let lease: ArtifactLease
        do {
            lease = try await acquire(input, intent.acquisitionPolicy)
        } catch let failure as Failure {
            throw failure
        } catch {
            // The port was invoked. An unclassified error cannot prove that storage did not commit.
            throw documentImportFailure(.unknownOutcome, input)
        }
        guard lease.operation == input.operation, lease.scope == input.scope, lease.generations == input.generations else {
            // There is no authority to release a lease attributed to another operation.
            throw documentImportFailure(.unknownOutcome, input)
        }
        do {
            try await check(intent)
            try validate(lease, against: intent)
            let manifest = try await inspect(lease.artifact, intent.archivePolicy)
            try await check(intent)
            try validate(lease, against: intent)
            guard manifest.artifactID == lease.artifact.id,
                  lease.artifact.manifestID.map({ $0 == manifest.id }) ?? true,
                  manifest.expandedByteCount <= intent.archivePolicy.totalExpandedBytes else {
                throw documentImportFailure(.integrityFailure, input)
            }
            return InspectedDocumentImport(lease: lease, manifest: manifest)
        } catch {
            await release(lease)
            if let failure = error as? Failure { throw failure }
            if error is CancellationError { throw documentImportFailure(.cancelled, input) }
            throw documentImportFailure(.unavailable, input)
        }
    }

    private func check(_ intent: DocumentImportIntent) async throws {
        let input = intent.acquisition
        if Task.isCancelled { throw documentImportFailure(.cancelled, input) }
        if input.deadline.isExpired(at: clock.now()) { throw documentImportFailure(.deadlineExceeded, input) }
        let authority: (scope: Scope, generations: ContextGenerations)
        do {
            authority = try await current()
        } catch let failure as Failure {
            throw failure
        } catch is CancellationError {
            throw documentImportFailure(.cancelled, input)
        } catch {
            throw documentImportFailure(.unavailable, input)
        }
        try input.validate(policy: intent.acquisitionPolicy, operation: input.operation, scope: authority.scope,
                           generations: authority.generations, at: clock.now())
    }

    private func validate(_ lease: ArtifactLease, against intent: DocumentImportIntent) throws {
        let input = intent.acquisition
        try lease.validate(operation: input.operation, scope: input.scope, generations: input.generations, at: clock.now())
        guard lease.deadline.instant <= input.deadline.instant,
              lease.artifact.byteCount <= intent.acquisitionPolicy.maximumCompressedBytes,
              input.expectedDigest.map({ $0 == lease.artifact.id.digest }) ?? true,
              input.expectedByteCount.map({ $0 == lease.artifact.byteCount }) ?? true else {
            throw documentImportFailure(.integrityFailure, input)
        }
    }
}

private func documentImportFailure(_ code: FailureCode, _ input: AcquisitionSpec) -> Failure {
    let uncertain = code == .unknownOutcome
    let cancelled = code == .cancelled
    return Failure(classification: FailureClassification(domain: cancelled ? .cancellation : .artifact, code: code,
        phase: .acquiring, retry: uncertain ? .afterReconciliation : .never,
        effectCertainty: uncertain ? .unknown : (cancelled ? .cancelled : .unavailable),
        recoveryAction: uncertain ? .reconcileEffect : .none),
        operationID: input.operation.operationID, attemptID: input.operation.attemptID, scope: input.scope)
}
