import XCTest
@testable import ByStoreInfrastructure

final class WorkspaceTests: XCTestCase {
    func testWorkspaceModuleImports() {
        XCTAssertEqual(Workspace.moduleName, "ByStoreInfrastructure")
    }
}
