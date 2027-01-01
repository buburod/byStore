import ByStoreDomain

/// A shortcut borrows its system file only while M08 copies it. The frozen M11
/// request, permissions and installed readback are the ordinary install path.
/// Composition keeps the file's access lifetime around `execute`; a URL is not
/// an installation approval and is never retained by this workflow.
public actor InstallIpaShortcut {
    public typealias Current = @Sendable (LocalIpaInstallation.Request) async throws -> Void
    public typealias Copy = @Sendable (AcquisitionSpec) async throws -> ArtifactLease

    private let installation: LocalIpaInstallation
    private let clock: any MonotonicClock
    private let current: Current
    private let copy: Copy
    private let release: @Sendable (ArtifactLease) async -> Void
    private var used = false

    public init(installation: LocalIpaInstallation, clock: any MonotonicClock,
                current: @escaping Current, copy: @escaping Copy,
                release: @escaping @Sendable (ArtifactLease) async -> Void) {
        self.installation = installation
        self.clock = clock
        self.current = current
        self.copy = copy
        self.release = release
    }

    /// One invocation per admitted operation. Unknown outcomes retain the
    /// original M11 recovery and cannot be retried by replaying the shortcut.
    public func execute(_ request: LocalIpaInstallation.Request) async throws -> FullInstallation.Result {
        guard !used else { throw failure(.unavailable, request) }
        used = true
        guard case .localSelection = request.installation.acquisition.source else {
            throw failure(.invalidInput, request)
        }
        try await check(request)
        let captured: ArtifactLease
        do { captured = try await copy(request.installation.acquisition) }
        catch { throw normalized(error, request) }
        do {
            try await check(request)
            let input = request.installation.acquisition
            try captured.validate(operation: input.operation, scope: input.scope,
                                  generations: input.generations, at: clock.now())
            guard case .imported(let selected, _, _) = request.installation.selection.selectedApplications[0],
                  captured.artifact.id == selected,
                  input.expectedByteCount.map({ captured.artifact.byteCount == $0 }) ?? true,
                  captured.deadline.instant <= input.deadline.instant else {
                throw failure(.integrityFailure, request)
            }
            let result = try await installation.execute(request)
            // M11 retains its own original-resource hold for partial/unknown
            // results. Release only this ingress copy's lease through M08.
            await release(captured)
            return result
        } catch {
            await release(captured)
            throw normalized(error, request)
        }
    }

    private func check(_ request: LocalIpaInstallation.Request) async throws {
        try checkLifetime(request)
        do { try await current(request) }
        catch { throw normalized(error, request) }
        try checkLifetime(request)
    }

    private func checkLifetime(_ request: LocalIpaInstallation.Request) throws {
        if Task.isCancelled { throw failure(.cancelled, request) }
        if clock.now() >= request.installation.acquisition.deadline.instant {
            throw failure(.deadlineExceeded, request)
        }
    }

    private func failure(_ code: FailureCode, _ request: LocalIpaInstallation.Request) -> Failure {
        Failure(classification: .init(domain: code == .cancelled || code == .deadlineExceeded ? .cancellation : .application,
            code: code, phase: .validating, retry: .never,
            effectCertainty: code == .cancelled ? .cancelled : .unavailable, recoveryAction: .none),
            operationID: request.installation.identity.operationID, attemptID: request.installation.attempt,
            scope: request.installation.selection.scope)
    }

    private func normalized(_ error: Error, _ request: LocalIpaInstallation.Request) -> Failure {
        if let typed = error as? Failure { return typed }
        return failure(error is CancellationError ? .cancelled : .unavailable, request)
    }
}
