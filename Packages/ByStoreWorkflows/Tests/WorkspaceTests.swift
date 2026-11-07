import XCTest
@testable import ByStoreWorkflows

final class WorkspaceTests: XCTestCase {
    func testWorkspaceModuleImports() {
        XCTAssertEqual(Workspace.moduleName, "ByStoreWorkflows")
    }
}
