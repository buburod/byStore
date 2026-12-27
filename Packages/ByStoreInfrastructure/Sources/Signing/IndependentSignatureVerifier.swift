import ByStoreDomain
import CryptoKit
import Foundation
import OpenSSLShim

/// M08 verifies a candidate read back from its protected archive writer under the
/// current attempt. The verifier has no signing, publication or device authority.
public actor IndependentSignatureVerifier {
    public typealias CurrentContext = @Sendable (OperationIdentity) async throws -> FrozenContext

    private let archives: ConfinedArchiveAdapter
    private let clock: any MonotonicClock
    private let current: CurrentContext

    public init(archives: ConfinedArchiveAdapter, clock: any MonotonicClock, current: @escaping CurrentContext) {
        self.archives = archives
        self.clock = clock
        self.current = current
    }

    public func verify(
        _ candidate: ArtifactLease, extracted: ConfinedArchiveStage, authorization: FileScope,
        stage: StageLease, manifest: BundleManifest, plan: SigningPlan,
        approvedTargets: [BundleTarget], policy: VerificationPolicy
    ) async throws -> VerificationReport {
        let clock = self.clock
        let check: @Sendable () throws -> Void = {
            let now = clock.now()
            try stage.validate(operation: plan.operation, context: plan.context, at: now)
            try candidate.validate(operation: plan.operation, scope: plan.context.scope,
                                   generations: plan.context.generations, at: now)
            if extracted.deadline.isExpired(at: now) { throw verifierFailure(.deadlineExceeded, candidate) }
        }
        try check()
        let source = extracted.source
        guard source.owner == .artifacts, candidate.artifact.storageReferenceID != stage.source.storageReferenceID,
              candidate.artifact.manifestID != nil, source.id == candidate.artifact.storageReferenceID,
              source.digest == candidate.artifact.id.digest.digest, source.byteCount == candidate.artifact.byteCount,
              source.scope == candidate.scope, source.generations == candidate.generations,
              extracted.operation == plan.operation,
              stage.source.id == plan.sourceArtifactID, stage.manifestID == manifest.id,
              stage.appliedCustomizationDigest == plan.customizationDigest,
              plan.customizationDigest != nil || stage.manifestID == plan.manifestID else {
            throw verifierFailure(.staleGeneration, candidate)
        }
        try await checkContext(plan, candidate: candidate)
        try check()
        let expected: SignedBundleExpectations
        do { expected = try SignedBundleExpectations(manifest: manifest, approvedTargets: approvedTargets, plan: plan) }
        catch { throw verifierFailure(.staleGeneration, candidate) }
        let report = try await archives.withStage(extracted, authorization: authorization) { root in
            try check()
            return try expected.verify(at: root, candidate: candidate.artifact, policy: policy, check: check)
        }
        try await checkContext(plan, candidate: candidate)
        try check()
        return report
    }
    private func checkContext(_ plan: SigningPlan, candidate: ArtifactLease) async throws {
        do {
            guard try await current(plan.operation) == plan.context else { throw verifierFailure(.staleGeneration, candidate) }
        } catch let error as Failure { throw error }
        catch { throw verifierFailure(error is CancellationError ? .cancelled : .unavailable, candidate) }
    }

}

struct SignedBundleExpectations: Sendable {
    struct Approval: Sendable {
        let identifier: String
        let entitlements: ProvisioningEntitlements
        let profileDigest: ProfileID
        let profileUUID: UUID
    }

    let manifest: BundleManifest
    let approvals: [BundleRelativePath: Approval]
    let certificate: CertificateID
    let team: String

    init(manifest: BundleManifest, approvedTargets: [BundleTarget], plan: SigningPlan) throws {
        let graph = Dictionary(uniqueKeysWithValues: manifest.targets.filter { $0.kind != .nestedCode }.map { ($0.path, $0) })
        let signer = plan.identitySelection.signingKey
        guard let accountTeam = signer.accountTeam, approvedTargets.count == graph.count, Set(approvedTargets.map(\.path)) == Set(graph.keys),
              Set(plan.profileSet.assignments.map(\.targetPath)) == Set(graph.keys) else {
            throw SignedOutputError.changed
        }
        var values: [BundleRelativePath: Approval] = [:]
        for target in approvedTargets {
            guard let manifestTarget = graph[target.path], target.originalBundleID == manifestTarget.originalBundleID,
                  target.parentPath == manifestTarget.parentPath,
                  (target.kind == .application) == (manifestTarget.kind == .mainApplication),
                  let profile = plan.profileSet.profile(for: target.path), profile.signatureTrust != .rejected,
                  profile.accountTeam == accountTeam, profile.bundlePattern.matches(target.effectiveBundleID),
                  profile.certificateIDs.contains(signer.certificateID), profile.entitlements.contains(target.entitlements) else {
                throw SignedOutputError.changed
            }
            values[target.path] = Approval(identifier: target.effectiveBundleID.rawValue, entitlements: target.entitlements,
                                           profileDigest: profile.profileID, profileUUID: profile.profileUUID)
        }
        self.init(manifest: manifest, approvals: values, certificate: signer.certificateID, team: accountTeam.appleTeamID.rawValue)
    }

    /// The public adapter builds this expectation only from the frozen M06/M07 plan.
    init(manifest: BundleManifest, approvals: [BundleRelativePath: Approval], certificate: CertificateID, team: String) {
        self.manifest = manifest
        self.approvals = approvals
        self.certificate = certificate
        self.team = team
    }

    func verify(
        at root: URL, candidate: ArtifactRef, policy: VerificationPolicy, check: () throws -> Void
    ) throws -> VerificationReport {
        let results: [VerificationDimension: VerificationStatus]
        do {
            let tree = try SignedBundleFiles(root: root, check: check)
            results = try verify(tree, check: check)
        } catch let error as Failure {
            throw error
        } catch let error as SignedOutputError {
            results = [.structure: error == .unsupported ? .unavailable : .failed]
        } catch {
            results = [.structure: .failed]
        }
        try check()
        let findings = try VerificationDimension.allCases.map { dimension in
            let status = results[dimension] ?? (VerificationDimension.mandatoryLocal.contains(dimension) ? .notEvaluated : .unavailable)
            let level: EvidenceLevel
            switch dimension {
            case .codeDirectory, .cms, .requirements: level = .cryptographicallyVerified
            default: level = .independentlyObserved
            }
            return try VerificationFinding(dimension: dimension, status: status,
                evidence: status == .passed ? .init(level: level) : nil,
                failureCode: status == .failed ? .integrityFailure : nil)
        }
        return try VerificationReport(artifact: candidate, policy: policy, findings: findings)
    }

    private func verify(_ tree: SignedBundleFiles, check: () throws -> Void) throws -> [VerificationDimension: VerificationStatus] {
        let graph = Dictionary(uniqueKeysWithValues: manifest.targets.map { ($0.path.rawValue, $0) })
        guard let main = manifest.targets.first(where: { $0.kind == .mainApplication }),
              tree.items.keys.allSatisfy({ $0.hasPrefix(main.path.rawValue + "/") }) else {
            throw SignedOutputError.changed
        }
        let empty = try ProvisioningEntitlements(entries: [])
        var ownedFiles: [String: Set<String>] = [:]
        for path in tree.items.keys {
            try check()
            var directory = path
            while let separator = directory.lastIndex(of: "/") {
                directory.removeSubrange(separator...)
                if graph[directory] != nil {
                    ownedFiles[directory, default: []].insert(path)
                    break
                }
            }
        }
        let children = Dictionary(grouping: manifest.targets.compactMap { target in
            target.parentPath.map { ($0.rawValue, target.path.rawValue) }
        }, by: \.0).mapValues { Set($0.map(\.1)) }
        var failure = Set<VerificationDimension>()
        var codeHashes: [String: Set<Data>] = [:]
        for target in manifest.targets.sorted(by: { $0.path.rawValue.count > $1.path.rawValue.count }) {
            try check()
            let path = target.path.rawValue
            let owned = ownedFiles[path, default: []]
            let executablePath = target.executablePath.rawValue
            let information = try infoPath(target, tree: tree)
            let info = try tree.read(information, limit: ArchivePolicy.maximumStreamingBufferBytes)
            let plist = try PropertyListSerialization.propertyList(from: info, format: nil) as? [String: Any]
            guard let identifier = plist?["CFBundleIdentifier"] as? String,
                  plist?["CFBundleExecutable"] as? String == executablePath.split(separator: "/").last.map(String.init) else {
                throw SignedOutputError.changed
            }
            let approval = approvals[target.path]
            if target.kind != .nestedCode && approval == nil { throw SignedOutputError.changed }
            if identifier != (approval?.identifier ?? target.originalBundleID?.rawValue ?? identifier) {
                failure.insert(.structure)
            }
            let signingRoot = String(executablePath[..<(executablePath.lastIndex(of: "/") ?? executablePath.endIndex)])
            let sealPath = signingRoot + "/_CodeSignature/CodeResources"
            let seal = try tree.read(sealPath, limit: ArchivePolicy.maximumStreamingBufferBytes)
            let profilePath = path + "/embedded.mobileprovision"
            if let approval {
                if (try? verifyProfile(tree.read(profilePath, limit: 1_048_576), approval: approval)) != true {
                    failure.insert(.entitlements)
                }
            } else if tree.items[profilePath] != nil {
                failure.insert(.entitlements)
            }
            let executable = try SignedExecutable(tree.mapExecutable(executablePath), check: check)
            let allowedFileTypes: Set<UInt32> = target.kind == .nestedCode ? [6, 8] : [2]
            if !executable.slices.allSatisfy({ allowedFileTypes.contains($0.fileType) }) { failure.insert(.structure) }
            try inspect(executable, identifier: identifier, expected: approval?.entitlements ?? empty, info: info,
                        seal: seal, failure: &failure, check: check)
            codeHashes[path] = Set(executable.slices.map(\.cdHash))
            var resources = owned.subtracting([information, executablePath, sealPath, profilePath])
            if signingRoot != path {
                let wrapper = Set(owned.filter { !$0.hasPrefix(signingRoot + "/") })
                if try !verifyVersionAliases(wrapper, owned: owned, bundle: path, signingRoot: signingRoot,
                                             executable: executablePath, tree: tree, check: check) {
                    failure.insert(.resources)
                }
                resources.subtract(wrapper)
            }
            let requiredChildren = children[path, default: []]
            if try !validateSeal(seal, root: signingRoot, resources: resources, children: requiredChildren, hashes: codeHashes,
                                 tree: tree, empty: empty, failure: &failure, check: check) {
                failure.insert(.resources)
            }
        }
        return Dictionary(uniqueKeysWithValues: VerificationDimension.mandatoryLocal.map { ($0, failure.contains($0) ? .failed : .passed) })
    }

    private func verifyProfile(_ cms: Data, approval: Approval) throws -> Bool {
        guard Data(SHA256.hash(data: cms)) == approval.profileDigest.digest.bytes,
              cms.withUnsafeBytes({ input in
                  bystore_verify_pinned_profile_cms(input.bindMemory(to: UInt8.self).baseAddress, input.count) == 1
              }) else { return false }
        var content = Data(count: cms.count)
        var size = 0
        let valid = cms.withUnsafeBytes { input in
            content.withUnsafeMutableBytes { output in
                bystore_profile_cms_plist(input.bindMemory(to: UInt8.self).baseAddress, input.count,
                    output.bindMemory(to: UInt8.self).baseAddress, output.count, &size) == 1
            }
        }
        guard valid, let plist = try PropertyListSerialization.propertyList(from: content.prefix(size), format: nil) as? [String: Any],
              let uuid = (plist["UUID"] as? String).flatMap(UUID.init(uuidString:)),
              let teams = plist["TeamIdentifier"] as? [String],
              let certificates = plist["DeveloperCertificates"] as? [Data],
              uuid == approval.profileUUID, teams == [team], (1...32).contains(certificates.count) else { return false }
        return certificates.contains { Data(SHA256.hash(data: $0)) == certificate.digest.bytes }
    }

    private func infoPath(_ target: ManifestTarget, tree: SignedBundleFiles) throws -> String {
        let flat = target.path.rawValue + "/Info.plist"
        if tree.items[flat] != nil { return flat }
        let executable = target.executablePath.rawValue
        let directory = executable.split(separator: "/").dropLast().joined(separator: "/")
        let path = directory + "/Resources/Info.plist"
        guard target.kind == .nestedCode, directory.hasPrefix(target.path.rawValue + "/Versions/"),
              tree.items[path] != nil else { throw SignedOutputError.changed }
        return path
    }

    private func inspect(
        _ executable: SignedExecutable, identifier: String, expected: ProvisioningEntitlements, info: Data?, seal: Data?,
        failure: inout Set<VerificationDimension>, check: () throws -> Void
    ) throws {
        for slice in executable.slices {
            try check()
            if slice.signingIdentifier != identifier || slice.team != team { failure.insert(.requirements) }
            if try !slice.verifyPages(check: check) || !slice.verifySpecialSlots(info: info, resources: seal) {
                failure.insert(.codeDirectory)
            }
            if !slice.verifyCMS(certificate: certificate) { failure.insert(.cms) }
            if (try? SignedPolicyAssertions.verifyEntitlements(xml: slice.specialBlobs[5], der: slice.specialBlobs[7], expected: expected)) != true {
                failure.insert(.entitlements)
            }
            if (try? SignedPolicyAssertions.verifyRequirement(slice.specialBlobs[2], identifier: identifier, team: team)) != true {
                failure.insert(.requirements)
            }
        }
    }

    /// The signed files of a versioned framework live in its concrete version.
    /// Outer aliases must identify that same version and must not hide another tree.
    private func verifyVersionAliases(
        _ aliases: Set<String>, owned: Set<String>, bundle: String, signingRoot: String,
        executable: String, tree: SignedBundleFiles, check: () throws -> Void
    ) throws -> Bool {
        let versionPrefix = bundle + "/Versions/"
        guard signingRoot.hasPrefix(versionPrefix), let executableName = executable.split(separator: "/").last else { return false }
        let version = signingRoot.dropFirst(versionPrefix.count)
        guard !version.isEmpty, version != "Current", !version.contains("/"),
              aliases.contains(versionPrefix + "Current"), aliases.contains(bundle + "/" + executableName) else {
            return false
        }
        var versionEntries: Set<Substring> = []
        let prefix = signingRoot + "/"
        for path in owned where path.hasPrefix(prefix) {
            try check()
            if let name = path.dropFirst(prefix.count).split(separator: "/").first { versionEntries.insert(name) }
        }
        for path in aliases {
            try check()
            guard case .link(let target)? = tree.items[path] else { return false }
            if path == versionPrefix + "Current" {
                guard target == version else { return false }
            } else {
                let name = path.dropFirst(bundle.count + 1)
                guard !name.contains("/"), target == "Versions/Current/" + name, versionEntries.contains(name) else {
                    return false
                }
            }
        }
        return true
    }

    private func validateSeal(
        _ bytes: Data, root: String, resources: Set<String>, children: Set<String>, hashes: [String: Set<Data>],
        tree: SignedBundleFiles, empty: ProvisioningEntitlements, failure: inout Set<VerificationDimension>,
        check: () throws -> Void
    ) throws -> Bool {
        guard let properties = try PropertyListSerialization.propertyList(from: bytes, format: nil) as? [String: Any],
              let files = properties["files2"] as? [String: [String: Any]], files.count == resources.count + children.count else {
            return false
        }
        for (relative, seal) in files {
            try check()
            let path = root + "/" + relative
            _ = try BundleRelativePath(rawValue: path)
            if children.contains(path) {
                guard seal["hash2"] == nil, seal["symlink"] == nil, let digest = seal["cdhash"] as? Data,
                      hashes[path]?.contains(digest) == true else { return false }
                continue
            }
            guard resources.contains(path), let item = tree.items[path] else { return false }
            switch item {
            case .link(let target):
                guard seal["hash2"] == nil, seal["cdhash"] == nil, seal["symlink"] as? String == target else { return false }
            case .regular:
                if path.hasSuffix(".dylib") {
                    let executable = try SignedExecutable(tree.mapExecutable(path), check: check)
                    guard let identifier = path.split(separator: "/").last.map(String.init),
                          seal["hash2"] == nil, seal["symlink"] == nil, let digest = seal["cdhash"] as? Data,
                          executable.slices.contains(where: { $0.cdHash == digest }),
                          executable.slices.allSatisfy({ $0.fileType == 6 }) else { return false }
                    try inspect(executable, identifier: identifier, expected: empty, info: nil, seal: nil,
                                failure: &failure, check: check)
                } else {
                    guard seal["cdhash"] == nil, seal["symlink"] == nil, let digest = seal["hash2"] as? Data,
                          try tree.digest(path, check: check) == digest else { return false }
                }
            }
        }
        return true
    }
}

private func verifierFailure(_ code: FailureCode, _ lease: ArtifactLease) -> Failure {
    Failure(classification: .init(domain: code == .cancelled ? .cancellation : .artifact, code: code, phase: .verified,
        retry: .never, effectCertainty: code == .cancelled ? .cancelled : .unavailable, recoveryAction: .none),
        operationID: lease.operation.operationID, attemptID: lease.operation.attemptID, scope: lease.scope)
}
