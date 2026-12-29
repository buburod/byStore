import ByStoreDomain
import Foundation

#if canImport(ByStoreM04Engine)
import ByStoreM04Engine
import CryptoKit

/// The selected DEP-053 product can exercise only the two reviewed arithmetic fixtures.
actor LocalAnisetteAdapter {
    struct Approval: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        let request: AnisetteRequest
        let origin: ADICandidateStaging.Origin
        let package: ProtectedFileReference
        let artifactDigest: ByStoreDomain.SHA256Digest
        let abi: UInt32
        let stateID: ProviderStateID
        let expectedRevision: ProviderStateRevision?
        let token: UInt64
        var description: String { "LocalAnisetteAdapter.Approval(<redacted>)" }
        var debugDescription: String { description }
    }

    struct Receipt: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        let result: UInt64
        let commit: CommitReceipt
        var description: String { "LocalAnisetteAdapter.Receipt(<redacted>)" }
        var debugDescription: String { description }
    }

    typealias Current = @Sendable (AnisetteRequest) async throws -> Approval

    private struct Unresolved: Sendable {
        let approval: Approval
        let mutation: ProviderOwnerMutation
        let result: UInt64
    }

    private let staging: ADICandidateStaging
    private let repository: AnisetteRepository
    private let current: Current
    private let clock: any MonotonicClock
    private var running: [ProviderScope: LabEngineControl] = [:]
    private var unresolved: [ProviderScope: Unresolved] = [:]

    init(staging: ADICandidateStaging, repository: AnisetteRepository, current: @escaping Current,
         clock: any MonotonicClock) {
        self.staging = staging
        self.repository = repository
        self.current = current
        self.clock = clock
    }

    func execute(_ candidate: ADICandidateStaging.Candidate, from lease: ProtectedFileReadLease, capability: FileScope,
                 approval: Approval, instructionLimit: UInt32 = 192) async throws -> Receipt {
        let request = approval.request
        let scope = request.scope
        try check(approval)
        guard candidate.file == approval.package, lease.file == candidate.file, candidate.scope == scope,
              candidate.manifest.origin == approval.origin, candidate.file.operation == request.operation else {
            throw failure(.staleGeneration, approval)
        }
        guard request.purpose.rawValue == "synthetic-adi-qualification", approval.abi == BYSTORE_M04_ENGINE_ABI,
              approval.artifactDigest.hex == Self.approvedEngineHash,
              request.operation.requestID != nil, candidate.manifest.identifier.count == 16,
              (1...192).contains(instructionLimit), approval.token <= UInt64.max - 22,
              ReviewedPair.matches(candidate.manifest.images) else { throw failure(.userRejected, approval) }
        guard running[scope] == nil, unresolved[scope] == nil, running.count + unresolved.count < 4 else {
            throw failure(.unavailable, approval)
        }

        let control = try LabEngineControl(generation: scope.revision.generation.rawValue, approval: approval)
        running[scope] = control
        defer { running.removeValue(forKey: scope) }
        try await checkCurrent(approval, control: control)
        let (revision, overflow) = (approval.expectedRevision?.rawValue ?? 0).addingReportingOverflow(1)
        guard !overflow else { throw failure(.invalidInput, approval) }
        try await checkRepositoryState(approval)
        try await checkCurrent(approval, control: control)

        let monotonicClock = clock
        let value = try await withTaskCancellationHandler {
            try await staging.withVerifiedImages(candidate, from: lease, capability: capability) { first, second in
                let now = monotonicClock.now()
                guard !approval.request.deadline.isExpired(at: now) else { throw Self.failure(.deadlineExceeded, approval) }
                if Task.isCancelled { throw Self.failure(.cancelled, approval) }
                let remaining = approval.request.deadline.instant.uptimeNanoseconds - now.uptimeNanoseconds
                return try ReviewedPair.run(first, second, approval: approval, control: control,
                                            remaining: remaining, instructionLimit: instructionLimit)
            }
        } onCancel: { control.signal(UInt32(BYSTORE_M04_CANCEL)) }

        try await checkCurrent(approval, control: control)
        let manifestDigest = try ByStoreDomain.SHA256Digest(bytes: Data(
            CryptoKit.SHA256.hash(data: candidate.manifest.canonicalEncoding())
        ))
        // The laboratory result is recorded with its package commitment. It never sets an ADI
        // reference or publishes a usable provider state.
        let state = try ProviderStateSnapshot(stateID: approval.stateID, scope: scope,
            revision: .init(rawValue: revision), provisioningStatus: .unprovisioned,
            adiIdentifierReference: nil, adiBlobReference: nil, libraryManifestDigest: manifestDigest,
            protectedGenerations: candidate.file.generations)
        let mutation = try await repository.prepare(state, replacing: approval.expectedRevision,
            protectedFiles: [candidate.file], operation: request.operation, deadline: request.deadline)
        try await checkCurrent(approval, control: control)
        let original = Unresolved(approval: approval, mutation: mutation, result: value)
        unresolved[scope] = original

        let receipt: CommitReceipt
        do {
            receipt = try await repository.submit(mutation)
        } catch let problem as Failure {
            if problem.effectCertainty != .unknown && problem.effectCertainty != .partial {
                unresolved.removeValue(forKey: scope)
            }
            throw problem
        } catch {
            throw failure(.unknownOutcome, approval)
        }
        return try confirmed(receipt, original: original)
    }

    /// The original M17 mutation is read back. An unresolved write is never silently resubmitted.
    func reconcile(_ request: AnisetteRequest) async throws -> Receipt? {
        guard let original = unresolved[request.scope], original.approval.request == request else { return nil }
        guard let receipt = try await repository.reconcile(original.mutation) else { return nil }
        return try confirmed(receipt, original: original)
    }

    func revoke(_ scope: ProviderScope) {
        running[scope]?.signal(UInt32(BYSTORE_M04_REVOKE))
    }

    private func confirmed(_ receipt: CommitReceipt, original: Unresolved) throws -> Receipt {
        switch receipt.disposition {
        case .committed:
            unresolved.removeValue(forKey: original.approval.request.scope)
            return Receipt(result: original.result, commit: receipt)
        case .unknown(let problem):
            throw problem
        }
    }

    private func checkRepositoryState(_ approval: Approval) async throws {
        let request = approval.request
        let prior = try await repository.read(request.scope, operation: request.operation, deadline: request.deadline)
        switch prior {
        case .absent where approval.expectedRevision == nil:
            return
        case .retained(let row) where row.stateID == approval.stateID && row.revision == approval.expectedRevision:
            guard row.provisioningStatus == .unprovisioned, row.adiIdentifierReference == nil,
                  row.adiBlobReference == nil, row.protectedGenerations == approval.package.generations else {
                throw failure(.userRejected, approval)
            }
        default:
            throw failure(.staleGeneration, approval)
        }
    }

    private func checkCurrent(_ expected: Approval, control: LabEngineControl) async throws {
        try check(expected)
        guard !control.revoked else { throw failure(.staleGeneration, expected) }
        let observed: Approval
        do {
            observed = try await current(expected.request)
        } catch is CancellationError {
            throw failure(.cancelled, expected)
        } catch let problem as Failure {
            throw problem
        } catch {
            throw failure(.unavailable, expected)
        }
        try check(expected)
        guard observed == expected, !control.revoked else { throw failure(.staleGeneration, expected) }
    }

    private func check(_ approval: Approval) throws {
        if Task.isCancelled { throw failure(.cancelled, approval) }
        try approval.request.validate(currentScope: approval.request.scope, at: clock.now())
    }

    private func failure(_ code: FailureCode, _ approval: Approval) -> Failure {
        Self.failure(code, approval)
    }

    fileprivate static func failure(_ code: FailureCode, _ approval: Approval) -> Failure {
        let unknown = code == .unknownOutcome
        let stopped = code == .cancelled || code == .deadlineExceeded
        return Failure(classification: .init(domain: unknown ? .persistence : stopped ? .cancellation : .security,
            code: code, phase: unknown ? .committing : .validating, retry: unknown ? .afterReconciliation : .newAttempt,
            effectCertainty: unknown ? .unknown : code == .cancelled ? .cancelled : .unavailable,
            recoveryAction: unknown ? .reconcileEffect : .startNewAttempt),
            operationID: approval.request.operation.operationID, attemptID: approval.request.operation.attemptID,
            scope: approval.package.scope)
    }

    static var approvedEngineHash: String {
        #if os(macOS)
        "6b3d58e32b7ae8fe6fd182fc02c105bd51004bb98d94eabb4ff310b6293e5be5"
        #elseif targetEnvironment(simulator)
        "c2a32ed93e8b0b10791625856b33ddbd5271a793d95cb5b51ab47738c4e42143"
        #else
        "d106d796ca431bd2edb6ef284bcc7e09bba9f456fea524f3b0f6ca11079667fc"
        #endif
    }
}

/// The C control supports concurrent stop signals. Each call retains this owner through drain.
private final class LabEngineControl: @unchecked Sendable {
    let pointer: UnsafeMutablePointer<bystore_m04_control>
    let generation: UInt64
    private let lock = NSLock()
    private var withdrawn = false

    init(generation: UInt64, approval: LocalAnisetteAdapter.Approval) throws {
        self.generation = generation
        let control = UnsafeMutablePointer<bystore_m04_control>.allocate(capacity: 1)
        control.initialize(to: bystore_m04_control())
        guard bystore_m04_control_init(control, generation) == BYSTORE_M04_OK else {
            control.deinitialize(count: 1)
            control.deallocate()
            throw LocalAnisetteAdapter.failure(.invalidInput, approval)
        }
        self.pointer = control
    }

    var revoked: Bool { lock.withLock { withdrawn } }

    func signal(_ reason: UInt32) {
        if reason == BYSTORE_M04_REVOKE { lock.withLock { withdrawn = true } }
        _ = bystore_m04_control_signal(pointer, generation, reason)
    }

    deinit {
        pointer.deinitialize(count: 1)
        pointer.deallocate()
    }
}

/// This fixed link map accepts only the ADR-015 test pair. There is no general ELF resolver.
private enum ReviewedPair {
    static let paper = "041d76c8600c174f604be40818fcb9b00f8d69075cca9455705f7d83b0cdc973"
    static let pencil = "5c24e727799375c5856696860f2a91690ea67758579ba520c1dfc77b9b1db628"
    static let paperBase: UInt64 = 0x10000
    static let pencilBase: UInt64 = 0x20000
    static let pageSize = Int(BYSTORE_M04_PAGE_BYTES)
    static let sumEntry = pencilBase + 0x1400

    struct Page {
        let address: UInt64
        let permissions: UInt32
        let bytes: NSData

        init(_ address: UInt64, permissions: UInt32, from buffer: UnsafeRawBufferPointer,
             range: Range<Int>, patches: [(Int, UInt64)] = [], arithmetic: Bool = false) {
            var bytes = Data(count: ReviewedPair.pageSize)
            let start = Int(address % UInt64(ReviewedPair.pageSize))
            bytes.replaceSubrange(start..<start + range.count, with: buffer[range])
            for (offset, value) in patches {
                var little = value.littleEndian
                Swift.withUnsafeBytes(of: &little) { bytes.replaceSubrange(offset..<offset + 8, with: $0) }
            }
            if arithmetic {
                // add x0, x0, x1; ret. The synthetic lab_sum import stays entirely in guest memory.
                bytes.replaceSubrange(0x400..<0x408, with: [0x00, 0x00, 0x01, 0x8b, 0xc0, 0x03, 0x5f, 0xd6])
            }
            self.address = address - UInt64(start)
            self.permissions = permissions
            self.bytes = bytes as NSData
        }

        var descriptor: bystore_m04_region {
            bystore_m04_region(base: address, length: UInt64(ReviewedPair.pageSize),
                initial: bytes.bytes.assumingMemoryBound(to: UInt8.self), initial_length: UInt64(bytes.length),
                permissions: permissions, reserved: 0)
        }
    }

    static func matches(_ images: [ADICandidateStaging.Image]) -> Bool {
        images.count == 2 && images[0].name == "paper.so" && images[0].file.digest.hex == paper
            && images[1].name == "pencil.so" && images[1].file.digest.hex == pencil
    }

    static func run(_ first: UnsafeRawBufferPointer, _ second: UnsafeRawBufferPointer,
                    approval: LocalAnisetteAdapter.Approval, control: LabEngineControl, remaining: UInt64,
                    instructionLimit: UInt32) throws -> UInt64 {
        guard first.count >= 0x578, second.count >= 0x438, try digest(first).hex == paper,
              try digest(second).hex == pencil else { throw LocalAnisetteAdapter.failure(.integrityFailure, approval) }
        let ro = UInt32(BYSTORE_M04_R)
        let rx = UInt32(BYSTORE_M04_RX)
        let rw = UInt32(BYSTORE_M04_RW)
        let pages: [Page] = [
            .init(paperBase, permissions: ro, from: first, range: 0..<0x370),
            .init(paperBase + 0x1370, permissions: rx, from: first, range: 0x370..<0x410),
            .init(paperBase + 0x2410, permissions: ro, from: first, range: 0x410..<0x560,
                  patches: [(0x530, pencilBase + 0x3430), (0x538, paperBase + 0x3560), (0x558, pencilBase + 0x12e8)]),
            .init(paperBase + 0x3560, permissions: rw, from: first, range: 0x560..<0x578,
                  patches: [(0x560, pencilBase + 0x3430), (0x568, paperBase + 0x3570)]),
            .init(pencilBase, permissions: ro, from: second, range: 0..<0x2e8),
            .init(pencilBase + 0x12e8, permissions: rx, from: second, range: 0x2e8..<0x330, arithmetic: true),
            .init(pencilBase + 0x2330, permissions: ro, from: second, range: 0x330..<0x430,
                  patches: [(0x428, sumEntry)]),
            .init(pencilBase + 0x3430, permissions: rw, from: second, range: 0x430..<0x438)
        ]
        let descriptors = pages.map(\.descriptor)
        var output = Data(count: MemoryLayout<UInt64>.size)
        defer { output.resetBytes(in: output.startIndex..<output.endIndex) }
        var result = bystore_m04_result()
        let status = withExtendedLifetime((pages, control)) {
            descriptors.withUnsafeBufferPointer { regions in
                var command = bystore_m04_request(abi: BYSTORE_M04_ENGINE_ABI, region_count: UInt32(regions.count),
                    regions: regions.baseAddress, generation: control.generation, entry_pc: paperBase + 0x1370,
                    stack_base: 0x60000, stack_length: UInt64(pageSize), initial_x: (approval.token, 0, 0, 0, 0, 0, 0, 0),
                    output_address: paperBase + 0x3578, output_length: UInt64(MemoryLayout<UInt64>.size),
                    remaining_nanoseconds: min(remaining, UInt64(BYSTORE_M04_MAX_NANOSECONDS)),
                    instruction_limit: instructionLimit, callback_limit: 0, callback_call_site: 0)
                return output.withUnsafeMutableBytes { bytes in
                    bystore_m04_run(control.pointer, &command, bytes.bindMemory(to: UInt8.self).baseAddress, &result)
                }
            }
        }
        switch Int(status) {
        case BYSTORE_M04_OK:
            // The approved binary stores the invocation counter and returns the arithmetic result.
            let counter = output.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(as: UInt64.self)) }
            guard counter == 1, result.x0 == approval.token + 22,
                  result.callbacks == 0, result.instructions > 0, result.instructions <= instructionLimit else {
                throw LocalAnisetteAdapter.failure(.integrityFailure, approval)
            }
            return result.x0
        case BYSTORE_M04_CANCELLED: throw LocalAnisetteAdapter.failure(.cancelled, approval)
        case BYSTORE_M04_DEADLINE: throw LocalAnisetteAdapter.failure(.deadlineExceeded, approval)
        case BYSTORE_M04_STALE: throw LocalAnisetteAdapter.failure(.staleGeneration, approval)
        case BYSTORE_M04_INSTRUCTION_LIMIT, BYSTORE_M04_RESOURCE_LIMIT, BYSTORE_M04_UNAVAILABLE:
            throw LocalAnisetteAdapter.failure(.unavailable, approval)
        default:
            throw LocalAnisetteAdapter.failure(.integrityFailure, approval)
        }
    }

    private static func digest(_ bytes: UnsafeRawBufferPointer) throws -> ByStoreDomain.SHA256Digest {
        var hash = CryptoKit.SHA256()
        hash.update(bufferPointer: bytes)
        return try ByStoreDomain.SHA256Digest(bytes: Data(hash.finalize()))
    }
}
#endif
