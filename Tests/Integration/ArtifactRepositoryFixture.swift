@_spi(PrivateStore) import ByStoreDomain
import CryptoKit
@_spi(PrivateStore) @testable import ByStoreInfrastructure
import Foundation

struct ArtifactRepositoryFixture: Sendable {
    let root: URL
    let installation = InstallationID(UUID())
    let schemaID = StoreSchemaID(rawValue: UUID())
    let rootID = UUID()
    let scope: Scope
    let settings: SettingScope
    let generations: ContextGenerations
    let team: AccountTeamScope?
    let schema: StoreSchema
    let files: ProtectedFileStore
    private let source = ArtifactFixtureSource()
    let settingID: SettingID
    let clock = ArtifactRepositoryClock()
    let deadline = MonotonicDeadline(instant: .init(uptimeNanoseconds: 10_000_000_000))

    init(teamScoped: Bool = false) throws {
        let configured = ProcessInfo.processInfo.environment["BYSTORE_ROUTE_OVERRIDE_TEST_TMP"]
        let candidate = configured ?? FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
        let path = candidate.hasPrefix("/var/") ? "/private" + candidate : candidate
        root = URL(fileURLWithPath: path, isDirectory: true).appendingPathComponent("m08-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        team = teamScoped ? try AccountTeamScope(installationID: installation, accountID: .init(UUID()),
            accountGeneration: .init(rawValue: 1), sessionGeneration: .init(rawValue: 1),
            teamID: .init("FIXTUREM08"), teamGeneration: .init(rawValue: 1)) : nil
        scope = try team?.scope ?? Scope(installationID: installation)
        generations = team?.generations ?? ContextGenerations()
        settings = try SettingScope(identity: scope)
        settingID = try SettingID("SET-001")
        schema = try StoreSchema(id: schemaID, version: PrivateStore.artifactWriterSchemaVersion, minimumReadableVersion: 1)
        files = ProtectedFileStore(rootURL: root.appendingPathComponent("files"), installationID: installation,
                                  sourceAccess: source, clock: clock)
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }

    func open(version: UInt32? = nil, fault: PrivateStoreFault = .none) async throws -> PrivateStore {
        let selected = try StoreSchema(id: schemaID, version: version ?? schema.version, minimumReadableVersion: 1)
        let store = PrivateStore(rootURL: root, installationID: installation, clock: clock, fault: fault)
        guard case .ready = try await store.open(selected) else { throw CocoaError(.fileReadCorruptFile) }
        return store
    }

    func owner(_ store: PrivateStore) -> ArtifactsRepository {
        ArtifactsRepository(store: store, schema: schema, files: files, rootID: rootID, clock: clock)
    }

    func configuration(_ store: PrivateStore, owner: ArtifactsRepository,
                       authority: (any ConfigurationRetentionAuthority)? = nil) throws -> ConfigurationRepository {
        let definition = try SettingDefinition(id: settingID, valueKind: .string,
            defaultValue: .value(SettingValue(string: "initial")), businessOwner: .application, scopes: [.global],
            migration: .versionedRevalidation, effect: .none, transition: .none, requiresExplicitAuthorization: false)
        let settingsSchema = try SettingSchema(descriptors: [SettingDescriptor(definition: definition)])
        return ConfigurationRepository(store: store, schema: schema, settingSchema: settingsSchema,
            currentGenerations: generations, clock: clock,
            generationFence: ConfigurationGenerationFenceCoordinator(initial: [scope: generations], clock: clock),
            artifactReader: owner, retentionAuthority: authority ?? owner)
    }

    func newOperation() -> OperationIdentity {
        OperationIdentity(operationID: .init(UUID()), attemptID: .init(UUID()), requestID: .init(UUID()))
    }

    func revision(_ store: PrivateStore) async throws -> StoreRevision {
        try await store.revision(for: scope, generations: generations)
    }

    func place(_ bytes: Data, operation: OperationIdentity, kind: String = "ipa",
               manifest: ManifestID? = nil, in targetScope: Scope? = nil) async throws -> (ArtifactRef, ProtectedFileReference) {
        let scope = targetScope ?? self.scope
        let id = UUID()
        let digest = try ByStoreDomain.SHA256Digest(bytes: Data(SHA256.hash(data: bytes)))
        let artifact = try ArtifactRef(id: .init(digest: .init(digest: digest), kind: .init(kind)),
                                       byteCount: UInt64(bytes.count), manifestID: manifest, storageReferenceID: id)
        source.set(bytes, for: id)
        let stage = try ProtectedFileStage(id: id, source: .artifact(artifact), operation: operation,
            scope: scope, generations: generations, digest: digest, byteCount: UInt64(bytes.count), deadline: deadline)
        let authorization = try FileScope(rootID: rootID, owner: .artifacts, operation: operation, scope: scope,
            generations: generations, allowedActions: [.write, .rename], deadline: deadline)
        let staged = try await files.files(.stage(stage), authorization: authorization)
        guard case .staged(let file) = staged.outcome else { throw CocoaError(.fileWriteUnknown) }
        let receipt = try await files.files(.promote(file, expectedRevision: file.revision), authorization: authorization)
        guard case .promoted(let file) = receipt.outcome else { throw CocoaError(.fileWriteUnknown) }
        return (artifact, file)
    }
}

struct ArtifactRepositoryClock: MonotonicClock {
    func now() -> MonotonicInstant { .init(uptimeNanoseconds: 10) }
}

private final class ArtifactFixtureSource: ProtectedFileSourceAccess, @unchecked Sendable {
    private let lock = NSLock()
    private var data: [UUID: Data] = [:]

    func set(_ bytes: Data, for id: UUID) { lock.withLock { data[id] = bytes } }

    func withProtectedFileSource(_ source: ProtectedFileSource, authorization: FileScope,
                                 using body: (UnsafeRawBufferPointer) throws -> Void) throws {
        guard case .artifact(let artifact) = source,
              let bytes = lock.withLock({ data[artifact.storageReferenceID] }) else { throw CocoaError(.fileReadNoSuchFile) }
        try bytes.withUnsafeBytes(body)
    }
}
