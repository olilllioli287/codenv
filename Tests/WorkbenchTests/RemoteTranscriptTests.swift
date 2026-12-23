import XCTest
import Foundation
@testable import Workbench

enum RemoteTranscriptChecks {
    static func run() -> [String] {
        var failures: [String] = []
        func check(_ condition: Bool, _ name: String) {
            if !condition { failures.append(name) }
        }
        func line(_ id: String, role: String = "user", content: Any, sidechain: Bool = false) throws -> Data {
            var data = try JSONSerialization.data(withJSONObject: ["uuid": id, "type": role,
                "timestamp": "2026-10-30T15:49:10.068Z", "isSidechain": sidechain,
                "message": ["role": role, "content": content]])
            data.append(10)
            return data
        }
        func blocks(_ message: [String: Any]?) -> [[String: Any]] { message?["blocks"] as? [[String: Any]] ?? [] }
        func ids(_ page: RemoteTranscript.Page) -> [String] { page.messages.compactMap { $0["id"] as? String } }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("RemoteTranscriptTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let plain = RemoteTranscript.convert(line: try line("plain", content: "你好"))
            check(plain?["id"] as? String == "plain" && plain?["role"] as? String == "user", "純文字基本欄位")
            check(plain?["ts"] as? String == "2026-10-30T15:49:10.068Z", "時間欄位")
            check(blocks(plain).first?["text"] as? String == "你好", "純文字內容")
            let rich = blocks(RemoteTranscript.convert(line: try line("rich", role: "assistant", content: [
                ["type": "thinking", "thinking": String(repeating: "想", count: 20_001)],
                ["type": "tool_use", "name": "Bash", "id": "b", "input": ["command": "echo\n" + String(repeating: "a", count: 210)]],
                ["type": "tool_use", "name": "Read", "id": "r", "input": ["file_path": "/tmp/a"]],
                ["type": "tool_use", "name": "Other", "id": "o", "input": ["x": 1]],
                ["type": "tool_result", "tool_use_id": "b", "content": [["type": "text", "text": "a"], ["type": "image"], ["type": "text", "text": "b"]], "is_error": true],
                ["type": "image", "source": ["type": "base64", "data": "secret"]]
            ])))
            check(rich.count == 7, "完整區塊轉換")
            if rich.count == 7 {
                check(rich[0]["text"] as? String == String(repeating: "想", count: 20_000) + "…（太長，後面省略）", "思考截斷")
                check((rich[1]["summary"] as? String)?.count == 200 && !(rich[1]["summary"] as? String ?? "").contains("\n"), "Bash 單行摘要")
                check(rich[2]["summary"] as? String == "/tmp/a", "路徑摘要")
                check(rich[3]["summary"] as? String == "{\"x\":1}", "其他工具 JSON 摘要")
                check(rich[4]["text"] as? String == "a\nb" && rich[4]["isError"] as? Bool == true, "工具結果陣列")
                check(rich[5]["at"] as? [Int] == [4, 1], "工具結果裡的圖片記位置"); check(rich[6]["at"] as? [Int] == [5] && !"\(rich[6])".contains("secret"), "圖片只記位置、不含資料")
            }
            let result = blocks(RemoteTranscript.convert(line: try line("result", content: [["type": "tool_result", "content": String(repeating: "z", count: 2_001)]])))
            check((result.first?["text"] as? String)?.count == 2_000 && result.first?["isError"] as? Bool == false, "工具結果截斷與預設")
            let long = blocks(RemoteTranscript.convert(line: try line("long", content: String(repeating: "字", count: 60_001))))
            check(long.first?["text"] as? String == String(repeating: "字", count: 60_000) + "…（太長，後面省略）", "文字截斷")
            let noise = "<bash-input>ls</bash-input>\n<bash-stdout>ok</bash-stdout><bash-stderr>err</bash-stderr>（這個指令測試）<bash-input>pwd</bash-input>問題〔codenv 換模型〕附件"
            check(blocks(RemoteTranscript.convert(line: try line("noise", content: noise))).first?["text"] as? String == "問題", "指令與換模型雜訊")
            let scheduled = "〔排程〕\n問題"
            check(blocks(RemoteTranscript.convert(line: try line("scheduled", content: scheduled))).first?["text"] as? String == scheduled, "保留排程標記")
            let named = "你好\n\n〔codenv 程式碼區〕我正在看 a.py 第 3 行\n\n〔codenv 聊天室名稱〕這段對話…「x」"
            check(blocks(RemoteTranscript.convert(line: try line("named", content: named))).first?["text"] as? String == "你好", "聊天室名稱與程式碼區附加行不外露")
            check(blocks(RemoteTranscript.convert(line: try line("named2", content: "問\n\n〔codenv 聊天室名稱〕x"))).first?["text"] as? String == "問", "只有名稱附加行也剝掉")
            let quoted = "我的問題\n\n〔codenv 引用〕使用者這則訊息是針對下面 1 則先前的訊息\n#1 我說（ref:u1）：\n> 舊的\n〔codenv 引用結束〕\n\n〔codenv 聊天室名稱〕x"
            check(blocks(RemoteTranscript.convert(line: try line("quoted", content: quoted))).first?["text"] as? String == "我的問題", "引用區塊不外露")
            check(RemoteTranscript.convert(line: try line("quoteonly", content: "\n\n〔codenv 引用〕請針對下面 1 則\n#1 我說（ref:u1）：\n> a\n〔codenv 引用結束〕")) == nil, "只有引用的訊息手機歷史不顯示空泡泡")
            check(RemoteTranscript.convert(line: try line("empty", content: "〔codenv 換模型〕附件")) == nil, "雜訊空訊息")
            check(RemoteTranscript.convert(line: try line("side", content: "x", sidechain: true)) == nil, "略過 sidechain")
            check(RemoteTranscript.convert(line: try line("system", role: "system", content: "x")) == nil, "略過非對話")
            check(RemoteTranscript.convert(line: Data("invalid".utf8)) == nil, "略過損毀 JSON")
            let missing = RemoteTranscript.convert(line: Data(#"{"type":"user","message":{"content":"x"}}"#.utf8))
            check(missing?["ts"] is NSNull && (missing?["id"] as? String)?.hasPrefix("line:") == true, "缺少時間與識別碼")

            let file = folder.appendingPathComponent("messages.jsonl")
            var data = Data()
            for i in 0..<200 { data.append(try line("\(i)", content: "訊息 \(i)")) }
            try data.write(to: file)
            var cursor: String?
            var seen: [String] = []
            var expectedEnd = 200
            for iteration in 0..<10 {
                let page = RemoteTranscript.page(sources: RemoteTranscript.sources([file]), before: cursor, limit: 30)
                let start = max(0, expectedEnd - 30)
                check(ids(page) == (start..<expectedEnd).map { "\($0)" }, "分頁 \(iteration) 順序")
                seen.append(contentsOf: ids(page))
                expectedEnd = start
                if !page.hasMore { break }
                check(page.nextCursor != nil && page.nextCursor != cursor, "游標向前移動")
                cursor = page.nextCursor
            }
            check(seen.count == 200 && Set(seen).count == 200 && expectedEnd == 0, "分頁不重複不遺漏")
            for bad in ["abc", "99:0", "KEY:999999999999", "-1:5", "KEY:2", "KEY:18446744073709551616", "/tmp:0", "KEY:", ":0"].map({ $0.replacingOccurrences(of: "KEY", with: RemoteTranscript.Source(file).key) }) {
                check(RemoteTranscript.page(sources: RemoteTranscript.sources([file]), before: bad, limit: 30).messages.isEmpty, "拒絕游標 \(bad)")
            }
            check(RemoteTranscript.page(sources: RemoteTranscript.sources([file]), before: nil, limit: 0).messages.count == 1, "limit 下限")
            check(RemoteTranscript.page(sources: RemoteTranscript.sources([file]), before: nil, limit: 999).messages.count == 200, "limit 上限")
            let old = folder.appendingPathComponent("old.jsonl")
            var older = try line("old0", content: "old")
            older.append(try line("old1", content: "old"))
            try older.write(to: old)
            let new = folder.appendingPathComponent("new.jsonl")
            try line("new", content: "new").write(to: new)
            let cross = RemoteTranscript.page(sources: RemoteTranscript.sources([new, old]), before: nil, limit: 2)
            check(ids(cross) == ["old1", "new"] && cross.hasMore, "跨檔第一頁")
            let crossLast = RemoteTranscript.page(sources: RemoteTranscript.sources([new, old]), before: cross.nextCursor, limit: 2)
            check(ids(crossLast) == ["old0"] && !crossLast.hasMore, "跨檔接續")
            let empty = folder.appendingPathComponent("empty.jsonl")
            try Data().write(to: empty)
            check(RemoteTranscript.page(sources: RemoteTranscript.sources([empty]), before: nil, limit: 30).messages.isEmpty, "空檔")
            check(!RemoteTranscript.page(sources: RemoteTranscript.sources([]), before: nil, limit: 30).hasMore, "空清單")
            var partial = try line("complete", content: "ok")
            partial.append(Data((#"{"type":"user","message":{"content":"unfinished"}}"#).utf8))
            try partial.write(to: new)
            check(ids(RemoteTranscript.page(sources: RemoteTranscript.sources([new]), before: nil, limit: 30)) == ["complete"], "略過無換行尾行")
            try Data(#"{"type":"user","message":{"content":"unfinished"}}"#.utf8).write(to: new)
            check(RemoteTranscript.page(sources: RemoteTranscript.sources([new]), before: nil, limit: 30).messages.isEmpty, "單行尚未完成")

            // 大行同時驗證跨塊拼接與記憶體上限。
            var big = try line("before", content: "ok")
            big.append(try line("two-mb", content: String(repeating: "a", count: 2 * 1_048_576)))
            big.append(try line("oversized", content: String(repeating: "b", count: 16 * 1_048_576 + 1)))
            big.append(try line("after", content: "ok"))
            try big.write(to: new)
            let largePage = RemoteTranscript.page(sources: RemoteTranscript.sources([new]), before: nil, limit: 30)
            check(ids(largePage) == ["before", "two-mb", "after"] && !largePage.hasMore, "跨 1 MiB 塊、2 MB 訊息、略過超過 16 MiB 行")
            check((blocks(largePage.messages.dropFirst().first).first?["text"] as? String)?.hasSuffix("…（太長，後面省略）") == true, "大型訊息正常轉換")
            let firstLarge = RemoteTranscript.page(sources: RemoteTranscript.sources([new]), before: nil, limit: 1)
            let secondLarge = RemoteTranscript.page(sources: RemoteTranscript.sources([new]), before: firstLarge.nextCursor, limit: 1)
            check(ids(secondLarge) == ["two-mb"] && secondLarge.hasMore, "大行游標續讀")
        } catch { failures.append("測試檔案操作失敗：\(error)") }
        return failures
    }
}

final class RemoteTranscriptTests: XCTestCase {
    private func row(_ id: String, _ text: String, role: String = "user") -> Data {
        try! JSONSerialization.data(withJSONObject: ["uuid": id, "type": role, "message": ["role": role, "content": text]]) + Data([10])
    }
    private func file(_ name: String = "a.jsonl") throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("remote-after-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir.appendingPathComponent(name)
    }
    private func append(_ data: Data, _ url: URL) throws {
        let h = try FileHandle(forWritingTo: url); try h.seekToEnd(); try h.write(contentsOf: data); try h.close()
    }
    private func ids(_ p: RemoteTranscript.Page) -> [String] { p.messages.compactMap { $0["id"] as? String } }

    /// 斷線再久都不漏、不重複；寫到一半的行不算
    func testAfterReturnsEverythingExactlyOnce() throws {
        let url = try file()
        try row("0", "開頭").write(to: url)
        let sources = RemoteTranscript.sources([url])
        var tail = RemoteTranscript.page(sources: sources, before: nil, limit: 40).tail
        XCTAssertEqual(RemoteTranscript.after(sources: sources, tail: tail, limit: 10).items.count, 0)
        for i in 1...95 { try append(row("\(i)", "第 \(i) 則"), url) }
        let half = row("half", "寫到一半"), cut = half.count / 2
        try append(half.prefix(cut), url)
        var seen: [String] = [], more = true, rounds = 0
        while more, rounds < 50 {
            let p = RemoteTranscript.after(sources: sources, tail: tail, limit: 10)
            XCTAssertFalse(p.reset)
            seen += ids(p); tail = p.tail; more = p.hasMore; rounds += 1
        }
        XCTAssertEqual(seen, (1...95).map(String.init))
        XCTAssertEqual(rounds, 10)
        try append(half.suffix(from: cut), url)
        XCTAssertEqual(ids(RemoteTranscript.after(sources: sources, tail: tail, limit: 10)), ["half"])
    }

    func testAfterSmallByteBudgetAndHugeLineStillAdvance() throws {
        let url = try file()
        try Data().write(to: url)
        let sources = RemoteTranscript.sources([url])
        var tail = RemoteTranscript.page(sources: sources, before: nil, limit: 40).tail
        for i in 0..<5 { try append(row("\(i)", String(repeating: "a", count: 1_500_000)), url) }
        try append(row("huge", String(repeating: "b", count: 17 * 1_048_576)), url)
        try append(row("last", "尾"), url)
        var seen: [String] = [], more = true, rounds = 0
        while more, rounds < 50 {
            let p = RemoteTranscript.after(sources: sources, tail: tail, limit: 100, maxBytes: 1)
            seen += ids(p); tail = p.tail; more = p.hasMore; rounds += 1
        }
        XCTAssertEqual(seen, ["0", "1", "2", "3", "4", "last"])
    }

    func testAfterResetsWhenRecordChanges() throws {
        let a = try file("a.jsonl"), b = try file("b.jsonl")
        try (row("1", "x") + row("2", "y")).write(to: a)
        try row("3", "z").write(to: b)
        let tail = RemoteTranscript.page(sources: RemoteTranscript.sources([a]), before: nil, limit: 40).tail
        XCTAssertFalse(RemoteTranscript.after(sources: RemoteTranscript.sources([a, b]), tail: tail, limit: 10).reset)
        XCTAssertTrue(RemoteTranscript.after(sources: RemoteTranscript.sources([b, a]), tail: tail, limit: 10).reset, "換了引擎")
        try row("1", "x").write(to: a)
        XCTAssertTrue(RemoteTranscript.after(sources: RemoteTranscript.sources([a]), tail: tail, limit: 10).reset, "檔案變短")
        for bad in ["", "abc", ":1", "../../etc/passwd:0", "\(RemoteTranscript.Source(a).key):1"] {
            XCTAssertTrue(RemoteTranscript.after(sources: RemoteTranscript.sources([a]), tail: bad, limit: 10).reset, bad)
        }
        XCTAssertFalse(RemoteTranscript.after(sources: [], tail: "-:0", limit: 10).reset, "還沒有紀錄")
        XCTAssertTrue(RemoteTranscript.after(sources: RemoteTranscript.sources([a]), tail: "-:0", limit: 10).reset, "紀錄剛出現")
    }

    func testSystemInsertedTextIsNotShownAsUserText() {
        func blocks(_ text: String, extra: [String: Any] = [:]) -> [[String: Any]]? {
            let o: [String: Any] = ["uuid": "X", "type": "user", "message": ["role": "user", "content": text]].merging(extra) { _, b in b }
            return RemoteTranscript.convert(line: try! JSONSerialization.data(withJSONObject: o))?["blocks"] as? [[String: Any]]
        }
        let id = UUID().uuidString.lowercased()
        let notice = blocks("⟦codenv-notice:\(id):begin⟧\n看板提示\n⟦codenv-notice:\(id):end⟧\n\n我打的字")
        XCTAssertEqual(notice?.map { $0["type"] as? String }, ["notice", "text"])
        XCTAssertEqual(notice?.last?["text"] as? String, "我打的字")
        let auto = blocks(ChatPane.wrapAutomatedNotice("派工內容", source: "派工"))
        XCTAssertEqual(auto?.count, 1); XCTAssertEqual(auto?.first?["text"] as? String, "派工內容")
        XCTAssertEqual(blocks("<task-notification><summary>做完了</summary></task-notification>")?.first?["type"] as? String, "notice")
        XCTAssertEqual(blocks("<command-name>/compact</command-name><command-args>短</command-args>")?.first?["text"] as? String, "/compact 短")
        XCTAssertNil(blocks("<command-name>/rename</command-name>"))
        XCTAssertNil(blocks("<local-command-stdout>x</local-command-stdout>"))
        for flag in ["isMeta", "isCompactSummary", "isSidechain"] { XCTAssertNil(blocks("x", extra: [flag: true]), flag) }
        XCTAssertNil(blocks("x", extra: ["parent_tool_use_id": "t"]))
    }

    func testStoppedAndFailedTurnsAreShown() {
        func notice(_ o: [String: Any]) -> String? {
            let m = RemoteTranscript.convert(line: try! JSONSerialization.data(withJSONObject: o.merging(["type": "result"]) { a, _ in a }))
            return (m?["blocks"] as? [[String: Any]])?.first?["text"] as? String
        }
        XCTAssertEqual(notice(["stopped": true, "is_error": false]), L("已停止"))
        XCTAssertEqual(notice(["is_error": true, "result": "額度用完了"]), "額度用完了")
        XCTAssertNil(notice(["is_error": false, "result": "正常結束"]))
        XCTAssertNil(notice(["is_error": true]))
    }

    func testAll() { XCTAssertEqual(RemoteTranscriptChecks.run(), []) }
}
