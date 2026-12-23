import WebKit
import XCTest
@testable import Workbench

/// 舊紀錄裡的「中斷」不能影響現在。
/// 往上補載、整頁載入時更早某一輪的中斷：等你處理的卡片、正在跑的工具、子代理、這一輪的結果都照舊。
/// 同步別處的對話（historyAppend）是正在進行的同一段：那邊中斷了，正在跑的工具和子代理要停、卡片要關，但不改這邊這一輪怎麼結束
final class Audit1223OldInterruptTests: XCTestCase {
    private final class Loaded: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        var done: () -> Void = {}
        var permissions: [[String: Any]] = [], answers: [[String: Any]] = []
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { done() }
        func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) {
            guard let o = m.body as? [String: Any] else { return }
            if o["type"] as? String == "permission" { permissions.append(o) }
            if o["type"] as? String == "answer" { answers.append(o) }
        }
    }

    private static let setup = """
        window.old = [{ type: 'user', uuid: 'q', message: { role: 'user', content: '舊的' } },
          { type: 'assistant', message: { id: 'o', role: 'assistant', content: [{ type: 'tool_use', id: 'ot', name: 'Bash', input: { command: 'echo old' } }] } },
          { type: 'user', message: { role: 'user', content: [{ type: 'text', text: '[Request interrupted by user]' }] } }];
        const say = (id, content) => wb.event({ type: 'assistant', message: { id, role: 'assistant', content } });
        const ask = { questions: [{ question: '哪個', options: [{ label: '甲' }, { label: '乙' }] }] };
        window.live = () => { wb.clear(); wb.setBusy(true);
          say('l', [{ type: 'tool_use', id: 'run', name: 'Bash', input: { command: 'make' } }, { type: 'tool_use', id: 'rm', name: 'Bash', input: { command: 'rm x' } }, { type: 'tool_use', id: 'qq', name: 'AskUserQuestion', input: ask }]);
          wb.event({ type: 'control_request', request_id: 'r1', request: { subtype: 'can_use_tool', tool_name: 'Bash', tool_use_id: 'rm', input: { command: 'rm x' } } });
          wb.event({ type: 'control_request', request_id: 'r2', request: { subtype: 'can_use_tool', tool_name: 'AskUserQuestion', tool_use_id: 'qq', input: ask } }); };
        const state = (cmd) => ['running', 'waiting', 'stopped', 'done'].filter((s) => [...document.querySelectorAll('.tool')].find((t) => t.textContent.includes(cmd)).classList.contains(s)).join('+');
        window.now = () => [document.querySelectorAll('.perm.pending').length, document.querySelectorAll('.ask.pending').length, state('make'), state('rm x')].join();
        window.older = () => state('echo old') + ' ' + document.querySelectorAll('.line-note.stopped').length;
        window.finish = (r) => { say('n' + Math.random(), [{ type: 'text', text: '好了' }]); wb.event({ type: 'result', duration_ms: 1200, ...r }); const f = [...document.querySelectorAll('.turn-foot')].pop(); return f.className + '｜' + f.textContent; };
        window.both = [old[0], old[1], { type: 'user', message: { role: 'user', content: [{ type: 'tool_result', tool_use_id: 'ot', is_error: true, content: 'x' }, { type: 'text', text: '[Request interrupted by user for tool use]' }] } }];
        window.subs = () => { say('ag', [{ type: 'tool_use', id: 'agent', name: 'Agent', input: { description: '主卡', prompt: 'x' } }]);
          for (const p of ['agent', 'gone']) wb.event({ type: 'assistant', parent_tool_use_id: p, message: { id: 's' + p, role: 'assistant', content: [{ type: 'tool_use', id: 'in' + p, name: 'Bash', input: { command: 'sub ' + p } }] } }); };
        window.spin = () => [...document.querySelectorAll('.tool')].filter((t) => t.classList.contains('running')).length;
        window.good = { subtype: 'success' }; window.bad = { subtype: 'error_during_execution', is_error: true }; ''
        """

    @MainActor
    private func page() throws -> (web: WKWebView, loaded: Loaded, js: (String) throws -> String) {
        _ = NSApplication.shared
        let loaded = Loaded(), config = WKWebViewConfiguration()
        config.userContentController.add(loaded, name: "wb")
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: config)      // 不掛視窗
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
        _ = try js(Self.setup)
        return (web, loaded, js)
    }

    @MainActor
    func testLoadingOldInterruptLeavesPendingWorkAlone() throws {
        let (_, loaded, js) = try page()
        XCTAssertEqual(try js("live(); now()"), "1,1,running,waiting", "對照：一張核准卡、一題選擇題、一個在跑")
        XCTAssertEqual(try js("wb.historyPrepend(old, false); now()"), "1,1,running,waiting", "補載後都還在")
        XCTAssertEqual(try js("older()"), "stopped 1", "舊頁有「已停止」那行字；工具不管有沒有中斷，載完都不會一直轉")
        XCTAssertEqual(try js("document.querySelector('.perm.pending .btns .danger').click(); now()").hasPrefix("0,1,running"), true, "卡片還能按")
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(loaded.permissions.map { $0["behavior"] as? String }, ["deny"], "答案真的送出去")
        _ = try js("document.querySelector('.ask.pending .opt').click(); document.querySelector('.ask.pending .primary').click(); ''")
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(loaded.answers.map { ($0["updatedInput"] as? [String: Any])?["answers"] as? [String: String] }, [["哪個": "甲"]], "選擇題補載後也答得出去")
        // 現在真的按停止：照舊全部停下來
        XCTAssertEqual(try js("live(); wb.historyPrepend(old, false); wb.event(old[2]); now()"), "0,0,stopped,stopped")
    }

    /// 工具結果跟中斷寫在同一筆的，也一樣
    @MainActor
    func testInterruptAlongsideToolResult() throws {
        let (_, _, js) = try page()
        XCTAssertEqual(try js("live(); wb.historyPrepend(both, false); now()"), "1,1,running,waiting", "補載不影響現在的")
        XCTAssertEqual(try js("String(document.querySelectorAll('.line-note.stopped').length)"), "1")
        XCTAssertEqual(try js("live(); wb.historyAppend(both); now()"), "0,0,stopped,stopped", "同步進來的：要停")
        XCTAssertEqual(try js("live(); wb.event(both[2]); now()"), "0,0,stopped,stopped", "自己按的：要停")
    }

    /// 正在跑的子代理（主卡、找不到主卡而補的那張）：補載不動它，同步進來的中斷和自己按停止都要停
    @MainActor
    func testRunningSubagents() throws {
        let (_, _, js) = try page()
        let before = try js("wb.clear(); wb.setBusy(true); subs(); String(spin())")
        XCTAssertEqual(before, "4", "對照：兩張子代理卡、各一個步驟在跑")
        XCTAssertEqual(try js("wb.historyPrepend(old, false); String(spin())"), before, "補載")
        XCTAssertEqual(try js("wb.clear(); wb.setBusy(true); subs(); wb.historyAppend(old.slice(2)); String(spin())"), "0", "同步進來的中斷")
        XCTAssertEqual(try js("wb.clear(); wb.setBusy(true); subs(); wb.event(old[2]); String(spin())"), "0", "自己按停止")
        // 兩批都是同步進來的：第一批補出子代理卡，第二批中斷
        XCTAssertEqual(try js("wb.clear(); wb.setBackgroundCount(1); wb.historyAppend([{ type: 'assistant', parent_tool_use_id: 'gone2', message: { id: 'x', role: 'assistant', content: [{ type: 'tool_use', id: 'inx', name: 'Bash', input: { command: 'y' } }] } }]); const a_ = spin(); wb.historyAppend(old.slice(2)); a_ + ',' + spin()"), "2,0")
    }

    /// 整頁重載：只有最後一輪就是被中斷的，接著來的結束事件才算那次中斷；更早的中斷不影響
    @MainActor
    func testReloadOnlyRemembersTheLastInterrupt() throws {
        let (_, _, js) = try page()
        let good = try js("wb.clear(); finish(good)"), bad = try js("wb.clear(); finish(bad)")
        let later = ["使用者接著問": "{ type: 'user', uuid: 'q2', message: { role: 'user', content: '再來' } }", "自己接著做": "{ type: 'assistant', message: { id: 'z', role: 'assistant', content: [{ type: 'text', text: '接著' }] } }"]
        for (name, next) in later {
            for records in ["old", "both"] {
                XCTAssertEqual(try js("wb.history([...\(records), \(next)]); finish(good)"), good, "\(name)，\(records)：正常做完")
                XCTAssertEqual(try js("wb.history([...\(records), \(next)]); finish(bad)"), bad, "\(name)，\(records)：真的出錯")
            }
        }
        let end = "(() => { wb.event({ type: 'result', duration_ms: 1200, ...bad }); return String(document.querySelectorAll('.turn-foot.err').length); })()"
        XCTAssertEqual(try js("wb.history(old.slice(0, 2)); \(end)"), "1", "對照：沒中斷的，出錯要看得到")
        for tail in ["", ", { type: 'user', message: { role: 'user', content: [{ type: 'tool_result', tool_use_id: 'ot', is_error: true, content: 'x' }] } }", ", { type: 'assistant', parent_tool_use_id: 'gone', message: { id: 'g', role: 'assistant', content: [{ type: 'text', text: '子代理' }] } }"] {
            XCTAssertEqual(try js("wb.history([...old\(tail)]); \(end)"), "0", "剛按停止就重載：不當成出錯")
        }
        XCTAssertEqual(try js("wb.history(old); wb.localAutomatedNotice({ text: '通知', uuid: 'n' }); finish(bad)"), bad, "重載後由通知開始新的一輪")
    }

    /// 被略過的系統紀錄不算新的一輪；別處同步進來真正的新一輪才算
    @MainActor
    func testIgnoredRecordsDoNotEndTheInterrupt() throws {
        let (_, _, js) = try page()
        _ = try js("window.u_ = (t) => ({ type: 'user', uuid: 'x' + t.length, message: { role: 'user', content: t } }); window.err_ = (r) => { wb.event({ type: 'result', duration_ms: 1200, ...r }); return String(document.querySelectorAll('.turn-foot.err').length); }; ''")
        let ignored = ["u_('<system-reminder>提醒</system-reminder>')", "u_('<local-command-caveat>x</local-command-caveat>')", "u_('<command-name>/rename</command-name><command-args>甲</command-args>')",
                       "u_('<local-command-stdout>Session renamed to: 甲</local-command-stdout>')", "u_('<local-command-stdout></local-command-stdout>')", "u_('<bash-stdout>x</bash-stdout>')", "u_('  ')", "u_('')",
                       "{ type: 'user', message: { role: 'user', content: [{ type: 'text', text: '<system-reminder>提醒</system-reminder>' }] } }",
                       "{ type: 'assistant', message: { id: 'e', role: 'assistant', content: [{ type: 'redacted_thinking', data: 'x' }, { type: 'thinking', thinking: '' }, { type: 'text', text: ' ' }] } }"]
        for r in ignored {
            XCTAssertEqual(try js("wb.history([...old, \(r)]); err_(bad)"), "0", "重載，最後是：\(r)")
            XCTAssertEqual(try js("wb.history(old); wb.historyAppend([\(r)]); err_(bad)"), "0", "同步進來：\(r)")
        }
        let good = try js("wb.clear(); finish(good)"), bad = try js("wb.clear(); finish(bad)")
        for r in ["u_('再來')", "u_('<system-reminder>x</system-reminder>')，u_('再來')".replacingOccurrences(of: "，", with: ","), "u_('<task-notification><summary>好了</summary></task-notification>')", "{ type: 'user', message: { role: 'user', content: [{ type: 'image', source: { type: 'base64', media_type: 'image/png', data: 'AA' } }] } }",
                  "{ type: 'assistant', message: { id: 'w', role: 'assistant', content: [{ type: 'text', text: '接著' }] } }"] {
            for load in ["wb.history([...old, \(r)])", "wb.history(old); wb.historyAppend([\(r)])"] {
                XCTAssertEqual(try js("\(load); finish(good)"), good, "正常做完：\(load)")
                XCTAssertEqual(try js("\(load); finish(bad)"), bad, "真的出錯：\(load)")
            }
        }
        // 往上補載的是更早的事：剛按的停止還算數
        XCTAssertEqual(try js("wb.history(old); wb.historyPrepend([u_('更早的'), { type: 'assistant', message: { id: 'v', role: 'assistant', content: [{ type: 'text', text: '更早' }] } }], false); err_(bad)"), "0", "補載不清掉")
    }

    /// 紀錄裡有一筆壞的：只少那一筆，前後的都畫得出來、提示還原、還能再往上載入
    @MainActor
    func testBrokenRecordIsSkippedAlone() throws {
        let (_, _, js) = try page()
        _ = try js("""
            window.around = (broken) => [{ type: 'user', uuid: 'k1', message: { role: 'user', content: '壞的前面' } }, { type: 'assistant', message: { id: 'k2', role: 'assistant', content: [{ type: 'tool_use', id: 'k3', name: 'Bash', input: { command: 'echo 前' } }] } },
              { type: 'assistant', parent_tool_use_id: 'gone', message: { id: 'k4', role: 'assistant', content: [{ type: 'tool_use', id: 'k5', name: 'Bash', input: { command: 'echo 子' } }] } }, { type: 'wbBang', rec: { id: 'b0', cmd: 'ls', status: 'done', code: 0, segs: [{ t: 'x' }] } },
              ...broken, { type: 'assistant', message: { id: 'k6', role: 'assistant', content: [{ type: 'text', text: '壞的後面' }] } }];
            window.tall = Array.from({ length: 40 }, (_, i) => ({ type: 'user', uuid: 'tall' + i, message: { role: 'user', content: '佔高度 ' + i } }));
            window.bang = [{ type: 'wbBang', rec: { id: 'b1', cmd: 'x', segs: 5 } }];
            window.drawn = () => { const t = document.querySelector('.log').textContent; return [t.includes('壞的前面'), t.includes('echo 前'), document.querySelectorAll('.agents .tool').length > 0, document.querySelectorAll('.turn.bang').length, t.includes('壞的後面')].join(); };
            window.top_ = () => document.querySelector('.more-top').textContent; ''
            """)
        let all = "true,true,true,1,true"
        XCTAssertEqual(try js("wb.history(around([])); drawn()"), all, "對照：沒有壞的")
        XCTAssertEqual(try js("wb.history(around(bang)); drawn()"), all, "整頁載入")
        let load = "wb.history(tall); wb.moreAbove(); wb.scrollEdge(true); wb.scrollEdge(true); window.was_ = top_(); try { %@ } catch (e) {} "
        XCTAssertEqual(try js(load.replacingOccurrences(of: "%@", with: "wb.historyPrepend(around(bang), true);") + "[was_, drawn(), top_()].join('｜')"), "載入更早的訊息…｜\(all)｜往上捲可以載入更早的訊息", "往上補載")
        XCTAssertEqual(try js("wb.scrollEdge(true); wb.scrollEdge(true); top_()"), "載入更早的訊息…", "還能再載入")
        XCTAssertEqual(try js("wb.historyPrepend([{ type: 'user', uuid: 'k0', message: { role: 'user', content: '再上一頁' } }], false); [drawn(), document.querySelector('.log').textContent.includes('再上一頁')].join('｜')"), "\(all)｜true")
        // 結果先到、卡片在舊頁：結果壞了，也只影響那張
        let stray = "{ type: 'user', toolUseResult: { structuredPatch: [null] }, message: { role: 'user', content: [{ type: 'tool_result', tool_use_id: 'ed', content: 'x' }] } }"
        let edit = "[{ type: 'assistant', message: { id: 'k7', role: 'assistant', content: [{ type: 'tool_use', id: 'ed', name: 'Edit', input: { file_path: '/tmp/甲.txt', old_string: 'x', new_string: 'y' } }] } }]"
        XCTAssertEqual(try js("wb.history([\(stray), ...tall]); wb.moreAbove(); try { wb.historyPrepend(around(\(edit)), true); } catch (e) {} [drawn(), document.querySelector('.log').textContent.includes('甲.txt'), document.querySelectorAll('.tool.running').length, top_()].join('｜')"), "\(all)｜true｜0｜往上捲可以載入更早的訊息", "壞的結果")
    }

    /// 壞在卡片上的三種：建卡、更新、收尾（載完把還在跑的停下來）。都只影響那一張，同一筆裡後面的、同一組的照常
    @MainActor
    func testBrokenCardsDoNotAffectTheRest() throws {
        let (_, _, js) = try page()
        _ = try js("""
            window.tl = (id, name = 'Bash', input = { command: 'echo ' + id }) => ({ type: 'tool_use', id, name, input });
            window.as = (id, content, parent) => ({ type: 'assistant', ...(parent ? { parent_tool_use_id: parent } : {}), message: { id, role: 'assistant', content } });
            window.tx = (text) => ({ type: 'text', text });
            window.ok = (...ids) => ({ type: 'user', message: { role: 'user', content: ids.map((id) => ({ type: 'tool_result', tool_use_id: id, content: 'ok' })) } });
            window.tall = Array.from({ length: 40 }, (_, i) => ({ type: 'user', uuid: 'tall' + i, message: { role: 'user', content: '佔高度 ' + i } }));
            window.loads = { history: (r) => wb.history(r), historyAppend: (r) => { wb.history([]); wb.historyAppend(r); }, historyPrepend: (r) => { wb.history(tall); wb.moreAbove(); wb.scrollEdge(true); wb.scrollEdge(true); wb.historyPrepend(r, true); } };
            // 只壞一次：加上某個狀態的樣式時丟例外
            window.boom = null;
            const add = DOMTokenList.prototype.add; DOMTokenList.prototype.add = function (...a) { if (boom && a.includes(boom)) { boom = null; throw new Error('測試用'); } return add.apply(this, a); };
            window.kept = () => { const t = [...document.querySelectorAll('.log .tool')].find((c) => c.querySelector('.tool-sum').textContent.includes('原本的事')); if (!t) return '沒有這張'; if (!t.classList.contains('open')) t.querySelector('.tool-h').click();
              return t.querySelector('.tool-sum').textContent + '｜' + [...t.querySelectorAll('.tool-b .diff .dl')].map((l) => l.querySelector('.sg').textContent + l.querySelector('.tx').textContent).join(''); };
            window.load = (name, r) => { let e_ = ''; try { loads[name](r); } catch (e) { e_ = '丟例外 '; } const t = document.querySelector('.log').textContent, m = document.querySelector('.more-top');
              return e_ + [['壞前', 'echo k1', 'echo k2', '壞後', '最後'].filter((w) => !t.includes(w)).map((w) => '少了' + w).join(), [...document.querySelectorAll('.log .tool')].filter((c) => !c.querySelector('.tool-sum').childNodes.length).length, document.querySelectorAll('.tool.running, .grp.active').length, [...document.querySelectorAll('.grp-sum')].map((n) => n.textContent).join('/'), m ? m.textContent : ''].join('｜'); }; ''
            """)
        func top(_ load: String) -> String { load == "historyPrepend" ? "往上捲可以載入更早的訊息" : "" }
        let bad = ["tl('bad', 'ApplyPatch', { changes: [null] })", "tl('bad', 'MultiEdit', { file_path: '/a', edits: [null] })", "tl('bad', 'WebFetch', { url: 5 })"]
        for load in ["history", "historyAppend", "historyPrepend"] {
            for b in bad {
                XCTAssertEqual(try js("load('\(load)', [as('m', [tx('壞前'), tl('k1'), \(b), tl('k2'), tx('壞後')]), ok('k1', 'k2'), as('n', [tx('最後')])])"),
                               "｜0｜0｜Ran 2 shell commands｜\(top(load))", "\(load) 建卡壞：\(b)")
                XCTAssertEqual(try js("load('\(load)', [as('m', [tx('壞前'), \(b), tx('中間'), tl('k1'), tl('k2'), tx('壞後')]), ok('k1', 'k2'), as('n', [tx('最後')])]) + document.querySelectorAll('.grp').length"),
                               "｜0｜0｜Ran 2 shell commands｜\(top(load))1", "\(load) 那組只有壞的一張：整組不留空殼")
            }
            // 更新壞：那張留著原本的內容
            XCTAssertEqual(try js("load('\(load)', [as('m', [tx('壞前'), tl('k1'), tl('bad', 'MultiEdit', { file_path: '/原本的事', edits: [{ old_string: 'x', new_string: 'y' }] }), tl('k2')]), as('m', [tl('bad', 'MultiEdit', { file_path: '/a', edits: [null] }), tx('壞後')]), ok('k1', 'k2', 'bad'), as('n', [tx('最後')])]) + kept()"),
                           "｜0｜0｜Ran 2 shell commands, edited 1 file｜\(top(load))編輯/原本的事｜−x+y", "\(load) 更新壞：標題和展開的差異都是原本的")
            // 同一筆兩個結果，第一個壞：第二個照常
            XCTAssertEqual(try js("window.at_ = '\(load)'; load(at_, [as('m', [tx('壞前'), tl('k1'), tl('k2'), tx('壞後 最後')])]); boom = 'done'; load(at_, [as('m', [tx('壞前'), tl('k1'), tl('k2'), tx('壞後 最後')]), ok('k1', 'k2')]); String([...document.querySelectorAll('.log .tool')].filter((n) => n.classList.contains('done')).length)"), "1", "\(load) 結果壞")
        }
        // 收尾壞：沒有結果的兩張，停第一張時出錯，第二張和後面的收尾照常
        for load in ["history", "historyPrepend"] {
            XCTAssertEqual(try js("boom = 'stopped'; load('\(load)', [as('m', [tx('壞前'), tl('k1'), tl('k2'), tx('壞後 最後')])]) + '｜' + [document.querySelectorAll('.tool.stopped').length, document.querySelectorAll('.turn-foot .turn-copy').length].join()"),
                           "｜0｜0｜Ran 2 shell commands｜\(top(load))｜1,1", "\(load) 收尾壞")
            XCTAssertEqual(try js("boom = 'stopped'; load('\(load)', [as('m', [tx('壞前 echo k1 echo k2 壞後')]), as('s1', [tl('i1')], 'gone1'), as('s2', [tl('i2')], 'gone2'), as('n', [tx('最後')])]).split('｜').slice(0, 3).join('｜')"), "｜0｜0", "\(load) 子代理卡收尾壞")
        }
        // 前面畫了正常內容、後面壞掉：照樣算新的一輪
        XCTAssertEqual(try js("wb.history([...old, as('m', [tx('接著'), \(bad[0])])]); finish(bad)"), try js("wb.clear(); finish(bad)"), "中斷不算到這輪")
        // 真的整頁失敗：提示還原、還能再載入
        XCTAssertEqual(try js("boom = 'ended'; load('historyPrepend', [as('m', [tl('k1')])])").components(separatedBy: "｜").last, "往上捲可以載入更早的訊息")
        XCTAssertEqual(try js("wb.scrollEdge(true); wb.scrollEdge(true); document.querySelector('.more-top').textContent"), "載入更早的訊息…", "還能再載入")
    }

    @MainActor
    func testOldInterruptDoesNotChangeHowThisTurnEnds() throws {
        let (_, _, js) = try page()
        let good = try js("wb.clear(); finish(good)"), bad = try js("wb.clear(); finish(bad)")
        XCTAssertTrue(good.contains("完成"), good)
        XCTAssertTrue(bad.contains("err"), bad)
        for load in ["wb.historyPrepend(old, false)", "wb.historyAppend(old)"] {
            XCTAssertEqual(try js("wb.clear(); \(load); finish(good)"), good, "\(load)：正常做完要寫完成")
            XCTAssertEqual(try js("wb.clear(); \(load); finish(bad)"), bad, "\(load)：真的出錯要看得到")
        }
        // 同步別處的對話：那邊中斷了，畫面上那邊正在跑的工具要停
        XCTAssertEqual(try js("wb.clear(); wb.historyAppend(old.slice(0, 2)); wb.historyAppend(old.slice(2)); older()"), "stopped 1")
        // 自己真的按了停止：這一輪不寫完成、也不當成出錯
        let stopped = try js("wb.clear(); wb.event(old[1]); wb.event(old[2]); finish(bad)")
        XCTAssertFalse(stopped.contains("完成") || stopped.contains("err"), stopped)
    }
}
