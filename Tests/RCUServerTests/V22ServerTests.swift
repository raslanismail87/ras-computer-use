import Foundation
import Testing
@testable import RCUServer

@Suite struct V22ServerTests {
    @Test func lookNeedArgumentIsAcceptedAndValidatedWithinCatalogBudget() {
        #expect(ToolCatalog.invalidArgument("look", ["need": "windows"]) == nil)
        #expect(ToolCatalog.invalidArgument("look", ["need": "controls,menu"]) == nil)
        #expect(ToolCatalog.invalidArgument("look", ["need": "all"]) == nil)
        #expect(ToolCatalog.invalidArgument("look", ["need": "invalid_slice"])?.contains("`need`") == true)
        #expect(ToolCatalog.invalidArgument("look", ["need": ""])?.contains("`need`") == true)
    }
}
