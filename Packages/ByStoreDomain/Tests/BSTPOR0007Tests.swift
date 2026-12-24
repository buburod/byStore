import Foundation
import XCTest
@_spi(PortalTransport) @testable import ByStoreDomain

final class BSTPOR0007Tests: XCTestCase {
    func testPublicValuesAreBoundedSendableAndExternalFakeConforms() throws {
        let fixture = Fixture()
        let session = try fixture.session(purpose: .portalRead)
        let query = try fixture.query()
        let snapshot = try fixture.snapshot()
        let team = try fixture.teamDescriptor()
        let fake: any PortalPort = SyntheticPortalPort(fixture: fixture, lastGood: snapshot)

        XCTAssertNoThrow(try query.validate(session: session, at: fixture.now))
        XCTAssertNoThrow(try snapshot.validate(query: query, session: session, at: fixture.now))
        XCTAssertNoThrow(try team.validate(session: session, at: fixture.now))
        let _: any PortalPort = fake

        requireSendable(PortalQuery.self)
        requireSendable(PortalSnapshot.self)
        requireSendable(PortalCommand.self)
        requireSendable(PortalReceipt.self)
        requireSendable(PortalObservation.self)
        requireSendable(TeamDescriptor.self)
        requireSendable(PortalPort.self)
    }

    func testMalformedAndUnboundedPortalValuesFailDeterministically() throws {
        let fixture = Fixture()
        for invalid in ["", "name\nforged", String(repeating: "x", count: 129)] {
            XCTAssertThrowsError(try PortalDisplayName(rawValue: invalid)) {
                XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
            }
        }
        for invalid in ["", "rev 1", "bad/revision", String(repeating: "r", count: 129)] {
            XCTAssertThrowsError(try PortalResourceRevision(rawValue: invalid)) {
                XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
            }
        }
        XCTAssertThrowsError(try PortalSnapshotRevision(rawValue: 0)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try PortalPageRequest(limit: 0)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try PortalPageRequest(limit: 101)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try PortalPageRequest(offset: .max).nextOffset(afterCount: 1)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        for invalid in ["", "single", ".leading.dot", "trailing.", "contains space"] {
            XCTAssertThrowsError(try PortalBundleIdentifier(rawValue: invalid)) {
                XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
            }
        }
        XCTAssertThrowsError(try PortalGroupIdentifier(rawValue: "com.example.group")) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try PortalResourceKey(
            accountTeam: fixture.accountTeam,
            kind: .device,
            resourceID: "remote id"
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try PortalResourceKey(
            accountTeam: AccountTeamKey(
                accountID: fixture.accountID,
                appleTeamID: AppleTeamID(rawValue: " ")
            ),
            kind: .device,
            resourceID: "device-1"
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try TeamDescriptor(
            accountTeam: AccountTeamKey(
                accountID: fixture.accountID,
                appleTeamID: AppleTeamID(rawValue: "")
            ),
            displayName: try fixture.name(),
            kind: .organization,
            program: .paid
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try PortalDeviceDescriptor(
            key: fixture.appIDKey,
            identifier: try fixture.deviceIdentifier(),
            displayName: try fixture.name(),
            status: .enabled,
            version: .server(try fixture.revision())
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try PortalAppIDDescriptor(
            recordID: PortalAppIDRecordID(rawValue: Fixture.uuid(44)),
            key: fixture.appIDKey,
            bundleIdentifier: try fixture.bundleID(),
            displayName: try fixture.name(),
            capabilities: [
                PortalCapabilitySetting(identifier: try fixture.capability("push"), enabled: true),
                PortalCapabilitySetting(identifier: try fixture.capability("push"), enabled: false)
            ],
            appGroupKeys: [],
            version: .server(try fixture.revision())
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
    }

    func testQueryAndSnapshotRejectWrongOwnerTeamGenerationPurposeAndExpiry() throws {
        let fixture = Fixture()
        let session = try fixture.session(purpose: .portalRead)
        let query = try fixture.query()
        let snapshot = try fixture.snapshot()
        XCTAssertNoThrow(try snapshot.validate(query: query, session: session, at: fixture.now))

        let otherAccount = try fixture.accountTeamScope(account: Fixture.accountID(80))
        let foreignSession = try fixture.session(scope: otherAccount, purpose: .portalRead)
        XCTAssertThrowsError(try query.validate(session: foreignSession, at: fixture.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }

        let wrongPurpose = try fixture.session(purpose: .portalMutation)
        XCTAssertThrowsError(try query.validate(session: wrongPurpose, at: fixture.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }

        let staleScope = try fixture.teamScope(teamGeneration: 99)
        let staleQuery = try fixture.query(scope: staleScope)
        XCTAssertThrowsError(try staleQuery.validate(session: session, at: fixture.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }

        let expiredQuery = try fixture.query(deadline: MonotonicDeadline(instant: fixture.now))
        XCTAssertThrowsError(try expiredQuery.validate(session: session, at: fixture.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .deadlineExceeded)
        }
        XCTAssertThrowsError(try fixture.query(scope: fixture.accountScope())) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }

        let foreignKey = try fixture.resourceKey(team: AccountTeamKey(
            accountID: fixture.accountID,
            appleTeamID: AppleTeamID(rawValue: "TEAM-OTHER")
        ))
        let foreignResource = try fixture.appIDDescriptor(key: foreignKey)
        XCTAssertThrowsError(try PortalSnapshot(
            scope: fixture.teamScope(),
            kind: .appID,
            revision: try PortalSnapshotRevision(rawValue: 1),
            page: try PortalPageRequest(),
            resources: [.appID(foreignResource)],
            fetchedAt: fixture.wallNow
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
    }

    func testMutationBindsOwnerAttemptScopeSubjectEffectAndPriorState() throws {
        let fixture = Fixture()
        let command = try fixture.updateAppIDCommand()
        let session = try fixture.session(purpose: .portalMutation)
        let effect = fixture.intent(for: command)
        let current = try fixture.revisionSnapshot(command: command)

        XCTAssertNoThrow(try command.validate(current: current, session: session, effect: effect, at: fixture.now))

        let wrongAttempt = fixture.intent(for: command, attempt: AttemptID(rawValue: Fixture.uuid(81)))
        XCTAssertThrowsError(try command.validate(current: current, session: session, effect: wrongAttempt, at: fixture.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }

        let wrongSubject = fixture.intent(for: command, subjects: [.team(fixture.accountTeam)])
        XCTAssertThrowsError(try command.validate(current: current, session: session, effect: wrongSubject, at: fixture.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }

        let wrongResource = try fixture.resourceKey(id: "com.example.other", kind: .appID)
        let foreignSubject = fixture.intent(for: command, subjects: [.team(fixture.accountTeam), wrongResource.evidenceSubject])
        XCTAssertThrowsError(try command.validate(current: current, session: session, effect: foreignSubject, at: fixture.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }

        let wrongEffect = fixture.intent(for: command, effectID: EffectID(rawValue: Fixture.uuid(82)))
        XCTAssertThrowsError(try command.validate(current: current, session: session, effect: wrongEffect, at: fixture.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }

        let wrongPrior = fixture.intent(for: command, priorDigest: try fixture.digest("c"))
        XCTAssertThrowsError(try command.validate(current: current, session: session, effect: wrongPrior, at: fixture.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }

        let wrongDesired = fixture.intent(for: command, desiredDigest: try fixture.digest("d"))
        XCTAssertThrowsError(try command.validate(current: current, session: session, effect: wrongDesired, at: fixture.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }

        let wrongScope = try fixture.session(scope: fixture.accountTeamScope(account: Fixture.accountID(83)), purpose: .portalMutation)
        XCTAssertThrowsError(try command.validate(current: current, session: wrongScope, effect: effect, at: fixture.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }

        let readOnlySession = try fixture.session(purpose: .portalRead)
        XCTAssertThrowsError(try command.validate(current: current, session: readOnlySession, effect: effect, at: fixture.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
    }

    func testExpectedRevisionIsComparedToCurrentServiceStateBeforeEffect() throws {
        let fixture = Fixture()
        let command = try fixture.updateAppIDCommand()
        let session = try fixture.session(purpose: .portalMutation)
        let effect = fixture.intent(for: command)
        let staleRevision = try PortalRevisionSnapshot(
            scope: command.scope,
            resources: [PortalResourceRevisionObservation(
                key: fixture.appIDKey,
                state: .present(.server(try PortalResourceRevision(rawValue: "rev-previous")))
            )],
            observedAt: fixture.wallNow
        )
        XCTAssertThrowsError(try command.validate(current: staleRevision, session: session, effect: effect, at: fixture.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }

        let foreignScope = try fixture.teamScope(account: Fixture.accountID(84))
        let foreignKey = try fixture.resourceKey(
            team: AccountTeamKey(accountID: Fixture.accountID(84), appleTeamID: fixture.teamID),
            id: "com.example.portal"
        )
        let foreignSnapshot = try PortalRevisionSnapshot(
            scope: foreignScope,
            resources: [PortalResourceRevisionObservation(
                key: foreignKey,
                state: .present(.server(try PortalResourceRevision(rawValue: "rev-expected")))
            )],
            observedAt: fixture.wallNow
        )
        XCTAssertThrowsError(try command.validate(current: foreignSnapshot, session: session, effect: effect, at: fixture.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }

        let create = try fixture.registerDeviceCommand()
        let createEffect = fixture.intent(for: create)
        let absent = try fixture.revisionSnapshot(command: create)
        XCTAssertNoThrow(try create.validate(current: absent, session: session, effect: createEffect, at: fixture.now))
        let unexpectedlyPresent = try PortalRevisionSnapshot(
            scope: create.scope,
            resources: [PortalResourceRevisionObservation(
                key: create.resourceKeys[0],
                state: .present(.server(try PortalResourceRevision(rawValue: "rev-present")))
            )],
            observedAt: fixture.wallNow
        )
        XCTAssertThrowsError(try create.validate(
            current: unexpectedlyPresent,
            session: session,
            effect: createEffect,
            at: fixture.now
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }

        XCTAssertThrowsError(try PortalCommand(
            scope: fixture.teamScope(),
            operation: fixture.operation,
            effectID: fixture.effectID,
            mutation: .updateAppID(key: fixture.appIDKey, name: nil, capabilities: nil),
            preconditions: [PortalResourcePrecondition(key: fixture.appIDKey, expectedRevision: nil)],
            expectedPriorStateDigest: fixture.priorDigest,
            desiredStateDigest: fixture.desiredDigest
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try PortalCommand(
            scope: fixture.teamScope(),
            operation: fixture.operation,
            effectID: fixture.effectID,
            mutation: .updateAppID(key: fixture.appIDKey, name: nil, capabilities: nil),
            preconditions: [PortalResourcePrecondition(key: fixture.appIDKey, expectedRevision: try fixture.revision())],
            expectedPriorStateDigest: fixture.priorDigest,
            desiredStateDigest: fixture.desiredDigest
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
    }

    func testAssociationProfileAndCertificateInputsKeepResourceOwnershipTyped() throws {
        let fixture = Fixture()
        let groupKey = try fixture.resourceKey(id: "group.com.example.shared", kind: .appGroup)
        let association = try PortalCommand(
            scope: fixture.teamScope(),
            operation: fixture.operation,
            effectID: fixture.effectID,
            mutation: .associateAppGroup(appID: fixture.appIDKey, appGroup: groupKey),
            preconditions: [
                PortalResourcePrecondition(key: fixture.appIDKey, expectedRevision: try fixture.revision()),
                PortalResourcePrecondition(key: groupKey, expectedRevision: try fixture.revision("group-r3"))
            ],
            expectedPriorStateDigest: fixture.priorDigest,
            desiredStateDigest: fixture.desiredDigest
        )
        XCTAssertEqual(Set(association.resourceKeys), Set([fixture.appIDKey, groupKey]))

        let certKey = try fixture.resourceKey(id: "cert-123", kind: .certificate)
        let deviceKey = try fixture.resourceKey(id: "device-123", kind: .device)
        let specification = try PortalProfileSpecification(
            appIDKey: fixture.appIDKey,
            certificateKeys: [certKey],
            deviceKeys: [deviceKey],
            appGroupKeys: [groupKey],
            bundleIdentifier: fixture.bundleID()
        )
        let profileKey = try fixture.resourceKey(id: "profile-123", kind: .profile)
        let profileCommand = try PortalCommand(
            scope: fixture.teamScope(),
            operation: fixture.operation,
            effectID: fixture.effectID,
            mutation: .createProfile(key: profileKey, specification: specification),
            preconditions: [PortalResourcePrecondition(key: profileKey, expectedRevision: nil)],
            expectedPriorStateDigest: nil,
            desiredStateDigest: fixture.desiredDigest
        )
        XCTAssertEqual(profileCommand.resourceKeys, [profileKey])

        let otherTeamKey = try fixture.resourceKey(
            team: AccountTeamKey(accountID: fixture.accountID, appleTeamID: AppleTeamID(rawValue: "TEAM-OTHER")),
            id: "cert-other",
            kind: .certificate
        )
        XCTAssertThrowsError(try PortalProfileSpecification(
            appIDKey: fixture.appIDKey,
            certificateKeys: [otherTeamKey],
            deviceKeys: [deviceKey],
            appGroupKeys: [groupKey],
            bundleIdentifier: fixture.bundleID()
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }

        let csr = try CertificateSigningRequest(bytes: Data([1, 2, 3]), digest: fixture.priorDigest)
        XCTAssertNoThrow(try PortalCommand(
            scope: fixture.teamScope(),
            operation: fixture.operation,
            effectID: fixture.effectID,
            mutation: .submitCertificateCSR(key: certKey, request: csr),
            preconditions: [PortalResourcePrecondition(key: certKey, expectedRevision: nil)],
            expectedPriorStateDigest: nil,
            desiredStateDigest: fixture.desiredDigest
        ))
    }

    func testUnversionedAndUnknownReadsCannotSatisfyEitherConditionalPrecondition() throws {
        let fixture = Fixture()
        let scope = try fixture.teamScope()
        let session = try fixture.session(purpose: .portalMutation)
        for command in [try fixture.updateAppIDCommand(), try fixture.registerDeviceCommand()] {
            let effect = fixture.intent(for: command)
            let key = try XCTUnwrap(command.preconditions.first?.key)
            for state in [PortalResourceRevisionObservation.State.present(.unversioned), .unknown] {
                let snapshot = try PortalRevisionSnapshot(
                    scope: scope, resources: [PortalResourceRevisionObservation(key: key, state: state)],
                    observedAt: fixture.wallNow
                )
                XCTAssertThrowsError(try command.validate(current: snapshot, session: session, effect: effect, at: fixture.now)) {
                    XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
                }
            }
        }
    }

    func testBoundedObservationCannotDowngradeConditionalCommandsOrCrossOperations() throws {
        let f = Fixture()
        let scope = try f.teamScope()
        let session = try f.session(purpose: .portalMutation)
        let group = try f.resourceKey(id: "group", kind: .appGroup)
        let cert = try f.resourceKey(id: "leaf", kind: .certificate)
        let profile = try f.resourceKey(id: "profile", kind: .profile)
        let spec = try PortalProfileSpecification(appIDKey: f.appIDKey, certificateKeys: [cert],
            deviceKeys: [], appGroupKeys: [group], bundleIdentifier: f.bundleID())
        let register = try f.registerDeviceCommand()
        typealias State = PortalResourceRevisionObservation.State
        let cases: [(PortalMutation, PortalObservedPolicy, [PortalResourceKey], State)] = [
            (register.mutation, .create, register.resourceKeys, .absent),
            (try f.updateAppIDCommand().mutation, .edit, [f.appIDKey], .present(.unversioned)),
            (.removeProfile(key: profile), .edit, [profile], .present(.unversioned)),
            (.associateAppGroup(appID: f.appIDKey, appGroup: group), .relationship, [f.appIDKey, group], .present(.unversioned)),
            (.createProfile(key: profile, specification: spec), .profileGeneration, [profile], .absent),
            (.updateProfile(key: profile, specification: spec), .profileGeneration, [profile], .present(.unversioned))
        ]
        for (mutation, policy, keys, state) in cases {
            func build(_ m: PortalMutation, _ p: PortalObservedPolicy, _ targets: [PortalResourceKey]) throws -> PortalCommand {
                try PortalCommand(scope: scope, operation: f.operation, effectID: f.effectID, mutation: m,
                    preconditions: targets.map { PortalResourcePrecondition(key: $0, expectedRevision: nil) },
                    expectedPriorStateDigest: f.priorDigest, desiredStateDigest: f.desiredDigest, observedPolicy: p)
            }
            let command = try build(mutation, policy, keys)
            let effect = f.intent(for: command)
            func scan(_ id: UInt8, _ start: UInt64, _ value: State, _ digest: SHA256Digest? = nil,
                      targets: [PortalResourceKey]? = nil) throws -> PortalMutationScan {
                let snapshot = try PortalRevisionSnapshot(scope: scope, resources: (targets ?? keys).map {
                    PortalResourceRevisionObservation(key: $0, state: value)
                }, observedAt: f.wallNow)
                return try PortalMutationScan(snapshot: snapshot, digest: digest ?? f.priorDigest,
                    requestID: RequestID(rawValue: Fixture.uuid(id)), session: session,
                    started: MonotonicInstant(uptimeNanoseconds: start),
                    completed: MonotonicInstant(uptimeNanoseconds: start + 1))
            }
            let original = try scan(1, 90, state)
            let fresh = try scan(2, 98, state)
            try command.validatePinnedSideSignAdmission(original: original, fresh: fresh, session: session, effect: effect, at: f.now)
            for invalid in [original, try scan(3, 89, state), try scan(4, 101, state), try scan(5, 95, .unknown),
                            try scan(6, 95, state, f.desiredDigest), try scan(7, 95, state, targets: [cert]),
                            try scan(8, 95, .present(.server(f.revision()))),
                            try scan(9, 95, state == .absent ? .present(.unversioned) : .absent)] {
                XCTAssertThrowsError(try command.validatePinnedSideSignAdmission(original: original, fresh: invalid,
                    session: session, effect: effect, at: f.now)) { XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration) }
            }
            XCTAssertThrowsError(try command.validate(current: f.revisionSnapshot(command: command),
                session: session, effect: effect, at: f.now))
            XCTAssertThrowsError(try build(mutation, policy == .relationship ? .edit : .relationship, keys))
            XCTAssertThrowsError(try build(.revokeCertificate(key: cert), policy, [cert]))
            XCTAssertThrowsError(try register.validatePinnedSideSignAdmission(original: original, fresh: fresh,
                session: session, effect: f.intent(for: register), at: f.now)) {
                XCTAssertEqual(($0 as? Failure)?.code, .unavailable)
            }
            XCTAssertEqual(String(reflecting: fresh), "PortalMutationScan(<redacted>)")
        }
    }

    func testObservedAbsenceCannotConfirmSpecificMutation() throws {
        let fixture = Fixture()
        let command = try fixture.updateAppIDCommand()
        let effect = fixture.intent(for: command)
        let resources = [PortalResourceObservation(key: fixture.appIDKey, state: .absent)]
        XCTAssertThrowsError(try fixture.observation(intent: effect, resources: resources, certainty: .confirmed)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        let observation = try fixture.observation(intent: effect, resources: resources, certainty: .unknown)
        try observation.validate(intent: effect, session: fixture.session(purpose: .portalRead), at: fixture.now)
        XCTAssertTrue(observation.requiresReconciliation)
        XCTAssertEqual(observation.resources.first?.state, .absent)
    }

    func testReceiptsAndObservationsPreserveUnknownCertaintyAndRequireExactSubjects() throws {
        let fixture = Fixture()
        let command = try fixture.updateAppIDCommand()
        let effect = fixture.intent(for: command)
        let unknownReceipt = try fixture.receipt(
            command: command,
            effect: effect,
            certainty: .unknown,
            results: [PortalResourceResult(key: fixture.appIDKey, state: .unknown)]
        )
        XCTAssertTrue(unknownReceipt.requiresReconciliation)
        XCTAssertEqual(unknownReceipt.certainty, .unknown)

        let observation = try fixture.observation(
            intent: effect,
            resources: [PortalResourceObservation(key: fixture.appIDKey, state: .unknown)],
            certainty: .unknown
        )
        let readSession = try fixture.session(purpose: .portalRead)
        XCTAssertNoThrow(try observation.validate(intent: effect, session: readSession, at: fixture.now))

        let wrongAttempt = try fixture.observation(
            intent: effect,
            attempt: AttemptID(rawValue: Fixture.uuid(87)),
            resources: [PortalResourceObservation(key: fixture.appIDKey, state: .unknown)],
            certainty: .unknown
        )
        XCTAssertThrowsError(try wrongAttempt.validate(intent: effect, session: readSession, at: fixture.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }

        let wrongSubjectObservation = try fixture.observation(
            intent: effect,
            subjects: [.team(fixture.accountTeam)],
            resources: [PortalResourceObservation(key: fixture.appIDKey, state: .unknown)],
            certainty: .unknown
        )
        XCTAssertThrowsError(try wrongSubjectObservation.validate(intent: effect, session: readSession, at: fixture.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }

        XCTAssertThrowsError(try PortalObservation(
            attemptID: fixture.operation.attemptID,
            observation: fixture.observationRecord(intent: effect),
            certainty: .confirmed,
            resources: [PortalResourceObservation(key: fixture.appIDKey, state: .unknown)]
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
    }

    func testProtectedReferencesAndDiagnosticSerializationDoNotExposeSensitiveValues() throws {
        let fixture = Fixture()
        let secretMarker = "synthetic-portal-private-marker"
        let identifier = try PortalDeviceIdentifier(rawValue: secretMarker)
        let displayName = try PortalDisplayName(rawValue: secretMarker)
        let csr = try CertificateSigningRequest(bytes: Data(secretMarker.utf8), digest: fixture.priorDigest)
        let command = try fixture.registerDeviceCommand(identifier: identifier, name: displayName)
        let serializedSurface = [
            String(describing: identifier),
            String(reflecting: identifier),
            String(describing: displayName),
            String(reflecting: command),
            String(describing: csr),
            String(reflecting: csr)
        ].joined(separator: "|")

        XCTAssertFalse(serializedSurface.contains(secretMarker))
        XCTAssertFalse(PortalCommand.self is any Encodable.Type)
        XCTAssertFalse(CertificateSigningRequest.self is any Encodable.Type)
        XCTAssertFalse(PortalObservation.self is any Encodable.Type)
        XCTAssertEqual(identifier.rawValue, secretMarker)
    }

    func testSyntheticPortPreservesLastGoodStateOnFailureAndUnknownMutation() async throws {
        let fixture = Fixture()
        let initial = try fixture.snapshot()
        let port = SyntheticPortalPort(fixture: fixture, lastGood: initial)
        let query = try fixture.query()
        let readSession = try fixture.session(purpose: .portalRead)
        let failure = fixture.failure(
            code: .unknownOutcome,
            certainty: .unknown,
            recovery: .reconcileEffect
        )
        await port.failReads(with: failure)

        do {
            _ = try await port.resources(query, session: readSession)
            XCTFail("The injected uncertain read must not return success")
        } catch let received as Failure {
            XCTAssertEqual(received.code, .unknownOutcome)
            XCTAssertEqual(received.effectCertainty, .unknown)
            XCTAssertEqual(received.recoveryAction, .reconcileEffect)
        }
        let retainedAfterRead = await port.lastGoodSnapshot()
        XCTAssertEqual(retainedAfterRead, initial)

        let command = try fixture.updateAppIDCommand()
        let mutationSession = try fixture.session(purpose: .portalMutation)
        let effect = fixture.intent(for: command)
        await port.failMutations(with: failure)
        do {
            _ = try await port.mutate(command, session: mutationSession, effect: effect)
            XCTFail("An uncertain mutation must be surfaced for reconciliation")
        } catch let received as Failure {
            XCTAssertEqual(received.code, .unknownOutcome)
            XCTAssertEqual(received.effectCertainty, .unknown)
        }
        let retainedAfterMutation = await port.lastGoodSnapshot()
        XCTAssertEqual(retainedAfterMutation, initial)
        let mutationCount = await port.mutationCount()
        XCTAssertEqual(mutationCount, 1)
    }

    func testCancelledReadCompletesWithTypedFailureWithoutReplacingLastGood() async throws {
        let fixture = Fixture()
        let initial = try fixture.snapshot()
        let gate = PortalCancellationGate()
        let port = SyntheticPortalPort(fixture: fixture, lastGood: initial, gate: gate)
        let query = try fixture.query()
        let session = try fixture.session(purpose: .portalRead)

        let task = Task { try await port.resources(query, session: session) }
        await gate.waitUntilEntered()
        task.cancel()
        await gate.release()

        do {
            _ = try await task.value
            XCTFail("A cancelled Portal query must not produce a snapshot")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .cancelled)
            XCTAssertEqual(failure.effectCertainty, .cancelled)
        }
        let retained = await port.lastGoodSnapshot()
        XCTAssertEqual(retained, initial)
    }
}

private struct Fixture {
    let installationID = InstallationID(rawValue: Self.uuid(1))
    let accountID = Self.accountID(2)
    let teamID = AppleTeamID(rawValue: "TEAM-ABC")
    let accountGeneration = AccountGeneration(rawValue: 3)
    let sessionGeneration = SessionGeneration(rawValue: 5)
    let teamGeneration = TeamGeneration(rawValue: 7)
    let operation = OperationIdentity(
        operationID: OperationID(rawValue: Self.uuid(4)),
        attemptID: AttemptID(rawValue: Self.uuid(5))
    )
    let effectID = EffectID(rawValue: Self.uuid(6))
    let now = MonotonicInstant(uptimeNanoseconds: 100)
    let deadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 900))
    let wallNow = Date(timeIntervalSince1970: 1_700_000_000)
    let priorDigest = try! SHA256Digest(hex: String(repeating: "a", count: 64))
    let desiredDigest = try! SHA256Digest(hex: String(repeating: "b", count: 64))
    let accountTeam = AccountTeamKey(accountID: Self.accountID(2), appleTeamID: AppleTeamID(rawValue: "TEAM-ABC"))
    let appIDKey = try! PortalResourceKey(
        accountTeam: AccountTeamKey(accountID: Self.accountID(2), appleTeamID: AppleTeamID(rawValue: "TEAM-ABC")),
        kind: .appID,
        resourceID: "com.example.portal"
    )

    static func uuid(_ value: UInt8) -> UUID {
        UUID(uuid: (value, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, value))
    }

    static func accountID(_ value: UInt8) -> AccountID { AccountID(rawValue: uuid(value)) }

    func accountScope(account: AccountID? = nil) throws -> AccountTeamScope {
        try AccountTeamScope(
            installationID: installationID,
            accountID: account ?? accountID,
            accountGeneration: accountGeneration,
            sessionGeneration: sessionGeneration
        )
    }

    func teamScope(
        account: AccountID? = nil,
        teamGeneration: UInt64 = 7,
        team: AppleTeamID? = nil
    ) throws -> AccountTeamScope {
        try AccountTeamScope(
            installationID: installationID,
            accountID: account ?? accountID,
            accountGeneration: accountGeneration,
            sessionGeneration: sessionGeneration,
            teamID: team ?? teamID,
            teamGeneration: TeamGeneration(rawValue: teamGeneration)
        )
    }

    func accountTeamScope(account: AccountID) throws -> AccountTeamScope {
        try teamScope(account: account)
    }

    func session(
        scope: AccountTeamScope? = nil,
        purpose: ApplePurpose,
        deadline: MonotonicDeadline? = nil
    ) throws -> SessionLease {
        let resolvedScope = try scope ?? teamScope()
        let owner = resolvedScope.accountID
        let sessionGen = resolvedScope.generations.session ?? sessionGeneration
        let accountScope = try Scope(installationID: installationID, accountID: owner)
        let reference = SessionReference(
            sessionID: SessionID(rawValue: Self.uuid(9)),
            accountID: owner,
            accountGeneration: resolvedScope.generations.account ?? accountGeneration,
            sessionGeneration: sessionGen,
            providerPolicy: try ProviderPolicyReference(
                providerID: ProviderID(rawValue: "synthetic"),
                revision: ProviderConfigurationRevision(rawValue: 1)
            )
        )
        let credential = SecretRef(
            id: Self.uuid(10),
            owner: .accounts,
            purpose: .accountCredential,
            scope: accountScope,
            generations: ContextGenerations(
                account: resolvedScope.generations.account ?? accountGeneration,
                session: sessionGen
            ),
            protectionClass: .accountCredential
        )
        return try SessionLease(
            leaseID: Self.uuid(11),
            reference: reference,
            scope: resolvedScope,
            purpose: purpose,
            credentialReference: credential,
            deadline: deadline ?? MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 1_000)),
            issuedAt: now
        )
    }

    func name(_ value: String = "Synthetic Portal") throws -> PortalDisplayName {
        try PortalDisplayName(rawValue: value)
    }

    func revision(_ value: String = "rev-expected") throws -> PortalResourceRevision {
        try PortalResourceRevision(rawValue: value)
    }

    func digest(_ byte: String) throws -> SHA256Digest {
        try SHA256Digest(hex: String(repeating: byte, count: 64))
    }

    func bundleID() throws -> PortalBundleIdentifier {
        try PortalBundleIdentifier(rawValue: "com.example.portal")
    }

    func capability(_ value: String) throws -> PortalCapabilityIdentifier {
        try PortalCapabilityIdentifier(rawValue: value)
    }

    func deviceIdentifier(_ value: String = "0000000000000000000000000000000000000001") throws -> PortalDeviceIdentifier {
        try PortalDeviceIdentifier(rawValue: value)
    }

    func resourceKey(
        team: AccountTeamKey? = nil,
        id: String = "com.example.portal",
        kind: AccountTeamResourceKind = .appID
    ) throws -> PortalResourceKey {
        try PortalResourceKey(accountTeam: team ?? accountTeam, kind: kind, resourceID: id)
    }

    func query(
        scope: AccountTeamScope? = nil,
        kind: PortalResourceKind = .appID,
        deadline: MonotonicDeadline? = nil
    ) throws -> PortalQuery {
        try PortalQuery(
            scope: scope ?? teamScope(),
            kind: kind,
            page: PortalPageRequest(offset: 0, limit: 10),
            deadline: deadline ?? self.deadline
        )
    }

    func appIDDescriptor(key: PortalResourceKey? = nil) throws -> PortalAppIDDescriptor {
        try PortalAppIDDescriptor(
            recordID: PortalAppIDRecordID(rawValue: Self.uuid(12)),
            key: key ?? appIDKey,
            bundleIdentifier: bundleID(),
            displayName: name(),
            capabilities: [PortalCapabilitySetting(identifier: capability("push"), enabled: true)],
            appGroupKeys: [],
            version: .server(revision())
        )
    }

    func snapshot() throws -> PortalSnapshot {
        try PortalSnapshot(
            scope: teamScope(),
            kind: .appID,
            revision: PortalSnapshotRevision(rawValue: 1),
            page: PortalPageRequest(offset: 0, limit: 10),
            resources: [.appID(appIDDescriptor())],
            fetchedAt: wallNow
        )
    }

    func teamDescriptor() throws -> TeamDescriptor {
        try TeamDescriptor(
            accountTeam: accountTeam,
            displayName: try! name(),
            kind: .organization,
            program: .paid,
            revision: try! revision()
        )
    }

    func updateAppIDCommand() throws -> PortalCommand {
        try PortalCommand(
            scope: teamScope(),
            operation: operation,
            effectID: effectID,
            mutation: .updateAppID(key: appIDKey, name: try name("Renamed Portal App"), capabilities: nil),
            preconditions: [PortalResourcePrecondition(key: appIDKey, expectedRevision: revision())],
            expectedPriorStateDigest: priorDigest,
            desiredStateDigest: desiredDigest
        )
    }

    func registerDeviceCommand(
        identifier: PortalDeviceIdentifier? = nil,
        name: PortalDisplayName? = nil
    ) throws -> PortalCommand {
        let key = try resourceKey(id: "device-natural-key", kind: .device)
        return try PortalCommand(
            scope: teamScope(),
            operation: operation,
            effectID: effectID,
            mutation: .registerDevice(
                key: key,
                identifier: identifier ?? deviceIdentifier(),
                name: name ?? self.name()
            ),
            preconditions: [PortalResourcePrecondition(key: key, expectedRevision: nil)],
            expectedPriorStateDigest: nil,
            desiredStateDigest: desiredDigest
        )
    }

    func intent(
        for command: PortalCommand,
        attempt: AttemptID? = nil,
        effectID: EffectID? = nil,
        subjects: [EvidenceSubjectID]? = nil,
        priorDigest: SHA256Digest? = nil,
        desiredDigest: SHA256Digest? = nil
    ) -> EffectIntent {
        var expectedSubjects: [EvidenceSubjectID] = [.team(accountTeam)]
        expectedSubjects.append(contentsOf: command.resourceKeys.map(\.evidenceSubject))
        return OperationEffectIntent(
            operationID: command.operation.operationID,
            effectID: effectID ?? command.effectID,
            attemptID: attempt ?? command.operation.attemptID,
            planVersion: OperationPlanVersion(revision: 1, digest: self.desiredDigest),
            kind: .portalMutation,
            scope: command.scope.scope,
            generations: command.scope.generations,
            subjectIDs: subjects ?? expectedSubjects,
            desiredDigest: desiredDigest ?? command.desiredStateDigest,
            priorDigest: priorDigest ?? command.expectedPriorStateDigest,
            deadline: deadline,
            requiresObservation: true
        )
    }

    func revisionSnapshot(command: PortalCommand) throws -> PortalRevisionSnapshot {
        try PortalRevisionSnapshot(
            scope: command.scope,
            resources: command.preconditions.map {
                PortalResourceRevisionObservation(key: $0.key, state: $0.expectedRevision.map { .present(.server($0)) } ?? .absent)
            },
            observedAt: wallNow
        )
    }

    func receipt(
        command: PortalCommand,
        effect: EffectIntent,
        certainty: EffectCertainty,
        results: [PortalResourceResult]
    ) throws -> PortalReceipt {
        let commonReceipt = EffectReceipt(
            operationID: effect.operationID,
            effectID: effect.effectID,
            scope: effect.scope,
            generations: effect.generations,
            subjectIDs: effect.subjectIDs,
            recordedAt: wallNow,
            certainty: certainty,
            evidence: RedactedEvidence(
                level: certainty == .confirmed ? .serviceAcknowledged : .claim,
                expectedDigest: effect.desiredDigest,
                actualDigest: certainty == .confirmed ? effect.desiredDigest : nil
            )
        )
        return try PortalReceipt(
            command: command,
            effect: effect,
            effectReceipt: commonReceipt,
            resourceResults: results
        )
    }

    func observationRecord(
        intent: EffectIntent,
        attempt: AttemptID? = nil,
        subjects: [EvidenceSubjectID]? = nil
    ) -> Observation {
        var expectedSubjects: [EvidenceSubjectID] = [.team(accountTeam)]
        expectedSubjects.append(contentsOf: intent.subjectIDs.filter {
            if case .accountTeamResource = $0 { true } else { false }
        })
        return Observation(
            id: ObservationID(rawValue: Self.uuid(13)),
            operationID: intent.operationID,
            effectID: intent.effectID,
            scope: intent.scope,
            generations: intent.generations,
            subjectIDs: subjects ?? expectedSubjects,
            observedAt: wallNow,
            evidence: RedactedEvidence(level: .claim, expectedDigest: intent.desiredDigest)
        )
    }

    func observation(
        intent: EffectIntent,
        attempt: AttemptID? = nil,
        subjects: [EvidenceSubjectID]? = nil,
        resources: [PortalResourceObservation],
        certainty: EffectCertainty
    ) throws -> PortalObservation {
        try PortalObservation(
            attemptID: attempt ?? intent.attemptID,
            observation: observationRecord(intent: intent, attempt: attempt, subjects: subjects),
            certainty: certainty,
            resources: resources
        )
    }

    func failure(
        code: FailureCode,
        certainty: EffectCertainty,
        recovery: RecoveryAction
    ) -> Failure {
        Failure(
            classification: FailureClassification(
                domain: .transport,
                code: code,
                phase: .observing,
                retry: certainty == .unknown || certainty == .partial ? .afterReconciliation : .never,
                effectCertainty: certainty,
                recoveryAction: recovery
            ),
            operationID: operation.operationID,
            attemptID: operation.attemptID,
            scope: try? teamScope().scope
        )
    }
}

private actor SyntheticPortalPort: PortalPort {
    private let fixture: Fixture
    private let gate: PortalCancellationGate?
    private var lastGood: PortalSnapshot?
    private var readFailure: Failure?
    private var mutationFailure: Failure?
    private var mutations = 0

    init(fixture: Fixture, lastGood: PortalSnapshot, gate: PortalCancellationGate? = nil) {
        self.fixture = fixture
        self.lastGood = lastGood
        self.gate = gate
    }

    func teams(_ session: SessionLease) async throws -> [TeamDescriptor] {
        let descriptor = try fixture.teamDescriptor()
        try descriptor.validate(session: session, at: fixture.now)
        return [descriptor]
    }

    func resources(_ query: PortalQuery, session: SessionLease) async throws -> PortalSnapshot {
        await gate?.pause()
        try query.validate(session: session, at: fixture.now)
        if let readFailure { throw readFailure }
        guard let lastGood else {
            throw fixture.failure(code: .unavailable, certainty: .unavailable, recovery: .none)
        }
        try lastGood.validate(query: query, session: session, at: fixture.now)
        return lastGood
    }

    func mutate(_ command: PortalCommand, session: SessionLease, effect: EffectIntent) async throws -> PortalReceipt {
        let current = try fixture.revisionSnapshot(command: command)
        try command.validate(current: current, session: session, effect: effect, at: fixture.now)
        mutations += 1
        if let mutationFailure { throw mutationFailure }
        let results = command.resourceKeys.map {
            PortalResourceResult(
                key: $0,
                state: .present(version: .server(try! fixture.revision("rev-result")), stateDigest: command.desiredStateDigest)
            )
        }
        return try fixture.receipt(command: command, effect: effect, certainty: .confirmed, results: results)
    }

    func reconcile(_ intent: EffectIntent, session: SessionLease) async throws -> PortalObservation {
        let resources = intent.subjectIDs.compactMap { subject -> PortalResourceObservation? in
            guard case .accountTeamResource(let identity) = subject,
                  let key = try? PortalResourceKey(identity: identity) else { return nil }
            return PortalResourceObservation(key: key, state: .unknown)
        }
        let value = try fixture.observation(intent: intent, resources: resources, certainty: .unknown)
        try value.validate(intent: intent, session: session, at: fixture.now)
        return value
    }

    func failReads(with failure: Failure) { readFailure = failure }
    func failMutations(with failure: Failure) { mutationFailure = failure }
    func lastGoodSnapshot() -> PortalSnapshot? { lastGood }
    func mutationCount() -> Int { mutations }
}

private actor PortalCancellationGate {
    private var hasEntered = false
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseContinuation: CheckedContinuation<Void, Never>?

    func pause() async {
        hasEntered = true
        let waiters = entryWaiters
        entryWaiters.removeAll()
        waiters.forEach { $0.resume() }
        await withCheckedContinuation { continuation in
            releaseContinuation = continuation
        }
    }

    func waitUntilEntered() async {
        guard !hasEntered else { return }
        await withCheckedContinuation { continuation in
            entryWaiters.append(continuation)
        }
    }

    func release() {
        releaseContinuation?.resume()
        releaseContinuation = nil
    }
}

private func requireSendable<T: Sendable>(_: T.Type) {}
