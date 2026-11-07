import XCTest
import ByStoreDomain
import ByStoreWorkflows
import ByStoreInfrastructure
import ByStoreWidgetShared

final class BSTAPP0001Tests: XCTestCase {
    func testLocalPackageProductsAreImportable() {
        XCTAssertEqual(ByStoreDomain.Workspace.moduleName, "ByStoreDomain")
        XCTAssertEqual(ByStoreWorkflows.Workspace.moduleName, "ByStoreWorkflows")
        XCTAssertEqual(ByStoreInfrastructure.Workspace.moduleName, "ByStoreInfrastructure")
        XCTAssertEqual(ByStoreWidgetShared.Workspace.moduleName, "ByStoreWidgetShared")
    }
}
