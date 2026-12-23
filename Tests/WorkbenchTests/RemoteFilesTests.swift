import AppKit
import XCTest
@testable import Workbench

final class RemoteFilesTests: XCTestCase {
    static func png(width: Int, height: Int) -> Data {
        let c = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        c.setFillColor(red: 0.4, green: 0.3, blue: 0.8, alpha: 1); c.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return NSBitmapImageRep(cgImage: c.makeImage()!).representation(using: .png, properties: [:])!
    }
    private var dir: URL!
    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("remote-files-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    func testPathsFoundInReplies() {
        let text = """
        ![圖](/tmp/a b.png) 和 [報告](file:///tmp/%E5%A0%B1.pdf)，還有 `/tmp/c d.JPG`、/tmp/e.webp。
        ![網路](https://x.test/z.png) //x.test/y.png https://x.test/q/w.pdf ./rel.png rel.png /tmp/a.txt /tmp/noext
        ![再一次](/tmp/a b.png) /tmp/../etc/f.png
        """
        XCTAssertEqual(RemoteFiles.paths(in: text), ["/tmp/a b.png", "/tmp/報.pdf", "/tmp/c d.JPG", "/tmp/e.webp", "/etc/f.png"])
        XCTAssertEqual(RemoteFiles.paths(in: "~/x.png"), [NSHomeDirectory() + "/x.png"])
        XCTAssertEqual(RemoteFiles.paths(in: "沒有檔案"), [])
    }

    /// 同一行有好幾個連結：前面不是圖片的不能把後面的吞掉
    func testMixedLinksOnOneLine() {
        for (text, want) in [
            ("見 [規格](/tmp/a.md) 與 [圖](file:///Users/you/work/a%20b.png)", ["/Users/you/work/a b.png"]),
            ("[一](/tmp/a.md)[二](/tmp/b c.pdf)、[三](https://x.test/y.png) ![四](/tmp/d.jpeg \"標題\")", ["/tmp/b c.pdf", "/tmp/d.jpeg"]),
            ("![五](</tmp/有 空白 (1).png>) ![六](/tmp/夾(2)/e.png)", ["/tmp/有 空白 (1).png", "/tmp/夾(2)/e.png"]),
            ("[沒關](/tmp/x [七](/tmp/f.TIFF) `/tmp/g.txt` `/tmp/h i.gif`", ["/tmp/f.TIFF", "/tmp/h i.gif"]),
            ("[跨行](/tmp/j\nk.png) /tmp/l.png/m /tmp/n.png檔 /tmp/o.pngx,/tmp/p.bmp ~/q.heic", ["/tmp/o.pngx,/tmp/p.bmp", NSHomeDirectory() + "/q.heic"]),
            ("a/b.png ../c.png ./d.png 見/tmp/e.png //x/f.png", []),
        ] as [(String, [String])] { XCTAssertEqual(RemoteFiles.paths(in: text), want, text) }
    }

    /// 認走的範圍只跳過它自己：緊接在後面、前面、中間直接寫的都要認得出來，而且照樣要過資料夾檢查
    func testBarePathsNextToLinksAreStillFoundAndChecked() throws {
        for (text, want) in [
            ("[圖](/tmp/夾(2)/a.png) /tmp/b.png", ["/tmp/夾(2)/a.png", "/tmp/b.png"]), ("[圖](/tmp/a.png)，/tmp/b.png", ["/tmp/a.png", "/tmp/b.png"]),
            ("`/tmp/a b.png`、/tmp/c.png`/tmp/d (1).pdf`", ["/tmp/a b.png", "/tmp/c.png", "/tmp/d (1).pdf"]), ("/tmp/a.png [圖](/tmp/b.png)", ["/tmp/a.png", "/tmp/b.png"]),
            ("[說明](/tmp/a.md) /tmp/b.png [x](https://x.test) /tmp/c.png", ["/tmp/b.png", "/tmp/c.png"]),
        ] as [(String, [String])] { XCTAssertEqual(RemoteFiles.paths(in: text), want, text) }
        let work = dir.appendingPathComponent("工作"), outside = dir.appendingPathComponent("外面"), files = RemoteFiles(), a = UUID()
        for d in [work, outside] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true); try Self.png(width: 4, height: 4).write(to: d.appendingPathComponent("x.png")) }
        let roots = RemoteFiles.roots(workingDirectory: work.path, isolated: true), found = RemoteFiles.paths(in: "[圖](\(work.path)/x.png) \(outside.path)/x.png")
        XCTAssertEqual(found.count, 2)
        XCTAssertEqual(found.map { files.register(path: $0, in: a, roots: roots) != nil }, [true, false], "緊接著的那個在範圍外，照樣擋下")
    }

    /// 很長的單行（紀錄、壓縮過的程式）：時間要跟長度成正比
    func testLongSingleLinesAreScannedOnce() {
        for (name, unit) in [("沒有結尾的連結", "](/a"), ("逗號接著路徑", ",/path"), ("括號不成對", "](/a("), ("反引號", "`/a"), ("點", "/a.b"), ("連結加路徑", "[x](/tmp/a.md),/b")] {
            let text = String(repeating: unit, count: 60_000), began = ContinuousClock.now
            XCTAssertEqual(RemoteFiles.paths(in: text), [], name)
            XCTAssertLessThan(ContinuousClock.now - began, .seconds(3), name)
        }
        XCTAssertEqual(RemoteFiles.paths(in: String(repeating: ",/path", count: 60_000) + " /tmp/z.png"), ["/tmp/z.png"])
    }

    func testOnlyRegisteredImagesAreServed() throws {
        let files = RemoteFiles(), a = UUID(), b = UUID(), roots = RemoteFiles.roots(workingDirectory: dir.path)
        let image = dir.appendingPathComponent("a.png"), text = dir.appendingPathComponent("fake.png"), link = dir.appendingPathComponent("link.png"), secret = dir.appendingPathComponent("secret.txt")
        try Self.png(width: 10, height: 10).write(to: image)
        try Data("不是圖片".utf8).write(to: text)
        try Data("機密".utf8).write(to: secret)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: secret)
        let id = try XCTUnwrap(files.register(path: image.path, in: a, roots: roots))
        XCTAssertEqual(files.load(id, in: a, page: 1)?.mime, "image/png")
        XCTAssertNil(files.load(id, in: b, page: 1), "代號跟著聊天室走")
        XCTAssertNil(files.load(id, in: a, page: 2))
        XCTAssertNil(files.load(image.path, in: a, page: 1), "不能直接給路徑")
        for u in [text, link, secret] { XCTAssertNil(files.register(path: u.path, in: a, roots: roots).flatMap { files.load($0, in: a, page: 1) }, u.lastPathComponent) }
        for path in [dir.path, dir.path + "/none.png", "/System/Library/CoreServices/DefaultDesktop.heic", dir.path + "/../../etc/hosts"] { XCTAssertNil(files.register(path: path, in: a, roots: roots), path) }
        XCTAssertNotEqual(id, RemoteFiles().register(path: image.path, in: a, roots: roots), "代號每次開啟都不同，猜不到")
    }

    func testHomeAndAboveAreNeverARoot() {
        let codenvOnly = RemoteFiles.roots(workingDirectory: "/nonexistent")
        for wide in [NSHomeDirectory(), "/", "/Users", NSHomeDirectory() + "/."] { XCTAssertEqual(RemoteFiles.roots(workingDirectory: wide), codenvOnly, wide) }
        XCTAssertEqual(RemoteFiles.roots(workingDirectory: dir.path).count, codenvOnly.count + 1)
    }

    func testPublicAddressMustBeAPlainHTTPSOrigin() throws {
        func ok(_ s: String) -> String?? { if case .success(let o) = RemoteService.publicOrigin(s) { return .some(o) }; return nil }
        XCTAssertEqual(ok(" https://Codenv.Example.com/ "), .some("https://codenv.example.com"))
        XCTAssertEqual(ok("https://a.b:443"), .some("https://a.b")); XCTAssertEqual(ok("https://a.b:8443"), .some("https://a.b:8443"))
        XCTAssertEqual(ok(""), .some(nil))
        for bad in ["http://a.b", "a.b", "codenv.example.com/x", "https://", "https://a.b/path", "https://u:p@a.b", "https://a.b?x=1", "https://a.b#x", "ftp://a.b", "javascript:1", "https://a b"] { XCTAssertNil(ok(bad), bad) }
        XCTAssertEqual(try RemoteService.publicOrigin("http://127.0.0.1:9", allowHTTP: true).get(), "http://127.0.0.1:9", "只有測試實例")
    }

    func testLargeImagesShrinkAndPDFPagesRender() throws {
        let big = try XCTUnwrap(RemoteFiles.webImage(Self.png(width: 5000, height: 1000)))
        let rep = try XCTUnwrap(NSBitmapImageRep(data: big.0))
        XCTAssertEqual(rep.pixelsWide, 2400); XCTAssertEqual(rep.pixelsHigh, 480)
        XCTAssertNil(RemoteFiles.webImage(Data("x".utf8)))
        let pdf = dir.appendingPathComponent("兩頁.pdf"); var box = CGRect(x: 0, y: 0, width: 200, height: 300)
        let c = try XCTUnwrap(CGContext(pdf as CFURL, mediaBox: &box, nil))
        for _ in 0..<2 { c.beginPDFPage(nil); c.fill(CGRect(x: 10, y: 10, width: 50, height: 50)); c.endPDFPage() }
        c.closePDF()
        let files = RemoteFiles(), a = UUID(), id = try XCTUnwrap(files.register(path: pdf.path, in: a, roots: RemoteFiles.roots(workingDirectory: dir.path)))
        XCTAssertEqual(files.load(id, in: a, page: 1)?.pages, 2)
        XCTAssertNotNil(files.load(id, in: a, page: 2))
        XCTAssertNil(files.load(id, in: a, page: 3))
    }

    func testEmbeddedImageReadsBackFromRecord() throws {
        let data = Self.png(width: 6, height: 6).base64EncodedString()
        let source: [String: Any] = ["type": "image", "source": ["type": "base64", "media_type": "image/png", "data": data]]
        let url = dir.appendingPathComponent("r.jsonl")
        var body = Data("{\"type\":\"system\"}\n".utf8)
        for content in [[source, ["type": "text", "text": "看圖"]], [["type": "tool_result", "tool_use_id": "t", "content": [["type": "text", "text": "x"], source]]]] as [[[String: Any]]] {
            body += try JSONSerialization.data(withJSONObject: ["type": "user", "message": ["role": "user", "content": content]]) + Data([10])
        }
        try body.write(to: url)
        let items = RemoteTranscript.page(sources: RemoteTranscript.sources([url]), before: nil, limit: 10).items
        XCTAssertEqual(items.count, 2)
        for item in items {
            let at = try XCTUnwrap((item.message["blocks"] as? [[String: Any]])?.compactMap { $0["at"] as? [Int] }.first)
            XCTAssertNotNil(RemoteTranscript.embeddedImage(url: item.url, offset: item.offset, at: .init(block: at[0], inner: at.count > 1 ? at[1] : nil)).flatMap { NSImage(data: $0) })
        }
        XCTAssertNil(RemoteTranscript.embeddedImage(url: url, offset: items[0].offset, at: .init(block: 9, inner: nil)))
    }
}
