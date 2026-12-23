import WebKit
import AppKit
import XCTest
@testable import Workbench

// 沙箱無法連線到系統貼上板時，仍能實測 takeDrop 和 AppKit 的文字、卡片。
private final class FinderBoard: ChatDropPasteboard {
    func droppedImage() -> NSImage? { nil }
    var url: URL?
    var paths: [String] = []
    var types: [NSPasteboard.PasteboardType]? { [.fileURL, .init("NSFilenamesPboardType")] }
    func availableType(from list: [NSPasteboard.PasteboardType]) -> NSPasteboard.PasteboardType? {
        list.first { types?.contains($0) == true }
    }
    func propertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
        type.rawValue == "NSFilenamesPboardType" ? paths : nil
    }
    func readObjects(forClasses classes: [AnyClass], options: [NSPasteboard.ReadingOptionKey: Any]? = nil) -> [Any]? {
        guard classes.first == NSURL.self, let url else { return nil }
        return [url as NSURL]
    }
}

final class ChatDropFileTests: XCTestCase {
    private func makeDropDirectory() throws -> URL {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        addTeardownBlock { try fm.removeItem(at: dir) }
        return dir
    }

    private func makePresentation() throws -> URL {
        let dir = try makeDropDirectory()
        let ppt = dir.appendingPathComponent("手寫數字辨識模型比較_(4).pptx")
        try Data(count: 10_741_513).write(to: ppt)
        return ppt
    }

    @MainActor
    func testDropLogHidesUnknownExtensionsAndNames() throws {
        _ = NSApplication.shared
        let dir = try makeDropDirectory()
        let pb = FinderBoard()
        let bar = ChatInputBar()
        var lines: [String] = []
        ChatTextView.dropLogForTest = { lines.append($0) }
        defer { ChatTextView.dropLogForTest = nil }
        for name in ["john.smith", "noext", "sample.PDF"] {
            let url = dir.appendingPathComponent(name)
            try Data().write(to: url)
            pb.url = url
            XCTAssertTrue(bar.takeDrop(pb))
        }
        let trace = lines.joined(separator: "\n").lowercased()
        for fragment in ["john", "smith", "noext", "sample"] {
            XCTAssertFalse(trace.contains(fragment), fragment)
        }
        XCTAssertEqual(lines.filter { $0.hasPrefix("副檔名=? ") }.count, 2)
        XCTAssertTrue(lines.contains { $0.hasPrefix("副檔名=pdf ") })
    }

    @MainActor
    func testFinderFiles() throws {
        _ = NSApplication.shared
        let fm = FileManager.default
        let ppt = try makePresentation()
        let dir = ppt.deletingLastPathComponent()
        for name in [ppt.lastPathComponent, "a.pdf", "b.docx", "無副檔名", "空 白 (1).txt", "link"] {
            let url = dir.appendingPathComponent(name)
            if name == "link" { try fm.createSymbolicLink(at: url, withDestinationURL: ppt) }
            else if url != ppt { try Data().write(to: url) }
            let pb = FinderBoard()
            pb.url = URL(string: url.absoluteString)
            pb.paths = [url.path]
            let bar = ChatInputBar()
            XCTAssertTrue(bar.takeDrop(pb))
            XCTAssertEqual(bar.draftFilePaths, [url.path])
            XCTAssertEqual(bar.textView.string, TerminalPane.shellEscape(url.path) + " ")
            XCTAssertEqual(bar.textView.fileTokens, [TerminalPane.shellEscape(url.path)])
            bar.frame = NSRect(x: 0, y: 0, width: 600, height: bar.fittingHeight(width: 600))
            bar.layoutSubtreeIfNeeded()
            func hasChip(_ view: NSView) -> Bool {
                !view.isHidden && (String(describing: type(of: view)) == "FileChip" || view.subviews.contains(where: hasChip))
            }
            XCTAssertTrue(hasChip(bar))
        }
    }

    @MainActor
    func testFinderFallbackWhenURLCannotBeDecoded() throws {
        _ = NSApplication.shared
        let url = try makePresentation()
        let pb = FinderBoard()
        pb.paths = [url.path]
        let bar = ChatInputBar()
        XCTAssertTrue(bar.takeDrop(pb))
        XCTAssertEqual(bar.draftFilePaths, [url.path])
    }

    @MainActor
    func testRejectedDropsGiveFeedback() {
        _ = NSApplication.shared
        let pb = FinderBoard()
        let bar = ChatInputBar()
        var successes = 0
        bar.onDropped = { successes += 1 }
        XCTAssertFalse(bar.takeDrop(pb))
        XCTAssertNotNil(bar.keyGuardScanHintForTest)
        pb.url = FileManager.default.temporaryDirectory.appendingPathComponent("missing-test.png")
        XCTAssertFalse(bar.takeDrop(pb))
        pb.url = FileManager.default.temporaryDirectory.appendingPathComponent("example.pptx")
        bar.setLocked("測試鎖定")
        XCTAssertFalse(bar.takeDrop(pb))
        XCTAssertEqual(bar.keyGuardScanHintForTest, "測試鎖定")
        XCTAssertTrue(bar.textView.string.isEmpty)
        XCTAssertTrue(bar.textView.fileTokens.isEmpty)
        XCTAssertEqual(successes, 0)
    }

    @MainActor
    func testNamedPasteboard() throws {
        _ = NSApplication.shared
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        try XCTSkipUnless(pb.setString("probe", forType: .string), "測試環境無法寫入具名貼上板")
        let url = try makePresentation()
        let legacy = NSPasteboard.PasteboardType("NSFilenamesPboardType")
        pb.declareTypes([.fileURL, legacy], owner: nil)
        XCTAssertTrue(pb.setString(url.absoluteString, forType: .fileURL))
        XCTAssertTrue(pb.setPropertyList([url.path], forType: legacy))
        let bar = ChatInputBar()
        XCTAssertTrue(bar.takeDrop(pb))
        XCTAssertEqual(bar.draftFilePaths, [url.path])
        XCTAssertEqual(bar.textView.string, TerminalPane.shellEscape(url.path) + " ")
    }

    @MainActor
    func testRejectRelativeFallbackAndReportPartialFailure() {
        _ = NSApplication.shared
        let pb = FinderBoard()
        let bar = ChatInputBar()
        var notices: [String] = []
        bar.onDropFailure = { notices.append($0) }
        pb.paths = ["relative.pptx"]
        XCTAssertFalse(bar.takeDrop(pb))
        XCTAssertTrue(bar.textView.string.isEmpty)
        let dir = FileManager.default.temporaryDirectory
        let path = dir.appendingPathComponent("example.pdf").path
        pb.paths = [path, dir.appendingPathComponent("missing-test.png").path]
        XCTAssertTrue(bar.takeDrop(pb))
        XCTAssertEqual(bar.draftFilePaths, [path])
        XCTAssertEqual(notices.count, 2)
    }
}

private final class FinderDrag: NSObject, NSDraggingInfo {
    let draggingPasteboard: NSPasteboard
    init(_ pb: NSPasteboard) { draggingPasteboard = pb }
    var draggingDestinationWindow: NSWindow? { nil }
    var draggingSourceOperationMask: NSDragOperation { .copy }
    var draggingLocation: NSPoint { .zero }
    var draggedImageLocation: NSPoint { .zero }
    var draggedImage: NSImage? { nil }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int { 1 }
    var draggingFormation: NSDraggingFormation = .none
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func resetSpringLoading() {}
    func slideDraggedImage(to screenPoint: NSPoint) {}
    override func namesOfPromisedFilesDropped(atDestination dropDestination: URL) -> [String]? { nil }
    func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions = [], for view: NSView?,
                                classes: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:],
                                using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
}

extension ChatDropFileTests {
    @MainActor
    private func checkScanRejection(_ bar: ChatInputBar, drop: () -> Bool) {
        var notices: [String] = []
        bar.onDropFailure = { notices.append($0) }
        let before = bar.textView.string
        bar.beginDropScanForTest()
        defer { bar.invalidatePendingKeyGuardScan() }
        XCTAssertTrue(bar.isKeyScanInProgress)
        XCTAssertFalse(bar.textView.isEditable)
        XCTAssertFalse(drop())
        XCTAssertEqual(notices.count, 1)
        XCTAssertEqual(notices.first, bar.keyGuardScanHintForTest)
        XCTAssertEqual(before, bar.textView.string)
        XCTAssertTrue(bar.isKeyScanInProgress)
    }

    @MainActor
    func testBusyTraceAndScan() throws {
        _ = NSApplication.shared
        let bar = ChatInputBar()
        bar.busy = true
        let pb = FinderBoard()
        let ppt = try makePresentation()
        pb.url = ppt
        var lines: [String] = []
        ChatTextView.dropLogForTest = { lines.append($0) }
        defer { ChatTextView.dropLogForTest = nil }
        XCTAssertTrue(bar.takeDrop(pb))
        XCTAssertEqual(bar.draftFilePaths, [ppt.path])
        XCTAssertFalse(bar.isKeyScanInProgress)
        checkScanRejection(bar) { bar.takeDrop(pb) }
        let trace = lines.joined(separator: "\n")
        for event in ["takeDrop 開始", "URL=1", "pptx", "bytes=10741513", "非ASCII=true", "圖片=0 路徑=1",
                      "卡片數 1", "files=1 附件=0 回傳=true", "被擋：金鑰掃描中", "回傳=false"] {
            XCTAssertTrue(trace.contains(event), event)
        }
        XCTAssertFalse(trace.contains(ppt.deletingLastPathComponent().path))
        XCTAssertFalse(trace.contains(ppt.deletingPathExtension().lastPathComponent))
    }

    @MainActor
    func testWebViewFinderDropAndScan() throws {
        _ = NSApplication.shared
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        try XCTSkipUnless(pb.setString("probe", forType: .string), "測試環境無法寫入具名貼上板")
        let ppt = try makePresentation()
        let legacy = NSPasteboard.PasteboardType("NSFilenamesPboardType")
        pb.declareTypes([.fileURL, legacy], owner: nil)
        XCTAssertTrue(pb.setString(ppt.absoluteString, forType: .fileURL))
        XCTAssertTrue(pb.setPropertyList([ppt.path], forType: legacy))
        let drag = FinderDrag(pb)
        let bar = ChatInputBar()
        bar.busy = true
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let web = DropWebView(frame: .zero, configuration: config)
        web.onDrop = { bar.takeDrop($0) }
        func drop() -> Bool {
            XCTAssertEqual(web.draggingEntered(drag), .copy)
            XCTAssertTrue(web.prepareForDragOperation(drag))
            return web.performDragOperation(drag)
        }
        XCTAssertTrue(drop())
        XCTAssertEqual(bar.draftFilePaths, [ppt.path])
        XCTAssertEqual(bar.textView.fileTokens, [TerminalPane.shellEscape(ppt.path)])
        checkScanRejection(bar, drop: drop)
    }
}
