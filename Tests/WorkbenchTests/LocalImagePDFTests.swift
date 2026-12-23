import XCTest
import WebKit
import CoreGraphics
import ImageIO
@testable import Workbench

final class LocalImagePDFTests: XCTestCase {
    private let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: dir)
    }

    private func request(_ file: URL, _ query: String? = nil) throws -> URL {
        var parts = URLComponents()
        parts.scheme = "codenv-img"
        parts.host = "local"
        parts.path = file.path
        parts.query = query
        return try XCTUnwrap(parts.url)
    }

    private func pdf(_ name: String = "sample.pdf", width: CGFloat = 100, height: CGFloat = 200,
                     pages: Int = 1, options: [String: Any] = [:], crop: CGRect? = nil) throws -> URL {
        let file = dir.appendingPathComponent(name)
        var box = CGRect(x: 0, y: 0, width: width, height: height)
        let context = try XCTUnwrap(CGContext(file as CFURL, mediaBox: &box, options as CFDictionary))
        var page = [String: Any]()
        if var crop {
            page[kCGPDFContextCropBox as String] = Data(bytes: &crop, count: MemoryLayout<CGRect>.size)
        }
        for i in 0..<pages {
            context.beginPDFPage(page as CFDictionary)
            context.setFillColor(gray: CGFloat(i % 2), alpha: 1)
            context.fill(box.insetBy(dx: 0.1, dy: 0.1))
            context.endPDFPage()
        }
        context.closePDF()
        return file
    }

    private func preview(_ file: URL, _ query: String? = nil) throws -> CGImage {
        let (data, mime) = try XCTUnwrap(LocalImageScheme.load(request(file, query)))
        XCTAssertEqual(mime, "image/png")
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        XCTAssertEqual(CGImageSourceGetType(source) as String?, "public.png")
        return try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
    }

    func testPagesAndEncodedFilename() throws {
        let file = try pdf("中文 ? #.PDF", pages: 2)
        XCTAssertEqual(try preview(file).width, 300)
        XCTAssertEqual(try preview(file, "page=2").height, 600)
        let first = try XCTUnwrap(LocalImageScheme.load(request(file))?.0)
        XCTAssertEqual(first, try LocalImageScheme.load(request(file, "page=1"))?.0)
        XCTAssertNotEqual(first, try LocalImageScheme.load(request(file, "page=2"))?.0)
        // v 是聊天網頁每則訊息的編號，內容照頁碼給；其他多的參數照舊不收
        XCTAssertEqual(first, try LocalImageScheme.load(request(file, "page=1&v=7"))?.0)
        for bad in ["", "v=7", "v=7&page=1", "page=1&v=x", "page=1&v", "page=1&v=", "page=1&page=1", "page=1&v=7&v=8"] { XCTAssertNil(try LocalImageScheme.load(request(file, bad)), bad) }
        for query in ["page", "page=", "page=0", "page=-1", "page=+1", "page=1.5", "page=x",
                      "", "PAGE=2", "page=01", "other=1", "page=1&x=2", "page=1&page=1", "page=3", "page=999999999999999999999"] {
            XCTAssertNil(try LocalImageScheme.load(request(file, query)), query)
        }
    }

    func testPasswords() throws {
        let owner = [kCGPDFContextOwnerPassword as String: "test-owner",
                     kCGPDFContextAllowsCopying as String: false] as [String: Any]
        var locked = owner
        locked[kCGPDFContextUserPassword as String] = "test-reader"
        let restricted = try pdf(options: owner)
        XCTAssertTrue(try XCTUnwrap(CGPDFDocument(restricted as CFURL)).isEncrypted)
        _ = try preview(restricted)
        let secret = try pdf("locked.pdf", options: locked)
        XCTAssertFalse(try XCTUnwrap(CGPDFDocument(secret as CFURL)).isUnlocked)
        XCTAssertNil(try LocalImageScheme.load(request(secret)))
    }

    func testDimensions() throws {
        for h in [14400, 1] {
            let image = try preview(pdf("\(h).pdf", width: 14400, height: CGFloat(h)))
            XCTAssertEqual(image.width, 1600)
            XCTAssertLessThanOrEqual(image.width * image.height, 4_000_000)
        }
        let cropped = try preview(pdf(crop: CGRect(x: 10, y: 10, width: 40, height: 60)))
        XCTAssertEqual(cropped.width, 120)
        XCTAssertEqual(cropped.height, 180)
    }

    // 自行建立 xref，讓旋轉、異常座標和大型串流都不依賴 CGPDFContext 的序列化格式。
    private func fixture(_ name: String, media: String = "0 0 595 842", extra: String = "",
                         padding: Int = 0) throws -> URL {
        var data = Data("%PDF-1.4\n".utf8)
        var offsets = [Int]()
        func append(_ text: String) { data.append(contentsOf: text.utf8) }
        func object(_ body: String) {
            offsets.append(data.count)
            append("\(offsets.count) 0 obj\n\(body)\nendobj\n")
        }
        object("<< /Type /Catalog /Pages 2 0 R >>")
        object("<< /Type /Pages /Kids [3 0 R] /Count 1 >>")
        object("<< /Type /Page /Parent 2 0 R /Resources << >> /MediaBox [\(media)] \(extra) /Contents 4 0 R >>")
        let paint = "1 0 0 rg 20 760 60 60 re f"
        object("<< /Length \(paint.utf8.count) >>\nstream\n\(paint)\nendstream")
        if padding > 0 {
            offsets.append(data.count)
            append("5 0 obj\n<< /Length \(padding) >>\nstream\n")
            data.append(Data(repeating: 32, count: padding))
            append("\nendstream\nendobj\n")
        }
        let xref = data.count
        append("xref\n0 \(offsets.count + 1)\n0000000000 65535 f \n")
        for offset in offsets { append(String(format: "%010d 00000 n \n", offset)) }
        append("trailer\n<< /Size \(offsets.count + 1) /Root 1 0 R >>\nstartxref\n\(xref)\n%%EOF\n")
        let file = dir.appendingPathComponent(name)
        try data.write(to: file)
        return file
    }

    // PNG 左上角為原點，裁一個像素轉成 sRGB RGBA。
    private func pixel(_ image: CGImage, _ x: Int, _ y: Int) throws -> [UInt8] {
        let sample = try XCTUnwrap(image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)))
        var rgba = [UInt8](repeating: 0, count: 4)
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        try rgba.withUnsafeMutableBytes { bytes in
            let context = try XCTUnwrap(CGContext(data: bytes.baseAddress, width: 1, height: 1,
                bitsPerComponent: 8, bytesPerRow: 4, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
            context.draw(sample, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        return rgba
    }

    func testPaintAndWhiteBackground() throws {
        let image = try preview(fixture("a4.pdf"))
        XCTAssertEqual(image.width, 1131)
        XCTAssertEqual(image.height, 1600)
        XCTAssertEqual(try pixel(image, 95, 99), [255, 0, 0, 255])
        XCTAssertEqual(try pixel(image, 500, 500), [255, 255, 255, 255])
        let rotated = try preview(fixture("rotated.pdf", extra: "/CropBox [10 620 210 830] /Rotate 90"))
        XCTAssertEqual(rotated.width, 630)
        XCTAssertEqual(rotated.height, 600)
        XCTAssertEqual(try pixel(rotated, 510, 120), [255, 0, 0, 255])
        XCTAssertEqual(try pixel(rotated, 120, 120), [255, 255, 255, 255])
    }

    func testOversizedValidPDF() throws {
        let limit = 50 * 1024 * 1024
        let large = try fixture("large.pdf", padding: limit)
        XCTAssertGreaterThan(try XCTUnwrap(large.resourceValues(forKeys: [.fileSizeKey]).fileSize), limit)
        XCTAssertNotNil(CGPDFDocument(large as CFURL))
        XCTAssertNil(try LocalImageScheme.load(request(large)))
    }

    func testRejectedFilesAndLimits() throws {
        let file = dir.appendingPathComponent("fake.pdf")
        XCTAssertNil(try LocalImageScheme.load(request(file)))
        try Data("text".utf8).write(to: file)
        XCTAssertNil(try LocalImageScheme.load(request(file)))
        try Data("%PDF-1.7\nbroken".utf8).write(to: file)
        XCTAssertNil(try LocalImageScheme.load(request(file)))
        let nul = try XCTUnwrap(URL(string: "codenv-img://local/a.pdf%00.png"))
        XCTAssertNil(LocalImageScheme.path(of: nul))
        let huge = "1" + String(repeating: "0", count: 308) + ".0"
        let hugeFile = try fixture("huge.pdf", media: "0 0 \(huge) 842")
        let document = try XCTUnwrap(CGPDFDocument(hugeFile as CFURL))
        let page = try XCTUnwrap(document.page(at: 1))
        let box = page.getBoxRect(.mediaBox)
        XCTAssertFalse(box.isEmpty)
        XCTAssertTrue(box.width.isFinite)
        XCTAssertFalse(Float(box.width).isFinite, "\(box)")
        XCTAssertNil(try LocalImageScheme.load(request(hugeFile)))
        let last = try pdf("last.pdf", pages: 2000)
        _ = try preview(last, "page=2000")
        XCTAssertNil(try LocalImageScheme.load(request(last, "page=2001")))
        XCTAssertNil(try LocalImageScheme.load(request(pdf("many.pdf", pages: 2001))))
    }

    private final class TaskSpy: NSObject, WKURLSchemeTask {
        let request: URLRequest
        var events = [String]()
        let finished: XCTestExpectation

        init(_ url: URL) {
            request = URLRequest(url: url)
            finished = XCTestExpectation(description: "請求結束")
        }

        func didReceive(_ response: URLResponse) {
            events.append(String((response as? HTTPURLResponse)?.statusCode ?? 0))
        }
        func didReceive(_ data: Data) { events.append("data") }
        func didFinish() { events.append("finish"); finished.fulfill() }
        func didFailWithError(_ error: Error) { XCTFail("非預期的錯誤") }
    }

    @MainActor
    func testTimeoutAndStopWhileImagesContinue() throws {
        let scheme = LocalImageScheme()
        let url = try request(dir.appendingPathComponent("slow.pdf"))
        let slow = TaskSpy(url)
        let stopped = TaskSpy(url)
        let gate = DispatchSemaphore(value: 0)
        let started = expectation(description: "兩個 PDF 工作都已開始")
        started.expectedFulfillmentCount = 2
        let returned = expectation(description: "兩個背景工作都已返回")
        returned.expectedFulfillmentCount = 2
        let begin = ContinuousClock.now
        for task in [slow, stopped] {
            scheme.start(task) { _ in
                started.fulfill()
                _ = gate.wait(timeout: .now() + 20)
                returned.fulfill()
                return (Data([1]), "image/png")
            }
        }
        wait(for: [started], timeout: 2)
        scheme.stop(stopped)
        let image = TaskSpy(try request(dir.appendingPathComponent("quick.png")))
        scheme.start(image) { _ in (Data([1]), "image/png") }
        wait(for: [image.finished], timeout: 2)
        XCTAssertEqual(image.events, ["200", "data", "finish"])
        wait(for: [slow.finished], timeout: 13)
        XCTAssertGreaterThanOrEqual(begin.duration(to: .now), .seconds(10))
        gate.signal()
        gate.signal()
        wait(for: [returned], timeout: 2)
        let drained = expectation(description: "等待遲到的回覆")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { drained.fulfill() }
        wait(for: [drained], timeout: 1)
        XCTAssertEqual(slow.events, ["404", "finish"])
        XCTAssertTrue(stopped.events.isEmpty)
    }

    func testFIFO() throws {
        let file = dir.appendingPathComponent("pipe.pdf")
        XCTAssertEqual(mkfifo(file.path, 0o600), 0)
        let url = try request(file)
        let done = expectation(description: "FIFO 不等待寫入端")
        DispatchQueue.global().async {
            XCTAssertNil(LocalImageScheme.load(url))
            done.fulfill()
        }
        wait(for: [done], timeout: 2)
    }

    func testImageIgnoresQuery() throws {
        let file = try pdf()
        let png = dir.appendingPathComponent("image.png")
        let bytes = try XCTUnwrap(LocalImageScheme.load(request(file))?.0)
        try bytes.write(to: png)
        XCTAssertEqual(try LocalImageScheme.load(request(png, "page=x&page=0"))?.0, bytes)
    }

    func testMismatchedLinks() throws {
        let file = try pdf()
        let png = dir.appendingPathComponent("image.png")
        try XCTUnwrap(LocalImageScheme.load(request(file))?.0).write(to: png)
        for (name, target) in [("link.png", file), ("link.pdf", png)] {
            let link = dir.appendingPathComponent(name)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
            XCTAssertNil(try LocalImageScheme.load(request(link)))
        }
    }

    private final class Cache: NSCache<NSString, NSData> {
        var keys = [NSString]()
        var writes: Int { keys.count }
        override func setObject(_ obj: NSData, forKey key: NSString, cost: Int) {
            XCTAssertFalse(obj is NSMutableData)
            XCTAssertEqual(cost, obj.length)
            keys.append(key)
            super.setObject(obj, forKey: key, cost: cost)
        }
    }

    func testCacheHitAndInvalidation() throws {
        XCTAssertEqual(LocalImageScheme.pdfCache.totalCostLimit, 64 * 1024 * 1024)
        let cache = Cache()
        let file = try pdf()
        let link = dir.appendingPathComponent("link.pdf")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        func load(_ url: URL) throws {
            XCTAssertNotNil(try LocalImageScheme.load(request(url), cache: cache))
        }
        try load(file)
        try load(link)
        XCTAssertEqual(cache.writes, 1)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100)], ofItemAtPath: file.path)
        try load(file)
        XCTAssertEqual(cache.writes, 2)
        let date = Date(timeIntervalSince1970: 100)
        _ = try fixture(file.lastPathComponent, padding: 4096)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
        try load(file)
        XCTAssertEqual(cache.writes, 3)
    }

    /// 內容換了，大小和修改時間都跟舊檔一樣：原地改寫、整個檔換掉都要看到新的；沒換就用快取
    func testSameSizeAndDateStillShowsNewContent() throws {
        func bytes(gray: String) -> Data {
            let stream = "\(gray) g 0 0 100 200 re f"
            let objects = ["<< /Type /Catalog /Pages 2 0 R >>", "<< /Type /Pages /Kids [3 0 R] /Count 1 >>", "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 200] /Contents 4 0 R >>",
                           "<< /Length \(stream.utf8.count) >>\nstream\n\(stream)\nendstream"]
            var out = "%PDF-1.4\n", offsets: [Int] = []
            for (i, o) in objects.enumerated() { offsets.append(out.utf8.count); out += "\(i + 1) 0 obj\n\(o)\nendobj\n" }
            let xref = out.utf8.count
            out += "xref\n0 5\n0000000000 65535 f \n" + offsets.map { String(format: "%010d 00000 n \n", $0) }.joined() + "trailer\n<< /Size 5 /Root 1 0 R >>\nstartxref\n\(xref)\n%%EOF\n"
            return Data(out.utf8)
        }
        let black = bytes(gray: "0"), white = bytes(gray: "1")
        XCTAssertEqual(black.count, white.count)
        let file = dir.appendingPathComponent("same.pdf"), date = Date(timeIntervalSince1970: 1000), cache = Cache()
        func shown() throws -> CGFloat {
            let data = try XCTUnwrap(LocalImageScheme.load(request(file), cache: cache)?.0), rep = try XCTUnwrap(NSBitmapImageRep(data: data))
            return try XCTUnwrap(rep.colorAt(x: rep.pixelsWide / 2, y: rep.pixelsHigh / 2)?.usingColorSpace(.deviceRGB)).redComponent
        }
        func stamp() throws { try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path) }
        try black.write(to: file); try stamp()
        XCTAssertLessThan(try shown(), 0.1); XCTAssertLessThan(try shown(), 0.1)
        XCTAssertEqual(cache.writes, 1, "沒換過就用快取")
        let handle = try FileHandle(forWritingTo: file); try handle.write(contentsOf: white); try handle.close(); try stamp()
        XCTAssertGreaterThan(try shown(), 0.9, "原地改寫")
        let other = dir.appendingPathComponent("other.pdf")
        try black.write(to: other); try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: other.path)
        _ = try FileManager.default.replaceItemAt(file, withItemAt: other); try stamp()
        XCTAssertLessThan(try shown(), 0.1, "整個檔換掉")
        XCTAssertEqual(cache.writes, 3)
    }

    func testCacheEvictsOlderEntries() throws {
        let cache = Cache()
        let file = try pdf(pages: 8)
        let first = try XCTUnwrap(LocalImageScheme.load(request(file), cache: cache)?.0)
        cache.totalCostLimit = first.count * 2
        let oldest = try XCTUnwrap(cache.keys.first)
        XCTAssertNotNil(cache.object(forKey: oldest))
        for page in 2...8 {
            let data = try XCTUnwrap(LocalImageScheme.load(request(file, "page=\(page)"), cache: cache)?.0)
            XCTAssertLessThan(data.count, cache.totalCostLimit)
        }
        XCTAssertNil(cache.object(forKey: oldest))
        XCTAssertNotNil(try LocalImageScheme.load(request(file), cache: cache))
        XCTAssertEqual(cache.writes, 9)
    }
}
