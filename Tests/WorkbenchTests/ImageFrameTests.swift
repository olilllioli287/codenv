import AppKit
import XCTest
@testable import Workbench

/// 回覆裡的圖要看得出邊界：一般的圖與放大檢視有細邊，小圖示沒有；邊不佔位置
final class ImageFrameTests: XCTestCase {
    @MainActor
    func testImagesHaveAnEdgeExceptSmallIcons() throws {
        func png(_ w: Int, _ h: Int) throws -> String {
            let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            return "data:image/png;base64," + (try XCTUnwrap(rep.representation(using: .png, properties: [:]))).base64EncodedString()
        }
        let page = SecurityAudit1222Tests.ChatPage(self)
        /// 回傳剛放進畫面、還沒載完那一刻的邊
        @discardableResult func show(_ id: String, _ sources: [String]) throws -> String {
            let text = sources.map { "![](\($0))" }.joined(separator: "\n\n")
            let event: [String: Any] = ["type": "assistant", "message": ["id": id, "role": "assistant", "content": [["type": "text", "text": text]]]]
            return try page.js("document.querySelectorAll('.md-img').forEach((i) => i.remove()); wb.event(\(String(decoding: try JSONSerialization.data(withJSONObject: event), as: UTF8.self))); \(outlines(".md-img"))")
        }
        func outlines(_ query: String) -> String { "[...document.querySelectorAll('\(query)')].map((i) => getComputedStyle(i).outlineStyle).join()" }
        func edges(_ query: String) throws -> String { try page.js(outlines(query)) }
        func loaded(_ n: Int) throws -> Bool { try page.wait("[...document.querySelectorAll('.md-img')].filter((i) => i.complete && i.naturalWidth).length === \(n)") }

        // 單行、窄長的截圖也要框；長邊也不到 48 的小圖示不框
        let sizes = [(300, 200), (200, 47), (800, 40), (40, 600), (48, 48), (47, 47), (32, 32)]
        try show("m", try sizes.map { try png($0.0, $0.1) })
        XCTAssertTrue(try loaded(sizes.count))
        _ = try page.wait("document.querySelectorAll('.md-img.edge').length === 5")
        XCTAssertEqual(try edges(".md-img"), "solid,solid,solid,solid,solid,none,none")
        _ = try page.js("document.querySelector('.md-img').click(); ''")
        XCTAssertEqual(try edges(".lightbox img"), "solid", "放大檢視也看得出邊界")
        _ = try page.js("document.querySelector('.lightbox').click(); ''")

        // 邊不佔位置：原尺寸的、縮進欄寬的，有沒有框都一樣大
        try show("w", [try png(3000, 90), try png(300, 200)])
        XCTAssertTrue(try loaded(2)); _ = try page.wait("document.querySelectorAll('.md-img.edge').length === 2")
        let size = "[...document.querySelectorAll('.md-img')].map((i) => i.offsetWidth + 'x' + i.offsetHeight).join() + '/' + document.documentElement.scrollHeight"
        let framed = try page.js(size)
        XCTAssertTrue(framed.contains(",300x200/"), framed); XCTAssertFalse(framed.hasPrefix("3000x"), framed)
        XCTAssertEqual(try page.js("document.querySelectorAll('.md-img').forEach((i) => i.classList.remove('edge')); \(size)"), framed)

        // 沒寫大小的 SVG 要框；還沒載完、載不到的不框
        XCTAssertEqual(try show("s", ["data:image/svg+xml;base64," + Data("<svg xmlns='http://www.w3.org/2000/svg'><rect width='9' height='9'/></svg>".utf8).base64EncodedString(), "data:image/png;base64,AAAA"]), "none,none", "還沒載完先不畫")
        _ = try page.wait("document.querySelectorAll('.md-img.edge').length === 1")
        XCTAssertEqual(try edges(".md-img"), "solid,none")

        // PDF 頁和附件縮圖照舊用自己的邊
        _ = try page.js("document.querySelector('.md').insertAdjacentHTML('beforeend', `<span class='md-pdf'><img class='md-pdf-img' src='\(try png(300, 200))'></span><div class='imgs'><img src='\(try png(300, 200))'></div>`); ''")
        XCTAssertTrue(try page.wait("document.querySelector('.md-pdf-img').complete && document.querySelector('.imgs img').complete"))
        XCTAssertEqual(try edges(".md-pdf-img, .imgs img"), "none,none")
        XCTAssertEqual(try page.js("[...document.querySelectorAll('.md-pdf-img, .imgs img')].map((i) => getComputedStyle(i).borderTopWidth).join()"), "1px,1px")
    }
}
