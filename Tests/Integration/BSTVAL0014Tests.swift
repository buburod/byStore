import ByStoreDomain
@testable import ByStoreInfrastructure
import CoreFoundation
import Foundation
import Security
import XCTest

final class BSTVAL0014Tests: XCTestCase {
    func testIndependentReaderBindsTheExactCertificateAndPrivateKey() throws {
        let fixture = try TransferFixture()
        let output = try fixture.export()
        XCTAssertLessThanOrEqual(output.count, ProtectedIdentityInput.maximumInputBytes)

        let identity = try fixture.importIdentity(output, password: fixture.password)
        var copiedCertificate: SecCertificate?
        XCTAssertEqual(SecIdentityCopyCertificate(identity, &copiedCertificate), errSecSuccess)
        let certificate = try XCTUnwrap(copiedCertificate)
        XCTAssertEqual(SecCertificateCopyData(certificate) as Data, fixture.leaf)
        var copiedPrivateKey: SecKey?
        XCTAssertEqual(SecIdentityCopyPrivateKey(identity, &copiedPrivateKey), errSecSuccess)
        let key = try XCTUnwrap(copiedPrivateKey)
        let claim = try XCTUnwrap(SecKeyCopyPublicKey(key))
        let certificateKey = try XCTUnwrap(SecCertificateCopyKey(certificate))
        let claimedBytes = try XCTUnwrap(SecKeyCopyExternalRepresentation(claim, nil)) as Data
        let certificateBytes = try XCTUnwrap(SecKeyCopyExternalRepresentation(certificateKey, nil)) as Data
        XCTAssertEqual(claimedBytes, certificateBytes)
    }

    func testIndependentReaderRefusesAnIncorrectPasswordWithoutIdentity() throws {
        let fixture = try TransferFixture()
        let output = try fixture.export()
        let incorrect = try fixture.read(output, password: "wrong-t04-fixture-password")
        XCTAssertNotEqual(incorrect.0, errSecSuccess)
        XCTAssertEqual(incorrect.1?.count ?? 0, 0)
    }
}

private struct TransferFixture {
    let password = "private-t04-transfer-password"
    let leaf: Data
    let privateKey: Data
    let codec: ProtectedPKCS12Codec
    let clock = ProtectedFileSystemClock()
    let ids = DeterministicTestIdentifiers(namespace: 0x55)

    init() throws {
        #if SWIFT_PACKAGE
        let bundle = Bundle.module
        #else
        let bundle = Bundle(for: BSTVAL0014Tests.self)
        #endif
        privateKey = try Data(contentsOf: XCTUnwrap(bundle.url(forResource: "synthetic-key", withExtension: "pk8")))
        leaf = try Data(contentsOf: XCTUnwrap(bundle.url(forResource: "synthetic-cert", withExtension: "der")))
        // The serialized-output API never borrows a vault input. This fixture has no persisted key.
        let vault = try ScopedVault(realKeychainServiceIdentifier: "com.bystore.validation.t04", clock: clock)
        codec = ProtectedPKCS12Codec(inputAccess: UnusedTransferInput(), vault: vault)
    }

    func export() throws -> Data {
        try codec.encodeEncryptedContainer(privateKeyDER: privateKey, leafCertificateDER: leaf, chainDER: [],
            password: Data(password.utf8), deadline: .after(nanoseconds: 120_000_000_000, using: clock),
            operation: .init(operationID: ids.operation(), attemptID: ids.attempt()),
            scope: .init(installationID: ids.installation(), accountID: ids.account(), teamID: .init("T04SECRET1")))
    }

    func read(_ bytes: Data, password: String) throws -> (OSStatus, [[String: Any]]?) {
        var options: [String: Any] = [kSecImportExportPassphrase as String: password]
        #if os(macOS)
        guard #available(macOS 15, *) else { throw XCTSkip("Memory-only Security import requires macOS 15.") }
        options[kSecImportToMemoryOnly as String] = true
        #endif
        var results: CFArray?
        let status = SecPKCS12Import(bytes as CFData, options as CFDictionary, &results)
        return (status, results as? [[String: Any]])
    }

    func importIdentity(_ bytes: Data, password: String) throws -> SecIdentity {
        let (status, payload) = try read(bytes, password: password)
        XCTAssertEqual(status, errSecSuccess)
        XCTAssertEqual(payload?.count, 1)
        let rawIdentity = try XCTUnwrap(payload?.first?[kSecImportItemIdentity as String])
        let reference = rawIdentity as CFTypeRef
        guard CFGetTypeID(reference) == SecIdentityGetTypeID() else {
            throw FixtureError.unexpectedIdentity
        }
        return reference as! SecIdentity
    }

    enum FixtureError: Error { case unexpectedIdentity }
}

private struct UnusedTransferInput: VaultSecretInputAccess {
    func withSecretInput(
        _ input: SecretInput,
        authorization: VaultScope,
        at now: MonotonicInstant,
        using body: (UnsafeRawBufferPointer, VaultInputBinding) throws -> Void
    ) throws {
        XCTFail("Unexpected access to the owner vault.")
        throw CocoaError(.userCancelled)
    }
}
