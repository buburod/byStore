import ByStoreDomain

/// M18 derives emission and startup rotation from the committed configuration for this operation.
public struct LoggingAndRotation: Sendable {
    public enum Source: Sendable {
        case application
        case operation(M18OperationLoggingStep)
        case sideSign
        case minimuxer
    }

    private let sink: any DiagnosticLogPort

    public init(sink: any DiagnosticLogPort) {
        self.sink = sink
    }

    public func apply(
        _ request: DiagnosticLogRequest,
        configuration: M18GlobalConfiguration,
        source: Source = .application,
        verbose: Bool = false
    ) async throws -> CommitReceipt? {
        if Task.isCancelled {
            throw Failure(classification: .init(domain: .cancellation, code: .cancelled, phase: .validating,
                retry: .newAttempt, effectCertainty: .cancelled, recoveryAction: .startNewAttempt),
                operationID: request.operation.operationID, attemptID: request.operation.attemptID, scope: request.context.scope)
        }
        guard configuration.scope.kind == .global,
              configuration.scope.identity.installationID == request.context.scope.installationID,
              configuration.revision == request.context.configurationRevision else {
            throw Failure(classification: .init(domain: .configuration, code: .staleGeneration, phase: .validating,
                retry: .newAttempt, effectCertainty: .unavailable, recoveryAction: .startNewAttempt),
                operationID: request.operation.operationID, attemptID: request.operation.attemptID, scope: request.context.scope)
        }
        switch request.change {
        case .rotate:
            guard configuration.isRotateLogsOnStartupEnabled else { return nil }
        case .append:
            if verbose && !Self.verboseEnabled(source, configuration: configuration) { return nil }
        }
        return try await sink.write(request)
    }

    private static func verboseEnabled(_ source: Source, configuration: M18GlobalConfiguration) -> Bool {
        switch source {
        case .application: configuration.isSideStoreVerboseLoggingEnabled
        case .operation(let step): configuration.operationLogging.isOperationLoggingEnabled(for: step)
        case .sideSign: configuration.isAltSignVerboseLoggingEnabled
        case .minimuxer: configuration.isMinimuxerVerboseLoggingEnabled
        }
    }
}
