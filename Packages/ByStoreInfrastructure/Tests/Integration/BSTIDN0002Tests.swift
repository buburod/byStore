import CoreFoundation
import CryptoKit
import Foundation
import OpenSSLShim
import Security
import XCTest
@_spi(PrivateStore) import ByStoreDomain
@testable import ByStoreInfrastructure

final class BSTIDN0002Tests: XCTestCase {

    func testProfileMissingAndTamperedMacAreDistinct() async throws {
        let fixture = try P12Fixture()
        let context = fixture.context()
        let keychain = P12TestKeychain()
        let vault = try ScopedVault(keychain: keychain, clock: P12TestClock())
        let (input, access) = try fixture.input(container: fixture.resource("missing-mac.p12"),
                                                password: Data("fixture".utf8), context: context)
        let codec = try await makeImporter(access: access, vault: vault, input: input)
        let candidate = try await codec.importCandidate(input)
        XCTAssertEqual(candidate.importEvidence?.risks, [.missingMacData, .plaintextKeyBag])

        var tampered = try fixture.resource("mac-1.p12")
        try tamperMacDigest(&tampered)
        let untouched = P12TestKeychain()
        let otherVault = try ScopedVault(keychain: untouched, clock: P12TestClock())
        let (badInput, badAccess) = try fixture.input(container: tampered, password: Data("fixture".utf8),
                                                      context: fixture.context())
        await assertImportFailure(input: badInput, access: badAccess, vault: otherVault, code: .integrityFailure)
        XCTAssertEqual(untouched.count, 0)
    }

    func testProfileCancellationAtEachInputRead() async throws {
        let fixture = try P12Fixture()
        for read in [1, 2] {
            let keychain = P12TestKeychain()
            let vault = try ScopedVault(keychain: keychain, clock: P12TestClock())
            let (input, access) = try fixture.input(container: fixture.resource("aes-256.p12"),
                password: Data("fixture".utf8), context: fixture.context(), cancelAfterRead: read)
            let task = Task { try await ProtectedPKCS12Codec(inputAccess: access, vault: vault).importCandidate(input) }
            do {
                _ = try await task.value
                XCTFail("Cancellation at read \(read) must stop the import.")
            } catch let failure as Failure {
                XCTAssertEqual(failure.code, .cancelled)
            }
            XCTAssertEqual(access.readCount, read)
            XCTAssertEqual(keychain.count, 0)
        }
    }

    func testProfileNativeCipherAllowlistAndNoSubstitution() throws {
        let fixture = try P12Fixture()
        for (name, legacy, expected): (String, Int32, Int32) in [
            ("aes-256", 0, Int32(BSTORE_P12_OK)),
            ("aes-128", 0, Int32(BSTORE_P12_UNSUPPORTED)),
            ("aes-128", 1, Int32(BSTORE_P12_OK)),
            ("aes-192", 1, Int32(BSTORE_P12_UNSUPPORTED)),
            ("unknown-cipher", 1, Int32(BSTORE_P12_UNSUPPORTED)),
        ] {
            let (algorithm, ciphertext) = try profileKeyEncryption(fixture.resource(name + ".p12"))
            let password = Data("fixture".utf8)
            var output: UnsafeMutablePointer<UInt8>?
            var length = 0
            let status = algorithm.withUnsafeBytes { alg in
                ciphertext.withUnsafeBytes { cipher in
                    password.withUnsafeBytes { pass in
                        bystore_pbe_decrypt(alg.bindMemory(to: UInt8.self).baseAddress, alg.count,
                            cipher.bindMemory(to: UInt8.self).baseAddress, cipher.count,
                            pass.bindMemory(to: UInt8.self).baseAddress, pass.count, legacy, nil, nil, &output, &length)
                    }
                }
            }
            defer { bystore_p12_clear_free(output, length) }
            XCTAssertEqual(status, expected, "\(name), legacy \(legacy)")
            if status == Int32(BSTORE_P12_OK), let output {
                XCTAssertEqual(Data(bytes: output, count: length), fixture.privateKey)
            } else {
                XCTAssertNil(output)
            }
        }
        let (algorithm, ciphertext) = try profileKeyEncryption(fixture.resource("duplicate-keys-bad-first.p12"))
        let password = Data("fixture".utf8)
        var output: UnsafeMutablePointer<UInt8>?
        var length = 0
        let status = algorithm.withUnsafeBytes { alg in
            ciphertext.withUnsafeBytes { cipher in
                password.withUnsafeBytes { pass in
                    bystore_pbe_decrypt(alg.bindMemory(to: UInt8.self).baseAddress, alg.count,
                        cipher.bindMemory(to: UInt8.self).baseAddress, cipher.count,
                        pass.bindMemory(to: UInt8.self).baseAddress, pass.count, 0, nil, nil, &output, &length)
                }
            }
        }
        defer { bystore_p12_clear_free(output, length) }
        XCTAssertEqual(status, Int32(BSTORE_P12_AUTHENTICATION), "The first duplicate is genuinely undecryptable.")
        XCTAssertNil(output)
    }

    func testProfileNativeMacFailureNeverAuthenticates() throws {
        let safe = Data([0x30, 0x00])
        let expected = Data(repeating: 0, count: 32)
        let salt = Data(repeating: 1, count: 16)
        // Even direct native calls with malformed password bytes must fail closed.
        let password = Data([0xff])
        let status = safe.withUnsafeBytes { source in
            expected.withUnsafeBytes { digest in
                salt.withUnsafeBytes { saltBytes in
                    password.withUnsafeBytes { pass in
                        bystore_p12_verify_mac(source.bindMemory(to: UInt8.self).baseAddress, source.count,
                            digest.bindMemory(to: UInt8.self).baseAddress, digest.count,
                            saltBytes.bindMemory(to: UInt8.self).baseAddress, saltBytes.count, 1, 1,
                            pass.bindMemory(to: UInt8.self).baseAddress, pass.count, nil, nil)
                    }
                }
            }
        }
        XCTAssertNotEqual(status, Int32(BSTORE_P12_OK), "A failed MAC calculation cannot authenticate input.")
    }

    func testProfileNativeIdentityChecksStopAtEveryFence() throws {
        let fixture = try P12Fixture()
        func match(_ probe: P12NativeFenceProbe) -> Int32 {
            var matches: Int32 = 0, rsa: Int32 = 0
            var bits: UInt32 = 0
            return fixture.privateKey.withUnsafeBytes { key in
                fixture.leaf.withUnsafeBytes { cert in
                    bystore_pkcs8_matches_certificate(
                        key.bindMemory(to: UInt8.self).baseAddress, key.count,
                        cert.bindMemory(to: UInt8.self).baseAddress, cert.count,
                        &matches, &bits, &rsa, p12TestNativeCheck, Unmanaged.passUnretained(probe).toOpaque())
                }
            }
        }
        let baseline = P12NativeFenceProbe()
        XCTAssertEqual(match(baseline), Int32(BSTORE_P12_OK))
        XCTAssertGreaterThan(baseline.count, 5)
        for stop in 1...baseline.count {
            for reason: Int32 in [1, 2] {
                let probe = P12NativeFenceProbe(stopAt: stop, reason: reason)
                XCTAssertEqual(match(probe), reason == 1 ? Int32(BSTORE_P12_CANCELLED) : Int32(BSTORE_P12_DEADLINE))
                XCTAssertEqual(probe.count, stop, "No subsequent native checkpoint may run.")
            }
        }
    }

    func testProfileRejectsUnsupportedCipherAndMultipleKeysBeforeDecryption() async throws {
        let fixture = try P12Fixture()
        for name in ["aes-192", "unknown-cipher", "duplicate-keys", "duplicate-keys-bad-first", "aggregate-over"] {
            let context = fixture.context()
            let keychain = P12TestKeychain()
            let vault = try ScopedVault(keychain: keychain, clock: P12TestClock())
            let (input, access) = try fixture.input(container: fixture.resource(name + ".p12"),
                                                    password: Data("fixture".utf8), context: context)
            let codec = try await makeImporter(access: access, vault: vault, input: input)
            do {
                _ = try await codec.importCandidate(input)
                XCTFail("\(name) must be rejected.")
            } catch let failure as Failure {
                XCTAssertEqual(failure.code, .invalidInput, name)
            }
            XCTAssertEqual(keychain.count, 0, name)
        }
    }

    func testProfileMacAndPBKDF2ProtectionBoundaries() async throws {
        let fixture = try P12Fixture()
        let password = Data("fixture".utf8)
        for rounds in [1, 599_999, 600_000, 1_200_000] {
            for kind in ["mac", "pbkdf2"] {
                let context = fixture.context()
                let keychain = P12TestKeychain()
                let vault = try ScopedVault(keychain: keychain, clock: P12TestClock())
                let (input, access) = try fixture.input(container: fixture.resource("\(kind)-\(rounds).p12"),
                                                        password: password, context: context)
                let codec = try await makeImporter(access: access, vault: vault, input: input)
                let candidate = try await codec.importCandidate(input)
                var expected: Set<String> = kind == "mac" ? ["plaintextKeyBag"] : []
                if rounds < 600_000 { expected.insert("reducedProtection") }
                XCTAssertEqual(Set(try XCTUnwrap(candidate.importEvidence).risks.map(\.rawValue)), expected,
                               "\(kind) at \(rounds)")
                XCTAssertEqual(keychain.count, 2)
            }
        }
        for kind in ["mac", "pbkdf2"] {
            for rounds in [0, 1_200_001] {
                let context = fixture.context()
                let keychain = P12TestKeychain()
                let vault = try ScopedVault(keychain: keychain, clock: P12TestClock())
                let (input, access) = try fixture.input(container: fixture.resource("\(kind)-\(rounds).p12"),
                                                        password: password, context: context)
                await assertImportFailure(input: input, access: access, vault: vault, code: .invalidInput)
                XCTAssertEqual(keychain.count, 0)
            }
        }
    }

    func testProfileCipherAdmissionAndCombinedRiskConsent() async throws {
        let fixture = try P12Fixture()
        let password = Data("fixture".utf8)
        for (name, expected) in [("aes-256", Set<String>()), ("aes-128", ["aes128Protection"])] {
            let context = fixture.context()
            let vault = try ScopedVault(keychain: P12TestKeychain(), clock: P12TestClock())
            let (input, access) = try fixture.input(container: fixture.resource(name + ".p12"),
                                                    password: password, context: context)
            let codec = try await makeImporter(access: access, vault: vault, input: input)
            let candidate = try await codec.importCandidate(input)
            XCTAssertEqual(Set(try XCTUnwrap(candidate.importEvidence).risks.map(\.rawValue)), expected, name)
        }
        for name in ["aes-192", "unknown-cipher", "duplicate-keys", "aggregate-over"] {
            let context = fixture.context()
            let keychain = P12TestKeychain()
            let vault = try ScopedVault(keychain: keychain, clock: P12TestClock())
            let (input, access) = try fixture.input(container: fixture.resource(name + ".p12"),
                                                    password: password, context: context)
            await assertImportFailure(input: input, access: access, vault: vault, code: .invalidInput)
            XCTAssertEqual(keychain.count, 0, name)
        }

        let context = fixture.context()
        let vault = try ScopedVault(keychain: P12TestKeychain(), clock: P12TestClock())
        let decisions = P12DecisionPort(.approve)
        let container = try fixture.resource("mixed-nested.p12")
        let (input, access) = try fixture.input(container: container, password: password, context: context)
        let owner = try await makeOwner(input: input, vault: vault, decisionPort: decisions)
        let codec = ProtectedPKCS12Codec(inputAccess: access, identities: owner.repository)
        let candidate = try await codec.importCandidate(input)
        let expected: Set<String> = ["reducedProtection", "aes128Protection", "sha1Protection"]
        XCTAssertEqual(Set(try XCTUnwrap(candidate.importEvidence).risks.map(\.rawValue)), expected)
        let evidence = try XCTUnwrap(candidate.importEvidence)
        let decision = DecisionID(rawValue: UUID())
        let partial = try IdentityImportRiskAcknowledgement(
            decisionID: decision, inputDigest: evidence.inputDigest, operation: candidate.operation,
            candidateID: candidate.id, candidateRevision: candidate.revision, scope: candidate.scope,
            generations: candidate.generations, risks: evidence.risks.subtracting([.aes128Protection]),
            deadline: candidate.deadline)
        let authorization = ImportAuthorization(
            authorizationID: UUID(), decisionID: decision, operation: candidate.operation, candidateID: candidate.id,
            candidateRevision: candidate.revision, scope: candidate.scope, generations: candidate.generations,
            keyOwner: .team(AccountTeamKey(accountID: try XCTUnwrap(candidate.scope.accountID),
                                           appleTeamID: try XCTUnwrap(candidate.scope.teamID))),
            explicitApproval: true, expectedIdentityRevision: nil, deadline: candidate.deadline,
            riskAcknowledgement: partial)
        XCTAssertThrowsError(try authorization.validate(candidate: candidate,
            at: MonotonicInstant(uptimeNanoseconds: DispatchTime.now().uptimeNanoseconds))) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        let id = try await owner.repository.commitPKCS12Candidate(candidate, interaction: .foreground)
        XCTAssertEqual(id, IdentityID(candidate.id))
        let promptRisks = await decisions.risks
        XCTAssertEqual(promptRisks, candidate.importEvidence?.risks)
        try await owner.store.close()
        guard case .ready = try await owner.store.open(owner.schema) else { return XCTFail("Reopen failed.") }
        let read = try await owner.store.readHistorical(owner: .identities,
            key: .identityLifecycle(context.operation), scope: context.scope, generations: context.generations)
        guard case .identityLifecycle(let record) = try XCTUnwrap(read).valueForCurrentWork() else {
            return XCTFail("Missing durable import binding.")
        }
        XCTAssertEqual(Set(try XCTUnwrap(record.importBinding).risks.map(\.rawValue)), expected)
        XCTAssertEqual(record.importBinding?.inputDigest, candidate.importEvidence?.inputDigest)
        do {
            _ = try await owner.repository.commitPKCS12Candidate(candidate, interaction: .foreground)
            XCTFail("A consumed decision must not authorize another publication.")
        } catch is Failure {}
        let requestCount = await decisions.count
        XCTAssertEqual(requestCount, 1)
    }

    func testCertificateReadFailureSurvivesExpiredCleanupAuthorization() async throws {
        let fixture = try P12Fixture(), context = fixture.context()
        let clock = P12ShiftClock(), keychain = P12TestKeychain()
        let vault = try ScopedVault(keychain: keychain, clock: clock)
        let (input, access) = try fixture.input(container: fixture.resource("unprotected-nomac-keybag.p12"),
                                               password: nil, context: context)
        let owner = try await makeOwner(input: input, vault: vault, decisionPort: P12DecisionPort(.approve))
        let candidate = try await ProtectedPKCS12Codec(inputAccess: access, identities: owner.repository).importCandidate(input)
        let id = try await owner.repository.commitPKCS12Candidate(candidate, interaction: .foreground)
        let page = try await owner.repository.enumerate(IdentityInventoryRequest(scope: context.scope, generations: context.generations))
        let reference = try XCTUnwrap(page.entries.first)
        let revision = try await owner.store.revision(for: context.scope, generations: context.generations)
        // The read fails first; advancing only the vault clock also makes the detached
        // five-second cleanup authorization expire, without sleeping or deleting material.
        keychain.failNextSecretCopy { clock.advance(180_000_000_000) }
        do {
            _ = try await owner.repository.readCertificateMaterial(
                IdentityCertificateMaterialRequest(identity: reference, operation: context.operation, deadline: context.deadline))
            XCTFail("The failed protected read must not return certificate material.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .integrityFailure, "Cleanup must not replace the primary read failure.")
        }
        let after = try await owner.store.revision(for: context.scope, generations: context.generations)
        let stored = try await owner.repository.read(identityID: id, scope: context.scope, generations: context.generations)
        XCTAssertEqual(after, revision)
        XCTAssertNotNil(stored)
        XCTAssertEqual(keychain.count, 2)
    }

    func testPublicationInterruptionReconcilesWithoutReplay() async throws {
        let fixture = try P12Fixture(), context = fixture.context()
        let faults: [PrivateStore.PKCS12PublicationTestFault] = [
            .unknownBeforeSave, .unknownAfterSave, .saveFailed, .cancelAfterConsent, .cancelAfterPublication
        ]
        for fault in faults {
            let vault = try ScopedVault(keychain: P12TestKeychain(), clock: P12TestClock())
            let decisions = P12DecisionPort(.approve)
            let (input, access) = try fixture.input(container: fixture.resource("unprotected-nomac-keybag.p12"),
                                                     password: nil, context: context)
            let owner = try await makeOwner(input: input, vault: vault, decisionPort: decisions)
            let candidate = try await ProtectedPKCS12Codec(inputAccess: access, identities: owner.repository).importCandidate(input)
            await owner.store.armPKCS12PublicationFaultForTesting(fault)
            let task = Task { try await owner.repository.commitPKCS12Candidate(candidate, interaction: .foreground) }
            let published = fault == .unknownAfterSave || fault == .cancelAfterPublication
            do {
                let id = try await task.value
                XCTAssertTrue(published)
                XCTAssertEqual(id, IdentityID(candidate.id))
            } catch let failure as Failure {
                XCTAssertFalse(published)
                let expected: FailureCode = fault == .unknownBeforeSave ? .unknownOutcome
                    : (fault == .cancelAfterConsent ? .cancelled : .persistenceFailure)
                XCTAssertEqual(failure.code, expected)
            }
            try await owner.store.close()
            guard case .ready = try await owner.store.open(owner.schema) else { return XCTFail("Reopen failed.") }
            let read = try await owner.store.readHistorical(owner: .identities,
                key: .identityLifecycle(context.operation), scope: context.scope, generations: context.generations)
            guard case .identityLifecycle(let record) = try XCTUnwrap(read).valueForCurrentWork() else {
                return XCTFail("Missing durable reconciliation evidence.")
            }
            XCTAssertEqual(record.state, published ? .terminalConfirmed : .consentConsumed)
            XCTAssertNotNil(record.consentRequestID)
            let identity = try await owner.repository.read(identityID: IdentityID(candidate.id), scope: context.scope,
                                                           generations: context.generations)
            XCTAssertEqual(identity != nil, published)
            if !published { try assertStagedReferencesRemainProtected(record) }
            do {
                _ = try await owner.repository.commitPKCS12Candidate(candidate, interaction: .foreground)
                XCTFail("A consumed attempt cannot be replayed after restart.")
            } catch is Failure {}
            let requests = await decisions.count
            XCTAssertEqual(requests, 1)
        }
    }

    func testForgedCandidateEvidenceAndKeyOnlySaveAreRejected() async throws {
        let fixture = try P12Fixture(), context = fixture.context()
        let vault = try ScopedVault(keychain: P12TestKeychain(), clock: P12TestClock())
        let decisions = P12DecisionPort(.approve)
        let (input, access) = try fixture.input(container: fixture.resource("unprotected-nomac-keybag.p12"),
                                                 password: nil, context: context)
        let owner = try await makeOwner(input: input, vault: vault, decisionPort: decisions)
        let candidate = try await ProtectedPKCS12Codec(inputAccess: access, identities: owner.repository).importCandidate(input)
        let forged = try IdentityCandidate(id: candidate.id, revision: candidate.revision, operation: candidate.operation,
            scope: candidate.scope, generations: candidate.generations, signingKey: candidate.signingKey,
            stagedKey: candidate.stagedKey, stagedCertificateMaterial: candidate.stagedCertificateMaterial,
            importEvidence: IdentityImportEvidence(inputDigest: SHA256Digest(bytes: Data(repeating: 1, count: 32)), risks: []),
            validity: candidate.validity, origin: .imported, deadline: candidate.deadline)
        do {
            _ = try await owner.repository.commitPKCS12Candidate(forged, interaction: .foreground)
            XCTFail("Forged risk evidence must not reach a decision.")
        } catch let failure as Failure { XCTAssertEqual(failure.code, .staleGeneration) }
        let binding = try IdentityKeyBindingRecord(identity: importReport(candidate), keyReference: candidate.stagedKey)
        let revision = try await owner.store.revision(for: context.scope, generations: context.generations)
        do {
            _ = try await owner.repository.save(binding, batchID: UUID(), operation: context.operation,
                expectedStoreRevision: revision, expectedIdentityRevision: nil, deadline: context.deadline)
            XCTFail("Omitting the certificate cannot publish a staged key.")
        } catch is Failure {}
        let requests = await decisions.count
        XCTAssertEqual(requests, 0)
        let identity = try await owner.repository.read(identityID: IdentityID(candidate.id), scope: context.scope,
                                                       generations: context.generations)
        XCTAssertNil(identity)
    }

    func testGenericOwnerWriterCannotRemoveStagedImportEvidence() async throws {
        let fixture = try P12Fixture(), context = fixture.context()
        let vault = try ScopedVault(keychain: P12TestKeychain(), clock: P12TestClock())
        let (input, access) = try fixture.input(container: fixture.resource("unprotected-nomac-keybag.p12"),
                                               password: nil, context: context)
        let owner = try await makeOwner(input: input, vault: vault, decisionPort: P12DecisionPort(.approve))
        _ = try await ProtectedPKCS12Codec(inputAccess: access, identities: owner.repository).importCandidate(input)
        let before = try await owner.store.readHistorical(owner: .identities,
            key: .identityLifecycle(context.operation), scope: context.scope, generations: context.generations)
        let record = try XCTUnwrap(before)
        let revision = try await owner.store.revision(for: context.scope, generations: context.generations)
        let plan = try OwnerMutationPlan(id: UUID(), owner: .identities, operation: context.operation,
            scope: context.scope, generations: context.generations, deadline: context.deadline,
            mutations: [.remove(.identityLifecycle(context.operation), expectedRecordRevision: record.recordRevision)])
        do {
            _ = try await owner.store.commit(.ownerChanges(plan), expectedRevision: revision)
            XCTFail("The generic writer cannot remove protected import ownership evidence.")
        } catch let failure as Failure { XCTAssertEqual(failure.code, .userRejected) }
        let after = try await owner.store.readHistorical(owner: .identities,
            key: .identityLifecycle(context.operation), scope: context.scope, generations: context.generations)
        XCTAssertEqual(after?.recordRevision, record.recordRevision)
        let afterRevision = try await owner.store.revision(for: context.scope, generations: context.generations)
        XCTAssertEqual(afterRevision, revision)
    }

    func testImportPublicationConsumesExactDecisionAndSurvivesReopening() async throws {
        let fixture = try P12Fixture(), context = fixture.context()
        let vault = try ScopedVault(keychain: P12TestKeychain(), clock: P12TestClock())
        let decisions = P12DecisionPort(.approve)
        let (input, access) = try fixture.input(container: fixture.resource("unprotected-nomac-keybag.p12"),
                                                 password: nil, context: context)
        let owner = try await makeOwner(input: input, vault: vault, decisionPort: decisions)
        let candidate = try await ProtectedPKCS12Codec(inputAccess: access, identities: owner.repository).importCandidate(input)
        let id = try await owner.repository.commitPKCS12Candidate(candidate, interaction: .foreground)
        XCTAssertEqual(id, IdentityID(candidate.id))
        let promptRisks = await decisions.risks
        XCTAssertEqual(promptRisks, candidate.importEvidence?.risks)
        let requests = await decisions.count
        XCTAssertEqual(requests, 1)
        try await owner.store.close()
        guard case .ready = try await owner.store.open(owner.schema) else { return XCTFail("Reopen failed.") }
        let read = try await owner.store.readHistorical(owner: .identities,
            key: .identityLifecycle(context.operation), scope: context.scope, generations: context.generations)
        guard case .identityLifecycle(let record) = try XCTUnwrap(read).valueForCurrentWork() else {
            return XCTFail("Missing committed lifecycle.")
        }
        XCTAssertEqual(record.state, .terminalConfirmed)
        XCTAssertNotNil(record.consentRequestID)
        XCTAssertEqual(record.terminalReceiptID, record.commitBatchID)
        let stored = try await owner.repository.read(identityID: id, scope: context.scope, generations: context.generations)
        XCTAssertEqual(stored?.report.signingKey, candidate.signingKey)
        XCTAssertNotEqual(stored?.report.lifecycleStatus, .active)
        do {
            _ = try await owner.repository.commitPKCS12Candidate(candidate, interaction: .foreground)
            XCTFail("A consumed candidate must not request or reuse another decision.")
        } catch is Failure {}
        let afterReplay = await decisions.count
        XCTAssertEqual(afterReplay, 1)
    }

    func testRejectedStaleAndCancelledDecisionsCannotPublish() async throws {
        let fixture = try P12Fixture(), context = fixture.context()
        for mode in [P12DecisionPort.Mode.reject, .mismatch, .cancel] {
            let vault = try ScopedVault(keychain: P12TestKeychain(), clock: P12TestClock())
            let decisions = P12DecisionPort(mode)
            let (input, access) = try fixture.input(container: fixture.resource("unprotected-nomac-keybag.p12"),
                                                     password: nil, context: context)
            let owner = try await makeOwner(input: input, vault: vault, decisionPort: decisions)
            let candidate = try await ProtectedPKCS12Codec(inputAccess: access, identities: owner.repository).importCandidate(input)
            let task = Task { try await owner.repository.commitPKCS12Candidate(candidate, interaction: .foreground) }
            do {
                _ = try await task.value
                XCTFail("An invalid decision must not publish.")
            } catch let failure as Failure {
                XCTAssertEqual(failure.code, mode == .reject ? .userRejected : (mode == .cancel ? .cancelled : .staleGeneration))
            }
            let stored = try await owner.repository.read(identityID: IdentityID(candidate.id), scope: context.scope,
                                                         generations: context.generations)
            XCTAssertNil(stored)
            let read = try await owner.store.readHistorical(owner: .identities,
                key: .identityLifecycle(context.operation), scope: context.scope, generations: context.generations)
            guard case .identityLifecycle(let record) = try XCTUnwrap(read).valueForCurrentWork() else {
                return XCTFail("Missing staged ownership.")
            }
            XCTAssertEqual(record.state, .resourceOwned)
            try assertStagedReferencesRemainProtected(record)
        }
    }

    func testStagedImportCannotBePublishedThroughOrdinaryIdentitySave() async throws {
        let fixture = try P12Fixture()
        let context = fixture.context()
        let vault = try ScopedVault(keychain: P12TestKeychain(), clock: P12TestClock())
        let (input, access) = try fixture.input(container: fixture.resource("unprotected-nomac-keybag.p12"),
                                                 password: nil, context: context)
        let owner = try await makeOwner(input: input, vault: vault)
        let candidate = try await ProtectedPKCS12Codec(inputAccess: access, identities: owner.repository).importCandidate(input)
        let report = try importReport(candidate)
        let binding = try IdentityKeyBindingRecord(identity: report, keyReference: candidate.stagedKey,
            certificateMaterialReference: candidate.stagedCertificateMaterial)
        let revision = try await owner.store.revision(for: context.scope, generations: context.generations)
        do {
            _ = try await owner.repository.save(binding, batchID: UUID(), operation: context.operation,
                expectedStoreRevision: revision, expectedIdentityRevision: nil, deadline: context.deadline)
            XCTFail("Staged imports require M06's exact one-use decision before publication.")
        } catch is Failure {}
        let stored = try await owner.repository.read(identityID: report.identityID, scope: context.scope,
                                                     generations: context.generations)
        XCTAssertNil(stored)
    }

    private func importReport(_ candidate: IdentityCandidate) throws -> IdentityReport {
        let team = try XCTUnwrap(candidate.signingKey.accountTeam)
        let certificate = try CertificateMetadata(certificateID: candidate.signingKey.certificateID,
            publicKeyFingerprint: candidate.signingKey.publicKeyFingerprint, subject: nil, issuer: nil,
            teamClaim: nil, remoteCertificateID: nil, validity: candidate.validity, issuerTrust: .unknown,
            revocation: CertificateRevocationEvidence(status: .unknown, evidenceLevel: nil, observedAt: nil))
        return try IdentityReport(identityID: IdentityID(candidate.id), signingKey: candidate.signingKey,
            keyOwner: .team(team), scope: candidate.scope, generations: candidate.generations,
            revision: IdentityRevision(rawValue: 1), lifecycleStatus: .retainedLocalOnly,
            keyAvailability: .available, keyCorrespondence: .verified, certificate: certificate,
            profileMembership: IdentityProfileMembership(status: .unknown, profileIDs: []), observedAt: Date())
    }

    func testProtectedExportUsesExactProfileAndAppleSecurityCanImportIt() throws {
        let fixture = try P12Fixture()
        let context = fixture.context()
        let vault = try ScopedVault(keychain: P12TestKeychain(), clock: P12TestClock())
        let codec = ProtectedPKCS12Codec(inputAccess: P12TestInputAccess(values: [:]), vault: vault)
        let password = Data("fixture-passphrase".utf8)

        let container = try codec.encodeEncryptedContainer(
            privateKeyDER: fixture.privateKey,
            leafCertificateDER: fixture.leaf,
            chainDER: [],
            password: password,
            deadline: context.deadline,
            operation: context.operation,
            scope: context.scope
        )

        XCTAssertLessThanOrEqual(container.count, ProtectedIdentityInput.maximumInputBytes)
        try assertCanonicalExportProfile(container)

        var imported: CFArray?
        let status = SecPKCS12Import(
            container as CFData,
            [kSecImportExportPassphrase as String: String(decoding: password, as: UTF8.self)] as CFDictionary,
            &imported
        )
        XCTAssertEqual(status, errSecSuccess, "Apple Security must independently import the emitted PFX.")
        XCTAssertNotNil(imported)
        if let imported { XCTAssertEqual(CFArrayGetCount(imported), 1) }
    }

    func testProtectedExportRejectsEmptyPasswordNULInvalidUTF8AndOversizedPassword() throws {
        let fixture = try P12Fixture()
        let context = fixture.context()
        let vault = try ScopedVault(keychain: P12TestKeychain(), clock: P12TestClock())
        let codec = ProtectedPKCS12Codec(inputAccess: P12TestInputAccess(values: [:]), vault: vault)

        for password in [Data(), Data([0x61, 0x00, 0x62]), Data([0xff]), Data(repeating: 0x61, count: 257)] {
            XCTAssertThrowsError(try codec.encodeEncryptedContainer(
                privateKeyDER: fixture.privateKey,
                leafCertificateDER: fixture.leaf,
                chainDER: [],
                password: password,
                deadline: context.deadline,
                operation: context.operation,
                scope: context.scope
            )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
        }
    }

    func testProtectedContainerRoundTripsThroughM17AsNonVisibleM06Candidate() async throws {
        let fixture = try P12Fixture()
        let context = fixture.context()
        let keychain = P12TestKeychain()
        let vault = try ScopedVault(keychain: keychain, clock: P12TestClock())
        let codec = ProtectedPKCS12Codec(inputAccess: P12TestInputAccess(values: [:]), vault: vault)
        let password = Data("fixture-passphrase".utf8)
        let container = try codec.encodeEncryptedContainer(
            privateKeyDER: fixture.privateKey,
            leafCertificateDER: fixture.leaf,
            chainDER: [],
            password: password,
            deadline: context.deadline,
            operation: context.operation,
            scope: context.scope
        )

        let (input, access) = try fixture.input(container: container, password: password, context: context)
        let importer = try await makeImporter(access: access, vault: vault, input: input)
        let candidate = try await importer.importCandidate(input)

        XCTAssertEqual(candidate.origin, .imported)
        XCTAssertEqual(candidate.scope, context.scope)
        XCTAssertEqual(candidate.generations, context.generations)
        XCTAssertNotNil(candidate.stagedCertificateMaterial)
        XCTAssertEqual(candidate.importEvidence?.risks, [])
        XCTAssertEqual(candidate.importEvidence?.inputDigest,
                       try SHA256Digest(bytes: Data(SHA256.hash(data: container))))
        XCTAssertEqual(keychain.count, 2, "Only the exact key and certificate bundle may be staged.")
        XCTAssertFalse(candidate.description.contains(candidate.signingKey.publicKeyFingerprint.digest.hex))
        XCTAssertFalse(String(reflecting: candidate).contains(candidate.stagedKey.id.uuidString))
    }

    func testUnprotectedLegacyKeyBagIsStagedWithEveryRequiredRisk() async throws {
        let fixture = try P12Fixture()
        let context = fixture.context()
        let keychain = P12TestKeychain()
        let vault = try ScopedVault(keychain: keychain, clock: P12TestClock())
        let container = try fixture.resource("unprotected-nomac-keybag.p12")
        let (input, access) = try fixture.input(container: container, password: nil, context: context)

        let importer = try await makeImporter(access: access, vault: vault, input: input)
        let candidate = try await importer.importCandidate(input)

        XCTAssertEqual(candidate.importEvidence?.risks, [.missingMacData, .plaintextKeyBag, .emptyPassword])
        XCTAssertEqual(candidate.importEvidence?.inputDigest,
                       try SHA256Digest(bytes: Data(SHA256.hash(data: container))))
        XCTAssertEqual(keychain.count, 2)
        XCTAssertFalse(candidate.importEvidence?.description.contains(candidate.importEvidence?.inputDigest.hex ?? "") ?? true)
    }

    func testLegacyTripleDESAndRC2AreDetectedAndImportedOnlyUnderRiskEvidence() async throws {
        let fixture = try P12Fixture()
        let context = fixture.context()
        let password = Data("fixture".utf8)

        let tripleDESStore = P12TestKeychain()
        let tripleDESVault = try ScopedVault(keychain: tripleDESStore, clock: P12TestClock())
        let tripleDESContainer = try fixture.resource("legacy-3des.p12")
        let (tripleDESInput, tripleDESAccess) = try fixture.input(
            container: tripleDESContainer, password: password, context: context
        )
        let tripleDESImporter = try await makeImporter(access: tripleDESAccess, vault: tripleDESVault, input: tripleDESInput)
        let tripleDESCandidate = try await tripleDESImporter.importCandidate(tripleDESInput)
        XCTAssertEqual(tripleDESCandidate.importEvidence?.risks, [.sha1Protection, .tripleDESProtection, .reducedProtection])
        XCTAssertEqual(tripleDESStore.count, 2)

        let rc2Store = P12TestKeychain()
        let rc2Vault = try ScopedVault(keychain: rc2Store, clock: P12TestClock())
        let rc2Container = try fixture.resource("legacy-rc2-40.p12")
        let (rc2Input, rc2Access) = try fixture.input(container: rc2Container, password: password, context: context)
        let rc2Importer = try await makeImporter(access: rc2Access, vault: rc2Vault, input: rc2Input)
        let rc2Candidate = try await rc2Importer.importCandidate(rc2Input)
        XCTAssertEqual(rc2Candidate.importEvidence?.risks, [.sha1Protection, .tripleDESProtection, .rc2_40Protection, .reducedProtection])
        XCTAssertEqual(rc2Store.count, 2)
    }

    func testWrongPasswordAndTamperedMacAreTerminalBeforeAnyVaultWrite() async throws {
        let fixture = try P12Fixture()
        let context = fixture.context()
        let writerVault = try ScopedVault(keychain: P12TestKeychain(), clock: P12TestClock())
        let writer = ProtectedPKCS12Codec(inputAccess: P12TestInputAccess(values: [:]), vault: writerVault)
        let validPassword = Data("fixture-passphrase".utf8)
        let container = try writer.encodeEncryptedContainer(
            privateKeyDER: fixture.privateKey,
            leafCertificateDER: fixture.leaf,
            chainDER: [],
            password: validPassword,
            deadline: context.deadline,
            operation: context.operation,
            scope: context.scope
        )

        let wrongPasswordStore = P12TestKeychain()
        let wrongPasswordVault = try ScopedVault(keychain: wrongPasswordStore, clock: P12TestClock())
        let (wrongInput, wrongAccess) = try fixture.input(
            container: container, password: Data("wrong-password".utf8), context: context
        )
        await assertImportFailure(
            input: wrongInput, access: wrongAccess, vault: wrongPasswordVault,
            code: .integrityFailure
        )
        XCTAssertEqual(wrongPasswordStore.count, 0)

        var tampered = container
        try tamperMacDigest(&tampered)
        let tamperedStore = P12TestKeychain()
        let tamperedVault = try ScopedVault(keychain: tamperedStore, clock: P12TestClock())
        let (tamperedInput, tamperedAccess) = try fixture.input(
            container: tampered, password: validPassword, context: context
        )
        await assertImportFailure(
            input: tamperedInput, access: tamperedAccess, vault: tamperedVault,
            code: .integrityFailure
        )
        XCTAssertEqual(tamperedStore.count, 0)
    }

    func testUnlistedLegacyPBEAlgorithmIsRejectedWithoutFallbackOrStaging() async throws {
        let fixture = try P12Fixture()
        let context = fixture.context()
        var container = try fixture.resource("legacy-rc2-40.p12")
        let exactRC2OID = Data([0x06, 0x0a, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x0c, 0x01, 0x06])
        guard let range = container.range(of: exactRC2OID) else {
            XCTFail("Synthetic fixture must contain the admitted RC2-40 PBE OID.")
            return
        }
        container[range.upperBound - 1] = 0x05 // RC2-128 is outside the allowlist.
        let keychain = P12TestKeychain()
        let vault = try ScopedVault(keychain: keychain, clock: P12TestClock())
        let (input, access) = try fixture.input(container: container, password: Data("fixture".utf8), context: context)

        await assertImportFailure(input: input, access: access, vault: vault, code: .invalidInput)
        XCTAssertEqual(keychain.count, 0)
    }

    func testPerDerivationKDFLimitAndAggregateCompressionBudgetBoundaries() async throws {
        let fixture = try P12Fixture()
        var container = try fixture.resource("legacy-3des.p12")
        var replacements = 0
        container = try rewritingDER(container) { tag, content in
            guard tag == 0x02, content == Data([0x08, 0x00]) else { return nil }
            replacements += 1
            return Data([0x12, 0x4f, 0x81]) // 1,200,001, immediately over the admitted ceiling.
        }
        XCTAssertGreaterThanOrEqual(replacements, 2, "The MAC and encrypted bags carry independent rounds.")

        let context = fixture.context()
        let keychain = P12TestKeychain()
        let vault = try ScopedVault(keychain: keychain, clock: P12TestClock())
        let (input, access) = try fixture.input(container: container, password: Data("fixture".utf8), context: context)
        await assertImportFailure(input: input, access: access, vault: vault, code: .invalidInput)
        XCTAssertEqual(keychain.count, 0)

        var budget = KDFWorkBudget()
        try budget.add(KDFWorkBudget.maximumUnits, operation: context.operation, scope: context.scope)
        XCTAssertEqual(budget.units, KDFWorkBudget.maximumUnits)
        XCTAssertThrowsError(try budget.add(1, operation: context.operation, scope: context.scope)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertEqual(budget.units, KDFWorkBudget.maximumUnits, "Rejected accounting must preserve the admitted tally.")
    }

    func testInconsistentRSAPrivateComponentsAreRejectedBeforeStagingOrExport() async throws {
        let fixture = try P12Fixture()
        let context = fixture.context()
        let original = fixture.privateKey
        let container = try fixture.resource("unprotected-nomac-keybag.p12")
        let range = try XCTUnwrap(container.range(of: original))

        // The modulus and public exponent stay unchanged. Change d and the CRT coefficient
        // independently so public-key equality alone still identifies the same certificate.
        for component in [3, 8] {
            let malformed = try corruptRSAComponent(original, index: component)
            let store = P12TestKeychain()
            let vault = try ScopedVault(keychain: store, clock: P12TestClock())
            let codec = ProtectedPKCS12Codec(inputAccess: P12TestInputAccess(values: [:]), vault: vault)
            XCTAssertThrowsError(try codec.encodeEncryptedContainer(
                privateKeyDER: malformed, leafCertificateDER: fixture.leaf, chainDER: [],
                password: Data("fixture-passphrase".utf8), deadline: context.deadline,
                operation: context.operation, scope: context.scope
            )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
            var pfx = container
            pfx.replaceSubrange(range, with: malformed)
            let (input, access) = try fixture.input(container: pfx, password: nil, context: context)
            await assertImportFailure(input: input, access: access, vault: vault, code: .invalidInput)
            XCTAssertEqual(store.count, 0)
        }
    }

    func testMalformedTrailingEncryptedDataFieldIsRejectedBeforeStaging() async throws {
        let fixture = try P12Fixture()
        let context = fixture.context()
        let original = try fixture.resource("legacy-3des.p12")
        // EncryptedData version 0 cannot carry an unprotectedAttrs field. An extra
        // NULL must not be ignored even when the remaining encrypted safe is valid.
        let malformed = try modifyingAuthenticatedSafe(original) { info in
            let fields = try DERTestReader.children(info)
            guard try DERTestReader.oid(fields[0]) == "1.2.840.113549.1.7.6" else { return info.encoded }
            let encrypted = try DERTestReader.singleChild(fields[1], expectedTag: 0x30)
            var content = encrypted.content
            content.append(contentsOf: [0x05, 0x00])
            var result = fields[0].encoded
            result.append(testDER(tag: 0xa0, content: testDER(tag: 0x30, content: content)))
            return testDER(tag: 0x30, content: result)
        }
        let keychain = P12TestKeychain()
        let vault = try ScopedVault(keychain: keychain, clock: P12TestClock())
        let (input, access) = try fixture.input(container: malformed, password: Data("fixture".utf8), context: context)
        let codec = try await makeImporter(access: access, vault: vault, input: input)
        do {
            _ = try await codec.importCandidate(input)
            XCTFail("Malformed encrypted data must not be staged.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .invalidInput)
        }
        XCTAssertEqual(keychain.count, 0)
    }

    func testEncapsulatedSafeContentsEnforceDepthElementAndLengthBounds() async throws {
        let fixture = try P12Fixture()
        let context = fixture.context()
        let original = try fixture.resource("unprotected-nomac-keybag.p12")
        let safeBagOID = Data([0x06, 0x0b, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x0c, 0x0a, 0x01, 0x06])
        for variant in 0..<3 {
            let malformed = try modifyingAuthenticatedSafe(original) { info in
                let fields = try DERTestReader.children(info)
                guard try DERTestReader.oid(fields[0]) == "1.2.840.113549.1.7.1" else { return info.encoded }
                let octets = try DERTestReader.singleChild(fields[1], expectedTag: 0x04)
                var contents = octets.content
                switch variant {
                case 0:
                    for _ in 0..<5 {
                        var bag = safeBagOID
                        bag.append(testDER(tag: 0xa0, content: contents))
                        contents = testDER(tag: 0x30, content: testDER(tag: 0x30, content: bag))
                    }
                case 1:
                    let root = try DERTestReader.root(contents)
                    var elements = root.content
                    for _ in 0..<8_193 { elements.append(contentsOf: [0x05, 0x00]) }
                    contents = testDER(tag: 0x30, content: elements)
                default:
                    contents = Data([0x30, 0x84, 0xff, 0xff, 0xff, 0xff])
                }
                var result = fields[0].encoded
                result.append(testDER(tag: 0xa0, content: testDER(tag: 0x04, content: contents)))
                return testDER(tag: 0x30, content: result)
            }
            let keychain = P12TestKeychain()
            let vault = try ScopedVault(keychain: keychain, clock: P12TestClock())
            let (input, access) = try fixture.input(container: malformed, password: nil, context: context)
            let codec = try await makeImporter(access: access, vault: vault, input: input)
            do {
                _ = try await codec.importCandidate(input)
                XCTFail("An excessive or malformed inner safe must not be staged.")
            } catch let failure as Failure {
                XCTAssertEqual(failure.code, .invalidInput)
            }
            XCTAssertEqual(keychain.count, 0)
        }
    }

    func testIncorrectExplicitBagAndCertificateWrappersAreRejected() async throws {
        let fixture = try P12Fixture()
        let context = fixture.context()
        let original = try fixture.resource("unprotected-nomac-keybag.p12")
        for certificateWrapper in [false, true] {
            var changed = false
            let malformed = try modifyingAuthenticatedSafe(original) { info in
                let infoFields = try DERTestReader.children(info)
                guard try DERTestReader.oid(infoFields[0]) == "1.2.840.113549.1.7.1" else { return info.encoded }
                let octets = try DERTestReader.singleChild(infoFields[1], expectedTag: 0x04)
                let bags = try DERTestReader.children(DERTestReader.root(octets.content))
                var encodedBags = Data()
                for bag in bags {
                    let fields = try DERTestReader.children(bag)
                    let oid = try DERTestReader.oid(fields[0])
                    var content = Data()
                    if !changed && ((!certificateWrapper && oid == "1.2.840.113549.1.12.10.1.1")
                        || (certificateWrapper && oid == "1.2.840.113549.1.12.10.1.3")) {
                        content.append(fields[0].encoded)
                        if certificateWrapper {
                            let certBag = try DERTestReader.singleChild(fields[1], expectedTag: 0x30)
                            let certFields = try DERTestReader.children(certBag)
                            var cert = certFields[0].encoded
                            cert.append(testDER(tag: 0xa1, content: certFields[1].content))
                            content.append(testDER(tag: 0xa0, content: testDER(tag: 0x30, content: cert)))
                        } else {
                            content.append(testDER(tag: 0xa1, content: fields[1].content))
                        }
                        for attribute in fields.dropFirst(2) { content.append(attribute.encoded) }
                        encodedBags.append(testDER(tag: 0x30, content: content))
                        changed = true
                    } else { encodedBags.append(bag.encoded) }
                }
                var result = infoFields[0].encoded
                result.append(testDER(tag: 0xa0, content: testDER(tag: 0x04, content: testDER(tag: 0x30, content: encodedBags))))
                return testDER(tag: 0x30, content: result)
            }
            XCTAssertTrue(changed)
            let keychain = P12TestKeychain()
            let vault = try ScopedVault(keychain: keychain, clock: P12TestClock())
            let (input, access) = try fixture.input(container: malformed, password: nil, context: context)
            let codec = try await makeImporter(access: access, vault: vault, input: input)
            do {
                _ = try await codec.importCandidate(input)
                XCTFail("An incorrect explicit tag must not be staged.")
            } catch let failure as Failure {
                XCTAssertEqual(failure.code, .invalidInput)
            }
            XCTAssertEqual(keychain.count, 0)
        }
    }

    func testCancellationAfterEachProtectedWriteLeavesDurableRecoveryOwnership() async throws {
        let fixture = try P12Fixture()
        let context = fixture.context()
        let container = try fixture.resource("unprotected-nomac-keybag.p12")
        for write in [1, 2] {
            let store = P12TestKeychain(cancelAfterAdd: write)
            let vault = try ScopedVault(keychain: store, clock: P12TestClock())
            let (input, access) = try fixture.input(container: container, password: nil, context: context)
            let owner = try await makeOwner(input: input, vault: vault)
            let codec = ProtectedPKCS12Codec(inputAccess: access, identities: owner.repository)
            let task = Task { try await codec.importCandidate(input) }
            do {
                _ = try await task.value
                XCTFail("Cancellation must not deliver a candidate.")
            } catch let failure as Failure {
                XCTAssertEqual(failure.code, .cancelled)
            }
            XCTAssertEqual(store.count, write)
            try await owner.store.close()
            guard case .ready = try await owner.store.open(owner.schema) else {
                XCTFail("The owner store must reopen.")
                continue
            }
            let read = try await owner.store.readHistorical(owner: .identities,
                key: .identityLifecycle(context.operation), scope: context.scope, generations: context.generations)
            let value = try XCTUnwrap(read).valueForCurrentWork()
            guard case .identityLifecycle(let record) = value else {
                XCTFail("Interrupted writes must retain owner evidence.")
                continue
            }
            XCTAssertEqual(record.kind, .pkcs12Import)
            XCTAssertEqual(record.state, .admitted)
            XCTAssertNotNil(record.keyReference)
            XCTAssertNotNil(record.importBinding?.certificateReference)
            XCTAssertEqual(record.importBinding?.inputDigest, try SHA256Digest(bytes: Data(SHA256.hash(data: container))))
            try assertStagedReferencesRemainProtected(record)
        }
    }

    func testReadbackFailureAndOwnerCASFailureRetainExactReferencesAcrossRestart() async throws {
        let fixture = try P12Fixture()
        let context = fixture.context()
        let container = try fixture.resource("unprotected-nomac-keybag.p12")
        for boundary in 1...3 {
            let keychain = P12TestKeychain(failReadbackAfterAdd: boundary <= 2 ? boundary : nil)
            let vault = try ScopedVault(keychain: keychain, clock: P12TestClock())
            let (input, access) = try fixture.input(container: container, password: nil, context: context)
            let owner = try await makeOwner(input: input, vault: vault)
            if boundary == 3 {
                keychain.afterAdd = { count in
                    guard count == 2 else { return }
                    // The vault's synchronous test adapter runs while the store actor is free.
                    let ready = DispatchSemaphore(value: 0)
                    Task.detached {
                        await owner.store.armFaultForTesting(.saveFailedBeforeCommit)
                        ready.signal()
                    }
                    _ = ready.wait(timeout: .now() + 10)
                }
            }
            let codec = ProtectedPKCS12Codec(inputAccess: access, identities: owner.repository)
            do {
                _ = try await codec.importCandidate(input)
                XCTFail("An unconfirmed write must not deliver a candidate.")
            } catch let failure as Failure {
                XCTAssertEqual(failure.code, boundary <= 2 ? .unknownOutcome : .persistenceFailure)
            }
            XCTAssertEqual(keychain.count, boundary == 1 ? 1 : 2)
            try await owner.store.close()
            guard case .ready = try await owner.store.open(owner.schema) else {
                XCTFail("The isolated store must reopen.")
                continue
            }
            let read = try await owner.store.readHistorical(owner: .identities,
                key: .identityLifecycle(context.operation), scope: context.scope, generations: context.generations)
            let value = try XCTUnwrap(read).valueForCurrentWork()
            guard case .identityLifecycle(let record) = value else {
                XCTFail("Uncertain resources must remain owned for reconciliation.")
                continue
            }
            XCTAssertEqual(record.state, .admitted)
            XCTAssertNotNil(record.keyReference)
            XCTAssertNotNil(record.importBinding?.certificateReference)
            XCTAssertEqual(record.importBinding?.inputDigest, try SHA256Digest(bytes: Data(SHA256.hash(data: container))))
            try assertStagedReferencesRemainProtected(record)
            // Replaying the same operation must not submit another protected write.
            do {
                _ = try await codec.importCandidate(input)
                XCTFail("A prior uncertain attempt must not be retried.")
            } catch is Failure {}
            XCTAssertEqual(keychain.count, boundary == 1 ? 1 : 2)
        }
    }

    private func assertStagedReferencesRemainProtected(
        _ record: IdentityLifecycleRecord, file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let key = try XCTUnwrap(record.keyReference, file: file, line: line)
        let certificate = try XCTUnwrap(record.importBinding?.certificateReference, file: file, line: line)
        let keyIdentity = try XCTUnwrap(RecoveryPhysicalResourceIdentity.from(key), file: file, line: line)
        let certificateIdentity = try XCTUnwrap(RecoveryPhysicalResourceIdentity.from(certificate), file: file, line: line)
        let index = OwnerStoreRecord.identityLifecycle(record).recoveryReferenceIndex
        XCTAssertEqual(index.references, [keyIdentity, certificateIdentity], file: file, line: line)
        XCTAssertTrue(index.conflicts(with: keyIdentity, in: record.scope.installationID), file: file, line: line)
        XCTAssertTrue(index.conflicts(with: certificateIdentity, in: record.scope.installationID), file: file, line: line)
    }

    func testUnknownOwnerAdmissionIsReconciledBeforeAnyProtectedWrite() async throws {
        let fixture = try P12Fixture()
        let context = fixture.context()
        let container = try fixture.resource("unprotected-nomac-keybag.p12")
        for fault in [PrivateStoreFault.unknownBeforeSave, .unknownAfterSave] {
            let keychain = P12TestKeychain()
            let vault = try ScopedVault(keychain: keychain, clock: P12TestClock())
            let (input, access) = try fixture.input(container: container, password: nil, context: context)
            let owner = try await makeOwner(input: input, vault: vault)
            await owner.store.armFaultForTesting(fault)
            let codec = ProtectedPKCS12Codec(inputAccess: access, identities: owner.repository)
            do {
                _ = try await codec.importCandidate(input)
                XCTAssertEqual(fault, .unknownAfterSave)
                XCTAssertEqual(keychain.count, 2)
            } catch let failure as Failure {
                XCTAssertEqual(fault, .unknownBeforeSave)
                XCTAssertEqual(failure.code, .unknownOutcome)
                XCTAssertEqual(keychain.count, 0)
            }
        }
    }

    func testExpiredInputAndMalformedPasswordFailBeforeVaultMutation() async throws {
        let fixture = try P12Fixture()
        let validPassword = Data("fixture-passphrase".utf8)
        let context = fixture.context()
        let writerVault = try ScopedVault(keychain: P12TestKeychain(), clock: P12TestClock())
        let writer = ProtectedPKCS12Codec(inputAccess: P12TestInputAccess(values: [:]), vault: writerVault)
        let container = try writer.encodeEncryptedContainer(
            privateKeyDER: fixture.privateKey,
            leafCertificateDER: fixture.leaf,
            chainDER: [],
            password: validPassword,
            deadline: context.deadline,
            operation: context.operation,
            scope: context.scope
        )

        let expiredContext = fixture.context(expired: true)
        let expiredStore = P12TestKeychain()
        let expiredVault = try ScopedVault(keychain: expiredStore, clock: P12TestClock())
        let (expiredInput, expiredAccess) = try fixture.input(
            container: container, password: validPassword, context: expiredContext
        )
        await assertImportFailure(
            input: expiredInput, access: expiredAccess, vault: expiredVault,
            code: .deadlineExceeded
        )
        XCTAssertEqual(expiredStore.count, 0)

        let malformedStore = P12TestKeychain()
        let malformedVault = try ScopedVault(keychain: malformedStore, clock: P12TestClock())
        let (malformedInput, malformedAccess) = try fixture.input(
            container: container, password: Data([0x61, 0x00, 0x62]), context: context
        )
        await assertImportFailure(
            input: malformedInput, access: malformedAccess, vault: malformedVault,
            code: .invalidInput
        )
        XCTAssertEqual(malformedStore.count, 0)
    }

    private func makeOwner(input: ProtectedIdentityInput, vault: ScopedVault, decisionPort: (any DecisionPort)? = nil) async throws
        -> (repository: IdentitiesRepository, store: PrivateStore, schema: StoreSchema)
    {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BSTIDN0002-\(UUID().uuidString)")
        let schema = try StoreSchema(id: StoreSchemaID(rawValue: UUID()),
            version: PrivateStore.configurationWriterSchemaVersion, minimumReadableVersion: 1)
        let store = PrivateStore(rootURL: root, installationID: input.scope.installationID,
                                 clock: P12TestClock(), writerAuthorized: true)
        addTeardownBlock {
            try? await store.close()
            try? FileManager.default.removeItem(at: root)
        }
        guard case .ready = try await store.open(schema) else {
            throw Failure(classification: FailureClassification(domain: .persistence, code: .unavailable,
                phase: .acquiring, retry: .never, effectCertainty: .unavailable, recoveryAction: .none), scope: input.scope)
        }
        return (IdentitiesRepository(store: store, schema: schema, certificateVault: vault, decisionPort: decisionPort), store, schema)
    }

    private func makeImporter(access: P12TestInputAccess, vault: ScopedVault, input: ProtectedIdentityInput) async throws
        -> ProtectedPKCS12Codec
    {
        let owner = try await makeOwner(input: input, vault: vault)
        return ProtectedPKCS12Codec(inputAccess: access, identities: owner.repository)
    }

    private func assertImportFailure(
        input: ProtectedIdentityInput,
        access: P12TestInputAccess,
        vault: ScopedVault,
        code: FailureCode,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            _ = try await ProtectedPKCS12Codec(inputAccess: access, vault: vault).importCandidate(input)
            XCTFail("Expected a typed import failure.", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
            XCTAssertFalse(failure.description.contains("fixture"), file: file, line: line)
            XCTAssertFalse(failure.debugDescription.contains("ABCDE12345"), file: file, line: line)
            XCTAssertFalse(String(reflecting: failure).contains(input.material.id.uuidString), file: file, line: line)
        } catch {
            XCTFail("Expected Failure, got \(type(of: error)).", file: file, line: line)
        }
    }
}

private struct P12Fixture {
    let privateKey: Data
    let leaf: Data

    init() throws {
        privateKey = try Self.resource("synthetic-key.pk8")
        leaf = try Self.resource("synthetic-cert.der")
    }

    func resource(_ name: String) throws -> Data { try Self.resource(name) }

    static func resource(_ name: String) throws -> Data {
        if name.hasSuffix(".p12") {
            let vectorsURL = try XCTUnwrap(Bundle.module.url(
                forResource: "synthetic-pkcs12-vectors", withExtension: "json", subdirectory: "BSTIDN0002"
            ))
            let vectors = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: vectorsURL))
            return try XCTUnwrap(Data(base64Encoded: XCTUnwrap(vectors[name])))
        }
        let url = try XCTUnwrap(Bundle.module.url(
            forResource: URL(fileURLWithPath: name).deletingPathExtension().lastPathComponent,
            withExtension: URL(fileURLWithPath: name).pathExtension,
            subdirectory: "BSTIDN0002"
        ))
        return try Data(contentsOf: url)
    }

    func context(expired: Bool = false) -> P12Context {
        let now = DispatchTime.now().uptimeNanoseconds
        let instant = MonotonicInstant(uptimeNanoseconds: expired ? now &- 1 : now &+ 120_000_000_000)
        let accountID = AccountID(rawValue: UUID(uuidString: "10000000-0000-0000-0000-000000000001")!)
        let scope = try! Scope(
            installationID: InstallationID(rawValue: UUID(uuidString: "10000000-0000-0000-0000-000000000002")!),
            accountID: accountID,
            teamID: AppleTeamID(rawValue: "ABCDE12345")
        )
        return P12Context(
            operation: OperationIdentity(
                operationID: OperationID(rawValue: UUID(uuidString: "10000000-0000-0000-0000-000000000003")!),
                attemptID: AttemptID(rawValue: UUID(uuidString: "10000000-0000-0000-0000-000000000004")!)
            ),
            scope: scope,
            generations: ContextGenerations(account: AccountGeneration(rawValue: 1), team: TeamGeneration(rawValue: 1)),
            deadline: MonotonicDeadline(instant: instant),
            accountID: accountID
        )
    }

    func input(
        container: Data,
        password: Data?,
        context: P12Context,
        cancelAfterRead: Int? = nil
    ) throws -> (ProtectedIdentityInput, P12TestInputAccess) {
        let materialID = UUID()
        let material = SecretInput(
            id: materialID, issuer: .appPresentation, intendedConsumer: .identities,
            purpose: .signingKey, operation: context.operation, scope: context.scope,
            generations: context.generations, deadline: context.deadline
        )
        var values = [materialID: container]
        let passwordInput: SecretInput?
        if let password {
            let passwordID = UUID()
            passwordInput = SecretInput(
                id: passwordID, issuer: .appPresentation, intendedConsumer: .identities,
                purpose: .identityImportPassword, operation: context.operation, scope: context.scope,
                generations: context.generations, deadline: context.deadline
            )
            values[passwordID] = password
        } else {
            passwordInput = nil
        }
        let input = try ProtectedIdentityInput(
            operation: context.operation, scope: context.scope, generations: context.generations,
            material: material, password: passwordInput, format: .pkcs12,
            maximumByteCount: ProtectedIdentityInput.maximumInputBytes, deadline: context.deadline
        )
        return (input, P12TestInputAccess(values: values, cancelAfterRead: cancelAfterRead))
    }
}

private struct P12Context {
    let operation: OperationIdentity
    let scope: Scope
    let generations: ContextGenerations
    let deadline: MonotonicDeadline
    let accountID: AccountID
}

private struct P12TestClock: MonotonicClock {
    func now() -> MonotonicInstant {
        MonotonicInstant(uptimeNanoseconds: DispatchTime.now().uptimeNanoseconds)
    }
}

private final class P12ShiftClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var offset: UInt64 = 0
    func now() -> MonotonicInstant {
        MonotonicInstant(uptimeNanoseconds: DispatchTime.now().uptimeNanoseconds + lock.withLock { offset })
    }
    func advance(_ amount: UInt64) { lock.withLock { offset += amount } }
}

private actor P12DecisionPort: DecisionPort {
    enum Mode: Sendable { case approve, reject, mismatch, cancel }
    let mode: Mode
    private(set) var count = 0
    private(set) var risks: Set<IdentityImportRisk>?

    init(_ mode: Mode) { self.mode = mode }

    func request(_ request: DecisionRequest, interaction: InteractionPolicy) async throws -> DecisionAnswer {
        count += 1
        return answer(request)
    }

    func request(_ prompt: IdentityImportRiskPrompt, interaction: InteractionPolicy) async throws -> DecisionAnswer {
        count += 1
        risks = prompt.risks
        return answer(prompt.request)
    }

    private func answer(_ request: DecisionRequest) -> DecisionAnswer {
        if mode == .cancel { withUnsafeCurrentTask { $0?.cancel() } }
        return DecisionAnswer(requestID: mode == .mismatch ? DecisionID(UUID()) : request.id,
            operationID: request.operationID, attemptID: request.attemptID, generations: request.generations,
            choice: mode == .reject ? .reject : .approve)
    }
}

private final class P12TestInputAccess: VaultSecretInputAccess, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [UUID: Data]
    private let cancelAfterRead: Int?
    private var reads = 0
    var readCount: Int { lock.withLock { reads } }

    init(values: [UUID: Data], cancelAfterRead: Int? = nil) {
        self.values = values
        self.cancelAfterRead = cancelAfterRead
    }

    func withSecretInput(
        _ input: SecretInput,
        authorization: VaultScope,
        at now: MonotonicInstant,
        using body: (UnsafeRawBufferPointer, VaultInputBinding) throws -> Void
    ) throws {
        guard authorization.owner == .identities,
              authorization.operation == input.operation,
              authorization.scope == input.scope,
              authorization.generations == input.generations,
              authorization.allowedActions.contains(.store),
              authorization.allowedPurposes.contains(input.purpose) else {
            throw Failure(classification: FailureClassification(domain: .security, code: .invalidInput,
                        phase: .validating, retry: .never, effectCertainty: .unavailable,
                        recoveryAction: .none), operationID: input.operation.operationID,
                        attemptID: input.operation.attemptID, scope: input.scope)
        }
        try input.validate(
            issuer: .appPresentation, consumer: .identities, purpose: input.purpose,
            operation: input.operation, scope: input.scope, generations: input.generations, at: now
        )
        guard var claimed = lock.withLock({ values.removeValue(forKey: input.id) }) else {
            throw Failure(classification: FailureClassification(domain: .security, code: .invalidInput,
                        phase: .validating, retry: .never, effectCertainty: .unavailable,
                        recoveryAction: .none), operationID: input.operation.operationID,
                        attemptID: input.operation.attemptID, scope: input.scope)
        }
        defer { if !claimed.isEmpty { claimed.resetBytes(in: 0..<claimed.count) } }
        try claimed.withUnsafeBytes { bytes in
            try body(bytes, VaultInputBinding(issuer: .appPresentation))
        }
        let shouldCancel = lock.withLock {
            reads += 1
            return reads == cancelAfterRead
        }
        if shouldCancel { withUnsafeCurrentTask { $0?.cancel() } }
    }
}

private final class P12NativeFenceProbe: @unchecked Sendable {
    private let lock = NSLock()
    private let stopAt: Int?
    private let reason: Int32
    private var checks = 0
    var count: Int { lock.withLock { checks } }

    init(stopAt: Int? = nil, reason: Int32 = 0) {
        self.stopAt = stopAt
        self.reason = reason
    }

    func check() -> Int32 {
        lock.withLock {
            checks += 1
            return checks == stopAt ? reason : 0
        }
    }
}

private func p12TestNativeCheck(_ context: UnsafeMutableRawPointer?) -> Int32 {
    guard let context else { return 3 }
    return Unmanaged<P12NativeFenceProbe>.fromOpaque(context).takeUnretainedValue().check()
}

private struct P12TestItem {
    let metadata: Data
    let secret: Data
    let attributes: ScopedVaultKeychainAttributes
}

private final class P12TestKeychain: ScopedVaultKeychainClient, @unchecked Sendable {
    private let cancelAfterAdd: Int?
    private let failReadbackAfterAdd: Int?
    var afterAdd: (@Sendable (Int) -> Void)?
    init(cancelAfterAdd: Int? = nil, failReadbackAfterAdd: Int? = nil) {
        self.cancelAfterAdd = cancelAfterAdd
        self.failReadbackAfterAdd = failReadbackAfterAdd
    }
    let policy = ScopedVaultKeychainPolicy(serviceIdentifier: "com.example.bystore.idn0002")
    private let lock = NSLock()
    private var items: [String: P12TestItem] = [:]
    private var revision: UInt64 = 1
    private var nextSecretCopyFailure: (@Sendable () -> Void)?

    func failNextSecretCopy(_ action: @escaping @Sendable () -> Void) {
        lock.withLock { nextSecretCopyFailure = action }
    }

    var count: Int { lock.withLock { items.count } }
    private var signingKeyOverride: Data?
    func replaceSigningKeyForTest(_ data: Data) { lock.withLock { signingKeyOverride = data } }
    var protectionEpoch: UInt64 { lock.withLock { revision } }

    func add(account: String, metadata: Data, secret: UnsafeRawBufferPointer) -> ScopedVaultKeychainAddResult {
        lock.withLock {
            guard items[account] == nil, let base = secret.baseAddress else { return .status(errSecParam) }
            let attributes = ScopedVaultKeychainAttributes(
                itemClass: kSecClassGenericPassword as String,
                serviceIdentifier: policy.serviceIdentifier,
                account: account,
                accessibility: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String,
                synchronizable: false,
                accessGroup: nil
            )
            items[account] = P12TestItem(metadata: metadata,
                                         secret: Data(bytes: base, count: secret.count),
                                         attributes: attributes)
            revision &+= 1
            if items.count == cancelAfterAdd { withUnsafeCurrentTask { $0?.cancel() } }
            afterAdd?(items.count)
            return .status(errSecSuccess)
        }
    }

    func copy(account: String, includeSecret: Bool) -> ScopedVaultKeychainResult {
        lock.withLock {
            if includeSecret, let action = nextSecretCopyFailure {
                nextSecretCopyFailure = nil
                action()
                return .failure(errSecDecode)
            }
            if includeSecret, items.count == failReadbackAfterAdd { return .failure(errSecNotAvailable) }
            guard let item = items[account] else { return .failure(errSecItemNotFound) }
            return .success(ScopedVaultKeychainRecord(
                metadata: item.metadata,
                secret: includeSecret ? ((String(decoding: item.metadata, as: UTF8.self).contains("\"signingKey\"")
                    ? signingKeyOverride : nil) ?? item.secret) : nil,
                attributes: item.attributes
            ))
        }
    }

    func delete(account: String) -> OSStatus {
        lock.withLock {
            guard items.removeValue(forKey: account) != nil else { return errSecItemNotFound }
            revision &+= 1
            return errSecSuccess
        }
    }

    func inventoryMetadata(afterAccount: String?, limit: Int) -> ScopedVaultKeychainInventoryResult {
        lock.withLock {
            guard (1...128).contains(limit) else { return .failure(errSecParam) }
            let all = items.values.sorted { $0.attributes.account < $1.attributes.account }
            let remaining = all.filter { item in afterAccount.map { item.attributes.account > $0 } ?? true }
            let page = Array(remaining.prefix(limit)).map {
                ScopedVaultKeychainInventoryItem(metadata: $0.metadata, attributes: $0.attributes)
            }
            return .page(items: page, revision: revision,
                         nextAccount: remaining.count > page.count ? page.last?.attributes.account : nil)
        }
    }
}

private func assertCanonicalExportProfile(_ container: Data, file: StaticString = #filePath, line: UInt = #line) throws {
    let pfx = try DERTestReader.root(container)
    let pfxFields = try DERTestReader.children(pfx)
    XCTAssertEqual(pfx.tag, 0x30, file: file, line: line)
    XCTAssertEqual(pfxFields.count, 3, file: file, line: line)
    XCTAssertEqual(try DERTestReader.integer(pfxFields[0]), 3, file: file, line: line)

    let mac = try DERTestReader.children(pfxFields[2])
    let digestInfo = try DERTestReader.children(mac[0])
    let digestAlgorithm = try DERTestReader.children(digestInfo[0])
    XCTAssertEqual(try DERTestReader.oid(digestAlgorithm[0]), "2.16.840.1.101.3.4.2.1", file: file, line: line)
    XCTAssertEqual(mac[1].content.count, 16, file: file, line: line)
    XCTAssertEqual(try DERTestReader.integer(mac[2]), 600_000, file: file, line: line)

    let authSafeInfo = try DERTestReader.children(pfxFields[1])
    XCTAssertEqual(try DERTestReader.oid(authSafeInfo[0]), "1.2.840.113549.1.7.1", file: file, line: line)
    let authSafeOctets = try DERTestReader.singleChild(authSafeInfo[1], expectedTag: 0x04)
    let authenticatedSafe = try DERTestReader.root(authSafeOctets.content)
    let safeInfo = try DERTestReader.children(authenticatedSafe).first.unwrap()
    let safeInfoFields = try DERTestReader.children(safeInfo)
    let safeContentOctets = try DERTestReader.singleChild(safeInfoFields[1], expectedTag: 0x04)
    let safeContents = try DERTestReader.root(safeContentOctets.content)
    let bags = try DERTestReader.children(safeContents)
    let keyBag = try XCTUnwrap(bags.first { bag in
        guard let bagFields = try? DERTestReader.children(bag), let identifier = bagFields.first else { return false }
        return (try? DERTestReader.oid(identifier)) == "1.2.840.113549.1.12.10.1.2"
    })
    let keyBagFields = try DERTestReader.children(keyBag)
    let encryptedKeyInfo = try DERTestReader.singleChild(keyBagFields[1], expectedTag: 0x30)
    let encryptedFields = try DERTestReader.children(encryptedKeyInfo)
    let encryptionAlgorithm = try DERTestReader.children(encryptedFields[0])
    XCTAssertEqual(try DERTestReader.oid(encryptionAlgorithm[0]), "1.2.840.113549.1.5.13", file: file, line: line)
    let pbes2 = try DERTestReader.children(encryptionAlgorithm[1])
    let kdf = try DERTestReader.children(pbes2[0])
    XCTAssertEqual(try DERTestReader.oid(kdf[0]), "1.2.840.113549.1.5.12", file: file, line: line)
    let pbkdf2 = try DERTestReader.children(kdf[1])
    XCTAssertEqual(pbkdf2[0].content.count, 16, file: file, line: line)
    XCTAssertEqual(try DERTestReader.integer(pbkdf2[1]), 600_000, file: file, line: line)
    let prf = try DERTestReader.children(pbkdf2[pbkdf2.count - 1])
    XCTAssertEqual(try DERTestReader.oid(prf[0]), "1.2.840.113549.2.9", file: file, line: line)
    let cipher = try DERTestReader.children(pbes2[1])
    XCTAssertEqual(try DERTestReader.oid(cipher[0]), "2.16.840.1.101.3.4.1.42", file: file, line: line)
    XCTAssertEqual(cipher[1].content.count, 16, file: file, line: line)
}

private func corruptRSAComponent(_ pkcs8: Data, index: Int) throws -> Data {
    let outer = try DERTestReader.children(DERTestReader.root(pkcs8))
    guard outer.count >= 3, outer[2].tag == 0x04 else { throw DERTestError.invalid }
    let rsa = try DERTestReader.children(DERTestReader.root(outer[2].content))
    guard rsa.count == 9, rsa[index].tag == 0x02, !rsa[index].content.isEmpty else { throw DERTestError.invalid }
    var rsaContent = Data()
    for (offset, field) in rsa.enumerated() {
        if offset == index {
            var value = field.content
            value[value.count - 1] ^= 0x02
            rsaContent.append(testDER(tag: field.tag, content: value))
        } else {
            rsaContent.append(field.encoded)
        }
    }
    var content = Data()
    for (offset, field) in outer.enumerated() {
        content.append(offset == 2 ? testDER(tag: 0x04, content: testDER(tag: 0x30, content: rsaContent)) : field.encoded)
    }
    return testDER(tag: 0x30, content: content)
}

private func testDER(tag: UInt8, content: Data) -> Data {
    var result = Data([tag])
    appendDERLength(content.count, to: &result)
    result.append(content)
    return result
}

private func modifyingAuthenticatedSafe(_ pfx: Data, transform: (DERTestNode) throws -> Data) throws -> Data {
    let fields = try DERTestReader.children(DERTestReader.root(pfx))
    guard fields.count == 2 || fields.count == 3 else { throw DERTestError.invalid }
    let contentInfo = try DERTestReader.children(fields[1])
    guard contentInfo.count == 2 else { throw DERTestError.invalid }
    let octets = try DERTestReader.singleChild(contentInfo[1], expectedTag: 0x04)
    let safe = try DERTestReader.children(DERTestReader.root(octets.content))
    var changed = Data()
    for info in safe { changed.append(try transform(info)) }
    let encodedSafe = testDER(tag: 0x30, content: changed)
    var info = contentInfo[0].encoded
    info.append(testDER(tag: 0xa0, content: testDER(tag: 0x04, content: encodedSafe)))
    var body = fields[0].encoded
    body.append(testDER(tag: 0x30, content: info))
    // Omit MacData only in this synthetic malformed legacy fixture.
    return testDER(tag: 0x30, content: body)
}

private struct DERTestNode {
    let tag: UInt8
    let content: Data
    let encoded: Data
}

private enum DERTestReader {
    static func root(_ data: Data) throws -> DERTestNode {
        let (node, end) = try read(data, at: 0)
        guard end == data.count else { throw DERTestError.invalid }
        return node
    }

    static func children(_ parent: DERTestNode) throws -> [DERTestNode] {
        var result: [DERTestNode] = []
        var cursor = 0
        while cursor < parent.content.count {
            let (node, end) = try read(parent.content, at: cursor)
            result.append(node)
            cursor = end
        }
        guard cursor == parent.content.count else { throw DERTestError.invalid }
        return result
    }

    static func singleChild(_ parent: DERTestNode, expectedTag: UInt8) throws -> DERTestNode {
        let children = try children(parent)
        guard children.count == 1, children[0].tag == expectedTag else { throw DERTestError.invalid }
        return children[0]
    }

    static func integer(_ node: DERTestNode) throws -> UInt64 {
        guard node.tag == 0x02, !node.content.isEmpty, node.content.count <= 8,
              node.content[0] & 0x80 == 0 else { throw DERTestError.invalid }
        return node.content.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
    }

    static func oid(_ node: DERTestNode) throws -> String {
        guard node.tag == 0x06, let first = node.content.first else { throw DERTestError.invalid }
        var arcs = [UInt64(min(UInt64(first / 40), 2)), UInt64(first) - min(UInt64(first / 40), 2) * 40]
        var value: UInt64 = 0
        var continuing = false
        for byte in node.content.dropFirst() {
            guard value <= (UInt64.max >> 7) else { throw DERTestError.invalid }
            value = (value << 7) | UInt64(byte & 0x7f)
            continuing = byte & 0x80 != 0
            if !continuing { arcs.append(value); value = 0 }
        }
        guard !continuing else { throw DERTestError.invalid }
        return arcs.map(String.init).joined(separator: ".")
    }

    private static func read(_ data: Data, at offset: Int) throws -> (DERTestNode, Int) {
        guard offset >= 0, offset + 2 <= data.count else { throw DERTestError.invalid }
        let tag = data[offset]
        guard tag & 0x1f != 0x1f else { throw DERTestError.invalid }
        let firstLength = data[offset + 1]
        var contentStart = offset + 2
        var length = 0
        if firstLength & 0x80 == 0 {
            length = Int(firstLength)
        } else {
            let count = Int(firstLength & 0x7f)
            guard (1...4).contains(count), contentStart + count <= data.count,
                  data[contentStart] != 0 else { throw DERTestError.invalid }
            for byte in data[contentStart..<(contentStart + count)] {
                length = (length << 8) | Int(byte)
            }
            guard length >= 128 else { throw DERTestError.invalid }
            contentStart += count
        }
        guard length >= 0, contentStart <= data.count, length <= data.count - contentStart else {
            throw DERTestError.invalid
        }
        let end = contentStart + length
        return (DERTestNode(tag: tag, content: data.subdata(in: contentStart..<end),
                            encoded: data.subdata(in: offset..<end)), end)
    }
}

private enum DERTestError: Error { case invalid }

private extension Optional where Wrapped == DERTestNode {
    func unwrap() throws -> Wrapped {
        guard let self else { throw DERTestError.invalid }
        return self
    }
}

private func profileKeyEncryption(_ container: Data) throws -> (Data, Data) {
    let pfx = try DERTestReader.children(DERTestReader.root(container))
    let auth = try DERTestReader.children(pfx[1])
    let authBytes = try DERTestReader.singleChild(auth[1], expectedTag: 0x04)
    let safes = try DERTestReader.children(DERTestReader.root(authBytes.content))
    let safe = try DERTestReader.children(safes[0])
    let safeBytes = try DERTestReader.singleChild(safe[1], expectedTag: 0x04)
    let bags = try DERTestReader.children(DERTestReader.root(safeBytes.content))
    let bag = try DERTestReader.children(bags[0])
    let encrypted = try DERTestReader.singleChild(bag[1], expectedTag: 0x30)
    let fields = try DERTestReader.children(encrypted)
    guard fields.count == 2, fields[1].tag == 0x04 else { throw DERTestError.invalid }
    return (fields[0].encoded, fields[1].content)
}

private func tamperMacDigest(_ container: inout Data) throws {
    let pfx = try DERTestReader.root(container)
    let pfxFields = try DERTestReader.children(pfx)
    guard pfxFields.count == 3 else { throw DERTestError.invalid }
    let macFields = try DERTestReader.children(pfxFields[2])
    let digestInfo = try DERTestReader.children(macFields[0])
    guard digestInfo.count == 2, digestInfo[1].tag == 0x04,
          let range = container.range(of: digestInfo[1].encoded) else { throw DERTestError.invalid }
    let contentOffset = range.lowerBound + digestInfo[1].encoded.count - digestInfo[1].content.count
    guard contentOffset < range.upperBound else { throw DERTestError.invalid }
    container[contentOffset] ^= 0x80
}

private func rewritingDER(_ data: Data, rewriteInteger: (UInt8, Data) -> Data?) throws -> Data {
    var replacements = 0
    return try rebuildRecursively(data, rewriteInteger: rewriteInteger, replacements: &replacements)
}

private func rebuildRecursively(
    _ data: Data,
    rewriteInteger: (UInt8, Data) -> Data?,
    replacements: inout Int
) throws -> Data {
    let root = try DERTestReader.root(data)
    func rebuild(_ node: DERTestNode) throws -> Data {
        var content: Data
        if node.tag & 0x20 != 0 {
            content = Data()
            for child in try DERTestReader.children(node) {
                content.append(try rebuild(child))
            }
        } else if node.tag == 0x04, node.content.first == 0x30,
                  let inner = try? DERTestReader.root(node.content), inner.tag == 0x30 {
            content = try rebuildRecursively(node.content, rewriteInteger: rewriteInteger, replacements: &replacements)
        } else if node.tag == 0x02, let replacement = rewriteInteger(node.tag, node.content) {
            replacements += 1
            content = replacement
        } else {
            content = node.content
        }
        var encoded = Data([node.tag])
        appendDERLength(content.count, to: &encoded)
        encoded.append(content)
        return encoded
    }
    return try rebuild(root)
}

private func appendDERLength(_ length: Int, to data: inout Data) {
    if length < 128 {
        data.append(UInt8(length))
        return
    }
    var bytes: [UInt8] = []
    var value = length
    while value > 0 {
        bytes.insert(UInt8(value & 0xff), at: 0)
        value >>= 8
    }
    data.append(0x80 | UInt8(bytes.count))
    data.append(contentsOf: bytes)
}

/// Real codec, M06, M17 and protected-vault boundaries, using only synthetic credentials.
final class BSTIDN0010InfrastructureTests: XCTestCase {
    func testDuplicatePreservesOriginalIdentityAndDurableRejectedCandidate() async throws {
        let fixture = try P12Fixture(), first = fixture.context(), second = try context(first, operation: 2)
        let owner = try await makeOwner(first)
        let firstCandidate = try await stage(fixture, context: first, owner: owner)
        let id = try await owner.repository.commitPKCS12Candidate(firstCandidate, interaction: .foreground)
        let before = try await owner.repository.read(identityID: id, scope: first.scope, generations: first.generations)
        let original = try XCTUnwrap(before)
        let candidate = try await stage(fixture, context: second, owner: owner)
        await assertRejected(candidate, owner: owner, code: .duplicateIdentity)
        let after = try await owner.repository.read(identityID: id, scope: first.scope, generations: first.generations)
        XCTAssertEqual(after, original)
        try await owner.store.close()
        guard case .ready = try await owner.store.open(owner.schema) else { return XCTFail("Reopen failed") }
        let reopened = try await owner.repository.read(identityID: id, scope: first.scope, generations: first.generations)
        XCTAssertEqual(reopened, original)
        let lifecycle = try await owner.store.readHistorical(owner: .identities, key: .identityLifecycle(second.operation),
            scope: second.scope, generations: second.generations)
        guard case .identityLifecycle(let record) = try XCTUnwrap(lifecycle).valueForCurrentWork() else {
            return XCTFail("Rejected candidate must remain durably owned")
        }
        XCTAssertEqual(record.state, .refused)
        XCTAssertEqual(record.keyReference, candidate.stagedKey)
        XCTAssertEqual(record.importBinding?.certificateReference, candidate.stagedCertificateMaterial)
        let page = try await owner.repository.enumerate(IdentityInventoryRequest(scope: first.scope, generations: first.generations))
        XCTAssertEqual(page.entries.map(\.identityID), [id])
        XCTAssertEqual(owner.keychain.count, 4)
    }

    func testConflictingCertificateForSameValidatedPrivateKeyDoesNotReplaceIdentity() async throws {
        let fixture = try P12Fixture(), first = fixture.context(), second = try context(first, operation: 3)
        let owner = try await makeOwner(first)
        let candidate = try await stage(fixture, context: first, owner: owner)
        let id = try await owner.repository.commitPKCS12Candidate(candidate, interaction: .foreground)
        let before = try await owner.repository.read(identityID: id, scope: first.scope, generations: first.generations)
        let (_, access) = try fixture.input(container: Data(), password: nil, context: second)
        let codec = ProtectedPKCS12Codec(inputAccess: access, identities: owner.repository)
        // The alternate self-signed certificate is signed by the same synthetic PKCS#8 key.
        // Generated with openssl x509 -new -key synthetic-key.pk8 -keyform DER -subj
        // '/CN=byStore synthetic alternate identity' -set_serial 1002 -not_before 20200101000000Z
        // -not_after 20400101000000Z -sha256 -outform DER.
        let container = try codec.encodeEncryptedContainer(privateKeyDER: fixture.privateKey,
            leafCertificateDER: fixture.resource("synthetic-alternate-cert.der"), chainDER: [],
            password: Data("fixture".utf8), deadline: second.deadline, operation: second.operation, scope: second.scope)
        let (input, alternateAccess) = try fixture.input(container: container, password: Data("fixture".utf8), context: second)
        let conflicting = try await ProtectedPKCS12Codec(inputAccess: alternateAccess, identities: owner.repository).importCandidate(input)
        XCTAssertEqual(conflicting.signingKey.publicKeyFingerprint, candidate.signingKey.publicKeyFingerprint)
        XCTAssertNotEqual(conflicting.signingKey.certificateID, candidate.signingKey.certificateID)
        await assertRejected(conflicting, owner: owner, code: .conflictingIdentity)
        let after = try await owner.repository.read(identityID: id, scope: first.scope, generations: first.generations)
        XCTAssertEqual(after, before)
        let page = try await owner.repository.enumerate(IdentityInventoryRequest(scope: first.scope, generations: first.generations))
        XCTAssertEqual(page.entries.map(\.identityID), [id])
    }

    func testConcurrentAdmissionHasOneWinnerAndNeverReplacesIt() async throws {
        let fixture = try P12Fixture(), first = fixture.context(), second = try context(first, operation: 4)
        let decisions = P12AdmissionBarrier()
        let owner = try await makeOwner(first, decisions: decisions)
        let a = try await stage(fixture, context: first, owner: owner)
        let b = try await stage(fixture, context: second, owner: owner)
        async let one = Self.commit(a, owner: owner)
        async let two = Self.commit(b, owner: owner)
        let outcomes = await [one, two]
        let successes = outcomes.compactMap { try? $0.get() }
        XCTAssertEqual(successes.count, 1)
        let failures = outcomes.compactMap { result -> FailureCode? in
            if case .failure(let failure) = result { return failure.code }
            return nil
        }
        XCTAssertEqual(failures.count, 1)
        XCTAssertTrue(failures.allSatisfy { [.duplicateIdentity, .staleGeneration].contains($0) })
        let page = try await owner.repository.enumerate(IdentityInventoryRequest(scope: first.scope, generations: first.generations))
        XCTAssertEqual(page.entries.map(\.identityID), successes)
    }

    func testScopeIsolationAndHistoricalGenerationRemainProtected() async throws {
        let fixture = try P12Fixture(), first = fixture.context()
        let owner = try await makeOwner(first)
        let a = try await stage(fixture, context: first, owner: owner)
        let id = try await owner.repository.commitPKCS12Candidate(a, interaction: .foreground)
        let otherTeam = try context(first, operation: 5, team: "ABCDE12346")
        let b = try await stage(fixture, context: otherTeam, owner: owner)
        let otherID = try await owner.repository.commitPKCS12Candidate(b, interaction: .foreground)
        XCTAssertNotEqual(id, otherID)
        let nextGeneration = try context(first, operation: 6, generation: 2)
        let c = try await stage(fixture, context: nextGeneration, owner: owner)
        await assertRejected(c, owner: owner, code: .duplicateIdentity)
        let original = try await owner.repository.read(identityID: id, scope: first.scope, generations: first.generations)
        let isolated = try await owner.repository.read(identityID: otherID, scope: otherTeam.scope, generations: otherTeam.generations)
        XCTAssertEqual(original?.report.signingKey, a.signingKey)
        XCTAssertEqual(isolated?.report.signingKey, b.signingKey)
    }

    func testLegacyCertificateWithoutProtectedKeyIsAConflict() async throws {
        let fixture = try P12Fixture(), first = fixture.context()
        let owner = try await makeOwner(first)
        let candidate = try await stage(fixture, context: first, owner: owner)
        let team = AccountTeamKey(accountID: try XCTUnwrap(first.scope.accountID), appleTeamID: try XCTUnwrap(first.scope.teamID))
        let cert = try CertificateMetadata(certificateID: candidate.signingKey.certificateID,
            publicKeyFingerprint: candidate.signingKey.publicKeyFingerprint, subject: nil, issuer: nil,
            teamClaim: nil, remoteCertificateID: nil, validity: candidate.validity, issuerTrust: .unknown,
            revocation: CertificateRevocationEvidence(status: .unknown, evidenceLevel: nil, observedAt: nil))
        let legacyID = IdentityID(UUID(uuidString: "80000000-0000-0000-0000-000000000001")!)
        let report = try IdentityReport(identityID: legacyID, signingKey: candidate.signingKey, keyOwner: .team(team),
            scope: first.scope, generations: first.generations, revision: IdentityRevision(rawValue: 1),
            lifecycleStatus: .revoked, keyAvailability: .missing, keyCorrespondence: .unknown,
            certificate: cert, profileMembership: IdentityProfileMembership(status: .unknown, profileIDs: []),
            observedAt: Date(timeIntervalSince1970: 1))
        let revision = try await owner.store.revision(for: first.scope, generations: first.generations)
        let plan = try OwnerMutationPlan(id: UUID(), owner: .identities, operation: first.operation, scope: first.scope,
            generations: first.generations, deadline: first.deadline, mutations: [.upsert(.identity(report))])
        _ = try await owner.store.commit(.ownerChanges(plan), expectedRevision: revision)
        let before = try await owner.repository.read(identityID: legacyID, scope: first.scope, generations: first.generations)
        await assertRejected(candidate, owner: owner, code: .conflictingIdentity)
        let after = try await owner.repository.read(identityID: legacyID, scope: first.scope, generations: first.generations)
        XCTAssertEqual(after, before)
        XCTAssertEqual(after?.report.lifecycleStatus, .unknown)
        XCTAssertEqual(after?.keyBindingState, .legacyReferenceUnavailable)
        let raw = try await owner.store.readHistorical(owner: .identities, key: .identity(legacyID),
            scope: first.scope, generations: first.generations)
        guard case .identity(let persisted) = try XCTUnwrap(raw).valueForCurrentWork() else {
            return XCTFail("Expected unchanged legacy metadata")
        }
        XCTAssertEqual(persisted, report)
        XCTAssertEqual(persisted.lifecycleStatus, .revoked)
    }

    private struct Owner: Sendable {
        let repository: IdentitiesRepository
        let store: PrivateStore
        let schema: StoreSchema
        let keychain: P12TestKeychain
        let vault: ScopedVault
    }

    private func makeOwner(_ context: P12Context, decisions: any DecisionPort = P12DecisionPort(.approve)) async throws -> Owner {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BSTIDN0010-\(UUID().uuidString)")
        let schema = try StoreSchema(id: StoreSchemaID(rawValue: UUID()), version: PrivateStore.configurationWriterSchemaVersion,
                                     minimumReadableVersion: 1)
        let store = PrivateStore(rootURL: root, installationID: context.scope.installationID,
                                 clock: P12TestClock(), writerAuthorized: true)
        addTeardownBlock {
            try? await store.close()
            try? FileManager.default.removeItem(at: root)
        }
        guard case .ready = try await store.open(schema) else { throw CocoaError(.fileReadUnknown) }
        let keychain = P12TestKeychain()
        let vault = try ScopedVault(keychain: keychain, clock: P12TestClock())
        return Owner(repository: IdentitiesRepository(store: store, schema: schema, certificateVault: vault, decisionPort: decisions),
                     store: store, schema: schema, keychain: keychain, vault: vault)
    }

    private func context(_ base: P12Context, operation: Int, team: String = "ABCDE12345", generation: UInt64 = 1) throws -> P12Context {
        let suffix = String(format: "%012d", operation)
        let operationID = try XCTUnwrap(UUID(uuidString: "20000000-0000-0000-0000-" + suffix))
        let attemptID = try XCTUnwrap(UUID(uuidString: "30000000-0000-0000-0000-" + suffix))
        let scope = try Scope(installationID: base.scope.installationID, accountID: base.accountID, teamID: AppleTeamID(rawValue: team))
        return P12Context(operation: OperationIdentity(operationID: OperationID(rawValue: operationID),
            attemptID: AttemptID(rawValue: attemptID)), scope: scope,
            generations: ContextGenerations(account: AccountGeneration(rawValue: generation), team: TeamGeneration(rawValue: generation)),
            deadline: base.deadline, accountID: base.accountID)
    }

    private func stage(_ fixture: P12Fixture, context: P12Context, owner: Owner) async throws -> IdentityCandidate {
        let (input, access) = try fixture.input(container: fixture.resource("aes-256.p12"),
            password: Data("fixture".utf8), context: context)
        return try await ProtectedPKCS12Codec(inputAccess: access, identities: owner.repository).importCandidate(input)
    }

    private func assertRejected(_ candidate: IdentityCandidate, owner: Owner, code: FailureCode) async {
        do {
            _ = try await owner.repository.commitPKCS12Candidate(candidate, interaction: .foreground)
            XCTFail("Expected typed rejection")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, code)
            XCTAssertFalse(String(reflecting: failure).contains(candidate.id.uuidString))
        } catch { XCTFail("Expected Failure, got \(type(of: error))") }
    }

    private static func commit(_ candidate: IdentityCandidate, owner: Owner) async -> Result<IdentityID, Failure> {
        do { return .success(try await owner.repository.commitPKCS12Candidate(candidate, interaction: .foreground)) }
        catch let failure as Failure { return .failure(failure) }
        catch {
            return .failure(Failure(classification: FailureClassification(domain: .system, code: .backendFailure,
                phase: .committing, retry: .never, effectCertainty: .unavailable, recoveryAction: .none)))
        }
    }
}

/// Both independently staged imports reach the consent boundary before either is admitted.
private actor P12AdmissionBarrier: DecisionPort {
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var arrivals = 0

    func request(_ request: DecisionRequest, interaction: InteractionPolicy) async throws -> DecisionAnswer {
        arrivals += 1
        if arrivals == 2 {
            let continuations = waiting
            waiting.removeAll()
            for continuation in continuations { continuation.resume() }
        } else {
            await withCheckedContinuation { waiting.append($0) }
        }
        return DecisionAnswer(requestID: request.id, operationID: request.operationID, attemptID: request.attemptID,
                              generations: request.generations, choice: .approve)
    }

    func request(_ prompt: IdentityImportRiskPrompt, interaction: InteractionPolicy) async throws -> DecisionAnswer {
        try await request(prompt.request, interaction: interaction)
    }
}

// Exercises the real M06/M17 export path using the existing synthetic PKCS#12 fixtures.
final class BSTIDN0011InfrastructureTests: XCTestCase {
    private struct Owner: Sendable {
        let repository: IdentitiesRepository
        let store: PrivateStore
        let schema: StoreSchema
        let recipient: IDN11Recipient
        let decisions: IDN11Decisions
        let request: IdentityProtectedDestinationRequest
        let protection: ExportProtection
        let root: URL
        let leaseProbe: IDN11LeaseProbe
        let ownerScope: AccountTeamScope
        let accounts: IDN11Accounts
        let keychain: P12TestKeychain
    }

    private func makeOwner(
        delivery: IDN11Recipient.Mode = .confirmed, decision: IDN11Decisions.Mode = .approve,
        fault: ProtectedFileFaultPoint? = nil, disconnectedLease: Bool = false, changeRecipientAtReadback: Bool = false,
        revokeAtReadback: Bool = false, initialPolicy: IdentityKeyExportability? = .exportable,
        policyDecision: IDN11Decisions.Mode = .approve, lifecycle: IdentityLifecycleStatus = .retainedLocalOnly,
        password: Data = Data("synthetic-export-password".utf8),
        purpose: IdentityProtectedTransferPurpose = .portableExport
    ) async throws -> Owner {
        let fixture = try P12Fixture(), context = fixture.context()
        // The protected-file adapter deliberately rejects symlink components, including
        // macOS's /var alias. Use the OS-resolved temporary directory for this fixture.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BSTIDN0011-" + UUID().uuidString)
        let physicalPath = root.path.hasPrefix("/var/") ? "/private" + root.path : root.path
        let physicalRoot = URL(fileURLWithPath: physicalPath, isDirectory: true)
        let schema = try StoreSchema(id: StoreSchemaID(rawValue: UUID()),
            version: PrivateStore.configurationWriterSchemaVersion, minimumReadableVersion: 1)
        let store = PrivateStore(rootURL: root,
            installationID: context.scope.installationID, clock: P12TestClock(), writerAuthorized: true)
        addTeardownBlock {
            try? await store.close()
            try? FileManager.default.removeItem(at: root)
        }
        let readiness = try await store.open(schema)
        guard case .ready = readiness else {
            XCTFail("Isolated export store did not open: \(readiness)")
            throw CocoaError(.fileReadUnknown)
        }
        let namespace = IDN11Namespace()
        let registry = ProtectedFileExportLeaseRegistry(clock: P12TestClock())
        let leaseProbe = IDN11LeaseProbe(registry: registry)
        let keychain = P12TestKeychain()
        let vault = try ScopedVault(keychain: keychain, clock: P12TestClock(),
            referenceAuthority: namespace, exportLeaseAccess: leaseProbe)
        let decisions = IDN11Decisions(decision, policyMode: policyDecision)
        let ownerScope = try AccountTeamScope(scope: context.scope, generations: ContextGenerations(
            account: context.generations.account, session: SessionGeneration(rawValue: 1), team: context.generations.team))
        let accounts = IDN11Accounts(scope: ownerScope)
        let (input, access) = try fixture.input(container: fixture.resource("aes-256.p12"),
            password: Data("fixture".utf8), context: context)
        let importer = IdentitiesRepository(store: store, schema: schema, certificateVault: vault, decisionPort: decisions)
        let candidate = try await ProtectedPKCS12Codec(inputAccess: access, identities: importer).importCandidate(input)
        namespace.bind(candidate.stagedKey, to: candidate.signingKey.publicKeyFingerprint)
        let identityID = try await importer.commitPKCS12Candidate(candidate, interaction: .foreground)
        let revision = try await store.revision(for: context.scope, generations: context.generations)
        var initialReference = try IdentityReference(identityID: identityID, scope: context.scope, generations: context.generations,
            inventoryRevision: IdentityInventoryRevision(rawValue: revision.value + 1),
            identityRevision: IdentityRevision(rawValue: 1))
        if lifecycle != .retainedLocalOnly {
            // Seed a synthetic lifecycle state through the existing internal owner lane.
            let raw = try await store.read(owner: .identities, key: .identity(identityID), scope: context.scope, generations: context.generations)
            guard case .identityKeyBinding(let prior)? = raw else { throw CocoaError(.fileReadCorruptFile) }
            let r = prior.identity
            let report = try IdentityReport(identityID: r.identityID, signingKey: r.signingKey, keyOwner: r.keyOwner,
                scope: r.scope, generations: r.generations, revision: IdentityRevision(rawValue: r.revision.rawValue + 1),
                lifecycleStatus: lifecycle, keyAvailability: r.keyAvailability, keyCorrespondence: r.keyCorrespondence,
                certificate: r.certificate, profileMembership: r.profileMembership, observedAt: r.observedAt)
            let seeded = try IdentityKeyBindingRecord(identity: report, keyReference: prior.keyReference,
                certificateMaterialReference: prior.certificateMaterialReference)
            let op = OperationIdentity(operationID: OperationID(rawValue: UUID()), attemptID: AttemptID(rawValue: UUID()))
            let plan = try OwnerMutationPlan(id: UUID(), owner: .identities, operation: op, scope: context.scope,
                generations: context.generations, deadline: context.deadline, mutations: [.upsert(.identityKeyBinding(seeded))])
            _ = try await store.commitIdentityCertificateMaterialMutation(plan, expectedRevision: revision)
            let updated = try await store.revision(for: context.scope, generations: context.generations)
            initialReference = try IdentityReference(identityID: identityID, scope: context.scope, generations: context.generations,
                inventoryRevision: IdentityInventoryRevision(rawValue: updated.value + 1), identityRevision: report.revision)
        }
        let operation = OperationIdentity(operationID: OperationID(rawValue: UUID()), attemptID: AttemptID(rawValue: UUID()))
        let recipientID = UUID()
        let recipient = IDN11Recipient(binding: ProtectedIdentityRecipientBinding(rootID: UUID(),
            destination: .shareBridge, recipientID: recipientID, scope: context.scope,
            generations: context.generations, deadline: context.deadline, purpose: purpose), mode: delivery)
        let files = ProtectedFileStore(rootURL: physicalRoot.appendingPathComponent("files"),
            installationID: context.scope.installationID, identityRecipient: recipient,
            exportLeases: disconnectedLease ? ProtectedFileExportLeaseRegistry(clock: P12TestClock()) : registry,
            clock: P12TestClock(), fault: { point in
                if changeRecipientAtReadback, point == .readback { recipient.changeBinding() }
                if revokeAtReadback, point == .readback { leaseProbe.revokeClaim() }
                if delivery == .confirmedThenDamage, point == .identityHandoffReadback { return EIO }
                return point == fault ? EIO : nil
            })
        let secret = SecretInput(id: UUID(), issuer: .appPresentation, intendedConsumer: .identities,
            purpose: .exportPassphrase, operation: operation, scope: context.scope,
            generations: context.generations, deadline: context.deadline)
        let passwordAccess = P12TestInputAccess(values: [secret.id: password])
        let repository = IdentitiesRepository(store: store, schema: schema, certificateVault: vault,
            decisionPort: decisions, exportFiles: files, exportInput: passwordAccess, accounts: accounts)
        let reference: IdentityReference
        if let initialPolicy {
            let change = try IdentityExportabilityChange(identity: initialReference,
                operation: OperationIdentity(operationID: OperationID(rawValue: UUID()), attemptID: AttemptID(rawValue: UUID())),
                state: initialPolicy, ownerScope: ownerScope, deadline: context.deadline)
            reference = try await repository.changeKeyExportability(change, interaction: .foreground)
        } else { reference = initialReference }
        let request = try IdentityProtectedDestinationRequest(identity: reference, operation: operation, purpose: purpose,
            destination: .shareBridge, recipientID: recipientID, deadline: context.deadline)
        let protection = ExportProtection(owner: .identities, purpose: purpose.protectionPurpose, recipientID: recipientID,
            destination: .shareBridge, format: .pkcs12Identity, mode: .encrypted, explicitConsent: true,
            requiresPassphrase: true, passphrase: secret)
        return Owner(repository: repository, store: store, schema: schema, recipient: recipient, decisions: decisions,
            request: request, protection: protection, root: root, leaseProbe: leaseProbe,
            ownerScope: ownerScope, accounts: accounts, keychain: keychain)
    }

    private func approved(_ owner: Owner) async throws -> IdentityProtectedTransferRequest {
        let admission = try await owner.repository.admitProtectedDestination(owner.request)
        return try await owner.repository.authorizeProtectedTransfer(admission, protection: owner.protection, interaction: .foreground)
    }

    private func lifecycle(_ owner: Owner) async throws -> IdentityLifecycleRecord? {
        let request = owner.request
        guard let value = try await owner.store.readHistorical(owner: .identities, key: .identityLifecycle(request.operation),
            scope: request.identity.scope, generations: request.identity.generations) else { return nil }
        guard case .identityLifecycle(let record) = try value.valueForCurrentWork() else { return nil }
        return record
    }

    private func expectFailure(_ code: FailureCode, _ work: () async throws -> Void,
                               file: StaticString = #filePath, line: UInt = #line) async {
        do { try await work(); XCTFail("Expected typed rejection", file: file, line: line) }
        catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
            XCTAssertFalse(String(reflecting: failure).contains("synthetic-export-password"), file: file, line: line)
        } catch { XCTFail("Expected Failure, got \(type(of: error))", file: file, line: line) }
    }

    func testLegacyIdentityCannotAcquireExportabilityFromOperationConsent() async throws {
        let owner = try await makeOwner(initialPolicy: nil)
        let before = try await binding(owner)
        try await owner.store.close()
        guard case .ready = try await owner.store.open(owner.schema) else { return XCTFail("Reopen failed") }
        let reopened = try await binding(owner)
        XCTAssertEqual(reopened, before)
        XCTAssertEqual(reopened.exportability, .unestablished)
        await expectFailure(.userRejected) {
            _ = try await owner.repository.admitProtectedDestination(owner.request)
        }
        XCTAssertEqual(owner.recipient.count, 0)
    }

    private func change(_ owner: Owner, reference: IdentityReference? = nil,
                        state: IdentityKeyExportability) throws -> IdentityExportabilityChange {
        try IdentityExportabilityChange(identity: reference ?? owner.request.identity,
            operation: OperationIdentity(operationID: OperationID(rawValue: UUID()), attemptID: AttemptID(rawValue: UUID())),
            state: state, ownerScope: owner.ownerScope, deadline: owner.request.deadline)
    }

    private func binding(_ owner: Owner) async throws -> IdentityKeyBindingRecord {
        let identity = owner.request.identity
        let record = try await owner.store.read(owner: .identities, key: .identity(identity.identityID),
            scope: identity.scope, generations: identity.generations)
        guard case .identityKeyBinding(let value)? = record else { throw CocoaError(.fileReadCorruptFile) }
        return value
    }

    private func currentReference(_ owner: Owner) async throws -> IdentityReference {
        let value = try await binding(owner), identity = owner.request.identity
        let revision = try await owner.store.revision(for: identity.scope, generations: identity.generations)
        return try IdentityReference(identityID: identity.identityID, scope: identity.scope, generations: identity.generations,
            inventoryRevision: IdentityInventoryRevision(rawValue: revision.value + 1), identityRevision: value.identity.revision)
    }

    func testExportEligibilityRequiresPolicyConsentAndLifecycle() async throws {
        let active = try await makeOwner(lifecycle: .active)
        let approvedRequest = try await approved(active)
        _ = try await active.repository.transferProtectedIdentity(approvedRequest)
        XCTAssertEqual(active.recipient.count, 1)
        let rejectedConsent = try await makeOwner(decision: .reject, lifecycle: .active)
        let admission = try await rejectedConsent.repository.admitProtectedDestination(rejectedConsent.request)
        await expectFailure(.userRejected) {
            _ = try await rejectedConsent.repository.authorizeProtectedTransfer(admission, protection: rejectedConsent.protection, interaction: .foreground)
        }
        XCTAssertEqual(rejectedConsent.recipient.count, 0)
        let revoked = try await makeOwner(lifecycle: .revoked)
        await expectFailure(.userRejected) { _ = try await revoked.repository.admitProtectedDestination(revoked.request) }
        XCTAssertEqual(revoked.recipient.count, 0)
    }

    func testRetirementPreservesUnestablishedAndRestrictivePolicy() async throws {
        for initial in [nil, IdentityKeyExportability.nonExportable] {
            let owner = try await makeOwner(initialPolicy: initial)
            let prior = try await binding(owner), identity = owner.request.identity
            let revision = try await owner.store.revision(for: identity.scope, generations: identity.generations)
            let op = try change(owner, state: .exportable).operation
            let receipt = try await owner.repository.tombstone(identityID: identity.identityID, scope: identity.scope,
                generations: identity.generations, expectedStoreRevision: revision,
                expectedRecordRevision: prior.identity.revision.rawValue, batchID: UUID(), operation: op,
                deadline: owner.request.deadline, observedAt: Date())
            XCTAssertEqual(receipt.certainty, .confirmed)
            try await owner.store.close()
            guard case .ready = try await owner.store.open(owner.schema) else { return XCTFail("Reopen failed") }
            let retired = try await binding(owner)
            XCTAssertEqual(retired.identity.lifecycleStatus, .deleted)
            XCTAssertEqual(retired.exportPolicy, prior.exportPolicy)
            XCTAssertEqual(retired.keyReference, prior.keyReference)
            XCTAssertEqual(retired.certificateMaterialReference, prior.certificateMaterialReference)
        }
    }

    func testPolicyConsentAndVerifiedOwnerAreIndependentOfExportConsent() async throws {
        let denied = try await makeOwner(initialPolicy: nil, policyDecision: .reject)
        let before = try await binding(denied)
        let changeRequest = try change(denied, state: .exportable)
        await expectFailure(.userRejected) { _ = try await denied.repository.changeKeyExportability(changeRequest, interaction: .foreground) }
        let after = try await binding(denied)
        XCTAssertEqual(before, after)
        XCTAssertEqual(after.exportability, .unestablished)
        await expectFailure(.userRejected) { _ = try await denied.repository.admitProtectedDestination(denied.request) }

        let mismatch = try await makeOwner(initialPolicy: nil, policyDecision: .mismatch)
        let mismatchChange = try change(mismatch, state: .nonExportable)
        await expectFailure(.staleGeneration) { _ = try await mismatch.repository.changeKeyExportability(mismatchChange, interaction: .foreground) }
        let mismatchBinding = try await binding(mismatch)
        XCTAssertEqual(mismatchBinding.exportability, .unestablished)

        let unavailable = try await makeOwner(initialPolicy: nil)
        await unavailable.accounts.setAvailable(false)
        do {
            _ = try await unavailable.repository.changeKeyExportability(change(unavailable, state: .exportable), interaction: .foreground)
            XCTFail("An unavailable owner session cannot change policy")
        } catch { }
        let unavailableBinding = try await binding(unavailable)
        XCTAssertEqual(unavailableBinding.exportability, .unestablished)
    }

    func testPolicyTransitionsPersistAndNeverChangeKeyMaterial() async throws {
        let owner = try await makeOwner(initialPolicy: .nonExportable)
        let initial = try await binding(owner)
        XCTAssertEqual(initial.exportability, .nonExportable)
        await expectFailure(.userRejected) { _ = try await owner.repository.admitProtectedDestination(owner.request) }
        let grant = try await owner.repository.changeKeyExportability(change(owner, state: .exportable), interaction: .foreground)
        let granted = try await binding(owner)
        XCTAssertEqual(granted.exportability, .exportable)
        XCTAssertEqual(granted.exportPolicy?.revision, 2)
        XCTAssertEqual(granted.identity.identityID, initial.identity.identityID)
        XCTAssertEqual(granted.keyReference, initial.keyReference)
        XCTAssertEqual(granted.certificateMaterialReference, initial.certificateMaterialReference)
        try await owner.store.close()
        guard case .ready = try await owner.store.open(owner.schema) else { return XCTFail("Reopen failed") }
        let reopened = try await binding(owner)
        XCTAssertEqual(reopened, granted)
        let restricted = try await owner.repository.changeKeyExportability(change(owner, reference: grant, state: .nonExportable), interaction: .foreground)
        let final = try await binding(owner)
        XCTAssertEqual(final.exportability, .nonExportable)
        XCTAssertEqual(final.exportPolicy?.revision, 3)
        XCTAssertEqual(final.keyReference, initial.keyReference)
        XCTAssertEqual(final.certificateMaterialReference, initial.certificateMaterialReference)
        XCTAssertEqual(restricted.identityRevision.rawValue, grant.identityRevision.rawValue + 1)
    }

    func testPresentationKeyCapabilityIsReadOnlyAndIndependentOfOwnerPolicy() async throws {
        let owner = try await makeOwner(initialPolicy: nil)
        let identity = owner.request.identity
        let observation = IdentityCertificateMaterialRequest(identity: identity, operation: owner.request.operation,
            deadline: owner.request.deadline)
        let before = try await binding(owner)
        let display = try await owner.repository.inspect(identity)
        XCTAssertEqual(display.lifecycleStatus, .unknown)
        XCTAssertEqual(display.keyAvailability, .unknown)
        let initial = try await owner.repository.inspectKeyTransfer(observation)
        XCTAssertEqual(initial.identity, identity)
        XCTAssertEqual(initial.localLifecycle, .retainedLocalOnly)
        XCTAssertEqual(initial.policy, .unestablished)
        XCTAssertEqual(initial.keyState, .transferable)

        owner.keychain.replaceSigningKeyForTest(Data("synthetic-nonextractable-handle".utf8))
        let restricted = try await owner.repository.inspectKeyTransfer(observation)
        XCTAssertEqual(restricted.policy, .unestablished)
        XCTAssertEqual(restricted.keyState, .intrinsicallyUnsupported)
        XCTAssertEqual(owner.recipient.count, 0)
        let after = try await binding(owner)
        XCTAssertEqual(after, before)
        XCTAssertFalse(String(reflecting: restricted).contains("synthetic-nonextractable-handle"))
    }

    func testIntrinsicKeyRestrictionCannotBeOverridden() async throws {
        let owner = try await makeOwner(initialPolicy: .nonExportable)
        let before = try await binding(owner)
        // An opaque platform handle is not an extractable PKCS#8 private key.
        owner.keychain.replaceSigningKeyForTest(Data("synthetic-hardware-key-handle".utf8))
        let request = try change(owner, state: .exportable)
        await expectFailure(.userRejected) { _ = try await owner.repository.changeKeyExportability(request, interaction: .foreground) }
        let after = try await binding(owner)
        XCTAssertEqual(after, before)
        XCTAssertEqual(owner.recipient.count, 0)
    }

    func testGenericPersistenceCannotGrantRemoveOrTransferPolicy() async throws {
        let owner = try await makeOwner(initialPolicy: .nonExportable)
        let before = try await binding(owner), ref = owner.request.identity
        let revision = try await owner.store.revision(for: ref.scope, generations: ref.generations)
        let next = try before.identity.revised(to: IdentityRevision(rawValue: before.identity.revision.rawValue + 1))
        let forged = try IdentityKeyExportPolicy(state: .exportable, revision: 2, identity: next, keyReference: before.keyReference)
        let proposed = try IdentityKeyBindingRecord(identity: next, keyReference: before.keyReference,
            certificateMaterialReference: before.certificateMaterialReference, exportPolicy: forged)
        let operation = try change(owner, state: .exportable).operation
        await expectFailure(.userRejected) {
            _ = try await owner.repository.save(proposed, batchID: UUID(), operation: operation,
                expectedStoreRevision: revision, expectedIdentityRevision: before.identity.revision, deadline: owner.request.deadline)
        }
        let plan = try OwnerMutationPlan(id: UUID(), owner: .identities, operation: operation, scope: ref.scope,
            generations: ref.generations, deadline: owner.request.deadline, mutations: [.upsert(.identityKeyBinding(proposed))])
        await expectFailure(.userRejected) { _ = try await owner.store.commit(.ownerChanges(plan), expectedRevision: revision) }
        // Even the certificate-material lane cannot modify policy.
        await expectFailure(.userRejected) { _ = try await owner.store.commitIdentityCertificateMaterialMutation(plan, expectedRevision: revision) }
        let removed = try IdentityKeyBindingRecord(identity: next, keyReference: before.keyReference,
            certificateMaterialReference: before.certificateMaterialReference)
        await expectFailure(.userRejected) {
            _ = try await owner.repository.save(removed, batchID: UUID(), operation: operation,
                expectedStoreRevision: revision, expectedIdentityRevision: before.identity.revision, deadline: owner.request.deadline)
        }
        let otherRef = SecretRef(id: UUID(), owner: .identities, purpose: .signingKey, scope: ref.scope,
            generations: ref.generations, protectionClass: .signingKey)
        XCTAssertThrowsError(try IdentityKeyBindingRecord(identity: next, keyReference: otherRef,
            certificateMaterialReference: before.certificateMaterialReference, exportPolicy: forged))
        let otherScope = try Scope(installationID: InstallationID(rawValue: UUID()),
            accountID: ref.scope.accountID, teamID: ref.scope.teamID)
        let otherReport = try IdentityReport(identityID: next.identityID, signingKey: next.signingKey,
            keyOwner: next.keyOwner, scope: otherScope, generations: next.generations, revision: next.revision,
            lifecycleStatus: next.lifecycleStatus, keyAvailability: next.keyAvailability,
            keyCorrespondence: next.keyCorrespondence, certificate: next.certificate,
            profileMembership: next.profileMembership, observedAt: next.observedAt)
        let otherScopeRef = SecretRef(id: before.keyReference.id, owner: .identities, purpose: .signingKey,
            scope: otherScope, generations: next.generations, protectionClass: .signingKey)
        XCTAssertThrowsError(try IdentityKeyBindingRecord(identity: otherReport, keyReference: otherScopeRef,
            exportPolicy: forged))
        let after = try await binding(owner)
        XCTAssertEqual(after, before)
    }

    func testPolicyChangeInvalidatesConsentAndEveryHandoffFence() async throws {
        do {
            let owner = try await makeOwner()
            let barrier = IDN11Barrier()
            await owner.decisions.pauseExport(at: barrier)
            let admission = try await owner.repository.admitProtectedDestination(owner.request)
            let task = Task { try await owner.repository.authorizeProtectedTransfer(admission, protection: owner.protection, interaction: .foreground) }
            await barrier.waitFor(1)
            _ = try await owner.repository.changeKeyExportability(change(owner, state: .nonExportable), interaction: .foreground)
            await barrier.release()
            do { _ = try await task.value; XCTFail("Stale consent accepted") }
            catch let failure as Failure { XCTAssertEqual(failure.code, .staleGeneration) }
            XCTAssertEqual(owner.recipient.count, 0)
        }
        for point in [IdentitiesRepository.ExportTestPoint.serialized, .leaseBound, .handoffAuthorized] {
            let owner = try await makeOwner()
            let approvedRequest = try await approved(owner)
            let barrier = IDN11Barrier()
            await owner.repository.setExportTestBarrier { observed in
                if observed == point { await barrier.pause() }
            }
            let task = Task { try await owner.repository.transferProtectedIdentity(approvedRequest) }
            await barrier.waitFor(1)
            let current = try await currentReference(owner)
            _ = try await owner.repository.changeKeyExportability(change(owner, reference: current, state: .nonExportable), interaction: .foreground)
            await barrier.release()
            do { _ = try await task.value; XCTFail("Stale policy reached handoff") }
            catch is Failure { }
            XCTAssertEqual(owner.recipient.count, 0)
            let persisted = try await binding(owner)
            XCTAssertEqual(persisted.exportability, .nonExportable)
        }
    }

    func testOwnerAuthorityIsRecheckedAfterPolicyConsent() async throws {
        let owner = try await makeOwner(initialPolicy: nil)
        let before = try await binding(owner)
        let barrier = IDN11Barrier()
        await owner.decisions.pausePolicy(at: barrier)
        let request = try change(owner, state: .exportable)
        let task = Task { try await owner.repository.changeKeyExportability(request, interaction: .foreground) }
        await barrier.waitFor(1)
        await owner.accounts.setAvailable(false)
        await barrier.release()
        do { _ = try await task.value; XCTFail("Revoked owner session granted policy") }
        catch is CocoaError { }
        let after = try await binding(owner)
        XCTAssertEqual(after, before)
        XCTAssertEqual(owner.recipient.count, 0)
    }

    func testUnknownPolicyCommitDoesNotRedispatchOrReplaceMaterial() async throws {
        for fault in [PrivateStoreFault.unknownBeforeSave, .unknownAfterSave] {
            let owner = try await makeOwner(initialPolicy: nil)
            let before = try await binding(owner)
            let request = try change(owner, state: .exportable)
            await owner.store.armFaultForTesting(fault)
            await expectFailure(.unknownOutcome) {
                _ = try await owner.repository.changeKeyExportability(request, interaction: .foreground)
            }
            try await owner.store.close()
            guard case .ready = try await owner.store.open(owner.schema) else { return XCTFail("Reopen failed") }
            let after = try await binding(owner)
            XCTAssertEqual(after.keyReference, before.keyReference)
            XCTAssertEqual(after.certificateMaterialReference, before.certificateMaterialReference)
            XCTAssertEqual(after.identity.identityID, before.identity.identityID)
            XCTAssertEqual(after.exportability, fault == .unknownAfterSave ? .exportable : .unestablished)
            if fault == .unknownAfterSave {
                await expectFailure(.staleGeneration) {
                    _ = try await owner.repository.changeKeyExportability(request, interaction: .foreground)
                }
            }
        }
    }

    func testConcurrentPolicyChangesHaveOneWinner() async throws {
        let owner = try await makeOwner(initialPolicy: nil)
        let barrier = IDN11Barrier()
        await owner.decisions.pausePolicy(at: barrier)
        let first = try change(owner, state: .nonExportable), second = try change(owner, state: .nonExportable)
        let a = Task { try await owner.repository.changeKeyExportability(first, interaction: .foreground) }
        let b = Task { try await owner.repository.changeKeyExportability(second, interaction: .foreground) }
        await barrier.waitFor(2)
        await barrier.release()
        var successes = 0
        for result in [await a.result, await b.result] {
            switch result {
            case .success: successes += 1
            case .failure(let error): XCTAssertTrue(error is Failure)
            }
        }
        XCTAssertEqual(successes, 1)
        let persisted = try await binding(owner)
        XCTAssertEqual(persisted.exportPolicy?.revision, 1)
        XCTAssertEqual(persisted.exportability, .nonExportable)
    }

    func testRealExportIndependentProfileAndSingleUse() async throws {
        let owner = try await makeOwner()
        let before = try await owner.repository.read(identityID: owner.request.identity.identityID,
            scope: owner.request.identity.scope, generations: owner.request.identity.generations)
        let request = try await approved(owner)
        let receipt: IdentityProtectedHandoffReceipt
        do { receipt = try await owner.repository.transferProtectedIdentity(request) }
        catch let failure as Failure {
            XCTFail("Export failed with \(failure.code), backend \(failure.backendCode ?? -1)")
            throw failure
        }
        XCTAssertEqual(receipt.identity, owner.request.identity)
        XCTAssertEqual(receipt.operation, owner.request.operation)
        XCTAssertEqual(owner.recipient.count, 1)
        let output = try XCTUnwrap(owner.recipient.output)
        try assertCanonicalExportProfile(output)
        var imported: CFArray?
        XCTAssertEqual(SecPKCS12Import(output as CFData,
            [kSecImportExportPassphrase as String: "synthetic-export-password"] as CFDictionary, &imported), errSecSuccess)
        XCTAssertEqual(imported.map(CFArrayGetCount), 1)
        var wrong: CFArray?
        XCTAssertNotEqual(SecPKCS12Import(output as CFData,
            [kSecImportExportPassphrase as String: "wrong-password"] as CFDictionary, &wrong), errSecSuccess)
        let record = try await lifecycle(owner)
        XCTAssertEqual(record?.state, .cleaned)
        XCTAssertEqual(record?.leaseID, receipt.exportLeaseID)
        XCTAssertEqual(record?.terminalReceiptID, receipt.id)
        await expectFailure(.userRejected) { _ = try await owner.repository.transferProtectedIdentity(request) }
        XCTAssertEqual(owner.recipient.count, 1)
        let after = try await owner.repository.read(identityID: owner.request.identity.identityID,
            scope: owner.request.identity.scope, generations: owner.request.identity.generations)
        XCTAssertEqual(after?.report, before?.report)
        XCTAssertFalse(String(reflecting: receipt).contains(owner.request.recipientID.uuidString))
    }

    func testConsentAndDestinationFailuresLeaveIdentityAndOutputUntouched() async throws {
        for mode in [IDN11Decisions.Mode.reject, .mismatch, .cancel] {
            let owner = try await makeOwner(decision: mode)
            let admission = try await owner.repository.admitProtectedDestination(owner.request)
            let code: FailureCode = mode == .reject ? .userRejected : (mode == .cancel ? .cancelled : .staleGeneration)
            let task = Task { () -> FailureCode? in
                do {
                    _ = try await owner.repository.authorizeProtectedTransfer(admission, protection: owner.protection, interaction: .foreground)
                    return nil
                } catch let failure as Failure { return failure.code }
                catch { return .backendFailure }
            }
            let actual = await task.value
            XCTAssertEqual(actual, code)
            XCTAssertEqual(owner.recipient.count, 0)
            let record = try await lifecycle(owner)
            XCTAssertNil(record)
        }
        let owner = try await makeOwner()
        let r = owner.request
        let substituted = try IdentityProtectedDestinationRequest(identity: r.identity, operation: r.operation,
            purpose: .portableExport, destination: .documentPicker, recipientID: r.recipientID, deadline: r.deadline)
        await expectFailure(.userRejected) { _ = try await owner.repository.admitProtectedDestination(substituted) }
        let wrongRecipient = try IdentityProtectedDestinationRequest(identity: r.identity, operation: r.operation,
            purpose: .portableExport, destination: r.destination, recipientID: UUID(), deadline: r.deadline)
        await expectFailure(.userRejected) { _ = try await owner.repository.admitProtectedDestination(wrongRecipient) }
        let keyCopy = try IdentityProtectedDestinationRequest(identity: r.identity, operation: r.operation,
            purpose: .protectedKeyCopy, destination: r.destination, recipientID: r.recipientID, deadline: r.deadline)
        await expectFailure(.unavailable) { _ = try await owner.repository.admitProtectedDestination(keyCopy) }
        XCTAssertEqual(owner.recipient.count, 0)
    }

    func testForgedApprovalAndConcurrentConsumptionCannotDuplicateDelivery() async throws {
        let owner = try await makeOwner()
        let admission = try await owner.repository.admitProtectedDestination(owner.request)
        let decision = try DecisionRequest(id: DecisionID(UUID()), operationID: owner.request.operation.operationID,
            attemptID: owner.request.operation.attemptID, generations: owner.request.identity.generations,
            deadline: owner.request.deadline, choices: [.approve, .reject])
        let answer = DecisionAnswer(requestID: decision.id, operationID: decision.operationID,
            attemptID: decision.attemptID, generations: decision.generations, choice: .approve)
        let forged = try IdentityProtectedTransferRequest(approval: IdentityProtectedTransferApproval(
            admission: admission, decisionRequest: decision, answer: answer), protection: owner.protection)
        await expectFailure(.userRejected) { _ = try await owner.repository.transferProtectedIdentity(forged) }
        let approved = try await owner.repository.authorizeProtectedTransfer(admission, protection: owner.protection, interaction: .foreground)
        async let first = Self.transfer(owner.repository, approved)
        async let second = Self.transfer(owner.repository, approved)
        let results = await [first, second]
        XCTAssertEqual(results.filter { if case .success = $0 { return true }; return false }.count, 1)
        XCTAssertEqual(results.filter { if case .failure(let e) = $0 { return e.code == .userRejected }; return false }.count, 1)
        XCTAssertEqual(owner.recipient.count, 1)
    }

    func testUncertainDeliveryAndCleanupFailurePreserveDurableEvidence() async throws {
        for mode in [IDN11Recipient.Mode.partial, .unknown, .throwAfterEntry] {
            let owner = try await makeOwner(delivery: mode)
            let approved = try await approved(owner)
            let code: FailureCode = mode == .partial ? .partialEffect : .unknownOutcome
            await expectFailure(code) { _ = try await owner.repository.transferProtectedIdentity(approved) }
            XCTAssertEqual(owner.recipient.count, 1)
            let record = try await lifecycle(owner)
            XCTAssertEqual(record?.state, mode == .partial ? .outcomePartial : .outcomeUnknown)
            XCTAssertNotNil(record?.protectedFile)
            XCTAssertNotNil(record?.terminalReceiptID)
            await expectFailure(.userRejected) { _ = try await owner.repository.transferProtectedIdentity(approved) }
            XCTAssertEqual(owner.recipient.count, 1)
        }
        let owner = try await makeOwner(fault: .remove)
        let request = try await approved(owner)
        _ = try await owner.repository.transferProtectedIdentity(request)
        let record = try await lifecycle(owner)
        XCTAssertEqual(record?.state, .cleanupPending)
        XCTAssertNotNil(record?.protectedFile)
        XCTAssertEqual(owner.recipient.count, 1)
    }

    func testConfirmedHandoffSurvivesCancellationAndPostReadbackFailure() async throws {
        for mode in [IDN11Recipient.Mode.confirmedThenCancel, .confirmedThenDamage] {
            let owner = try await makeOwner(delivery: mode)
            let request = try await approved(owner)
            let task = Task { try await owner.repository.transferProtectedIdentity(request) }
            let receipt = try await task.value
            XCTAssertEqual(receipt.operation, owner.request.operation)
            XCTAssertEqual(owner.recipient.count, 1)
            XCTAssertNotNil(owner.recipient.output)
            let record = try await lifecycle(owner)
            XCTAssertEqual(record?.terminalReceiptID, receipt.id)
            XCTAssertEqual(record?.state, .cleaned)
        }
    }

    func testDefinitivelyRejectedDeliveryPreservesItsTypedFailureAndCleansOnlyStagedOutput() async throws {
        let owner = try await makeOwner(delivery: .rejected)
        let request = try await approved(owner)
        await expectFailure(.userRejected) { _ = try await owner.repository.transferProtectedIdentity(request) }
        let record = try await lifecycle(owner)
        XCTAssertEqual(record?.state, .cleaned)
        XCTAssertNotNil(record?.terminalReceiptID)
        XCTAssertNil(owner.recipient.output)
        XCTAssertEqual(owner.recipient.count, 1)
        let identity = try await owner.repository.read(identityID: owner.request.identity.identityID,
            scope: owner.request.identity.scope, generations: owner.request.identity.generations)
        XCTAssertNotNil(identity)
        await expectFailure(.userRejected) { _ = try await owner.repository.transferProtectedIdentity(request) }
        XCTAssertEqual(owner.recipient.count, 1)
    }

    func testBadPasswordAndProtectedWriteOrLeaseFailureNeverDeliver() async throws {
        for (password, fault, disconnected): (Data, ProtectedFileFaultPoint?, Bool) in [
            (Data(), nil, false), (Data([0x61, 0]), nil, false), (Data([0xff]), nil, false),
            (Data("synthetic-export-password".utf8), .write, false),
            (Data("synthetic-export-password".utf8), .readback, false),
            (Data("synthetic-export-password".utf8), nil, true)
        ] {
            let owner = try await makeOwner(fault: fault, disconnectedLease: disconnected, password: password)
            let request = try await approved(owner)
            do { _ = try await owner.repository.transferProtectedIdentity(request); XCTFail("Expected failure") }
            catch let failure as Failure {
                XCTAssertFalse(String(reflecting: failure).contains("synthetic-export-password"))
            }
            XCTAssertEqual(owner.recipient.count, 0)
            let record = try await lifecycle(owner)
            XCTAssertNotEqual(record?.state, .terminalConfirmed)
        }
    }

    func testStaleInventoryAndScopeCannotBeAdmitted() async throws {
        let owner = try await makeOwner(), r = owner.request
        let stale = try IdentityReference(identityID: r.identity.identityID, scope: r.identity.scope,
            generations: r.identity.generations, inventoryRevision: IdentityInventoryRevision(rawValue: r.identity.inventoryRevision.rawValue + 1),
            identityRevision: r.identity.identityRevision)
        let request = try IdentityProtectedDestinationRequest(identity: stale, operation: r.operation, purpose: .portableExport,
            destination: r.destination, recipientID: r.recipientID, deadline: r.deadline)
        await expectFailure(.staleGeneration) { _ = try await owner.repository.admitProtectedDestination(request) }
        let wrongGenerations = ContextGenerations(account: AccountGeneration(rawValue: 2), team: TeamGeneration(rawValue: 1))
        let wrong = try IdentityReference(identityID: r.identity.identityID, scope: r.identity.scope,
            generations: wrongGenerations, inventoryRevision: r.identity.inventoryRevision, identityRevision: r.identity.identityRevision)
        let cross = try IdentityProtectedDestinationRequest(identity: wrong, operation: r.operation, purpose: .portableExport,
            destination: r.destination, recipientID: r.recipientID, deadline: r.deadline)
        do { _ = try await owner.repository.admitProtectedDestination(cross); XCTFail("Cross-generation request") }
        catch is Failure {}
        XCTAssertEqual(owner.recipient.count, 0)
    }

    func testRecipientBindingIsRecheckedAfterProtectedReadback() async throws {
        let owner = try await makeOwner(changeRecipientAtReadback: true)
        let request = try await approved(owner)
        await expectFailure(.unknownOutcome) { _ = try await owner.repository.transferProtectedIdentity(request) }
        XCTAssertEqual(owner.recipient.count, 0)
    }

    func testRevokedLeaseCannotDeliverAfterProtectedReadback() async throws {
        let owner = try await makeOwner(revokeAtReadback: true)
        let request = try await approved(owner)
        await expectFailure(.unknownOutcome) { _ = try await owner.repository.transferProtectedIdentity(request) }
        XCTAssertTrue(owner.leaseProbe.didRevoke)
        XCTAssertEqual(owner.recipient.count, 0)
    }

    func testProtectedKeyCopyUsesDistinctConsentAndVerifiedEncryptedProfile() async throws {
        for status in [IdentityLifecycleStatus.active, .retainedLocalOnly] {
            let owner = try await makeOwner(lifecycle: status, purpose: .protectedKeyCopy)
            let before = try await binding(owner)
            let approvedRequest = try await approved(owner)
            let receipt = try await owner.repository.transferProtectedIdentity(approvedRequest)
            XCTAssertEqual(receipt.purpose, .protectedKeyCopy)
            XCTAssertEqual(receipt.identity, owner.request.identity)
            XCTAssertEqual(receipt.operation, owner.request.operation)
            let output = try XCTUnwrap(owner.recipient.output)
            try assertCanonicalExportProfile(output)
            var imported: CFArray?
            XCTAssertEqual(SecPKCS12Import(output as CFData,
                [kSecImportExportPassphrase as String: "synthetic-export-password"] as CFDictionary, &imported), errSecSuccess)
            XCTAssertEqual(imported.map(CFArrayGetCount), 1)
            var wrong: CFArray?
            XCTAssertNotEqual(SecPKCS12Import(output as CFData,
                [kSecImportExportPassphrase as String: "wrong-password"] as CFDictionary, &wrong), errSecSuccess)
            let record = try await lifecycle(owner)
            XCTAssertEqual(record?.kind, .protectedKeyCopy)
            XCTAssertEqual(record?.purpose, IdentityLifecycleKind.protectedKeyCopy.rawValue)
            XCTAssertEqual(record?.state, .cleaned)
            XCTAssertEqual(record?.terminalReceiptID, receipt.id)
            XCTAssertEqual(record?.leaseID, receipt.exportLeaseID)
            let after = try await binding(owner)
            XCTAssertEqual(after, before)
            await expectFailure(.userRejected) { _ = try await owner.repository.transferProtectedIdentity(approvedRequest) }
            XCTAssertEqual(owner.recipient.count, 1)
        }
    }

    func testProtectedKeyCopyRejectsCrossPurposeConsentAndLeases() async throws {
        for purpose in IdentityProtectedTransferPurpose.allCases {
            let owner = try await makeOwner(purpose: purpose)
            let approvedRequest = try await approved(owner)
            let p = owner.protection
            let otherPurpose: IdentityProtectedTransferPurpose = purpose == .portableExport ? .protectedKeyCopy : .portableExport
            let wrong = ExportProtection(owner: p.owner, purpose: otherPurpose.protectionPurpose, recipientID: p.recipientID,
                destination: p.destination, format: p.format, mode: p.mode, explicitConsent: true,
                requiresPassphrase: true, passphrase: p.passphrase)
            XCTAssertThrowsError(try IdentityProtectedTransferRequest(approval: approvedRequest.approval, protection: wrong))
            if purpose == .protectedKeyCopy {
                XCTAssertThrowsError(try IdentityExportConsentPrompt(request: approvedRequest.approval.decisionRequest,
                    admission: approvedRequest.destinationAdmission, protection: p))
            }
            let now = P12TestClock().now()
            let lease = try ExportLease(id: UUID(), stagedOutputID: UUID(), rootID: UUID(),
                handoffID: approvedRequest.destinationAdmission.id, owner: .identities, protection: p,
                operation: owner.request.operation, scope: owner.request.identity.scope,
                generations: owner.request.identity.generations, deadline: owner.request.deadline, issuedAt: now)
            XCTAssertThrowsError(try lease.validate(owner: .identities, protection: wrong,
                handoffID: approvedRequest.destinationAdmission.id, operation: owner.request.operation,
                scope: owner.request.identity.scope, generations: owner.request.identity.generations, at: now))
            XCTAssertEqual(owner.recipient.count, 0)
        }
    }

    func testProtectedKeyCopyRequiresPolicyAndCurrentMaterial() async throws {
        for policy in [nil, IdentityKeyExportability.nonExportable] {
            let owner = try await makeOwner(initialPolicy: policy, purpose: .protectedKeyCopy)
            let before = try await binding(owner)
            await expectFailure(.userRejected) { _ = try await owner.repository.admitProtectedDestination(owner.request) }
            let after = try await binding(owner)
            XCTAssertEqual(before, after)
            XCTAssertEqual(owner.recipient.count, 0)
        }
        let revoked = try await makeOwner(lifecycle: .revoked, purpose: .protectedKeyCopy)
        await expectFailure(.userRejected) { _ = try await revoked.repository.admitProtectedDestination(revoked.request) }
        let opaque = try await makeOwner(purpose: .protectedKeyCopy)
        let approvedRequest = try await approved(opaque)
        opaque.keychain.replaceSigningKeyForTest(Data("synthetic-nonextractable-key-handle".utf8))
        do { _ = try await opaque.repository.transferProtectedIdentity(approvedRequest); XCTFail("Unusable key delivered") }
        catch is Failure { }
        XCTAssertEqual(opaque.recipient.count, 0)
    }

    func testProtectedKeyCopyRejectsStalePolicyAtEverySuspension() async throws {
        do {
            let owner = try await makeOwner(purpose: .protectedKeyCopy)
            let barrier = IDN11Barrier()
            await owner.decisions.pauseExport(at: barrier)
            let admission = try await owner.repository.admitProtectedDestination(owner.request)
            let task = Task { try await owner.repository.authorizeProtectedTransfer(admission, protection: owner.protection, interaction: .foreground) }
            await barrier.waitFor(1)
            _ = try await owner.repository.changeKeyExportability(change(owner, state: .nonExportable), interaction: .foreground)
            await barrier.release()
            do { _ = try await task.value; XCTFail("Stale consent accepted") }
            catch let failure as Failure { XCTAssertEqual(failure.code, .staleGeneration) }
            XCTAssertEqual(owner.recipient.count, 0)
        }
        for point in [IdentitiesRepository.ExportTestPoint.serialized, .leaseBound, .handoffAuthorized] {
            let owner = try await makeOwner(purpose: .protectedKeyCopy)
            let approvedRequest = try await approved(owner)
            let barrier = IDN11Barrier()
            await owner.repository.setExportTestBarrier { observed in
                if observed == point { await barrier.pause() }
            }
            let task = Task { try await owner.repository.transferProtectedIdentity(approvedRequest) }
            await barrier.waitFor(1)
            let current = try await currentReference(owner)
            _ = try await owner.repository.changeKeyExportability(change(owner, reference: current, state: .nonExportable), interaction: .foreground)
            await barrier.release()
            do { _ = try await task.value; XCTFail("Stale policy reached handoff") }
            catch is Failure { }
            XCTAssertEqual(owner.recipient.count, 0)
            let after = try await binding(owner)
            XCTAssertEqual(after.exportability, .nonExportable)
        }
    }

    func testProtectedKeyCopyRechecksIntrinsicKeyBeforeHandoff() async throws {
        let owner = try await makeOwner(purpose: .protectedKeyCopy)
        let request = try await approved(owner)
        let barrier = IDN11Barrier()
        await owner.repository.setExportTestBarrier { point in
            if point == .handoffAuthorized { await barrier.pause() }
        }
        let task = Task { try await owner.repository.transferProtectedIdentity(request) }
        await barrier.waitFor(1)
        owner.keychain.replaceSigningKeyForTest(Data("synthetic-nonextractable-key-handle".utf8))
        await barrier.release()
        do { _ = try await task.value; XCTFail("Changed key must not reach the recipient") }
        catch is Failure { }
        XCTAssertEqual(owner.recipient.count, 0)
    }

    func testProtectedKeyCopyFailuresAndRecoveryDoNotRedispatch() async throws {
        for mode in [IDN11Recipient.Mode.partial, .unknown, .throwAfterEntry] {
            let owner = try await makeOwner(delivery: mode, purpose: .protectedKeyCopy)
            let request = try await approved(owner)
            await expectFailure(mode == .partial ? .partialEffect : .unknownOutcome) {
                _ = try await owner.repository.transferProtectedIdentity(request)
            }
            try await owner.store.close()
            guard case .ready = try await owner.store.open(owner.schema) else { return XCTFail("Reopen failed") }
            let record = try await lifecycle(owner)
            XCTAssertEqual(record?.kind, .protectedKeyCopy)
            XCTAssertEqual(record?.state, mode == .partial ? .outcomePartial : .outcomeUnknown)
            XCTAssertNotNil(record?.protectedFile)
            XCTAssertNotNil(record?.terminalReceiptID)
            await expectFailure(.userRejected) { _ = try await owner.repository.transferProtectedIdentity(request) }
            XCTAssertEqual(owner.recipient.count, 1)
        }
        for fault in [ProtectedFileFaultPoint.write, .readback, .remove] {
            let owner = try await makeOwner(fault: fault, purpose: .protectedKeyCopy)
            let request = try await approved(owner)
            if fault == .remove {
                let receipt = try await owner.repository.transferProtectedIdentity(request)
                XCTAssertEqual(receipt.purpose, .protectedKeyCopy)
                XCTAssertEqual(owner.recipient.count, 1)
            } else {
                do { _ = try await owner.repository.transferProtectedIdentity(request); XCTFail("Fault delivered") }
                catch is Failure { }
                XCTAssertEqual(owner.recipient.count, 0)
            }
        }
    }

    func testProtectedKeyCopyCancellationAndAdmissionIsolation() async throws {
        let cancelled = try await makeOwner(decision: .cancel, purpose: .protectedKeyCopy)
        let admission = try await cancelled.repository.admitProtectedDestination(cancelled.request)
        let task = Task { try await cancelled.repository.authorizeProtectedTransfer(admission,
            protection: cancelled.protection, interaction: .foreground) }
        do { _ = try await task.value; XCTFail("Cancelled consent accepted") }
        catch let failure as Failure { XCTAssertEqual(failure.code, .cancelled) }
        XCTAssertEqual(cancelled.recipient.count, 0)

        let owner = try await makeOwner(purpose: .protectedKeyCopy)
        let r = owner.request
        let wrong = try IdentityProtectedDestinationRequest(identity: r.identity, operation: r.operation,
            purpose: .portableExport, destination: r.destination, recipientID: r.recipientID, deadline: r.deadline)
        await expectFailure(.unavailable) { _ = try await owner.repository.admitProtectedDestination(wrong) }
        let wrongRecipient = try IdentityProtectedDestinationRequest(identity: r.identity, operation: r.operation,
            purpose: .protectedKeyCopy, destination: r.destination, recipientID: UUID(), deadline: r.deadline)
        await expectFailure(.userRejected) { _ = try await owner.repository.admitProtectedDestination(wrongRecipient) }
        let approvedRequest = try await approved(owner)
        async let first = Self.transfer(owner.repository, approvedRequest)
        async let second = Self.transfer(owner.repository, approvedRequest)
        let results = await [first, second]
        XCTAssertEqual(results.filter { if case .success = $0 { return true }; return false }.count, 1)
        XCTAssertEqual(results.filter { if case .failure(let e) = $0 { return e.code == .userRejected }; return false }.count, 1)
        XCTAssertEqual(owner.recipient.count, 1)
    }

    func testProtectedKeyCopyConfirmedHandoffSurvivesCancellation() async throws {
        let owner = try await makeOwner(delivery: .confirmedThenCancel, purpose: .protectedKeyCopy)
        let request = try await approved(owner)
        let task = Task { try await owner.repository.transferProtectedIdentity(request) }
        let receipt = try await task.value
        XCTAssertEqual(receipt.purpose, .protectedKeyCopy)
        let record = try await lifecycle(owner)
        XCTAssertEqual(record?.terminalReceiptID, receipt.id)
        XCTAssertEqual(record?.state, .cleaned)
        XCTAssertEqual(owner.recipient.count, 1)
    }

    private static func transfer(_ repository: IdentitiesRepository, _ request: IdentityProtectedTransferRequest)
        async -> Result<IdentityProtectedHandoffReceipt, Failure> {
        do { return .success(try await repository.transferProtectedIdentity(request)) }
        catch let failure as Failure { return .failure(failure) }
        catch { return .failure(Failure(classification: FailureClassification(domain: .system, code: .backendFailure,
            phase: .committing, retry: .never, effectCertainty: .unavailable, recoveryAction: .none))) }
    }
}

/// Deterministic suspension without timing-dependent sleeps.
private actor IDN11Barrier {
    private var arrivals = 0
    private var released = false
    private var blocked: [CheckedContinuation<Void, Never>] = []
    private var observers: [(Int, CheckedContinuation<Void, Never>)] = []
    func pause() async {
        arrivals += 1
        let ready = observers.filter { $0.0 <= arrivals }
        observers.removeAll { $0.0 <= arrivals }
        for (_, continuation) in ready { continuation.resume() }
        if released { return }
        await withCheckedContinuation { blocked.append($0) }
    }
    func waitFor(_ count: Int) async {
        if arrivals >= count { return }
        await withCheckedContinuation { observers.append((count, $0)) }
    }
    func release() {
        released = true
        let pending = blocked
        blocked.removeAll()
        for continuation in pending { continuation.resume() }
    }
}

/// Synthetic M03 owner adapter. A lease is issued only for its exact verified scope.
private actor IDN11Accounts: AccountsPort {
    let scope: AccountTeamScope
    var available = true
    private let sessionID = SessionID(rawValue: UUID())
    private let credentialID = UUID()
    private let providerID = ProviderID(rawValue: "synthetic-provider")
    init(scope: AccountTeamScope) { self.scope = scope }
    func setAvailable(_ value: Bool) { available = value }
    func lease(_ requested: AccountTeamScope, purpose: ApplePurpose) async throws -> SessionLease {
        guard available, requested == scope, purpose == .signingIdentity,
              let account = scope.generations.account, let session = scope.generations.session else {
            throw CocoaError(.userCancelled)
        }
        let reference = SessionReference(sessionID: sessionID, accountID: scope.accountID,
            accountGeneration: account, sessionGeneration: session,
            providerPolicy: try ProviderPolicyReference(providerID: providerID, revision: ProviderConfigurationRevision(rawValue: 1)))
        let vaultScope = try Scope(installationID: scope.installationID, accountID: scope.accountID)
        let credential = SecretRef(id: credentialID, owner: .accounts, purpose: .accountCredential,
            scope: vaultScope, generations: ContextGenerations(account: account, session: session), protectionClass: .accountCredential)
        let now = MonotonicInstant(uptimeNanoseconds: DispatchTime.now().uptimeNanoseconds)
        let deadline = MonotonicDeadline(instant: try now.advanced(byNanoseconds: 120_000_000_000))
        return try SessionLease(leaseID: UUID(), reference: reference, scope: scope, purpose: purpose,
            credentialReference: credential, deadline: deadline, issuedAt: now)
    }
    func login(_ input: LoginInput, decisions: DecisionPort) async throws -> AccountSnapshot { throw CocoaError(.featureUnsupported) }
    func answerChallenge(_ challenge: ChallengeID, answer: SecretInput) async throws -> AccountChallengeProgress { throw CocoaError(.featureUnsupported) }
    func restore(_ account: AccountID) async throws -> SessionStatus { throw CocoaError(.featureUnsupported) }
    func selectTeam(_ membership: TeamMembershipID, expectedGeneration: UInt64) async throws { throw CocoaError(.featureUnsupported) }
    func invalidate(_ account: AccountID, reason: SessionInvalidation) async {}
    func switchAccount(_ account: AccountID, policy: DrainPolicy) async throws { throw CocoaError(.featureUnsupported) }
    func stageTransfer(_ candidate: AccountTransferCandidate) async throws -> OwnerApprovedAccountBatch { throw CocoaError(.featureUnsupported) }
    func logout(_ request: AccountLogoutRequest, decisions: any DecisionPort) async throws -> LogoutReceipt { throw CocoaError(.featureUnsupported) }
}

private final class IDN11LeaseProbe: VaultExportLeaseAccess, @unchecked Sendable {
    private let registry: ProtectedFileExportLeaseRegistry
    private let lock = NSLock()
    private var claimRecord: (ExportLease, VaultScope)?
    private var revoked = false
    init(registry: ProtectedFileExportLeaseRegistry) { self.registry = registry }
    var didRevoke: Bool { lock.withLock { revoked } }
    func claim(_ lease: ExportLease, authorization: VaultScope, at now: MonotonicInstant) throws {
        try registry.claim(lease, authorization: authorization, at: now)
        lock.withLock { claimRecord = (lease, authorization) }
    }
    func revokeClaim() {
        guard let (lease, authorization) = lock.withLock({ claimRecord }) else { return }
        do {
            try registry.revoke(lease, authorization: authorization, at: P12TestClock().now())
            lock.withLock { revoked = true }
        } catch { }
    }
}

private final class IDN11Namespace: VaultReferenceAuthority, @unchecked Sendable {
    private let lock = NSLock()
    private var references: [SecretRef: PublicKeyFingerprint] = [:]
    func bind(_ reference: SecretRef, to fingerprint: PublicKeyFingerprint) {
        lock.withLock { references[reference] = fingerprint }
    }
    func expectedNamespaceBinding(for authorization: VaultScope, reference: SecretRef) throws -> VaultNamespaceBinding? {
        guard authorization.owner == .identities, reference.scope == authorization.scope,
              reference.generations == authorization.generations else { return nil }
        return lock.withLock { references[reference].map { .signingKeyFingerprint($0) } }
    }
}

private actor IDN11Decisions: DecisionPort {
    enum Mode: Sendable { case approve, reject, mismatch, cancel }
    let mode: Mode
    let policyMode: Mode
    private var exportBarrier: IDN11Barrier?
    private var policyBarrier: IDN11Barrier?
    init(_ mode: Mode, policyMode: Mode = .approve) { self.mode = mode; self.policyMode = policyMode }
    func pauseExport(at barrier: IDN11Barrier) { exportBarrier = barrier }
    func pausePolicy(at barrier: IDN11Barrier) { policyBarrier = barrier }
    func request(_ prompt: IdentityExportabilityConsentPrompt, interaction: InteractionPolicy) async throws -> DecisionAnswer {
        if let policyBarrier { await policyBarrier.pause() }
        return answer(prompt.request, mode: policyMode)
    }
    func request(_ request: DecisionRequest, interaction: InteractionPolicy) async throws -> DecisionAnswer {
        answer(request, mode: .approve)
    }
    func request(_ prompt: IdentityImportRiskPrompt, interaction: InteractionPolicy) async throws -> DecisionAnswer {
        answer(prompt.request, mode: .approve)
    }
    func request(_ prompt: IdentityKeyCopyConsentPrompt, interaction: InteractionPolicy) async throws -> DecisionAnswer {
        XCTAssertEqual(prompt.admission.request.purpose, .protectedKeyCopy)
        XCTAssertEqual(prompt.protection.purpose, .identityKeyCopy)
        XCTAssertEqual(prompt.keyPolicy.identityID, prompt.admission.request.identity.identityID)
        XCTAssertEqual(prompt.keyPolicy.state, .exportable)
        if let exportBarrier { await exportBarrier.pause() }
        return answer(prompt.request, mode: mode)
    }
    func request(_ prompt: IdentityExportConsentPrompt, interaction: InteractionPolicy) async throws -> DecisionAnswer {
        XCTAssertEqual(prompt.admission.request.purpose, .portableExport)
        if let exportBarrier { await exportBarrier.pause() }
        return answer(prompt.request, mode: mode)
    }
    private func answer(_ request: DecisionRequest, mode: Mode) -> DecisionAnswer {
        if mode == .cancel { withUnsafeCurrentTask { $0?.cancel() } }
        return DecisionAnswer(requestID: mode == .mismatch ? DecisionID(UUID()) : request.id,
            operationID: request.operationID, attemptID: request.attemptID, generations: request.generations,
            choice: mode == .reject ? .reject : .approve)
    }
}

private final class IDN11Recipient: ProtectedIdentityRecipient, @unchecked Sendable {
    enum Mode: Sendable { case confirmed, confirmedThenCancel, confirmedThenDamage, rejected, partial, unknown, throwAfterEntry }
    private var currentBinding: ProtectedIdentityRecipientBinding
    private let mode: Mode
    private let lock = NSLock()
    private var deliveries = 0
    private var bytes: Data?
    init(binding: ProtectedIdentityRecipientBinding, mode: Mode) { self.currentBinding = binding; self.mode = mode }
    var binding: ProtectedIdentityRecipientBinding { lock.withLock { currentBinding } }
    func changeBinding() {
        lock.withLock {
            let b = currentBinding
            currentBinding = ProtectedIdentityRecipientBinding(rootID: UUID(), destination: b.destination,
                recipientID: b.recipientID, scope: b.scope, generations: b.generations, deadline: b.deadline, purpose: b.purpose)
        }
    }
    var count: Int { lock.withLock { deliveries } }
    var output: Data? { lock.withLock { bytes } }
    func deliver(_ bytes: UnsafeRawBufferPointer, request: IdentityProtectedDestinationRequest) throws -> ProtectedIdentityDelivery {
        guard request.purpose == binding.purpose, request.recipientID == binding.recipientID,
              request.destination == binding.destination, request.identity.scope == binding.scope,
              request.identity.generations == binding.generations else {
            throw CocoaError(.validationMissingMandatoryProperty)
        }
        lock.withLock {
            deliveries += 1
            if [.confirmed, .confirmedThenCancel, .confirmedThenDamage].contains(mode) { self.bytes = Data(bytes) }
        }
        if mode == .confirmedThenCancel { withUnsafeCurrentTask { $0?.cancel() } }
        let failure = Failure(classification: FailureClassification(domain: .transport, code: mode == .partial ? .partialEffect : .unknownOutcome,
            phase: .transferring, retry: .afterReconciliation, effectCertainty: mode == .partial ? .partial : .unknown,
            recoveryAction: .reconcileEffect))
        switch mode {
        case .confirmed, .confirmedThenCancel, .confirmedThenDamage: return .confirmed
        case .rejected:
            return .rejected(Failure(classification: FailureClassification(domain: .transport, code: .userRejected,
                phase: .transferring, retry: .never, effectCertainty: .unavailable, recoveryAction: .none)))
        case .partial: return .partial(failure)
        case .unknown: return .unknown(failure)
        case .throwAfterEntry: throw failure
        }
    }
}
