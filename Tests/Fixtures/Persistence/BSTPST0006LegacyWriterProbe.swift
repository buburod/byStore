import ByStoreDomain
@testable import ByStoreInfrastructure
import Foundation

/// Compiled only by the host test runner against the pinned pre-migration writer.
@main
struct BSTPST0006LegacyWriterProbe {
    static func main() async throws {
        let arguments = CommandLine.arguments
        guard arguments.count == 5,
              let installation = UUID(uuidString: arguments[2]),
              let schemaID = UUID(uuidString: arguments[3]),
              let mode = Mode(rawValue: arguments[4]) else {
            throw ProbeError.invalidFixture
        }
        let root = URL(fileURLWithPath: arguments[1], isDirectory: true).resolvingSymlinksInPath()
        let temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        let fixturePrefix = "BSTPST0006-"
        guard root.deletingLastPathComponent().path == temporary.path,
              root.lastPathComponent.hasPrefix(fixturePrefix),
              UUID(uuidString: String(root.lastPathComponent.dropFirst(fixturePrefix.count))) != nil else {
            throw ProbeError.invalidFixture
        }
        let exists = FileManager.default.fileExists(atPath: root.appendingPathComponent("ByStore.sqlite").path)
        guard exists == (mode == .open) else { throw ProbeError.invalidFixture }
        let store = PrivateStore(rootURL: root, installationID: InstallationID(installation))
        let schema = try StoreSchema(id: StoreSchemaID(rawValue: schemaID), version: 1, minimumReadableVersion: 1)
        let readiness = try await store.open(schema)
        print(readiness.description)
    }

    private enum Mode: String {
        case seed, open
    }

    private enum ProbeError: Error {
        case invalidFixture
    }
}
