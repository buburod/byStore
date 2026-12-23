import ByStoreDomain
@testable import ByStoreInfrastructure
import Foundation
import LocalAuthentication
import Security
import XCTest

final class BSTPST0002Tests: XCTestCase {
    func testLaunchPresenceIsAnAttributesFreeNoninteractiveServiceProbe() async throws {
        let fixture = Fixture()
        let service = fixture.keychain.policy.serviceIdentifier
        let query = ScopedVaultKeychainInventoryQuery.noninteractivePresence(policy: fixture.keychain.policy)
        XCTAssertEqual(query[kSecAttrService as String] as? String, service)
        XCTAssertEqual(query[kSecMatchLimit as String] as? String, kSecMatchLimitOne as String)
        XCTAssertEqual(query[kSecAttrSynchronizable as String] as? Bool, false)
        XCTAssertEqual((query[kSecUseAuthenticationContext as String] as? LAContext)?.interactionNotAllowed, true)
        for key in [kSecReturnAttributes, kSecReturnData, kSecReturnRef, kSecReturnPersistentRef, kSecAttrAccessGroup, kSecAttrAccount] {
            XCTAssertNil(query[key as String])
        }

        let scope = try Scope(installationID: fixture.scope.installationID)
        let request = try LaunchVaultRequest(
            operationID: OperationID(uuid(90)),
            configurationSnapshotID: ConfigSnapshotID(scope: scope, schemaVersion: 1, revision: ConfigurationRevision(rawValue: 0)),
            requestedAt: fixture.clock.now(), deadline: fixture.deadline(500)
        )
        let empty = try await fixture.vault.observeLaunchVault(request)
        XCTAssertEqual(empty.presence, .empty)
        let expected = Data("vault-launch-fixture-only".utf8)
        let input = fixture.input(secret: expected)
        _ = try await fixture.vault.vault(.store(input, protectionClass: .accountCredential),
                                          authorization: fixture.authorization(for: input, actions: [.store]))
        let readsAfterStore = fixture.keychain.copyCount
        let secretReadsAfterStore = fixture.keychain.secretReadCount
        let inherited = try await fixture.vault.observeLaunchVault(request)
        XCTAssertEqual(inherited.presence, .itemsPresent)
        XCTAssertEqual(inherited.request, request)
        XCTAssertEqual(fixture.keychain.itemCount, 1)
        XCTAssertEqual(fixture.keychain.storedSecret, expected)
        XCTAssertEqual(fixture.keychain.copyCount, readsAfterStore)
        XCTAssertEqual(fixture.keychain.secretReadCount, secretReadsAfterStore)
    }

    func testLaunchPresenceRejectsProtectedDataErrorsAndProtectionChanges() async throws {
        let fixture = Fixture()
        let scope = try Scope(installationID: fixture.scope.installationID)
        let request = try LaunchVaultRequest(
            operationID: OperationID(uuid(91)),
            configurationSnapshotID: ConfigSnapshotID(scope: scope, schemaVersion: 1, revision: ConfigurationRevision(rawValue: 0)),
            requestedAt: fixture.clock.now(), deadline: fixture.deadline(500)
        )
        fixture.keychain.setLaunchPresence(errSecItemNotFound, protectedDataAvailable: false)
        do {
            _ = try await fixture.vault.observeLaunchVault(request)
            XCTFail("Locked protected data must not be reported as an empty vault")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unavailable)
        }
        XCTAssertEqual(fixture.keychain.launchQueries, 0)
        for (status, expected) in [(errSecInteractionNotAllowed, FailureCode.unavailable),
                                   (errSecMissingEntitlement, .userRejected), (errSecDecode, .integrityFailure)] {
            fixture.keychain.setLaunchPresence(status)
            do {
                _ = try await fixture.vault.observeLaunchVault(request)
                XCTFail("A Keychain failure must not become an observation")
            } catch let failure as Failure {
                XCTAssertEqual(failure.code, expected)
                XCTAssertEqual(failure.operationID, request.operationID)
            }
        }
        fixture.keychain.setLaunchPresence(errSecSuccess, changeProtectionDuringRead: true)
        do {
            _ = try await fixture.vault.observeLaunchVault(request)
            XCTFail("An observation across a protection change is stale")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
        XCTAssertEqual(fixture.keychain.addCount, 0)
        XCTAssertEqual(fixture.keychain.secretReadCount, 0)
    }

    func testScopedStoreBorrowReleaseAndSecurityPolicy() async throws {
        let fixture = Fixture()
        let secret = Data("synthetic-password-039".utf8)
        let input = fixture.input(secret: secret)
        let authorization = fixture.authorization(for: input, actions: [.store])
        let receipt = try await fixture.vault.vault(.store(input, protectionClass: .accountCredential), authorization: authorization)
        let reference = try XCTUnwrap(receipt.storedReference)

        XCTAssertEqual(receipt.owner, .accounts)
        XCTAssertEqual(reference.scope, fixture.scope)
        XCTAssertEqual(reference.generations, fixture.generations)
        XCTAssertEqual(fixture.keychain.policy.accessibility, .afterFirstUnlockThisDeviceOnly)
        XCTAssertFalse(fixture.keychain.policy.synchronizable)
        XCTAssertNil(fixture.keychain.policy.accessGroup)
        XCTAssertTrue(fixture.keychain.policy.serviceIdentifier.hasSuffix("private-vault.v1"))
        XCTAssertFalse(String(describing: receipt).contains(String(decoding: secret, as: UTF8.self)))
        XCTAssertFalse(String(reflecting: receipt).contains(String(decoding: secret, as: UTF8.self)))
        XCTAssertFalse(String(describing: reference).contains(String(decoding: secret, as: UTF8.self)))

        let borrowAuthorization = fixture.authorization(operation: input.operation, actions: [.borrow, .release], purposes: [.accountCredential])
        let borrowReceipt = try await fixture.vault.vault(
            .borrow(reference, operation: input.operation, leaseDeadline: fixture.deadline(500)),
            authorization: borrowAuthorization
        )
        let lease = try XCTUnwrap(borrowReceipt.borrowedLease)
        let captured = LockedValue<String>("")
        try await fixture.vault.withBorrowedSecret(lease, authorization: borrowAuthorization) { bytes in
            captured.value = String(decoding: bytes, as: UTF8.self)
        }
        XCTAssertEqual(captured.value, String(decoding: secret, as: UTF8.self))

        let release = try await fixture.vault.vault(.release(lease), authorization: borrowAuthorization)
        XCTAssertEqual(release.releasedReference, reference)
        do {
            try await fixture.vault.withBorrowedSecret(lease, authorization: borrowAuthorization) { _ in
                XCTFail("A released lease must not be reusable")
            }
            XCTFail("Expected stale lease rejection")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
    }

    func testCreateOnlyReplacementPreservesLastGoodOnFailedWrite() async throws {
        let fixture = Fixture()
        let first = fixture.input(secret: Data("old-synthetic-key".utf8))
        let firstAuth = fixture.authorization(for: first, actions: [.store])
        let firstReceipt = try await fixture.vault.vault(.store(first, protectionClass: .accountCredential), authorization: firstAuth)
        let oldReference = try XCTUnwrap(firstReceipt.storedReference)

        let replacement = fixture.input(secret: Data("replacement-synthetic-key".utf8))
        let replacementAuth = fixture.authorization(for: replacement, actions: [.store])
        fixture.keychain.enqueueAdd(.failBefore(-7777))
        do {
            _ = try await fixture.vault.vault(.store(replacement, protectionClass: .accountCredential), authorization: replacementAuth)
            XCTFail("Failed create-only write must not report success")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .backendFailure)
            XCTAssertEqual(failure.backendCode, -7777)
            XCTAssertFalse(String(describing: failure).contains("replacement-synthetic-key"))
        }

        let readAuth = fixture.authorization(operation: first.operation, actions: [.borrow, .release], purposes: [.accountCredential])
        let oldBorrowReceipt = try await fixture.vault.vault(
            .borrow(oldReference, operation: first.operation, leaseDeadline: fixture.deadline(500)),
            authorization: readAuth
        )
        let lease = try XCTUnwrap(oldBorrowReceipt.borrowedLease)
        let captured = LockedValue<String>("")
        try await fixture.vault.withBorrowedSecret(lease, authorization: readAuth) { bytes in
            captured.value = String(decoding: bytes, as: UTF8.self)
        }
        XCTAssertEqual(captured.value, "old-synthetic-key")

        let second = fixture.input(secret: Data("second-candidate".utf8))
        let secondReceipt = try await fixture.vault.vault(
            .store(second, protectionClass: .accountCredential),
            authorization: fixture.authorization(for: second, actions: [.store])
        )
        XCTAssertNotEqual(try XCTUnwrap(secondReceipt.storedReference), oldReference)
        XCTAssertEqual(fixture.keychain.itemCount, 2, "Versioned create-only replacement leaves promotion/removal to the owner")
    }

    func testConfirmedCandidateCanBePromotedBeforeOldReferenceRemoval() async throws {
        let fixture = Fixture()
        let oldInput = fixture.input(secret: Data("last-good-secret".utf8))
        let oldReceipt = try await fixture.vault.vault(.store(oldInput, protectionClass: .accountCredential), authorization: fixture.authorization(for: oldInput, actions: [.store]))
        let oldReference = try XCTUnwrap(oldReceipt.storedReference)

        let candidateInput = fixture.input(secret: Data("confirmed-candidate-secret".utf8))
        let candidateReceipt = try await fixture.vault.vault(.store(candidateInput, protectionClass: .accountCredential), authorization: fixture.authorization(for: candidateInput, actions: [.store]))
        let candidateReference = try XCTUnwrap(candidateReceipt.storedReference)
        XCTAssertEqual(fixture.keychain.itemCount, 2, "The old credential remains until the owner confirms and promotes the candidate")

        let removeAuthorization = fixture.authorization(operation: oldInput.operation, actions: [.remove], purposes: [.accountCredential])
        let removed = try await fixture.vault.vault(.remove(oldReference, operation: oldInput.operation), authorization: removeAuthorization)
        XCTAssertEqual(removed.removedReference, oldReference)
        XCTAssertEqual(fixture.keychain.itemCount, 1)

        let borrowAuthorization = fixture.authorization(operation: candidateInput.operation, actions: [.borrow, .release], purposes: [.accountCredential])
        let borrowed = try await fixture.vault.vault(.borrow(candidateReference, operation: candidateInput.operation, leaseDeadline: fixture.deadline(500)), authorization: borrowAuthorization)
        let lease = try XCTUnwrap(borrowed.borrowedLease)
        let captured = LockedValue<String>("")
        try await fixture.vault.withBorrowedSecret(lease, authorization: borrowAuthorization) { bytes in
            captured.value = String(decoding: bytes, as: UTF8.self)
        }
        XCTAssertEqual(captured.value, "confirmed-candidate-secret")
    }

    func testBorrowRacingWithCreateOnlyReplacementKeepsOldCredentialUsable() async throws {
        let fixture = Fixture()
        let oldInput = fixture.input(secret: Data("old-race-secret".utf8))
        let oldStored = try await fixture.vault.vault(.store(oldInput, protectionClass: .accountCredential), authorization: fixture.authorization(for: oldInput, actions: [.store]))
        let oldReference = try XCTUnwrap(oldStored.storedReference)
        let candidateInput = fixture.input(secret: Data("candidate-race-secret".utf8))
        let gate = AsyncStartGate()
        let vault = fixture.vault
        let borrowAuthorization = fixture.authorization(operation: oldInput.operation, actions: [.borrow], purposes: [.accountCredential])
        let storeAuthorization = fixture.authorization(for: candidateInput, actions: [.store])
        let leaseDeadline = fixture.deadline(500)

        let borrower = Task<SyntheticRaceResult, Never> {
            await gate.wait()
            do {
                return .borrowed(try await vault.vault(.borrow(oldReference, operation: oldInput.operation, leaseDeadline: leaseDeadline), authorization: borrowAuthorization))
            } catch let failure as Failure {
                return .failure(failure)
            } catch {
                return .unexpected
            }
        }
        let replacer = Task<SyntheticRaceResult, Never> {
            await gate.wait()
            do {
                return .stored(try await vault.vault(.store(candidateInput, protectionClass: .accountCredential), authorization: storeAuthorization))
            } catch let failure as Failure {
                return .failure(failure)
            } catch {
                return .unexpected
            }
        }
        await gate.open()
        let results = await [borrower.value, replacer.value]
        guard let lease = results.compactMap({ result -> VaultBorrowLease? in
            if case let .borrowed(receipt) = result { return receipt.borrowedLease }
            return nil
        }).first else { return XCTFail("The old reference remains borrowable during candidate creation") }
        guard let candidateReference = results.compactMap({ result -> SecretRef? in
            if case let .stored(receipt) = result { return receipt.storedReference }
            return nil
        }).first else { return XCTFail("The create-only candidate must be confirmed independently") }
        XCTAssertNotEqual(candidateReference, oldReference)
        XCTAssertEqual(fixture.keychain.itemCount, 2, "Promotion/removal remains an owner decision after candidate confirmation")

        let captured = LockedValue<String>("")
        try await vault.withBorrowedSecret(lease, authorization: borrowAuthorization) { bytes in
            captured.value = String(decoding: bytes, as: UTF8.self)
        }
        XCTAssertEqual(captured.value, "old-race-secret")
    }

    func testWrongOwnerScopeAndGenerationAreRejectedBeforeKeychainAccess() async throws {
        let fixture = Fixture()
        let input = fixture.input(secret: Data("scope-secret".utf8))
        let stored = try await fixture.vault.vault(
            .store(input, protectionClass: .accountCredential),
            authorization: fixture.authorization(for: input, actions: [.store])
        )
        let reference = try XCTUnwrap(stored.storedReference)

        let wrongOwner = fixture.authorization(owner: .pairing, operation: input.operation, actions: [.borrow], purposes: [.accountCredential])
        do {
            _ = try await fixture.vault.vault(.borrow(reference, operation: input.operation, leaseDeadline: fixture.deadline(500)), authorization: wrongOwner)
            XCTFail("Wrong owner must be rejected")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .invalidInput)
        }

        let staleScope = try Scope(
            installationID: fixture.scope.installationID,
            accountID: AccountID(uuid(901)),
            deviceID: fixture.scope.deviceID
        )
        let staleAuth = try VaultScope(
            owner: .accounts,
            operation: input.operation,
            scope: staleScope,
            generations: fixture.generations,
            allowedActions: [.borrow],
            allowedPurposes: [.accountCredential],
            deadline: fixture.deadline(500)
        )
        do {
            _ = try await fixture.vault.vault(.borrow(reference, operation: input.operation, leaseDeadline: fixture.deadline(500)), authorization: staleAuth)
            XCTFail("Wrong account/scope must be rejected")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }

        let wrongInstallation = try Scope(
            installationID: InstallationID(uuid(902)),
            accountID: fixture.scope.accountID,
            deviceID: fixture.scope.deviceID
        )
        let wrongInstallationAuth = try VaultScope(owner: .accounts, operation: input.operation, scope: wrongInstallation, generations: fixture.generations, allowedActions: [.borrow], allowedPurposes: [.accountCredential], deadline: fixture.deadline(500))
        do {
            _ = try await fixture.vault.vault(.borrow(reference, operation: input.operation, leaseDeadline: fixture.deadline(500)), authorization: wrongInstallationAuth)
            XCTFail("Wrong installation must be rejected")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }

        let wrongDevice = try Scope(installationID: fixture.scope.installationID, accountID: fixture.scope.accountID, deviceID: DeviceID(uuid(903)))
        let wrongDeviceAuth = try VaultScope(owner: .accounts, operation: input.operation, scope: wrongDevice, generations: fixture.generations, allowedActions: [.borrow], allowedPurposes: [.accountCredential], deadline: fixture.deadline(500))
        do {
            _ = try await fixture.vault.vault(.borrow(reference, operation: input.operation, leaseDeadline: fixture.deadline(500)), authorization: wrongDeviceAuth)
            XCTFail("Wrong device must be rejected")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }

        let staleGenerations = ContextGenerations(account: AccountGeneration(rawValue: 999), device: fixture.generations.device)
        let staleGenerationAuth = try VaultScope(owner: .accounts, operation: input.operation, scope: fixture.scope, generations: staleGenerations, allowedActions: [.borrow], allowedPurposes: [.accountCredential], deadline: fixture.deadline(500))
        do {
            _ = try await fixture.vault.vault(.borrow(reference, operation: input.operation, leaseDeadline: fixture.deadline(500)), authorization: staleGenerationAuth)
            XCTFail("Stale account generation must be rejected")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
        XCTAssertEqual(fixture.keychain.copyCount, 0)
    }

    func testWrongPurposeKeyKindAndAlteredKeychainAttributesFailClosed() async throws {
        let fixture = Fixture()
        let input = fixture.input(secret: Data("binding-secret".utf8))
        let stored = try await fixture.vault.vault(
            .store(input, protectionClass: .accountCredential),
            authorization: fixture.authorization(for: input, actions: [.store])
        )
        let reference = try XCTUnwrap(stored.storedReference)

        let wrongPurposeAuth = fixture.authorization(operation: input.operation, actions: [.borrow], purposes: [.providerState])
        do {
            _ = try await fixture.vault.vault(.borrow(reference, operation: input.operation, leaseDeadline: fixture.deadline(500)), authorization: wrongPurposeAuth)
            XCTFail("Wrong purpose authorization must be rejected")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .userRejected)
        }

        let wrongKeyKind = SecretRef(
            id: reference.id,
            owner: reference.owner,
            purpose: reference.purpose,
            scope: reference.scope,
            generations: reference.generations,
            protectionClass: .signingKey
        )
        let correctAuth = fixture.authorization(operation: input.operation, actions: [.borrow], purposes: [.accountCredential])
        do {
            _ = try await fixture.vault.vault(.borrow(wrongKeyKind, operation: input.operation, leaseDeadline: fixture.deadline(500)), authorization: correctAuth)
            XCTFail("A ref with a different key kind cannot resolve the stored account credential")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .userRejected)
            XCTAssertNil(failure.backendCode)
        }

        fixture.keychain.corruptAccessibility()
        do {
            _ = try await fixture.vault.vault(.borrow(reference, operation: input.operation, leaseDeadline: fixture.deadline(500)), authorization: correctAuth)
            XCTFail("Changed Keychain accessibility cannot authorize use")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .integrityFailure)
        }
    }

    func testProviderNamespaceCannotCrossResolveAnotherProvider() async throws {
        let fixture = Fixture()
        let providerA = ProviderID(rawValue: "provider-a")
        let providerB = ProviderID(rawValue: "provider-b")
        let providerScope = try Scope(
            installationID: fixture.scope.installationID,
            accountID: try XCTUnwrap(fixture.scope.accountID)
        )
        let providerGenerations = ContextGenerations(account: fixture.generations.account)
        let binding = VaultNamespaceBinding.provider(ProviderStateKey(
            installationID: providerScope.installationID,
            owner: .account(try XCTUnwrap(providerScope.accountID)),
            providerID: providerA,
            configurationRevision: ProviderConfigurationRevision(rawValue: 7)
        ))
        let input = fixture.input(
            secret: Data("provider-a-state".utf8),
            owner: .anisette,
            purpose: .providerState,
            issuer: .anisette,
            scope: providerScope,
            generations: providerGenerations,
            namespace: binding
        )
        let auth = fixture.authorization(for: input, actions: [.store])
        let stored = try await fixture.vault.vault(.store(input, protectionClass: .providerState), authorization: auth)
        let reference = try XCTUnwrap(stored.storedReference)
        fixture.referenceAuthority.setExpected(binding, for: reference.id)

        let otherProvider = VaultNamespaceBinding.provider(ProviderStateKey(
            installationID: providerScope.installationID,
            owner: .account(try XCTUnwrap(providerScope.accountID)),
            providerID: providerB,
            configurationRevision: ProviderConfigurationRevision(rawValue: 7)
        ))
        fixture.referenceAuthority.setExpected(otherProvider, for: reference.id)
        let borrowAuth = fixture.authorization(
            owner: .anisette,
            operation: input.operation,
            actions: [.borrow],
            purposes: [.providerState],
            scope: providerScope,
            generations: providerGenerations
        )
        do {
            _ = try await fixture.vault.vault(.borrow(reference, operation: input.operation, leaseDeadline: fixture.deadline(500)), authorization: borrowAuth)
            XCTFail("Provider B cannot resolve provider A state")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unavailable)
            XCTAssertEqual(failure.backendCode, Int(errSecItemNotFound))
        }
        XCTAssertEqual(fixture.keychain.itemCount, 1)
    }

    func testProviderLoginAttemptNamespaceCannotCrossAttempts() async throws {
        let fixture = Fixture()
        let providerScope = try Scope(installationID: fixture.scope.installationID)
        let operation = operationIdentity(22_000)
        let binding = VaultNamespaceBinding.provider(ProviderStateKey(
            installationID: providerScope.installationID,
            owner: .loginAttempt(operation.attemptID),
            providerID: ProviderID(rawValue: "login-provider"),
            configurationRevision: ProviderConfigurationRevision(rawValue: 3)
        ))
        let input = fixture.input(
            secret: Data("login-attempt-provider-state".utf8),
            owner: .anisette,
            purpose: .providerState,
            issuer: .anisette,
            scope: providerScope,
            generations: ContextGenerations(),
            operation: operation,
            namespace: binding
        )
        let storeAuthorization = fixture.authorization(for: input, actions: [.store])
        let stored = try await fixture.vault.vault(.store(input, protectionClass: .providerState), authorization: storeAuthorization)
        let reference = try XCTUnwrap(stored.storedReference)
        fixture.referenceAuthority.setExpected(binding, for: reference.id)

        let correctAuthorization = fixture.authorization(
            owner: .anisette,
            operation: operation,
            actions: [.borrow, .release],
            purposes: [.providerState],
            scope: providerScope,
            generations: ContextGenerations()
        )
        let borrowed = try await fixture.vault.vault(
            .borrow(reference, operation: operation, leaseDeadline: fixture.deadline(500)),
            authorization: correctAuthorization
        )
        let lease = try XCTUnwrap(borrowed.borrowedLease)
        _ = try await fixture.vault.vault(.release(lease), authorization: correctAuthorization)

        let wrongAttempt = operationIdentity(22_001)
        let wrongAuthorization = fixture.authorization(
            owner: .anisette,
            operation: wrongAttempt,
            actions: [.borrow],
            purposes: [.providerState],
            scope: providerScope,
            generations: ContextGenerations()
        )
        do {
            _ = try await fixture.vault.vault(
                .borrow(reference, operation: wrongAttempt, leaseDeadline: fixture.deadline(500)),
                authorization: wrongAuthorization
            )
            XCTFail("A provider state namespace bound to one login attempt cannot be borrowed by another")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .integrityFailure)
            XCTAssertNil(failure.backendCode)
        }
        XCTAssertEqual(fixture.keychain.itemCount, 1)
    }

    func testSigningKeyAndPairingNamespacesBindKeyFingerprintRecordAndProtocol() async throws {
        let fixture = Fixture()
        let signingScope = try Scope(
            installationID: fixture.scope.installationID,
            accountID: fixture.scope.accountID,
            teamID: AppleTeamID(rawValue: "TEAM039"),
            deviceID: fixture.scope.deviceID
        )
        let fingerprint = PublicKeyFingerprint(digest: try SHA256Digest(bytes: Data(repeating: 0x39, count: 32)))
        let keyBinding = VaultNamespaceBinding.signingKeyFingerprint(fingerprint)
        let keyInput = fixture.input(secret: Data("synthetic-private-key".utf8), owner: .identities, purpose: .signingKey, issuer: .identities, scope: signingScope, namespace: keyBinding)
        let keyStored = try await fixture.vault.vault(
            .store(keyInput, protectionClass: .signingKey),
            authorization: fixture.authorization(for: keyInput, actions: [.store])
        )
        let keyReference = try XCTUnwrap(keyStored.storedReference)
        fixture.referenceAuthority.setExpected(keyBinding, for: keyReference.id)
        let keyBorrowAuthorization = fixture.authorization(owner: .identities, operation: keyInput.operation, actions: [.borrow], purposes: [.signingKey], scope: signingScope)
        let keyBorrow = try await fixture.vault.vault(.borrow(keyReference, operation: keyInput.operation, leaseDeadline: fixture.deadline(500)), authorization: keyBorrowAuthorization)
        let keyLease = try XCTUnwrap(keyBorrow.borrowedLease)
        _ = try await fixture.vault.vault(
            .release(keyLease),
            authorization: fixture.authorization(owner: .identities, operation: keyInput.operation, actions: [.release], purposes: [.signingKey], scope: signingScope)
        )

        let wrongFingerprint = VaultNamespaceBinding.signingKeyFingerprint(
            PublicKeyFingerprint(digest: try SHA256Digest(bytes: Data(repeating: 0x40, count: 32)))
        )
        fixture.referenceAuthority.setExpected(wrongFingerprint, for: keyReference.id)
        do {
            _ = try await fixture.vault.vault(.borrow(keyReference, operation: keyInput.operation, leaseDeadline: fixture.deadline(500)), authorization: keyBorrowAuthorization)
            XCTFail("A different key fingerprint cannot resolve the signing key")
        } catch let failure as Failure {
            XCTAssertEqual(failure.backendCode, Int(errSecItemNotFound))
        }

        let pairingIdentity = PairingRecordIdentity(
            recordID: PairingRecordID(uuid(934)),
            contentDigest: PairingRecordContentDigest(digest: try SHA256Digest(bytes: Data(repeating: 0x55, count: 32)))
        )
        let pairingBinding = VaultNamespaceBinding.pairing(identity: pairingIdentity, protocolKind: .remotePairing)
        let pairingInput = fixture.input(secret: Data("synthetic-pairing-material".utf8), owner: .pairing, purpose: .pairingCredential, issuer: .pairing, namespace: pairingBinding)
        let pairingStored = try await fixture.vault.vault(
            .store(pairingInput, protectionClass: .pairingCredential),
            authorization: fixture.authorization(for: pairingInput, actions: [.store])
        )
        let pairingReference = try XCTUnwrap(pairingStored.storedReference)
        fixture.referenceAuthority.setExpected(pairingBinding, for: pairingReference.id)
        let pairingBorrowAuthorization = fixture.authorization(owner: .pairing, operation: pairingInput.operation, actions: [.borrow], purposes: [.pairingCredential])
        let pairingBorrow = try await fixture.vault.vault(.borrow(pairingReference, operation: pairingInput.operation, leaseDeadline: fixture.deadline(500)), authorization: pairingBorrowAuthorization)
        let pairingLease = try XCTUnwrap(pairingBorrow.borrowedLease)
        _ = try await fixture.vault.vault(.release(pairingLease), authorization: fixture.authorization(owner: .pairing, operation: pairingInput.operation, actions: [.release], purposes: [.pairingCredential]))

        fixture.referenceAuthority.setExpected(.pairing(identity: pairingIdentity, protocolKind: .lockdown), for: pairingReference.id)
        do {
            _ = try await fixture.vault.vault(.borrow(pairingReference, operation: pairingInput.operation, leaseDeadline: fixture.deadline(500)), authorization: pairingBorrowAuthorization)
            XCTFail("Pairing credentials cannot cross protocol namespaces")
        } catch let failure as Failure {
            XCTAssertEqual(failure.backendCode, Int(errSecItemNotFound))
        }
    }

    func testSigningKeyNamespaceRejectsWrongTypeAndMalformedDigestBeforeWrite() async throws {
        let fixture = Fixture()
        let signingScope = try Scope(installationID: fixture.scope.installationID, accountID: fixture.scope.accountID, teamID: AppleTeamID(rawValue: "TEAM039"), deviceID: fixture.scope.deviceID)
        let input = fixture.input(
            secret: Data("not-written".utf8),
            owner: .identities,
            purpose: .signingKey,
            issuer: .identities,
            scope: signingScope,
            namespace: .provider(ProviderStateKey(
                installationID: signingScope.installationID,
                owner: .account(try XCTUnwrap(signingScope.accountID)),
                providerID: ProviderID(rawValue: "wrong-kind"),
                configurationRevision: ProviderConfigurationRevision(rawValue: 1)
            ))
        )
        do {
            _ = try await fixture.vault.vault(.store(input, protectionClass: .signingKey), authorization: fixture.authorization(for: input, actions: [.store]))
            XCTFail("A signing key cannot use a provider namespace")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .invalidInput)
        }
        XCTAssertThrowsError(try SHA256Digest(bytes: Data(repeating: 1, count: 31)))
        XCTAssertEqual(fixture.keychain.addCount, 0)
    }

    func testReopenedVaultCanResolveReferenceButDoesNotReviveLease() async throws {
        let fixture = Fixture()
        let input = fixture.input(secret: Data("reopen-secret".utf8))
        let stored = try await fixture.vault.vault(.store(input, protectionClass: .accountCredential), authorization: fixture.authorization(for: input, actions: [.store]))
        let reference = try XCTUnwrap(stored.storedReference)
        let auth = fixture.authorization(operation: input.operation, actions: [.borrow, .release], purposes: [.accountCredential])
        let initialBorrow = try await fixture.vault.vault(.borrow(reference, operation: input.operation, leaseDeadline: fixture.deadline(500)), authorization: auth)
        let lease = try XCTUnwrap(initialBorrow.borrowedLease)

        let reopened = try ScopedVault(
            keychain: fixture.keychain,
            clock: fixture.clock,
            inputAccess: fixture.inputs,
            referenceAuthority: fixture.referenceAuthority,
            maximumBorrowDurationNanoseconds: 100
        )
        do {
            try await reopened.withBorrowedSecret(lease, authorization: auth) { _ in XCTFail("Leases are process-local and cannot revive after reopening") }
            XCTFail("A lease from another vault actor must be stale")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }

        let fresh = try await reopened.vault(.borrow(reference, operation: input.operation, leaseDeadline: fixture.deadline(500)), authorization: auth)
        XCTAssertNotNil(fresh.borrowedLease)
    }

    func testMissingLockedAndCorruptItemsRemainDistinctAndFailClosed() async throws {
        let fixture = Fixture()
        let input = fixture.input(secret: Data("synthetic-credential".utf8))
        let stored = try await fixture.vault.vault(
            .store(input, protectionClass: .accountCredential),
            authorization: fixture.authorization(for: input, actions: [.store])
        )
        let reference = try XCTUnwrap(stored.storedReference)
        let auth = fixture.authorization(operation: input.operation, actions: [.borrow], purposes: [.accountCredential])

        fixture.keychain.enqueueCopy(.status(errSecInteractionNotAllowed))
        do {
            _ = try await fixture.vault.vault(.borrow(reference, operation: input.operation, leaseDeadline: fixture.deadline(500)), authorization: auth)
            XCTFail("Locked-before-first-unlock read must not look like an empty store")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unavailable)
            XCTAssertEqual(failure.backendCode, Int(errSecInteractionNotAllowed))
        }

        fixture.keychain.enqueueCopy(.status(errSecItemNotFound))
        do {
            _ = try await fixture.vault.vault(.borrow(reference, operation: input.operation, leaseDeadline: fixture.deadline(500)), authorization: auth)
            XCTFail("Missing item must be reported")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unavailable)
            XCTAssertEqual(failure.backendCode, Int(errSecItemNotFound))
        }

        fixture.keychain.corruptMetadata(for: reference)
        do {
            _ = try await fixture.vault.vault(.borrow(reference, operation: input.operation, leaseDeadline: fixture.deadline(500)), authorization: auth)
            XCTFail("Corrupt metadata must not authorize a borrow")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .integrityFailure)
        }
    }

    func testFailedAndPartiallyObservedDeletionPreserveTruthfulOutcomes() async throws {
        let fixture = Fixture()
        let input = fixture.input(secret: Data("delete-me".utf8))
        let stored = try await fixture.vault.vault(
            .store(input, protectionClass: .accountCredential),
            authorization: fixture.authorization(for: input, actions: [.store])
        )
        let reference = try XCTUnwrap(stored.storedReference)
        let authorization = fixture.authorization(operation: input.operation, actions: [.remove], purposes: [.accountCredential])

        fixture.keychain.enqueueDelete(.failBefore(-7780))
        do {
            _ = try await fixture.vault.vault(.remove(reference, operation: input.operation), authorization: authorization)
            XCTFail("Failed delete must not be reported as success")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .backendFailure)
            XCTAssertEqual(fixture.keychain.itemCount, 1)
        }

        fixture.keychain.enqueueDelete(.removeThenFail(-7781))
        let reconciled = try await fixture.vault.vault(.remove(reference, operation: input.operation), authorization: authorization)
        guard case let .unknown(failure) = reconciled.outcome else {
            return XCTFail("Readback of absence after a failed delete does not prove which actor removed it")
        }
        XCTAssertEqual(failure.code, .unknownOutcome)
        XCTAssertEqual(failure.effectCertainty, .unknown)
        XCTAssertEqual(fixture.keychain.itemCount, 0)
    }

    func testUnknownDeleteOutcomeRequiresReconciliation() async throws {
        let fixture = Fixture()
        let input = fixture.input(secret: Data("uncertain-delete".utf8))
        let stored = try await fixture.vault.vault(
            .store(input, protectionClass: .accountCredential),
            authorization: fixture.authorization(for: input, actions: [.store])
        )
        let reference = try XCTUnwrap(stored.storedReference)
        let auth = fixture.authorization(operation: input.operation, actions: [.remove], purposes: [.accountCredential])
        let borrowAuth = fixture.authorization(operation: input.operation, actions: [.borrow], purposes: [.accountCredential])
        let borrowReceipt = try await fixture.vault.vault(.borrow(reference, operation: input.operation, leaseDeadline: fixture.deadline(500)), authorization: borrowAuth)
        let lease = try XCTUnwrap(borrowReceipt.borrowedLease)
        fixture.keychain.enqueueDelete(.removeThenFail(-7782))
        fixture.keychain.failNextCopyAfterDelete(errSecNotAvailable)

        let result = try await fixture.vault.vault(.remove(reference, operation: input.operation), authorization: auth)
        guard case let .unknown(failure) = result.outcome else { return XCTFail("Expected an explicit unknown outcome") }
        XCTAssertEqual(failure.code, .unknownOutcome)
        XCTAssertEqual(failure.effectCertainty, .unknown)
        XCTAssertEqual(failure.recoveryAction, .reconcileEffect)
        do {
            try await fixture.vault.withBorrowedSecret(lease, authorization: borrowAuth) { _ in
                XCTFail("Unknown deletion must revoke an available lease")
            }
            XCTFail("Lease revoked after unknown deletion must not be reused")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
    }

    func testExpiredAuthorizationAndCancelledInputDoNotReachKeychain() async throws {
        let fixture = Fixture()
        let input = fixture.input(secret: Data("cancel-before-store".utf8))
        fixture.clock.set(100)
        let expiredAuth = fixture.authorization(for: input, actions: [.store], deadline: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 100)))
        do {
            _ = try await fixture.vault.vault(.store(input, protectionClass: .accountCredential), authorization: expiredAuth)
            XCTFail("Inclusive deadline boundary must expire")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .deadlineExceeded)
        }
        XCTAssertEqual(fixture.keychain.addCount, 0)

        fixture.inputs.cancelNextClaim = true
        let liveAuth = fixture.authorization(for: input, actions: [.store], deadline: fixture.deadline(20_000))
        do {
            _ = try await fixture.vault.vault(.store(input, protectionClass: .accountCredential), authorization: liveAuth)
            XCTFail("Cancelled one-shot source must fail closed")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .cancelled)
        }
        XCTAssertEqual(fixture.keychain.addCount, 0)
    }

    func testConcurrentExclusiveBorrowClaimsAndRevocationDrain() async throws {
        let fixture = Fixture()
        let input = fixture.input(secret: Data("drain-secret".utf8))
        let stored = try await fixture.vault.vault(
            .store(input, protectionClass: .accountCredential),
            authorization: fixture.authorization(for: input, actions: [.store])
        )
        let reference = try XCTUnwrap(stored.storedReference)
        let leaseAuth = fixture.authorization(operation: input.operation, actions: [.borrow, .release], purposes: [.accountCredential])
        let first = try await fixture.vault.vault(
            .borrow(reference, operation: input.operation, leaseDeadline: fixture.deadline(500)),
            authorization: leaseAuth
        )
        let lease = try XCTUnwrap(first.borrowedLease)
        do {
            _ = try await fixture.vault.vault(
                .borrow(reference, operation: input.operation, leaseDeadline: fixture.deadline(500)),
                authorization: leaseAuth
            )
            XCTFail("A second exclusive claim must be rejected")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unavailable)
        }

        let gate = SynchronousGate()
        let vault = fixture.vault
        let observed = LockedValue<[String]>([])
        let removalAuthorization = fixture.authorization(operation: input.operation, actions: [.remove], purposes: [.accountCredential])
        let borrower = Task {
            try await vault.withBorrowedSecret(lease, authorization: leaseAuth) { bytes in
                let beforeRemoval = String(decoding: bytes, as: UTF8.self)
                gate.enterAndWait()
                let afterRemovalRequest = String(decoding: bytes, as: UTF8.self)
                observed.value = [beforeRemoval, afterRemovalRequest]
            }
        }
        guard await XCTWaiter.fulfillment(of: [gate.entered], timeout: 5) == .completed else {
            gate.open()
            borrower.cancel()
            _ = await borrower.result
            return XCTFail("Borrow callback must start deterministically")
        }
        let remover = Task {
            try await vault.vault(.remove(reference, operation: input.operation), authorization: removalAuthorization)
        }
        gate.open()
        try await borrower.value
        XCTAssertEqual(observed.value, ["drain-secret", "drain-secret"], "Revocation must not release the backing bytes before the active callback drains")
        let removed = try await remover.value
        XCTAssertEqual(removed.removedReference, reference)
        do {
            try await fixture.vault.withBorrowedSecret(lease, authorization: leaseAuth) { _ in XCTFail("Revoked lease must not survive deletion") }
            XCTFail("Expected revoked lease rejection")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
    }

    func testSimultaneousExclusiveClaimsAdmitExactlyOne() async throws {
        let fixture = Fixture()
        let input = fixture.input(secret: Data("simultaneous-claim".utf8))
        let stored = try await fixture.vault.vault(.store(input, protectionClass: .accountCredential), authorization: fixture.authorization(for: input, actions: [.store]))
        let reference = try XCTUnwrap(stored.storedReference)
        let auth = fixture.authorization(operation: input.operation, actions: [.borrow], purposes: [.accountCredential])
        let gate = AsyncStartGate()
        let vault = fixture.vault
        let leaseDeadline = fixture.deadline(500)
        let operation = input.operation

        func claimant() -> Task<SyntheticClaimResult, Never> {
            Task {
                await gate.wait()
                do {
                    let receipt = try await vault.vault(
                        .borrow(reference, operation: operation, leaseDeadline: leaseDeadline),
                        authorization: auth
                    )
                    return .success(receipt)
                } catch let failure as Failure {
                    return .failure(failure)
                } catch {
                    return .unexpected
                }
            }
        }

        let first = claimant()
        let second = claimant()
        await gate.open()
        let results = await [first.value, second.value]
        XCTAssertEqual(results.filter { if case .success = $0 { true } else { false } }.count, 1)
        XCTAssertEqual(results.filter { if case let .failure(failure) = $0 { failure.code == .unavailable } else { false } }.count, 1)
        XCTAssertFalse(results.contains { if case .unexpected = $0 { true } else { false } })
    }

    func testStaleClaimRacingCurrentClaimRejectsOnlyTheStaleGeneration() async throws {
        let fixture = Fixture()
        let input = fixture.input(secret: Data("stale-current-race".utf8))
        let stored = try await fixture.vault.vault(.store(input, protectionClass: .accountCredential), authorization: fixture.authorization(for: input, actions: [.store]))
        let reference = try XCTUnwrap(stored.storedReference)
        let currentAuth = fixture.authorization(operation: input.operation, actions: [.borrow], purposes: [.accountCredential])
        let staleGenerations = ContextGenerations(account: AccountGeneration(rawValue: 999), device: fixture.generations.device)
        let staleAuth = fixture.authorization(operation: input.operation, actions: [.borrow], purposes: [.accountCredential], generations: staleGenerations)
        let gate = AsyncStartGate()
        let vault = fixture.vault
        let deadline = fixture.deadline(500)

        let current = Task<SyntheticClaimResult, Never> {
            await gate.wait()
            do {
                return .success(try await vault.vault(.borrow(reference, operation: input.operation, leaseDeadline: deadline), authorization: currentAuth))
            } catch let failure as Failure {
                return .failure(failure)
            } catch {
                return .unexpected
            }
        }
        let stale = Task<SyntheticClaimResult, Never> {
            await gate.wait()
            do {
                return .success(try await vault.vault(.borrow(reference, operation: input.operation, leaseDeadline: deadline), authorization: staleAuth))
            } catch let failure as Failure {
                return .failure(failure)
            } catch {
                return .unexpected
            }
        }
        await gate.open()
        let results = await [current.value, stale.value]
        XCTAssertEqual(results.filter { if case .success = $0 { true } else { false } }.count, 1)
        XCTAssertEqual(results.filter { if case let .failure(failure) = $0 { failure.code == .staleGeneration } else { false } }.count, 1)
        XCTAssertFalse(results.contains { if case .unexpected = $0 { true } else { false } })
    }

    func testUnauthorizedDeletionPreservesStoredCredential() async throws {
        let fixture = Fixture()
        let input = fixture.input(secret: Data("protected-from-delete".utf8))
        let stored = try await fixture.vault.vault(.store(input, protectionClass: .accountCredential), authorization: fixture.authorization(for: input, actions: [.store]))
        let reference = try XCTUnwrap(stored.storedReference)
        let unauthorized = fixture.authorization(operation: input.operation, actions: [.borrow], purposes: [.accountCredential])
        do {
            _ = try await fixture.vault.vault(.remove(reference, operation: input.operation), authorization: unauthorized)
            XCTFail("A borrow-only authorization cannot delete the credential")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .userRejected)
        }
        XCTAssertEqual(fixture.keychain.itemCount, 1)
        XCTAssertEqual(fixture.keychain.copyCount, 0)
    }

    func testUnknownAddIsReconciledOnlyByExactPrivateContentReadback() async throws {
        let fixture = Fixture()
        fixture.keychain.enqueueAdd(.writeThenFail(-7783))
        let input = fixture.input(secret: Data("unknown-write".utf8))
        let receipt = try await fixture.vault.vault(
            .store(input, protectionClass: .accountCredential),
            authorization: fixture.authorization(for: input, actions: [.store])
        )
        XCTAssertNotNil(receipt.storedReference)
        XCTAssertEqual(fixture.keychain.itemCount, 1)
        XCTAssertEqual(fixture.keychain.secretReadCount, 1)
        XCTAssertEqual(fixture.keychain.storedSecret, Data("unknown-write".utf8))
    }

    func testDuplicateAddWithExactMetadataAndBytesIsReconciled() async throws {
        let fixture = Fixture()
        let secret = Data("duplicate-exact-content".utf8)
        let input = fixture.input(secret: secret)
        let authorization = fixture.authorization(for: input, actions: [.store])
        let first = try await fixture.vault.vault(
            .store(input, protectionClass: .accountCredential),
            authorization: authorization
        )
        let reference = try XCTUnwrap(first.storedReference)

        fixture.inputs.reinsertForRetry(secret, for: input.id)
        let duplicate = try await fixture.vault.vault(
            .store(input, protectionClass: .accountCredential),
            authorization: authorization
        )

        XCTAssertEqual(duplicate.storedReference, reference)
        XCTAssertEqual(fixture.keychain.copyCount, 1)
        XCTAssertEqual(fixture.keychain.secretReadCount, 1)
        XCTAssertEqual(fixture.keychain.storedSecret, secret)
    }

    func testDefinitiveAddStatusesFailWithoutReadbackOrSecretDisclosure() async throws {
        let cases: [(OSStatus, FailureCode)] = [
            (errSecAuthFailed, .userRejected),
            (errSecParam, .invalidInput),
            (errSecInteractionNotAllowed, .unavailable),
            (errSecNotAvailable, .unavailable),
            (-7799, .backendFailure)
        ]

        for (status, expectedCode) in cases {
            let fixture = Fixture()
            let secret = Data("definitive-failure-secret-\(status)".utf8)
            let input = fixture.input(secret: secret)
            let authorization = fixture.authorization(for: input, actions: [.store])
            let initial = try await fixture.vault.vault(
                .store(input, protectionClass: .accountCredential),
                authorization: authorization
            )
            let reference = try XCTUnwrap(initial.storedReference)
            fixture.inputs.reinsertForRetry(secret, for: input.id)
            fixture.keychain.enqueueAdd(.failBefore(status))
            let readsBeforeFailure = fixture.keychain.copyCount

            do {
                _ = try await fixture.vault.vault(
                    .store(input, protectionClass: .accountCredential),
                    authorization: authorization
                )
                XCTFail("A definitive add status must not be reconciled as success: \(status)")
            } catch let failure as Failure {
                XCTAssertEqual(failure.code, expectedCode, "Unexpected mapping for status \(status)")
                XCTAssertEqual(failure.backendCode, Int(status))
                XCTAssertFalse(String(describing: failure).contains(String(decoding: secret, as: UTF8.self)))
            }

            XCTAssertEqual(fixture.keychain.copyCount, readsBeforeFailure, "Definitive status \(status) must not trigger readback")
            XCTAssertEqual(fixture.keychain.itemCount, 1)
            XCTAssertEqual(fixture.keychain.storedSecret, secret)
            XCTAssertEqual(reference, initial.storedReference)
        }
    }

    func testDuplicateWithUnavailableReadbackNeverReportsSuccess() async throws {
        let fixture = Fixture()
        let secret = Data("duplicate-unreadable-secret".utf8)
        let input = fixture.input(secret: secret)
        let authorization = fixture.authorization(for: input, actions: [.store])
        _ = try await fixture.vault.vault(
            .store(input, protectionClass: .accountCredential),
            authorization: authorization
        )
        fixture.inputs.reinsertForRetry(secret, for: input.id)
        fixture.keychain.enqueueCopy(.status(errSecInteractionNotAllowed))

        do {
            _ = try await fixture.vault.vault(
                .store(input, protectionClass: .accountCredential),
                authorization: authorization
            )
            XCTFail("An unreadable duplicate must not produce a stored receipt")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unavailable)
            XCTAssertEqual(failure.backendCode, Int(errSecInteractionNotAllowed))
            XCTAssertFalse(String(describing: failure).contains(String(decoding: secret, as: UTF8.self)))
        }

        XCTAssertEqual(fixture.keychain.copyCount, 1)
        XCTAssertEqual(fixture.keychain.secretReadCount, 1)
        XCTAssertEqual(fixture.keychain.itemCount, 1)
        XCTAssertEqual(fixture.keychain.storedSecret, secret)
    }

    func testExplicitlyUncertainAddWithDifferentReadbackFailsIntegrityCheck() async throws {
        let fixture = Fixture()
        let submitted = Data("submitted-uncertain-secret".utf8)
        let committed = Data("different-committed-secret".utf8)
        let input = fixture.input(secret: submitted)
        fixture.keychain.enqueueAdd(.writeDifferentThenFail(committed, -7798))

        do {
            _ = try await fixture.vault.vault(
                .store(input, protectionClass: .accountCredential),
                authorization: fixture.authorization(for: input, actions: [.store])
            )
            XCTFail("An uncertain add is successful only after exact submitted-byte readback")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .integrityFailure)
            XCTAssertEqual(failure.backendCode, -7798)
            XCTAssertFalse(String(describing: failure).contains(String(decoding: submitted, as: UTF8.self)))
            XCTAssertFalse(String(describing: failure).contains(String(decoding: committed, as: UTF8.self)))
        }

        XCTAssertEqual(fixture.keychain.secretReadCount, 1)
        XCTAssertEqual(fixture.keychain.itemCount, 1)
        XCTAssertEqual(fixture.keychain.storedSecret, committed)
    }

    func testDuplicateStoreWithSameIdentityButDifferentContentFailsIntegrityCheck() async throws {
        let fixture = Fixture()
        let original = Data("original-content".utf8)
        let input = fixture.input(secret: original)
        let authorization = fixture.authorization(for: input, actions: [.store])
        let first = try await fixture.vault.vault(.store(input, protectionClass: .accountCredential), authorization: authorization)
        let reference = try XCTUnwrap(first.storedReference)

        fixture.inputs.reinsertForRetry(Data("different-content".utf8), for: input.id)
        do {
            _ = try await fixture.vault.vault(.store(input, protectionClass: .accountCredential), authorization: authorization)
            XCTFail("Matching metadata cannot confirm different secret bytes")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .integrityFailure)
            XCTAssertEqual(failure.backendCode, Int(errSecDuplicateItem))
        }

        XCTAssertEqual(fixture.keychain.itemCount, 1)
        XCTAssertEqual(fixture.keychain.storedSecret, original, "A mismatch must not overwrite or delete the existing item")
        XCTAssertEqual(reference.id, try XCTUnwrap(first.storedReference).id)
    }

    func testUnknownWriteThenIncompatibleDuplicateRemainsIntegrityFailure() async throws {
        let fixture = Fixture()
        let original = Data("uncertain-original".utf8)
        let input = fixture.input(secret: original)
        fixture.keychain.enqueueAdd(.writeThenFail(-7785))
        fixture.keychain.enqueueCopy(.status(errSecNotAvailable))
        let first = try await fixture.vault.vault(
            .store(input, protectionClass: .accountCredential),
            authorization: fixture.authorization(for: input, actions: [.store])
        )
        guard case .unknown = first.outcome else { return XCTFail("Unreadable uncertain write must remain unknown") }

        fixture.inputs.reinsertForRetry(Data("replacement-bytes".utf8), for: input.id)
        do {
            _ = try await fixture.vault.vault(
                .store(input, protectionClass: .accountCredential),
                authorization: fixture.authorization(for: input, actions: [.store])
            )
            XCTFail("Different bytes cannot reconcile the prior write")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .integrityFailure)
        }
        XCTAssertEqual(fixture.keychain.storedSecret, original)
        XCTAssertEqual(fixture.keychain.itemCount, 1)
    }

    func testConcurrentStoreClaimsForOneInputCreateOnlyOneWrite() async throws {
        let fixture = Fixture()
        let input = fixture.input(secret: Data("concurrent-one-shot-write".utf8))
        let authorization = fixture.authorization(for: input, actions: [.store])
        let vault = fixture.vault
        let gate = AsyncStartGate()

        func contender() -> Task<SyntheticClaimResult, Never> {
            Task {
                await gate.wait()
                do {
                    return .success(try await vault.vault(.store(input, protectionClass: .accountCredential), authorization: authorization))
                } catch let failure as Failure {
                    return .failure(failure)
                } catch {
                    return .unexpected
                }
            }
        }

        let first = contender()
        let second = contender()
        await gate.open()
        let results = await [first.value, second.value]
        XCTAssertEqual(results.filter { if case let .success(receipt) = $0 { receipt.storedReference != nil } else { false } }.count, 1)
        XCTAssertEqual(results.filter { if case let .failure(failure) = $0 { failure.code == .unavailable } else { false } }.count, 1)
        XCTAssertFalse(results.contains { if case .unexpected = $0 { true } else { false } })
        XCTAssertEqual(fixture.keychain.addCount, 1)
        XCTAssertEqual(fixture.keychain.itemCount, 1)
    }

    func testConcurrentIncompatibleWritesWithSharedReferenceCannotBothSucceed() async throws {
        let fixture = Fixture()
        let inputID = uuid(93_001)
        let firstSecret = Data("concurrent-first-secret".utf8)
        let secondSecret = Data("concurrent-second-secret".utf8)
        let firstInput = SecretInput(
            id: inputID,
            issuer: .appPresentation,
            intendedConsumer: .accounts,
            purpose: .accountCredential,
            operation: operationIdentity(93_010),
            scope: fixture.scope,
            generations: fixture.generations,
            deadline: fixture.deadline(1_000)
        )
        let secondInput = SecretInput(
            id: inputID,
            issuer: .appPresentation,
            intendedConsumer: .accounts,
            purpose: .accountCredential,
            operation: operationIdentity(93_020),
            scope: fixture.scope,
            generations: fixture.generations,
            deadline: fixture.deadline(1_000)
        )
        let keychain = FakeVaultKeychain(policy: ScopedVaultKeychainPolicy(serviceIdentifier: "com.example.tests.private-vault.v1"))
        let inputAccess = ConflictingInputAccess(values: [inputID: [firstSecret, secondSecret]])
        let vault = try ScopedVault(keychain: keychain, clock: fixture.clock, inputAccess: inputAccess, maximumBorrowDurationNanoseconds: 100)
        let firstAuthorization = fixture.authorization(for: firstInput, actions: [.store])
        let secondAuthorization = fixture.authorization(for: secondInput, actions: [.store])
        let gate = AsyncStartGate()

        func contender(_ input: SecretInput, authorization: VaultScope) -> Task<SyntheticClaimResult, Never> {
            Task {
                await gate.wait()
                do {
                    return .success(try await vault.vault(.store(input, protectionClass: .accountCredential), authorization: authorization))
                } catch let failure as Failure {
                    return .failure(failure)
                } catch {
                    return .unexpected
                }
            }
        }

        let first = contender(firstInput, authorization: firstAuthorization)
        let second = contender(secondInput, authorization: secondAuthorization)
        await gate.open()
        let results = await [first.value, second.value]
        XCTAssertEqual(results.filter { if case let .success(receipt) = $0 { receipt.storedReference != nil } else { false } }.count, 1)
        let failures = results.compactMap { result -> Failure? in
            if case let .failure(failure) = result { return failure }
            return nil
        }
        XCTAssertEqual(failures.count, 1)
        XCTAssertEqual(failures.first?.code, .integrityFailure)
        XCTAssertFalse(String(describing: failures.first as Any).contains(String(decoding: firstSecret, as: UTF8.self)))
        XCTAssertFalse(String(describing: failures.first as Any).contains(String(decoding: secondSecret, as: UTF8.self)))
        XCTAssertEqual(keychain.itemCount, 1)
        XCTAssertTrue([firstSecret, secondSecret].contains(keychain.storedSecret ?? Data()))
        XCTAssertFalse(results.contains { if case .unexpected = $0 { true } else { false } })
    }

    func testUnknownWriteCanBeReconciledByExactBytesOnRetry() async throws {
        let fixture = Fixture()
        let original = Data("retry-exact-content".utf8)
        let input = fixture.input(secret: original)
        fixture.keychain.enqueueAdd(.writeThenFail(-7786))
        fixture.keychain.enqueueCopy(.status(errSecNotAvailable))
        let first = try await fixture.vault.vault(
            .store(input, protectionClass: .accountCredential),
            authorization: fixture.authorization(for: input, actions: [.store])
        )
        guard case .unknown = first.outcome else { return XCTFail("First inaccessible reconciliation must remain unknown") }

        fixture.inputs.reinsertForRetry(original, for: input.id)
        let retry = try await fixture.vault.vault(
            .store(input, protectionClass: .accountCredential),
            authorization: fixture.authorization(for: input, actions: [.store])
        )
        XCTAssertNotNil(retry.storedReference)
        XCTAssertEqual(fixture.keychain.storedSecret, original)
    }

    func testCancellationAfterUncertainAddUsesReadbackEvidence() async throws {
        let fixture = Fixture()
        let input = fixture.input(secret: Data("cancel-after-write".utf8))
        fixture.keychain.enqueueAdd(.writeThenCancel(-7787))
        let vault = fixture.vault
        let keychain = fixture.keychain
        let authorization = fixture.authorization(for: input, actions: [.store])
        let task = Task.detached {
            try await vault.vault(
                .store(input, protectionClass: .accountCredential),
                authorization: authorization
            )
        }
        let receipt = try await task.value
        XCTAssertNotNil(receipt.storedReference, "A cancelled observer can receive success only when exact storage readback proves the effect")
        XCTAssertEqual(keychain.storedSecret, Data("cancel-after-write".utf8))

        let unavailableFixture = Fixture()
        let uncertainInput = unavailableFixture.input(secret: Data("cancelled-unreadable-write".utf8))
        unavailableFixture.keychain.enqueueAdd(.writeThenCancel(-7788))
        unavailableFixture.keychain.enqueueCopy(.status(errSecNotAvailable))
        let uncertainVault = unavailableFixture.vault
        let uncertainKeychain = unavailableFixture.keychain
        let uncertainAuthorization = unavailableFixture.authorization(for: uncertainInput, actions: [.store])
        let uncertainTask = Task.detached {
            try await uncertainVault.vault(
                .store(uncertainInput, protectionClass: .accountCredential),
                authorization: uncertainAuthorization
            )
        }
        let uncertainReceipt = try await uncertainTask.value
        guard case let .unknown(failure) = uncertainReceipt.outcome else {
            return XCTFail("Cancellation plus inaccessible readback cannot claim storage success")
        }
        XCTAssertEqual(failure.code, .unknownOutcome)
        XCTAssertNil(uncertainReceipt.storedReference)
        XCTAssertEqual(uncertainKeychain.itemCount, 1, "Unknown effect is not falsely rolled back")
    }

    func testCompletedBorrowCallbackAutomaticallyReleasesLeaseAndExplicitReleaseStaysIdempotent() async throws {
        let fixture = Fixture()
        let input = fixture.input(secret: Data("callback-owned-lifecycle".utf8))
        let stored = try await fixture.vault.vault(.store(input, protectionClass: .accountCredential), authorization: fixture.authorization(for: input, actions: [.store]))
        let reference = try XCTUnwrap(stored.storedReference)
        let auth = fixture.authorization(operation: input.operation, actions: [.borrow, .release], purposes: [.accountCredential])
        let firstBorrow = try await fixture.vault.vault(
            .borrow(reference, operation: input.operation, leaseDeadline: fixture.deadline(500)),
            authorization: auth
        )
        let firstLease = try XCTUnwrap(firstBorrow.borrowedLease)
        try await fixture.vault.withBorrowedSecret(firstLease, authorization: auth) { _ in }

        do {
            try await fixture.vault.withBorrowedSecret(firstLease, authorization: auth) { _ in
                XCTFail("A completed lease cannot be claimed again")
            }
            XCTFail("Completed lease must be stale")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
        let explicitRelease = try await fixture.vault.vault(.release(firstLease), authorization: auth)
        let repeatedRelease = try await fixture.vault.vault(.release(firstLease), authorization: auth)
        XCTAssertEqual(explicitRelease.releasedReference, reference)
        XCTAssertEqual(repeatedRelease.releasedReference, reference)

        fixture.clock.set(111)
        let secondBorrow = try await fixture.vault.vault(
            .borrow(reference, operation: input.operation, leaseDeadline: fixture.deadline(500)),
            authorization: auth
        )
        let secondLease = try XCTUnwrap(secondBorrow.borrowedLease)
        try await fixture.vault.withBorrowedSecret(secondLease, authorization: auth) { _ in }

        let removal = try await fixture.vault.vault(
            .remove(reference, operation: input.operation),
            authorization: fixture.authorization(operation: input.operation, actions: [.remove], purposes: [.accountCredential])
        )
        XCTAssertEqual(removal.removedReference, reference)
        let replacement = fixture.input(secret: Data("recreated-after-borrow".utf8))
        let recreated = try await fixture.vault.vault(
            .store(replacement, protectionClass: .accountCredential),
            authorization: fixture.authorization(for: replacement, actions: [.store])
        )
        XCTAssertNotEqual(recreated.storedReference, reference)
    }

    func testThrowingBorrowCallbackAutomaticallyReleasesLease() async throws {
        let fixture = Fixture()
        let input = fixture.input(secret: Data("throwing-callback".utf8))
        let stored = try await fixture.vault.vault(.store(input, protectionClass: .accountCredential), authorization: fixture.authorization(for: input, actions: [.store]))
        let reference = try XCTUnwrap(stored.storedReference)
        let auth = fixture.authorization(operation: input.operation, actions: [.borrow, .release], purposes: [.accountCredential])
        let borrowed = try await fixture.vault.vault(.borrow(reference, operation: input.operation, leaseDeadline: fixture.deadline(500)), authorization: auth)
        let lease = try XCTUnwrap(borrowed.borrowedLease)

        do {
            try await fixture.vault.withBorrowedSecret(lease, authorization: auth) { _ in throw SyntheticInputError.alreadyConsumed }
            XCTFail("A failed consumer effect remains unknown")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unknownOutcome)
        }
        let next = try await fixture.vault.vault(.borrow(reference, operation: input.operation, leaseDeadline: fixture.deadline(500)), authorization: auth)
        XCTAssertNotNil(next.borrowedLease, "A throwing callback must not retain the completed lease slot")
    }

    func testHundredsOfCompletedBorrowLeasesDoNotExhaustCapacity() async throws {
        let fixture = Fixture()
        let input = fixture.input(secret: Data("bounded-lease-lifecycle".utf8))
        let stored = try await fixture.vault.vault(.store(input, protectionClass: .accountCredential), authorization: fixture.authorization(for: input, actions: [.store]))
        let reference = try XCTUnwrap(stored.storedReference)
        let auth = fixture.authorization(operation: input.operation, actions: [.borrow, .release], purposes: [.accountCredential])

        for _ in 0..<520 {
            let borrowed = try await fixture.vault.vault(.borrow(reference, operation: input.operation, leaseDeadline: fixture.deadline(500)), authorization: auth)
            let lease = try XCTUnwrap(borrowed.borrowedLease)
            try await fixture.vault.withBorrowedSecret(lease, authorization: auth) { _ in }
        }
        XCTAssertEqual(fixture.keychain.itemCount, 1)
    }

    func testExpiredAvailableLeasesArePrunedBeforeTheCapacityLimitRejectsNewWork() async throws {
        let fixture = Fixture()
        var references: [SecretRef] = []
        for index in 0..<512 {
            let input = fixture.input(secret: Data("expire-capacity-\(index)".utf8))
            let stored = try await fixture.vault.vault(
                .store(input, protectionClass: .accountCredential),
                authorization: fixture.authorization(for: input, actions: [.store])
            )
            let reference = try XCTUnwrap(stored.storedReference)
            references.append(reference)
            let authorization = fixture.authorization(operation: input.operation, actions: [.borrow], purposes: [.accountCredential])
            let borrow = try await fixture.vault.vault(
                .borrow(reference, operation: input.operation, leaseDeadline: fixture.deadline(10)),
                authorization: authorization
            )
            XCTAssertNotNil(borrow.borrowedLease)
        }

        let newInput = fixture.input(secret: Data("after-expired-capacity".utf8))
        let newStored = try await fixture.vault.vault(
            .store(newInput, protectionClass: .accountCredential),
            authorization: fixture.authorization(for: newInput, actions: [.store])
        )
        let newReference = try XCTUnwrap(newStored.storedReference)
        let newAuthorization = fixture.authorization(operation: newInput.operation, actions: [.borrow], purposes: [.accountCredential])
        do {
            _ = try await fixture.vault.vault(
                .borrow(newReference, operation: newInput.operation, leaseDeadline: fixture.deadline(500)),
                authorization: newAuthorization
            )
            XCTFail("The active-lease bound must reject a new lease before expiration")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unavailable)
        }

        fixture.clock.set(21)
        let recovered = try await fixture.vault.vault(
            .borrow(newReference, operation: newInput.operation, leaseDeadline: fixture.deadline(500)),
            authorization: newAuthorization
        )
        XCTAssertNotNil(recovered.borrowedLease, "Deterministic pruning must reclaim all expired available leases")
        XCTAssertEqual(references.count, 512)
    }

    func testUnknownAddWithoutReadableReconciliationIsNotReportedAsStored() async throws {
        let fixture = Fixture()
        fixture.keychain.enqueueAdd(.writeThenFail(-7784))
        fixture.keychain.enqueueCopy(.status(errSecNotAvailable))
        let input = fixture.input(secret: Data("unknown-outcome-secret".utf8))
        let result = try await fixture.vault.vault(
            .store(input, protectionClass: .accountCredential),
            authorization: fixture.authorization(for: input, actions: [.store])
        )
        guard case let .unknown(failure) = result.outcome else { return XCTFail("Unreconciled Keychain mutation must remain unknown") }
        XCTAssertEqual(failure.code, .unknownOutcome)
        XCTAssertNil(result.storedReference)
    }

    func testExpiredBorrowCannotBeClaimedButCanStillBeReleased() async throws {
        let fixture = Fixture()
        let input = fixture.input(secret: Data("expiring-secret".utf8))
        let stored = try await fixture.vault.vault(.store(input, protectionClass: .accountCredential), authorization: fixture.authorization(for: input, actions: [.store]))
        let reference = try XCTUnwrap(stored.storedReference)
        let leaseAuth = fixture.authorization(operation: input.operation, actions: [.borrow, .release], purposes: [.accountCredential], deadline: fixture.deadline(1_000))
        let borrow = try await fixture.vault.vault(
            .borrow(reference, operation: input.operation, leaseDeadline: fixture.deadline(10)),
            authorization: leaseAuth
        )
        let lease = try XCTUnwrap(borrow.borrowedLease)
        fixture.clock.set(20)
        do {
            try await fixture.vault.withBorrowedSecret(lease, authorization: leaseAuth) { _ in XCTFail("Expired lease must not lend bytes") }
            XCTFail("Expired lease should be rejected")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .deadlineExceeded)
        }
        let released = try await fixture.vault.vault(.release(lease), authorization: leaseAuth)
        XCTAssertEqual(released.releasedReference, reference)
    }

    func testCancellationDuringBorrowPreservesUnknownConsumerOutcome() async throws {
        let fixture = Fixture()
        let input = fixture.input(secret: Data("cancel-during-borrow".utf8))
        let stored = try await fixture.vault.vault(.store(input, protectionClass: .accountCredential), authorization: fixture.authorization(for: input, actions: [.store]))
        let reference = try XCTUnwrap(stored.storedReference)
        let auth = fixture.authorization(operation: input.operation, actions: [.borrow, .release], purposes: [.accountCredential])
        let borrow = try await fixture.vault.vault(.borrow(reference, operation: input.operation, leaseDeadline: fixture.deadline(500)), authorization: auth)
        let lease = try XCTUnwrap(borrow.borrowedLease)
        let vault = fixture.vault
        let task = Task {
            try await vault.withBorrowedSecret(lease, authorization: auth) { _ in
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        do {
            try await task.value
            XCTFail("Cancellation during the scoped call cannot claim rollback")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unknownOutcome)
            XCTAssertEqual(failure.effectCertainty, .unknown)
            XCTAssertEqual(failure.recoveryAction, .reconcileEffect)
        }
        let retry = try await vault.vault(.borrow(reference, operation: input.operation, leaseDeadline: fixture.deadline(500)), authorization: auth)
        XCTAssertNotNil(retry.borrowedLease, "Callback cancellation must finalize its consumed lease")
        _ = try await vault.vault(.release(lease), authorization: auth)
    }

    func testDeadlineExpiryDuringBorrowReturnsUnknownAndFinalizesLease() async throws {
        let fixture = Fixture()
        let input = fixture.input(secret: Data("deadline-during-borrow".utf8))
        let stored = try await fixture.vault.vault(.store(input, protectionClass: .accountCredential), authorization: fixture.authorization(for: input, actions: [.store]))
        let reference = try XCTUnwrap(stored.storedReference)
        let auth = fixture.authorization(operation: input.operation, actions: [.borrow, .release], purposes: [.accountCredential])
        let borrow = try await fixture.vault.vault(.borrow(reference, operation: input.operation, leaseDeadline: fixture.deadline(5)), authorization: auth)
        let lease = try XCTUnwrap(borrow.borrowedLease)
        let vault = fixture.vault
        let gate = SynchronousGate()
        let observedBytes = LockedValue<[String]>([])
        let borrower = Task.detached {
            try await vault.withBorrowedSecret(lease, authorization: auth) { bytes in
                let beforeWait = String(decoding: bytes, as: UTF8.self)
                gate.enterAndWait()
                let afterWait = String(decoding: bytes, as: UTF8.self)
                observedBytes.value = [beforeWait, afterWait]
            }
        }
        guard await XCTWaiter.fulfillment(of: [gate.entered], timeout: 5) == .completed else {
            gate.open()
            borrower.cancel()
            _ = await borrower.result
            return XCTFail("Borrow callback must stay active at the expiry boundary")
        }
        fixture.clock.set(20)
        let requestStarted = XCTestExpectation(description: "The competing borrower is ready to request a lease")
        let competingDeadline = fixture.deadline(500)
        let competingBorrow = Task.detached {
            requestStarted.fulfill()
            return try await vault.vault(
                .borrow(reference, operation: input.operation, leaseDeadline: competingDeadline),
                authorization: auth
            )
        }
        guard await XCTWaiter.fulfillment(of: [requestStarted], timeout: 5) == .completed else {
            gate.open()
            borrower.cancel()
            competingBorrow.cancel()
            _ = await borrower.result
            _ = await competingBorrow.result
            return XCTFail("The competing borrow request must start")
        }
        gate.open()
        do {
            try await borrower.value
            XCTFail("A borrow that expires while its consumer runs cannot report a confirmed completion")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unknownOutcome)
            XCTAssertEqual(failure.effectCertainty, .unknown)
            XCTAssertEqual(failure.recoveryAction, .reconcileEffect)
        }
        XCTAssertEqual(observedBytes.value, ["deadline-during-borrow", "deadline-during-borrow"], "The borrow buffer must remain valid until callback return")
        let next = try await competingBorrow.value
        let nextLease = try XCTUnwrap(next.borrowedLease, "Expired active callbacks are finalized before a waiting claim is admitted")
        try await fixture.vault.withBorrowedSecret(nextLease, authorization: auth) { _ in }
        let released = try await fixture.vault.vault(.release(lease), authorization: fixture.authorization(operation: input.operation, actions: [.release], purposes: [.accountCredential], deadline: fixture.deadline(500)))
        XCTAssertEqual(released.releasedReference, reference)
    }

    func testBorrowReadFailureAutomaticallyFinalizesClaimedLease() async throws {
        let fixture = Fixture()
        let input = fixture.input(secret: Data("borrow-read-failure".utf8))
        let stored = try await fixture.vault.vault(.store(input, protectionClass: .accountCredential), authorization: fixture.authorization(for: input, actions: [.store]))
        let reference = try XCTUnwrap(stored.storedReference)
        let auth = fixture.authorization(operation: input.operation, actions: [.borrow, .release], purposes: [.accountCredential])
        let borrowed = try await fixture.vault.vault(.borrow(reference, operation: input.operation, leaseDeadline: fixture.deadline(500)), authorization: auth)
        let lease = try XCTUnwrap(borrowed.borrowedLease)
        fixture.keychain.enqueueCopy(.status(errSecNotAvailable))

        do {
            try await fixture.vault.withBorrowedSecret(lease, authorization: auth) { _ in }
            XCTFail("An inaccessible Keychain item cannot lend bytes")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unavailable)
        }
        let next = try await fixture.vault.vault(.borrow(reference, operation: input.operation, leaseDeadline: fixture.deadline(500)), authorization: auth)
        XCTAssertNotNil(next.borrowedLease, "A terminal read failure must not leave a spent mapping behind")
    }

    func testTransferInputIsConsumedWithoutReturningSecretBytes() async throws {
        let fixture = Fixture()
        let input = fixture.input(secret: Data("synthetic-transfer-payload".utf8), owner: .accountTransfer, purpose: .accountTransfer, issuer: .appPresentation)
        let protected = try ProtectedTransferInput(input: input)
        let auth = fixture.authorization(for: input, owner: .accountTransfer, actions: [.consumeTransferInput], purposes: [.accountTransfer])
        let receipt = try await fixture.vault.vault(.consumeTransferInput(protected), authorization: auth)
        guard case .transferInputConsumed = receipt.outcome else { return XCTFail("Expected opaque consumption receipt") }
        XCTAssertFalse(String(describing: receipt).contains("synthetic-transfer-payload"))
        XCTAssertEqual(fixture.transferAccess.consumedIDs, [input.id])
        XCTAssertEqual(fixture.transferConsumer.payloads.value, ["synthetic-transfer-payload"])
    }

    func testWrongIssuerAndInvalidProtectionClassAreRejectedBeforeWriting() async throws {
        let fixture = Fixture()
        let input = fixture.input(secret: Data("must-not-store".utf8), issuer: .diagnostics, sourceIssuer: .appPresentation)
        do {
            _ = try await fixture.vault.vault(.store(input, protectionClass: .accountCredential), authorization: fixture.authorization(for: input, actions: [.store]))
            XCTFail("An unapproved issuer cannot submit account credentials")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .userRejected)
        }
        let mismatched = fixture.input(secret: Data("wrong-class".utf8))
        do {
            _ = try await fixture.vault.vault(.store(mismatched, protectionClass: .signingKey), authorization: fixture.authorization(for: mismatched, actions: [.store]))
            XCTFail("Purpose and protection class must match")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .userRejected)
        }
        XCTAssertEqual(fixture.keychain.addCount, 0)
    }

    func testTransferConsumerFailureIsUnknownAndInputCannotBeReplayed() async throws {
        let fixture = Fixture()
        let input = fixture.input(secret: Data("uncertain-transfer".utf8), owner: .accountTransfer, purpose: .accountTransfer)
        let protected = try ProtectedTransferInput(input: input)
        fixture.transferConsumer.shouldFail = true
        let auth = fixture.authorization(for: input, owner: .accountTransfer, actions: [.consumeTransferInput], purposes: [.accountTransfer])
        let result = try await fixture.vault.vault(.consumeTransferInput(protected), authorization: auth)
        guard case let .unknown(failure) = result.outcome else { return XCTFail("Failed transfer consumer must retain uncertainty") }
        XCTAssertEqual(failure.code, .unknownOutcome)
        XCTAssertTrue(fixture.transferAccess.consumedIDs.contains(input.id))
    }

    func testRealHostKeychainUsesIsolatedSyntheticItemWhenAvailable() async throws {
        #if os(macOS)
        let clock = TestClock(10)
        let inputs = TestInputAccess()
        let secret = Data("host-keychain-synthetic-039".utf8)
        let service = "com.bystore.tests.pst0002.\(UUID().uuidString.lowercased())"
        defer {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
                kSecUseDataProtectionKeychain as String: kCFBooleanTrue as Any
            ]
            _ = SecItemDelete(query as CFDictionary)
        }
        let operation = operationIdentity(39)
        let scope = try Scope(installationID: InstallationID(uuid(1)), accountID: AccountID(uuid(2)))
        let generations = ContextGenerations(account: AccountGeneration(rawValue: 3))
        let input = SecretInput(
            id: UUID(), issuer: .appPresentation, intendedConsumer: .accounts, purpose: .accountCredential,
            operation: operation, scope: scope, generations: generations,
            deadline: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 10_000))
        )
        inputs.insert(secret, for: input.id)
        let vault = try ScopedVault(realKeychainServiceIdentifier: service, clock: clock, inputAccess: inputs)
        let storeAuth = try VaultScope(owner: .accounts, operation: operation, scope: scope, generations: generations, allowedActions: [.store, .borrow, .release, .remove], allowedPurposes: [.accountCredential], deadline: input.deadline)
        do {
            let stored = try await vault.vault(.store(input, protectionClass: .accountCredential), authorization: storeAuth)
            guard case let .stored(value) = stored.outcome else {
                if case let .unknown(failure) = stored.outcome {
                    throw XCTSkip("Host Keychain write outcome is not independently readable: \(failure.code.rawValue) (\(failure.backendCode.map(String.init) ?? "no-status"))")
                }
                throw XCTSkip("Host Keychain returned a non-store result")
            }
            let borrow = try await vault.vault(.borrow(value, operation: operation, leaseDeadline: input.deadline), authorization: storeAuth)
            guard case let .borrowed(lease) = borrow.outcome else {
                throw XCTSkip("Host Keychain did not produce a borrow lease")
            }
            try await vault.withBorrowedSecret(lease, authorization: storeAuth) { bytes in
                XCTAssertEqual(String(decoding: bytes, as: UTF8.self), String(decoding: secret, as: UTF8.self))
            }
            _ = try await vault.vault(.release(lease), authorization: storeAuth)
            _ = try await vault.vault(.remove(value, operation: operation), authorization: storeAuth)
        } catch let failure as Failure {
            throw XCTSkip("Host Security Keychain is unavailable for isolated synthetic integration: \(failure.code.rawValue) (\(failure.backendCode.map(String.init) ?? "no-status"))")
        }
        #else
        throw XCTSkip("Actual Security host integration is macOS-only; iOS protection remains device qualification")
        #endif
    }
}

private extension VaultReceipt {
    var storedReference: SecretRef? {
        guard case let .stored(value) = outcome else { return nil }
        return value
    }

    var borrowedLease: VaultBorrowLease? {
        guard case let .borrowed(value) = outcome else { return nil }
        return value
    }

    var releasedReference: SecretRef? {
        guard case let .released(value) = outcome else { return nil }
        return value
    }

    var removedReference: SecretRef? {
        guard case let .removed(value) = outcome else { return nil }
        return value
    }
}

private final class Fixture {
    let clock = TestClock(10)
    let keychain: FakeVaultKeychain
    let inputs = TestInputAccess()
    let transferAccess = TestTransferInputAccess()
    let transferConsumer = TestTransferInputConsumer()
    let referenceAuthority = TestReferenceAuthority()
    let vault: ScopedVault
    let scope: Scope
    let generations: ContextGenerations
    private var nextInputID = 100

    init() {
        keychain = FakeVaultKeychain(policy: ScopedVaultKeychainPolicy(serviceIdentifier: "com.example.tests.private-vault.v1"))
        scope = try! Scope(installationID: InstallationID(uuid(10)), accountID: AccountID(uuid(20)), deviceID: DeviceID(uuid(30)))
        generations = ContextGenerations(account: AccountGeneration(rawValue: 40), device: DeviceGeneration(rawValue: 50))
        vault = try! ScopedVault(
            keychain: keychain,
            clock: clock,
            inputAccess: inputs,
            transferInputAccess: transferAccess,
            transferInputConsumer: transferConsumer,
            referenceAuthority: referenceAuthority,
            maximumBorrowDurationNanoseconds: 100
        )
    }

    func input(
        secret: Data,
        owner: ProtectedValueOwner = .accounts,
        purpose: ProtectedValuePurpose = .accountCredential,
        issuer: ProtectedValueOwner = .appPresentation,
        sourceIssuer: ProtectedValueOwner? = nil,
        scope: Scope? = nil,
        generations: ContextGenerations? = nil,
        operation: OperationIdentity? = nil,
        namespace: VaultNamespaceBinding? = nil
    ) -> SecretInput {
        nextInputID += 1
        let id = uuid(nextInputID)
        let inputOperation = operation ?? operationIdentity(nextInputID + 1_000)
        let inputScope: Scope
        if let scope {
            inputScope = scope
        } else if purpose == .providerState {
            inputScope = try! Scope(installationID: self.scope.installationID, accountID: self.scope.accountID)
        } else {
            inputScope = self.scope
        }
        let inputGenerations: ContextGenerations
        if let generations {
            inputGenerations = generations
        } else if purpose == .providerState {
            inputGenerations = ContextGenerations(account: self.generations.account)
        } else {
            inputGenerations = self.generations
        }
        let providerNamespace: VaultNamespaceBinding? = {
            guard purpose == .providerState else { return nil }
            let providerOwner: ProviderStateOwner
            if let accountID = inputScope.accountID {
                providerOwner = .account(accountID)
            } else {
                providerOwner = .loginAttempt(inputOperation.attemptID)
            }
            return .provider(ProviderStateKey(
                installationID: inputScope.installationID,
                owner: providerOwner,
                providerID: ProviderID(rawValue: "provider-default"),
                configurationRevision: ProviderConfigurationRevision(rawValue: 1)
            ))
        }()
        let value = SecretInput(
            id: id,
            issuer: issuer,
            intendedConsumer: owner,
            purpose: purpose,
            operation: inputOperation,
            scope: inputScope,
            generations: inputGenerations,
            deadline: deadline(10_000)
        )
        inputs.insert(secret, for: id, issuer: sourceIssuer ?? issuer, namespace: namespace ?? providerNamespace)
        if owner == .accountTransfer { transferAccess.insert(secret, for: id) }
        return value
    }

    func authorization(
        owner: ProtectedValueOwner = .accounts,
        operation: OperationIdentity,
        actions: Set<VaultAction>,
        purposes: Set<ProtectedValuePurpose> = [.accountCredential],
        deadline: MonotonicDeadline? = nil,
        scope: Scope? = nil,
        generations: ContextGenerations? = nil
    ) -> VaultScope {
        try! VaultScope(owner: owner, operation: operation, scope: scope ?? self.scope, generations: generations ?? self.generations, allowedActions: actions, allowedPurposes: purposes, deadline: deadline ?? self.deadline(10_000))
    }

    func authorization(for input: SecretInput, owner: ProtectedValueOwner? = nil, actions: Set<VaultAction>, purposes: Set<ProtectedValuePurpose>? = nil, deadline: MonotonicDeadline? = nil) -> VaultScope {
        authorization(
            owner: owner ?? input.intendedConsumer,
            operation: input.operation,
            actions: actions,
            purposes: purposes ?? [input.purpose],
            deadline: deadline ?? input.deadline,
            scope: input.scope,
            generations: input.generations
        )
    }

    func deadline(_ offset: UInt64) -> MonotonicDeadline {
        MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: clock.now().uptimeNanoseconds + offset))
    }

}

private final class TestClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt64

    init(_ value: UInt64) { self.value = value }

    func now() -> MonotonicInstant {
        lock.lock(); defer { lock.unlock() }
        return MonotonicInstant(uptimeNanoseconds: value)
    }

    func set(_ value: UInt64) {
        lock.lock(); defer { lock.unlock() }
        self.value = value
    }
}

private final class FakeVaultKeychain: ScopedVaultKeychainClient, @unchecked Sendable {
    enum AddFault {
        case failBefore(OSStatus)
        case writeThenFail(OSStatus)
        case writeThenCancel(OSStatus)
        case writeDifferentThenFail(Data, OSStatus)
    }
    enum DeleteFault { case failBefore(OSStatus); case removeThenFail(OSStatus) }
    enum CopyFault { case status(OSStatus) }

    let policy: ScopedVaultKeychainPolicy
    private let lock = NSRecursiveLock()
    private var records: [String: ScopedVaultKeychainRecord] = [:]
    private var addFaults: [AddFault] = []
    private var deleteFaults: [DeleteFault] = []
    private var copyFaults: [CopyFault] = []
    private var nextCopyAfterDelete: OSStatus?
    private(set) var addCount = 0
    private(set) var copyCount = 0
    private(set) var secretReadCount = 0
    private var launchStatus: OSStatus?
    private var dataAvailableForLaunch = true
    private var changeProtectionDuringLaunchRead = false
    private var launchProtectionEpoch: UInt64 = 0
    private var launchQueryCount = 0

    init(policy: ScopedVaultKeychainPolicy) { self.policy = policy }

    var launchQueries: Int { lock.withLock { launchQueryCount } }
    var protectionEpoch: UInt64 { lock.withLock { launchProtectionEpoch } }

    @MainActor func launchProtectedDataAvailable() -> Bool { lock.withLock { dataAvailableForLaunch } }

    func setLaunchPresence(_ status: OSStatus, protectedDataAvailable: Bool = true, changeProtectionDuringRead: Bool = false) {
        lock.withLock {
            launchStatus = status
            dataAvailableForLaunch = protectedDataAvailable
            changeProtectionDuringLaunchRead = changeProtectionDuringRead
        }
    }

    func launchPresenceStatus() -> OSStatus {
        lock.withLock {
            launchQueryCount += 1
            if changeProtectionDuringLaunchRead { launchProtectionEpoch += 1 }
            return launchStatus ?? (records.isEmpty ? errSecItemNotFound : errSecSuccess)
        }
    }

    var itemCount: Int {
        lock.lock(); defer { lock.unlock() }
        return records.count
    }

    var storedSecret: Data? {
        lock.lock(); defer { lock.unlock() }
        return records.values.first?.secret.map(Data.init)
    }

    func enqueueAdd(_ fault: AddFault) { lock.lock(); addFaults.append(fault); lock.unlock() }
    func enqueueDelete(_ fault: DeleteFault) { lock.lock(); deleteFaults.append(fault); lock.unlock() }
    func enqueueCopy(_ fault: CopyFault) { lock.lock(); copyFaults.append(fault); lock.unlock() }
    func failNextCopyAfterDelete(_ status: OSStatus) { lock.lock(); nextCopyAfterDelete = status; lock.unlock() }

    func add(account: String, metadata: Data, secret: UnsafeRawBufferPointer) -> ScopedVaultKeychainAddResult {
        lock.lock(); defer { lock.unlock() }
        addCount += 1
        let fault = addFaults.isEmpty ? nil : addFaults.removeFirst()
        if case let .failBefore(status)? = fault { return .status(status) }
        guard records[account] == nil else { return .status(errSecDuplicateItem) }
        let bytes = secret.baseAddress.map { Data(bytes: $0, count: secret.count) } ?? Data()
        records[account] = ScopedVaultKeychainRecord(metadata: Data(metadata), secret: bytes, attributes: attributes(account: account))
        if case let .writeThenFail(status)? = fault { return .uncertainAfterPossibleCommit(status) }
        if case let .writeDifferentThenFail(replacement, status)? = fault {
            records[account] = ScopedVaultKeychainRecord(metadata: Data(metadata), secret: replacement, attributes: attributes(account: account))
            return .uncertainAfterPossibleCommit(status)
        }
        if case let .writeThenCancel(status)? = fault {
            withUnsafeCurrentTask { $0?.cancel() }
            return .uncertainAfterPossibleCommit(status)
        }
        return .status(errSecSuccess)
    }

    func copy(account: String, includeSecret: Bool) -> ScopedVaultKeychainResult {
        lock.lock(); defer { lock.unlock() }
        copyCount += 1
        if includeSecret { secretReadCount += 1 }
        if !copyFaults.isEmpty {
            switch copyFaults.removeFirst() {
            case let .status(status): return .failure(status)
            }
        }
        guard let item = records[account] else { return .failure(errSecItemNotFound) }
        return .success(ScopedVaultKeychainRecord(
            metadata: Data(item.metadata),
            secret: includeSecret ? item.secret.map(Data.init) : nil,
            attributes: item.attributes
        ))
    }

    func delete(account: String) -> OSStatus {
        lock.lock(); defer { lock.unlock() }
        let fault = deleteFaults.isEmpty ? nil : deleteFaults.removeFirst()
        if case let .failBefore(status)? = fault { return status }
        guard records.removeValue(forKey: account) != nil else { return errSecItemNotFound }
        if case let .removeThenFail(status)? = fault {
            if let nextCopyAfterDelete {
                copyFaults.insert(.status(nextCopyAfterDelete), at: 0)
                self.nextCopyAfterDelete = nil
            }
            return status
        }
        return errSecSuccess
    }

    func corruptMetadata(for reference: SecretRef) {
        lock.lock(); defer { lock.unlock() }
        guard let key = records.keys.first(where: { _ in true }), let existing = records[key] else { return }
        // Corruption is injected into the sole fixture item; the query still targets the same account.
        records[key] = ScopedVaultKeychainRecord(metadata: Data("not-json".utf8), secret: existing.secret, attributes: existing.attributes)
    }

    func corruptAccessibility() {
        lock.lock(); defer { lock.unlock() }
        guard let key = records.keys.first, let existing = records[key] else { return }
        let attributes = existing.attributes
        records[key] = ScopedVaultKeychainRecord(
            metadata: existing.metadata,
            secret: existing.secret,
            attributes: ScopedVaultKeychainAttributes(
                itemClass: attributes.itemClass,
                serviceIdentifier: attributes.serviceIdentifier,
                account: attributes.account,
                accessibility: "AfterFirstUnlock",
                synchronizable: false,
                accessGroup: attributes.accessGroup
            )
        )
    }

    private func attributes(account: String) -> ScopedVaultKeychainAttributes {
        ScopedVaultKeychainAttributes(
            itemClass: kSecClassGenericPassword as String,
            serviceIdentifier: policy.serviceIdentifier,
            account: account,
            accessibility: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String,
            synchronizable: false,
            accessGroup: nil
        )
    }
}

private final class TestInputAccess: VaultSecretInputAccess, @unchecked Sendable {
    private let lock = NSRecursiveLock()
    private var values: [UUID: Data] = [:]
    private var namespaces: [UUID: VaultNamespaceBinding] = [:]
    private var issuers: [UUID: ProtectedValueOwner] = [:]
    private var consumed: Set<UUID> = []
    var cancelNextClaim = false

    func insert(_ bytes: Data, for id: UUID, issuer: ProtectedValueOwner = .appPresentation, namespace: VaultNamespaceBinding? = nil) {
        lock.lock(); values[id] = Data(bytes); issuers[id] = issuer; namespaces[id] = namespace; lock.unlock()
    }

    func reinsertForRetry(_ bytes: Data, for id: UUID) {
        lock.lock()
        values[id] = Data(bytes)
        consumed.remove(id)
        lock.unlock()
    }

    func withSecretInput(
        _ input: SecretInput,
        authorization: VaultScope,
        at now: MonotonicInstant,
        using body: (UnsafeRawBufferPointer, VaultInputBinding) throws -> Void
    ) throws {
        lock.lock(); defer { lock.unlock() }
        if cancelNextClaim { cancelNextClaim = false; throw CancellationError() }
        guard !consumed.contains(input.id), let data = values[input.id] else { throw SyntheticInputError.alreadyConsumed }
        try input.validate(issuer: input.issuer, consumer: authorization.owner, purpose: input.purpose, operation: authorization.operation, scope: authorization.scope, generations: authorization.generations, at: now)
        try data.withUnsafeBytes { bytes in
            try body(bytes, VaultInputBinding(issuer: issuers[input.id] ?? input.issuer, namespace: namespaces[input.id]))
        }
        consumed.insert(input.id)
        values.removeValue(forKey: input.id)
        namespaces.removeValue(forKey: input.id)
    }
}

/// Adversarial owner fixture that issues two concurrent one-shot slots with the same opaque
/// identity but incompatible payloads, exercising the vault's serialized duplicate-write path.
private final class ConflictingInputAccess: VaultSecretInputAccess, @unchecked Sendable {
    private let lock = NSRecursiveLock()
    private var pending: [UUID: [Data]]

    init(values: [UUID: [Data]]) { pending = values }

    func withSecretInput(
        _ input: SecretInput,
        authorization: VaultScope,
        at now: MonotonicInstant,
        using body: (UnsafeRawBufferPointer, VaultInputBinding) throws -> Void
    ) throws {
        lock.lock(); defer { lock.unlock() }
        guard var candidates = pending[input.id], !candidates.isEmpty else { throw SyntheticInputError.alreadyConsumed }
        try input.validate(issuer: input.issuer, consumer: authorization.owner, purpose: input.purpose, operation: authorization.operation, scope: authorization.scope, generations: authorization.generations, at: now)
        let candidate = candidates.removeFirst()
        pending[input.id] = candidates
        try candidate.withUnsafeBytes { bytes in
            try body(bytes, VaultInputBinding(issuer: input.issuer))
        }
    }
}

private final class TestTransferInputAccess: VaultTransferInputAccess, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [UUID: Data] = [:]
    private var consumed = Set<UUID>()

    func insert(_ bytes: Data, for id: UUID) { lock.lock(); values[id] = Data(bytes); lock.unlock() }
    var consumedIDs: Set<UUID> { lock.lock(); defer { lock.unlock() }; return consumed }

    func withTransferInput(
        _ input: ProtectedTransferInput,
        authorization: VaultScope,
        at now: MonotonicInstant,
        using body: (UnsafeRawBufferPointer) throws -> Void
    ) throws {
        lock.lock(); defer { lock.unlock() }
        guard !consumed.contains(input.id), let data = values[input.id] else { throw SyntheticInputError.alreadyConsumed }
        try input.validate(operation: authorization.operation, scope: authorization.scope, generations: authorization.generations, at: now)
        consumed.insert(input.id)
        values.removeValue(forKey: input.id)
        try data.withUnsafeBytes(body)
    }
}

private final class TestTransferInputConsumer: VaultTransferInputConsumer, @unchecked Sendable {
    let payloads = LockedValue<[String]>([])
    var shouldFail = false

    func consume(_ bytes: UnsafeRawBufferPointer, input: ProtectedTransferInput, authorization: VaultScope) throws {
        payloads.value.append(String(decoding: bytes, as: UTF8.self))
        if shouldFail { throw SyntheticInputError.alreadyConsumed }
    }
}

private final class TestReferenceAuthority: VaultReferenceAuthority, @unchecked Sendable {
    private let lock = NSLock()
    private var expected: [UUID: VaultNamespaceBinding] = [:]

    func setExpected(_ binding: VaultNamespaceBinding, for referenceID: UUID) {
        lock.lock(); defer { lock.unlock() }
        expected[referenceID] = binding
    }

    func expectedNamespaceBinding(for authorization: VaultScope, reference: SecretRef) throws -> VaultNamespaceBinding? {
        lock.lock(); defer { lock.unlock() }
        return expected[reference.id]
    }
}

private final class LockedValue<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); defer { lock.unlock() }; stored = newValue }
    }
}

private final class SynchronousGate: Sendable {
    let entered = XCTestExpectation(description: "The borrow callback has entered")
    private let release = DispatchSemaphore(value: 0)

    func enterAndWait() {
        entered.fulfill()
        XCTAssertEqual(release.wait(timeout: .now() + 5), .success)
    }

    func open() { release.signal() }
}

private enum SyntheticInputError: Error { case alreadyConsumed }

private enum SyntheticClaimResult: Sendable {
    case success(VaultReceipt)
    case failure(Failure)
    case unexpected
}

private enum SyntheticRaceResult: Sendable {
    case borrowed(VaultReceipt)
    case stored(VaultReceipt)
    case failure(Failure)
    case unexpected
}

private actor AsyncStartGate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !opened else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        guard !opened else { return }
        opened = true
        let pending = waiters
        waiters.removeAll(keepingCapacity: false)
        pending.forEach { $0.resume() }
    }
}

private func operationIdentity(_ value: Int) -> OperationIdentity {
    OperationIdentity(operationID: OperationID(uuid(value)), attemptID: AttemptID(uuid(value + 1)))
}

private func uuid(_ value: Int) -> UUID {
    UUID(uuidString: String(format: "00000000-0000-4000-8000-%012x", value))!
}
