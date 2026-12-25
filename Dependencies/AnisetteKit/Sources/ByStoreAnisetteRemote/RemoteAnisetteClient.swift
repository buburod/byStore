import ByStoreDomain
import Foundation

/// Native-free client for one authorized remote provider. M04 remains responsible
/// for active configuration, exchange leases and committing a provisioned candidate.
public struct RemoteAnisetteClient: Sendable {
    /// Opaque provider data must fit the existing M17 protected-value envelope.
    public static let maximumPayloadBytes = 1_048_576

    private let transport: any RemoteAnisetteTransport
    private let clock: any MonotonicClock
    private let currentConfiguration: @Sendable (AnisetteRequest) async throws -> ProviderConfiguration

    public init(
        transport: any RemoteAnisetteTransport, clock: any MonotonicClock,
        currentConfiguration: @escaping @Sendable (AnisetteRequest) async throws -> ProviderConfiguration
    ) {
        self.transport = transport
        self.clock = clock
        self.currentConfiguration = currentConfiguration
    }

    public func headers(
        for request: AnisetteRequest, using configuration: ProviderConfiguration, query: RemoteHeaderQuery
    ) async throws -> AnisetteHeaders {
        if case .providerState(let scope, let identifier, let data) = query {
            try scope.validate(currentScope: request.scope, operation: request.operation)
            try validate(identifier: identifier, request: request)
            try validate(payload: data, request: request)
        }
        let reply = try await readHeaders(query, request: request, configuration: configuration)
        if case .unsupportedVersion = reply, case .providerState = query {
            // The same approved peer may lack the newer protocol. A denied or
            // uncertain request cannot authorize another dispatch.
            let legacy = try await readHeaders(.legacy, request: request, configuration: configuration)
            return try checkedHeaders(legacy, request: request)
        }
        return try checkedHeaders(reply, request: request)
    }

    /// The issuer supplies opaque inputs. Only the exact session may finish,
    /// and the returned material remains an uncommitted M04 candidate.
    public func provision(
        for request: AnisetteRequest, using configuration: ProviderConfiguration,
        identifier: Data, start: Data,
        confirm: @Sendable (Data) async throws -> RemoteProvisioningConfirmation
    ) async throws -> Data {
        try validate(identifier: identifier, request: request)
        try validate(payload: start, request: request)
        try await checkAuthority(request, configuration: configuration)
        let deadline = effectiveDeadline(request, configuration: configuration)
        let connection: any RemoteProvisioningConnection
        do {
            connection = try await transport.openProvisioning(
                endpoint: configuration.endpoint, request: request, deadline: deadline)
        } catch {
            // Without a returned handle, only the transport can reconcile an
            // ambiguous open and its exact original operation.
            let primary = normalized(error, request: request, fallback: .unknownOutcome, certainty: .unknown)
            throw acquisitionError(primary, request: request)
        }

        guard connection.operation == request.operation else {
            throw ProviderAcquisitionRecoveryFailure(
                primaryFailure: failure(.staleGeneration, request: request, certainty: .unknown), operation: request.operation
            )
        }
        let candidate: Data
        var sentFinalInput = false
        do {
            try await checkAuthority(request, configuration: configuration)
            let challenge = try await beginProvisioning(connection, request: request, configuration: configuration,
                                                        identifier: identifier, start: start)
            let confirmation = try await confirm(challenge)
            try await checkAuthority(request, configuration: configuration)
            try validate(payload: confirmation.message, request: request)
            try validate(payload: confirmation.token, request: request)
            sentFinalInput = true
            try await connection.send(.finish(confirmation), deadline: deadline)
            try await checkAuthority(request, configuration: configuration)
            let final = try await connection.receive(deadline: deadline)
            try await checkAuthority(request, configuration: configuration)
            guard case .completed(let data) = final else { throw messageFailure(final, request: request) }
            try validate(payload: data, request: request)
            candidate = data
        } catch {
            let primary = normalized(error, request: request,
                                     fallback: sentFinalInput ? .unknownOutcome : .transportFailure,
                                     certainty: sentFinalInput ? .unknown : .unavailable)
            do {
                try await connection.close()
            } catch {
                throw ProviderCleanupRecoveryFailure(primaryFailure: primary,
                    cleanupFailure: normalized(error, request: request, fallback: .unknownOutcome, certainty: .unknown))
            }
            throw acquisitionError(primary, request: request)
        }

        do {
            try await connection.close()
        } catch {
            throw ProviderAcquisitionRecoveryFailure(
                primaryFailure: normalized(error, request: request, fallback: .unknownOutcome, certainty: .unknown),
                operation: request.operation
            )
        }
        try await checkAuthority(request, configuration: configuration)
        return candidate
    }

    private func beginProvisioning(
        _ connection: any RemoteProvisioningConnection, request: AnisetteRequest, configuration: ProviderConfiguration,
        identifier: Data, start: Data
    ) async throws -> Data {
        let deadline = effectiveDeadline(request, configuration: configuration)
        var sentIdentifier = false
        var sentStart = false
        // Both directed disclosures occur once, followed by one opaque challenge.
        for _ in 0..<2 {
            let next = try await connection.receive(deadline: deadline)
            try await checkAuthority(request, configuration: configuration)
            switch next {
            case .requestIdentifier where !sentIdentifier:
                try await connection.send(.identifier(identifier), deadline: deadline)
                sentIdentifier = true
            case .requestStart where !sentStart:
                try await connection.send(.start(start), deadline: deadline)
                sentStart = true
            default:
                throw messageFailure(next, request: request)
            }
            try await checkAuthority(request, configuration: configuration)
        }
        let next = try await connection.receive(deadline: deadline)
        try await checkAuthority(request, configuration: configuration)
        guard case .challenge(let challenge) = next else { throw messageFailure(next, request: request) }
        try validate(payload: challenge, request: request)
        return challenge
    }

    private func readHeaders(
        _ query: RemoteHeaderQuery, request: AnisetteRequest, configuration: ProviderConfiguration
    ) async throws -> RemoteHeaderReply {
        try await checkAuthority(request, configuration: configuration)
        do {
            let reply = try await transport.readHeaders(query, endpoint: configuration.endpoint, request: request,
                                                        deadline: effectiveDeadline(request, configuration: configuration))
            try await checkAuthority(request, configuration: configuration)
            return reply
        } catch {
            throw normalized(error, request: request, fallback: .transportFailure)
        }
    }

    private func checkedHeaders(_ reply: RemoteHeaderReply, request: AnisetteRequest) throws -> AnisetteHeaders {
        switch reply {
        case .fields(let fields):
            let headers: AnisetteHeaders
            do {
                headers = try AnisetteHeaders(entries: fields)
            } catch {
                throw normalized(error, request: request, fallback: .invalidInput)
            }
            guard let password = headers.value(for: .oneTimePassword), let machine = headers.value(for: .machineID) else {
                throw failure(.invalidInput, request: request)
            }
            // The upstream remote response supplies only these two values.
            // Device metadata belongs to the accepted M04 configuration.
            return try AnisetteHeaders(entries: [.init(key: .oneTimePassword, value: password),
                                                  .init(key: .machineID, value: machine)])
        case .unsupportedVersion:
            throw failure(.unavailable, request: request)
        case .rejected:
            throw failure(.userRejected, request: request)
        }
    }

    private func checkAuthority(_ request: AnisetteRequest, configuration: ProviderConfiguration) async throws {
        if Task.isCancelled { throw failure(.cancelled, request: request) }
        try request.validate(currentScope: configuration.scope, at: clock.now())
        try configuration.validate(currentScope: request.scope, at: clock.now())
        guard configuration.mode == .remote else { throw failure(.unavailable, request: request) }
        let current: ProviderConfiguration
        do {
            current = try await currentConfiguration(request)
        } catch {
            throw normalized(error, request: request, fallback: .unavailable)
        }
        if Task.isCancelled { throw failure(.cancelled, request: request) }
        guard !effectiveDeadline(request, configuration: configuration).isExpired(at: clock.now()) else {
            throw failure(.deadlineExceeded, request: request)
        }
        guard current == configuration else { throw failure(.staleGeneration, request: request) }
    }

    private func effectiveDeadline(_ request: AnisetteRequest, configuration: ProviderConfiguration) -> MonotonicDeadline {
        MonotonicDeadline(instant: min(request.deadline.instant, configuration.deadline.instant))
    }

    private func validate(identifier: Data, request: AnisetteRequest) throws {
        guard identifier.count == 16 else { throw failure(.invalidInput, request: request) }
    }

    private func validate(payload: Data, request: AnisetteRequest) throws {
        guard !payload.isEmpty, payload.count <= Self.maximumPayloadBytes else {
            throw failure(.invalidInput, request: request)
        }
    }

    private func messageFailure(_ message: RemoteProvisioningMessage, request: AnisetteRequest) -> Failure {
        if case .rejected = message { return failure(.userRejected, request: request) }
        return failure(.invalidInput, request: request)
    }

    private func acquisitionError(_ primary: Failure, request: AnisetteRequest) -> any Error {
        if primary.effectCertainty == .unknown || primary.effectCertainty == .partial {
            return ProviderAcquisitionRecoveryFailure(primaryFailure: primary, operation: request.operation)
        }
        return primary
    }

    private func normalized(
        _ error: any Error, request: AnisetteRequest, fallback: FailureCode, certainty: EffectCertainty = .unavailable
    ) -> Failure {
        if let observed = error as? Failure {
            return Failure(classification: observed.classification, operationID: request.operation.operationID,
                           attemptID: request.operation.attemptID, scope: try? request.scope.protectedStorageScope())
        }
        if Task.isCancelled || error is CancellationError {
            return failure(.cancelled, request: request, certainty: certainty == .unknown ? .unknown : .cancelled)
        }
        return failure(fallback, request: request, certainty: certainty)
    }

    private func failure(
        _ code: FailureCode, request: AnisetteRequest, certainty: EffectCertainty = .unavailable
    ) -> Failure {
        let uncertain = certainty == .unknown
        return Failure(classification: FailureClassification(
            domain: code == .cancelled || code == .deadlineExceeded ? .cancellation : .transport,
            code: code, phase: .acquiring, retry: uncertain ? .afterReconciliation : .never,
            effectCertainty: code == .cancelled && !uncertain ? .cancelled : certainty,
            recoveryAction: uncertain ? .reconcileEffect : .none
        ), operationID: request.operation.operationID, attemptID: request.operation.attemptID,
           scope: try? request.scope.protectedStorageScope())
    }
}
