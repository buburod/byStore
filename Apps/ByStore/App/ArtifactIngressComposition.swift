@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) import ByStoreInfrastructure
import ByStoreWorkflows
import CryptoKit
import Foundation

struct ArtifactIngressPreview: Hashable, Sendable, CustomDebugStringConvertible {
    let acquisition: AcquisitionSpec
    let release: ReleaseDescriptor?
    let configuration: M08FrozenJobConfiguration
    let inspected: PermissionReview.Inspection
    let integrity: SourceIntegrityResult
    let decision: DecisionRequest

    var debugDescription: String { "ArtifactIngressPreview(<redacted>)" }
}

/// APP-0034 receives the exact reviewed candidate and its M08 hold. Installation still
/// requires an independently authorized target and the installation owner's plan.
struct ReviewedArtifactIngress: Sendable, CustomDebugStringConvertible {
    let preview: ArtifactIngressPreview
    let answer: DecisionAnswer
    let original: OriginalPayloadLease

    var debugDescription: String { "ReviewedArtifactIngress(<redacted>)" }
}

actor ArtifactIngressComposition {
    enum Input: Sendable {
        case document(URL)
        case remote(URL)
        case catalog(FrozenCatalogIngress)
    }

    typealias IsCurrent = @Sendable () async -> Bool
    typealias Capture = @Sendable (DocumentImportIntent, URL?, @escaping @Sendable () async throws -> Void) async throws -> ArtifactLease
    typealias Inspect = @Sendable (OriginalPayloadLease, ArchivePolicy) async throws -> PermissionReview.Inspection

    private struct Held {
        let preview: ArtifactIngressPreview
        let original: OriginalPayloadLease
        let authority: IsCurrent
        var approved: DecisionAnswer?
    }

    private let installation: InstallationID
    private let operatingSystem: CatalogOSVersion
    private let platform: ReleasePlatformID
    private let settings: any ConfigurationPort
    private let clock: any MonotonicClock
    private let originals: any OriginalPayloadOwnerPort
    private let capture: Capture
    private let inspect: Inspect
    private var running = false
    private var current: UUID?
    private var held: Held?

    init(installation: InstallationID, operatingSystem: CatalogOSVersion, platform: ReleasePlatformID,
         settings: any ConfigurationPort, clock: any MonotonicClock, originals: any OriginalPayloadOwnerPort,
         capture: @escaping Capture, inspect: @escaping Inspect) {
        self.installation = installation
        self.operatingSystem = operatingSystem
        self.platform = platform
        self.settings = settings
        self.clock = clock
        self.originals = originals
        self.capture = capture
        self.inspect = inspect
    }

    func prepare(_ input: Input, allowUnencryptedDownload: Bool = false, isCurrent: @escaping IsCurrent) async throws -> ArtifactIngressPreview {
        guard !running, held == nil else { throw ingressFailure(.unavailable) }
        let route = try resolve(input)
        let token = UUID()
        current = token
        running = true
        defer {
            running = false
            if held == nil { current = nil }
        }
        let configScope = try SettingScope(installationID: installation)
        try await check(route.spec, current: token, authority: isCurrent)
        let snapshot = try await settings.snapshot(configScope)
        let global = try await M08Settings.loadGlobalConfiguration(from: settings, expectedScope: configScope,
                                                                  expectedRevision: snapshot.revision)
        let config = M08FrozenJobConfiguration(configuration: global)
        try await check(route.spec, current: token, authority: isCurrent, configuration: config)
        let now = clock.now().uptimeNanoseconds
        guard route.spec.deadline.instant.uptimeNanoseconds > now else { throw ingressFailure(.deadlineExceeded, route.spec) }
        let remaining = route.spec.deadline.instant.uptimeNanoseconds - now
        let frozenContext = try FrozenContext(operationID: route.spec.operation.operationID, scope: route.spec.scope,
            configurationRevision: config.revision, generations: route.spec.generations,
            deadline: OperationDeadline(instant: Date().addingTimeInterval(Double(remaining) / 1_000_000_000)),
            interactionPolicy: .foreground)
        let verifier = try SourceIntegrityVerification(selection: route.spec, release: route.release, context: frozenContext,
            configuration: config, targetOS: operatingSystem, platform: platform)
        let consent: HTTPOriginConsent?
        if allowUnencryptedDownload, case .remote(let url) = route.spec.source {
            consent = try HTTPOriginConsent(id: UUID(), origin: url, scope: route.spec.scope,
                                            generations: route.spec.generations, consentedAt: Date())
        } else {
            consent = nil
        }
        let intent = try DocumentImportIntent(acquisition: verifier.acquisition, configuration: config,
            acquisitionPolicy: AcquisitionPolicy(maximumCompressedBytes: ProtectedFileStore.maximumFileBytes, httpOriginConsent: consent),
            archivePolicy: ArchivePolicy(compressedInputBytes: ProtectedFileStore.maximumFileBytes))
        try intent.acquisition.validate(policy: intent.acquisitionPolicy, operation: route.spec.operation,
            scope: route.spec.scope, generations: route.spec.generations, at: clock.now())
        let captured = try await capture(intent, route.document) {
            try await self.check(route.spec, current: token, authority: isCurrent, configuration: config)
        }
        try captured.validate(operation: route.spec.operation, scope: route.spec.scope, generations: route.spec.generations, at: clock.now())
        try await check(route.spec, current: token, authority: isCurrent, configuration: config)
        guard captured.deadline.instant <= route.spec.deadline.instant else { throw ingressFailure(.integrityFailure, route.spec) }
        let file = try request(for: captured)
        guard let original = try await originals.retainOriginal(file) else { throw ingressFailure(.unavailable, route.spec) }
        try original.validateBinding(for: file)
        do {
            try await check(route.spec, current: token, authority: isCurrent, configuration: config)
            guard original.lease.artifact == captured.artifact else { throw ingressFailure(.integrityFailure, route.spec) }
            let candidate = try await inspect(original, intent.archivePolicy)
            guard candidate.lease == original.lease else { throw ingressFailure(.staleGeneration, route.spec) }
            let integrity = try verifier.verify(original.lease, metadata: candidate.metadata, scope: route.spec.scope,
                generations: route.spec.generations, sourceGeneration: route.release?.catalogRevision.sourceGeneration, at: clock.now())
            try await check(route.spec, current: token, authority: isCurrent, configuration: config)
            let decision = try DecisionRequest(id: .init(UUID()), operationID: route.spec.operation.operationID,
                attemptID: route.spec.operation.attemptID, generations: route.spec.generations,
                deadline: original.lease.deadline, choices: [.approve, .reject])
            let preview = ArtifactIngressPreview(acquisition: route.spec, release: route.release, configuration: config,
                                                  inspected: candidate, integrity: integrity, decision: decision)
            held = Held(preview: preview, original: original, authority: isCurrent)
            return preview
        } catch {
            await originals.releaseOriginal(original)
            throw error
        }
    }

    func approve(_ expected: ArtifactIngressPreview, answer: DecisionAnswer) async throws {
        guard !running, var candidate = held, candidate.preview == expected, candidate.approved == nil,
              let token = current else { throw ingressFailure(.staleGeneration, expected.acquisition) }
        running = true
        defer { running = false }
        do {
            let input = expected.acquisition
            try await check(input, current: token, authority: candidate.authority, configuration: expected.configuration)
            let live = DecisionValidationContext(operationID: input.operation.operationID, attemptID: input.operation.attemptID,
                                                 generations: input.generations)
            guard try expected.decision.validate(answer, in: live, at: clock.now()) == .approve else {
                throw ingressFailure(.userRejected, input)
            }
            // The original owner independently verifies the same committed bytes and reference.
            let file = try request(for: candidate.original.lease)
            guard let retest = try await originals.retainOriginal(file) else { throw ingressFailure(.unavailable, input) }
            try retest.validateBinding(for: file)
            await originals.releaseOriginal(retest)
            guard retest.resource == candidate.original.resource, retest.lease.artifact == candidate.original.lease.artifact else {
                throw ingressFailure(.integrityFailure, input)
            }
            try await check(input, current: token, authority: candidate.authority, configuration: expected.configuration)
            try candidate.original.validate(for: file, at: clock.now())
            candidate.approved = answer
            held = candidate
        } catch {
            await cancel()
            if let error = error as? DecisionValidationError {
                throw ingressFailure(error == .expired ? .deadlineExceeded : .staleGeneration, expected.acquisition)
            }
            throw error
        }
    }

    /// The caller takes custody only after approval and an exact scene/configuration readback.
    func takeApproved(_ expected: ArtifactIngressPreview) async throws -> ReviewedArtifactIngress {
        guard !running, let candidate = held, candidate.preview == expected, let answer = candidate.approved,
              let token = current else { throw ingressFailure(.staleGeneration, expected.acquisition) }
        running = true
        defer { running = false }
        do {
            try await check(expected.acquisition, current: token, authority: candidate.authority, configuration: expected.configuration)
            try candidate.original.validate(for: request(for: candidate.original.lease), at: clock.now())
            current = nil
            held = nil
            return ReviewedArtifactIngress(preview: expected, answer: answer, original: candidate.original)
        } catch {
            await cancel()
            throw error
        }
    }

    func releaseHandoff(_ candidate: ReviewedArtifactIngress) async {
        await originals.releaseOriginal(candidate.original)
    }

    func cancel() async {
        current = nil
        let original = held?.original
        held = nil
        if let original { await originals.releaseOriginal(original) }
    }

    private func check(_ input: AcquisitionSpec, current token: UUID, authority: IsCurrent,
                       configuration: M08FrozenJobConfiguration? = nil) async throws {
        guard !Task.isCancelled, current == token else { throw ingressFailure(.cancelled, input) }
        guard !input.deadline.isExpired(at: clock.now()) else { throw ingressFailure(.deadlineExceeded, input) }
        if let configuration {
            let snapshot = try await settings.snapshot(configuration.scope)
            guard snapshot.id == configuration.snapshotID else { throw ingressFailure(.staleGeneration, input) }
        }
        guard await authority(), !Task.isCancelled, current == token else { throw ingressFailure(.cancelled, input) }
        guard !input.deadline.isExpired(at: clock.now()) else { throw ingressFailure(.deadlineExceeded, input) }
    }

    private func resolve(_ input: Input) throws -> (spec: AcquisitionSpec, release: ReleaseDescriptor?, document: URL?) {
        if case .catalog(let frozen) = input {
            guard frozen.spec.scope.installationID == installation, frozen.spec.generations == .init() else {
                throw ingressFailure(.staleGeneration, frozen.spec)
            }
            return (frozen.spec, frozen.release, nil)
        }
        let scope = try Scope(installationID: installation)
        let requestID = RequestID(UUID())
        let operation = OperationIdentity(operationID: .init(UUID()), attemptID: .init(UUID()), requestID: requestID)
        let source: AcquisitionSource
        let document: URL?
        switch input {
        case .document(let url):
            guard url.isFileURL else { throw ingressFailure(.invalidInput) }
            source = .localSelection(requestID.rawValue)
            document = url
        case .remote(let url):
            source = .remote(url)
            document = nil
        case .catalog:
            throw ingressFailure(.invariantViolation)
        }
        let fingerprint = try ByStoreDomain.SHA256Digest(bytes: Data(SHA256.hash(data: Data(requestID.rawValue.uuidString.utf8))))
        let download = DownloadIdentity(downloadID: .init(UUID()), requestFingerprint: .init(digest: fingerprint))
        let deadline = MonotonicDeadline(instant: try clock.now().advanced(byNanoseconds: ProtectedFileStore.maximumLeaseDurationNanoseconds))
        let spec = try AcquisitionSpec(download: download, operation: operation, scope: scope, generations: .init(),
            source: source, deadline: deadline)
        return (spec, nil, document)
    }

    private func request(for lease: ArtifactLease) throws -> OriginalPayloadRequest {
        try OriginalPayloadRequest(artifactID: lease.artifact.id, byteCount: lease.artifact.byteCount, operation: lease.operation,
            scope: lease.scope, generations: lease.generations, deadline: lease.deadline)
    }
}

private func ingressFailure(_ code: FailureCode, _ input: AcquisitionSpec? = nil) -> Failure {
    Failure(classification: .init(domain: code == .cancelled || code == .deadlineExceeded ? .cancellation : .artifact,
        code: code, phase: .inspected, retry: .never, effectCertainty: code == .cancelled ? .cancelled : .unavailable,
        recoveryAction: .none), operationID: input?.operation.operationID, attemptID: input?.operation.attemptID, scope: input?.scope)
}

#if os(iOS)
import SwiftUI
import UniformTypeIdentifiers

struct ArtifactIngressEntry: Identifiable {
    let id = UUID()
    let input: ArtifactIngressComposition.Input?
    let scene: IdentityDecisionScene

    static let ipa = UTType(filenameExtension: "ipa", conformingTo: .archive) ?? .archive
}

struct ArtifactIngressSheet: View {
    let entry: ArtifactIngressEntry
    let load: @Sendable () async throws -> ArtifactIngressComposition
    let scene: @MainActor @Sendable () -> IdentityDecisionScene?
    var handoff: (@MainActor @Sendable (ReviewedArtifactIngress) -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var owner: ArtifactIngressComposition?
    @State private var task: Task<Void, Never>?
    @State private var reviewed: ArtifactIngressPreview?
    @State private var issue: CatalogScreenIssue?
    @State private var urlText = ""
    @State private var allowHTTP = false
    @State private var accepted = false

    var body: some View {
        NavigationView {
            List {
                if accepted {
                    Label("Artifact review accepted", systemImage: "checkmark.circle")
                } else if let reviewed {
                    review(reviewed)
                } else if task != nil {
                    ProgressView("Acquiring and checking the app")
                } else if let issue {
                    Text(issue.message)
                } else if let input = entry.input {
                    if unencrypted(input) {
                        Toggle("Allow this unencrypted download", isOn: $allowHTTP)
                        Button("Download for Review") { inspect(input, allowHTTP: allowHTTP) }
                            .disabled(!allowHTTP)
                    }
                } else {
                    TextField("App download URL", text: $urlText)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onChange(of: urlText) { _ in allowHTTP = false }
                    if let url = enteredURL {
                        let input = ArtifactIngressComposition.Input.remote(url)
                        if unencrypted(input) { Toggle("Allow this unencrypted download", isOn: $allowHTTP) }
                        Button("Download for Review") { inspect(input, allowHTTP: allowHTTP) }
                            .disabled(unencrypted(input) && !allowHTTP)
                    }
                }
            }
            .navigationTitle("Review App")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { cancel(); dismiss() } } }
        }
        .navigationViewStyle(.stack)
        .onAppear {
            if let input = entry.input, !unencrypted(input), task == nil, reviewed == nil, issue == nil {
                inspect(input, allowHTTP: false)
            }
        }
        .onChange(of: phase) { phase in
            if phase != .active { cancel(); dismiss() }
        }
        .onDisappear { cancel() }
    }

    private var enteredURL: URL? {
        let text = urlText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.utf8.count <= 4_096, let url = URL(string: text), ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
              (try? SourceURLIdentity(normalizing: url)) != nil else { return nil }
        return url
    }

    private func unencrypted(_ input: ArtifactIngressComposition.Input) -> Bool {
        switch input {
        case .remote(let url): return url.scheme?.lowercased() == "http"
        case .catalog(let frozen):
            if case .remote(let url) = frozen.spec.source { return url.scheme?.lowercased() == "http" }
            return false
        case .document: return false
        }
    }

    private func review(_ preview: ArtifactIngressPreview) -> some View {
        let manifest = preview.inspected.metadata.manifest
        return Group {
            Section("Identity") {
                Text(verbatim: manifest.originalMainBundleID.rawValue)
                Text(verbatim: preview.inspected.metadata.version.rawValue)
                if let release = preview.release {
                    LabeledContentCompat(label: "Source release", value: release.key.version.rawValue)
                }
                LabeledContentCompat(label: "SHA-256", value: manifest.artifactID.digest.digest.hex)
            }
            Section("Bundle Targets") {
                ForEach(manifest.targets, id: \.path) {
                    Text(verbatim: $0.originalBundleID?.rawValue ?? $0.path.rawValue)
                }
            }
            Section("Permissions") {
                if preview.inspected.permissions.isEmpty { Text("No permissions declared by the inspected app targets.") }
                ForEach(preview.inspected.permissions, id: \.self) { item in
                    LabeledContentCompat(label: item.target.rawValue, value: item.identifier.value)
                }
            }
            Section("Verification") {
                LabeledContentCompat(label: "Configuration revision", value: String(preview.configuration.revision.rawValue))
                if preview.integrity.checks.contains(.checksum) { Label("Source checksum matched", systemImage: "checkmark") }
                if preview.integrity.checks.contains(.fileSize) { Label("Source size matched", systemImage: "checkmark") }
                if let issue { Text(issue.message) }
                Button("Accept Review") { approve(preview) }.disabled(task != nil)
            }
        }
    }

    private func inspect(_ input: ArtifactIngressComposition.Input, allowHTTP: Bool) {
        guard task == nil, scene() == entry.scene else { return }
        let expected = entry.scene
        let live = scene
        task = Task { @MainActor in
            defer { task = nil }
            do {
                let ready = try await load()
                guard !Task.isCancelled, live() == expected else { return }
                owner = ready
                let result = try await ready.prepare(input, allowUnencryptedDownload: allowHTTP) {
                    await live() == expected
                }
                guard !Task.isCancelled, live() == expected else { await ready.cancel(); return }
                reviewed = result
            } catch {
                guard !Task.isCancelled, live() == expected else { return }
                issue = CatalogScreenIssue(error)
            }
        }
    }

    private func approve(_ preview: ArtifactIngressPreview) {
        guard task == nil, scene() == entry.scene, let owner else { return }
        let request = preview.decision
        let answer = DecisionAnswer(requestID: request.id, operationID: request.operationID, attemptID: request.attemptID,
                                    generations: preview.acquisition.generations, choice: .approve)
        task = Task { @MainActor in
            defer { task = nil }
            do {
                try await owner.approve(preview, answer: answer)
                guard !Task.isCancelled, scene() == entry.scene else { await owner.cancel(); return }
                if let handoff {
                    let exact = try await owner.takeApproved(preview)
                    guard !Task.isCancelled, scene() == entry.scene else { await owner.releaseHandoff(exact); return }
                    handoff(exact)
                }
                accepted = true
            } catch {
                guard !Task.isCancelled else { return }
                issue = CatalogScreenIssue(error)
                reviewed = nil
            }
        }
    }

    private func cancel() {
        task?.cancel()
        if let owner { Task { await owner.cancel() } }
    }
}

private struct LabeledContentCompat: View {
    let label: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.caption).foregroundColor(.secondary)
            Text(verbatim: value)
        }
        .accessibilityElement(children: .combine)
    }
}
#endif
