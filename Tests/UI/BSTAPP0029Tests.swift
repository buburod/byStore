import ByStoreDomain
import Foundation
import SwiftUI
import XCTest
@testable import ByStore

@MainActor
final class BSTAPP0029Tests: XCTestCase {
    func testEveryExistingRouteHasAnIndependentStableIdentifier() {
        XCTAssertEqual(ApplicationRoute.allCases.map(\.identifier), [
            "scene-router-catalog", "scene-router-installed-apps", "scene-router-accounts",
            "scene-router-identities", "scene-router-developer-portal", "scene-router-device-setup",
            "scene-router-backups", "scene-router-developer-tools",
        ])
    }

    func testStartupAndRecoveryDoNotAdmitOwnerRoutes() {
        let blocked: [SceneRouterScreen] = [.loading, .onboarding, .recovery, .failure(.unavailable)]
        for route in ApplicationRoute.allCases {
            XCTAssertTrue(route.canPresentOwner(from: .ready))
            XCTAssertTrue(route.canPresentOwner(from: .empty))
            for screen in blocked {
                XCTAssertFalse(ApplicationRoute.canPresentRoutes(from: screen))
                XCTAssertFalse(route.canPresentOwner(from: screen))
            }
            XCTAssertTrue(ApplicationRoute.canPresentRoutes(from: .unavailable))
            XCTAssertEqual(route.canPresentOwner(from: .unavailable), route == .deviceSetup)
        }
    }

    func testLocalizedSelectionUsesSingularAndPluralInBothCatalogLanguages() throws {
        let english = try strings("en")
        let portuguese = try strings("pt-PT")
        let en = Locale(identifier: "en_US")
        let pt = Locale(identifier: "pt_PT")
        XCTAssertEqual(PresentationFormatting.selectedItems(1, locale: en, bundle: english), "1 item selected")
        XCTAssertEqual(PresentationFormatting.selectedItems(0, locale: en, bundle: english), "0 items selected")
        XCTAssertEqual(PresentationFormatting.selectedItems(2, locale: pt, bundle: portuguese), "2 itens selecionados")
        XCTAssertEqual(PresentationFormatting.selectedItems(1, locale: pt, bundle: portuguese), "1 item selecionado")
    }

    func testRouteAndDecisionTranslationsArePresentInTheCompiledAppCatalog() throws {
        let portuguese = try strings("pt-PT")
        let en = try strings("en")
        let keys = ["Browse", "Installed Apps", "Apple Accounts", "Signing identities", "Developer Portal",
                    "Device Setup", "Backups & Transfer", "Developer Tools", "Unavailable",
                    "Close without choosing", "A decision is required", "Recovery required"]
        for key in keys {
            XCTAssertNotEqual(portuguese.localizedString(forKey: key, value: "--missing--", table: nil), "--missing--", key)
        }
        XCTAssertEqual(portuguese.localizedString(forKey: "Browse", value: nil, table: nil), "Explorar")
        XCTAssertEqual(portuguese.localizedString(forKey: "Close without choosing", value: nil, table: nil), "Fechar sem escolher")
        XCTAssertEqual(en.localizedString(forKey: "Close without choosing", value: "Close without choosing", table: nil),
                       "Close without choosing")
    }

    func testNumberAndTimeUseThePresentationLocaleAndExplicitTimeZone() throws {
        let en = Locale(identifier: "en_US")
        let pt = Locale(identifier: "pt_PT")
        let utc = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let plusTwo = try XCTUnwrap(TimeZone(secondsFromGMT: 7200))
        let time = Date(timeIntervalSince1970: 13 * 3600 + 5 * 60)
        XCTAssertEqual(PresentationFormatting.bytes(123_456, locale: en), "123,456")
        XCTAssertNotEqual(PresentationFormatting.bytes(123_456, locale: en), PresentationFormatting.bytes(123_456, locale: pt))
        XCTAssertTrue(PresentationFormatting.time(time, locale: en, timeZone: utc).contains("1:05"))
        XCTAssertTrue(PresentationFormatting.time(time, locale: pt, timeZone: utc).contains("13:05"))
        XCTAssertTrue(PresentationFormatting.time(time, locale: pt, timeZone: plusTwo).contains("15:05"))
    }

    func testReduceMotionSuppressesPresentationAnimation() {
        var standard = Transaction(animation: .default)
        PresentationAccessibility.applyMotionPreference(false, to: &standard)
        XCTAssertNotNil(standard.animation)
        XCTAssertFalse(standard.disablesAnimations)

        PresentationAccessibility.applyMotionPreference(true, to: &standard)
        XCTAssertNil(standard.animation)
        XCTAssertTrue(standard.disablesAnimations)
    }

    func testRecoveryAndUnavailableRemainDifferentStatusMessages() {
        XCTAssertEqual(SceneStatusSheet.recovery.title, "Recovery required")
        XCTAssertEqual(SceneStatusSheet.unavailable.title, "Unavailable")
        XCTAssertTrue(SceneStatusSheet.recovery.message.contains("owning workflow"))
        XCTAssertTrue(SceneStatusSheet.unavailable.message.contains("No action was started."))
    }

    func testCoverageOnlyRecoveryKeepsReadOnlyNavigationAndExcludesOwners() {
        let blocked = LaunchSnapshot(schemaReadiness: .ready, configurationReadiness: .notReady,
            interruptedOperationIDs: [], onboardingSteps: [], recovery: .observationBlocked)
        XCTAssertEqual(SceneRouter.recoveryStatus(for: blocked), .preservationBlocked)
        XCTAssertTrue(ApplicationRoute.canPresentRoutes(from: .recoveryBlocked))
        XCTAssertTrue(ApplicationRoute.allCases.allSatisfy { !$0.canPresentOwner(from: .recoveryBlocked) })

        let outstanding = LaunchSnapshot(schemaReadiness: .ready, configurationReadiness: .notReady,
            interruptedOperationIDs: [], onboardingSteps: [], recovery: .requiresReview)
        XCTAssertEqual(SceneRouter.recoveryStatus(for: outstanding), .preservationRequired)
        XCTAssertFalse(ApplicationRoute.canPresentRoutes(from: .recovery))
        XCTAssertTrue(SceneStatusSheet.preservationRequired.canRecheckRecovery)
        XCTAssertTrue(SceneStatusSheet.preservationBlocked.canRecheckRecovery)
    }

    func testFocusReturnRequiresTheExactMountedOriginInTheSameScene() {
        let first = SceneDecisionFocus()
        let second = SceneDecisionFocus()
        let origin = UUID()
        let otherControl = UUID()
        first.register(origin)
        first.register(otherControl)
        second.register(otherControl)
        XCTAssertFalse(second.restore(origin))
        XCTAssertTrue(first.restore(origin))
        XCTAssertEqual(first.restoredControl, origin)
        first.retire(origin)
        XCTAssertFalse(first.restore(origin))
        XCTAssertNil(first.restoredControl)
        XCTAssertTrue(second.restore(otherControl))
    }

    func testResourceAndBundleComponentCountsPluralizeInBothLanguages() throws {
        for (locale, bundle, one, several, component) in [
            (Locale(identifier: "en_US"), try strings("en"), "1 resource", "0 resources", "1 bundle component"),
            (Locale(identifier: "pt_PT"), try strings("pt-PT"), "1 recurso", "0 recursos", "1 componente do pacote")
        ] {
            XCTAssertEqual(PresentationFormatting.resources(1, locale: locale, bundle: bundle), one)
            XCTAssertEqual(PresentationFormatting.resources(0, locale: locale, bundle: bundle), several)
            XCTAssertEqual(PresentationFormatting.bundleComponents(1, locale: locale, bundle: bundle), component)
        }
    }

#if os(iOS)
    func testTintRequiresLegibilityOnNativeSurfacesAndProminentButtons() {
        func use(_ hex: String, _ scheme: ColorScheme, _ contrast: ColorSchemeContrast) -> Bool {
            AppearanceControlContrast.canTintControls(hex, scheme: scheme, contrast: contrast)
        }
        for rejected in ["FFFFFF", "00000000", "0A7DEAFF", "FF0000", "121212"] {
            XCTAssertFalse(use(rejected, .dark, .standard), rejected)
        }
        XCTAssertFalse(use("FFFFFF", .light, .standard))
        XCTAssertFalse(use("55778800", .light, .standard))
        XCTAssertFalse(use("557788", .light, .increased))
        XCTAssertTrue(use("596063", .light, .standard))
        XCTAssertTrue(use("4017A1FF", .light, .standard))
        XCTAssertTrue(AppearanceControlContrast.canTintControls("19D3B5", scheme: .dark,
            contrast: .standard, style: .bordered))
        XCTAssertFalse(AppearanceControlContrast.canTintControls("333333", scheme: .dark,
            contrast: .standard, style: .bordered))
    }
#endif

    private func strings(_ identifier: String) throws -> Bundle {
#if SWIFT_PACKAGE
        let resource = try XCTUnwrap(Bundle.module.url(forResource: "CompiledLocalizations", withExtension: "bundle"))
        let application = try XCTUnwrap(Bundle(url: resource))
#else
        let application = Bundle.main
#endif
        let path = try XCTUnwrap(application.url(forResource: identifier, withExtension: "lproj"))
        return try XCTUnwrap(Bundle(url: path))
    }
}
