import XCTest
@testable import ByStoreWidgetShared

final class WorkspaceTests: XCTestCase {
    func testWorkspaceAndWireNamespacesImport() {
        XCTAssertEqual(Workspace.moduleName, "ByStoreWidgetShared")
        XCTAssertEqual(WidgetProjectionDTO.namespaceName, "WidgetProjectionDTO")
        XCTAssertEqual(HelperTransferDTO.namespaceName, "HelperTransferDTO")
    }
}
