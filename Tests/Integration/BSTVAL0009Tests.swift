import Foundation
import XCTest

final class BSTVAL0009Tests: XCTestCase {
    func testGeneratedHeaderReceiptRequiresExactGeneratorSourceAndFeatures() {
        let expected = GeneratedHeaderReceipt(
            generator: "synthetic-header-generator",
            generatorVersion: "1.0.0-fixture",
            sourceRevision: String(repeating: "a", count: 40),
            sourceSHA256: String(repeating: "a", count: 64),
            features: ["device-gateway", "pairing"]
        )

        XCTAssertTrue(expected.matches(expected))
        XCTAssertFalse(expected.matches(expected.replacing(generator: "different-generator")))
        XCTAssertFalse(expected.matches(expected.replacing(generatorVersion: "2.0.0-fixture")))
        XCTAssertFalse(expected.matches(expected.replacing(sourceRevision: String(repeating: "b", count: 40))))
        XCTAssertFalse(expected.matches(expected.replacing(sourceSHA256: String(repeating: "b", count: 64))))
        XCTAssertFalse(expected.matches(expected.replacing(features: ["device-gateway"])))
        XCTAssertFalse(expected.matches(expected.replacing(features: ["device-gateway", "pairing", "extra"])))
    }

    func testGeneratedHeaderReceiptRejectsMalformedSourceDigest() {
        let receipt = GeneratedHeaderReceipt(
            generator: "synthetic-header-generator",
            generatorVersion: "1.0.0-fixture",
            sourceRevision: String(repeating: "a", count: 40),
            sourceSHA256: "not-a-sha256",
            features: ["device-gateway"]
        )

        XCTAssertFalse(receipt.matches(receipt))
    }

    func testReleaseInventoryRequiresNoticesForDeliveredRuntime() {
        let inventory = [
            ReleaseInventoryEntry(
                component: "unbundled-build-tool",
                role: .buildOnlyTool,
                delivered: false,
                notices: []
            ),
            ReleaseInventoryEntry(
                component: "bundled-native-runtime",
                role: .runtimeCode,
                delivered: true,
                notices: []
            ),
        ]

        XCTAssertEqual(missingReleaseNotices(in: inventory), ["bundled-native-runtime"])
    }

    func testBuildOnlyToolIsOutsideReleaseNoticeInventoryUntilDelivered() {
        let inventory = [
            ReleaseInventoryEntry(
                component: "reference-build-tool",
                role: .buildOnlyTool,
                delivered: false,
                notices: []
            ),
        ]

        XCTAssertTrue(missingReleaseNotices(in: inventory).isEmpty)
    }

    func testDeliveredBuildToolRequiresItsOwnNotice() {
        let inventory = [
            ReleaseInventoryEntry(
                component: "redistributed-build-tool",
                role: .buildOnlyTool,
                delivered: true,
                notices: []
            ),
        ]

        XCTAssertEqual(missingReleaseNotices(in: inventory), ["redistributed-build-tool"])
    }

    func testReleaseInventoryPassesWhenDeliveredRuntimeHasNotices() {
        let inventory = [
            ReleaseInventoryEntry(
                component: "bundled-native-runtime",
                role: .runtimeCode,
                delivered: true,
                notices: ["LICENSE", "THIRD-PARTY-NOTICES"]
            ),
        ]

        XCTAssertTrue(missingReleaseNotices(in: inventory).isEmpty)
    }
}

private struct GeneratedHeaderReceipt: Equatable {
    let generator: String
    let generatorVersion: String
    let sourceRevision: String
    let sourceSHA256: String
    let features: Set<String>

    func matches(_ expected: GeneratedHeaderReceipt) -> Bool {
        self == expected && isHex(sourceRevision, count: 40) && isHex(sourceSHA256, count: 64)
    }

    func replacing(
        generator: String? = nil,
        generatorVersion: String? = nil,
        sourceRevision: String? = nil,
        sourceSHA256: String? = nil,
        features: Set<String>? = nil
    ) -> GeneratedHeaderReceipt {
        GeneratedHeaderReceipt(
            generator: generator ?? self.generator,
            generatorVersion: generatorVersion ?? self.generatorVersion,
            sourceRevision: sourceRevision ?? self.sourceRevision,
            sourceSHA256: sourceSHA256 ?? self.sourceSHA256,
            features: features ?? self.features
        )
    }

    private func isHex(_ value: String, count: Int) -> Bool {
        value.count == count && value.allSatisfy(\.isHexDigit)
    }
}

private enum ReleaseComponentRole {
    case buildOnlyTool
    case runtimeCode
}

private struct ReleaseInventoryEntry {
    let component: String
    let role: ReleaseComponentRole
    let delivered: Bool
    let notices: [String]
}

private func missingReleaseNotices(in entries: [ReleaseInventoryEntry]) -> [String] {
    entries.compactMap { entry in
        guard entry.delivered else { return nil }
        switch entry.role {
        case .buildOnlyTool:
            return entry.notices.isEmpty ? entry.component : nil
        case .runtimeCode:
            return entry.notices.isEmpty ? entry.component : nil
        }
    }
}
