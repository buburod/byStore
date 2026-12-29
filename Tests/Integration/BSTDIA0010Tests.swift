import ByStoreDomain
import ByStoreWorkflows
import Foundation
import XCTest

#if os(iOS) && canImport(ByStore)
@testable import ByStore
import UIKit
#endif

final class BSTDIA0010Tests: XCTestCase {
    func testVisibilityUsesTheAcceptedDefaultAndExplicitM02Values() throws {
        let absent = try snapshot(value: nil)
        let enabled = try snapshot(value: SettingValue(boolean: true), revision: 2)
        let disabled = try snapshot(value: SettingValue(boolean: false), revision: 3)
        let frozen = try projection(enabled)

        XCTAssertFalse(try projection(absent).showsDeveloperOptions)
        XCTAssertTrue(frozen.showsDeveloperOptions)
        XCTAssertFalse(try projection(disabled).showsDeveloperOptions)
        XCTAssertTrue(frozen.showsDeveloperOptions)
    }

    func testLoggingSwitchesCannotExposeDeveloperOptions() throws {
        let snapshot = try snapshot(value: nil, loggingEnabled: true)
        XCTAssertTrue(try ownerProjection(snapshot).isVerboseOperationsLoggingEnabled)
        XCTAssertFalse(try projection(snapshot).showsDeveloperOptions)
    }

    func testWrongScopeRevisionAndTypeFailClosedAtOwnerDelivery() throws {
        let current = try snapshot(value: SettingValue(boolean: true), revision: 4)
        let other = try SettingScope(installationID: InstallationID(rawValue: UUID()))
        XCTAssertThrowsError(try M18GlobalConfiguration(
            snapshot: current, expectedScope: other, expectedRevision: current.revision
        )) { XCTAssertEqual(($0 as? Failure)?.classification.code, .staleGeneration) }
        XCTAssertThrowsError(try M18GlobalConfiguration(
            snapshot: current, expectedScope: current.scope, expectedRevision: .init(rawValue: 3)
        )) { XCTAssertEqual(($0 as? Failure)?.classification.code, .staleGeneration) }
        let malformed = try snapshot(value: SettingValue(integer: 1))
        XCTAssertThrowsError(try projection(malformed)) {
            XCTAssertEqual(($0 as? Failure)?.classification.code, .invalidInput)
        }
    }

    func testGestureRequestsReviewExactlyOnceForEachCompletedSequence() {
        var gesture = DiagnosticFeatureVisibility.Gesture()
        let times: [UInt64] = [1, 200_000_001, 400_000_001, 600_000_001, 800_000_001, 1_000_000_001]
        XCTAssertEqual(times.map { gesture.recordSwipe(at: .init(uptimeNanoseconds: $0)) },
                       [false, false, true, false, false, true])
    }

    func testGestureRestartsAfterAnExpiredGapOrAClockRegression() {
        var gesture = DiagnosticFeatureVisibility.Gesture()
        let times: [UInt64] = [1, 100_000_001, 500_000_001, 499_999_999, 500_000_000, 899_999_999]
        XCTAssertEqual(times.map { gesture.recordSwipe(at: .init(uptimeNanoseconds: $0)) },
                       [false, false, false, false, false, true])
    }

    private func snapshot(value: SettingValue?, revision: UInt64 = 1, loggingEnabled: Bool = false) throws -> ConfigSnapshot {
        let scope = try SettingScope(installationID: InstallationID(rawValue: UUID()))
        var settings: [ConfigurationSetting] = []
        if let value {
            settings.append(ConfigurationSetting(
                identity: SettingIdentity(id: try SettingID(M18Settings.debugModeSettingID), scope: scope),
                value: value, businessOwner: .diagnostics
            ))
        }
        if loggingEnabled {
            settings.append(ConfigurationSetting(
                identity: SettingIdentity(id: try SettingID(M18Settings.verboseOperationsLoggingSettingID), scope: scope),
                value: SettingValue(boolean: true), businessOwner: .diagnostics
            ))
        }
        return try ConfigSnapshot(
            id: ConfigSnapshotID(scope: scope.identity, schemaVersion: SettingSchema.v1Version,
                                 revision: .init(rawValue: revision)), scope: scope, settings: settings
        )
    }

    private func ownerProjection(_ snapshot: ConfigSnapshot) throws -> M18GlobalConfiguration {
        try M18GlobalConfiguration(snapshot: snapshot, expectedScope: snapshot.scope, expectedRevision: snapshot.revision)
    }

    private func projection(_ snapshot: ConfigSnapshot) throws -> DiagnosticFeatureVisibility {
        try DiagnosticFeatureVisibility(configuration: ownerProjection(snapshot))
    }
}

#if os(iOS) && canImport(ByStore)
@MainActor
final class BSTDIA0010NativeTests: XCTestCase {
    func testNativeSwipeIsScopedToTheSettingsSurfaceAndTearsDownOnDeparture() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 640))
        let surface = DeveloperOptionsSwipe.Surface(frame: window.bounds)
        surface.updateReview { XCTFail("Attaching the recognizer must never request an edit.") }
        XCTAssertFalse(window.gestureRecognizers?.contains { $0 is UISwipeGestureRecognizer } ?? false)
        window.addSubview(surface)
        let first = try XCTUnwrap(window.gestureRecognizers?.compactMap { $0 as? UISwipeGestureRecognizer }.first)
        XCTAssertEqual(first.direction, .up)
        XCTAssertEqual(first.numberOfTouchesRequired, 3)
        XCTAssertFalse(first.cancelsTouchesInView)

        surface.removeFromSuperview()
        XCTAssertNil(first.view)
        window.addSubview(surface)
        XCTAssertTrue(first.view === window)
        surface.updateReview(nil)
        XCTAssertNil(first.view)
    }
}
#endif
