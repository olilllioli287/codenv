import AppKit
import XCTest
@testable import Workbench

final class KeyGuardAttachmentTests: XCTestCase {
    private let key = "sk-ant-api03-" + String(repeating: "aB3dE6gH9j", count: 5)
    private var prompts: [String] = []

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        KeyGuard.wire()
        XCTAssertFalse(KeyScan.scan(key).isEmpty)
        KeyGuard.testDecision = { [weak self] _ in self?.prompts.append("文字"); return .cancel }
        KeyGuard.testFileDecision = { .cancel }
        KeyGuard.testBigFileDecision = { false }
        KeyGuard.testUnscannedDecision = { false }
        KeyGuard.testFileWarningObserver = { [weak self] _, _ in self?.prompts.append("檔案或引用") }
        KeyGuard.testBigFileObserver = { [weak self] _ in self?.prompts.append("大檔") }
        KeyGuard.testUnscannedObserver = { [weak self] _ in self?.prompts.append("未檢查") }
    }

    override func tearDown() {
        KeyGuard.testConfirm = nil
        KeyGuard.testDecision = nil
        KeyGuard.testFileDecision = nil
        KeyGuard.testBigFileDecision = nil
        KeyGuard.testUnscannedDecision = nil
        KeyGuard.testFileWarningObserver = nil
        KeyGuard.testBigFileObserver = nil
        KeyGuard.testUnscannedObserver = nil
        super.tearDown()
    }

    private func directory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func checkSend(_ urls: [URL]) {
        let bar = ChatInputBar()
        bar.insertPaths(urls)
        let expected = bar.textView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        for url in urls { XCTAssertTrue(expected.contains(url.path)) }
        var sent: [String] = []
        bar.onSend = { [weak bar] text, _, _ in
            XCTAssertEqual(bar?.isKeyScanInProgress, false)
            XCTAssertEqual(bar?.textView.isEditable, true)
            sent.append(text)
            return true
        }
        bar.textView.onSend?()
        XCTAssertFalse(bar.isKeyScanInProgress)
        XCTAssertTrue(bar.textView.isEditable)
        XCTAssertEqual(sent, [expected])
        let deadline = Date().addingTimeInterval(15)
        while bar.isKeyScanInProgress && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertEqual(prompts, [])
        XCTAssertTrue(bar.textView.string.isEmpty)
    }

    func testLargePresentation() throws {
        let url = try directory().appendingPathComponent("slides.pptx")
        var data = Data([0x50, 0x4b, 3, 4])
        data.append(Data("\n\(key)\n".utf8))
        var bytes = Data(count: 10_700_000)
        bytes.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, $0.count) }
        data.append(bytes)
        try data.write(to: url)
        checkSend([url])
    }

    func testSpecialPaths() throws {
        let dir = try directory()
        let link = dir.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: dir)
        checkSend([link, dir.appendingPathComponent("missing"), dir])
    }

    func testTypedKey() {
        let bar = ChatInputBar()
        bar.textView.string = key
        bar.onSend = { _, _, _ in XCTFail("文字應被攔截"); return false }
        bar.textView.onSend?()
        XCTAssertEqual(prompts, ["文字"])
        XCTAssertTrue(bar.textView.string == key)
    }

    private func checkCancelAndRetry(_ bar: ChatInputBar, prompt: String) {
        let draft = bar.textView.string
        let paths = bar.draftFilePaths
        bar.onSend = { _, _, _ in XCTFail("取消後不應送出"); return false }
        for attempt in 1...2 {
            let starts = bar.keyGuardScanStartCount
            bar.textView.onSend?()
            // send() 只有在 keyScanCancellation 為 nil 時才會增加計數。
            XCTAssertEqual(bar.keyGuardScanStartCount, starts + 1)
            XCTAssertEqual(prompts, Array(repeating: prompt, count: attempt))
            XCTAssertFalse(bar.isKeyScanInProgress)
            XCTAssertTrue(bar.textView.isEditable)
            XCTAssertTrue(bar.textView.string == draft)
            XCTAssertEqual(bar.draftFilePaths, paths)
        }
    }

    func testShortTypedKeyWithAttachment() throws {
        let url = try directory().appendingPathComponent("slides.pptx")
        try Data([0x50, 0x4b, 3, 4]).write(to: url)
        let bar = ChatInputBar()
        bar.insertPaths([url])
        bar.textView.textStorage?.append(NSAttributedString(string: " " + key))
        XCTAssertEqual(bar.draftFilePaths, [url.path])
        KeyGuard.testDecision = { [weak self] _ in
            self?.prompts.append("文字")
            XCTAssertTrue(bar.isKeyScanInProgress)
            XCTAssertFalse(bar.textView.isEditable)
            return .cancel
        }
        checkCancelAndRetry(bar, prompt: "文字")
    }

    func testQuotedKey() {
        let bar = ChatInputBar()
        bar.quotesProvider = { [key] in [MessageQuote(qid: "1", role: "user", text: key)] }
        KeyGuard.testFileDecision = {
            XCTAssertTrue(bar.isKeyScanInProgress)
            XCTAssertFalse(bar.textView.isEditable)
            return .cancel
        }
        checkCancelAndRetry(bar, prompt: "檔案或引用")
    }

    func testLargeTextWithAttachmentStillScansInBackground() throws {
        let bar = ChatInputBar()
        bar.insertPaths([try directory().appendingPathComponent("notes.txt")])
        bar.textView.string += String(repeating: " ", count: 200_001) + key
        bar.onSend = { _, _, _ in XCTFail("長文字金鑰應被攔截"); return false }
        bar.textView.onSend?()
        XCTAssertTrue(bar.isKeyScanInProgress)
        XCTAssertFalse(bar.textView.isEditable)
        let deadline = Date().addingTimeInterval(15)
        while bar.isKeyScanInProgress && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertFalse(bar.isKeyScanInProgress)
        XCTAssertTrue(bar.textView.isEditable)
        XCTAssertEqual(prompts, ["文字"])
    }

    func testQuoteChangedDuringConfirmationWithAttachment() throws {
        let bar = ChatInputBar()
        bar.insertPaths([try directory().appendingPathComponent("notes.txt")])
        var quotes = [MessageQuote(qid: "1", role: "user", text: key)]
        bar.quotesProvider = { quotes }
        KeyGuard.testFileDecision = {
            XCTAssertTrue(bar.isKeyScanInProgress)
            XCTAssertFalse(bar.textView.isEditable)
            quotes.removeAll()
            return .sendAnyway
        }
        KeyGuard.testConfirm = { true }
        bar.onSend = { _, _, _ in XCTFail("引用已變更，應作廢"); return false }
        bar.textView.onSend?()
        XCTAssertEqual(prompts, ["檔案或引用"])
        XCTAssertFalse(bar.isKeyScanInProgress)
        XCTAssertTrue(bar.textView.isEditable)
        XCTAssertEqual(bar.draftFilePaths.count, 1)
    }
}
