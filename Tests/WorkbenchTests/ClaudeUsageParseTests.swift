import XCTest
@testable import Workbench

/// claude -p "/usage" 的輸出解析
final class ClaudeUsageParseTests: XCTestCase {
    func testExtraSegmentsBetweenUsedAndResets() {
        let text = """
        Current session: 94% used · 3h 2m of 5h · resets Dec 12 at 2:40am (Asia/Taipei)
        Current week (all models): 56% used · day 7 of 7 · resets Dec 12 at 1am (Asia/Taipei)
        Approximate · sessions on this machine only · shares overlap
        """
        let buckets = UsageMonitor.parse(text)
        XCTAssertEqual(buckets.map(\.used), [94, 56])
        XCTAssertTrue(buckets.allSatisfy { $0.resetAt != nil }, "\(buckets)")
    }

    func testOldFormatAndLinesWithoutResetStillParse() {
        let text = """
        Current session: 10% used · resets Dec 12 at 2:40am (Asia/Taipei)
        Current week (all models): 0% used
        """
        XCTAssertEqual(UsageMonitor.parse(text).map(\.used), [10, 0])
    }
}
