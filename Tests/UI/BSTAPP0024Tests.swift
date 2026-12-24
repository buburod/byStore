import Foundation
import XCTest
import ByStoreDomain
#if os(iOS)
import SwiftUI
import UIKit
#endif
@testable import ByStore

@MainActor
final class BSTAPP0024Tests: XCTestCase {
    func testSevenCurrentFactsDistinguishRoutePairingAuthenticationServiceAndReadiness() async throws {
        let f = try SetupFixture()
        let owner = SetupOwner(f)
        let model = owner.model()
        owner.states[.requiredService] = .unavailable(.transportFailure)
        owner.states[.authenticatedProtocol] = .unknown
        await model.refresh()?.value
        let separate = try XCTUnwrap(model.currentObservation)
        XCTAssertEqual(separate.fact(.vpnConnected, at: model.now), .observed)
        XCTAssertEqual(separate.fact(.deviceRoute, at: model.now), .observed)
        XCTAssertEqual(separate.fact(.pairingRecord, at: model.now), .observed)
        XCTAssertEqual(separate.fact(.authenticatedProtocol, at: model.now), .unknown)
        XCTAssertEqual(separate.fact(.requiredService, at: model.now), .unavailable(.transportFailure))
        XCTAssertFalse(separate.operationChecksSatisfied(at: model.now))

        owner.states = [.operationPrerequisites: .observed(RedactedEvidence(level: .claim))]
        await model.refresh()?.value
        let claimed = try XCTUnwrap(model.currentObservation)
        XCTAssertEqual(claimed.fact(.operationPrerequisites, at: model.now), .unknown)
        XCTAssertFalse(claimed.operationChecksSatisfied(at: model.now))
        owner.states = [:]
        await model.refresh()?.value
        let accepted = try XCTUnwrap(model.currentObservation)
        XCTAssertTrue(ReadinessFactName.allCases.allSatisfy { accepted.fact($0, at: model.now) == .observed })
        XCTAssertTrue(accepted.operationChecksSatisfied(at: model.now))
        XCTAssertTrue(owner.mutations.isEmpty)
    }

    func testMissingOrInactivePairingRecordCannotYieldOperationalReadiness() async throws {
        let f = try SetupFixture()
        let owner = SetupOwner(f)
        let model = owner.model()
        owner.record = try f.makeRecord(f.initial, status: .inactive)
        await model.refresh()?.value
        XCTAssertEqual(model.currentObservation?.record?.status, .inactive)
        XCTAssertFalse(model.currentObservation?.operationChecksSatisfied(at: model.now) == true)
        owner.hideRecord = true
        await model.refresh()?.value
        XCTAssertNil(model.currentObservation?.record)
        XCTAssertFalse(model.currentObservation?.operationChecksSatisfied(at: model.now) == true)
    }

    func testRemoteVPNExceptionsNeverExcuseMissingServiceAndCannotBeUsedForALocalRoute() async throws {
        let remote = try SetupFixture(kind: .remote)
        let owner = SetupOwner(remote)
        let model = owner.model()
        owner.vpn = .remotePath
        owner.states[.requiredService] = .unknown
        await model.refresh()?.value
        let unavailable = try XCTUnwrap(model.currentObservation)
        XCTAssertEqual(unavailable.fact(.vpnConfigured, at: model.now), .notApplicable(.remoteRoute))
        XCTAssertEqual(unavailable.fact(.vpnConnected, at: model.now), .notApplicable(.remoteRoute))
        XCTAssertFalse(unavailable.operationChecksSatisfied(at: model.now))
        owner.states = [:]
        await model.refresh()?.value
        XCTAssertTrue(model.currentObservation?.operationChecksSatisfied(at: model.now) == true)

        let local = SetupOwner(try SetupFixture())
        let localModel = local.model()
        local.states[.vpnConnected] = .notApplicable(.remoteRoute)
        await localModel.refresh()?.value
        XCTAssertEqual(localModel.issue, .invalidRoute)
        XCTAssertNil(localModel.currentObservation)
    }

    func testCapabilityRequiresAnExactCurrentCellAndPendingStatusCannotAuthorizeEitherRole() async throws {
        let f = try SetupFixture()
        let owner = SetupOwner(f)
        let model = owner.model()
        owner.statuses[.diagnostics] = .sourceAvailable
        owner.statuses[.pairActive] = .qualificationPending([.peerAuthentication, .deviceRuntime])
        owner.statuses[.pairPassive] = .unsupported(.unsupportedProtocol)
        await model.refresh()?.value
        let report = try XCTUnwrap(model.currentObservation)
        XCTAssertFalse(report.operationChecksSatisfied(at: model.now))
        XCTAssertEqual(report.capability(.pairActive, at: model.now), .qualificationPending([.peerAuthentication, .deviceRuntime]))
        XCTAssertFalse(model.canUse(.pairActive))
        XCTAssertFalse(model.canUse(.pairPassive))
        model.reviewWireless(f.listener, role: .passive)
        XCTAssertNil(model.wirelessReview)
        owner.statuses = [:]

        for flaw: SetupOwner.CellFlaw in [.anotherArtifact, .anotherDevice, .futureObservation] {
            owner.cellFlaw = flaw
            await model.refresh()?.value
            XCTAssertEqual(model.issue, .stale)
            XCTAssertNil(model.currentObservation)
        }
    }

    func testExpiredFactsAndChangedTargetCannotLeaveAReadyConnectionInTheView() async throws {
        let f = try SetupFixture()
        let owner = SetupOwner(f)
        let model = owner.model()
        owner.serviceLifetime = 1_000_000_000
        await model.refresh()?.value
        let original = try XCTUnwrap(model.currentObservation)
        XCTAssertTrue(original.operationChecksSatisfied(at: model.now))
        owner.clock.advance(1_000_000_000)
        XCTAssertEqual(model.currentObservation?.fact(.requiredService, at: model.now), .stale)
        XCTAssertFalse(original.operationChecksSatisfied(at: model.now))
        owner.clock.advance(4_000_000_000)
        XCTAssertNil(model.currentObservation)
        XCTAssertFalse(model.canUse(.recordImport))

        let readGate = SetupGate()
        owner.readGate = readGate
        let read = try XCTUnwrap(model.refresh())
        await readGate.wait()
        owner.selected = try f.target(configuration: 6, pairingGeneration: 7)
        readGate.resume()
        await read.value
        XCTAssertEqual(model.issue, .stale)
        XCTAssertNil(model.currentObservation)
        XCTAssertTrue(owner.mutations.isEmpty)
    }

    func testMissingOwnerClearsTheOldScopeAndOffersVisibleGuidance() async throws {
        let owner = SetupOwner(try SetupFixture())
        let model = owner.model()
        await model.refresh()?.value
        XCTAssertNotNil(model.target)
        owner.available = false
        XCTAssertNil(model.currentObservation)
        XCTAssertNil(model.refresh())
        XCTAssertNil(model.target)
        XCTAssertEqual(model.issue, .unavailable)
        XCTAssertTrue(owner.mutations.isEmpty)
    }

    func testMissingOrCompetingCompanionCannotBeMaskedByOtherSuccessfulFacts() async throws {
        let owner = SetupOwner(try SetupFixture())
        let model = owner.model()
        for vpn in [DeviceSetupVPN.missingApplication, .competingTunnel, .remotePath] {
            owner.vpn = vpn
            await model.refresh()?.value
            let report = try XCTUnwrap(model.currentObservation)
            XCTAssertFalse(report.operationChecksSatisfied(at: model.now))
        }
        XCTAssertTrue(DeviceSetupVPN.missingApplication.title.contains("WireGuard"))
        XCTAssertTrue(owner.mutations.isEmpty)
    }

    func testWireGuardRequiresWiFiExplicitProxyAndIndependentFreshDeviceEvidence() async throws {
        let owner = SetupOwner(try SetupFixture())
        let model = owner.model()
        owner.vpn = .wireGuardWiFi
        for proxy in [DeviceSetupProxy.disabled, .qualificationPending, .unavailable, .datagramsObserved] {
            owner.proxy = proxy
            await model.refresh()?.value
            let report = try XCTUnwrap(model.currentObservation)
            XCTAssertEqual(report.operationChecksSatisfied(at: model.now), proxy == .datagramsObserved)
        }
        for fact in ReadinessFactName.allCases {
            owner.states = [fact: .unknown]
            await model.refresh()?.value
            let report = try XCTUnwrap(model.currentObservation)
            XCTAssertFalse(report.operationChecksSatisfied(at: model.now))
        }
        owner.states = [:]
        owner.vpn = .wireGuardWithoutWiFi
        await model.refresh()?.value
        let interrupted = try XCTUnwrap(model.currentObservation)
        XCTAssertFalse(interrupted.operationChecksSatisfied(at: model.now))
        model.openVPNSetup()
        XCTAssertEqual(owner.vpnOpens, 0)
        XCTAssertTrue(owner.mutations.isEmpty)
    }

    func testMissingAndCompetingVPNProvideGuidanceWithoutResetOrAReadinessClaim() async throws {
        let owner = SetupOwner(try SetupFixture())
        let model = owner.model()
        for vpn in [DeviceSetupVPN.missingApplication, .competingTunnel] {
            owner.vpn = vpn
            owner.states[.vpnConnected] = .unavailable(.transportFailure)
            await model.refresh()?.value
            XCTAssertEqual(model.currentObservation?.vpn, vpn)
            XCTAssertFalse(model.currentObservation?.operationChecksSatisfied(at: model.now) == true)
            model.openVPNSetup()
            XCTAssertEqual(owner.vpnOpens, 0)
        }

        owner.vpn = .canOpenSetup
        owner.proxy = .datagramsObserved
        await model.refresh()?.value
        XCTAssertEqual(model.currentObservation?.proxy, .datagramsObserved)
        model.openVPNSetup()
        XCTAssertEqual(owner.vpnOpens, 1)
        XCTAssertEqual(model.notice, .vpnOpened)
        XCTAssertNil(model.currentObservation)
        XCTAssertTrue(owner.mutations.isEmpty)
    }

    func testExplicitRoutePreferencesValidateAddressesPortsAndNeverChangeTheBackendAutomatically() async throws {
        let f = try SetupFixture()
        let owner = SetupOwner(f)
        let model = owner.model()
        await model.refresh()?.value
        let frozen = try XCTUnwrap(model.target)
        let usb = try DeviceSetupPath(kind: .usb, backend: .idevice, protocolKind: .lockdown, allowsIPv6: false)
        XCTAssertNil(model.applyRoute(usb, expected: frozen))
        XCTAssertEqual(model.issue, .invalidRoute)
        XCTAssertTrue(owner.mutations.isEmpty)
        for address in ["example.org", "127.0.0.1/24", "192.0.2.1\0private-suffix", "2001:db8::1"] {
            XCTAssertThrowsError(try DeviceSetupPath(kind: .remote, backend: .idevice, protocolKind: .remotePairing,
                                                     address: address, allowsIPv6: false)) { error in
                XCTAssertEqual(error as? DeviceSetupIssue, .invalidRoute)
                XCTAssertFalse(String(reflecting: error).contains("private-suffix"))
            }
        }
        for port in ["0", "65536", "abc", "+123", "12 3"] {
            XCTAssertThrowsError(try DeviceSetupPath(kind: .remote, backend: .idevice, protocolKind: .remotePairing,
                                                     remotePairingPort: port, allowsIPv6: false))
        }
        XCTAssertThrowsError(try DeviceSetupPath(kind: .remote, backend: .idevice, protocolKind: .lockdown,
                                                 remotePairingPort: "49152", allowsIPv6: false))
        let local = try DeviceSetupPath(kind: .localNetwork, backend: .idevice, protocolKind: .lockdown,
                                        address: "192.0.2.8/24", allowsIPv6: false)
        XCTAssertEqual(local.addressOverride?.cidrPrefixLength, 24)
        let remote = try DeviceSetupPath(kind: .remote, backend: .libimobiledevice, protocolKind: .remotePairing,
                                         address: "192.0.2.7", remotePairingPort: "49152", allowsIPv6: false)
        XCTAssertTrue(owner.mutations.isEmpty)
        let next = try f.target(path: remote, configuration: 6, pairingGeneration: 6)
        owner.write = { pending in
            XCTAssertEqual(pending.change, .route(remote))
            XCTAssertEqual(pending.request.target, frozen)
            owner.selected = next
            return .init(pending: pending, outcome: .routeSaved(next.configuration, remote))
        }
        await model.applyRoute(remote, expected: frozen)?.value
        XCTAssertEqual(model.target, next)
        XCTAssertEqual(model.notice, .routeSaved)
        XCTAssertNil(model.currentObservation)
        XCTAssertEqual(owner.mutations.count, 1)
        XCTAssertNil(model.applyRoute(local, expected: frozen))
    }

    func testOwnerFileValidationRejectsMalformedWrongDeviceAndWrongFormatBeforeTheWriter() async throws {
        let f = try SetupFixture()
        let owner = SetupOwner(f)
        let model = owner.model()
        let file = URL(fileURLWithPath: "/synthetic/private-device-record")
        await model.refresh()?.value
        for flaw: SetupOwner.FileFlaw in [.malformed, .differentDevice, .differentProtocol, .foreignProtectedSlot] {
            owner.fileFlaw = flaw
            let ticket = try XCTUnwrap(model.chooseFile())
            await model.inspectFile(file, for: ticket)?.value
            XCTAssertNotNil(model.issue)
            XCTAssertNil(model.fileReview)
            XCTAssertTrue(owner.mutations.isEmpty)
            XCTAssertEqual(owner.record, f.record)
            XCTAssertFalse(String(reflecting: model.issue).contains(file.path))
        }
        XCTAssertEqual(owner.released.count, 2)
        XCTAssertTrue(owner.released.allSatisfy { $0.scope == f.initial.scope })
    }

    func testFileImportWaitsForExplicitReviewAndRequiresExactOwnerReadback() async throws {
        let f = try SetupFixture()
        let owner = SetupOwner(f)
        let model = owner.model()
        await model.refresh()?.value
        let ticket = try XCTUnwrap(model.chooseFile())
        await model.inspectFile(URL(fileURLWithPath: "/synthetic/valid-record"), for: ticket)?.value
        let review = try XCTUnwrap(model.fileReview)
        XCTAssertEqual(review.request.target.device, f.initial.device)
        XCTAssertEqual(review.input.context, ticket.context)
        XCTAssertTrue(owner.mutations.isEmpty)
        let updated = try f.target(pairingGeneration: 7)
        let record = try f.makeRecord(updated, status: .unverified)
        owner.write = { pending in
            owner.selected = updated
            owner.record = record
            return .init(pending: pending, outcome: .pairingSaved(record))
        }
        let task = try XCTUnwrap(model.confirmImport(review))
        XCTAssertNil(model.confirmImport(review))
        await task.value
        XCTAssertEqual(model.notice, .fileSaved)
        XCTAssertNil(model.currentObservation)
        XCTAssertEqual(owner.mutations.count, 1)
        XCTAssertTrue(owner.released.isEmpty)
        XCTAssertNil(model.pending)
    }

    func testPairingReadbackForDifferentBytesCannotReportASaveForThisFile() async throws {
        let f = try SetupFixture()
        let owner = SetupOwner(f)
        let model = owner.model()
        await model.refresh()?.value
        let ticket = try XCTUnwrap(model.chooseFile())
        await model.inspectFile(URL(fileURLWithPath: "/synthetic/exact-record"), for: ticket)?.value
        let review = try XCTUnwrap(model.fileReview)
        let updated = try f.target(pairingGeneration: 7)
        let mismatched = try f.makeRecord(updated, status: .unverified, digest: DeterministicOperationFixture.digest(67))
        owner.write = { pending in
            owner.selected = updated
            return .init(pending: pending, outcome: .pairingSaved(mismatched))
        }
        await model.confirmImport(review)?.value
        XCTAssertNil(model.notice)
        XCTAssertEqual(model.issue, .unknown)
        XCTAssertEqual(model.pending?.request, ticket)
        XCTAssertTrue(owner.released.isEmpty)
    }

    func testRouteReadbackCannotAttributeASubsequentWriteToTheOriginalChange() async throws {
        let f = try SetupFixture()
        let owner = SetupOwner(f)
        let model = owner.model()
        await model.refresh()?.value
        let path = try DeviceSetupPath(kind: .remote, backend: .idevice, protocolKind: .remotePairing, allowsIPv6: false)
        let later = try f.target(path: path, configuration: 7)
        owner.write = { pending in
            owner.selected = later
            return .init(pending: pending, outcome: .routeSaved(later.configuration, path))
        }
        await model.applyRoute(path, expected: f.initial)?.value
        XCTAssertEqual(model.issue, .unknown)
        XCTAssertNil(model.notice)
        XCTAssertNotNil(model.pending)
    }

    func testLateFileInputIsReleasedAfterDeadlineAndNoSavedPairingIsChanged() async throws {
        let f = try SetupFixture()
        let owner = SetupOwner(f)
        let model = owner.model()
        await model.refresh()?.value
        let first = try XCTUnwrap(model.chooseFile())
        model.cancelFileSelection(first)
        let second = try XCTUnwrap(model.chooseFile())
        XCTAssertNil(model.inspectFile(URL(fileURLWithPath: "/synthetic/old-chooser"), for: first))
        let gate = SetupGate()
        owner.fileGate = gate
        owner.cleanupFails = true
        let task = try XCTUnwrap(model.inspectFile(URL(fileURLWithPath: "/synthetic/slow"), for: second))
        await gate.wait()
        owner.clock.advance(31_000_000_000)
        gate.resume()
        await task.value
        XCTAssertEqual(model.issue, .expired)
        XCTAssertNil(model.fileReview)
        XCTAssertEqual(owner.released.map(\.operation), [second.context.operation])
        XCTAssertEqual(owner.record, f.record)
        XCTAssertTrue(owner.mutations.isEmpty)
    }

    func testBonjourIsBoundedAndAdvertisementsNeverSwitchOrPairImplicitly() async throws {
        let f = try SetupFixture()
        let owner = SetupOwner(f)
        let model = owner.model()
        await model.refresh()?.value
        owner.advertisements = [f.candidate, f.candidate]
        await model.discover()?.value
        XCTAssertEqual(model.issue, .stale)
        XCTAssertTrue(model.discoveries.isEmpty)
        owner.advertisements = try (1...21).map { try f.candidate(ordinal: UInt32($0)) }
        await model.discover()?.value
        XCTAssertTrue(model.discoveries.isEmpty)
        XCTAssertTrue(owner.mutations.isEmpty)

        owner.advertisements = [f.candidate]
        await model.discover()?.value
        XCTAssertEqual(model.discoveries, [f.candidate])
        XCTAssertEqual(model.target, f.initial)
        XCTAssertTrue(owner.mutations.isEmpty)
    }

    func testWirelessClientAndListenerUseTheSelectedOfferAndConsumeConsentOnce() async throws {
        let f = try SetupFixture()
        for role: PairingRole in [.active, .passive] {
            let owner = SetupOwner(f)
            let model = owner.model()
            owner.advertisements = [f.candidate]
            await model.refresh()?.value
            await model.discover()?.value
            let expected = role == .active ? f.candidate : f.listener
            let foreign = role == .active ? f.listener : f.candidate
            model.reviewWireless(foreign, role: role)
            XCTAssertNil(model.wirelessReview)
            model.reviewWireless(expected, role: role)
            let review = try XCTUnwrap(model.wirelessReview)
            XCTAssertTrue(owner.mutations.isEmpty)
            await model.confirmWireless(review)?.value
            XCTAssertEqual(owner.pairing.map(\.candidate), [expected])
            XCTAssertEqual(owner.pairing.map(\.role), [role])
            XCTAssertEqual(owner.decisions.map(\.choice), [.approve])
            XCTAssertEqual(owner.repeatDecisionProblem, .stale)
            XCTAssertEqual(owner.headlessDecisionProblem, .unavailable)
            XCTAssertEqual(model.issue, .wrongPIN)
            XCTAssertEqual(owner.record, f.record)
            XCTAssertNil(model.pending)
        }
    }

    func testOperationBoundPINRejectsWrongPeerExpiredChallengeAndHeadlessRequest() async throws {
        let f = try SetupFixture()
        let owner = SetupOwner(f)
        let request = try owner.request()
        let bridge = owner.prompts(for: request)
        let stalePeer = try f.makePeer(ordinal: 2)
        let foreign = try PairingPINChallenge(peer: stalePeer, context: request.context)
        await assertPINFailure(bridge, foreign, .wrongPeer)
        let valid = try PairingPINChallenge(peer: f.peer, context: request.context)
        owner.foreground = false
        await assertPINFailure(bridge, valid, .unavailable)
        owner.foreground = true
        owner.clock.advance(31_000_000_000)
        await assertPINFailure(bridge, valid, .expired)
        XCTAssertNil(bridge.prompt)
        XCTAssertEqual(owner.pinsIssued, 0)
    }

    func testPINIsTransientOneUseAndCancellationClearsTheExactPrompt() async throws {
        let f = try SetupFixture()
        let owner = SetupOwner(f)
        let request = try owner.request()
        let bridge = owner.prompts(for: request)
        let challenge = try PairingPINChallenge(peer: f.peer, context: request.context)
        let pending = Task { try await bridge.requestPIN(for: challenge) }
        let prompt = try await waitForPrompt(bridge)
        bridge.submit("12", promptID: prompt.id)
        XCTAssertEqual(bridge.problem, .wrongPIN)
        XCTAssertEqual(owner.pinsIssued, 0)
        let secret = "987654"
        bridge.submit(secret, promptID: prompt.id)
        let input = try await pending.value
        try challenge.validate(input, currentPeer: f.peer, currentScope: f.initial.scope,
                               currentGenerations: f.initial.generations, at: owner.clock.now())
        XCTAssertNil(bridge.prompt)
        XCTAssertEqual(owner.pinsIssued, 1)
        for value in [String(reflecting: input), String(describing: input), String(reflecting: challenge)] {
            XCTAssertFalse(value.contains(secret))
            XCTAssertFalse(value.contains(f.peer.liveIdentifier.rawValue))
        }
        await assertPINFailure(bridge, challenge, .stale)
        let next = owner.prompts(for: request)
        let cancelled = Task { try await next.requestPIN(for: challenge) }
        _ = try await waitForPrompt(next)
        cancelled.cancel()
        do { _ = try await cancelled.value; XCTFail("Cancelled prompt returned an input") }
        catch { XCTAssertEqual(DeviceSetupIssue(error), .cancelled) }
        XCTAssertNil(next.prompt)
        XCTAssertEqual(owner.pinsIssued, 1)
    }

    func testPassiveCodeIsVisibleOnlyThroughTheCurrentScopedPrompt() async throws {
        let f = try SetupFixture()
        let owner = SetupOwner(f)
        let request = try owner.request()
        let challenge = try PairingPINChallenge(peer: f.peer, context: request.context)
        let code = "765432"
        let active = owner.prompts(for: request, role: .active)
        XCTAssertThrowsError(try active.showPassiveCode(for: challenge) { code })
        let listener = owner.prompts(for: request, role: .passive)
        try listener.showPassiveCode(for: challenge) { code }
        let prompt = try XCTUnwrap(listener.prompt)
        XCTAssertEqual(listener.passiveCode(for: prompt.id), code)
        XCTAssertFalse(String(reflecting: prompt).contains(code))
        owner.foreground = false
        XCTAssertNil(listener.passiveCode(for: prompt.id))
        listener.close()
        XCTAssertNil(listener.prompt)
        XCTAssertEqual(owner.pinsIssued, 0)
    }

    func testQualificationExpiringBeforeTheOwnerHandoffBlocksFileCommit() async throws {
        let f = try SetupFixture()
        let owner = SetupOwner(f)
        let model = owner.model()
        await model.refresh()?.value
        let ticket = try XCTUnwrap(model.chooseFile())
        await model.inspectFile(URL(fileURLWithPath: "/synthetic/reviewed"), for: ticket)?.value
        let preview = try XCTUnwrap(model.fileReview)
        let work = try XCTUnwrap(model.confirmImport(preview))
        owner.clock.advance(5_000_000_000)
        await work.value
        XCTAssertEqual(model.issue, .notQualified)
        XCTAssertTrue(owner.mutations.isEmpty)
    }

    func testNewPendingOwnerOperationBlocksAnOlderEditorOfTheSameTarget() async throws {
        let f = try SetupFixture()
        let owner = SetupOwner(f)
        let model = owner.model()
        await model.refresh()?.value
        owner.interrupted = try .init(
            request: owner.request(), change: .file(.init(digest: f.digest), formatVersion: 1)
        )
        XCTAssertNil(model.currentObservation)
        XCTAssertNil(model.chooseFile())
        await model.refresh()?.value
        XCTAssertEqual(model.pending, owner.interrupted)
    }

    func testUnknownAndPartialOutcomesReconcileTheExactAttemptWithoutRetryingTheWriter() async throws {
        let f = try SetupFixture()
        for problem: DeviceSetupIssue in [.unknown, .partial] {
            let owner = SetupOwner(f)
            let model = owner.model()
            await model.refresh()?.value
            let ticket = try XCTUnwrap(model.chooseFile())
            await model.inspectFile(URL(fileURLWithPath: "/synthetic/reviewed"), for: ticket)?.value
            let review = try XCTUnwrap(model.fileReview)
            owner.write = { pending in
                owner.interrupted = pending
                return .init(pending: pending, outcome: .unresolved(problem))
            }
            await model.confirmImport(review)?.value
            let unresolved = try XCTUnwrap(model.pending)
            XCTAssertEqual(model.issue, problem)
            XCTAssertNil(model.chooseFile())
            XCTAssertNil(model.confirmImport(review))
            XCTAssertEqual(owner.record, f.record)
            XCTAssertTrue(owner.released.isEmpty)

            owner.newScene()
            let reopened = owner.model()
            await reopened.refresh()?.value
            XCTAssertEqual(reopened.pending, unresolved)
            owner.recover = { pending, request in
                .init(pending: DeviceSetupPending(request: request, change: pending.change), outcome: .rejected(.storage))
            }
            await reopened.reconcile()?.value
            XCTAssertEqual(reopened.pending, unresolved)
            XCTAssertEqual(reopened.issue, .unknown)
            owner.recover = { pending, _ in
                owner.interrupted = nil
                return .init(pending: pending, outcome: .rejected(.storage))
            }
            await reopened.reconcile()?.value
            XCTAssertNil(reopened.pending)
            XCTAssertEqual(reopened.issue, .storage)
            XCTAssertEqual(owner.mutations, [unresolved])
            XCTAssertEqual(owner.reconciled, [unresolved, unresolved])
        }
    }

    #if os(iOS)
    func testDeviceSetupRendersInTheApplicationHost() throws {
        let owner = SetupOwner(try SetupFixture())
        let controller = UIHostingController(rootView: DeviceSetupView(access: owner.access, scene: { owner.scene }))
        controller.loadViewIfNeeded()
        controller.view.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        controller.view.layoutIfNeeded()
        XCTAssertTrue(controller.isViewLoaded)
        XCTAssertNotNil(controller.view)
    }
    #endif

    private func assertPINFailure(_ bridge: DeviceSetupPairingPrompts, _ challenge: PairingPINChallenge,
                                  _ expected: DeviceSetupIssue, file: StaticString = #filePath, line: UInt = #line) async {
        do { _ = try await bridge.requestPIN(for: challenge); XCTFail("Unexpected PIN", file: file, line: line) }
        catch { XCTAssertEqual(DeviceSetupIssue(error), expected, file: file, line: line) }
    }

    private func waitForPrompt(_ bridge: DeviceSetupPairingPrompts) async throws -> DeviceSetupPairingPrompts.Prompt {
        for await prompt in bridge.$prompt.values {
            if let prompt { return prompt }
        }
        return try XCTUnwrap(nil as DeviceSetupPairingPrompts.Prompt?)
    }
}

private struct SetupFixture {
    let ids = DeterministicTestIdentifiers(namespace: 24)
    let initial: DeviceSetupTarget
    let peer: PairingPeerBinding
    let record: PairingRecordRef
    let candidate: DeviceCandidate
    let listener: DeviceCandidate
    let digest: SHA256Digest

    init(kind: DeviceRouteKind = .localNetwork) throws {
        digest = try DeterministicOperationFixture.digest(24)
        let scope = try Scope(installationID: ids.installation(), deviceID: ids.device())
        peer = try PairingPeerBinding(deviceID: ids.device(), protocolKind: .remotePairing,
                                      liveIdentifier: DevicePeerIdentifier("synthetic-private-peer"),
                                      publicKeyFingerprint: .init(digest: digest))
        let path = try DeviceSetupPath(kind: kind, backend: .idevice, protocolKind: .remotePairing, allowsIPv6: false)
        initial = try Self.target(scope: scope, path: path, peer: peer, digest: digest,
                                  configuration: 5, pairingGeneration: 6)
        record = try Self.record(for: initial, peer: peer, operation: ids.operation(32), digest: digest, status: .authenticated)
        candidate = try Self.candidate(ids: ids, kind: kind, ordinal: 1)
        listener = try Self.candidate(ids: ids, kind: kind, ordinal: 2, listener: true)
    }

    func target(path: DeviceSetupPath? = nil, configuration: UInt64 = 5, pairingGeneration: UInt64 = 6) throws -> DeviceSetupTarget {
        try Self.target(scope: initial.scope, path: path ?? initial.path, peer: peer, digest: digest,
                        configuration: configuration, pairingGeneration: pairingGeneration)
    }

    func makePeer(ordinal: UInt32) throws -> PairingPeerBinding {
        try PairingPeerBinding(deviceID: ids.device(), protocolKind: .remotePairing,
                               liveIdentifier: DevicePeerIdentifier("synthetic-peer-\(ordinal)"),
                               publicKeyFingerprint: .init(digest: DeterministicOperationFixture.digest(UInt8(ordinal))))
    }

    func makeRecord(_ target: DeviceSetupTarget, status: PairingRecordStatus = .authenticated,
                    digest: SHA256Digest? = nil) throws -> PairingRecordRef {
        try Self.record(for: target, peer: peer, operation: ids.operation(33), digest: digest ?? self.digest, status: status)
    }

    func candidate(ordinal: UInt32) throws -> DeviceCandidate {
        try Self.candidate(ids: ids, kind: initial.path.kind, ordinal: ordinal)
    }

    private static func candidate(ids: DeterministicTestIdentifiers, kind: DeviceRouteKind,
                                  ordinal: UInt32, listener: Bool = false) throws -> DeviceCandidate {
        try DeviceCandidate(id: ids.observation(ordinal).rawValue, displayName: listener ? "Synthetic listener" : "Synthetic advertisement",
                            endpoint: DeviceEndpoint(host: "192.0.2.2", port: 49_152, interface: listener ? "en-test" : nil),
                            route: kind, protocols: [.remotePairing])
    }

    private static func record(
        for target: DeviceSetupTarget, peer: PairingPeerBinding, operation: OperationID,
        digest: SHA256Digest, status: PairingRecordStatus
    ) throws -> PairingRecordRef {
        let ref = SecretRef(id: operation.rawValue, owner: .pairing, purpose: .pairingCredential, scope: target.scope,
                            generations: target.generations, protectionClass: .pairingCredential)
        return try PairingRecordRef(identity: .init(recordID: .init(rawValue: operation.rawValue), contentDigest: .init(digest: digest)),
                                    peer: peer, revision: target.generations.pairing?.rawValue ?? 1, formatVersion: 1,
                                    credential: ref, scope: target.scope, generations: target.generations, status: status)
    }

    private static func target(
        scope: Scope, path: DeviceSetupPath, peer: PairingPeerBinding, digest: SHA256Digest,
        configuration: UInt64, pairingGeneration: UInt64
    ) throws -> DeviceSetupTarget {
        let key = try CapabilityKey(backend: DeviceBackendRevision(identifier: path.backend.rawValue, revision: "synthetic-1"),
                                    artifactDigest: digest, osBuild: "synthetic-build", deviceFamily: "synthetic-device",
                                    protocolKind: path.protocolKind, route: path.kind,
                                    service: DeviceServiceID(rawValue: "synthetic-service"), featureVariant: "synthetic-variant")
        let capabilities = Dictionary(uniqueKeysWithValues:
            [DeviceCapability.diagnostics, .recordImport, .pairActive, .pairPassive, .discovery].map { ($0, key) })
        return try DeviceSetupTarget(scope: scope, configuration: .init(scope: scope, schemaVersion: 1,
                                                                        revision: .init(rawValue: configuration)),
                                     generations: .init(device: .init(rawValue: 3), pairing: .init(rawValue: pairingGeneration)),
                                     path: path, acceptsIPv6: false, peer: peer, primaryCapability: .diagnostics,
                                     capabilities: capabilities, requiredFacts: Set(ReadinessFactName.allCases))
    }
}

private final class SetupClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt64 = 1_000_000_000

    func now() -> MonotonicInstant { lock.withLock { .init(uptimeNanoseconds: value) } }
    func advance(_ increment: UInt64) { lock.withLock { value += increment } }
}

@MainActor
private final class SetupGate {
    private var pending: CheckedContinuation<Void, Never>?
    private var ready: CheckedContinuation<Void, Never>?

    func hold() async {
        await withCheckedContinuation {
            pending = $0
            ready?.resume()
            ready = nil
        }
    }

    func wait() async {
        if pending == nil { await withCheckedContinuation { ready = $0 } }
    }

    func resume() {
        pending?.resume()
        pending = nil
    }
}

@MainActor
private final class SetupOwner {
    enum CellFlaw { case anotherArtifact, anotherDevice, futureObservation }
    enum FileFlaw { case malformed, differentDevice, differentProtocol, foreignProtectedSlot }

    let fixture: SetupFixture
    let clock = SetupClock()
    var selected: DeviceSetupTarget
    var record: PairingRecordRef
    var scene: IdentityDecisionScene
    var foreground = true
    var available = true
    var states: [ReadinessFactName: ReadinessFactState] = [:]
    var statuses: [DeviceCapability: CapabilityStatus] = [:]
    var vpn: DeviceSetupVPN = .canOpenSetup
    var proxy: DeviceSetupProxy = .disabled
    var serviceLifetime = ReadinessSnapshot.maximumCacheAgeNanoseconds
    var cellFlaw: CellFlaw?
    var fileFlaw: FileFlaw?
    var hideRecord = false
    var cleanupFails = false
    var readGate: SetupGate?
    var fileGate: SetupGate?
    var advertisements: [DeviceCandidate] = []
    var interrupted: DeviceSetupPending?
    var write: ((DeviceSetupPending) throws -> DeviceSetupReceipt)?
    var recover: ((DeviceSetupPending, DeviceSetupRequest) throws -> DeviceSetupReceipt)?
    var released: [SecretInput] = []
    var mutations: [DeviceSetupPending] = []
    var reconciled: [DeviceSetupPending] = []
    var pairing: [PairingRequest] = []
    var decisions: [DecisionAnswer] = []
    var repeatDecisionProblem: DeviceSetupIssue?
    var headlessDecisionProblem: DeviceSetupIssue?
    var vpnOpens = 0
    var pinsIssued = 0

    init(_ fixture: SetupFixture) {
        self.fixture = fixture
        selected = fixture.initial
        record = fixture.record
        scene = IdentityDecisionScene(sceneID: .init(fixture.ids.operation().rawValue),
                                      registration: .init(generation: 1, nonce: fixture.ids.attempt().rawValue),
                                      activitySequence: 1)
    }

    func newScene() {
        scene = IdentityDecisionScene(sceneID: scene.sceneID, registration: scene.registration, activitySequence: scene.activitySequence + 1)
    }

    func model() -> DeviceSetupModel { DeviceSetupModel(access: access, scene: { self.foreground ? self.scene : nil }) }

    func request() throws -> DeviceSetupRequest {
        try DeviceSetupRequest(target: selected, scene: scene, deadline: deadline(),
                               operation: .init(operationID: fixture.ids.operation(41), attemptID: fixture.ids.attempt(41)))
    }

    func prompts(for request: DeviceSetupRequest, role: PairingRole = .active) -> DeviceSetupPairingPrompts {
        DeviceSetupPairingPrompts(expected: request.context, role: role, protocolKind: request.target.path.protocolKind,
                                  access: access) {
            guard self.foreground else { throw DeviceSetupIssue.unavailable }
            guard self.selected == request.target, self.scene == request.scene else { throw DeviceSetupIssue.stale }
        }
    }

    var access: DeviceSetupAccess {
        DeviceSetupAccess(clock: clock, deadline: { try self.deadline() },
                          current: { self.available ? .init(target: self.selected, interrupted: self.interrupted) : nil },
                          diagnostics: { request in
            if let gate = self.readGate { await gate.hold() }
            return try self.report(request)
        }, discover: { _ in
            AsyncThrowingStream { stream in
                for candidate in self.advertisements { stream.yield(candidate) }
                stream.finish()
            }
        }, stageFile: { _, request in
            if let gate = self.fileGate { await gate.hold() }
            if self.fileFlaw == .malformed { throw DeviceSetupIssue.invalidPairingFile }
            let context = request.context
            let protected = SecretInput(
                id: self.fixture.ids.effect(51).rawValue, issuer: .appPresentation, intendedConsumer: .pairing,
                purpose: .pairingCredential, operation: self.fileFlaw == .foreignProtectedSlot
                    ? OperationIdentity(operationID: self.fixture.ids.operation(80), attemptID: self.fixture.ids.attempt(80))
                    : context.operation, scope: context.scope, generations: context.generations, deadline: context.deadline
            )
            let target: DeviceRequestContext
            if self.fileFlaw == .differentDevice {
                let foreign = try Scope(installationID: self.fixture.ids.installation(), deviceID: self.fixture.ids.device(9))
                target = DeviceRequestContext(operation: context.operation, scope: foreign, generations: context.generations,
                                              deadline: context.deadline)
            } else {
                target = context
            }
            return try PairingInput(input: protected, expectedPeer: target.scope.deviceID ?? request.target.device,
                                    protocolKind: self.fileFlaw == .differentProtocol ? .lockdown : request.target.path.protocolKind,
                                    formatVersion: 1, claimedDigest: .init(digest: self.fixture.digest), context: target)
        }, sealPIN: { pin, challenge in
            XCTAssertEqual(pin.utf8.count, 6)
            self.pinsIssued += 1
            let context = challenge.context
            return SecretInput(id: self.fixture.ids.effect(55).rawValue, issuer: .appPresentation, intendedConsumer: .pairing,
                               purpose: .pairingChallenge, operation: context.operation, scope: context.scope,
                               generations: context.generations, deadline: context.deadline)
        }, livePeer: { _ in self.fixture.peer }, discardInput: { input, context in
            XCTAssertFalse(Task.isCancelled)
            XCTAssertTrue(context.owns(input, for: input.purpose))
            self.released.append(input)
            if self.cleanupFails { throw DeviceSetupIssue.cleanup }
        }, importRecord: { _, pending in try self.mutate(pending) }, pair: { pairing, decisions, _, pending in
            self.pairing.append(pairing)
            do { _ = try await decisions.request(pairing.decision, interaction: .backgroundReadOnly) }
            catch { self.headlessDecisionProblem = DeviceSetupIssue(error) }
            let answer = try await decisions.request(pairing.decision, interaction: .foreground)
            self.decisions.append(answer)
            try pairing.validateConsent(answer, in: DecisionValidationContext(operationID: pairing.context.operation.operationID,
                                                                               attemptID: pairing.context.operation.attemptID,
                                                                               generations: pairing.context.generations),
                                        currentScope: self.selected.scope, currentGenerations: self.selected.generations,
                                        at: self.clock.now())
            do { _ = try await decisions.request(pairing.decision, interaction: .foreground) }
            catch { self.repeatDecisionProblem = DeviceSetupIssue(error) }
            self.mutations.append(pending)
            return .init(pending: pending, outcome: .rejected(.wrongPIN))
        }, applyRoute: { _, pending in try self.mutate(pending) }, reconcile: { pending, request in
            self.reconciled.append(pending)
            return try self.recover?(pending, request) ?? .init(pending: pending, outcome: .unresolved(.unknown))
        }, openVPNSetup: {
            self.vpnOpens += 1
            return true
        })
    }

    private func deadline() throws -> MonotonicDeadline {
        try MonotonicDeadline.after(nanoseconds: 30_000_000_000, using: clock)
    }

    private func mutate(_ pending: DeviceSetupPending) throws -> DeviceSetupReceipt {
        mutations.append(pending)
        return try write?(pending) ?? .init(pending: pending, outcome: .rejected(.storage))
    }

    private func report(_ request: DeviceSetupRequest) throws -> DeviceSetupDiagnostics {
        let now = clock.now()
        let end = try now.advanced(byNanoseconds: ReadinessSnapshot.maximumCacheAgeNanoseconds)
        let target = request.target
        func fact(_ name: ReadinessFactName, _ source: ReadinessFactSource) throws -> ReadinessFact {
            let strength: EvidenceLevel = name == .authenticatedProtocol ? .cryptographicallyVerified : .independentlyObserved
            let remoteVPN = target.path.kind == .remote && (name == .vpnConfigured || name == .vpnConnected)
            let state = states[name] ?? (remoteVPN ? .notApplicable(.remoteRoute) : .observed(RedactedEvidence(level: strength)))
            if case .observed = state {
                let expiry = name == .requiredService ? try now.advanced(byNanoseconds: serviceLifetime) : end
                return try ReadinessFact(state: state, source: source, generations: target.generations, observedAt: now, expiresAt: expiry)
            }
            return try ReadinessFact(state: state, source: source, generations: target.generations)
        }
        let snapshot = try ReadinessSnapshot(
            expectedDevice: target.device, generations: target.generations, observedAt: now, expiresAt: end,
            vpnConfigured: fact(.vpnConfigured, .externalApplicationObservation), vpnConnected: fact(.vpnConnected, .systemObservation),
            deviceRoute: fact(.deviceRoute, .routeProbe), pairingRecord: fact(.pairingRecord, .pairingOwner),
            authenticatedProtocol: fact(.authenticatedProtocol, .authenticatedSession), requiredService: fact(.requiredService, .serviceProbe),
            operationPrerequisites: fact(.operationPrerequisites, .operationPlanner)
        )
        let cells = try target.capabilities.map { name, key in
            let changed = name == .diagnostics ? cellFlaw : nil
            let observedKey = changed == .anotherArtifact ? try CapabilityKey(
                backend: key.backend, artifactDigest: DeterministicOperationFixture.digest(88),
                osBuild: key.osBuild, deviceFamily: key.deviceFamily, protocolKind: key.protocolKind, route: key.route,
                service: key.service, featureVariant: key.featureVariant
            ) : key
            return try CapabilitySnapshot(target: changed == .anotherDevice ? fixture.ids.device(9) : target.device,
                                          capability: name, key: observedKey,
                                          status: statuses[name] ?? .qualified(fixture.ids.observation()),
                                          generations: target.generations,
                                          observedAt: changed == .futureObservation ? now.advanced(byNanoseconds: 9) : now, expiresAt: end)
        }
        return DeviceSetupDiagnostics(request: request, readiness: snapshot, capabilities: cells, vpn: vpn, proxy: proxy,
                                      record: hideRecord ? nil : record, listeners: request.target.path.kind == fixture.initial.path.kind ? [fixture.listener] : [])
    }
}
