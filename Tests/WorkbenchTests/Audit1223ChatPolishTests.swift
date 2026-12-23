import WebKit
import XCTest
@testable import Workbench

/// 逐字輸出時的圖片邊框、行內數學式與金額、選擇題裡的數學式、內容壞掉的工具卡
final class Audit1223ChatPolishTests: XCTestCase {
    private final class Loaded: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        var done: () -> Void = {}, answers: [[String: Any]] = [], permissions: [[String: Any]] = []
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { done() }
        func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) {
            guard let o = m.body as? [String: Any] else { return }
            if o["type"] as? String == "answer" { answers.append(o) }
            if o["type"] as? String == "permission" { permissions.append(o) }
        }
    }

    /// 真的聊天頁，圖片走 App 的讀檔方式；不掛視窗，畫面更新用計時器代替
    @MainActor
    private func page() throws -> (web: WKWebView, loaded: Loaded, js: (String) throws -> String) {
        _ = NSApplication.shared
        let loaded = Loaded(), config = WKWebViewConfiguration()
        config.userContentController.add(loaded, name: "wb")
        config.setURLSchemeHandler(LocalImageScheme.shared, forURLScheme: LocalImageScheme.scheme)
        config.userContentController.addUserScript(WKUserScript(source: "window.requestAnimationFrame = (f) => setTimeout(() => f(performance.now()), 16);", injectionTime: .atDocumentStart, forMainFrameOnly: true))
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: config)
        let e = expectation(description: "載入聊天頁")
        loaded.done = { e.fulfill() }
        web.navigationDelegate = loaded
        web.loadFileURL(ChatPane.chatFolder.appendingPathComponent("index.html"), allowingReadAccessTo: ChatPane.chatFolder)
        wait(for: [e], timeout: 10)
        let js: (String) throws -> String = { [unowned self] code in
            let e = self.expectation(description: "js")
            var out: Any?
            web.evaluateJavaScript(code) { r, err in out = r; if let err { XCTFail("JS 失敗：\(err)") }; e.fulfill() }
            self.wait(for: [e], timeout: 20)
            return out as? String ?? ""
        }
        _ = try js("window.say = (t) => wb.event({ type: 'assistant', message: { id: 'm' + Math.random(), role: 'assistant', content: [{ type: 'text', text: t }] } }); ''")
        return (web, loaded, js)
    }
    @MainActor
    private func until(_ js: (String) throws -> String, _ condition: String) throws {
        let deadline = Date().addingTimeInterval(20)
        while try js("String(!!(\(condition)))") != "true" {
            guard Date() < deadline else { return XCTFail("等不到：\(condition)") }
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
    }

    /// 圖後面還在輸出文字時，同一段每次都重畫：重新放進去的那一刻就要有框，不能等下一格
    @MainActor
    func testImageEdgeStaysWhileTextIsStillComing() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("edge-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        for (name, side, want) in [("大圖", 300, "true"), ("小圖示", 24, "false")] {
            let (_, _, js) = try page()
            let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            let file = dir.appendingPathComponent("\(side).png")
            try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: file)
            _ = try js("""
                window.more = (text) => wb.event({ type: 'stream_event', event: { type: 'content_block_delta', index: 0, delta: { type: 'text_delta', text } } });
                wb.event({ type: 'stream_event', event: { type: 'message_start', message: { id: 's' } } });
                wb.event({ type: 'stream_event', event: { type: 'content_block_start', index: 0, content_block: { type: 'text', text: '' } } });
                more('看圖 ![x](\(file.path)) 後面'); ''
                """)
            try until(js, "[...document.querySelectorAll('.md-img')].some((i) => i.complete && i.naturalWidth)")
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            // 重畫之後、畫面更新之前的樣子
            _ = try js("window.seen = []; new MutationObserver((l) => { for (const m of l) for (const a of m.addedNodes) if (a.querySelectorAll) for (const i of a.querySelectorAll('.md-img')) seen.push(i.classList.contains('edge')); }).observe(document.querySelector('.md'), { childList: true, subtree: true }); ''")
            for _ in 0..<8 { _ = try js("more('再多幾個字'); ''"); RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
            try until(js, "seen.length >= 5")
            XCTAssertEqual(try js("[...new Set(seen)].join()"), want, "\(name)：重畫的每一次")
        }
        // 同一則裡同一張圖兩次、後面跟一張讀不出來的：好的兩張都框，壞的不留框
        let (_, _, js) = try page()
        let good = dir.appendingPathComponent("300.png").path, broken = "data:image/png;base64,AAAA"
        _ = try js("""
            window.more = (text) => wb.event({ type: 'stream_event', event: { type: 'content_block_delta', index: 0, delta: { type: 'text_delta', text } } });
            wb.event({ type: 'stream_event', event: { type: 'message_start', message: { id: 's' } } });
            wb.event({ type: 'stream_event', event: { type: 'content_block_start', index: 0, content_block: { type: 'text', text: '' } } });
            more('![x](\(good)) ![x](\(good)) ![x](\(broken)) 後面'); ''
            """)
        try until(js, "[...document.querySelectorAll('.md-img')].filter((i) => i.complete).map((i) => !!i.naturalWidth).join() === 'true,true,false'")      // 字是慢慢吐出來的：三張都到了才開始看
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        _ = try js("window.seen = []; new MutationObserver((l) => { for (const m of l) for (const a of m.addedNodes) if (a.querySelectorAll && a.querySelector('.md-img')) seen.push([...a.querySelectorAll('.md-img')].map((i) => i.classList.contains('edge')).join()); }).observe(document.querySelector('.md'), { childList: true, subtree: true }); ''")
        for _ in 0..<8 { _ = try js("more('再多幾個字'); ''"); RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        try until(js, "seen.length >= 5")
        XCTAssertEqual(try js("[...new Set(seen)].join(' ')"), "true,true,false")
    }

    /// 前面有金額也不影響後面的數學式；金額本身照原樣
    @MainActor
    func testInlineMathNextToMoney() throws {
        let (_, _, js) = try page()
        for (text, formulas, rest) in [
            ("時間是 $O(n)$", 1, "時間是"), ("花 $5 跑 $O(n)$ 的", 1, "花 $5 跑"), ("花$5跑$O(n)$", 1, "花$5跑"), ("每月$5，跑$O(n)$", 1, "每月$5，跑"),
            ("It costs $5 and runs in $O(n)$.", 1, "It costs $5 and runs in"), ("$5/月，$n$ 個", 1, "$5/月，"), ("$O(n)$5 和 $x$", 1, "$O(n)$5 和"),
            ("價格 $5 到 $10", 0, "價格 $5 到 $10"), ("價格$5到$10", 0, "價格$5到$10"), ("$5、$10、$20", 0, "$5、$10、$20"), ("10$，20$", 0, "10$，20$"), ("10$到20$", 0, "10$到20$"), ("US$5 與 NT$150", 0, "US$5 與 NT$150"),
            ("$100$、$2^n$、$3x+5$、$1.5\\times 10^3$", 4, "、"), ("$0 \\le x 且 x \\le 1$", 1, "且"), ("$O(n)$、$O(1)$", 2, "、"), ("比較 $0^+$ 與 $0^-$，在 $1^-$ 處", 3, "，在"),
        ] {
            _ = try js("wb.clear(); say(\(String(decoding: try JSONEncoder().encode(text), as: UTF8.self))); ''")
            XCTAssertEqual(try js("document.querySelectorAll('.md .katex').length + ',' + document.querySelectorAll('.katex-error').length"), "\(formulas),0", text)
            XCTAssertTrue(try js("document.querySelector('.md').textContent").contains(rest), text)
        }
        // 程式碼裡的不動
        _ = try js("wb.clear(); say('`$O(n)$`'); ''")
        XCTAssertEqual(try js("document.querySelector('.md code').textContent"), "$O(n)$")
    }

    /// 選擇題的題目、選項、說明也畫數學式；其他符號照原樣；送出的答案是原文
    @MainActor
    func testMathInQuestions() throws {
        let (_, loaded, js) = try page()
        _ = try js("""
            window.input = { questions: [{ header: '複雜度', question: '花 $5 的那個是 $O(n)$ 還是 <b>別的</b>？', options: [{ label: '$O(n)$', description: '走一遍 $n$ 個' }, { label: '**兩個** _都_ 不是' }] }] };
            wb.event({ type: 'assistant', message: { id: 'q', role: 'assistant', content: [{ type: 'tool_use', id: 'q', name: 'AskUserQuestion', input }] } });
            wb.event({ type: 'control_request', request_id: 'r', request: { subtype: 'can_use_tool', tool_name: 'AskUserQuestion', tool_use_id: 'q', input } });
            window.count = () => ['.q-q', '.opt-l', '.opt-d'].map((s) => document.querySelector('.ask ' + s).querySelectorAll('.katex').length).join(); ''
            """)
        XCTAssertEqual(try js("count()"), "1,1,1")
        XCTAssertEqual(try js("String(document.querySelector('.ask .q-q').textContent.includes('花 $5 的那個是') && document.querySelector('.ask .q-q').textContent.includes('<b>別的</b>'))"), "true")
        XCTAssertEqual(try js("document.querySelectorAll('.ask .opt-l')[1].textContent"), "**兩個** _都_ 不是")
        XCTAssertEqual(try js("document.querySelector('.ask .opt-l').getAttribute('aria-label')"), "$O(n)$", "VoiceOver 念得到")
        _ = try js("document.querySelector('.ask .opt').click(); document.querySelector('.ask .primary').click(); ''")
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(loaded.answers.map { ($0["updatedInput"] as? [String: Any])?["answers"] as? [String: String] }, [["花 $5 的那個是 $O(n)$ 還是 <b>別的</b>？": "$O(n)$"]])
        XCTAssertEqual(try js("count()"), "1,1,1", "答完之後")
        // 播報念原文，不是排版後黏在一起的字；數學式裡的 < > 不會變成標籤
        _ = try js(#"wb.clear(); { const input = { questions: [{ question: '選 $\\frac{a}{b}$ 還是 $a<b>c$', options: [{ label: '甲' }] }] }; wb.event({ type: 'assistant', message: { id: 'q2', role: 'assistant', content: [{ type: 'tool_use', id: 'q2', name: 'AskUserQuestion', input }] } }); wb.event({ type: 'control_request', request_id: 'r2', request: { subtype: 'can_use_tool', tool_name: 'AskUserQuestion', tool_use_id: 'q2', input } }); } ''"#)
        XCTAssertTrue(try js("document.querySelector('.say').textContent").contains(#"選 $\frac{a}{b}$ 還是 $a<b>c$"#))
        XCTAssertEqual(try js("document.querySelectorAll('.ask .q-q .katex').length + ',' + document.querySelectorAll('.ask .q-q b').length"), "2,0")
    }

    private static let toolHelpers = """
        window.as = (id, content, parent) => ({ type: 'assistant', ...(parent ? { parent_tool_use_id: parent } : {}), message: { id, role: 'assistant', content } });
        window.tl = (id, name, input) => ({ type: 'tool_use', id, name, input });
        window.live = (id, name, input, parent) => wb.event(as('m' + id, [tl(id, name, input)], parent));
        window.done = (id, tur) => wb.event({ type: 'user', ...(tur ? { tool_use_result: tur } : {}), message: { role: 'user', content: [{ type: 'tool_result', tool_use_id: id, content: '結果 ' + id }] } });
        window.ctl = (id, name, input) => wb.event({ type: 'control_request', request_id: 'r' + id, request: { subtype: 'can_use_tool', tool_name: name, tool_use_id: id, input } });
        window.head = (i = 0) => { const t = document.querySelectorAll('.log .tool')[i]; return t ? t.querySelector('.tool-sum').textContent + '｜' + ['running', 'waiting', 'denied', 'stopped', 'error', 'done'].filter((c) => t.classList.contains(c)).join() : '沒有這張'; };
        window.body = (i = 0) => { const t = document.querySelectorAll('.log .tool')[i]; if (!t.classList.contains('open')) t.querySelector('.tool-h').click(); return t.classList.contains('open') ? [...t.querySelectorAll('.tool-b .diff .dl')].map((l) => l.querySelector('.sg').textContent + l.querySelector('.tx').textContent).join('') : '沒有展開'; }; ''
        """

    /// 即時送來的工具內容壞了：還是要看得到一列，後面的核准、結果接得上，正常內容來了就換掉；舊紀錄裡的照舊不顯示
    @MainActor
    func testLiveToolWithBrokenInputStaysVisible() throws {
        let (_, _, js) = try page()
        _ = try js(Self.toolHelpers)
        for (name, bad) in [("WebFetch", "{ url: 5 }"), ("ApplyPatch", "{ changes: [null] }"), ("MultiEdit", "{ file_path: '/a', edits: [null] }")] {
            let row = "\(name)內容無法顯示"
            XCTAssertEqual(try js("wb.clear(); live('t', '\(name)', \(bad)); head()"), "\(row)｜running")
            XCTAssertEqual(try js("ctl('t', '\(name)', \(bad)); head() + document.querySelectorAll('.perm.pending').length"), "\(row)｜waiting1", "核准接得上")
            XCTAssertEqual(try js("done('t'); head() + document.querySelectorAll('.perm.pending').length"), "\(row)｜done0", "結果接得上")
            XCTAssertEqual(try js("{ const t = document.querySelector('.log .tool'); if (!t.classList.contains('open')) t.querySelector('.tool-h').click(); window.r_ = t.querySelector('.tool-b').textContent; } String(r_.includes('結果 t') && r_.includes('參數'))"), "true", "展開看得到原始參數和結果")
            // 先開始、後面才給內容（逐字輸出）
            XCTAssertEqual(try js("wb.clear(); wb.event({ type: 'stream_event', event: { type: 'message_start', message: { id: 'mt' } } }); wb.event({ type: 'stream_event', event: { type: 'content_block_start', index: 0, content_block: { type: 'tool_use', id: 't', name: '\(name)', input: {} } } }); live('t', '\(name)', \(bad)); head()"), "\(row)｜running", "逐字輸出")
            // 子代理裡的也看得到
            XCTAssertEqual(try js("wb.clear(); live('ag', 'Agent', { description: '甲', prompt: 'x' }); live('ag2', 'Agent', { description: '乙', prompt: 'x' }); live('t', '\(name)', \(bad), 'ag'); head(1)"), "\(row)｜running")
            XCTAssertEqual(try js("wb.history([as('m', [tl('t', '\(name)', \(bad))])]); String(document.querySelectorAll('.log .tool').length)"), "0", "舊紀錄照舊跳過")
        }
        // 子代理裡的 Bash：結果、核准接得上，不會多出第二張。指令是數字的照字面顯示；真的畫不出來的（用假的），外面那行也寫內容無法顯示
        _ = try js(#"window.boom = false; for (const [k, bad] of [['trim', '通知時壞'], ['split', '指令壞']]) { const f = String.prototype[k]; String.prototype[k] = function (...a) { if (boom && String(this) === bad) throw new Error('測試用'); return f.apply(this, a); }; } window.two = () => head(1) + document.querySelectorAll('.log .tool').length + document.querySelectorAll('.perm.pending').length; ''"#)
        for (bad, inside, outside) in [("{ command: 5 }", "執行5", "執行 5"), ("{ command: '指令壞' }", "Bash內容無法顯示", "Bash 內容無法顯示")] {
            let start = "wb.clear(); live('ag', 'Agent', { description: '甲', prompt: 'x' }); boom = true; live('t', 'Bash', \(bad), 'ag'); boom = false;"
            XCTAssertEqual(try js("\(start) document.querySelector('.log .tool .tool-meta').textContent"), outside, bad)
            XCTAssertEqual(try js("two()"), "\(inside)｜running20", bad)
            XCTAssertEqual(try js("done('t'); two()"), "\(inside)｜done20", "\(bad)：結果")
            XCTAssertEqual(try js("\(start) ctl('t', 'Bash', \(bad)); two()"), "\(inside)｜waiting21", "\(bad)：核准")
            XCTAssertEqual(try js("done('t'); two()"), "\(inside)｜done20", "\(bad)：核准之後的結果")
        }
        // 卡片好的、外面那行自己畫錯：卡片照樣登記好
        _ = try js("wb.clear(); live('ag', 'Agent', { description: '甲', prompt: 'x' }); boom = true; live('t', 'Bash', { command: 'ls', description: '通知時壞' }, 'ag'); boom = false; ''")
        XCTAssertEqual(try js("ctl('t', 'Bash', { command: 'ls' }); two()"), "執行ls｜waiting21", "通知上層時出錯：核准")
        XCTAssertEqual(try js("done('t'); live('t', 'Bash', { command: 'ls', description: '通知時壞' }, 'ag'); two()"), "執行ls｜done20", "通知上層時出錯：結果、再送一次")
        XCTAssertEqual(try js("wb.clear(); live('t', 'MultiEdit', { file_path: '/a', edits: [null] }); window.h_ = head(); live('t', 'MultiEdit', { file_path: '/事', edits: [{ old_string: 'x', new_string: 'y' }] }); h_ + '→' + head() + '｜' + body()"), "MultiEdit內容無法顯示｜running→編輯/事｜running｜−x+y", "正常內容來了，標題和展開的差異都換掉")
    }

    /// 模型偶爾把待辦清單給成數字、字串，或夾著空的：卡片照樣畫得出來，展開、結果都接得上；舊紀錄裡的也看得到
    @MainActor
    func testTodoWithoutAProperListStillDraws() throws {
        let (_, _, js) = try page()
        _ = try js(Self.toolHelpers)
        for (bad, items) in [("5", ""), ("'甲'", ""), ("null", ""), ("[null, { content: '事', status: 'completed' }]", "事")] {
            let input = "{ todos: \(bad) }"
            XCTAssertEqual(try js("wb.clear(); live('t', 'TodoWrite', \(input)); head()"), "待辦清單｜running", bad)
            XCTAssertEqual(try js("done('t'); body(); [head(), document.querySelector('.log .tool').classList.contains('open'), document.querySelector('.log .tool .tool-b .todos').textContent].join('｜')"), "待辦清單｜done｜true｜\(items)", bad)
            XCTAssertEqual(try js("wb.history([as('m', [tl('t', 'TodoWrite', \(input))])]); body(); [document.querySelectorAll('.log .tool').length, head(), document.querySelector('.log .tool .tool-b .todos').textContent].join('｜')"), "1｜待辦清單｜stopped｜\(items)", "舊紀錄：\(bad)")
        }
    }

    /// Edit／MultiEdit 更新內容：差異照新的算；壞的更新換回原本的，之後正常的更新、結果都套得上
    @MainActor
    func testEditUpdatesRecomputeTheDiff() throws {
        let (_, _, js) = try page()
        _ = try js(Self.toolHelpers)
        for (name, input) in [("Edit", "(n) => ({ file_path: '/甲.txt', old_string: '舊', new_string: Array.from({ length: n }, (_, i) => '新' + i).join('\\n') })"),
                              ("MultiEdit", "(n) => ({ file_path: '/甲.txt', edits: [{ old_string: '舊', new_string: Array.from({ length: n }, (_, i) => '新' + i).join('\\n') }] })")] {
            let bad = name == "Edit" ? "{ file_path: '/甲.txt', old_string: 5, new_string: 'x' }" : "{ file_path: '/甲.txt', edits: [null] }"
            for (label, send) in [("即時", "(x) => wb.event(as('m', [tl('t', '\(name)', x)]))"), ("同步", "(x) => wb.historyAppend([as('m', [tl('t', '\(name)', x)])])")] {
                _ = try js("wb.history([]); window.mk = \(input); window.send = \(send); window.meta = () => document.querySelector('.log .tool .tool-meta').textContent; send(mk(1)); ''")
                XCTAssertEqual(try js("meta()"), "+1−1", "\(label) \(name) 對照")
                XCTAssertEqual(try js("send(mk(3)); meta()"), "+3−1", "\(label) \(name)：新內容套得上")
                XCTAssertEqual(try js("send(\(bad)); meta()"), "+3−1", "\(label) \(name)：壞的換回原本的")
                XCTAssertEqual(try js("send(mk(5)); meta()"), "+5−1", "\(label) \(name)：壞的之後，正常的更新")
                XCTAssertEqual(try js("send(\(bad)); done('t', { filePath: '/甲.txt' }); meta() + head()"), "+5−1編輯/甲.txt｜done", "\(label) \(name)：壞的之後，結果")
            }
        }
    }

    /// 選擇題：使用者正在回答時題目不能被換掉；真的畫不出來時留一列，改用只能拒絕的核准卡問
    @MainActor
    func testQuestionsSurviveBadUpdates() throws {
        let (_, loaded, js) = try page()
        _ = try js(Self.toolHelpers)
        _ = try js("window.input = { questions: [{ question: '哪個', options: [{ label: '甲' }, { label: '乙' }] }] }; ''")
        for bad in ["{}", "{ questions: 5 }", "{ questions: [{ question: '別題', options: [] }] }"] {
            loaded.answers = []
            _ = try js("wb.clear(); live('q', 'AskUserQuestion', input); ctl('q', 'AskUserQuestion', input); live('q', 'AskUserQuestion', \(bad)); document.querySelectorAll('.ask.pending .opt')[1].click(); document.querySelector('.ask.pending .primary').click(); ''")
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            XCTAssertEqual(loaded.answers.map { ($0["updatedInput"] as? [String: Any])?["answers"] as? [String: String] }, [["哪個": "乙"]], bad)
        }
        // 畫到一半出錯（用假的：設選項清單時丟例外）
        _ = try js("window.boom = true; { const f = Element.prototype.setAttribute; Element.prototype.setAttribute = function (k, v) { if (boom && v === 'radiogroup') throw new Error('測試用'); return f.call(this, k, v); }; } ''")
        XCTAssertEqual(try js("wb.clear(); live('q', 'AskUserQuestion', input); [document.querySelectorAll('.ask').length, document.querySelector('.ask .note') ? document.querySelector('.ask .note').textContent : '', document.querySelectorAll('.ask.pending').length].join()"), "1,內容無法顯示,0")
        // 退回核准卡：畫面上只有這一張，寫明原因；拒絕後、之後又來正常內容，都不會多出別張
        _ = try js("window.cards = () => { const p = document.querySelector('.perm.pending'); return [document.querySelectorAll('.ask').length, document.querySelectorAll('.perm').length, p ? p.querySelector('.primary').disabled + p.querySelector('.perm-gate').textContent : ''].join(); }; ''")
        let only = "0,1,true題目無法顯示，只能拒絕"
        for (label, first, bad) in [("先送過", "live('q', 'AskUserQuestion', input);", "input"), ("沒先送", "", "input"),
                                    ("先送過、沒有題目", "live('q', 'AskUserQuestion', {});", "{}"), ("沒先送、沒有題目", "", "{}")] {
            loaded.permissions = []
            XCTAssertEqual(try js("wb.clear(); boom = true; \(first) ctl('q', 'AskUserQuestion', \(bad)); cards()"), only, label)
            XCTAssertTrue(try js("document.querySelector('.say').textContent").contains("題目無法顯示，只能拒絕"), "\(label)：播報")
            XCTAssertEqual(try js("boom = false; live('q', 'AskUserQuestion', input); cards()"), only, "\(label)：還沒拒絕就來了正常內容")
            _ = try js("document.querySelector('.perm .btns .danger').click(); ''")
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            XCTAssertEqual(loaded.permissions.map { $0["behavior"] as? String }, ["deny"], label)
            XCTAssertEqual(try js("cards()"), "0,0,", "\(label)：拒絕後")
            XCTAssertEqual(try js("live('q', 'AskUserQuestion', input); done('q'); cards()"), "0,0,", "\(label)：拒絕後又來內容和結果")
            // 沒按拒絕、對方自己有了結果：核准卡也要收掉
            XCTAssertEqual(try js("wb.clear(); boom = true; \(first) ctl('q', 'AskUserQuestion', \(bad)); boom = false; done('q'); cards()"), "0,0,", "\(label)：直接有結果")
            // 同一題重新問一次、這次畫得出來：看得到、能回答
            XCTAssertEqual(try js("wb.event({ type: 'control_request', request_id: 'again', request: { subtype: 'can_use_tool', tool_name: 'AskUserQuestion', tool_use_id: 'q', input } }); String(document.querySelectorAll('.ask.pending .opt:not(:disabled)').length)"), "3", "\(label)：重新問")
        }
        XCTAssertEqual(try js("wb.clear(); boom = true; live('q', 'AskUserQuestion', input); boom = false; live('q', 'AskUserQuestion', input); String(document.querySelectorAll('.ask .opt').length)"), "2", "還沒問之前，正常內容來了就換掉")
        XCTAssertEqual(try js("boom = true; wb.history([as('m', [tl('q', 'AskUserQuestion', input)])]); String(document.querySelectorAll('.ask').length)"), "0", "舊紀錄照舊跳過")
    }
}
