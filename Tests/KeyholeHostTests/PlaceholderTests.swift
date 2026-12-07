import XCTest
import KeyholeCore
@testable import KeyholeHost

/// Placeholder so the target compiles and links. Host tests arrive with the Host milestones.
final class PlaceholderTests: XCTestCase {
    func testCoreIsLinked() {
        XCTAssertEqual(KeyholeVersion.protocolVersion, 1)
    }
}
