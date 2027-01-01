import ByStoreDomain
import struct CryptoKit.SHA256
import Foundation

/// A single M07-authorized main or extension assignment. The M11 owner records
/// each effect separately and retains partial results across the batch.
actor IDeviceProfileAdapter {
    /// Exact selected misagent_install and misagent_remove signatures. An
    /// error belongs to the allocating ABI, including short/status failures.
    struct ABI: Sendable {
        let install: @convention(c) (OpaquePointer?, UnsafePointer<UInt8>?, Int) -> OpaquePointer?
        let remove: @convention(c) (OpaquePointer?, UnsafePointer<CChar>?) -> OpaquePointer?
        let errorCode: IDeviceQueryABI.ErrorCode
        let releaseError: IDeviceQueryABI.Release

        func submit(_ handle: IDeviceQueryHandle, bytes: Data?, uuid: UUID) -> Int32? {
            let error: OpaquePointer?
            if let bytes {
                error = bytes.withUnsafeBytes { install(handle.pointer, $0.bindMemory(to: UInt8.self).baseAddress, $0.count) }
            } else {
                error = uuid.uuidString.withCString { remove(handle.pointer, $0) }
            }
            guard let error else { return nil }
            defer { releaseError(error) }
            return errorCode(error)
        }
    }

    /// Resolve the assignment, peer and submitted intent together. A current
    /// profile-list lease supplies the complete inventory from IDeviceQueries.
    typealias Current = @Sendable () async throws -> (InstalledProfileBinding, IDeviceCommandBinding)
    typealias Inventory = @Sendable () async throws -> IDeviceQueryReadback

    private let assignment: InstalledProfileBinding
    private let binding: IDeviceCommandBinding
    private let service: NativeHandleOwner<IDeviceQueryHandle>
    private let abi: ABI
    private let current: Current
    private let inventory: Inventory
    private let clock: any MonotonicClock
    private let date: @Sendable () -> Date
    private var consumed = false

    init(assignment: InstalledProfileBinding, binding: IDeviceCommandBinding, service: NativeHandleOwner<IDeviceQueryHandle>,
         abi: ABI, current: @escaping Current, inventory: @escaping Inventory, clock: any MonotonicClock,
         date: @escaping @Sendable () -> Date) {
        self.assignment = assignment
        self.binding = binding
        self.service = service
        self.abi = abi
        self.current = current
        self.inventory = inventory
        self.clock = clock
        self.date = date
    }

    func perform(profileBytes: Data?, candidate: ProfileCandidate?) async throws -> DeviceObservation {
        guard !consumed, binding.request.key.service.rawValue == "com.apple.misagent" else {
            throw binding.failure(.unavailable)
        }
        let assignment = self.assignment
        let binding = self.binding
        let current = self.current
        guard assignment.scope.scope == binding.lease.scope,
              assignment.scope.generations == binding.lease.generations,
              assignment.application.deviceID == binding.lease.target,
              assignment.scope.scope.appID == .installed(assignment.application) else {
            throw binding.failure(.staleGeneration)
        }
        let prior: DeviceExpectedPriorState
        let install: Bool
        switch binding.command {
        case let .installProfile(_, id, expected):
            // The M07 owner binds the verified CMS metadata to this exact operation.
            guard let candidate, candidate.operation == binding.lease.operation,
                  candidate.profile.profileUUID == assignment.profileUUID, candidate.profileID == id,
                  candidate.profile.certificateIDs.contains(assignment.certificateID),
                  candidate.profile.deviceIdentifiers.contains(assignment.device),
                  id == assignment.profileID, let profileBytes, (1...1_048_576).contains(profileBytes.count),
                  Data(SHA256.hash(data: profileBytes)) == id.digest.bytes else {
                throw binding.failure(.invalidInput)
            }
            install = true
            prior = expected
        case let .removeProfile(_, id, expected):
            guard candidate == nil, profileBytes == nil, id == assignment.profileID, expected.digest == id.digest else {
                throw binding.failure(.invalidInput)
            }
            install = false
            prior = expected
        default:
            throw binding.failure(.unavailable)
        }
        consumed = true
        let date = self.date
        let confirmed: IDeviceCommandBinding.Current = {
            let (live, selected) = try await current()
            guard live == assignment else { throw binding.failure(.staleGeneration) }
            try candidate?.validateForAssignment(to: assignment.target, scope: assignment.scope, at: date())
            return selected
        }
        try await binding.check(confirmed, clock: clock)
        let before = try await lookup(after: nil)
        switch prior {
        case .absent:
            guard !before.contains(where: { $0.uuid == assignment.profileUUID || $0.id == assignment.profileID }) else {
                throw binding.failure(.staleGeneration)
            }
        case .present(let revision, let digest):
            guard revision == assignment.revision.rawValue,
                  before.contains(where: { $0.uuid == assignment.profileUUID && $0.id.digest == digest }) else {
                throw binding.failure(.staleGeneration)
            }
        }
        let abi = self.abi
        let status = try await binding.invoke(service, current: confirmed, clock: clock) { handle in
            abi.submit(handle, bytes: profileBytes, uuid: assignment.profileUUID)
        }
        if let status {
            // A non-null error with an empty status is never an acknowledgement.
            guard status != 0 else { throw binding.failure(.unknownOutcome, certainty: .unknown) }
            return try binding.observation(.serviceCompleted, certainty: .unknown,
                                           recordedAt: date(), code: Int(status))
        }

        do {
            let rows = try await lookup(after: clock.now())
            try await binding.check(confirmed, clock: clock)
            let matched = install
                ? rows.contains { $0.uuid == assignment.profileUUID && $0.id == assignment.profileID }
                : !rows.contains { $0.uuid == assignment.profileUUID || $0.id == assignment.profileID }
            return try binding.observation(matched ? .readBackVerified : .serviceCompleted,
                certainty: matched ? .confirmed : .partial, recordedAt: date(),
                digest: matched && install ? assignment.profileID.digest : nil)
        } catch {
            return try binding.observation(.serviceCompleted, certainty: .unknown, recordedAt: date())
        }
    }

    private func lookup(after completed: MonotonicInstant?) async throws -> [IDeviceProfileIdentity] {
        let started = clock.now()
        do {
            let result = try await inventory()
            let selection = result.selection
            let observation = result.observation
            guard selection.request == binding.request.context, selection.session == binding.session,
                  selection.lease.operation == binding.lease.operation,
                  selection.lease.serviceGeneration.serviceID == binding.request.key.service,
                  observation.observedAt >= started, completed.map({ observation.observedAt > $0 }) ?? true,
                  result.isComplete, result.query == .profiles else {
                throw binding.failure(.integrityFailure)
            }
            try observation.validate(for: .profiles, lease: selection.lease, currentScope: binding.lease.scope,
                                     currentGenerations: binding.lease.generations, at: clock.now())
            return result.profiles
        } catch {
            throw binding.failure((error as? Failure)?.code ?? (error is CancellationError ? .cancelled : .unavailable))
        }
    }
}
