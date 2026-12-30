@_spi(PrivateStore) import ByStoreDomain
import CryptoKit
import Darwin
import Foundation

/// One authorized target for the selected signing engine. The lease stays owned by M06.
public struct ContainedSigningTarget: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let path: BundleRelativePath
    public let identifier: String
    public let executable: Data
    public let info: Data?
    public let resourceSeal: Data?
    public let entitlements: ProvisioningEntitlements
    public let identity: SigningLease
    public var description: String { "ContainedSigningTarget(<redacted>)" }
    public var debugDescription: String { description }
}

/// The engine is selected by composition after its licensing and use approvals. It
/// receives only bounded target data and the exact M06 lease, never a mutable tree.
public actor CodeSignKitAdapter {
    public typealias SignTarget = @Sendable (ContainedSigningTarget) throws -> Data
    private let files: ProtectedFileStore
    private let sources: ArtifactAcquisitionSources
    private let archives: ConfinedArchiveAdapter
    private let repository: ArtifactsRepository
    private let verifier: IndependentSignatureVerifier
    private let stageParent: URL
    private let clock: any MonotonicClock
    private let current: IndependentSignatureVerifier.CurrentContext
    private let signTarget: SignTarget
    private var running = false

    public init(
        files: ProtectedFileStore, sources: ArtifactAcquisitionSources, archives: ConfinedArchiveAdapter,
        repository: ArtifactsRepository, stageParent: URL, clock: any MonotonicClock,
        current: @escaping IndependentSignatureVerifier.CurrentContext, signTarget: @escaping SignTarget
    ) {
        self.files = files
        self.sources = sources
        self.archives = archives
        self.repository = repository
        self.stageParent = stageParent
        self.clock = clock
        self.current = current
        self.signTarget = signTarget
        verifier = IndependentSignatureVerifier(archives: archives, clock: clock, current: current)
    }

    /// The caller transfers ownership of the exact extracted input stage. The immutable
    /// original remains held by its M08 lease throughout the operation.
    public func sign(
        plan: SigningPlan, stage: StageLease, manifest: BundleManifest, identity: SigningLease,
        original: OriginalPayloadLease, extracted: ConfinedArchiveStage, authorization: FileScope,
        approvedTargets: [BundleTarget], profiles: [BundleRelativePath: Data], archive: ArchivePolicy,
        verification: VerificationPolicy, expectedStoreRevision: StoreRevision
    ) async throws -> SigningArtifact {
        guard !running else { throw signingFailure(.unavailable, plan) }
        let clock = self.clock
        let now = clock.now()
        let deadline = MonotonicDeadline(instant: min(stage.deadline.instant, identity.deadline.instant,
            original.lease.deadline.instant, authorization.deadline.instant, try now.advanced(byNanoseconds: archive.processingNanoseconds)))
        let check: @Sendable () throws -> Void = {
            let time = clock.now()
            try plan.validate(stage: stage, identity: identity, at: time)
            try original.lease.validate(operation: plan.operation, scope: plan.context.scope, generations: plan.context.generations, at: time)
            if deadline.isExpired(at: time) { throw signingFailure(.deadlineExceeded, plan) }
        }
        try check()
        let source = extracted.source
        guard case .file(let parent) = original.resource.reference,
              parent.rootID == authorization.rootID, original.lease.artifact == stage.source,
              manifest.id == stage.manifestID, extracted.operation == plan.operation,
              source.owner == .artifacts, source.scope == plan.context.scope, source.generations == plan.context.generations,
              source.digest == manifest.artifactID.digest.digest, authorization.owner == .artifacts,
              authorization.operation == plan.operation, authorization.allowedActions.isSuperset(of: [.write, .rename, .read, .delete]),
              expectedStoreRevision.scope == plan.context.scope, expectedStoreRevision.generations == plan.context.generations else {
            throw signingFailure(.staleGeneration, plan)
        }
        let expectations: SignedBundleExpectations
        do { expectations = try SignedBundleExpectations(manifest: manifest, approvedTargets: approvedTargets, plan: plan) }
        catch { throw signingFailure(.staleGeneration, plan) }
        guard Set(profiles.keys) == Set(expectations.approvals.keys),
              profiles.allSatisfy({ path, data in
                  (1...1_048_576).contains(data.count)
                  && expectations.approvals[path]?.profileDigest.digest.bytes == Data(SHA256.hash(data: data))
              }) else { throw signingFailure(.integrityFailure, plan) }
        running = true
        defer { running = false }

        var inputOpen = true
        var output: ConfinedArchiveStage?
        var stagedFile: ProtectedFileReference?
        var startedPromotion = false
        var package: ArchiveStageWriter?
        do {
            try await requireCurrent(plan)
            try check()
            let inspection = try await repository.historical(
                .artifactOwner(scope: plan.context.scope, generations: plan.context.generations, subject: .manifest(plan.manifestID)),
                scope: plan.context.scope, generations: plan.context.generations, deadline: deadline)
            guard case .artifactOwnership(let owned)? = inspection?.record, !owned.retired, owned.file == parent,
                  case .inspected(let originalManifest, let boundParent) = owned.subject, boundParent == stage.source,
                  originalManifest.id == plan.manifestID, plan.customizationDigest != nil || originalManifest == manifest else {
                throw signingFailure(.staleGeneration, plan)
            }
            try check()
            let writer = try ArchiveStageWriter(parentURL: stageParent, id: UUID(), requiredBytes: extracted.expandedBytes, fault: nil)
            package = writer
            try writer.protect()
            let backend = signTarget
            let parentURL = stageParent
            let rendered = try await archives.withStage(extracted, authorization: authorization) { root in
                let graph = try ContainedSigningGraph(root: root, manifest: manifest,
                    identity: identity, expectations: expectations, profiles: profiles, check: check)
                try graph.package(in: writer, stageParent: parentURL, archive: archive, engine: backend, check: check)
                try check()
                let path = writer.url.appendingPathComponent("input")
                return try withAcquisitionBytes(path, limit: archive.compressedInputBytes) { bytes in
                    var hash = SHA256()
                    var offset = 0
                    while offset < bytes.count {
                        try check()
                        let end = offset + min(bytes.count - offset, Int(archive.streamingBufferBytes))
                        hash.update(bufferPointer: UnsafeRawBufferPointer(rebasing: bytes[offset..<end]))
                        offset = end
                    }
                    let digest = try ByStoreDomain.SHA256Digest(bytes: Data(hash.finalize()))
                    return try ArtifactRef(id: .init(digest: .init(digest: digest), kind: .init("signed-ipa")),
                        byteCount: UInt64(bytes.count), manifestID: artifactManifestID(kind: "signed-ipa", digest: digest), storageReferenceID: UUID())
                }
            }
            try await requireCurrent(plan)
            try check()
            try await archives.release(extracted, authorization: authorization)
            inputOpen = false
            let write = try ProtectedFileStage(id: rendered.storageReferenceID, source: .artifact(rendered),
                operation: plan.operation, scope: plan.context.scope, generations: plan.context.generations,
                digest: rendered.id.digest.digest, byteCount: rendered.byteCount, deadline: deadline)
            let candidateReceipt: FileReceipt
            sources.register(rendered, authorization: authorization, writer: writer)
            do {
                defer { sources.release(rendered) }
                candidateReceipt = try await files.files(.stage(write), authorization: authorization)
            }
            guard case .staged(let file) = candidateReceipt.outcome else { throw fileError(candidateReceipt, plan: plan) }
            stagedFile = file
            try writer.discard()
            package = nil
            try await requireCurrent(plan)
            try check()
            let lease = try ArtifactLease(id: UUID(), artifact: rendered, operation: plan.operation, scope: plan.context.scope,
                generations: plan.context.generations, deadline: deadline, issuedAt: clock.now())
            let read = try await files.files(.read(file, leaseDeadline: deadline), authorization: authorization)
            guard case .readLease(let fileLease) = read.outcome else { throw fileError(read, plan: plan) }
            let candidate = try await archives.extract(fileLease, for: lease, authorization: authorization,
                policy: archive, linkBoundary: manifest.targets.first { $0.kind == .mainApplication }?.path)
            output = candidate
            let report = try await verifier.verify(lease, extracted: candidate, authorization: authorization,
                stage: stage, manifest: manifest, plan: plan, approvedTargets: approvedTargets, policy: verification)
            guard report.artifactID == rendered.id, report.manifestID == rendered.manifestID,
                  report.satisfiesPolicy, !report.hasFailure else { throw signingFailure(.integrityFailure, plan) }
            try await archives.release(candidate, authorization: authorization)
            output = nil
            try await requireCurrent(plan)
            try check()
            let signed = try SigningArtifact(id: .init(recordID: .init(plan.operation.attemptID.rawValue),
                contentDigest: .init(digest: rendered.id.digest.digest)), artifact: rendered, plan: plan, verificationReport: report)
            // From this point an interrupted or uncertain write must be reconciled by M17.
            // Neither the private file nor the immutable original is eligible for blind cleanup.
            startedPromotion = true
            let promoted = try await files.files(.promote(file, expectedRevision: file.revision), authorization: authorization)
            guard case .promoted(let final) = promoted.outcome else { throw fileError(promoted, plan: plan) }
            try await requireCurrent(plan)
            try check()
            let record = try ArtifactOwnershipRecord(subject: .signed(signed, inputs: .init(plan), parent: parent), file: final)
            let batchID = plan.operation.attemptID.rawValue
            let committed = try await repository.publish(record, operation: plan.operation, expected: expectedStoreRevision,
                                                          batchID: batchID, deadline: deadline)
            if case .unknown(let failure) = committed.disposition { throw failure }
            guard committed.batchID == batchID, committed.expectedRevision == expectedStoreRevision,
                  committed.resultingRevision != nil else { throw signingFailure(.unknownOutcome, plan) }
            try await requireCurrent(plan)
            try check()
            return signed
        } catch {
            // Retire only known unpublished candidates. Drain the native borrower
            // before cleanup, and preserve the primary failure on a cleanup error.
            let unpromoted = startedPromotion ? nil : stagedFile
            await Task.detached { [archives, files, output, inputOpen, package] in
                if let output { try? await archives.release(output, authorization: authorization) }
                if inputOpen { try? await archives.release(extracted, authorization: authorization) }
                if let package { try? package.discard() }
                if let unpromoted {
                    _ = try? await files.files(.cleanupStage(unpromoted, expectedRevision: unpromoted.revision),
                                               authorization: authorization)
                }
            }.value
            if startedPromotion {
                if let failure = error as? Failure,
                   failure.classification.recoveryAction == .reconcileEffect,
                   [.partial, .unknown].contains(failure.classification.effectCertainty) {
                    throw failure
                }
                throw signingFailure(.unknownOutcome, plan)
            }
            if let failure = error as? Failure { throw failure }
            if error is CancellationError { throw signingFailure(.cancelled, plan) }
            if let storage = error as? ArchiveStageIOError {
                throw signingFailure(storage == .changedObject ? .integrityFailure : .persistenceFailure, plan)
            }
            if error is SignedOutputError { throw signingFailure(.integrityFailure, plan) }
            throw signingFailure(.invalidInput, plan)
        }
    }

    private func requireCurrent(_ plan: SigningPlan) async throws {
        guard try await current(plan.operation) == plan.context else { throw signingFailure(.staleGeneration, plan) }
    }

    private func fileError(_ receipt: FileReceipt, plan: SigningPlan) -> Failure {
        switch receipt.outcome {
        case .partial(let failure), .unknown(let failure): failure
        default: signingFailure(.unknownOutcome, plan)
        }
    }
}

private struct ContainedSigningGraph {
    private let files: SignedBundleFiles
    private let manifest: BundleManifest
    private let identity: SigningLease
    private let expected: SignedBundleExpectations
    private let profiles: [BundleRelativePath: Data]

    init(
        root: URL, manifest: BundleManifest, identity: SigningLease,
        expectations: SignedBundleExpectations, profiles: [BundleRelativePath: Data], check: () throws -> Void
    ) throws {
        files = try SignedBundleFiles(root: root, check: check)
        self.manifest = manifest
        self.identity = identity
        expected = expectations
        self.profiles = profiles
        let main = try mainApplication()
        guard files.items.keys.allSatisfy({ $0.hasPrefix(main.path.rawValue + "/") }),
              Set(manifest.targets.map(\.executablePath)).count == manifest.targets.count else {
            throw SignedOutputError.changed
        }
        for target in manifest.targets {
            guard try files.digest(target.executablePath.rawValue, check: check) == target.executableDigest.bytes,
                  try files.digest(plistPath(target), check: check) == target.infoPlistDigest.bytes else {
                throw SignedOutputError.changed
            }
            for resource in target.resources {
                guard try files.digest(resource.path.rawValue, check: check) == resource.digest.bytes else {
                    throw SignedOutputError.changed
                }
            }
        }
    }

    func package(
        in output: ArchiveStageWriter, stageParent: URL, archive: ArchivePolicy,
        engine: CodeSignKitAdapter.SignTarget, check: () throws -> Void
    ) throws {
        let main = try mainApplication()
        let copy = try ArchiveStageWriter(parentURL: stageParent, id: UUID(), requiredBytes: manifest.expandedByteCount, fault: nil)
        var removed = false
        defer { if !removed { try? copy.discard() } }
        try copy.protect()
        let empty = try ProvisioningEntitlements(entries: [])
        let targetPaths = Set(manifest.targets.map { $0.path.rawValue })
        var owners: [String: Set<String>] = [:]
        for path in files.items.keys {
            try check()
            var ancestor = path
            while let separator = ancestor.lastIndex(of: "/") {
                ancestor.removeSubrange(separator...)
                if targetPaths.contains(ancestor) {
                    owners[ancestor, default: []].insert(path)
                    break
                }
            }
        }
        let declaredExecutables = Set(manifest.targets.map { $0.executablePath.rawValue })
        let looseLibraries = Set(files.items.keys.filter { $0.hasSuffix(".dylib") }).subtracting(declaredExecutables)
        var overwritten = declaredExecutables.union(looseLibraries)
        var directories: Set<String> = []
        for target in manifest.targets {
            let path = target.path.rawValue
            let signingRoot = String(target.executablePath.rawValue.split(separator: "/").dropLast().joined(separator: "/"))
            overwritten.insert(signingRoot + "/_CodeSignature/CodeResources")
            overwritten.insert(path + "/embedded.mobileprovision")
        }
        for file in Set(files.items.keys).union(overwritten) {
            var parent = file
            while let separator = parent.lastIndex(of: "/") {
                parent.removeSubrange(separator...)
                directories.insert(parent)
            }
        }
        for directory in directories.sorted(by: { ($0.count, $0) < ($1.count, $1) }) {
            try check()
            try copy.directory(directory)
        }
        for (path, item) in files.items where !overwritten.contains(path) {
            try check()
            switch item {
            case .link(let destination): try copy.link(path, target: destination)
            case .regular:
                try copy.file(path, executable: false) { destination in
                    try files.withFile(path) { source in
                        var buffer = Data(count: Int(archive.streamingBufferBytes))
                        while true {
                            try check()
                            let count = buffer.withUnsafeMutableBytes { Darwin.read(source, $0.baseAddress, $0.count) }
                            if count < 0 && errno == EINTR { continue }
                            guard count >= 0 else { throw SignedOutputError.changed }
                            if count == 0 { break }
                            try ArchiveStageWriter.writeAll(buffer.prefix(count), to: destination, checkpoint: check)
                        }
                    }
                }
            }
        }

        var seals: [String: Data] = [:]
        for path in looseLibraries.sorted() {
            try check()
            guard let name = path.split(separator: "/").last else { throw SignedOutputError.malformed }
            let identifier = String(name)
            let data = try engine(.init(path: .init(rawValue: path), identifier: identifier, executable: files.mapExecutable(path),
                                        info: nil, resourceSeal: nil, entitlements: empty, identity: identity))
            try check()
            guard UInt64(data.count) <= archive.singleEntryExpandedBytes else { throw SignedOutputError.malformed }
            let signature = try SignedExecutable(data, check: check)
            guard let primary = signature.slices.first, signature.slices.allSatisfy({ $0.fileType == 6 }) else {
                throw SignedOutputError.malformed
            }
            seals[path] = primary.cdHash
            try copy.file(path, executable: true) { try ArchiveStageWriter.writeAll(data, to: $0, checkpoint: check) }
        }
        for target in manifest.targets.sorted(by: { ($0.path.rawValue.count, $0.path.rawValue) > ($1.path.rawValue.count, $1.path.rawValue) }) {
            try check()
            let path = target.path.rawValue
            let executable = target.executablePath.rawValue
            let signingRoot = executable.split(separator: "/").dropLast().joined(separator: "/")
            let infoPath = try plistPath(target)
            let info = try files.read(infoPath, limit: archive.streamingBufferBytes)
            let plist = try PropertyListSerialization.propertyList(from: info, format: nil) as? [String: Any]
            let approval = expected.approvals[target.path]
            guard let identifier = approval?.identifier ?? target.originalBundleID?.rawValue,
                  plist?["CFBundleIdentifier"] as? String == identifier else { throw SignedOutputError.changed }
            var entries: [String: [String: Any]] = [:]
            let prefix = signingRoot + "/"
            for item in owners[path, default: []].sorted() where item.hasPrefix(prefix) && item != infoPath && item != executable {
                try check()
                guard !overwritten.contains(item) || seals[item] != nil else { continue }
                let relative = String(item.dropFirst(prefix.count))
                if let digest = seals[item] {
                    entries[relative] = ["cdhash": digest]
                } else if case .link(let destination)? = files.items[item] {
                    entries[relative] = ["symlink": destination]
                } else {
                    entries[relative] = ["hash2": try files.digest(item, check: check)]
                }
            }
            for child in manifest.targets where child.parentPath == target.path {
                let childPath = child.path.rawValue
                guard childPath.hasPrefix(prefix), let digest = seals[childPath] else { throw SignedOutputError.changed }
                entries[String(childPath.dropFirst(prefix.count))] = ["cdhash": digest]
            }
            let seal = try encodeBundlePropertyList(["files2": entries])
            try copy.file(signingRoot + "/_CodeSignature/CodeResources", executable: false) {
                try ArchiveStageWriter.writeAll(seal, to: $0, checkpoint: check)
            }
            if let profile = profiles[target.path] {
                try copy.file(path + "/embedded.mobileprovision", executable: false) {
                    try ArchiveStageWriter.writeAll(profile, to: $0, checkpoint: check)
                }
            }
            let request = try ContainedSigningTarget(path: target.executablePath, identifier: identifier,
                executable: files.mapExecutable(executable), info: info, resourceSeal: seal,
                entitlements: approval?.entitlements ?? empty, identity: identity)
            let signed = try engine(request)
            try check()
            guard UInt64(signed.count) <= archive.singleEntryExpandedBytes else { throw SignedOutputError.malformed }
            let signature = try SignedExecutable(signed, check: check)
            guard let primary = signature.slices.first else { throw SignedOutputError.malformed }
            seals[path] = primary.cdHash
            try copy.file(executable, executable: true) { try ArchiveStageWriter.writeAll(signed, to: $0, checkpoint: check) }
        }
        try copy.seal(checkpoint: check)
        _ = try LocalArtifactCapture.capture(copy.url.appendingPathComponent(main.path.rawValue), in: output,
            limit: archive.compressedInputBytes, policy: archive, check: check)
        try output.seal(checkpoint: check)
        try copy.discard()
        removed = true
    }

    private func mainApplication() throws -> ManifestTarget {
        guard let main = manifest.targets.first(where: { $0.kind == .mainApplication }),
              main.path.rawValue.split(separator: "/").dropLast() == ["Payload"] else { throw SignedOutputError.changed }
        return main
    }

    private func plistPath(_ target: ManifestTarget) throws -> String {
        let flat = target.path.rawValue + "/Info.plist"
        if files.items[flat] != nil { return flat }
        let root = target.executablePath.rawValue.split(separator: "/").dropLast().joined(separator: "/")
        let path = root + "/Resources/Info.plist"
        guard root.hasPrefix(target.path.rawValue + "/Versions/"), files.items[path] != nil else {
            throw SignedOutputError.changed
        }
        return path
    }
}

private func signingFailure(_ code: FailureCode, _ plan: SigningPlan) -> Failure {
    let unknown = code == .unknownOutcome
    return Failure(classification: .init(domain: code == .cancelled ? .cancellation : .artifact, code: code, phase: .signed,
        retry: unknown ? .afterReconciliation : .never,
        effectCertainty: unknown ? .unknown : code == .cancelled ? .cancelled : .unavailable,
        recoveryAction: unknown ? .reconcileEffect : .none),
        operationID: plan.operation.operationID, attemptID: plan.operation.attemptID, scope: plan.context.scope)
}
