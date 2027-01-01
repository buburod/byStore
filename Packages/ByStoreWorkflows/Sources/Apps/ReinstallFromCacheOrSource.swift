import ByStoreDomain

/// An explicit reinstall chooses one input and runs the existing full sequence.
/// Missing retained bytes never silently select a source, new file or full resign.
public actor ReinstallFromCacheOrSource {
    public enum Input: Sendable, CustomDebugStringConvertible {
        case retainedPayload
        case source(ReleaseDescriptor, TargetCompatibility)
        case newArchive
        public var debugDescription: String { "ReinstallFromCacheOrSource.Input(<redacted>)" }
    }

    public struct Request: Sendable, CustomDebugStringConvertible {
        public let installed: InstalledApplicationRecord
        public let installation: FullInstallation.Request
        public let input: Input

        public init(installed: InstalledApplicationRecord, installation: FullInstallation.Request,
                    input: Input, at now: MonotonicInstant) throws {
            guard installation.command == .reinstall, installed.activity != .tombstone,
                  installed.scope == installation.selection.scope,
                  installation.selection.selectedApplications == [.installed(id: installed.installedApplicationID,
                    key: installed.key, revision: installed.revision)],
                  installation.originalBundleID == installed.originalMainBundleID else {
                throw reinstallFailure(.staleGeneration, installation)
            }
            switch input {
            case .retainedPayload:
                guard let original = installed.artifactID, installed.manifestID != nil,
                      installation.acquisition.expectedDigest == original.digest,
                      installation.acquisition.releaseID == installed.releaseID else {
                    throw reinstallFailure(.unavailable, installation)
                }
            case .source(let release, let target):
                guard release.key.sourceApplication.originalBundleID == installed.originalMainBundleID,
                      try release.select(for: target, at: now) == installation.acquisition else {
                    throw reinstallFailure(.staleGeneration, installation)
                }
            case .newArchive:
                guard installation.acquisition.releaseID == nil else {
                    throw reinstallFailure(.invalidInput, installation)
                }
            }
            self.installed = installed
            self.installation = installation
            self.input = input
        }
        public var debugDescription: String { "ReinstallFromCacheOrSource.Request(<redacted>)" }
    }

    private let pipeline: FullInstallation
    private let select: SourceReleaseSelection.Select?
    private let current: @Sendable (Request) async throws -> Void
    private let clock: any MonotonicClock
    private var consumed = false

    public init(pipeline: FullInstallation, current: @escaping @Sendable (Request) async throws -> Void,
                select: SourceReleaseSelection.Select? = nil, clock: any MonotonicClock) {
        self.pipeline = pipeline
        self.select = select
        self.current = current
        self.clock = clock
    }

    public func execute(_ request: Request) async throws -> FullInstallation.Result {
        guard !consumed else { throw reinstallFailure(.unavailable, request.installation) }
        consumed = true
        do {
            try await check(request)
            if case .source(let release, let target) = request.input {
                guard let select else { throw reinstallFailure(.unavailable, request.installation) }
                let expected = try release.select(for: target, at: clock.now())
                let uncertain = FailureClassification(domain: .persistence, code: .unknownOutcome, phase: .committing,
                    retry: .afterReconciliation, effectCertainty: .unknown, recoveryAction: .reconcileEffect)
                let selected: AcquisitionSpec
                do { selected = try await select(release.id, target) }
                catch { throw Failure.normalized(error, as: uncertain) }
                guard selected == expected else { throw Failure(classification: uncertain) }
                do {
                    try await check(request)
                    try target.validate(at: clock.now())
                } catch {
                    // M09 has already recorded the exact selection. Cancellation or a
                    // changed generation cannot turn that receipt into an unused choice.
                    let value = Failure.normalized(error, as: uncertain)
                    throw Failure(classification: .init(domain: value.domain, code: value.code, phase: .committing,
                        retry: .afterReconciliation, effectCertainty: .confirmed, recoveryAction: .reconcileEffect),
                        backendCode: value.backendCode)
                }
            }
            return try await pipeline.execute(request.installation)
        } catch {
            let code: FailureCode = error is CancellationError ? .cancelled : .backendFailure
            let fallback = reinstallFailure(code, request.installation)
            let value = Failure.normalized(error, as: fallback.classification)
            throw Failure(classification: value.classification, operationID: request.installation.identity.operationID,
                attemptID: request.installation.attempt, scope: request.installed.scope, backendCode: value.backendCode)
        }
    }

    private func check(_ request: Request) async throws {
        if Task.isCancelled { throw reinstallFailure(.cancelled, request.installation) }
        guard !request.installation.operation.deadline.isExpired(at: clock.now()) else {
            throw reinstallFailure(.deadlineExceeded, request.installation)
        }
        try await current(request)
        if Task.isCancelled { throw reinstallFailure(.cancelled, request.installation) }
        guard !request.installation.operation.deadline.isExpired(at: clock.now()) else {
            throw reinstallFailure(.deadlineExceeded, request.installation)
        }
    }
}

private func reinstallFailure(_ code: FailureCode, _ input: FullInstallation.Request) -> Failure {
    Failure(classification: .init(domain: code == .cancelled ? .cancellation : .application, code: code,
        phase: .acquiring, retry: .never, effectCertainty: code == .cancelled ? .cancelled : .unavailable,
        recoveryAction: .none), operationID: input.identity.operationID, attemptID: input.attempt,
        scope: input.selection.scope)
}
