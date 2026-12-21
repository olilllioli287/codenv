import AppKit
import SwiftUI
import XCTest
@testable import Workbench

/// F12 額度面板「4 欄並排」的離屏渲染證據（看板 a13058 ①）。
/// 用正式卡片元件（ExtraKeyPoolCard＋UsageMasonryLayout）渲染 DeepSeek（餘額）、Qwen（已停用）、OpenCode 等卡片；
/// 設 CODENV_F12_SHOT_DIR 時把 PNG 寫到該資料夾（必須在 /private/tmp/codenv-test/ 底下），沒設就只驗證渲染結果與幾何。
@MainActor
final class F12FourColumnSnapshotTests: XCTestCase {
    private func pools() -> [ExtraKeyPool] {
        let src = ExtraKeySources.fake([
            "deepseek": ["key": "value", "response": [
                "is_available": true,
                "balance_infos": [["currency": "USD", "total_balance": "6.50", "topped_up_balance": "5.00", "granted_balance": "1.50"]],
            ]],
        ])
        var out = ExtraKeyPools.pools(src, groqCache: nil, kaggleCache: nil)
        out.append(contentsOf: ExtraKeyPools.localPools(src))
        out.append(ExtraKeyPool(name: "Colab", source: "Colab CLI", buckets: [], notes: ["剩餘：查不到", "消耗：查不到", "沒有開著的機器"]))
        out.append(ExtraKeyPool(name: "OpenRouter", source: "鑰匙圈", buckets: [], message: "查不到額度"))
        return out
    }

    func testFourColumnRenderHasFourColumnsAndShowsDeepSeekBalanceAndQwenDisabled() throws {
        let all = pools()
        let names = all.map(\.name)
        XCTAssertTrue(names.contains("DeepSeek"), "\(names)")
        XCTAssertTrue(names.contains("Qwen"), "\(names)")
        let deepSeek = try XCTUnwrap(all.first { $0.name == "DeepSeek" })
        XCTAssertTrue(deepSeek.notes.contains { $0.contains("餘額 6.50 USD（儲值 5.00＋贈送 1.50）") }, "\(deepSeek.notes)")
        let qwen = try XCTUnwrap(all.first { $0.name == "Qwen" })
        XCTAssertEqual(qwen.message, "已停用（不再使用）")

        let width = UsageFullPage.width(columns: 4, scale: 1)
        XCTAssertLessThanOrEqual(width, 1512, "4 欄寬度必須放得進 1512 pt 視窗：\(width)")
        XCTAssertEqual(UsageFullPage.columnCount(width: width - UsageFullPage.pad * 2,
                                                 cardWidth: UsageFullPage.cardWidth, gap: UsageFullPage.gap), 4)

        let root = UsagePoolCardsProbeView(pools: all, columns: 4).environment(\.uiScale, 1)
        let host = NSHostingView(rootView: root)
        host.appearance = NSAppearance(named: .darkAqua)
        host.sizingOptions = []
        host.frame = NSRect(x: 0, y: 0, width: width, height: 982)
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        XCTAssertGreaterThan(rep.pixelsWide, 0)

        // 實際渲染檢查（不只算常數）：頁面左邊距（x=2）取背景色；4 個欄中心的垂直線上，與背景色不同的列數要夠多，
        // 代表每一欄真的畫出了卡片（卡片漏欄、整片空白都會失敗）。
        func pixel(_ x: Int, _ y: Int) -> [Int] {
            guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { return [-1, -1, -1] }
            return [Int(c.redComponent * 255), Int(c.greenComponent * 255), Int(c.blueComponent * 255)]
        }
        let scale = CGFloat(rep.pixelsWide) / width
        let background = pixel(2, Int(300 * scale))
        let step = UsageFullPage.cardWidth + UsageFullPage.gap
        for column in 0..<4 {
            let x = Int((UsageFullPage.pad + step * CGFloat(column) + UsageFullPage.cardWidth / 2) * scale)
            var different = 0
            for y in stride(from: 0, to: rep.pixelsHigh, by: 2) where pixel(x, y) != background && pixel(x, y)[0] >= 0 { different += 1 }
            XCTAssertGreaterThan(different, 40, "第 \(column + 1) 欄中心線上應有卡片內容（與背景不同的列數 \(different)）")
        }
        // 最右邊（第 5 欄位置）不應再有卡片：欄數不是 5。
        let fifthX = Int((UsageFullPage.pad + step * 4 + UsageFullPage.cardWidth / 2) * scale)
        if fifthX < rep.pixelsWide {
            var extra = 0
            for y in stride(from: 0, to: rep.pixelsHigh, by: 2) where pixel(fifthX, y) != background { extra += 1 }
            XCTAssertLessThanOrEqual(extra, 40, "不應有第 5 欄")
        }

        if let raw = ProcessInfo.processInfo.environment["CODENV_F12_SHOT_DIR"] {
            // 以解析符號連結與 .. 之後的真實路徑檢查，只允許 /private/tmp/codenv-test/ 底下（hasPrefix 擋不住 ../ 與符號連結）。
            // Foundation 的 resolvingSymlinksInPath 會把 /private/tmp 化簡成 /tmp，所以允許根目錄也用同一個函式解析後再比。
            let resolved = URL(fileURLWithPath: raw).resolvingSymlinksInPath().standardizedFileURL.path
            let allowedRoot = URL(fileURLWithPath: "/private/tmp/codenv-test").resolvingSymlinksInPath().standardizedFileURL.path + "/"
            XCTAssertTrue(resolved.hasPrefix(allowedRoot), "CODENV_F12_SHOT_DIR 必須在 /private/tmp/codenv-test/ 底下：\(resolved)")
            if resolved.hasPrefix(allowedRoot) {
                try FileManager.default.createDirectory(atPath: resolved, withIntermediateDirectories: true)
                let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                try png.write(to: URL(fileURLWithPath: resolved).appendingPathComponent("f12-4col.png"), options: .atomic)
            }
        }
    }
}
