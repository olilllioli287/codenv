import XCTest
@testable import Workbench

@MainActor
final class DragAutoScrollScriptTests: XCTestCase {
    func testPositiveAndNegativeSpeedsUseScrollTopWithoutScrollByOrScrollTo() {
        let positive = DropWebView.autoScrollScript(12)
        let negative = DropWebView.autoScrollScript(-15)

        for script in [positive, negative] {
            XCTAssertTrue(script.contains("scrollTop"), "預期使用 scrollTop，實際為：\(script)")
            XCTAssertFalse(script.contains("scrollBy("), "不應使用 scrollBy，實際為：\(script)")
            XCTAssertFalse(script.contains("scrollTo("), "不應使用 scrollTo，實際為：\(script)")
        }

        XCTAssertEqual(positive, "document.scrollingElement.scrollTop += (12);0")
        XCTAssertEqual(negative, "document.scrollingElement.scrollTop += (-15);0")
    }

    func testRoundsFractionalSpeeds() {
        XCTAssertEqual(
            DropWebView.autoScrollScript(2.4),
            "document.scrollingElement.scrollTop += (2);0"
        )
        XCTAssertEqual(
            DropWebView.autoScrollScript(2.5),
            "document.scrollingElement.scrollTop += (3);0"
        )
        XCTAssertEqual(
            DropWebView.autoScrollScript(2.6),
            "document.scrollingElement.scrollTop += (3);0"
        )
        XCTAssertEqual(
            DropWebView.autoScrollScript(-2.4),
            "document.scrollingElement.scrollTop += (-2);0"
        )
        XCTAssertEqual(
            DropWebView.autoScrollScript(-2.5),
            "document.scrollingElement.scrollTop += (-3);0"
        )
        XCTAssertEqual(
            DropWebView.autoScrollScript(-2.6),
            "document.scrollingElement.scrollTop += (-3);0"
        )
    }
}
