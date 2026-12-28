import ByStoreDomain
import UserNotifications

/// Native P14 permission adapter. An OS request completion is followed by a fresh
/// authorization read so its Boolean cannot become an inferred or cached grant.
public struct UserNotificationClient: Sendable {
    public struct Settings: Hashable, Sendable {
        public let status: NotificationAuthorizationStatus
        public let permissions: Set<NotificationPermission>

        public init(status: NotificationAuthorizationStatus, permissions: Set<NotificationPermission>) {
            self.status = status
            self.permissions = permissions
        }
    }

    private let clock: any MonotonicClock
    private let settings: @Sendable () async throws -> Settings
    private let ask: @Sendable () async throws -> Void

    public init(clock: any MonotonicClock) {
        self.init(clock: clock, settings: {
            await Self.systemSettings()
        }, ask: {
            try await Self.requestSystemAuthorization()
        })
    }

    public init(clock: any MonotonicClock, settings: @escaping @Sendable () async throws -> Settings,
                ask: @escaping @Sendable () async throws -> Void) {
        self.clock = clock
        self.settings = settings
        self.ask = ask
    }

    public func observe(_ request: AuthorizationRequest) async throws -> AuthorizationObservation {
        try request.validate(currentContext: request.context, at: clock.now())
        let current: Settings
        do {
            current = try await settings()
        } catch {
            try request.validate(currentContext: request.context, at: clock.now())
            let scope = request.context.scope
            if let error = error as? Failure {
                guard error.scope == nil || error.scope == scope else {
                    throw Failure(classification: .init(domain: .authorization, code: .staleGeneration,
                        phase: .observing, retry: .newAttempt, effectCertainty: .unavailable,
                        recoveryAction: .startNewAttempt), scope: scope)
                }
                throw error
            }
            throw Failure.normalized(error, as: .init(domain: .authorization, code: .unavailable,
                phase: .observing, retry: .safeRead, effectCertainty: .unavailable,
                recoveryAction: .chooseSupportedCapability), scope: scope)
        }
        try request.validate(currentContext: request.context, at: clock.now())
        return try AuthorizationObservation(requestID: request.requestID, context: request.context,
            status: current.status, permissions: current.permissions, observedAt: clock.now(),
            evidence: .init(level: .independentlyObserved))
    }

    /// The M15 composition invokes this adapter only after consuming an exact foreground action.
    @_spi(NotificationSystem)
    public func requestAfterForegroundAction(_ request: AuthorizationRequest) async throws -> AuthorizationObservation {
        guard case .requestAfterUserAction = request.mode, request.interactionPolicy == .foreground else {
            throw Failure(classification: .init(domain: .authorization, code: .userRejected, phase: .validating,
                retry: .userAction, effectCertainty: .unavailable, recoveryAction: .chooseSupportedCapability),
                scope: request.context.scope)
        }
        try request.validate(currentContext: request.context, at: clock.now())
        do {
            try await ask()
            return try await observe(request)
        } catch {
            let code: FailureCode
            if Task.isCancelled || error is CancellationError || (error as? Failure)?.code == .cancelled {
                code = .cancelled
            } else if (error as? Failure)?.code == .deadlineExceeded {
                code = .deadlineExceeded
            } else {
                code = .unknownOutcome
            }
            throw Failure(classification: .init(domain: .authorization, code: code, phase: .submitted,
                retry: .afterReconciliation, effectCertainty: .unknown, recoveryAction: .reconcileEffect),
                scope: request.context.scope)
        }
    }

    private static func requestSystemAuthorization() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound]) { _, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }

    private static func systemSettings() async -> Settings {
        await withCheckedContinuation { continuation in
            UNUserNotificationCenter.current().getNotificationSettings { settings in
                continuation.resume(returning: map(settings))
            }
        }
    }

    private static func map(_ settings: UNNotificationSettings) -> Settings {
        let status: NotificationAuthorizationStatus
        switch settings.authorizationStatus {
        case .notDetermined: status = .notDetermined
        case .denied: status = .denied
        case .authorized: status = .authorized
        case .provisional: status = .provisional
        #if os(iOS)
        case .ephemeral: status = .ephemeral
        #endif
        @unknown default: status = .unknown
        }
        let mayHavePermissions = status == .authorized || status == .provisional || status == .ephemeral
        guard mayHavePermissions else { return Settings(status: status, permissions: []) }
        var permissions: Set<NotificationPermission> = []
        if settings.alertSetting == .enabled { permissions.insert(.alert) }
        if settings.badgeSetting == .enabled { permissions.insert(.badge) }
        if settings.soundSetting == .enabled { permissions.insert(.sound) }
        return Settings(status: status, permissions: permissions)
    }
}
