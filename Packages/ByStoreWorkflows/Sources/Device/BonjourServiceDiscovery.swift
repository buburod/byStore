import ByStoreDomain
import Darwin
import Foundation

/// A DNS-SD service type declared by the app's local-network owner.
public struct BonjourServiceType: Hashable, Sendable {
    public let value: String

    public init(_ value: String) throws {
        guard value.utf8.count <= 70, value.utf8.allSatisfy({ (0x21...0x7e).contains($0) }) else {
            throw BonjourFailure.make(.invalidInput)
        }
        let canonical = (value.hasSuffix(".") ? String(value.dropLast()) : value).lowercased()
        let labels = canonical.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count == 2, let label = labels.first, label.hasPrefix("_"),
              (2...63).contains(label.utf8.count),
              labels.last == "_tcp" || labels.last == "_udp",
              label.dropFirst().utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }) else {
            throw BonjourFailure.make(.invalidInput)
        }
        self.value = canonical
    }

    fileprivate var pairingProtocol: PairingProtocol? {
        switch value {
        case "_apple-mobdev._tcp", "_apple-mobdev2._tcp": .lockdown
        case "_remotepairing._tcp", "_remotepairing-pairable-host._tcp", "_remotepairing-manual-pairing._tcp": .remotePairing
        default: nil
        }
    }
}

public enum BonjourDiscoveryTarget: Hashable, Sendable {
    case services(Set<BonjourServiceType>)
    case pairing(Set<PairingProtocol>)
    case sideJIT
}

/// One scoped browse. The transport must attach this admission to each complete current
/// result set and route teardown to its exact browser and resolvers.
public struct BonjourBrowseScope: Hashable, Sendable, CustomDebugStringConvertible {
    public let id: UUID
    public let context: DeviceRequestContext
    public let types: Set<BonjourServiceType>
    public let interface: M10ServerInterfaceID?
    public let maximumResults: Int
    public let target: BonjourDiscoveryTarget

    public var debugDescription: String { "BonjourBrowseScope(<redacted>)" }
}

public struct BonjourLocalNetworkAdmission: Hashable, Sendable, CustomDebugStringConvertible {
    public enum Access: Hashable, Sendable { case available, denied, unavailable }

    public let scope: Scope
    public let generations: ContextGenerations
    public let access: Access

    public init(scope: Scope, generations: ContextGenerations, access: Access) {
        self.scope = scope
        self.generations = generations
        self.access = access
    }

    public var debugDescription: String { "BonjourLocalNetworkAdmission(\(access), <redacted>)" }
}

/// Names, addresses and ports from DNS-SD are untrusted observations.
public struct BonjourResolvedService: Hashable, Sendable, CustomDebugStringConvertible {
    public let instance: String
    public let type: BonjourServiceType
    public let domain: String
    public let address: String
    public let port: UInt16
    public let interface: M10ServerInterfaceID?
    public let observedAt: MonotonicInstant
    public let expiresAt: MonotonicInstant

    public init(instance: String, type: BonjourServiceType, domain: String, address: String, port: UInt16,
                interface: M10ServerInterfaceID?, observedAt: MonotonicInstant, expiresAt: MonotonicInstant) {
        self.instance = instance
        self.type = type
        self.domain = domain
        self.address = address
        self.port = port
        self.interface = interface
        self.observedAt = observedAt
        self.expiresAt = expiresAt
    }

    public var debugDescription: String { "BonjourResolvedService(<redacted>)" }
}

/// A full replacement of the prior result set. A removed service is absent from the next
/// frame. Receivers accept newer resolutions and replace old ports atomically.
public struct BonjourBrowseFrame: Sendable, CustomDebugStringConvertible {
    public let scope: BonjourBrowseScope
    public let sequence: UInt64
    public let services: [BonjourResolvedService]

    public init(scope: BonjourBrowseScope, sequence: UInt64, services: [BonjourResolvedService]) {
        self.scope = scope
        self.sequence = sequence
        self.services = services
    }

    public var debugDescription: String { "BonjourBrowseFrame(<redacted>)" }
}

public struct BonjourServiceObservation: Hashable, Sendable, CustomDebugStringConvertible {
    public let id: UUID
    public let instance: String
    public let type: BonjourServiceType
    public let endpoint: DeviceEndpoint
    public let observedAt: MonotonicInstant
    public let expiresAt: MonotonicInstant

    fileprivate var candidate: DeviceCandidate? {
        guard let pairing = type.pairingProtocol else { return nil }
        return try? DeviceCandidate(id: id, displayName: instance, endpoint: endpoint, route: .localNetwork, protocols: [pairing])
    }

    public var debugDescription: String { "BonjourServiceObservation(<redacted>)" }
}

public struct BonjourDiscoverySnapshot: Sendable, CustomDebugStringConvertible {
    public let scope: BonjourBrowseScope
    public let sequence: UInt64
    public let services: [BonjourServiceObservation]

    /// The pinned SideJIT convention prefers its exact advertised name before other
    /// matching instances. Selection still needs the consuming owner's authority.
    public var preferredSideJITService: BonjourServiceObservation? {
        guard scope.target == .sideJIT else { return nil }
        return services.first { $0.instance.caseInsensitiveCompare("SideJITServer") == .orderedSame } ?? services.first
    }

    public var debugDescription: String { "BonjourDiscoverySnapshot(<redacted>)" }
}

/// M10's finite read of declared local services. The injected transport owns its native
/// browser and resolver lifetime. Advertisements never create pairing or backend authority.
public actor BonjourServiceDiscovery {
    public typealias Admission = @Sendable (DeviceRequestContext) async throws -> BonjourLocalNetworkAdmission
    /// Scheduling must return promptly with bounded callback buffering. A thrown start leaves
    /// the original transport fully drained.
    public typealias Start = @Sendable (BonjourBrowseScope) throws -> AsyncThrowingStream<BonjourBrowseFrame, Error>
    public typealias StopAndDrain = @Sendable (BonjourBrowseScope) async throws -> Void
    public typealias Sleep = @Sendable (UInt64) async throws -> Void

    private struct ServiceKey: Hashable {
        let instance: String
        let type: BonjourServiceType
        let interface: M10ServerInterfaceID?
    }

    private let declared: Set<BonjourServiceType>
    private let clock: any MonotonicClock
    private let admission: Admission
    private let start: Start
    private let stopAndDrain: StopAndDrain
    private let sleep: Sleep
    private var active: BonjourBrowseScope?
    private var cleanupRequired = false
    private var cleanupInProgress = false
    private var latest: BonjourDiscoverySnapshot?
    private var observations: [ServiceKey: BonjourServiceObservation] = [:]

    public init(declared: Set<BonjourServiceType>, clock: any MonotonicClock, admission: @escaping Admission,
                start: @escaping Start, stopAndDrain: @escaping StopAndDrain,
                sleep: @escaping Sleep = { try await Task.sleep(nanoseconds: $0) }) throws {
        guard !declared.isEmpty, declared.count <= DiscoveryRequest.maximumResults else {
            throw BonjourFailure.make(.invalidInput)
        }
        self.declared = declared
        self.clock = clock
        self.admission = admission
        self.start = start
        self.stopAndDrain = stopAndDrain
        self.sleep = sleep
    }

    public func browse(_ target: BonjourDiscoveryTarget, context: DeviceRequestContext, interface: M10ServerInterfaceID? = nil,
                       maximumResults: Int = 20) async throws -> AsyncThrowingStream<BonjourDiscoverySnapshot, Error> {
        let scope = try SettingScope(identity: context.scope)
        let generations = context.generations
        let preselection = scope.kind == .global && generations == ContextGenerations()
        let device = scope.kind == .device && generations.device != nil && generations.pairing != nil
            && generations.account == nil && generations.team == nil && generations.session == nil
        guard (preselection || device), (1...DiscoveryRequest.maximumResults).contains(maximumResults) else {
            throw BonjourFailure.make(.invalidInput, context)
        }
        guard active == nil else { throw BonjourFailure.make(.unavailable, context) }
        let types = try serviceTypes(target, context: context)
        let request = BonjourBrowseScope(id: UUID(), context: context, types: types, interface: interface,
                                         maximumResults: maximumResults, target: target)
        active = request
        let frames: AsyncThrowingStream<BonjourBrowseFrame, Error>
        do {
            try await verifyAccess(context)
            frames = try start(request)
        } catch {
            active = nil
            throw BonjourFailure.admitted(error, context)
        }
        invalidate()
        let (output, continuation) = AsyncThrowingStream<BonjourDiscoverySnapshot, Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let worker = Task { await consume(frames, request: request, continuation: continuation) }
        continuation.onTermination = { _ in worker.cancel() }
        return output
    }

    /// The established finite DeviceConnectivity contract delivers only the final candidate
    /// set. Live consumers use snapshots to observe intermediate additions and removals.
    public func discover(_ request: DiscoveryRequest) async throws -> AsyncThrowingStream<DeviceCandidate, Error> {
        guard request.routeKinds.contains(.localNetwork) else { throw BonjourFailure.make(.unavailable, request.context) }
        let frames = try await browse(.pairing(request.protocols), context: request.context, maximumResults: request.maximumCandidates)
        let (output, continuation) = AsyncThrowingStream<DeviceCandidate, Error>.makeStream(
            bufferingPolicy: .bufferingNewest(request.maximumCandidates)
        )
        let worker = Task {
            do {
                var final: BonjourDiscoverySnapshot?
                for try await snapshot in frames {
                    try Task.checkCancellation()
                    final = snapshot
                }
                if let final {
                    let current = try await self.currentSnapshot(in: request.context)
                    guard current.scope == final.scope, current.sequence == final.sequence else {
                        throw BonjourFailure.make(.staleGeneration, request.context)
                    }
                    for service in current.services where service.expiresAt > clock.now() {
                        try Task.checkCancellation()
                        if let candidate = service.candidate { continuation.yield(candidate) }
                    }
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: BonjourFailure.admitted(error, request.context))
            }
        }
        continuation.onTermination = { _ in worker.cancel() }
        return output
    }

    /// Recheck the exact selected observation immediately before the consumer performs its own
    /// admission. An old port, expired result, or another scope cannot be substituted.
    public func validate(_ observation: BonjourServiceObservation, in context: DeviceRequestContext) async throws {
        let current = try await currentSnapshot(in: context)
        guard current.services.contains(observation), observation.expiresAt > clock.now() else {
            throw BonjourFailure.make(.staleGeneration, context)
        }
    }

    public func validate(_ candidate: DeviceCandidate, in context: DeviceRequestContext) async throws {
        let current = try await currentSnapshot(in: context)
        let now = clock.now()
        guard current.services.contains(where: { $0.expiresAt > now && $0.candidate == candidate }) else {
            throw BonjourFailure.make(.staleGeneration, context)
        }
    }

    /// Only the original request may retry cleanup if its browser did not confirm draining.
    public func retryCleanup(for context: DeviceRequestContext) async throws {
        guard let request = active, request.context == context, cleanupRequired, !cleanupInProgress else {
            throw BonjourFailure.make(.unavailable, context)
        }
        try await drain(request)
        active = nil
    }

    private func consume(_ frames: AsyncThrowingStream<BonjourBrowseFrame, Error>, request: BonjourBrowseScope,
                         continuation: AsyncThrowingStream<BonjourDiscoverySnapshot, Error>.Continuation) async {
        let primary: Failure?
        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    for try await frame in frames {
                        if let snapshot = try await self.accept(frame, for: request) { continuation.yield(snapshot) }
                    }
                    try Task.checkCancellation()
                }
                group.addTask { try await self.waitForExpiration(request.context) }
                defer { group.cancelAll() }
                _ = try await group.next()
            }
            primary = nil
        } catch {
            primary = BonjourFailure.admitted(error, request.context)
        }

        if primary != nil { invalidate() }
        let cleanup: Failure?
        do {
            try await drain(request)
            cleanup = nil
        } catch {
            cleanup = BonjourFailure.admitted(error, request.context)
        }
        if cleanup == nil { active = nil }
        if let failure = primary ?? cleanup {
            invalidate()
            continuation.finish(throwing: failure)
        } else {
            continuation.finish()
        }
    }

    private func drain(_ request: BonjourBrowseScope) async throws {
        cleanupInProgress = true
        defer { cleanupInProgress = false }
        let stop = stopAndDrain
        do {
            try await Task.detached { try await stop(request) }.value
        } catch {
            cleanupRequired = true
            throw BonjourFailure.make(.unavailable, request.context, phase: .cleaning)
        }
        cleanupRequired = false
    }

    private func invalidate() {
        latest = nil
        observations.removeAll(keepingCapacity: true)
    }

    private func waitForExpiration(_ context: DeviceRequestContext) async throws {
        while true {
            try Task.checkCancellation()
            let now = clock.now()
            guard !context.deadline.isExpired(at: now) else { throw BonjourFailure.make(.deadlineExceeded, context) }
            try await sleep(context.deadline.instant.uptimeNanoseconds - now.uptimeNanoseconds)
        }
    }

    private func verifyAccess(_ context: DeviceRequestContext) async throws {
        try context.validate(currentScope: context.scope, currentGenerations: context.generations, at: clock.now())
        let owner = try await admission(context)
        try context.validate(currentScope: owner.scope, currentGenerations: owner.generations, at: clock.now())
        switch owner.access {
        case .available: return
        case .denied: throw BonjourFailure.make(.userRejected, context)
        case .unavailable: throw BonjourFailure.make(.unavailable, context)
        }
    }

    private func currentSnapshot(in context: DeviceRequestContext) async throws -> BonjourDiscoverySnapshot {
        try await verifyAccess(context)
        guard let latest, latest.scope.context.scope == context.scope, latest.scope.context.generations == context.generations else {
            throw BonjourFailure.make(.staleGeneration, context)
        }
        return latest
    }

    private func accept(_ frame: BonjourBrowseFrame, for request: BonjourBrowseScope) async throws -> BonjourDiscoverySnapshot? {
        let context = request.context
        guard frame.scope == request, active == request else { throw BonjourFailure.make(.staleGeneration, context) }
        try await verifyAccess(context)
        guard frame.sequence > (latest?.sequence ?? 0) else { return nil }
        guard frame.services.count <= request.maximumResults else { throw BonjourFailure.make(.invalidInput, context) }
        let now = clock.now()
        let visible = Set(latest?.services.map(\.id) ?? [])
        var next: [ServiceKey: BonjourServiceObservation] = [:]
        for service in frame.services {
            guard request.types.contains(service.type), service.domain.utf8.count <= 6,
                  ["local", "local."].contains(service.domain.lowercased()),
                  !service.instance.isEmpty, service.instance.utf8.count <= DeviceCandidate.maximumDisplayNameUTF8Count,
                  !service.instance.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                  request.interface.map({ $0 == service.interface }) ?? true,
                  service.observedAt <= now, service.expiresAt > service.observedAt else {
                throw BonjourFailure.make(.invalidInput, context)
            }
            if service.expiresAt <= now { continue }
            if request.target == .sideJIT && service.instance.range(of: "SideJITServer", options: .caseInsensitive) == nil { continue }
            let key = ServiceKey(instance: service.instance.lowercased(), type: service.type, interface: service.interface)
            guard next[key] == nil else { throw BonjourFailure.make(.conflictingIdentity, context) }
            let endpoint = try Self.endpoint(service, context: context)
            let previous = observations[key]
            let id: UUID
            if let previous {
                let unchanged = visible.contains(previous.id) && previous.endpoint == endpoint
                guard service.observedAt >= previous.observedAt,
                      unchanged || service.observedAt > previous.observedAt else {
                    throw BonjourFailure.make(.staleGeneration, context)
                }
                id = unchanged && previous.expiresAt > now ? previous.id : UUID()
            } else {
                id = UUID()
            }
            next[key] = BonjourServiceObservation(id: id, instance: service.instance, type: service.type, endpoint: endpoint,
                                                  observedAt: service.observedAt, expiresAt: service.expiresAt)
        }
        // Retain still-live resolutions of removed entries until their original expiry.
        // A newer browser frame can carry a late result from an earlier resolution.
        var known = observations.filter { $0.value.expiresAt > now }
        known.merge(next) { _, resolved in resolved }
        guard known.count <= DiscoveryRequest.maximumResults else { throw BonjourFailure.make(.unavailable, context) }
        let ordered = next.values.sorted {
            ($0.instance.lowercased(), $0.type.value, $0.endpoint.interface ?? "") <
            ($1.instance.lowercased(), $1.type.value, $1.endpoint.interface ?? "")
        }
        let snapshot = BonjourDiscoverySnapshot(scope: request, sequence: frame.sequence, services: ordered)
        observations = known
        latest = snapshot
        return snapshot
    }

    private static func endpoint(_ service: BonjourResolvedService, context: DeviceRequestContext) throws -> DeviceEndpoint {
        guard service.address.utf8.count <= 253, service.address.utf8.allSatisfy({ (0x21...0x7e).contains($0) }) else {
            throw BonjourFailure.make(.invalidInput, context)
        }
        var literal: Substring = service.address[...]
        if literal.hasPrefix("[") {
            guard literal.hasSuffix("]"), literal.contains(":") else { throw BonjourFailure.make(.invalidInput, context) }
            literal = literal.dropFirst().dropLast()
        }
        let pieces = literal.split(separator: "%", omittingEmptySubsequences: false)
        guard let address = pieces.first, pieces.count <= 2 else { throw BonjourFailure.make(.invalidInput, context) }
        var host = String(address)
        let selectedInterface = service.interface?.value
        if host.contains(":") {
            var binary = in6_addr()
            guard inet_pton(AF_INET6, host, &binary) == 1 else { throw BonjourFailure.make(.invalidInput, context) }
            let linkLocal = withUnsafeBytes(of: binary) { $0[0] == 0xfe && $0[1] & 0xc0 == 0x80 }
            guard !linkLocal || selectedInterface != nil,
                  pieces.count == 1 || pieces.last.map(String.init) == selectedInterface else {
                throw BonjourFailure.make(.invalidInput, context)
            }
            var canonical = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            guard inet_ntop(AF_INET6, &binary, &canonical, socklen_t(canonical.count)) != nil,
                  let formatted = canonical.withUnsafeBufferPointer({ buffer in buffer.baseAddress.flatMap(String.init(validatingCString:)) }) else {
                throw BonjourFailure.make(.invalidInput, context)
            }
            host = formatted
        } else {
            guard pieces.count == 1 else { throw BonjourFailure.make(.invalidInput, context) }
            host = host.lowercased()
            if host.hasSuffix(".") { host.removeLast() }
            if host.utf8.allSatisfy({ (48...57).contains($0) || $0 == 46 }) {
                var binary = in_addr()
                guard inet_pton(AF_INET, host, &binary) == 1 else { throw BonjourFailure.make(.invalidInput, context) }
            }
        }
        do { return try DeviceEndpoint(host: host, port: service.port, interface: selectedInterface) }
        catch { throw BonjourFailure.make(.invalidInput, context) }
    }

    private func serviceTypes(_ target: BonjourDiscoveryTarget, context: DeviceRequestContext) throws -> Set<BonjourServiceType> {
        switch target {
        case .services(let requested):
            guard !requested.isEmpty, requested.isSubset(of: declared) else { throw BonjourFailure.make(.invalidInput, context) }
            return requested
        case .pairing(let protocols):
            let matched = declared.filter { $0.pairingProtocol.map(protocols.contains) ?? false }
            guard !protocols.isEmpty, Set(matched.compactMap(\.pairingProtocol)) == protocols else {
                throw BonjourFailure.make(.unavailable, context)
            }
            return matched
        case .sideJIT:
            let type = try BonjourServiceType("_http._tcp")
            guard declared.contains(type) else { throw BonjourFailure.make(.unavailable, context) }
            return [type]
        }
    }
}

private enum BonjourFailure {
    static func make(_ code: FailureCode, _ context: DeviceRequestContext? = nil, phase: FailurePhase = .observing) -> Failure {
        let cancelled = code == .cancelled
        let rejected = code == .userRejected
        return Failure(classification: .init(domain: cancelled ? .cancellation : (rejected ? .authorization : .device),
            code: code, phase: phase, retry: rejected ? .userAction : .safeRead,
            effectCertainty: cancelled || rejected ? .cancelled : .unavailable, recoveryAction: .none),
            operationID: context?.operation.operationID, attemptID: context?.operation.attemptID, scope: context?.scope)
    }

    static func admitted(_ error: Error, _ context: DeviceRequestContext) -> Failure {
        if let failure = error as? Failure, failure.operationID == context.operation.operationID,
           failure.attemptID == context.operation.attemptID, failure.scope == context.scope { return failure }
        return make(error is CancellationError ? .cancelled : .unavailable, context)
    }
}
