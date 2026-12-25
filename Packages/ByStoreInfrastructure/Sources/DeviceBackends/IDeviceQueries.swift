import ByStoreDomain
import CryptoKit
import Foundation
import OpenSSLShim

/// The C ABI is injected by the selected backend. Only its serialized owner borrows this pointer.
struct IDeviceQueryHandle: @unchecked Sendable {
    let pointer: OpaquePointer
}

struct IDeviceQueryABI: Sendable {
    typealias Apps = @convention(c) (OpaquePointer?, UnsafePointer<UInt8>?, Int, UInt32,
                                     UnsafeMutablePointer<OpaquePointer?>?) -> OpaquePointer?
    typealias Profiles = @convention(c) (OpaquePointer?, UInt32, UnsafeMutablePointer<OpaquePointer?>?) -> OpaquePointer?
    typealias Count = @convention(c) (OpaquePointer?) -> Int
    typealias Item = @convention(c) (OpaquePointer?, Int, UnsafeMutablePointer<UnsafePointer<UInt8>?>?,
                                     UnsafeMutablePointer<Int>?) -> Bool
    typealias ErrorCode = @convention(c) (OpaquePointer?) -> Int32
    typealias Release = @convention(c) (OpaquePointer?) -> Void

    let apps: Apps
    let profiles: Profiles
    let count: Count
    let item: Item
    let errorCode: ErrorCode
    let releaseResult: Release
    let releaseError: Release
}

struct IDeviceQuerySelection: Hashable, Sendable, CustomDebugStringConvertible {
    let request: DeviceRequestContext
    let lease: DeviceLease
    let session: NativeSessionBinding

    var debugDescription: String { "IDeviceQuerySelection(<redacted>)" }
}

struct IDeviceInstalledIdentity: Hashable, Sendable, CustomDebugStringConvertible {
    let key: InstalledApplicationKey
    let version: String?
    let build: String?

    var debugDescription: String { "IDeviceInstalledIdentity(<redacted>)" }
}

struct IDeviceProfileIdentity: Hashable, Sendable, CustomDebugStringConvertible {
    let uuid: UUID?
    let id: ProfileID

    var debugDescription: String { "IDeviceProfileIdentity(<redacted>)" }
}

struct IDeviceQueryReadback: Sendable, CustomDebugStringConvertible {
    let query: DeviceQuery
    let selection: IDeviceQuerySelection
    let installed: [IDeviceInstalledIdentity]
    let profiles: [IDeviceProfileIdentity]
    let observation: DeviceQueryObservation
    let isComplete: Bool

    fileprivate init(query: DeviceQuery, selection: IDeviceQuerySelection, installed: [IDeviceInstalledIdentity],
                     profiles: [IDeviceProfileIdentity], observation: DeviceQueryObservation, isComplete: Bool) {
        self.query = query
        self.selection = selection
        self.installed = installed
        self.profiles = profiles
        self.observation = observation
        self.isComplete = isComplete
    }

    /// The caller can retain partial identities. It cannot turn a partial inventory into a
    /// verified DeviceObservation through this path.
    func completeObservation() throws -> DeviceObservation {
        guard isComplete else { throw IDeviceQueryFailure.make(.unavailable, selection.request, certainty: .partial) }
        return try DeviceObservation(result: .query(observation), observedSubjects: observation.subjectIDs,
                                     backendCode: nil, evidence: .readBackVerified)
    }

    var debugDescription: String { "IDeviceQueryReadback(<redacted>)" }
}

enum IDeviceInstallIdentityReadback: Sendable, CustomDebugStringConvertible {
    case installedIdentityObserved(IDeviceInstalledIdentity)
    case unresolved

    var debugDescription: String { "IDeviceInstallIdentityReadback(<redacted>)" }
}

/// Executes read-only calls under the installed-app or profile service's current lease.
struct IDeviceQueries: Sendable {
    typealias Current = @Sendable (DeviceRequestContext) async throws -> IDeviceQuerySelection

    private let applications: NativeHandleOwner<IDeviceQueryHandle>?
    private let profiles: NativeHandleOwner<IDeviceQueryHandle>?
    private let abi: IDeviceQueryABI
    private let clock: any MonotonicClock
    private let current: Current

    init(applications: NativeHandleOwner<IDeviceQueryHandle>? = nil, profiles: NativeHandleOwner<IDeviceQueryHandle>? = nil,
         abi: IDeviceQueryABI, clock: any MonotonicClock, current: @escaping Current) {
        self.applications = applications
        self.profiles = profiles
        self.abi = abi
        self.clock = clock
        self.current = current
    }

    func observe(_ query: DeviceQuery, selection: IDeviceQuerySelection) async throws -> IDeviceQueryReadback {
        let request = selection.request
        let owner: NativeHandleOwner<IDeviceQueryHandle>
        let names: [String]
        switch query {
        case .installedApplications(let targets):
            guard let applications else { throw IDeviceQueryFailure.make(.unavailable, request) }
            guard targets.keys.allSatisfy({ $0.deviceID == request.scope.deviceID
                && IDeviceQueryABI.isToken($0.effectiveBundleID.rawValue, maximumBytes: 255) }) else {
                throw IDeviceQueryFailure.make(.invalidInput, request)
            }
            owner = applications
            names = targets.keys.map(\.effectiveBundleID.rawValue).sorted()
        case .profiles:
            guard let profiles else { throw IDeviceQueryFailure.make(.unavailable, request) }
            owner = profiles
            names = []
        default:
            throw IDeviceQueryFailure.make(.unavailable, request)
        }
        try await checkCurrent(selection, query: query)
        let native = try NativeOwnerContext(deviceID: selection.lease.target, generations: request.generations,
            serviceGeneration: selection.lease.serviceGeneration, session: selection.session)
        let deadline = MonotonicDeadline(instant: min(request.deadline.instant, selection.lease.expiresAt))
        let abi = self.abi
        let clock = self.clock
        let reply = await owner.withHandle(expectedContext: native, deadline: deadline, clock: clock, semantics: .readOnly) {
            handle in abi.read(query, handle: handle, selectors: names, context: request, now: clock.now(), deadline: deadline)
        }
        let decoded: IDeviceQueryRows
        switch reply.effectiveOutcome {
        case .notInvoked(let failure):
            throw IDeviceQueryFailure.attribute(failure, request)
        case .requiresReconciliation(_, let failure), .returnedWithoutIndependentEffectConfirmation(.failure(let failure)):
            // A timed-out or malformed native reply may leave a partially read frame. Retire
            // this service owner before a new read is admitted. Cleanup cannot replace the failure.
            _ = await owner.close()
            throw IDeviceQueryFailure.attribute(failure, request)
        case .returnedWithoutIndependentEffectConfirmation(.success(let value)):
            decoded = value
        }
        let observedAt = clock.now()
        try await checkCurrent(selection, query: query)
        return try decoded.readback(query: query, selection: selection, observedAt: observedAt)
    }

    /// Reconcile the original install's observable OS slot after its final acknowledgement
    /// was lost. This returns identity evidence for the owner. The service supplies neither
    /// the installed artifact digest nor signer provenance for a durable completion receipt.
    func reconcileInstall(_ effect: OperationEffect, command: DeviceCommand, before: IDeviceQueryReadback,
                          after: IDeviceQueryReadback, submittedAt: MonotonicInstant) async throws -> IDeviceInstallIdentityReadback {
        let intent = effect.intent
        let request = after.selection.request
        let target: InstalledApplicationKey
        let desired: DeviceVersionTarget
        let prior: DeviceExpectedPriorState
        switch command {
        case .installIPA(let key, _, let state, _, _, let version), .installBundle(let key, _, let state, _, _, let version):
            target = key
            desired = version
            prior = state
        default:
            throw IDeviceQueryFailure.make(.invalidInput, request)
        }
        guard effect.isUnresolved, intent.kind == .deviceInstall, intent.requiresObservation,
              intent.operationID == request.operation.operationID, intent.attemptID == request.operation.attemptID,
              intent.scope == request.scope, intent.generations == request.generations, intent.subjectIDs == command.subjectIDs,
              intent.priorDigest == command.expectedPriorDigest, intent.desiredDigest == command.desiredDigest,
              before.selection.request.operation == request.operation, before.selection.request.generations == request.generations,
              before.selection.session == after.selection.session, before.observation.id != after.observation.id,
              before.observation.observedAt <= submittedAt, submittedAt < after.observation.observedAt,
              case .installedApplications(let previousQuery) = before.query,
              case .installedApplications(let currentQuery) = after.query,
              previousQuery.keys == [target], currentQuery.keys == [target] else {
            throw IDeviceQueryFailure.make(.staleGeneration, request)
        }
        try await checkCurrent(after.selection, query: after.query)
        guard before.isComplete, after.isComplete, let build = desired.build,
              let actual = after.installed.first(where: { $0.key == target }),
              actual.version == desired.version, actual.build == build else { return .unresolved }

        let old = before.installed.first(where: { $0.key == target })
        switch prior {
        case .absent where old == nil:
            return .installedIdentityObserved(actual)
        case .present where old?.version != nil && old?.build != nil && old != actual:
            return .installedIdentityObserved(actual)
        default:
            return .unresolved
        }
    }

    private func checkCurrent(_ expected: IDeviceQuerySelection, query: DeviceQuery) async throws {
        let request = expected.request
        let now = clock.now()
        try request.validate(currentScope: request.scope, currentGenerations: request.generations, at: now)
        let configurationScope = expected.session.configuration.scope
        guard request.scope == expected.session.scope, expected.lease.target == request.scope.deviceID,
              configurationScope.isDeviceOwnerScope(installation: request.scope.installationID),
              configurationScope.deviceID == request.scope.deviceID,
              expected.session.route == .usb || expected.session.endpoint != nil else {
            throw IDeviceQueryFailure.make(.staleGeneration, request)
        }
        let observed: IDeviceQuerySelection
        do {
            try expected.lease.validate(target: expected.lease.target, capability: query.requiredCapability,
                operation: request.operation, scope: request.scope, generations: request.generations, at: now)
            observed = try await current(request)
        } catch let failure as Failure {
            throw IDeviceQueryFailure.attribute(failure, request)
        } catch {
            throw IDeviceQueryFailure.make(error is CancellationError ? .cancelled : .unavailable, request)
        }
        let checkedAt = clock.now()
        try request.validate(currentScope: observed.request.scope, currentGenerations: observed.request.generations, at: checkedAt)
        guard observed == expected, checkedAt < expected.lease.expiresAt else {
            throw IDeviceQueryFailure.make(checkedAt < expected.lease.expiresAt ? .staleGeneration : .deadlineExceeded, request)
        }
    }
}

private enum IDeviceQueryRows: Sendable {
    case applications([IDeviceInstalledIdentity])
    case profiles([IDeviceProfileIdentity])

    func readback(query: DeviceQuery, selection: IDeviceQuerySelection, observedAt: MonotonicInstant) throws -> IDeviceQueryReadback {
        let request = selection.request
        let device = selection.lease.target
        let evidence = RedactedEvidence(level: .independentlyObserved)
        var subjects: [EvidenceSubjectID] = [.device(device)]
        let value: DeviceObservedValue
        let apps: [IDeviceInstalledIdentity]
        let profiles: [IDeviceProfileIdentity]
        let complete: Bool
        switch self {
        case .applications(let rows):
            let snapshots = try rows.compactMap { row -> InstalledApplicationSnapshot? in
                guard let version = row.version else { return nil }
                return try InstalledApplicationSnapshot(key: row.key, version: version, build: row.build, evidence: evidence)
            }
            subjects.append(contentsOf: snapshots.map { .installedApplication($0.key) })
            value = .installedApplications(snapshots)
            apps = rows
            profiles = []
            complete = snapshots.count == rows.count
        case .profiles(let rows):
            let ids = Set(rows.map(\.id)).sorted { $0.digest.hex < $1.digest.hex }
            let uuids = Set(rows.compactMap(\.uuid))
            subjects.append(contentsOf: ids.map { .profile($0) })
            value = .profiles(ids)
            apps = []
            profiles = rows
            complete = uuids.count == rows.count && ids.count == rows.count
        }
        let observation = try DeviceQueryObservation(id: .init(rawValue: UUID()), operation: request.operation,
            scope: request.scope, generations: request.generations, observedAt: observedAt,
            subjectIDs: subjects, value: value, evidence: evidence)
        return IDeviceQueryReadback(query: query, selection: selection, installed: apps, profiles: profiles,
                                    observation: observation, isComplete: complete)
    }
}

private extension IDeviceQueryABI {
    struct InstalledRow: Decodable {
        let bundleID: String
        let version: String?
        let build: String?

        enum CodingKeys: String, CodingKey {
            case bundleID = "CFBundleIdentifier"
            case version = "CFBundleShortVersionString"
            case build = "CFBundleVersion"
        }
    }

    static func isToken(_ token: String, maximumBytes: Int) -> Bool {
        !token.isEmpty && token.utf8.count <= maximumBytes
            && token.utf8.allSatisfy { (0x21...0x7e).contains($0) }
    }

    func read(_ query: DeviceQuery, handle: IDeviceQueryHandle, selectors: [String], context: DeviceRequestContext,
              now: MonotonicInstant, deadline: MonotonicDeadline) -> Result<IDeviceQueryRows, Failure> {
        guard now < deadline.instant else { return .failure(IDeviceQueryFailure.make(.deadlineExceeded, context)) }
        let remaining = deadline.instant.uptimeNanoseconds - now.uptimeNanoseconds
        let milliseconds = max(1, UInt32(clamping: remaining / 1_000_000))
        var result: OpaquePointer?
        let error: OpaquePointer?
        switch query {
        case .installedApplications:
            let filter = Array(selectors.joined(separator: "\n").utf8)
            error = filter.withUnsafeBufferPointer {
                apps(handle.pointer, $0.baseAddress, $0.count, milliseconds, &result)
            }
        case .profiles:
            error = profiles(handle.pointer, milliseconds, &result)
        default:
            return .failure(IDeviceQueryFailure.make(.unavailable, context))
        }

        defer {
            if let result { releaseResult(result) }
            if let error { releaseError(error) }
        }
        if let error {
            let code = errorCode(error)
            return .failure(IDeviceQueryFailure.native(code, context))
        }

        guard let result else { return .failure(IDeviceQueryFailure.make(.integrityFailure, context)) }
        do {
            switch query {
            case .profiles:
                let identities = try items(in: result, maximumSize: 1_048_576, context: context) { content in
                    let digest = try SHA256Digest(bytes: Data(SHA256.hash(data: content)))
                    return IDeviceProfileIdentity(uuid: Self.profileUUID(content), id: ProfileID(digest: digest))
                }
                return .success(.profiles(identities.sorted { $0.id.digest.hex < $1.id.digest.hex }))
            case .installedApplications:
                guard let device = context.scope.deviceID else { throw IDeviceQueryFailure.make(.staleGeneration, context) }
                let requested = Set(selectors)
                let rows = try items(in: result, maximumSize: 4_096, context: context) { bytes in
                    let value = try PropertyListDecoder().decode(InstalledRow.self, from: bytes)
                    guard Self.isToken(value.bundleID, maximumBytes: 255),
                          value.version.map({ Self.isToken($0, maximumBytes: 255) }) ?? true,
                          value.build.map({ Self.isToken($0, maximumBytes: 255) }) ?? true,
                          requested.isEmpty || requested.contains(value.bundleID) else {
                        throw IDeviceQueryFailure.make(.integrityFailure, context)
                    }
                    return IDeviceInstalledIdentity(key: .init(deviceID: device, effectiveBundleID: .init(value.bundleID)),
                                                    version: value.version, build: value.build)
                }
                guard Set(rows.map(\.key)).count == rows.count else { throw IDeviceQueryFailure.make(.integrityFailure, context) }
                return .success(.applications(rows.sorted { $0.key.effectiveBundleID.rawValue < $1.key.effectiveBundleID.rawValue }))
            default:
                return .failure(IDeviceQueryFailure.make(.unavailable, context))
            }
        } catch let failure as Failure {
            return .failure(IDeviceQueryFailure.attribute(failure, context))
        } catch {
            return .failure(IDeviceQueryFailure.make(.integrityFailure, context))
        }
    }

    func items<Value>(in result: OpaquePointer, maximumSize: Int, context: DeviceRequestContext,
                      _ project: (Data) throws -> Value) throws -> [Value] {
        let total = count(result)
        guard (0...DeviceQueryObservation.maximumCollectionItems).contains(total) else {
            throw IDeviceQueryFailure.make(.integrityFailure, context)
        }

        var budget = 16 * 1024 * 1024
        var rows: [Value] = []
        rows.reserveCapacity(total)
        for index in 0..<total {
            var bytes: UnsafePointer<UInt8>?
            var length = 0
            guard item(result, index, &bytes, &length), let bytes,
                  length > 0, length <= budget, length <= maximumSize else {
                throw IDeviceQueryFailure.make(.integrityFailure, context)
            }
            budget -= length
            let borrowed = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: bytes), count: length, deallocator: .none)
            rows.append(try project(borrowed))
        }
        return rows
    }

    static func profileUUID(_ container: Data) -> UUID? {
        var plist = Data(count: container.count)
        defer { plist.resetBytes(in: 0..<plist.count) }
        var written = 0
        let status = container.withUnsafeBytes { input in
            plist.withUnsafeMutableBytes { output in
                bystore_profile_cms_plist(input.bindMemory(to: UInt8.self).baseAddress, input.count,
                                          output.bindMemory(to: UInt8.self).baseAddress, output.count, &written)
            }
        }
        guard status == 1, (1...plist.count).contains(written),
              let values = try? PropertyListSerialization.propertyList(from: plist.prefix(written), format: nil) as? [String: Any],
              let uuid = values["UUID"] as? String else { return nil }
        return UUID(uuidString: uuid)
    }
}

private enum IDeviceQueryFailure {
    static func make(_ code: FailureCode, _ request: DeviceRequestContext,
                     certainty: EffectCertainty = .unavailable) -> Failure {
        let terminal = code == .cancelled || code == .deadlineExceeded
        return Failure(classification: .init(domain: terminal ? .cancellation : .device, code: code, phase: .observing,
            retry: .never, effectCertainty: certainty, recoveryAction: .none), operationID: request.operation.operationID,
            attemptID: request.operation.attemptID, scope: request.scope)
    }

    static func native(_ native: Int32, _ request: DeviceRequestContext) -> Failure {
        let code: FailureCode
        switch native {
        case 109: code = .deadlineExceeded
        case 1: code = .transportFailure
        case 5...11, 13: code = .integrityFailure
        case 17...23: code = .unavailable
        case 33...36: code = .invalidInput
        default: code = .backendFailure
        }
        return make(code, request)
    }

    static func attribute(_ failure: Failure, _ request: DeviceRequestContext) -> Failure {
        guard failure.operationID.map({ $0 == request.operation.operationID }) ?? true,
              failure.attemptID.map({ $0 == request.operation.attemptID }) ?? true,
              failure.scope.map({ $0 == request.scope }) ?? true else { return make(.staleGeneration, request) }
        return Failure(classification: failure.classification, operationID: request.operation.operationID,
                       attemptID: request.operation.attemptID, scope: request.scope)
    }
}
