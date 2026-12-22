import ByStoreDomain
import Foundation

enum DeveloperToolMode: String, CaseIterable, Identifiable, Sendable {
    case direct, server

    var id: Self { self }
    var title: String { self == .direct ? "Direct" : "Server" }
}

/// Independent current selection supplied by the composed owners, including when no process is running.
struct DeveloperToolSelection: Hashable, Sendable, CustomStringConvertible {
    let scope: Scope
    let configurationRevision: ConfigurationRevision
    let generations: ContextGenerations
    let deadline: MonotonicDeadline
    let application: InstalledApplicationRevisionBinding
    let process: JITProcessIdentity?
    let protocolKind: PairingProtocol
    let services: [ServiceGenerationReference]
    let server: JITServerOrigin?
    let notificationContext: NotificationContext?

    init(scope: Scope, configurationRevision: ConfigurationRevision, generations: ContextGenerations,
         deadline: MonotonicDeadline, application: InstalledApplicationRevisionBinding, process: JITProcessIdentity?,
         protocolKind: PairingProtocol, services: [ServiceGenerationReference], server: JITServerOrigin?,
         notificationContext: NotificationContext? = nil) throws {
        guard scope.deviceID == application.key.deviceID, scope.appID == .installed(application.key),
              scope.sourceID == nil, generations.device != nil,
              scope.accountID == nil || generations.account != nil,
              scope.teamID == nil || generations.team != nil,
              process.map({ $0.application == application && $0.deviceGeneration == generations.device }) ?? true,
              services.count <= 32, Set(services.map(\.serviceID)).count == services.count,
              services.allSatisfy({ $0.generation.rawValue > 0 }),
              notificationContext.map({ $0.scope == scope && $0.generations == generations }) ?? true else {
            throw DeveloperToolsIssue.stale
        }
        self.scope = scope
        self.configurationRevision = configurationRevision
        self.generations = generations
        self.deadline = deadline
        self.application = application
        self.process = process
        self.protocolKind = protocolKind
        self.services = services.sorted { $0.serviceID.rawValue < $1.serviceID.rawValue }
        self.server = server
        self.notificationContext = notificationContext
    }

    func path(_ mode: DeveloperToolMode) -> JITExecutionPath? {
        switch mode {
        case .direct: .direct
        case .server: server.map(JITExecutionPath.server)
        }
    }

    func isSameSlot(as other: DeveloperToolSelection) -> Bool {
        scope == other.scope && application.key == other.application.key
            && application.installedApplicationID == other.application.installedApplicationID
    }

    var description: String { "DeveloperToolSelection(<redacted>)" }
}

enum DeveloperToolsIssue: Error, Equatable, Sendable {
    case stale, wrongProcess, incompatibleImage, unavailable, expired, declined
    case owner(InstalledPresentationIssue)

    init(_ error: any Error) {
        if let issue = error as? Self { self = issue }
        else { self = .owner(InstalledPresentationIssue(error)) }
    }

    var message: String {
        switch self {
        case .stale: "The active app, device or operation changed. Check the current selection."
        case .wrongProcess: "Open the selected app on the device and check its running process again."
        case .incompatibleImage: "The developer image could not be verified for this OS build and device."
        case .unavailable: "The owner could not verify the required state."
        case .expired: "These observations expired. Check the prerequisites again."
        case .declined: "The request was declined."
        case .owner(let issue): issue.message
        }
    }
}

enum DeveloperToolsDisclosure: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case direct
    case server(JITServerOrigin)
    case legacyTransport(JITServerOrigin)

    var title: String {
        switch self {
        case .direct: "Review Direct JIT Request"
        case .server: "Review Server JIT Request"
        case .legacyTransport: "Review Legacy Server Transport"
        }
    }

    var approvalTitle: String {
        switch self {
        case .legacyTransport: "Approve This Transport Once"
        default: "Approve This JIT Request"
        }
    }

    var details: [String] {
        switch self {
        case .direct:
            ["Request JIT for the selected running app on this device through its authorized developer service."]
        case .server(let origin):
            ["Request JIT for the selected app through this server. The server receives device and app identifiers.",
             origin.url.absoluteString]
        case .legacyTransport(let origin):
            ["This legacy connection is unencrypted. Device and app identifiers may be visible on the network.",
             origin.url.absoluteString]
        }
    }

    var description: String { "DeveloperToolsDisclosure(<redacted>)" }
    var debugDescription: String { description }
}

typealias DeveloperToolsDecision = @MainActor @Sendable (
    DecisionRequest, DeveloperToolsDisclosure, IdentityDecisionScene, IdentityDecisionValidity
) async throws -> DecisionAnswer

/// Lookup from the owner journal. A session read must match this independent binding.
struct DeveloperToolSessionBinding: Equatable, Sendable, CustomStringConvertible {
    let operation: OperationIdentity
    let scope: Scope
    let generations: ContextGenerations
    let id: JITSessionID
    let generation: JITSessionGeneration

    var description: String { "DeveloperToolSessionBinding(<redacted>)" }
}

struct DeveloperServerDiagnosticQuery: Hashable, Sendable, CustomStringConvertible {
    let id: RequestID
    let selection: DeveloperToolSelection
    let origin: JITServerOrigin

    var description: String { "DeveloperServerDiagnosticQuery(<redacted>)" }
}

/// M13 supplies only bounded facts for the inspector. Raw response data and endpoint text stay with the owner.
struct DeveloperServerDiagnostic: Equatable, Sendable, CustomStringConvertible {
    let query: DeveloperServerDiagnosticQuery
    let observedAt: MonotonicInstant
    let status: UInt16?
    let latencyMilliseconds: UInt32?
    let version: [UInt16]?

    init(query: DeveloperServerDiagnosticQuery, observedAt: MonotonicInstant, status: UInt16?,
         latencyMilliseconds: UInt32?, version: [UInt16]?) throws {
        guard status.map({ (100...599).contains($0) }) ?? true,
              version.map({ (1...4).contains($0.count) }) ?? true,
              status != nil || version == nil else { throw DeveloperToolsIssue.unavailable }
        self.query = query
        self.observedAt = observedAt
        self.status = status
        self.latencyMilliseconds = latencyMilliseconds
        self.version = version
    }

    var summary: String {
        var lines = ["Server diagnostics"]
        if let status { lines.append("HTTP status \(status)") }
        else { lines.append("No HTTP response observed") }
        if let latencyMilliseconds { lines.append("Latency \(latencyMilliseconds) ms") }
        if let version { lines.append("Reported version \(version.map(String.init).joined(separator: "."))") }
        lines.append("JIT for the target process requires independent verification.")
        return lines.joined(separator: "\n")
    }

    var description: String { "DeveloperServerDiagnostic(<redacted>)" }
}

struct DeveloperToolsAccess: Sendable {
    let tools: any DeveloperToolsPort
    let notifications: (any NotificationsPort)?
    let clock: any MonotonicClock
    let currentSelection: @MainActor @Sendable () -> DeveloperToolSelection?
    /// Read-only request parameters, bound to the exact selected capability, transport and attempt.
    let capabilityRequest: @Sendable (DeveloperToolSelection, JITExecutionPath) async throws -> CapabilityRequest
    let imageTarget: (@Sendable (DeveloperToolSelection) async throws -> DeveloperTarget)?
    let serverDiagnostic: (@Sendable (DeveloperServerDiagnosticQuery) async throws -> DeveloperServerDiagnostic)?
    let sessionBinding: @Sendable (OperationIdentity) async throws -> DeveloperToolSessionBinding?
}
