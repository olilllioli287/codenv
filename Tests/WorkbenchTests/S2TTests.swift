import XCTest
@testable import Workbench

final class S2TTests: XCTestCase {
    func testTableConvertsExpectedSimplifiedCharacters() {
        XCTAssertEqual(
            S2T.convert("这个问题在软件测试时会让网络和档案处理出错"),
            "這個問題在軟件測試時會讓網絡和檔案處理出錯"
        )
        XCTAssertEqual(
            S2T.convert("请点击按钮选择简体转繁体的环境设置"),
            "请點擊按鈕選擇簡體轉繁體的環境設置"
        )
        XCTAssertEqual(
            S2T.convert("电源代码运行错误，验证确认后重新读取"),
            "電源代碼運行錯誤，驗證確認后重新讀取"
        )
    }

    func testAmbiguousAndExcludedCharactersRemainUnchanged() {
        let excluded: [Character] = [
            "后", "发", "历", "据", "术",
            "干", "里", "面", "松", "只", "台", "余", "复", "几", "系",
            "准", "制", "范", "冲", "谷", "丑", "斗", "钟", "云", "苏",
            "尽", "卷", "须", "征", "致", "团", "才", "表", "借", "价",
            "汇", "获", "症",
        ]
        for ch in excluded {
            XCTAssertNil(S2T.table[ch], "一簡對多繁或常用繁體字不應在 S2T 表中：\(ch)")
            XCTAssertEqual(S2T.convert(String(ch)), String(ch))
        }
        // 實例詞彙不可誤改
        XCTAssertEqual(S2T.convert("皇后"), "皇后")
        XCTAssertEqual(S2T.convert("白术"), "白术")
        XCTAssertEqual(S2T.convert("拮据"), "拮据")
        XCTAssertEqual(S2T.convert("发现历史"), "发現历史")
    }

    func testTableValuesAreSingleCharactersAndDistinctFromKeys() {
        XCTAssertFalse(S2T.table.isEmpty)
        for (key, value) in S2T.table {
            XCTAssertEqual(String(key).count, 1)
            XCTAssertEqual(String(value).count, 1)
            XCTAssertNotEqual(key, value, "簡繁相同字不應放進表內：\(key)")
        }
    }

    func testStreamingChunkSplittingProducesIdenticalOutput() {
        let sample = "这是一个测试：当外部服务器返回简体与繁體混合的软件设计、验证、档案与网络说明（含皇后、白术、拮据、English 123）时，任意切分 chunk 的转换结果必须一致。"
        let whole = S2T.convert(sample)

        for chunkSize in [1, 2, 3, 5, 7, 13] {
            var reconstructed = ""
            var idx = sample.startIndex
            while idx < sample.endIndex {
                let end = sample.index(idx, offsetBy: chunkSize, limitedBy: sample.endIndex) ?? sample.endIndex
                reconstructed += S2T.convert(String(sample[idx..<end]))
                idx = end
            }
            XCTAssertEqual(reconstructed, whole, "chunkSize=\(chunkSize) 時串流轉換結果應與整段一致")
        }
    }

    func testAddedHighFrequencyCharactersConvertAndAmbiguousStayOut() {
        XCTAssertEqual(S2T.convert("费波那契数列递归调用学习类变义号显示"), "费波那契數列遞歸調用學習類變義號顯示")
        XCTAssertNil(S2T.table["制"], "制 一簡對多繁（制／製），不放進表")
        XCTAssertEqual(S2T.convert("复制"), "复制")
    }
}
