import XCTest
@testable import MeetScribe

final class ToolFinderTests: XCTestCase {
    func testRejectsShellMetacharacters() {
        XCTAssertNil(ToolFinder.findTool("kiro-cli; touch /tmp/injected"))
        XCTAssertNil(ToolFinder.findTool(""))
    }
}
