import XCTest
import ImporterChecks

final class ImporterTests: XCTestCase {
    func testSyntheticLibrary() {
        let checks = ImporterChecks.run()
        XCTAssertFalse(checks.isEmpty)
        for check in checks { XCTAssertTrue(check.passed, check.name) }
    }
}
