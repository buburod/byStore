@testable import ByStore
import ByStoreDomain
import ByStoreWidgetShared
import Foundation
import XCTest

@MainActor final class BSTVAL0024Tests: XCTestCase {
    func testRefreshNavigationWithoutAnOwnerCannotProduceAnOperation() async throws {
        let now = Self.now
        let action = RefreshWidgetAction(routing: nil, confirm: { _, _ in
            XCTFail("An unavailable owner cannot request confirmation")
            return false
        }, now: { now })
        let nonce = try XCTUnwrap(UUID(uuidString: "F7CC518C-4318-434D-A4BE-A0E4E22DFDBE"))
        let route = try WidgetActionDTO(nonce: nonce, kind: .openRefreshConfirmation,
            expiresAt: now.addingTimeInterval(60))
        let valid = try url(containing: route.encode())
        await assertDenied(.unavailable, through: action, for: valid)
        let expired = try WidgetActionDTO(nonce: nonce, kind: .openRefreshConfirmation, expiresAt: now)
        let expiredURL = try url(containing: expired.encode())
        await assertDenied(.deadlineExceeded, through: action, for: expiredURL)
        let app = try WidgetActionDTO(nonce: nonce, kind: .openApplication, selectedApplication: UUID(),
            expiresAt: route.expiresAt)
        let otherAction = try url(containing: app.encode())
        await assertDenied(.invalidInput, through: action, for: otherAction)
    }

    func testIngressRejectsOversizeAndPrivateWireFieldsWithRedactedFailures() async throws {
        let now = Self.now
        let action = RefreshWidgetAction(routing: nil, confirm: { _, _ in
            XCTFail("Invalid ingress must terminate before confirmation")
            return false
        }, now: { now })
        let payload = Data(#"{"expiresAt":1800000060,"kind":"openRefreshConfirmation","nonce":"F7CC518C-4318-434D-A4BE-A0E4E22DFDBE","teamID":"fixture-private-team","version":2}"#.utf8)
        let privateURL = try url(containing: payload)
        await assertDenied(.invalidInput, through: action, for: privateURL)
        let oversized = try url(containing: Data(repeating: 0x20, count: WidgetActionDTO.maximumBytes + 1))
        await assertDenied(.invalidInput, through: action, for: oversized)
    }

    private static let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let deadline = MonotonicDeadline(instant: .init(uptimeNanoseconds: 20))

    private func url(containing bytes: Data) throws -> URL {
        var url = URLComponents()
        url.scheme = "bystore"
        url.host = "action"
        url.queryItems = [.init(name: "widget-refresh", value: bytes.base64EncodedString())]
        return try XCTUnwrap(url.url)
    }

    private func assertDenied(_ expected: FailureCode, through action: RefreshWidgetAction, for url: URL,
                              file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await action.perform(url, deadline: deadline)
            XCTFail("Only an authoritative app operation can deliver an outcome", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, expected, file: file, line: line)
            XCTAssertEqual(failure.effectCertainty, .unavailable, file: file, line: line)
            for text in [String(describing: failure), String(reflecting: failure)] {
                for privateValue in ["fixture-private-team", "F7CC518C-4318-434D-A4BE-A0E4E22DFDBE", url.absoluteString] {
                    XCTAssertFalse(text.contains(privateValue), file: file, line: line)
                }
            }
        } catch {
            XCTFail("Unexpected error type \(type(of: error))", file: file, line: line)
        }
    }
}
