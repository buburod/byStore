import ByStoreDomain
import Foundation

/// A one-shot diagnostic on an explicitly selected SideJITServer.
public struct SideJITDiagnosticsAndResponseInspector: Sendable {
    public enum Action: String, Sendable, CaseIterable {
        case ping
        case refresh
        case version

        public var endpoint: String {
            switch self {
            case .ping: "/"
            case .refresh: "/re/"
            case .version: "/ver/"
            }
        }
    }

    public struct Selection: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let origin: JITServerOrigin
        public let scope: Scope
        public let generations: ContextGenerations
        public let configurationRevision: ConfigurationRevision

        public init(origin: JITServerOrigin, scope: Scope, generations: ContextGenerations,
                    configurationRevision: ConfigurationRevision) {
            self.origin = origin
            self.scope = scope
            self.generations = generations
            self.configurationRevision = configurationRevision
        }

        public var description: String { "SideJITDiagnostics.Selection(<redacted>)" }
        public var debugDescription: String { description }
    }

    public struct Request: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let action: Action
        public let selection: Selection
        public let context: DeviceRequestContext
        public let consent: JITServerConsent?

        public init(action: Action, selection: Selection, context: DeviceRequestContext,
                    interaction: InteractionPolicy, consent: JITServerConsent? = nil) throws {
            guard interaction == .foreground, context.operation.requestID != nil,
                  context.scope == selection.scope, context.generations == selection.generations,
                  selection.origin.isPlaintextHTTP == (consent != nil),
                  consent.map({ $0.origin == selection.origin }) ?? true else {
                throw SideJITDiagnosticsAndResponseInspector.failure(.userRejected, context)
            }
            self.action = action
            self.selection = selection
            self.context = context
            self.consent = consent
        }

        public var description: String { "SideJITDiagnostics.Request(\(action.rawValue))" }
        public var debugDescription: String { description }
    }

    public enum Body: Hashable, Sendable {
        case empty
        case binary
        case textRedacted
        case version(String)

        fileprivate var copySummary: String {
            switch self {
            case .empty: "Empty response"
            case .binary: "Binary response withheld"
            case .textRedacted: "Response text withheld"
            case .version(let version): "Server version \(version)"
            }
        }
    }

    public struct Report: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let action: Action
        public let statusCode: Int
        public let durationMilliseconds: UInt64
        public let responseByteCount: Int
        public let body: Body

        /// A successful status is evidence that the selected server answered.
        public var isSuccessfulHTTP: Bool { (200..<300).contains(statusCode) }
        public var evidence: RedactedEvidence { RedactedEvidence(level: .serviceAcknowledged) }
        public var copySummary: String {
            "GET \(action.endpoint) · HTTP \(statusCode) · \(durationMilliseconds) ms · \(responseByteCount) bytes · \(body.copySummary)"
        }
        public var description: String { copySummary }
        public var debugDescription: String { copySummary }
    }

    private let currentSelection: @Sendable (Request) async throws -> Selection
    /// The decision owner binds fresh plaintext consent to this action, origin and attempt.
    private let consumeConsent: (@Sendable (Request, JITServerConsent) async throws -> Void)?
    private let transport: SideJITServerIntegration.Transport
    private let clock: any MonotonicClock

    public init(currentSelection: @escaping @Sendable (Request) async throws -> Selection,
                consumeConsent: (@Sendable (Request, JITServerConsent) async throws -> Void)? = nil,
                transport: SideJITServerIntegration.Transport? = nil, clock: any MonotonicClock) {
        self.currentSelection = currentSelection
        self.consumeConsent = consumeConsent
        self.transport = transport ?? { url, deadline in
            try await SideJITServerIntegration.send(url, deadline: deadline, clock: clock, inspectErrorBody: true)
        }
        self.clock = clock
    }

    public func inspect(_ request: Request) async throws -> Report {
        let context = request.context
        var sent = false
        do {
            try await verifySelection(request)
            if let consent = request.consent {
                guard let consumeConsent else { throw Self.failure(.userRejected, context) }
                let decisionContext = DecisionValidationContext(operationID: context.operation.operationID,
                    attemptID: context.operation.attemptID, generations: context.generations)
                try consent.validate(for: context, currentScope: context.scope, currentGenerations: context.generations,
                                    decisionContext: decisionContext, at: clock.now())
                try await consumeConsent(request, consent)
                try await verifySelection(request)
                guard !consent.request.deadline.isExpired(at: clock.now()) else { throw Self.failure(.deadlineExceeded, context) }
            }
            // The pinned diagnostics use a two-second network budget.
            let started = clock.now()
            let networkDeadline = min(try started.advanced(byNanoseconds: 2_000_000_000), context.deadline.instant,
                                      request.consent?.request.deadline.instant ?? context.deadline.instant)
            guard started < networkDeadline else { throw Self.failure(.deadlineExceeded, context) }
            guard let url = URL(string: request.selection.origin.url.absoluteString + request.action.endpoint) else {
                throw Self.failure(.invalidInput, context)
            }

            sent = true
            let response = try await transport(url, MonotonicDeadline(instant: networkDeadline))
            let ended = clock.now()
            try await verifySelection(request)
            guard ended < networkDeadline else { throw Self.failure(.deadlineExceeded, context) }
            guard response.url == url, (100...599).contains(response.statusCode) else {
                throw Self.failure(.transportFailure, context)
            }
            guard response.body.count <= SideJITServerIntegration.maximumResponseBytes else {
                throw Self.failure(.integrityFailure, context)
            }
            let elapsed = ended.uptimeNanoseconds.subtractingReportingOverflow(started.uptimeNanoseconds)
            guard !elapsed.overflow else { throw Self.failure(.staleGeneration, context) }
            return Report(action: request.action, statusCode: response.statusCode,
                          durationMilliseconds: elapsed.partialValue / 1_000_000,
                          responseByteCount: response.body.count, body: body(of: response, action: request.action))
        } catch {
            let code: FailureCode
            if let failure = error as? Failure { code = failure.code }
            else if error is CancellationError { code = .cancelled }
            else {
                switch (error as? URLError)?.code {
                case .timedOut: code = .deadlineExceeded
                case .dataLengthExceedsMaximum: code = .integrityFailure
                default: code = .transportFailure
                }
            }
            throw Self.failure(code, context, uncertain: sent && request.action == .refresh)
        }
    }

    private func verifySelection(_ request: Request) async throws {
        let context = request.context
        try context.validate(currentScope: context.scope, currentGenerations: context.generations, at: clock.now())
        let observed = try await currentSelection(request)
        try context.validate(currentScope: observed.scope, currentGenerations: observed.generations, at: clock.now())
        guard observed == request.selection else { throw Self.failure(.staleGeneration, context) }
    }

    private func body(of response: SideJITServerIntegration.Response, action: Action) -> Body {
        if response.body.isEmpty { return .empty }
        guard let text = String(data: response.body, encoding: .utf8) else { return .binary }
        guard action == .version, (200..<300).contains(response.statusCode) else { return .textRedacted }
        let typed = try? JSONDecoder().decode(VersionMessage.self, from: response.body)
        var version = (typed?.version ?? text).trimmingCharacters(in: .whitespacesAndNewlines)
        if version.first == "v" { version.removeFirst() }
        let groups = version.split(separator: ".", omittingEmptySubsequences: false)
        guard (2...3).contains(groups.count), groups.allSatisfy({
            (1...3).contains($0.utf8.count) && $0.utf8.allSatisfy { (48...57).contains($0) }
        }) else { return .textRedacted }
        return .version(version)
    }

    private struct VersionMessage: Decodable { let version: String }

    private static func failure(_ code: FailureCode, _ context: DeviceRequestContext, uncertain: Bool = false) -> Failure {
        let domain: FailureDomain
        switch code {
        case .userRejected: domain = .authorization
        case .cancelled, .deadlineExceeded: domain = .cancellation
        case .integrityFailure: domain = .security
        default: domain = .transport
        }
        let classification = FailureClassification(domain: domain, code: code, phase: uncertain ? .observing : .validating,
            retry: uncertain ? .afterReconciliation : .never,
            effectCertainty: uncertain ? .unknown : (code == .cancelled ? .cancelled : .unavailable),
            recoveryAction: uncertain ? .reconcileEffect : .none)
        return Failure(classification: classification, operationID: context.operation.operationID,
                       attemptID: context.operation.attemptID, scope: context.scope)
    }
}
