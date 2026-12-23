import AppKit
import WebKit
import XCTest
@testable import Workbench

/// 同一個路徑的圖換過內容：新訊息要顯示新圖，舊訊息維持原樣，逐字出現時不重讀檔（真的聊天網頁＋真的 LocalImageScheme）
final class ImageSwapTests: XCTestCase {
    @MainActor
    func testNewMessageShowsReplacedFile() throws { try check(pdf: false) }

    /// PDF 預覽是同一個問題：網址一樣，WebKit 就重用記憶體裡那張
    @MainActor
    func testNewMessageShowsReplacedPDF() throws { try check(pdf: true) }

    @MainActor
    private func check(pdf: Bool) throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("換圖 \(UUID().uuidString).\(pdf ? "pdf" : "png")")
        defer { try? FileManager.default.removeItem(at: file) }
        func paint(_ width: Int) throws {
            if pdf {      // 兩頁；預覽固定放大三倍
                var box = CGRect(x: 0, y: 0, width: width, height: 20)
                let context = try XCTUnwrap(CGContext(file as CFURL, mediaBox: &box, nil))
                for _ in 0..<2 { context.beginPDFPage(nil); context.fill(box); context.endPDFPage() }
                context.closePDF()
                return
            }
            let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: 20, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: file)
        }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.setURLSchemeHandler(LocalImageScheme.shared, forURLScheme: LocalImageScheme.scheme)
        // 不掛視窗的頁面不會叫 requestAnimationFrame，逐字出現那條路要靠它。改用 MessageChannel 叫：setTimeout 在看不見的頁面會被降到一秒幾次，路徑長的圖要畫幾十次才出得來
        let frames = "(() => { const c = new MessageChannel(), q = []; c.port1.onmessage = () => q.shift()(performance.now()); window.requestAnimationFrame = (f) => { q.push(f); c.port2.postMessage(0); return 1; }; })()"
        config.userContentController.addUserScript(WKUserScript(source: frames, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 900), configuration: config)
        web.loadFileURL(ChatPane.chatFolder.appendingPathComponent("index.html"), allowingReadAccessTo: ChatPane.chatFolder)
        func eval(_ js: String) -> Any? {
            var out: Any?, done = false
            web.evaluateJavaScript(js) { r, _ in out = r; done = true }
            let end = Date().addingTimeInterval(10)
            while !done, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
            return out
        }
        func wait(_ js: String, _ want: String, line: UInt = #line) {
            let end = Date().addingTimeInterval(6)
            var got: String?
            repeat { got = eval(js) as? String; if got == want { return }; RunLoop.main.run(until: Date().addingTimeInterval(0.05)) } while Date() < end
            XCTAssertEqual(got, want, line: line)
        }
        func event(_ o: [String: Any]) throws { _ = eval("wb.event(\(String(decoding: try JSONSerialization.data(withJSONObject: o), as: UTF8.self))); 0") }
        func say(_ id: String) throws { try event(["type": "assistant", "message": ["id": id, "role": "assistant", "content": [["type": "text", "text": "看圖\n\n![圖](<\(file.path)>)"]]]]) }
        let images = "[...document.querySelectorAll('\(pdf ? "img.md-pdf-img" : "img.md-img")')]"
        let widths = "\(images).map((i) => i.naturalWidth / \(pdf ? 3 : 1)).join()"
        wait("typeof wb", "object")
        try paint(30); try say("m1"); wait(widths, "30")
        try paint(60); try say("m2"); wait(widths, "30,60")
        // 逐字出現：同一則一直重畫，網址要一樣（換掉檔案也不會中途變另一張）
        func stream(_ e: [String: Any]) throws { try event(["type": "stream_event", "event": e]) }
        func text(_ t: String) throws { try stream(["type": "content_block_delta", "index": 0, "delta": ["type": "text_delta", "text": t]]) }
        try stream(["type": "message_start", "message": ["id": "m3"]])
        try stream(["type": "content_block_start", "index": 0, "content_block": ["type": "text", "text": ""]])
        try text("![圖](<\(file.path)>)"); wait(widths, "30,60,60")
        let src = "\(images).pop().src"
        let before = eval(src) as? String
        try paint(90)
        for i in 0..<10 { try text(" 第 \(i) 句"); RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        wait(widths, "30,60,60")
        XCTAssertEqual(eval(src) as? String, before)
        guard pdf else { return }
        // 加了編號之後照樣能翻頁（第 2 頁可能是預先讀好的舊檔，也可能是新檔，這裡不管）
        _ = eval("document.querySelector('.md-pdf-next').click(); 0")
        wait("document.querySelector('.md-pdf-page').textContent.replace(/\\D/g, '')", "2")
    }
}
