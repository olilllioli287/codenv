import AppKit
import Combine
import WebKit
import XCTest
@testable import Workbench

/// 很長的對話：舊訊息分段、離畫面遠的整段略過。看得到的行為要跟全部留著時一樣
final class Audit1222LongChatTests: XCTestCase {
    private final class Loaded: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        var done: () -> Void = {}
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { done() }
        func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage) {}
    }

    /// 真的會更新畫面的聊天頁：視窗在所有螢幕之外、全透明、不搶焦點，使用者看不到
    @MainActor
    private final class Page {
        let web: WKWebView, window: NSWindow, loaded = Loaded(), test: XCTestCase

        init(_ test: XCTestCase, before script: String = "", size: NSSize = NSSize(width: 800, height: 600)) throws {
            _ = NSApplication.shared
            self.test = test
            let config = WKWebViewConfiguration()
            config.userContentController.add(loaded, name: "wb")
            config.userContentController.addUserScript(WKUserScript(source: script, injectionTime: .atDocumentStart, forMainFrameOnly: true))
            let frame = NSRect(x: -30_000, y: -30_000, width: 800, height: 600)
            web = WKWebView(frame: NSRect(origin: .zero, size: size), configuration: config)
            window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.alphaValue = 0
            window.ignoresMouseEvents = true
            window.contentView = NSView(frame: NSRect(origin: .zero, size: frame.size))
            window.contentView?.addSubview(web)
            // 看不到的視窗系統會停掉畫面更新：叫 WebKit 不看遮擋
            let sel = NSSelectorFromString("_setWindowOcclusionDetectionEnabled:")
            guard web.responds(to: sel) else { throw XCTSkip("這個系統的 WebKit 不能在看不到的視窗更新畫面") }
            typealias Set = @convention(c) (AnyObject, Selector, Bool) -> Void
            unsafeBitCast(web.method(for: sel), to: Set.self)(web, sel, false)
            guard !NSScreen.screens.contains(where: { $0.frame.intersects(window.frame) }) else { throw XCTSkip("視窗會落在螢幕上，不測") }
            window.orderBack(nil)
            let e = test.expectation(description: "載入聊天頁")
            loaded.done = { e.fulfill() }
            web.navigationDelegate = loaded
            web.loadFileURL(ChatPane.chatFolder.appendingPathComponent("index.html"), allowingReadAccessTo: ChatPane.chatFolder)
            test.wait(for: [e], timeout: 10)
            _ = try js("""
                window.S_ = document.scrollingElement;
                window.top_ = (id) => Math.round(document.querySelector(`[data-qid="${id}"]`).getBoundingClientRect().top);
                window.nowAt = () => [...document.querySelectorAll('.log .turn')].find((t) => t.getBoundingClientRect().bottom > 5);
                window.up = (by) => { dispatchEvent(new WheelEvent('wheel', { deltaY: -10 })); S_.scrollTop -= by; };
                window.segs_ = (q = '') => document.querySelectorAll('.seg' + q).length; ''
                """)
        }
        func js(_ s: String) throws -> String {
            let e = test.expectation(description: "js")
            var out: Any?, err: Error?
            web.evaluateJavaScript(s) { out = $0; err = $1; e.fulfill() }
            test.wait(for: [e], timeout: 60)
            if let err { XCTFail("JS 失敗：\(err)") }
            return out as? String ?? ""
        }
        /// 等畫面真的更新幾次
        func frames(_ n: Int = 4) throws {
            _ = try js("window.fr = 0; (function f() { if (++fr < \(n)) requestAnimationFrame(f); })(); ''")
            let deadline = Date().addingTimeInterval(20)
            while try js("String(fr >= \(n))") != "true" {
                guard Date() < deadline else { return XCTFail("畫面沒有更新") }
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
        }
        func width(_ w: CGFloat) throws {
            web.setFrameSize(NSSize(width: w, height: 600))
            let deadline = Date().addingTimeInterval(10)
            while try js("String(innerWidth)") != "\(Int(w))", Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
            XCTAssertEqual(try js("String(innerWidth)"), "\(Int(w))")
            try frames()
        }
        func close() { window.orderOut(nil); window.close() }
    }

    private func json(_ o: Any) throws -> String { String(decoding: try JSONSerialization.data(withJSONObject: o), as: UTF8.self) }

    /// 一問一答 n 組，長短不一，有的帶工具
    private func talk(_ from: Int, _ n: Int) throws -> String {
        var out: [[String: Any]] = []
        for i in from..<(from + n) {
            out.append(["type": "user", "uuid": "u\(i)", "message": ["role": "user", "content": "第 \(i) 個問題"]])
            var c: [[String: Any]] = [["type": "text", "text": "第 \(i) 個回答。" + String(repeating: "這段文字長短不一，換行位置會隨寬度改變。", count: 1 + (i * 31) % 17)]]
            for k in 0..<(i % 4) { c.append(["type": "tool_use", "id": "t\(i)-\(k)", "name": "Bash", "input": ["command": "ls \(i)", "description": "列檔案"]]) }
            out.append(["type": "assistant", "message": ["id": "m\(i)", "role": "assistant", "content": c]])
            if i % 4 > 0 { out.append(["type": "user", "message": ["role": "user", "content": (0..<(i % 4)).map { ["type": "tool_result", "tool_use_id": "t\(i)-\($0)", "content": "a\nb"] }]]) }
        }
        return try json(out)
    }

    /// 眼前那則往下移的距離要剛好等於捲的距離
    @MainActor
    private func climb(_ page: Page, _ label: String, steps: Int, by: Int) throws {
        for step in 0..<steps {
            _ = try page.js("window.m_ = nowAt(); window.y0 = m_.getBoundingClientRect().top; up(\(by)); ''")
            try page.frames(3)
            let off = try XCTUnwrap(Double(try page.js("String(m_.getBoundingClientRect().top - y0 - \(by))")))
            XCTAssertLessThanOrEqual(abs(off), 1.5, "\(label) 第 \(step) 步：眼前的內容跳了")
        }
    }

    @MainActor
    func testFarMessagesAreSkippedWithoutMovingAnything() throws {
        let page = try Page(self)
        defer { page.close() }
        // 短的對話完全不分段
        _ = try page.js("wb.history(\(try talk(1, 20))); ''")
        XCTAssertEqual(try page.js("String(segs_())"), "0")

        _ = try page.js("wb.history(\(try talk(1000, 300))); ''")
        try page.frames()
        XCTAssertEqual(try page.js("[segs_(), document.querySelectorAll('.log > .turn').length].join()"), "28,40", "最後幾十則維持原樣")
        XCTAssertLessThanOrEqual(try XCTUnwrap(Int(try page.js("String(segs_('.on'))"))), 2, "離畫面遠的都略過")
        XCTAssertEqual(try page.js("String(S_.scrollHeight - S_.scrollTop - S_.clientHeight)"), "0", "貼在最底")
        let height = try page.js("String(S_.scrollHeight)")
        _ = try page.js("wb.setKeepAll(true); ''")
        XCTAssertEqual(try page.js("[segs_('.on'), S_.scrollHeight].join()"), "28,\(height)", "開著 VoiceOver 全部留著，高度跟略過時一樣")
        _ = try page.js("wb.setKeepAll(false); ''")
        try page.frames()
        XCTAssertLessThanOrEqual(try XCTUnwrap(Int(try page.js("String(segs_('.on'))"))), 2)

        try climb(page, "往上捲", steps: 15, by: 400)
        // 寬度變了：記住的高度全部過期，靠近時補正，眼前不能跳
        try page.width(520)
        try climb(page, "變窄後往上捲", steps: 25, by: 400)
        for (w, id) in [(700, "u1050"), (560, "m1200"), (800, "u1020")] as [(CGFloat, String)] {
            try page.width(w)
            XCTAssertEqual(try page.js("String(wb.scrollToTurn('\(id)'))"), "true")
            try page.frames(8)
            XCTAssertEqual(try page.js("String(top_('\(id)'))"), "30", "寬 \(w) 跳到 \(id) 要停在最上面")
        }

        // 記住閱讀位置再回來
        let anchor = try page.js("JSON.stringify(wb.scrollAnchor())")
        XCTAssertTrue(anchor.contains("\"qid\":\"m1019\"") || anchor.contains("\"qid\":\"u1020\""), anchor)
        _ = try page.js("wb.scrollEdge(false); ''"); try page.frames()
        _ = try page.js("wb.restoreAnchor(\(anchor)); ''"); try page.frames(8)
        XCTAssertEqual(try XCTUnwrap(Double(try page.js("String(top_('u1020'))"))), 30, accuracy: 1)

        // 往上補載：眼前不動，補進來的也分段
        _ = try page.js("up(0); wb.moreAbove(); window.m_ = nowAt(); window.y0 = m_.getBoundingClientRect().top; window.n0 = segs_(); window.t0 = document.querySelectorAll('.log .turn').length; wb.historyPrepend(\(try talk(900, 60)), true); ''")
        try page.frames()
        XCTAssertLessThanOrEqual(abs(try XCTUnwrap(Double(try page.js("String(m_.getBoundingClientRect().top - y0)")))), 1.5, "補載時眼前的內容跳了")
        XCTAssertEqual(try page.js("String(segs_() - n0 === Math.ceil((document.querySelectorAll('.log .turn').length - t0) / 20))"), "true", "補進來的都要包")
        XCTAssertEqual(try page.js("document.querySelector('.log').firstElementChild.className"), "notice more-top", "載入更早的提示留在最上面")
        try climb(page, "補載後往上捲", steps: 10, by: 400)
        let order = "[...document.querySelectorAll('.log .turn.user')].map((t) => t.dataset.qid).join()"
        XCTAssertEqual(try page.js(order), (900..<960).map { "u\($0)" }.joined(separator: ",") + "," + (1000..<1300).map { "u\($0)" }.joined(separator: ","), "順序不能亂、一則都不能少")
    }

    @MainActor
    func testSkippedMessagesCanBeSelectedFoundAndUpdated() throws {
        let page = try Page(self)
        defer { page.close() }
        _ = try page.js("wb.history(\(try talk(1000, 300))); ''")
        try page.frames()
        let letters = "getSelection().toString().replace(/\\s+/g, '')"
        // 選取：略過的字也要選得到、複製得到
        for (label, select) in [("全選", "getSelection().selectAllChildren(document.querySelector('.log'))"),
                                ("跨多則", "{ const q = (id) => document.querySelector(`[data-qid=\"${id}\"]`); getSelection().setBaseAndExtent(q('u1010'), 0, q('u1200'), 1); }")] {
            _ = try page.js("\(select); ''"); try page.frames()
            let skipped = try page.js(letters)
            _ = try page.js("wb.setKeepAll(true); ''"); try page.frames()
            XCTAssertEqual(skipped, try page.js(letters), "\(label)：跟全部留著時一樣")
            XCTAssertTrue(skipped.contains("第1100個回答") && skipped.contains("第1011個問題"), label)
            _ = try page.js("wb.setKeepAll(false); getSelection().removeAllRanges(); ''"); try page.frames()
        }
        XCTAssertLessThanOrEqual(try XCTUnwrap(Int(try page.js("String(segs_('.on'))"))), 2, "取消選取就恢復略過")
        XCTAssertEqual(try page.js("String(window.find('第 1033 個回答'))"), "true", "找得到略過的字")
        _ = try page.js("getSelection().removeAllRanges(); ''")

        // 略過的那段裡，工具卡收到新結果、步驟組展開：眼前不動；捲過去時高度是對的
        _ = try page.js("up(3000); ''"); try page.frames()
        XCTAssertEqual(try page.js("String(document.querySelector('[data-qid=\"m1003\"]').closest('.seg').classList.contains('on'))"), "false", "對照：要動的那段現在是略過的")
        _ = try page.js("window.m_ = nowAt(); window.y0 = m_.getBoundingClientRect().top; document.querySelector('[data-qid=\"m1003\"] .grp-h').click(); ''")
        XCTAssertEqual(try page.js("String(document.querySelector('[data-qid=\"m1003\"] .grp').classList.contains('collapsed'))"), "false", "真的展開了")
        try page.frames()
        XCTAssertEqual(try page.js("String(Math.round(m_.getBoundingClientRect().top - y0))"), "0")
        _ = try page.js("wb.scrollToTurn('u1006'); ''"); try page.frames(8)
        XCTAssertEqual(try page.js("String(top_('u1006'))"), "30")
        try climb(page, "經過更新過的那段", steps: 4, by: 300)
    }

    /// 略過的段裡，工具卡很晚才收到結果：狀態要更新、眼前不動，捲過去時高度是對的
    @MainActor
    func testLateToolResultInsideSkippedPart() throws {
        let page = try Page(self)
        defer { page.close() }
        let card = "[...document.querySelectorAll('[data-qid=\"late\"] .tool')].pop()"
        _ = try page.js("""
            wb.history([...\(try talk(1, 5)), { type: 'user', uuid: 'ask', message: { role: 'user', content: '改檔' } },
              { type: 'assistant', message: { id: 'late', role: 'assistant', content: [{ type: 'tool_use', id: 'slow', name: 'TodoWrite', input: { todos: [] } }] } }, ...\(try talk(1000, 200))]); ''
            """)
        try page.frames()
        XCTAssertEqual(try page.js("\(card).closest('.seg').classList.contains('on') + ''"), "false", "對照：那段現在是略過的")
        _ = try page.js("up(3000); ''"); try page.frames()
        let old = try page.js("\(card).className")
        _ = try page.js("""
            window.m_ = nowAt(); window.y0 = m_.getBoundingClientRect().top;
            wb.event({ type: 'assistant', message: { id: 'late', role: 'assistant', content: [{ type: 'tool_use', id: 'slow', name: 'TodoWrite', input: { todos: Array.from({ length: 40 }, (_, i) => ({ content: '第 ' + i + ' 項', status: 'pending', activeForm: 'x' })) } }] } });
            wb.event({ type: 'user', message: { role: 'user', content: [{ type: 'tool_result', tool_use_id: 'slow', content: '好了' }] } }); ''
            """)
        try page.frames()
        XCTAssertNotEqual(try page.js("\(card).className"), old, "卡片狀態要更新")
        XCTAssertEqual(try page.js("\(card).closest('.seg').classList.contains('on') + ' ' + Math.round(m_.getBoundingClientRect().top - y0)"), "false 0", "還是略過、眼前不動")
        _ = try page.js("wb.scrollToTurn('ask'); ''"); try page.frames(8)
        XCTAssertEqual(try page.js("String(top_('ask'))"), "30")
        XCTAssertGreaterThan(try XCTUnwrap(Double(try page.js("String(\(card).getBoundingClientRect().height)"))), 400, "四十項真的畫出來了")
        try climb(page, "經過變高的那段", steps: 2, by: 100)
    }

    /// 前段有焦點或選取時先跳過不包，放開後要補包；等的時候每多一個字不能重算一次
    @MainActor
    func testPartsInUseArePackedOnceReleased() throws {
        let page = try Page(self, before: "window.scans = 0; { const m = Element.prototype.matches; Element.prototype.matches = function (q) { if (q === '.more-top') scans++; return m.call(this, q); }; }")
        defer { page.close() }
        func say(_ from: Int, _ n: Int) throws {
            for i in from..<(from + n) { _ = try page.js("wb.event({ type: 'assistant', message: { id: 'n\(i)', role: 'assistant', content: [{ type: 'text', text: '新的 \(i)' }] } }); wb.event({ type: 'result', subtype: 'success' }); ''") }
        }
        let bare = "[...document.querySelector('.log').children].filter((n) => !n.matches('.seg') && !n.matches('.notice')).length"
        /// 逐字輸出 30 次，看它掃了幾次整串訊息
        func typing(_ id: String) throws -> String {
            _ = try page.js("window.ev = (e) => wb.event({ type: 'stream_event', event: e }); ev({ type: 'message_start', message: { id: '\(id)', role: 'assistant' } }); ev({ type: 'content_block_start', index: 0, content_block: { type: 'text', text: '' } }); ev({ type: 'content_block_delta', index: 0, delta: { type: 'text_delta', text: '開頭' } }); ''")
            let n = try page.js("scans = 0; for (let i = 0; i < 30; i++) ev({ type: 'content_block_delta', index: 0, delta: { type: 'text_delta', text: '字' } }); String(scans)")
            _ = try page.js("ev({ type: 'content_block_stop', index: 0 }); ev({ type: 'message_stop' }); wb.event({ type: 'result', subtype: 'success' }); ''")
            return n
        }
        for (i, (hold, release)) in [("document.querySelector('.log .turn-copy').focus()", "document.activeElement.blur()"),
                                     ("getSelection().selectAllChildren(document.querySelector('.log .turn'))", "getSelection().removeAllRanges()")].enumerated() {
            _ = try page.js("wb.history(\(try talk(1, 10))); \(hold); ''"); try page.frames()
            try say(i * 1000, 60); try page.frames()
            XCTAssertEqual(try page.js("[document.querySelector('.log').firstElementChild.className, segs_() > 0].join()"), "turn user,true", "\(hold)：前段留著，後面的照包")
            XCTAssertEqual(try typing("w\(i)"), "0", "\(hold)：逐字輸出時不能每個字都重算")
            _ = try page.js("\(release); ''"); RunLoop.main.run(until: Date().addingTimeInterval(0.2)); try page.frames()
            XCTAssertEqual(try page.js("document.querySelector('.log').firstElementChild.classList.contains('seg') + ''"), "true", "\(release)：放開後要補包")
            XCTAssertLessThan(try XCTUnwrap(Int(try page.js("String(\(bare))"))), 50)
            XCTAssertEqual(try page.js("[...document.querySelectorAll('.log .turn.user')].map((t) => t.dataset.qid).join()"), (1...10).map { "u\($0)" }.joined(separator: ","), "順序不能亂")
        }
        // 最上面有「載入更早」的提示、剛好差一則就滿一段
        _ = try page.js("wb.history(\(try talk(1, 5))); wb.moreAbove(); ''")
        while try XCTUnwrap(Int(try page.js("String(\(bare))"))) < 48 { try say(5000 + Int.random(in: 0..<1_000_000), 1) }
        XCTAssertEqual(try typing("edge"), "0", "差一則就滿一段時也不能空轉")
        XCTAssertEqual(try page.js("String(segs_())"), "0")
    }

    /// 在背景建的網頁一開始沒有尺寸：等有尺寸再量，不能記住假的高度
    @MainActor
    func testHeightsWaitUntilThePageHasSize() throws {
        let page = try Page(self, size: .zero)
        defer { page.close() }
        XCTAssertEqual(try page.js("String(innerWidth)"), "0")
        _ = try page.js("wb.history(\(try talk(1000, 200))); ''")
        page.web.setFrameSize(NSSize(width: 800, height: 600))
        try page.width(800); try page.frames(6)
        XCTAssertLessThanOrEqual(try XCTUnwrap(Int(try page.js("String(segs_('.on'))"))), 2, "有尺寸後照樣略過")
        let height = try page.js("String(S_.scrollHeight)")
        _ = try page.js("wb.setKeepAll(true); ''")
        XCTAssertEqual(try page.js("String(S_.scrollHeight)"), height, "記住的高度要是真的")
    }

    /// 還沒有尺寸時關掉 VoiceOver、動到選取：也不能當場量，不然記住的是假的高度
    @MainActor
    func testTurningVoiceOverOffBeforeThePageHasSize() throws {
        for act in ["wb.setKeepAll(false)", "wb.setKeepAll(false); getSelection().selectAllChildren(document.querySelector('.log')); getSelection().removeAllRanges()"] {
            let page = try Page(self, size: .zero)
            defer { page.close() }
            _ = try page.js("wb.setKeepAll(true); wb.history(\(try talk(1000, 200))); \(act); ''")
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            XCTAssertEqual(try page.js("String(segs_() - segs_('.on'))"), "0", "還沒量過的先都留著")
            page.web.setFrameSize(NSSize(width: 800, height: 600))
            try page.width(800); try page.frames(6)
            XCTAssertLessThanOrEqual(try XCTUnwrap(Int(try page.js("String(segs_('.on'))"))), 2, "有尺寸後照樣略過")
            let height = try page.js("String(S_.scrollHeight)")
            _ = try page.js("wb.setKeepAll(true); ''")
            XCTAssertEqual(try page.js("String(S_.scrollHeight)"), height, "記住的高度要是真的")
        }
    }

    /// 全選、開關 VoiceOver 一次動到所有段：先一起量、再一起改。讀寫交錯的話每段都要整頁重新排版
    @MainActor
    func testChangingEverythingMeasuresInOneGo() throws {
        let page = try Page(self, before: """
            window.turns_ = 0; let last = '';
            const seen = (k) => { if (k !== last) { turns_++; last = k; } };
            for (const k of ['add', 'remove']) { const f = DOMTokenList.prototype[k]; DOMTokenList.prototype[k] = function (...a) { if (a.includes('on')) seen('w'); return f.apply(this, a); }; }
            const rect = Element.prototype.getBoundingClientRect; Element.prototype.getBoundingClientRect = function () { seen('r'); return rect.call(this); };
            """)
        defer { page.close() }
        _ = try page.js("wb.history(\(try talk(1000, 400))); ''"); try page.frames()
        XCTAssertGreaterThan(try XCTUnwrap(Int(try page.js("String(segs_())"))), 30)
        for (label, act) in [("全選", "getSelection().selectAllChildren(document.querySelector('.log'))"), ("取消", "getSelection().removeAllRanges()"), ("開 VoiceOver", "wb.setKeepAll(true)"), ("關 VoiceOver", "wb.setKeepAll(false)")] {
            _ = try page.js("turns_ = 0; \(act); ''")
            RunLoop.main.run(until: Date().addingTimeInterval(0.2)); try page.frames()
            XCTAssertLessThanOrEqual(try XCTUnwrap(Int(try page.js("String(turns_)"))), 12, "\(label)：量和改交錯了太多次")
        }
    }

    /// 系統不會自己補捲動位置的舊版 macOS：段落跨過畫面頂端時只補上面的部分。查閱讀位置不能改到畫面
    @MainActor
    func testScrollPositionWithoutSystemAnchoring() throws {
        let page = try Page(self, before: "{ const s = CSS.supports; CSS.supports = function (...a) { return a[0] === 'overflow-anchor' ? false : s.apply(CSS, a); }; addEventListener('DOMContentLoaded', () => { document.head.appendChild(document.createElement('style')).textContent = '* { overflow-anchor: none !important; }'; }); }")
        defer { page.close() }
        _ = try page.js("wb.history(\(try talk(1000, 300))); ''"); try page.frames()
        for (w, by) in [(520, 9000), (700, 7300), (560, 5100)] as [(CGFloat, Int)] {
            _ = try page.js("wb.scrollEdge(false); ''"); RunLoop.main.run(until: Date().addingTimeInterval(1))
            try page.width(w)
            for step in 0..<3 {
                // 一口氣跳到沒還原的段中間：停下來之後眼前的內容不能自己再動
                _ = try page.js("up(\(by)); ''"); try page.frames(2)
                _ = try page.js("window.m_ = nowAt(); window.y0 = m_.getBoundingClientRect().top; ''")
                RunLoop.main.run(until: Date().addingTimeInterval(0.1)); try page.frames(4)
                XCTAssertEqual(try page.js("String(Math.round(m_.getBoundingClientRect().top - y0))"), "0", "寬 \(w) 第 \(step) 步：停下來後又動了")
            }
            try climb(page, "寬 \(w) 往上捲", steps: 8, by: 400)
        }
        let quiet = try page.js("""
            { S_.scrollTop = 4000; const before = [S_.scrollTop, S_.scrollHeight, segs_('.on')].join(); wb.scrollAnchor(); window.q_ = before + ' ' + [S_.scrollTop, S_.scrollHeight, segs_('.on')].join(); } q_
            """).split(separator: " ")
        XCTAssertEqual(quiet.first, quiet.last, "查閱讀位置不能改到畫面")
    }

    @MainActor
    func testThemeAppendAndQuoteJumpInLongChat() throws {
        let page = try Page(self)
        defer { page.close() }
        _ = try page.js("wb.history(\(try talk(1000, 200))); ''"); try page.frames()
        // 載完才換字級：記住的高度都過期，往上捲和跳過去都不能歪
        let height = try XCTUnwrap(Double(try page.js("String(S_.scrollHeight)")))
        _ = try page.js("wb.setTheme({ dark: true, bodyFont: 'Helvetica', bodySize: 22 }); ''"); try page.frames()
        try climb(page, "換字級後往上捲", steps: 15, by: 400)
        _ = try page.js("wb.scrollToTurn('u1030'); ''"); try page.frames(8)
        XCTAssertEqual(try page.js("String(top_('u1030'))"), "30")
        _ = try page.js("wb.setKeepAll(true); ''")
        XCTAssertGreaterThan(try XCTUnwrap(Double(try page.js("String(S_.scrollHeight)"))), height * 1.2, "對照：字級真的變大了")
        _ = try page.js("wb.setKeepAll(false); wb.scrollEdge(false); ''"); RunLoop.main.run(until: Date().addingTimeInterval(1)); try page.frames()
        // 別處進行的對話：接在後面的也要分段
        let before = try XCTUnwrap(Int(try page.js("String(segs_())")))
        _ = try page.js("wb.historyAppend(\(try talk(2000, 40))); ''"); try page.frames()
        XCTAssertEqual(try page.js("String(segs_())"), "\(before + 4)")
        XCTAssertEqual(try page.js("String(Math.round(S_.scrollHeight - S_.scrollTop - S_.clientHeight))"), "0")
        // 點引用跳到舊訊息：停在畫面中間
        _ = try page.js("wb.localUser({ text: '引用你', uuid: 'quote', quotes: [{ qid: 'u1012', role: 'user', text: '第 1012 個問題' }] }); document.querySelector('.quote-label').click(); ''")
        try page.frames(8)
        XCTAssertEqual(try XCTUnwrap(Double(try page.js("{ const b = document.querySelector('[data-qid=\"u1012\"]').getBoundingClientRect(); window.mid_ = (b.top + b.bottom) / 2; } String(mid_)"))), 300, accuracy: 3)
    }

    /// 前面整段都是空的：往上補載時，隔著它的子代理組照樣要併成一組
    @MainActor
    func testAgentGroupsMergeAcrossAnEmptyPart() throws {
        let page = try Page(self)
        defer { page.close() }
        func sub(_ pid: String) -> String { "{ type: 'assistant', parent_tool_use_id: '\(pid)', message: { id: 'm\(pid)', role: 'assistant', content: [{ type: 'text', text: '子代理 \(pid)' }] } }" }
        _ = try page.js("""
            wb.history([...Array.from({ length: 20 }, (_, i) => ({ type: 'user', uuid: 'e' + i, message: { role: 'user', content: '問' + i } })), \(sub("newer")), ...\(try talk(1, 40))]);
            for (const t of document.querySelector('.seg').children) { t.className = 'turn assistant'; t.replaceChildren(); }
            wb.historyPrepend([\(sub("older"))], false); ''
            """)
        XCTAssertEqual(try page.js("[...document.querySelectorAll('.log .agents')].map((g) => g.querySelectorAll(':scope > .tool').length).join()"), "2")
    }

    /// App 這邊的接線：主題和 VoiceOver 要在畫舊紀錄之前送，之後開關也要通知
    @MainActor
    func testStylesAndVoiceOverReachThePageBeforeHistory() throws {
        _ = NSApplication.shared
        let real = ChatPane.voiceOverChanges
        defer { ChatPane.voiceOverChanges = real }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("long-chat-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        for start in [true, false] {
            let voiceOver = CurrentValueSubject<Bool, Never>(start)
            ChatPane.voiceOverChanges = { voiceOver.eraseToAnyPublisher() }
            let font = NSFont.monospacedSystemFont(ofSize: 14, weight: .regular)
            let pane = ChatPane(session: ChatSession(claudeSession: UUID(), directory: dir.path),
                                theme: Theme(font: font, boldFont: font, lineSpacing: 1, light: Theme.defaultLight, dark: Theme.defaultDark))
            var early: [String] = [], late: [String] = []
            pane.loadWebPageForTest = { _, _, _ in }
            pane.reloadWebViewForTest = { _ in }
            pane.persistOwnActivityHandler = { _, _ in }
            pane.jsEvaluatorForTest = { [unowned pane] in if pane.readyCountForTest == 0 { early.append($0) } else { late.append($0) } }
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            pane.ensureWeb(); pane.handleWebReady(docId: "doc")
            XCTAssertTrue(early.contains { $0.hasPrefix("wb.setTheme(") }, "主題要在畫舊紀錄之前")
            XCTAssertFalse(late.contains { $0.hasPrefix("wb.setTheme(") }, "不用再送一次")
            XCTAssertEqual(early.filter { $0.contains("setKeepAll") }, start ? ["wb.setKeepAll(true)"] : [])
            voiceOver.send(!start)
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            XCTAssertEqual(late.filter { $0.contains("setKeepAll") }, ["wb.setKeepAll(\(!start))"], "開關時要通知")
        }
    }

    /// 有寬度、沒有高度時載入（例如被上面的面板擠掉），之後只有高度回來：照樣要開始略過。量完之後改高度不能再重量
    @MainActor
    func testHeightComingBackStartsSkipping() throws {
        let page = try Page(self, size: NSSize(width: 800, height: 0))
        defer { page.close() }
        _ = try page.js("wb.history(\(try talk(1000, 200))); ''"); try page.frames()
        XCTAssertEqual(try page.js("[innerHeight, document.querySelector('.log').clientWidth > 0, segs_() > 10, segs_(':not(.on)')].join()"), "0,true,true,0", "對照：有寬沒高，還沒開始略過")
        try page.width(800); try page.frames(6)
        XCTAssertEqual(try page.js("String(innerHeight)"), "600")
        XCTAssertLessThanOrEqual(try XCTUnwrap(Int(try page.js("String(segs_('.on'))"))), 2, "高度回來就要略過")
        XCTAssertEqual(try page.js("String(Math.round(S_.scrollHeight - S_.scrollTop - S_.clientHeight))"), "0", "還是貼在最底")
        let height = try page.js("String(S_.scrollHeight)")
        _ = try page.js("wb.setKeepAll(true); ''")
        XCTAssertEqual(try page.js("String(S_.scrollHeight)"), height, "記住的高度是真的")
        _ = try page.js("wb.setKeepAll(false); ''"); try page.frames()
        XCTAssertEqual(try page.js("""
            { let n = 0; const f = Element.prototype.getBoundingClientRect; Element.prototype.getBoundingClientRect = function () { if (this.matches('.seg')) n++; return f.call(this); };
              dispatchEvent(new Event('resize')); Element.prototype.getBoundingClientRect = f; window.n_ = n; } String(n_)
            """), "0", "都量過了，改大小時不用再量")
    }

    /// 按著滑鼠時放開焦點或選取，漏包的要在放開滑鼠後補；沒有漏的不能多做，拖選的內容不能掉
    @MainActor
    func testReleasingTheMousePacksWhatWasMissed() throws {
        let page = try Page(self, before: "window.scans = 0; { const m = Element.prototype.matches; Element.prototype.matches = function (q) { if (q === '.more-top') scans++; return m.call(this, q); }; }")
        defer { page.close() }
        func mouse(_ type: String, _ buttons: Int) throws { _ = try page.js("document.body.dispatchEvent(new MouseEvent('\(type)', { bubbles: true, buttons: \(buttons) })); ''") }
        func rest() throws { RunLoop.main.run(until: Date().addingTimeInterval(0.1)); try page.frames(3) }
        let packed = "document.querySelector('.log').firstElementChild.classList.contains('seg') + ''"
        func fill() throws {
            _ = try page.js("for (let i = 0; i < 60; i++) { wb.event({ type: 'assistant', message: { id: 'n' + Math.random(), role: 'assistant', content: [{ type: 'text', text: '新的' }] } }); wb.event({ type: 'result', subtype: 'success' }); } ''")
            try rest()
        }
        for (hold, letGo) in [("document.querySelector('.log .turn-copy').focus()", "document.activeElement.blur()"),
                              ("getSelection().selectAllChildren(document.querySelector('.log .turn'))", "getSelection().removeAllRanges()")] {
            for up in ["mouseup", "mousemove"] {
                _ = try page.js("wb.history(\(try talk(1, 10))); \(hold); ''"); try fill()
                XCTAssertEqual(try page.js(packed), "false", "對照：\(hold) 時前段沒包")
                try mouse("mousedown", 1)
                _ = try page.js("\(letGo); ''"); try rest()
                XCTAssertEqual(try page.js(packed), "false", "還按著：不搬動")
                try mouse(up, 0); try rest()
                XCTAssertEqual(try page.js(packed), "true", "\(letGo)、\(up)：放開後要補包")
                XCTAssertEqual(try page.js("String(Math.round(S_.scrollHeight - S_.scrollTop - S_.clientHeight))"), "0", "捲動位置不變")
            }
        }
        // 沒有漏包的：點一下不能重算
        _ = try page.js("scans = 0; ''"); try mouse("mousedown", 1); try mouse("mouseup", 0); try rest()
        XCTAssertEqual(try page.js("String(scans)"), "0", "沒漏的不用重算")
        // 按著拖選、同時有新訊息：放開後選取還在，選到的那段不搬
        _ = try page.js("wb.history(\(try talk(1, 10))); ''"); try page.frames()
        try mouse("mousedown", 1)
        _ = try page.js("getSelection().selectAllChildren(document.querySelector('.log .turn .bubble-t')); ''"); try fill()
        XCTAssertEqual(try page.js("String(segs_())"), "0", "按著：都不搬")
        try mouse("mouseup", 0); try rest()
        XCTAssertEqual(try page.js("[getSelection().toString().trim(), segs_() > 0, \(packed)].join()"), "第 1 個問題,true,false", "放開後補包其他的，選取還在")
    }

    /// 真的 ChatPane、真的網頁、真的紀錄檔：紀錄還在載入時開關 VoiceOver（或一開始的狀態晚到），載完網頁要跟上
    @MainActor
    func testVoiceOverChangingWhileHistoryLoads() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let real = ChatPane.voiceOverChanges
        defer { ChatPane.voiceOverChanges = real }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("long-chat-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        for (label, first, then) in [("開→關", true, false), ("關→開", false, true), ("一開始就開著、晚到", nil, true)] as [(String, Bool?, Bool)] {
            let changes = PassthroughSubject<Bool, Never>()
            ChatPane.voiceOverChanges = { first.map { changes.prepend($0).eraseToAnyPublisher() } ?? changes.eraseToAnyPublisher() }
            let session = ChatSession(claudeSession: UUID(), directory: dir.path)
            session.codexModel = "gpt-6.3-astra"
            let url = try XCTUnwrap(session.transcriptURL)
            guard url.path.hasPrefix(NSTemporaryDirectory()) || url.path.contains("workbench-tests-") else { return XCTFail("紀錄只能寫在暫存資料夾：\(url.path)") }
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: url) }
            let lines = try (0..<300).map { i in try json(["type": i % 2 == 0 ? "user" : "assistant", "uuid": UUID().uuidString, "timestamp": "2026-12-20T01:00:00.000Z",
                                                          "message": ["id": "m\(i)", "role": i % 2 == 0 ? "user" : "assistant", "content": [["type": "text", "text": "第 \(i) 則"]]]]) }
            try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url)

            let font = NSFont.monospacedSystemFont(ofSize: 14, weight: .regular)
            let pane = ChatPane(session: session, theme: Theme(font: font, boldFont: font, lineSpacing: 1, light: Theme.defaultLight, dark: Theme.defaultDark))
            pane.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
            pane.bangSaveHandler = { _, _ in }
            pane.persistOwnActivityHandler = { _, _ in }
            // 這個在 handleWebReady 裡、開始讀紀錄之前叫到：之後才送到的就是「載入中」
            pane.bangLoadHandler = { _ in changes.send(then); return [] }
            var arrivedBeforeReady: Bool?
            let probe = changes.receive(on: RunLoop.main).sink { [unowned pane] _ in arrivedBeforeReady = !pane.webReadyForTest }
            defer { probe.cancel() }
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            pane.ensureWeb(); pane.layoutSubtreeIfNeeded()
            let end = Date().addingTimeInterval(15)
            while !pane.webReadyForTest, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
            XCTAssertTrue(pane.webReadyForTest, "\(label)：聊天網頁沒有 ready")
            XCTAssertEqual(arrivedBeforeReady, true, "\(label)：對照，真的是在載入中變的")
            let e = expectation(description: "讀網頁")
            var state: [Int] = []
            try XCTUnwrap(pane.webForTest).evaluateJavaScript("[document.querySelectorAll('.seg').length, document.querySelectorAll('.seg:not(.on)').length]") { r, _ in state = r as? [Int] ?? []; e.fulfill() }
            wait(for: [e], timeout: 10)
            XCTAssertEqual(state.count, 2)
            XCTAssertGreaterThan(state.first ?? 0, 5, "\(label)：對照，紀錄真的載入、分段了")
            if then { XCTAssertEqual(state.last, 0, "\(label)：開著就全部留著") } else { XCTAssertGreaterThan(state.last ?? 0, 0, "\(label)：關掉就要略過") }
        }
    }

    @MainActor
    func testNewMessagesArePackedOnlyWhileFollowing() throws {
        let page = try Page(self)
        defer { page.close() }
        func say(_ from: Int, _ n: Int) throws {
            for i in from..<(from + n) { _ = try page.js("wb.event({ type: 'assistant', message: { id: 'n\(i)', role: 'assistant', content: [{ type: 'text', text: '新的 \(i)' }] } }); wb.event({ type: 'result', subtype: 'success' }); ''") }
        }
        _ = try page.js("wb.history(\(try talk(1, 10))); ''")
        try say(0, 60); try page.frames()
        let packed = try XCTUnwrap(Int(try page.js("String(segs_())")))
        XCTAssertGreaterThan(packed, 0)
        XCTAssertLessThan(try XCTUnwrap(Int(try page.js("String([...document.querySelector('.log').children].filter((n) => !n.matches('.seg')).length)"))), 50)
        XCTAssertEqual(try page.js("String(S_.scrollHeight - S_.scrollTop - S_.clientHeight)"), "0", "包的時候也貼在最底")
        // 往上捲在看：不搬動，眼前不動
        _ = try page.js("up(300); ''"); try page.frames()
        _ = try page.js("window.m_ = nowAt(); window.y0 = m_.getBoundingClientRect().top; ''")
        try say(60, 40); try page.frames()
        XCTAssertEqual(try page.js("[segs_(), Math.round(m_.getBoundingClientRect().top - y0)].join()"), "\(packed),0")
        _ = try page.js("wb.scrollEdge(false); ''")
        RunLoop.main.run(until: Date().addingTimeInterval(1))
        try say(100, 1); try page.frames()
        XCTAssertGreaterThan(try XCTUnwrap(Int(try page.js("String(segs_())"))), packed, "回到底就補包")
        XCTAssertEqual(try page.js("[...document.querySelectorAll('.log .turn.assistant')].slice(-101).every((t, i) => t.textContent.includes('新的 ' + i)) + ''"), "true", "順序不能亂")
        // 換聊天室：上一間的段不能留著
        _ = try page.js("wb.clear(); wb.history(\(try talk(1, 5))); ''")
        XCTAssertEqual(try page.js("String(segs_())"), "0")
    }

    /// 往上補載的舊頁是照筆數硬切的，常切在回覆中間：不管切在哪，畫出來都要跟一次載入完全相同
    @MainActor
    func testOlderPagesLookExactlyLikeLoadingEverythingAtOnce() throws {
        let page = try Page(self)
        defer { page.close() }
        func ask(_ id: String, _ text: String) -> [String: Any] { ["type": "user", "uuid": id, "message": ["role": "user", "content": text]] }
        func say(_ id: String, _ blocks: [[String: Any]], parent: String? = nil) -> [String: Any] {
            var o: [String: Any] = ["type": "assistant", "replyTimeLabel": "時間 \(id)", "message": ["id": id, "role": "assistant", "content": blocks]]
            if let parent { o["parent_tool_use_id"] = parent }
            return o
        }
        func text(_ t: String) -> [String: Any] { ["type": "text", "text": t] }
        func tool(_ id: String, _ name: String = "Bash", _ input: [String: Any] = ["command": "ls", "description": "列檔案"]) -> [String: Any] { ["type": "tool_use", "id": id, "name": name, "input": input] }
        func result(_ id: String, error: Bool = false, parent: String? = nil) -> [String: Any] {
            var o: [String: Any] = ["type": "user", "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": id, "content": "結果 \(id)", "is_error": error] as [String: Any]]]]
            if let parent { o["parent_tool_use_id"] = parent }
            return o
        }
        let thought: [String: Any] = ["type": "thinking", "thinking": "想一下"]
        let records: [[String: Any]] = [
            ask("q1", "第一題"), say("a1", [text("先看看")]), say("a1", [tool("t1")]), result("t1"), say("a2", [tool("t2", "Read", ["file_path": "/tmp/a"])]), result("t2", error: true), say("a3", [tool("t3")]), result("t3"),
            say("a4", [thought]), say("a4", [text("中間說明")]), say("a5", [tool("t4")]), say("a5", [tool("t5")]), result("t5"), result("t4"), say("a6", [text("第一題答完")]),
            ask("q2", "第二題"), say("b1", [tool("t6")]), result("t6"),
            ask("q3", "第三題"), say("c1", [tool("g1", "Agent", ["description": "查資料", "prompt": "查"])]), say("c1", [tool("g2", "Agent", ["description": "跑測試", "prompt": "跑"])]),
            say("s1", [tool("st1")], parent: "g1"), result("st1", parent: "g1"), say("s2", [text("子代理回報")], parent: "g1"), say("s3", [tool("st2")], parent: "g2"), result("st2", parent: "g2"), result("g1"), result("g2"),
            say("c2", [tool("td", "TodoWrite", ["todos": [["content": "做", "status": "pending", "activeForm": "做"]]])]), result("td"), say("c3", [tool("t7")]), result("t7"), say("c4", [tool("t8")]), result("t8"), say("c5", [text("第三題答完")]),
            ["type": "wbDivider", "text": "換成別的模型"], say("d1", [text("沒有人問，自己接著說")]), say("d2", [tool("t9")]), result("t9"), say("d3", [tool("t10")]), result("t10"),
            ask("q4", "第四題"), say("e1", [text("開始")]), say("o1", [tool("ot1")], parent: "gone1"), say("o2", [tool("ot2")], parent: "gone2"), say("e2", [tool("t11")]), result("t11"),
            say("o3", [tool("ot3")], parent: "gone3"), say("e3", [tool("t12")]), result("t12"), say("e4", [text("講一句")]), say("o4", [tool("ot4")], parent: "gone4"), say("e5", [text("第四題答完")]),
            ask("q5", "第五題"), say("o5", [tool("ot5")], parent: "gone5"), say("f1", [text("第五題答完")]),
            // 補的子代理卡在回覆最後面：後面分別接使用者、分隔線、! 指令、摘要、再一則使用者；其中一則前面是工具；伺服器工具的結果在同一則裡
            ask("q6", "第六題"), say("h1", [text("看一下"), tool("t13")]), result("t13"), say("o6", [tool("ot6")], parent: "gone6"), say("o7", [tool("ot7")], parent: "gone7"),
            ask("q7", "第七題"), say("i1", [text("交給它們")]), say("o8", [tool("ot8")], parent: "gone8"), say("o9", [tool("ot9")], parent: "gone9"), ["type": "wbDivider", "text": "又換模型"],
            say("j1", [["type": "server_tool_use", "id": "srv", "name": "web_search", "input": ["query": "天氣"]]]), say("j1", [["type": "web_search_tool_result", "tool_use_id": "srv", "content": "晴天"]]), say("j2", [text("查到了")]), say("oa", [tool("ota")], parent: "gonea"),
            ["type": "wbBang", "rec": ["id": "bang", "cmd": "ls", "status": "done", "code": 0, "segs": [["t": "a"]]] as [String: Any]], say("k1", [text("接著說")]), say("ob", [tool("otb")], parent: "goneb"), ["type": "user", "isCompactSummary": true, "message": ["role": "user", "content": "摘要"]],
            ask("q8", "第八題"), say("n1", [tool("t14")]), result("t14"), say("oe", [tool("ote")], parent: "gonee"), say("n2", [tool("t15")]), result("t15"), say("of", [tool("otf")], parent: "gonef"), say("n3", [tool("t16")]), result("t16"),
            say("l1", [text("最後一則")]), say("oc", [tool("otc")], parent: "gonec"), say("od", [tool("otd")], parent: "goned"),
            ask("q9", "第九題"),      // 補的卡在對話最尾端時刻意不同：留在外面，見 Audit1222SubagentCollapseTests 的「重新載入與往上補載」
        ]
        // 比整段 HTML：分段的外殼拿掉，時間軸編號、暫時的樣式不比
        _ = try page.js("""
            window.shape = () => { const log = document.querySelector('.log').cloneNode(true);
              for (const g of log.querySelectorAll('.seg')) g.replaceWith(...g.childNodes);
              for (const n of log.querySelectorAll('.more-top')) n.remove();
              for (const n of log.querySelectorAll('*')) { n.removeAttribute('data-tlid'); n.removeAttribute('style'); if (n.classList.length > 1) n.setAttribute('class', [...n.classList].sort().join(' ')); }
              return log.innerHTML.replace(/></g, '>\\n<').replace(/ class=""/g, ''); };
            window.recs = \(try json(records)); ''
            """)
        let whole = try page.js("wb.history(recs); shape()")
        XCTAssertEqual(try page.js("[document.querySelectorAll('.log .turn.assistant').length, document.querySelectorAll('.log .agents').length].join()"), "11,10", "對照：回覆數、補的子代理卡組數")
        XCTAssertGreaterThan(try XCTUnwrap(Int(try page.js("String(document.querySelectorAll('.grp.multi').length)"))), 3, "對照：有合併的步驟組")
        var wrong: [String] = []
        func check(_ label: String, _ load: String) throws {
            let got = try page.js("\(load); shape()")
            guard got != whole else { return }
            let a = whole.components(separatedBy: "\n"), b = got.components(separatedBy: "\n")
            let i = zip(a, b).enumerated().first { $0.element.0 != $0.element.1 }?.offset ?? min(a.count, b.count)
            wrong.append("\(label)：\(a.count)／\(b.count) 行，第 \(i) 行\n   一次載入 \(a.dropFirst(i).first ?? "（沒有了）")\n   分頁 \(b.dropFirst(i).first ?? "（沒有了）")")
        }
        for cut in 1..<records.count { try check("切在 \(cut)", "wb.history(recs.slice(\(cut))); wb.historyPrepend(recs.slice(0, \(cut)), false)") }
        for size in [1, 2, 3, 7] {
            try check("每頁 \(size) 筆", "{ let end = recs.length - \(size); wb.history(recs.slice(end)); while (end > 0) { const from = Math.max(0, end - \(size)); wb.historyPrepend(recs.slice(from, end), from > 0); end = from; } }")
        }
        XCTAssertTrue(wrong.isEmpty, "\(wrong.count) 種切法跟一次載入不同：\n" + wrong.prefix(6).joined(separator: "\n"))
        // 即時長出來的那則，跟載入的紀錄本來就分開，補載時也不接
        let live = "wb.event({ type: 'assistant', message: { id: 'live', role: 'assistant', content: [{ type: 'text', text: '即時的' }] } }); wb.event({ type: 'result', subtype: 'success' })"
        XCTAssertEqual(try page.js("wb.history([]); \(live); wb.historyPrepend(recs, false); const a_ = document.querySelectorAll('.log > .turn, .seg > .turn').length; wb.history(recs); \(live); String(a_ === document.querySelectorAll('.log > .turn, .seg > .turn').length)"), "true")
    }

    /// 跨頁接成一則之後，按複製要拿到整則的原文，不是只有後半
    @MainActor
    func testCopyAfterJoiningGetsTheWholeReply() throws {
        // 兩條複製的路都接走，不碰真的剪貼簿
        let page = try Page(self, before: "window.copied_ = []; Object.defineProperty(navigator, 'clipboard', { value: { writeText: (t) => { copied_.push(t); return Promise.resolve(); } } }); document.execCommand = () => { copied_.push(document.activeElement.value); return true; };")
        defer { page.close() }
        _ = try page.js(Self.olderHelpers)
        let whole = "[ask('q'), say('a1', [text('**第一段**')]), ...steps(1, 1), say('a2', [text('第二段')]), say('o1', [text('子代理的話')], 'gone'), say('a3', [text('- 第三段')]), ask('q2')]"
        let copy = "copied_.length = 0; document.querySelectorAll('.turn.assistant .turn-copy').forEach((b) => b.click()); JSON.stringify(copied_)"
        let want = try page.js("wb.history(\(whole)); \(copy)")
        XCTAssertEqual(want, #"["**第一段**\n\n第二段\n\n- 第三段"]"#, "對照：一次載入")
        for cut in 2..<7 {
            XCTAssertEqual(try page.js("wb.history(\(whole).slice(\(cut))); wb.historyPrepend(\(whole).slice(0, \(cut)), false); \(copy)"), want, "切在 \(cut)")
        }
    }

    /// 補的子代理卡在對話最尾端：前一頁的回覆和頁尾都要在，接著來的子代理照樣進同一組
    @MainActor
    func testTrailingSubagentsKeepOneGroupAfterOlderPage() throws {
        let page = try Page(self)
        defer { page.close() }
        _ = try page.js(Self.olderHelpers)
        _ = try page.js("window.st_ = (i) => say('s' + i, [tool('t' + i)], 'p' + i); window.see_ = () => [[...document.querySelectorAll('.agents')].map((g) => g.querySelectorAll(':scope > .tool').length).join('/'), document.querySelectorAll('.turn.user').length, [...document.querySelectorAll('.turn.assistant > .md')].map((n) => n.textContent.trim()).join('/'), document.querySelectorAll('.turn.assistant > .turn-foot').length].join('｜'); ''")
        for older in ["st_(1), st_(2)", ""] {      // 前一頁結尾也是補的卡、或是文字
            let n = older.isEmpty ? 2 : 4
            _ = try page.js("wb.history([st_(3), st_(4)]); wb.historyPrepend([ask('q'), say('a', [text('答案')]), \(older)], true); ''")
            XCTAssertEqual(try page.js("see_()"), "\(n)｜1｜答案｜1", "前一頁結尾：\(older)")
            XCTAssertEqual(try page.js("wb.event(st_(5)); see_()"), "\(n + 1)｜1｜答案｜1", "接著來的進同一組")
            XCTAssertEqual(try page.js("wb.historyPrepend([ask('p'), say('b', [text('更早')])], false); see_()"), "\(n + 1)｜2｜更早/答案｜2", "再往上一頁")
        }
    }

    /// 接上跨頁那一則時，眼前的內容不能跳：步驟組收著、展開著都一樣；補進來的長對話照樣分段
    @MainActor
    func testJoiningAcrossPagesKeepsThePlace() throws {
        let page = try Page(self)
        defer { page.close() }
        func steps(_ from: Int, _ n: Int) throws -> String {
            var out: [[String: Any]] = []
            for i in from..<(from + n) {
                out.append(["type": "assistant", "message": ["id": "s\(i)", "role": "assistant", "content": [["type": "tool_use", "id": "x\(i)", "name": "Bash", "input": ["command": "echo \(i)", "description": "第 \(i) 步"]]]]])
                out.append(["type": "user", "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": "x\(i)", "content": "ok"]]]])
            }
            return try json(out)
        }
        _ = try page.js("window.logItemsBefore_ = (t) => { const all = [...document.querySelectorAll('.log .turn')]; return (all[all.indexOf(t) - 1] || { dataset: {} }).dataset.qid; }; ''")
        for expand in [false, true] {
            _ = try page.js("wb.history([...\(try steps(30, 20)), ...\(try talk(2000, 60))]); wb.moreAbove(); wb.scrollToTurn('u2001'); ''"); try page.frames(8)
            if expand { _ = try page.js("document.querySelector('.log .grp-h').click(); ''"); RunLoop.main.run(until: Date().addingTimeInterval(0.6)); try page.frames() }
            _ = try page.js("up(120); ''"); try page.frames()
            let view = "Math.round(document.querySelector('[data-qid=\"u2001\"]').getBoundingClientRect().top)"
            let before = try page.js("String(\(view))")
            _ = try page.js("wb.historyPrepend([...\(try talk(1000, 100)), { type: 'user', uuid: 'long', message: { role: 'user', content: '跑三十步' } }, ...\(try steps(0, 30))], false); ''")
            XCTAssertEqual(try XCTUnwrap(Double(try page.js("String(\(view))"))), try XCTUnwrap(Double(before)), accuracy: 1, "展開 \(expand)：補載當下")
            try page.frames(6)
            XCTAssertEqual(try XCTUnwrap(Double(try page.js("String(\(view))"))), try XCTUnwrap(Double(before)), accuracy: 1, "展開 \(expand)：補載後")
            XCTAssertEqual(try page.js("{ const t = document.querySelector('[data-qid=\"s0\"]'); window.r_ = [t.querySelectorAll('.grp').length, t.querySelectorAll('.tool').length, t.querySelector('.grp').classList.contains('collapsed'), logItemsBefore_(t)].join(); } r_"), "1,50,\(!expand),long", "接成一則、一組五十步，收合狀態照舊，前面是它的問題")
            XCTAssertGreaterThan(try XCTUnwrap(Int(try page.js("String(segs_())"))), 10, "補進來的照樣分段")
        }
    }

    /// 補載測試共用：造紀錄、捲到頂、看某個東西在哪
    private static let olderHelpers = """
        window.q_ = (s) => document.querySelector(s);
        window.topOf = (n) => Math.round(n.getBoundingClientRect().top);
        window.ask = (id) => ({ type: 'user', uuid: id, message: { role: 'user', content: '問題 ' + id } });
        window.text = (t) => ({ type: 'text', text: t });
        window.tool = (id, name = 'Bash', input = { command: 'echo ' + id, description: '第 ' + id }) => ({ type: 'tool_use', id, name, input });
        window.say = (id, blocks, parent) => ({ type: 'assistant', ...(parent ? { parent_tool_use_id: parent } : {}), message: { id, role: 'assistant', content: blocks } });
        window.done = (id) => ({ type: 'user', message: { role: 'user', content: [{ type: 'tool_result', tool_use_id: id, content: Array.from({ length: 12 }, (_, k) => id + ' 輸出 ' + k).join('\\n') }] } });
        window.steps = (from, n) => { const o = []; for (let i = from; i < from + n; i++) o.push(say('s' + i, [tool('x' + i)]), done('x' + i)); return o; };
        window.open_ = (c) => { const h = c.querySelector('.tool-h') || c.firstElementChild; h.click(); return h; }; ''
        """

    /// 引用過的回覆接上前一頁之後，已經送出的那則訊息還跳得到它（識別換過，或還引用著而沒換）
    @MainActor
    func testSentQuotesStillJumpAfterJoining() throws {
        let page = try Page(self)
        defer { page.close() }
        _ = try page.js(Self.olderHelpers)
        for held in [false, true] {
            _ = try page.js("wb.history([...steps(5, 1), say('a6', [text('答完')]), ask('u2'), say('b', [text('b')]), ...\(try talk(2000, 10))]); wb.moreAbove(); ''"); try page.frames()
            _ = try page.js("wb.localUser({ uuid: 'sent', text: '再問', quotes: [{ qid: 's5', role: 'assistant', preview: '答完' }] }); if (\(held)) q_('.turn.assistant .quote-toggle').click(); wb.historyPrepend([ask('p'), say('a1', [text('先說')]), ...steps(1, 2)], true); wb.localUser({ uuid: 'sent2', text: '三問', quotes: [{ qid: 'a1', role: 'assistant', preview: '先說' }] }); ''")
            for i in 0..<2 {
                _ = try page.js("document.querySelectorAll('.quote-flash').forEach((n) => n.classList.remove('quote-flash')); document.querySelectorAll('.quote-label')[\(i)].click(); ''")
                XCTAssertEqual(try page.js("q_('.quote-flash') ? String(q_('.quote-flash').textContent.includes('答完') && q_('.quote-flash').textContent.includes('先說')) : '沒跳'"), "true", "還引用著 \(held)，第 \(i + 1) 個標籤")
            }
            _ = try page.js("wb.clearQuotes(); ''")
        }
    }

    /// 接上前一頁時，正在反白的字、鍵盤焦點都要在；步驟組不能從畫面上拆下來
    @MainActor
    func testJoiningKeepsSelectionAndFocus() throws {
        let page = try Page(self)
        defer { page.close() }
        _ = try page.js(Self.olderHelpers)
        let state = "[getSelection().toString().length, document.activeElement.className].join()"
        for lead in ["", "say('o9', [tool('ot9')], 'gone9'),"] {
            _ = try page.js("wb.history([\(lead) ...steps(30, 3), say('z', [text('好')]), ...\(try talk(2000, 30))]); wb.moreAbove(); ''"); try page.frames()
            _ = try page.js("up(1e6); q_('.grp-h').click(); ''"); RunLoop.main.run(until: Date().addingTimeInterval(0.5)); try page.frames()
            _ = try page.js("open_(q_('.grp .tool')); q_('.grp-h').focus(); getSelection().selectAllChildren([...q_('.grp .tool').querySelectorAll('pre, code')].pop()); window.gone_ = 0; new MutationObserver((l) => { for (const m of l) for (const n of m.removedNodes) if (n.contains(q_('.grp-h'))) gone_++; }).observe(document, { subtree: true, childList: true }); ''")
            let before = try page.js(state)
            XCTAssertTrue(before.hasSuffix(",grp-h") && !before.hasPrefix("0"), "對照：有反白、有焦點（\(before)）")
            _ = try page.js("wb.historyPrepend([ask('p'), ...steps(20, 3)], false); ''"); try page.frames()
            XCTAssertEqual(try page.js(state), before, "步驟組，前面有補卡 \(!lead.isEmpty)")
            XCTAssertEqual(try page.js("String(gone_)"), "0", "步驟組留在原地")
            XCTAssertEqual(try page.js("String(document.querySelectorAll('.grp')[0].querySelectorAll('.tool').length)"), "6", "對照：併成一組")
        }
        // 補的子代理卡要搬進回覆裡：後面接回覆、接使用者都一樣
        for after in ["say('z', [text('好')]),", ""] {
            _ = try page.js("wb.history([say('o9', [text('子代理說的一段話')], 'gone9'), \(after) ...\(try talk(2000, 30))]); wb.moreAbove(); ''"); try page.frames()
            _ = try page.js("up(1e6); open_(q_('.agents .tool')).focus(); getSelection().selectAllChildren(q_('.agents .md')); ''"); try page.frames()
            let before = try page.js(state)
            XCTAssertEqual(before, "9,tool-h", "對照")
            _ = try page.js("wb.historyPrepend([ask('p'), say('a1', [text('先說')])], false); ''"); try page.frames()
            XCTAssertEqual(try page.js(state), before, "補卡，後面接回覆 \(!after.isEmpty)")
            XCTAssertEqual(try page.js("String(!!q_('.agents').closest('.turn'))"), "true", "對照：搬進回覆裡了")
        }
    }

    /// 補載時眼前的內容不能跳：改過寬度、最前面那段還略過著；補的子代理卡在畫面上方被原本的卡接走
    @MainActor
    func testOlderPagesDoNotMoveTheViewWithoutSystemAnchoring() throws {
        for old in [true, false] {
            let page = try Page(self, before: old ? "{ const s = CSS.supports; CSS.supports = function (...a) { return a[0] === 'overflow-anchor' ? false : s.apply(CSS, a); }; addEventListener('DOMContentLoaded', () => { document.head.appendChild(document.createElement('style')).textContent = '* { overflow-anchor: none !important; }'; }); }" : "")
            defer { page.close() }
            _ = try page.js(Self.olderHelpers)
            _ = try page.js("wb.history(\(try talk(1000, 300))); wb.moreAbove(); ''"); try page.frames(8)
            try page.width(460); try page.frames(8)
            XCTAssertEqual(try page.js("String(q_('.seg').classList.contains('on'))"), "false", "對照：最前面那段略過著")
            let bottom = "String(Math.round(S_.scrollHeight - S_.scrollTop - innerHeight))"
            XCTAssertEqual(try page.js(bottom), "0", "對照：在最底")
            XCTAssertEqual(try page.js("wb.historyPrepend(\(try talk(500, 40)), false); \(bottom)"), "0", "舊系統 \(old)：貼著底補載，當下還在最底")
            _ = try page.js("wb.history([say('o1', [tool('ot1')], 'g1'), ask('u1'), ...\(try talk(2000, 40))]); wb.moreAbove(); ''"); try page.frames()
            _ = try page.js("wb.scrollToTurn('u2003'); ''"); RunLoop.main.run(until: Date().addingTimeInterval(0.9))
            _ = try page.js("up(40); ''"); try page.frames()
            let before = try XCTUnwrap(Double(try page.js("String(top_('u2003'))")))
            let after = try XCTUnwrap(Double(try page.js("wb.historyPrepend([ask('p'), say('pp', [tool('g1', 'Agent', { description: '查', prompt: 'x' })]), done('g1')], false); String(top_('u2003'))")))
            XCTAssertEqual(after, before, accuracy: 1, "舊系統 \(old)：補的卡被接走")
            XCTAssertEqual(try page.js("String(document.querySelectorAll('.agents').length)"), "0", "對照：真的接走了")
        }
    }

    /// 使用者點開的工具卡、因為正在看而先不收的步驟組，接上前一頁的步驟後照樣攤開在原來的位置
    @MainActor
    func testJoiningDoesNotFoldWhatIsBeingRead() throws {
        let page = try Page(self)
        defer { page.close() }
        _ = try page.js(Self.olderHelpers)
        let see = "[c_.getClientRects().length > 0, topOf(c_)].join()"
        func prepend(_ label: String) throws {
            let before = try page.js(see)
            XCTAssertTrue(before.hasPrefix("true"), "對照 \(label)：看得到")
            _ = try page.js("wb.historyPrepend([ask('p'), ...steps(10, 3)], false); ''")
            XCTAssertEqual(try page.js(see), before, label)
            try page.frames(8)
            XCTAssertEqual(try page.js(see), before, "\(label)，之後")
        }
        for how in ["open_(c_)", "getSelection().selectAllChildren(c_)"] {
            _ = try page.js("wb.history([...steps(30, 1), say('z', [text('好')]), ...\(try talk(2000, 30))]); wb.moreAbove(); ''"); try page.frames()
            _ = try page.js("up(1e6); window.c_ = q_('.grp .tool'); \(how); ''"); try page.frames()
            try prepend(how)
            _ = try page.js("getSelection().removeAllRanges(); ''")
        }
        // 沒點開也沒在用的照一次載入時的樣子收起來
        _ = try page.js("wb.history([...steps(30, 1), say('z', [text('好')]), ...\(try talk(2000, 30))]); wb.moreAbove(); wb.historyPrepend([ask('p'), ...steps(10, 3)], false); ''")
        XCTAssertEqual(try page.js("String(q_('.grp').classList.contains('collapsed'))"), "true", "沒人在看的照樣收")
        _ = try page.js("wb.history([]); wb.moreAbove(); wb.historyAppend(steps(30, 24)); ''"); try page.frames()
        _ = try page.js("up(60); S_.scrollTop = 12; ''"); RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        _ = try page.js("wb.historyAppend([say('z', [text('好')])]); window.c_ = document.querySelectorAll('.grp .tool')[5]; ''"); try page.frames()
        XCTAssertEqual(try page.js("String(q_('.grp').classList.contains('ended') && !q_('.grp').classList.contains('collapsed'))"), "true", "對照：結束了、但先不收")
        try prepend("先不收的組")
    }

    /// 搬空的段要清掉；整頁都併進收著的那組時，停在頂端也會接著載入下一頁
    @MainActor
    func testEmptySegmentsAndPagesThatAddNoHeight() throws {
        let page = try Page(self)
        defer { page.close() }
        _ = try page.js(Self.olderHelpers)
        _ = try page.js("wb.history([say('z', [text('好')]), ...\(try talk(2000, 60))]); wb.historyPrepend([say('o1', [tool('ot1')], 'gone1')], true); wb.historyPrepend([ask('p'), say('e', [text('x')])], false); ''")
        XCTAssertEqual(try page.js("String([...document.querySelectorAll('.seg')].filter((g) => !g.childElementCount).length)"), "0")
        XCTAssertEqual(try page.js("String(!!q_('.agents').closest('.turn'))"), "true", "對照：搬走了")
        _ = try page.js("wb.history([say('o1', [tool('ot1')], 'g1'), ...\(try talk(2000, 60))]); wb.historyPrepend([say('o2', [tool('ot2')], 'g2')], true); wb.historyPrepend([ask('p'), say('pp', [tool('g1', 'Agent', { description: '一', prompt: 'x' }), tool('g2', 'Agent', { description: '二', prompt: 'x' })])], false); ''")
        XCTAssertEqual(try page.js("[document.querySelectorAll('.agents').length, [...document.querySelectorAll('.seg')].filter((g) => !g.childElementCount).length].join()"), "0,0", "被原本的卡接走之後")
        _ = try page.js("wb.history([...steps(300, 20), say('z', [text('好')]), ...\(try talk(2000, 30))]); wb.moreAbove(true); ''"); try page.frames()
        _ = try page.js("up(1e6); ''"); try page.frames(6)
        let loading = "q_('.more-top').textContent"
        _ = try page.js("wb.historyPrepend(steps(200, 20), true); ''"); try page.frames(6)
        XCTAssertEqual(try page.js("[S_.scrollTop, \(loading)].join()"), "0,載入更早的訊息…", "高度沒變、還在頂端：接著要下一頁")
        // 當場看：之後的捲動事件照原本的規則，離頂端不遠還是會再要一頁
        XCTAssertEqual(try page.js("wb.historyPrepend([ask('p')], true); String(S_.scrollTop > 0) + \(loading)"), "true往上捲可以載入更早的訊息", "有長高的照舊等使用者捲")
    }

    /// 多一個字要花的排版時間，不能跟著訊息數等比例變慢。同一頁比長短兩種對話，不看絕對時間：
    /// 訊息多 20 倍，修前慢 27～31 倍，修後 3.5～3.7 倍
    @MainActor
    func testTypingCostBarelyGrowsWithLength() throws {
        let page = try Page(self)
        defer { page.close() }
        func cost(_ n: Int) throws -> Double {
            _ = try page.js("wb.history(\(try talk(1000, n))); wb.event({ type: 'assistant', message: { id: 'last', role: 'assistant', content: [{ type: 'text', text: '開頭' }] } }); ''")
            try page.frames(6)
            return try XCTUnwrap(Double(try page.js("""
                { const e = [...document.querySelectorAll('.log .md')].pop(), a = []; S_.scrollHeight;
                  for (let k = 0; k < 5; k++) { const t = performance.now(); for (let i = 0; i < 100; i++) { e.append(i % 9 ? '字' : '，換行'); S_.scrollHeight; } a.push(performance.now() - t); }
                  window.cost_ = a.sort((x, y) => x - y)[2]; } String(cost_)
                """)))
        }
        var ratios: [Double] = []
        for _ in 0..<3 { let short = try cost(100); ratios.append(try cost(2000) / short) }
        print("長對話多一個字的耗時倍數", ratios)
        XCTAssertLessThanOrEqual(ratios.sorted()[1], 10, "訊息多 20 倍：\(ratios)")
    }
}
