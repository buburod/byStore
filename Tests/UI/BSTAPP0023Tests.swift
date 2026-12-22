import Foundation
import XCTest
import ByStoreDomain
#if os(iOS)
import SwiftUI
import UIKit
#endif
@testable import ByStore

@MainActor
final class BSTAPP0023Tests: XCTestCase {
    func testPlistTypesRoundTripAndDuplicateOrInvalidNestedValuesAreRejected() throws {
        let f = try EditorFixture()
        let input: [String: M08PropertyListValue] = [
            "example": .array([.boolean(true), .integer(42), .real(1.25), .string("á<&"),
                               .dictionary(["bytes": .data(Data([0, 3, 5]))]),
                               .date(Date(timeIntervalSince1970: 1_700_000_000))])
        ]
        let document = try BundleEditorDocument.propertyListText(input)
        let change = try BundleEditorDocument.propertyList(document, target: f.child)
        guard case .propertyList(.some(let plist)) = change else { return XCTFail("Expected typed plist") }
        XCTAssertEqual(plist.bundleIdentifier, f.child.originalBundleID)
        XCTAssertEqual(plist.values, input)
        for malformed in [
            "<key>private-key</key><array><dict><key>repeat</key><true/><key>repeat</key><false/></dict></array>",
            "<key>private-key</key><array><date>bad value</date></array>",
            "<key>private-key</key><array><integer>9223372036854775808</integer></array>",
            "<key>private-key</key><dict><key>missingValue</key></dict>",
            "<key>private-key</key><true>not Boolean</true>",
            "<key>private-key</key><data>bad*</data>",
            "<key>private-key</key><array>" + String(repeating: "<array>", count: 64)
                + String(repeating: "</array>", count: 64) + "</array>"
        ] {
            XCTAssertThrowsError(try BundleEditorDocument.propertyList(xml(malformed), target: f.child)) {
                XCTAssertEqual(InstalledPresentationIssue($0), .invalid)
                assertRedaction($0, ["private-key", "bad value"])
            }
        }
        let oversized = String(repeating: "a", count: Int(M08Settings.maximumPropertyListSerializedBytes * 6 + 1))
        XCTAssertThrowsError(try BundleEditorDocument.propertyList(oversized, target: f.child))
        XCTAssertThrowsError(try BundleEditorDocument.propertyList("<!DOCTYPE plist>" + document, target: f.child))
    }

    func testOwnerPreviewsOnlyExactTargetAndCancelledPreviewRetainsLastGood() async throws {
        let f = try EditorFixture()
        let owner = EditorOwner(f)
        let model = owner.model()
        await model.reload()?.value
        XCTAssertEqual(model.selection, f.main.path)
        XCTAssertTrue(f.original.usesSheet(for: .propertyList))
        XCTAssertFalse(f.original.usesSheet(for: .entitlements))

        model.select(f.child.path)
        for appWideKind in [BundleEditorKind.identifier, .icon, .extensions] {
            model.begin(appWideKind)
            XCTAssertNil(model.anchor)
        }
        model.begin(.propertyList)
        let anchor = try XCTUnwrap(model.anchor)
        let bad = try BundleEditorDocument.propertyList(xml("<key>CFBundleIdentifier</key><string>com.bad.id</string>"), target: f.child)
        await model.prepare(bad, for: anchor)?.value
        XCTAssertEqual(model.issue, .invalid)
        let fromOtherPath = try BundleEditorDocument.propertyList(xml("<key>Label</key><string>New</string>"), target: f.main)
        await model.prepare(fromOtherPath, for: anchor)?.value
        XCTAssertEqual(model.issue, .invalid)
        XCTAssertTrue(owner.prepared.isEmpty)

        let candidate = try BundleEditorDocument.propertyList(xml("<key>Label</key><string>private-caption</string>"), target: f.child)
        await model.prepare(candidate, for: anchor)?.value
        let review = try XCTUnwrap(model.preview)
        XCTAssertEqual(review.anchor.target, f.child)
        XCTAssertEqual(review.anchor.subject.generations, f.subject.generations)
        XCTAssertEqual(review.anchor.manifestRevision, f.original.manifest.revision)
        XCTAssertEqual(review.anchor.expectedRevision, f.original.artifacts.revision)
        XCTAssertNotEqual(anchor.target.originalBundleID.rawValue, anchor.target.effectiveBundleID.rawValue)
        assertRedaction(review, ["private-caption", f.child.effectiveBundleID.rawValue, f.child.path.rawValue])
        model.select(f.main.path)
        XCTAssertNil(model.save(review))
        XCTAssertEqual(model.snapshot, f.original)
        XCTAssertTrue(owner.saved.isEmpty)
    }

    func testAggregatePlistBudgetRejectsTheWholeCandidateBeforeSave() async throws {
        let f = try EditorFixture()
        let owner = EditorOwner(f)
        let bytes = Data(repeating: 0x41, count: 600_000)
        let existing = try M08PropertyListOverride(bundleIdentifier: f.main.originalBundleID, values: ["blob": .data(bytes)])
        let requested = try M08PropertyListOverride(bundleIdentifier: f.child.originalBundleID, values: ["blob": .data(bytes)])
        let retained = try f.snapshot(propertyLists: [existing])
        owner.persisted = retained
        let model = owner.model()
        await model.reload()?.value
        model.select(f.child.path)
        model.begin(.propertyList)
        let anchor = try XCTUnwrap(model.anchor)
        await model.prepare(.propertyList(requested), for: anchor)?.value
        XCTAssertEqual(model.issue, .invalid)
        XCTAssertNil(model.preview)
        XCTAssertEqual(model.snapshot, retained)
        XCTAssertTrue(owner.saved.isEmpty)
    }

    func testPlistSaveCommitsOnlyExtensionAndAReopenedEditorReadsOwnerState() async throws {
        let f = try EditorFixture()
        let owner = EditorOwner(f)
        let first = owner.model()
        await first.reload()?.value
        first.select(f.child.path)
        let added = try M08PropertyListOverride(bundleIdentifier: f.child.originalBundleID, values: ["Feature": .boolean(false)])
        let ownerNext = try f.snapshot(artifactRevision: 12, propertyLists: f.original.artifacts.propertyListOverrides.orEmpty + [added])
        owner.commit = { preview in
            XCTAssertEqual(preview.change, .propertyList(added))
            owner.persisted = ownerNext
            return .init(anchor: preview.anchor, outcome: .committed(ownerNext))
        }
        let reviewed = try await review(.propertyList(added), with: first)
        let save = try XCTUnwrap(first.save(reviewed))
        XCTAssertNil(first.save(reviewed))
        await save.value
        XCTAssertTrue(first.didSave)
        XCTAssertEqual(first.snapshot, ownerNext)
        XCTAssertEqual(first.snapshot?.provisioning, f.original.provisioning)
        XCTAssertEqual(first.snapshot?.targets, f.original.targets)
        let reopened = owner.model()
        await reopened.reload()?.value
        XCTAssertEqual(reopened.snapshot, ownerNext)
        XCTAssertEqual(owner.saved, [reviewed.anchor])
    }

    func testEntitlementsUseExactTypesAndOwnerValidationCannotBeReplacedByParsing() async throws {
        let f = try EditorFixture()
        let owner = EditorOwner(f)
        let model = owner.model()
        await model.reload()?.value
        model.select(f.child.path)
        let text = xml("<key>custom-feature</key><array><string>private-entitlement</string></array>")
        let change = try BundleEditorDocument.entitlements(text, target: f.child)
        guard case .entitlements(.some(let candidate)) = change else { return XCTFail("Expected owner candidate") }
        XCTAssertEqual(candidate.bundleIdentifier, f.child.effectiveBundleID)
        XCTAssertEqual(candidate.requestedEntitlements.entries.map(\.value), [.strings(["private-entitlement"])])
        for bad in ["<dict><key>nested</key><true/></dict>", "<array><array/></array>", "<real>1.0</real>", "<array><integer>1</integer></array>"] {
            XCTAssertThrowsError(try BundleEditorDocument.entitlements(xml("<key>private-key</key>" + bad), target: f.child)) {
                XCTAssertEqual(InstalledPresentationIssue($0), .invalid)
                assertRedaction($0, ["private-key", "private-entitlement"])
            }
        }
        owner.validationIssue = .missingEntitlement
        model.begin(.entitlements)
        let invalid = try XCTUnwrap(model.anchor)
        await model.prepare(change, for: invalid)?.value
        XCTAssertEqual(model.issue, .declined)
        XCTAssertNil(model.preview)
        XCTAssertTrue(owner.saved.isEmpty)
        XCTAssertEqual(model.snapshot, f.original)

        owner.validationIssue = nil
        let accepted = try await review(change, with: model)
        XCTAssertEqual(accepted.change, change)
        let next = try f.snapshot(provisioningRevision: 8, entitlements: [candidate])
        owner.commit = { .init(anchor: $0.anchor, outcome: .committed(next)) }
        await model.save(accepted)?.value
        XCTAssertEqual(model.snapshot?.provisioning.entitlementOverrides, [candidate])
        XCTAssertEqual(model.snapshot?.artifacts, f.original.artifacts)
    }

    func testProfileAssignmentUsesPerPathOfferAndCurrentTeamDeviceCertificateAndExpiry() async throws {
        let f = try EditorFixture()
        let owner = EditorOwner(f)
        let model = owner.model()
        await model.reload()?.value
        model.select(f.child.path)
        model.begin(.profile)
        let anchor = try XCTUnwrap(model.anchor)
        await model.prepare(.profile(.assign(f.mainProfile)), for: anchor)?.value
        XCTAssertEqual(model.issue, .declined)
        XCTAssertTrue(owner.prepared.isEmpty)

        for failure: ProfileValidationIssue in [.wrongOwner, .wrongDevice, .wrongCertificate, .expired, .untrustedCMS, .bundleIdentifierMismatch] {
            owner.validationIssue = failure
            model.begin(.profile)
            let current = try XCTUnwrap(model.anchor)
            await model.prepare(.profile(.assign(f.childProfile)), for: current)?.value
            XCTAssertEqual(model.issue, .declined, "\(failure)")
            XCTAssertNil(model.preview)
            XCTAssertEqual(model.snapshot, f.original)
        }
        owner.validationIssue = nil
        let success = try await review(.profile(.assign(f.childProfile)), with: model)
        let hint = try M07ProfileAssignment(bundleIdentifier: f.child.effectiveBundleID, profileUUID: f.childProfile.uuid)
        let saved = try f.snapshot(provisioningRevision: 8, assignments: f.original.provisioning.assignedProfileHints + [hint])
        owner.commit = { .init(anchor: $0.anchor, outcome: .committed(saved)) }
        await model.save(success)?.value
        XCTAssertEqual(model.snapshot?.provisioning.profileHint(for: f.main.effectiveBundleID), f.mainProfile.uuid)
        XCTAssertEqual(model.snapshot?.provisioning.profileHint(for: f.child.effectiveBundleID), f.childProfile.uuid)
        XCTAssertEqual(model.snapshot?.artifacts, f.original.artifacts)
    }

    func testProtectedProfileImportBindsExactOperationDeviceCertificateAndReference() async throws {
        let f = try EditorFixture()
        let owner = EditorOwner(f)
        let model = owner.model()
        await model.reload()?.value
        model.select(f.child.path)
        let document = URL(fileURLWithPath: "/synthetic/private-profile.mobileprovision")
        for defect: EditorFixture.ProfileDefect in [.signature, .device, .certificate, .digest] {
            owner.profileDefect = defect
            model.begin(.profile)
            let anchor = try XCTUnwrap(model.anchor)
            await model.prepareFile(document, for: anchor)?.value
            XCTAssertEqual(model.issue, .declined)
            XCTAssertNil(model.preview)
            XCTAssertEqual(model.snapshot, f.original)
        }
        owner.profileDefect = nil
        model.begin(.profile)
        let anchor = try XCTUnwrap(model.anchor)
        await model.prepareFile(document, for: anchor)?.value
        let preview = try XCTUnwrap(model.preview)
        guard case .profile(.importProtected(let imported, let reference)) = preview.change
        else { return XCTFail("Expected protected profile") }
        XCTAssertEqual(imported.operation, anchor.operation)
        XCTAssertEqual(imported.target, f.child)
        XCTAssertEqual(imported.scope.generations, f.subject.generations)
        let hint = try M07ProfileAssignment(bundleIdentifier: f.child.effectiveBundleID, profileUUID: imported.profile.profileUUID)
        let saved = try f.snapshot(provisioningRevision: 8, assignments: f.original.provisioning.assignedProfileHints + [hint],
                                   protectedProfiles: [reference])
        owner.commit = { .init(anchor: $0.anchor, outcome: .committed(saved)) }
        await model.save(preview)?.value
        XCTAssertEqual(model.snapshot?.provisioning.protectedProfileOverrides, [reference])
        XCTAssertEqual(owner.saved.count, 1)
        assertRedaction(preview, [document.path, f.child.effectiveBundleID.rawValue])
    }

    func testIdentifierRequiresExactOwnerTransformationAndValidCollisionFreeExtensionGraph() async throws {
        let f = try EditorFixture()
        let owner = EditorOwner(f)
        let model = owner.model()
        await model.reload()?.value
        model.begin(.identifier)
        let first = try XCTUnwrap(model.anchor)
        await model.prepare(.identifier(.init(rawValue: "bad id"), appendTeamID: true), for: first)?.value
        XCTAssertEqual(model.issue, .invalid)
        XCTAssertTrue(owner.prepared.isEmpty)

        let value = EffectiveBundleID(rawValue: "com.example.private-new")
        for defect: EditorFixture.IdentifierDefect in [.prefix, .collision, .wrongMain] {
            owner.identifierDefect = defect
            model.begin(.identifier)
            let requested = try XCTUnwrap(model.anchor)
            await model.prepare(.identifier(value, appendTeamID: true), for: requested)?.value
            XCTAssertEqual(model.issue, .invalid)
            XCTAssertNil(model.preview)
            XCTAssertEqual(model.snapshot, f.original)
        }
        owner.identifierDefect = nil
        let accepted = try await review(.identifier(value, appendTeamID: true), with: model)
        guard case .provisioning(let plan, _) = accepted.evidence else { return XCTFail("Expected M07 proof") }
        XCTAssertEqual(plan.targets.first?.effectiveBundleID.rawValue, value.rawValue + "." + f.team.rawValue)
        XCTAssertTrue(plan.targets.dropFirst().allSatisfy {
            $0.effectiveBundleID.rawValue.hasPrefix(value.rawValue + "." + f.team.rawValue + ".")
        })
        let saved = try f.snapshot(provisioningRevision: 8, identifier: value)
        owner.commit = { .init(anchor: $0.anchor, outcome: .committed(saved)) }
        await model.save(accepted)?.value
        XCTAssertEqual(model.snapshot?.provisioning.customBundleIdentifier, value)
        XCTAssertEqual(model.snapshot?.targets, f.original.targets)
        XCTAssertEqual(model.snapshot?.extensionPolicy, f.original.extensionPolicy)
    }

    func testIconEditorRequiresTheExactInstalledApplication() async throws {
        let f = try EditorFixture()
        let owner = EditorOwner(f)
        let model = owner.model()
        await model.reload()?.value
        model.begin(.icon)
        XCTAssertNil(model.anchor)
        XCTAssertTrue(owner.prepared.isEmpty)
    }

    func testPropertyListEditorPreservesFractionalDatesWhenReopeningAnExistingOverride() throws {
        let f = try EditorFixture()
        let date = Date(timeIntervalSince1970: 1_700_000_000.123456)
        let saved: [String: M08PropertyListValue] = ["A date": .array([.date(date), .string("other value")])]
        let reopened = try BundleEditorDocument.propertyListText(saved)
        let result = try BundleEditorDocument.propertyList(reopened, target: f.child)
        guard case .propertyList(.some(let candidate)) = result else { return XCTFail("Expected typed plist") }
        XCTAssertEqual(candidate.values, saved)
    }

    func testIconCancellationCleansTheExactLeaseAndCannotChangeTheSavedIcon() async throws {
        let f = try EditorFixture(installed: true)
        let owner = EditorOwner(f)
        let model = owner.model()
        await model.reload()?.value
        model.begin(.icon)
        let anchor = try XCTUnwrap(model.anchor)
        let gate = EditorGate()
        owner.prepareGate = gate
        let url = URL(fileURLWithPath: "/synthetic/private-icon.png")
        let preparing = try XCTUnwrap(model.prepareFile(url, for: anchor))
        await gate.waitForArrival()
        model.endEdit()
        gate.resume()
        await preparing.value
        XCTAssertNil(model.preview)
        XCTAssertEqual(owner.discarded, [anchor])
        XCTAssertEqual(model.snapshot?.artifacts.alternateIcon, f.original.artifacts.alternateIcon)
        XCTAssertTrue(owner.saved.isEmpty)
        owner.prepareGate = nil

        model.begin(.icon)
        let newAnchor = try XCTUnwrap(model.anchor)
        await model.prepareFile(url, for: newAnchor)?.value
        let accepted = try XCTUnwrap(model.preview)
        let icon = try f.icon(for: f.main)
        XCTAssertEqual(accepted.change, .icon(icon))
        let saved = try f.snapshot(artifactRevision: 12, icon: icon)
        owner.commit = { .init(anchor: $0.anchor, outcome: .committed(saved)) }
        await model.save(accepted)?.value
        XCTAssertEqual(model.snapshot?.artifacts.alternateIcon, icon)
    }

    func testAllExtensionPoliciesRemainDistinctAndReuseNeedsTheExactCommonProfile() async throws {
        let f = try EditorFixture()
        for policy in M08AppExtensionCustomization.allCases {
            let owner = EditorOwner(f)
            let model = owner.model()
            await model.reload()?.value
            if policy == .useMainProfile {
                owner.mismatchedReuse = true
                model.begin(.extensions)
                let anchor = try XCTUnwrap(model.anchor)
                await model.prepare(.extensions(policy), for: anchor)?.value
                XCTAssertNotNil(model.issue)
                XCTAssertNil(model.preview)
                XCTAssertTrue(owner.saved.isEmpty)
                XCTAssertEqual(model.snapshot, f.original)
            }
            owner.mismatchedReuse = false
            let preview = try await review(.extensions(policy), with: model)
            XCTAssertEqual(preview.anchor.kind.owner, .artifacts)
            let saved = try f.snapshot(artifactRevision: 12, policy: policy)
            owner.commit = { .init(anchor: $0.anchor, outcome: .committed(saved)) }
            await model.save(preview)?.value
            XCTAssertEqual(model.snapshot?.extensionPolicy, policy)
            XCTAssertEqual(model.snapshot?.provisioning, f.original.provisioning)
        }
    }

    func testSceneRetargetDeadlineAndFailedCleanupPreserveThePrimaryResult() async throws {
        let f = try EditorFixture()
        let owner = EditorOwner(f)
        let model = owner.model()
        await model.reload()?.value
        owner.cleanupFails = true
        for stale in [true, false] {
            model.begin(.propertyList)
            let anchor = try XCTUnwrap(model.anchor)
            let gate = EditorGate()
            owner.prepareGate = gate
            let preparing = try XCTUnwrap(model.prepare(.propertyList(nil), for: anchor))
            await gate.waitForArrival()
            if stale { owner.newScene() } else { owner.clock.advance(by: 100) }
            gate.resume()
            await preparing.value
            XCTAssertEqual(model.issue, stale ? .stale : .expired)
            XCTAssertTrue(owner.discarded.contains(anchor))
            XCTAssertEqual(model.snapshot, f.original)
            XCTAssertTrue(owner.saved.isEmpty)
            await model.reload()?.value
        }
        owner.prepareGate = nil
        let accepted = try await review(.propertyList(nil), with: model)
        let submission = try XCTUnwrap(model.save(accepted))
        model.disappear()
        await submission.value
        XCTAssertTrue(owner.saved.isEmpty)
        XCTAssertTrue(owner.discarded.contains(accepted.anchor))
    }

    func testPartialAndUnknownCommitsBlockRetryAndReconcileOriginalAfterReopen() async throws {
        let f = try EditorFixture()
        for outcome in [InstalledPresentationIssue.partial, .unknown] {
            let owner = EditorOwner(f)
            let model = owner.model()
            await model.reload()?.value
            let accepted = try await review(.propertyList(nil), with: model)
            let new = try f.snapshot(artifactRevision: 12, propertyLists: [])
            owner.commit = { preview in
                owner.interrupted = preview
                return .init(anchor: preview.anchor, outcome: .unresolved(outcome))
            }
            await model.save(accepted)?.value
            XCTAssertEqual(model.issue, outcome)
            XCTAssertEqual(model.snapshot, f.original)
            XCTAssertNil(model.reload())
            XCTAssertNil(model.save(accepted))
            model.begin(.icon)
            XCTAssertNil(model.anchor)
            XCTAssertTrue(owner.discarded.isEmpty)

            owner.newScene()
            let reopened = owner.model()
            await reopened.reload()?.value
            XCTAssertEqual(reopened.unresolved, accepted.anchor)
            XCTAssertEqual(reopened.snapshot, f.original)
            owner.recover = { anchor in
                owner.interrupted = nil
                owner.persisted = new
                return .init(anchor: anchor, outcome: .committed(new))
            }
            await reopened.reconcile()?.value
            XCTAssertEqual(reopened.snapshot, new)
            XCTAssertNil(reopened.unresolved)
            XCTAssertEqual(owner.saved, [accepted.anchor])
            XCTAssertEqual(owner.reconciled, [accepted.anchor])
        }
    }

    func testStaleOwnerStorageFailureAndUnrelatedMutationCannotPublishAnAcceptedSnapshot() async throws {
        let f = try EditorFixture()
        let owner = EditorOwner(f)
        let model = owner.model()
        await model.reload()?.value
        for defect in [InstalledPresentationIssue.storage, .stale] {
            let preview = try await review(.propertyList(nil), with: model)
            owner.commit = { .init(anchor: $0.anchor, outcome: .rejected(defect)) }
            await model.save(preview)?.value
            XCTAssertEqual(model.issue, defect)
            XCTAssertEqual(model.snapshot, f.original)
            XCTAssertNil(model.unresolved)
        }
        model.select(f.child.path)
        model.begin(.propertyList)
        XCTAssertNil(model.anchor)
        await model.reload()?.value
        model.select(f.main.path)
        let next = try await review(.propertyList(nil), with: model)
        let changedOtherOwner = try f.snapshot(provisioningRevision: 8, artifactRevision: 12, propertyLists: [])
        owner.commit = { .init(anchor: $0.anchor, outcome: .committed(changedOtherOwner)) }
        await model.save(next)?.value
        XCTAssertEqual(model.snapshot, f.original)
        XCTAssertEqual(model.unresolved, next.anchor)
        XCTAssertEqual(model.issue, .unknown)
        assertRedaction(try XCTUnwrap(model.issue), [f.main.originalBundleID.rawValue, f.team.rawValue])
    }

    func testScopeAndReadbackFencesRejectOtherAppOrPlanWithNoPartialEditorState() async throws {
        let f = try EditorFixture()
        let owner = EditorOwner(f)
        let model = owner.model()
        owner.persisted = try EditorFixture(ordinal: 2).original
        await model.reload()?.value
        XCTAssertEqual(model.issue, .stale)
        XCTAssertNil(model.snapshot)
        owner.persisted = f.original
        await model.reload()?.value
        owner.oldPlan = true
        model.begin(.profile)
        let anchor = try XCTUnwrap(model.anchor)
        await model.prepare(.profile(.assign(f.mainProfile)), for: anchor)?.value
        XCTAssertEqual(model.issue, .declined)
        XCTAssertNil(model.preview)
        XCTAssertEqual(model.snapshot, f.original)
    }

    #if os(iOS)
    func testBundleCustomizationRendersInTheApplicationHost() throws {
        let f = try EditorFixture()
        let owner = EditorOwner(f)
        let controller = UIHostingController(rootView: BundleCustomizationView(
            subject: f.subject, access: owner.access, scene: { owner.scene }
        ))
        controller.loadViewIfNeeded()
        controller.view.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        controller.view.layoutIfNeeded()
        XCTAssertTrue(controller.isViewLoaded)
        XCTAssertNotNil(controller.view)
    }
    #endif

    private func review(_ change: BundleEditorChange, with model: BundleCustomizationModel) async throws -> BundleEditorPreview {
        model.begin(change.kind)
        let anchor = try XCTUnwrap(model.anchor)
        await model.prepare(change, for: anchor)?.value
        return try XCTUnwrap(model.preview)
    }

    private func xml(_ fields: String) -> String { "<plist><dict>" + fields + "</dict></plist>" }

    private func assertRedaction(_ value: Any, _ secrets: [String], file: StaticString = #filePath, line: UInt = #line) {
        for text in [String(describing: value), String(reflecting: value)] {
            for secret in secrets { XCTAssertFalse(text.contains(secret), file: file, line: line) }
        }
    }
}

private extension Optional where Wrapped == [M08PropertyListOverride] {
    var orEmpty: Wrapped { self ?? [] }
}

private struct EditorFixture {
    enum ProfileDefect { case signature, device, certificate, digest }
    enum IdentifierDefect { case prefix, collision, wrongMain }

    let ids = DeterministicTestIdentifiers(namespace: 23)
    let date = Date(timeIntervalSince1970: 1_800_000_000)
    let team = AppleTeamID(rawValue: "EDIT012345")
    let subject: BundleEditorSubject
    let original: BundleEditorSnapshot
    let main: BundleTarget
    let child: BundleTarget
    let peer: BundleTarget
    let mainProfile: BundleEditorProfile
    let childProfile: BundleEditorProfile

    init(ordinal: UInt32 = 1, installed: Bool = false) throws {
        let root = try BundleRelativePath(rawValue: "Payload/Synthetic.app")
        let entitlements = try ProvisioningEntitlements(entries: [])
        main = try BundleTarget(path: root, kind: .application, originalBundleID: .init(rawValue: "com.private.original"),
                                effectiveBundleID: .init(rawValue: "com.private.effective"), entitlements: entitlements)
        child = try BundleTarget(path: .init(rawValue: root.rawValue + "/PlugIns/First/Widget.appex"),
                                 kind: .appExtension, parentPath: root, originalBundleID: .init(rawValue: "com.private.original.first"),
                                 effectiveBundleID: .init(rawValue: "com.private.effective.first"), entitlements: entitlements)
        peer = try BundleTarget(path: .init(rawValue: root.rawValue + "/PlugIns/Second/Widget.appex"),
                                kind: .appExtension, parentPath: root, originalBundleID: .init(rawValue: "com.private.original.second"),
                                effectiveBundleID: .init(rawValue: "com.private.effective.second"), entitlements: entitlements)
        let hash = try DeterministicOperationFixture.digest(UInt8(ordinal))
        let artifactID = ArtifactID(digest: .init(digest: hash), kind: .init(rawValue: "ipa"))
        let manifest = try BundleManifest(id: .init(digest: hash), artifactID: artifactID, revision: 3,
                                          originalMainBundleID: main.originalBundleID,
                                          targets: [main, child, peer].map { target in
            try ManifestTarget(path: target.path, kind: target.kind == .application ? .mainApplication : .appExtension,
                               parentPath: target.parentPath, originalBundleID: target.originalBundleID,
                               executablePath: .init(rawValue: target.path.rawValue + "/Program"), executableDigest: hash,
                               infoPlistDigest: hash, byteCount: 128)
        }, platform: .init(rawValue: "ios"), expandedByteCount: 384)
        let source = SourceID(rawValue: UUID(uuid: (0xB5, 0x57, 0x17, 0, 0, 0, 0x40, 0, 0x80, 0, 0, 0, 0, 0, 0, 1)))
        let key = InstalledApplicationKey(deviceID: ids.device(), effectiveBundleID: main.effectiveBundleID)
        let scope = try SettingScope(
            installationID: ids.installation(ordinal), accountID: ids.account(), teamID: team, deviceID: ids.device(),
            appID: installed ? .installed(key) : .catalog(SourceApplicationKey(sourceID: source, originalBundleID: main.originalBundleID)),
            sourceID: installed ? nil : source
        )
        let record = installed ? try InstalledApplicationRecord(
            installedApplicationID: .init(rawValue: ids.effect(70).rawValue), key: key, revision: .init(rawValue: 9),
            scope: scope.identity, mainBundlePath: main.path, originalMainBundleID: main.originalBundleID,
            extensions: [child, peer].map {
                try InstalledExtensionRecord(path: $0.path, parentPath: root, originalBundleID: $0.originalBundleID,
                                             effectiveBundleID: $0.effectiveBundleID)
            }, artifactID: manifest.artifactID, manifestID: manifest.id, profileBindings: [], version: "1.0",
            installedAt: date, activity: .active, evidence: RedactedEvidence(level: .independentlyObserved)
        ) : nil
        subject = try BundleEditorSubject(scope: scope, configurationRevision: .init(rawValue: 5),
                                          generations: .init(account: .init(rawValue: 2), session: .init(rawValue: 3),
                                                             team: .init(rawValue: 4), device: .init(rawValue: 5)),
                                          installed: record)
        mainProfile = try BundleEditorProfile(id: .init(digest: DeterministicOperationFixture.digest(40)),
                                              uuid: ids.effect(40).rawValue, name: CatalogText("Private Main Profile"),
                                              expiresAt: date.addingTimeInterval(100))
        childProfile = try BundleEditorProfile(id: .init(digest: DeterministicOperationFixture.digest(41)),
                                               uuid: ids.effect(41).rawValue, name: CatalogText("Private Extension Profile"),
                                               expiresAt: date.addingTimeInterval(100))
        original = try BundleEditorSnapshot(
            subject: subject, manifest: manifest, targets: [main, child, peer], provisioning: M07ApplicationConfiguration(
                scope: scope, revision: .init(rawValue: 7), assignedProfileHints: [
                    M07ProfileAssignment(bundleIdentifier: main.effectiveBundleID, profileUUID: mainProfile.uuid)
                ]
            ),
            artifacts: M08ApplicationConfiguration(scope: scope, revision: .init(rawValue: 11), propertyListOverrides: [
                M08PropertyListOverride(bundleIdentifier: main.originalBundleID, values: ["Feature": .boolean(true)])
            ]),
            profiles: [main.path: [mainProfile], child.path: [childProfile]],
            prefersPropertyListSheet: true, prefersEntitlementsSheet: false, extensionPolicy: .promptUser
        )
    }

    func snapshot(
        provisioningRevision: UInt64 = 7, artifactRevision: UInt64 = 11,
        assignments: [M07ProfileAssignment]? = nil, identifier: EffectiveBundleID? = nil,
        entitlements: [M07EntitlementOverride]? = nil, protectedProfiles: [M07ProtectedProfileOverride]? = nil,
        propertyLists: [M08PropertyListOverride]? = nil, icon: M08AlternateIconOverride? = nil,
        policy: M08AppExtensionCustomization = .promptUser
    ) throws -> BundleEditorSnapshot {
        try BundleEditorSnapshot(
            subject: subject, manifest: original.manifest, targets: original.targets,
            provisioning: M07ApplicationConfiguration(
                scope: subject.scope, revision: .init(rawValue: provisioningRevision),
                assignedProfileHints: assignments ?? original.provisioning.assignedProfileHints,
                customBundleIdentifier: identifier, entitlementOverrides: entitlements,
                protectedProfileOverrides: protectedProfiles
            ),
            artifacts: M08ApplicationConfiguration(scope: subject.scope, revision: .init(rawValue: artifactRevision),
                                                  propertyListOverrides: propertyLists ?? original.artifacts.propertyListOverrides,
                                                  alternateIcon: icon),
            profiles: original.profiles, prefersPropertyListSheet: original.prefersPropertyListSheet,
            prefersEntitlementsSheet: original.prefersEntitlementsSheet, extensionPolicy: policy
        )
    }

    func icon(for target: BundleTarget) throws -> M08AlternateIconOverride {
        let reference = try ArtifactRef(
            id: ArtifactID(digest: .init(digest: DeterministicOperationFixture.digest(51)), kind: .init(rawValue: "png")),
            byteCount: 64, manifestID: original.manifest.id, storageReferenceID: ids.effect(51).rawValue
        )
        return try M08AlternateIconOverride(protectedPNG: reference, targetBundleIdentifier: target.effectiveBundleID,
                                           pixelWidth: 120, pixelHeight: 120)
    }

    func importedProfile(for anchor: BundleEditAnchor, defect: ProfileDefect?) throws -> BundleEditorChange {
        let profileID = try ProfileID(digest: DeterministicOperationFixture.digest(42))
        let scope = try AccountTeamScope(scope: subject.scope.identity, generations: subject.generations)
        let input = try ProfileInput(referenceID: ids.effect(42).rawValue, expectedDigest: profileID, scope: scope,
                                     operation: anchor.operation, deadline: anchor.deadline)
        let profile = try ProvisioningProfile(
            profileID: profileID, profileUUID: ids.effect(43).rawValue, accountTeam: AccountTeamKey(accountID: ids.account(), appleTeamID: team),
            bundlePattern: .exact(anchor.target.effectiveBundleID), createdAt: date.addingTimeInterval(-60), expiresAt: date.addingTimeInterval(60),
            certificateIDs: [.init(digest: DeterministicOperationFixture.digest(defect == .certificate ? 61 : 60))],
            deviceIdentifiers: [PortalDeviceIdentifier(rawValue: defect == .device ? "synthetic-foreign-device" : "synthetic-profile-device")],
            appGroups: [], capabilities: [], entitlements: anchor.target.entitlements,
            signatureTrust: defect == .signature ? .unverified : .cryptographicallyVerified,
            trustEvidence: defect == .signature ? nil : ProfileTrustEvidence(profileID: profileID, evidenceLevel: .cryptographicallyVerified, verifiedAt: date)
        )
        let candidate = try ProfileCandidate(input: input, target: anchor.target, profile: profile, at: .init(uptimeNanoseconds: 0))
        let bytes = try ArtifactRef(id: .init(digest: .init(digest: defect == .digest ? DeterministicOperationFixture.digest(44) : profileID.digest),
                                              kind: .init(rawValue: "mobileprovision")),
                                    byteCount: 128, storageReferenceID: input.referenceID)
        return .profile(.importProtected(candidate, try M07ProtectedProfileOverride(bundleIdentifier: anchor.target.effectiveBundleID,
                                                                                     protectedProfile: bytes)))
    }

    func prepare(
        _ anchor: BundleEditAnchor, change: BundleEditorChange, validationIssue: ProfileValidationIssue?,
        identifierDefect: IdentifierDefect?, mismatchedReuse: Bool, oldPlan: Bool
    ) throws -> BundleEditorPreview {
        if anchor.kind.owner == .artifacts, change != .extensions(.useMainProfile) {
            return BundleEditorPreview(anchor: anchor, change: change, evidence: .artifact)
        }
        let targets = try plannedTargets(change, anchor: anchor, defect: identifierDefect)
        let plan = try authorization(anchor: anchor, targets: targets, oldPlan: oldPlan)
        let proofs = try targets.map { target in
            let profile: ProfileID
            switch change {
            case .profile(.assign(let choice)) where target.path == anchor.target.path: profile = choice.id
            case .profile(.importProtected(let imported, _)) where target.path == anchor.target.path: profile = imported.profileID
            case .extensions(.useMainProfile) where !mismatchedReuse: profile = mainProfile.id
            default: profile = target.path == main.path ? mainProfile.id : childProfile.id
            }
            return try TargetProfileValidation(targetPath: target.path, profileID: profile,
                                               issues: target.path == anchor.target.path ? validationIssue.map { [$0] } ?? [] : [])
        }
        let validation = try ProfileValidation(
            planRevision: plan.planRevision, profileSetRevision: 1, evaluatedAt: date,
            outcome: validationIssue == nil ? .authorized : .incompatible, targets: proofs
        )
        return BundleEditorPreview(anchor: anchor, change: change, evidence: .provisioning(plan, validation))
    }

    private func plannedTargets(
        _ change: BundleEditorChange, anchor: BundleEditAnchor, defect: IdentifierDefect?
    ) throws -> [BundleTarget] {
        try original.targets.map { target in
            let bundle: EffectiveBundleID
            let entitlements: ProvisioningEntitlements
            switch change {
            case .identifier(let value, let appendTeamID):
                let requested = value?.rawValue ?? main.originalBundleID.rawValue
                let base = defect == .wrongMain ? "com.private.unrequested" : requested + (appendTeamID ? "." + team.rawValue : "")
                let suffix: String
                if target == main { suffix = "" }
                else if defect == .collision { suffix = ".same" }
                else { suffix = String(target.originalBundleID.rawValue.dropFirst(main.originalBundleID.rawValue.count)) }
                bundle = .init(rawValue: defect == .prefix && target == child ? "com.foreign.bundle" : base + suffix)
                entitlements = target.entitlements
            case .entitlements(.some(let overrides)) where target == anchor.target:
                bundle = target.effectiveBundleID
                entitlements = overrides.requestedEntitlements
            default:
                bundle = target.effectiveBundleID
                entitlements = target.entitlements
            }
            return try BundleTarget(path: target.path, kind: target.kind, parentPath: target.parentPath,
                                    originalBundleID: target.originalBundleID, effectiveBundleID: bundle, entitlements: entitlements)
        }
    }

    private func authorization(anchor: BundleEditAnchor, targets: [BundleTarget], oldPlan: Bool) throws -> BundleAuthorizationPlan {
        let generations = subject.generations
        let scope = try AccountTeamScope(scope: subject.scope.identity, generations: generations)
        let accountTeam = AccountTeamKey(accountID: ids.account(), appleTeamID: team)
        let certID = try CertificateID(digest: DeterministicOperationFixture.digest(60))
        let fingerprint = try PublicKeyFingerprint(digest: DeterministicOperationFixture.digest(62))
        let key = SigningIdentityKey(certificateID: certID, keyID: .init(rawValue: ids.effect(62).rawValue),
                                     publicKeyFingerprint: fingerprint, accountTeam: accountTeam)
        let keyGenerations = ContextGenerations(account: generations.account, team: generations.team)
        let identity = try IdentitySelection(identityID: .init(rawValue: ids.effect(63).rawValue), signingKey: key,
                                             keyOwner: .team(accountTeam), keyGenerations: keyGenerations,
                                             policy: IdentityPolicy(use: .appleService, requiresTrustedIssuer: false,
                                                                    requiresPositiveRevocationEvidence: false,
                                                                    maximumRevocationEvidenceAgeSeconds: nil))
        let certificate = try CertificateMetadata(
            certificateID: key.certificateID, publicKeyFingerprint: fingerprint,
            subject: CertificateDistinguishedName(rawValue: "CN=Synthetic Editor Key"),
            issuer: CertificateDistinguishedName(rawValue: "CN=Synthetic Issuer"), teamClaim: accountTeam, remoteCertificateID: nil,
            validity: CertificateValidity(notBefore: date.addingTimeInterval(-10), notAfter: date.addingTimeInterval(300)),
            issuerTrust: .trusted, revocation: CertificateRevocationEvidence(status: .good, evidenceLevel: .serviceAcknowledged, observedAt: date)
        )
        let identityReport = try IdentityReport(
            identityID: identity.identityID, signingKey: identity.signingKey, keyOwner: identity.keyOwner,
            scope: scope.scope, generations: keyGenerations, revision: .init(rawValue: 1), lifecycleStatus: .active,
            keyAvailability: .available, keyCorrespondence: .verified, certificate: certificate,
            profileMembership: IdentityProfileMembership(status: .none, profileIDs: []), observedAt: date
        )
        let device = try PortalDeviceIdentifier(rawValue: "synthetic-profile-device")
        let portalID = "synthetic-editor-device"
        let descriptor = try PortalDeviceDescriptor(
            key: PortalResourceKey(accountTeam: accountTeam, kind: .device, resourceID: portalID),
            identifier: device, displayName: PortalDisplayName(rawValue: "Synthetic"), status: .enabled,
            version: .server(PortalResourceRevision(rawValue: "device-rev-1"))
        )
        let deviceList = try PortalSnapshot(scope: scope, kind: .device, revision: .init(rawValue: 1),
                                            page: PortalPageRequest(limit: 4), resources: [.device(descriptor)], fetchedAt: date)
        let operation = oldPlan ? OperationIdentity(operationID: ids.operation(68), attemptID: ids.attempt(68)) : anchor.operation
        let frozen = try FrozenContext(operationID: operation.operationID, scope: scope.scope,
                                       configurationRevision: subject.configurationRevision, generations: generations,
                                       deadline: OperationDeadline(instant: date.addingTimeInterval(100)), interactionPolicy: .foreground)
        let request = try ProvisionRequest(scope: scope, expectedDevice: device, identity: identity, identityReport: identityReport,
                                           targetGraph: targets, portalSnapshots: [deviceList], operation: operation,
                                           context: frozen, deadline: anchor.deadline)
        return try BundleAuthorizationPlan(request: request, planRevision: .init(digest: DeterministicOperationFixture.digest(69)))
    }
}

private final class EditorClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var nowValue: UInt64 = 1
    func now() -> MonotonicInstant { lock.withLock { .init(uptimeNanoseconds: nowValue) } }
    func advance(by increment: UInt64) { lock.withLock { nowValue += increment } }
}

@MainActor
private final class EditorGate {
    private var arrived = false
    private var arrival: CheckedContinuation<Void, Never>?
    private var departure: CheckedContinuation<Void, Never>?

    func hold() async {
        await withCheckedContinuation {
            departure = $0
            arrived = true
            arrival?.resume()
            arrival = nil
        }
    }

    func waitForArrival() async {
        if !arrived { await withCheckedContinuation { arrival = $0 } }
    }

    func resume() {
        departure?.resume()
        departure = nil
    }
}

@MainActor
private final class EditorOwner {
    let fixture: EditorFixture
    let clock = EditorClock()
    var scene: IdentityDecisionScene
    var persisted: BundleEditorSnapshot
    var interrupted: BundleEditorPreview?
    var prepared: [BundleEditAnchor] = []
    var discarded: [BundleEditAnchor] = []
    var saved: [BundleEditAnchor] = []
    var reconciled: [BundleEditAnchor] = []
    var validationIssue: ProfileValidationIssue?
    var identifierDefect: EditorFixture.IdentifierDefect?
    var profileDefect: EditorFixture.ProfileDefect?
    var mismatchedReuse = false
    var oldPlan = false
    var cleanupFails = false
    var prepareGate: EditorGate?
    var commit: ((BundleEditorPreview) throws -> BundleEditorReadback)?
    var recover: ((BundleEditAnchor) throws -> BundleEditorReadback)?

    init(_ fixture: EditorFixture) {
        self.fixture = fixture
        persisted = fixture.original
        scene = IdentityDecisionScene(sceneID: ScenePresentationID(fixture.ids.operation().rawValue),
                                      registration: SceneRegistrationIdentity(generation: 1, nonce: fixture.ids.attempt().rawValue),
                                      activitySequence: 1)
    }

    func newScene() {
        scene = IdentityDecisionScene(sceneID: scene.sceneID, registration: scene.registration, activitySequence: scene.activitySequence + 1)
    }

    func model() -> BundleCustomizationModel {
        BundleCustomizationModel(subject: fixture.subject, access: access, scene: { self.scene })
    }

    var access: BundleCustomizationAccess {
        BundleCustomizationAccess(
            clock: clock, wallTime: { self.fixture.date },
            deadline: { try MonotonicDeadline.after(nanoseconds: 100, using: self.clock) },
            read: { _, _ in BundleEditorLoad(snapshot: self.persisted, interrupted: self.interrupted) },
            prepare: { anchor, change in try await self.preview(anchor, change) },
            prepareFile: { anchor, _ in
                let change: BundleEditorChange
                if anchor.kind == .icon { change = try .icon(self.fixture.icon(for: anchor.target)) }
                else { change = try self.fixture.importedProfile(for: anchor, defect: self.profileDefect) }
                return try await self.preview(anchor, change)
            },
            discard: { anchor in
                XCTAssertFalse(Task.isCancelled)
                self.discarded.append(anchor)
                if self.cleanupFails { throw InstalledPresentationIssue.storage }
            },
            save: { preview in
                self.saved.append(preview.anchor)
                guard self.persisted.revision(for: preview.anchor.kind) == preview.anchor.expectedRevision else {
                    return .init(anchor: preview.anchor, outcome: .rejected(.stale))
                }
                return try self.commit?(preview) ?? .init(anchor: preview.anchor, outcome: .rejected(.storage))
            },
            reconcile: { anchor, _ in
                self.reconciled.append(anchor)
                return try self.recover?(anchor) ?? .init(anchor: anchor, outcome: .unresolved(.unknown))
            }
        )
    }

    private func preview(_ anchor: BundleEditAnchor, _ change: BundleEditorChange) async throws -> BundleEditorPreview {
        prepared.append(anchor)
        if let prepareGate { await prepareGate.hold() }
        return try fixture.prepare(anchor, change: change, validationIssue: validationIssue,
                                   identifierDefect: identifierDefect, mismatchedReuse: mismatchedReuse, oldPlan: oldPlan)
    }
}
