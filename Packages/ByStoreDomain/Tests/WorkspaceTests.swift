import XCTest
@testable import ByStoreDomain

final class WorkspaceTests: XCTestCase {
    func testWorkspaceModuleImports() {
        XCTAssertEqual(Workspace.moduleName, "ByStoreDomain")
    }
}
