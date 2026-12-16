import CoreFoundation
import Foundation
import Security
import XCTest
import ByStoreDomain
@testable import ByStoreInfrastructure

/// Runs the production OpenSSL codec inside the app-hosted Simulator test process.
/// The fixture key and certificate are synthetic and are already checked in for BST-IDN-0002.
final class BSTIDN0002SimulatorTests: XCTestCase {
    func testSimulatorCodecExportsProfileAcceptedByAppleSecurity() async throws {
        let bundle = Bundle(for: Self.self)
        let keyURL = try XCTUnwrap(bundle.url(forResource: "synthetic-key", withExtension: "pk8"))
        let certificateURL = try XCTUnwrap(bundle.url(forResource: "synthetic-cert", withExtension: "der"))
        let privateKey = try Data(contentsOf: keyURL)
        let certificate = try Data(contentsOf: certificateURL)

        let operation = OperationIdentity(
            operationID: OperationID(rawValue: try uuid("20000000-0000-0000-0000-000000000001")),
            attemptID: AttemptID(rawValue: try uuid("20000000-0000-0000-0000-000000000002"))
        )
        let scope = try Scope(
            installationID: InstallationID(rawValue: try uuid("20000000-0000-0000-0000-000000000003")),
            accountID: AccountID(rawValue: try uuid("20000000-0000-0000-0000-000000000004")),
            teamID: AppleTeamID(rawValue: "ABCDE12345")
        )
        let now = DispatchTime.now().uptimeNanoseconds
        let deadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: now + 120_000_000_000))
        let vault = try ScopedVault(
            realKeychainServiceIdentifier: "com.bystore.idn0002.simulator.test",
            clock: SimulatorClock()
        )
        let codec = ProtectedPKCS12Codec(inputAccess: UnusedInputAccess(), vault: vault)
        let password = Data("simulator-fixture-password".utf8)

        let container = try codec.encodeEncryptedContainer(
            privateKeyDER: privateKey,
            leafCertificateDER: certificate,
            chainDER: [],
            password: password,
            deadline: deadline,
            operation: operation,
            scope: scope
        )

        XCTAssertLessThanOrEqual(container.count, ProtectedIdentityInput.maximumInputBytes)
        let (status, importedCount) = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                var imported: CFArray?
                let status = SecPKCS12Import(
                    container as CFData,
                    [kSecImportExportPassphrase as String: String(decoding: password, as: UTF8.self)] as CFDictionary,
                    &imported
                )
                continuation.resume(returning: (status, imported.map(CFArrayGetCount)))
            }
        }
        XCTAssertEqual(status, errSecSuccess)
        XCTAssertEqual(importedCount, 1)
    }

    private func uuid(_ value: String) throws -> UUID {
        try XCTUnwrap(UUID(uuidString: value))
    }
}

private struct SimulatorClock: MonotonicClock {
    func now() -> MonotonicInstant {
        MonotonicInstant(uptimeNanoseconds: DispatchTime.now().uptimeNanoseconds)
    }
}

private struct UnusedInputAccess: VaultSecretInputAccess {
    func withSecretInput(
        _ input: SecretInput,
        authorization: VaultScope,
        at now: MonotonicInstant,
        using body: (UnsafeRawBufferPointer, VaultInputBinding) throws -> Void
    ) throws {
        throw SimulatorTestError.unexpectedInputAccess
    }
}

private enum SimulatorTestError: Error {
    case unexpectedInputAccess
}
