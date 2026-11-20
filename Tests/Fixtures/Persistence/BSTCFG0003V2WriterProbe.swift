import ByStoreDomain
@testable import ByStoreInfrastructure
import Foundation

/// Built against the pinned recovery V2 source, using its actual open and owner commit.
@main
struct BSTCFG0003V2WriterProbe {
    static func main() async throws {
        let arguments = CommandLine.arguments
        guard arguments.count == 5,
              let installation = UUID(uuidString: arguments[2]),
              let schemaID = UUID(uuidString: arguments[3]),
              ["seed", "hold", "reject"].contains(arguments[4]) else { throw ProbeError.invalidFixture }
        let seed = arguments[4] == "seed"
        let hold = arguments[4] == "hold"
        let root = URL(fileURLWithPath: arguments[1], isDirectory: true).resolvingSymlinksInPath()
        let temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        let prefix = "BSTCFG0003-"
        guard root.deletingLastPathComponent().path == temporary.path,
              root.lastPathComponent.hasPrefix(prefix),
              UUID(uuidString: String(root.lastPathComponent.dropFirst(prefix.count))) != nil,
              FileManager.default.fileExists(atPath: root.appendingPathComponent("ByStore.sqlite").path) != seed
        else { throw ProbeError.invalidFixture }

        let installationID = InstallationID(installation)
        let scope = try SettingScope(installationID: installationID)
        let schema = try StoreSchema(id: StoreSchemaID(rawValue: schemaID), version: 2, minimumReadableVersion: 1)
        let generations = ContextGenerations()
        let store = PrivateStore(rootURL: root, installationID: installationID)
        let readiness = try await store.open(schema)
        if hold {
            guard case .ready = readiness else { throw ProbeError.unexpectedOutcome }
            FileHandle.standardOutput.write(Data("ready".utf8))
            _ = try FileHandle.standardInput.read(upToCount: 1)
            try await store.close()
            return
        }
        let snapshot = try ConfigSnapshot(
            id: ConfigSnapshotID(
                scope: scope.identity, schemaVersion: 1, revision: ConfigurationRevision(rawValue: seed ? 1 : 2)
            ),
            scope: scope,
            settings: [ConfigurationSetting(
                identity: SettingIdentity(id: SettingID("SET-001"), scope: scope),
                value: SettingValue(string: seed ? "archived-v2" : "unexpected-v2-write"),
                businessOwner: .application
            )]
        )
        let operation = OperationIdentity(operationID: OperationID(UUID()), attemptID: AttemptID(UUID()))
        let plan = try OwnerMutationPlan(
            id: operation.attemptID.rawValue, owner: .configuration, operation: operation,
            scope: scope.identity, generations: generations,
            deadline: MonotonicDeadline.after(nanoseconds: 10_000_000_000, using: SystemClock()),
            mutations: [.upsert(.configuration(snapshot))]
        )
        let expected = try StoreRevision(
            schemaID: schema.id, schemaVersion: schema.version, scope: scope.identity,
            generations: generations, value: seed ? 0 : 1
        )
        switch readiness {
        case .ready where seed:
            let receipt = try await store.commit(.ownerChanges(plan), expectedRevision: expected)
            guard receipt.resultingRevision?.value == 1 else { throw ProbeError.unexpectedOutcome }
            print("V2 open: ready; owner commit: revision 1")
        case .corrupt(let failure) where !seed && failure.code == .integrityFailure:
            do {
                _ = try await store.commit(.ownerChanges(plan), expectedRevision: expected)
                throw ProbeError.unexpectedOutcome
            } catch let failure as Failure where failure.code == .unavailable {
                print("V2 open: integrityFailure; owner commit: unavailable")
            }
        default:
            throw ProbeError.unexpectedOutcome
        }
        try await store.close()
    }

    private struct SystemClock: MonotonicClock {
        func now() -> MonotonicInstant {
            MonotonicInstant(uptimeNanoseconds: DispatchTime.now().uptimeNanoseconds)
        }
    }

    private enum ProbeError: Error {
        case invalidFixture, unexpectedOutcome
    }
}
