import AppKit
import WebKit
import XCTest
@testable import Workbench

/// 聊天訊息沒有自動收起來的重現：背景子代理的步驟混進主聊天、執行中的長指令整份攤開。
/// 用真的聊天網頁（不掛視窗）跑同一份情境，逐項核對。
final class Audit1222SubagentCollapseTests: XCTestCase {
    /// 在真的聊天網頁跑一份情境，回傳「第 n 題的這幾項要等於」的核對函式
    @MainActor
    private func run(_ scenarios: String) throws -> (Int, [String: AnyHashable], UInt) -> Void {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 700), configuration: WKWebViewConfiguration())
        let dir = ChatPane.chatFolder
        web.loadFileURL(dir.appendingPathComponent("index.html"), allowingReadAccessTo: dir)
        func eval(_ js: String) -> Any? {
            var out: Any?, done = false
            web.evaluateJavaScript(js) { r, _ in out = r; done = true }
            let end = Date().addingTimeInterval(10)
            while !done, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
            return out
        }
        let end = Date().addingTimeInterval(15)
        while eval("typeof wb") as? String != "object", Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        let text = try XCTUnwrap(eval(scenarios) as? String)
        let all = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        return { n, want, line in
            guard let got = all.first(where: { $0.key.hasPrefix("\(n) ") })?.value as? [String: AnyHashable] else {
                return XCTFail("第 \(n) 題沒有結果：\(all)", line: line)
            }
            for (k, v) in want { XCTAssertEqual(got[k], v, "第 \(n) 題「\(k)」", line: line) }
        }
    }

    @MainActor
    func testSubagentStepsStayOutOfMainChat() throws {
        let verify = try run(Self.scenarios)
        func check(_ n: Int, _ want: [String: AnyHashable], line: UInt = #line) { verify(n, want, line) }
        check(1, ["主聊天步驟收合": true, "組內步驟數": 3, "子代理卡": 1, "卡片收合": true, "露出編號": false])
        check(2, ["展開": true])
        check(3, ["看得到": true, "在收合卡片裡": false, "按下後卡片收掉": true, "選擇題看得到": 6])
        check(4, ["卡片數": 1, "標題有描述": true, "卡片裡的步驟": 3, "第一步出現次數": 1])
        check(5, ["卡片數": 2, "各自的步驟": "甲一甲二｜乙一乙二"])
        check(6, ["通知完成後": 0, "背景清單清空後": 0, "程序結束後": 0, "續用時會再轉": true, "清掉後": 0])
        check(7, ["查不到時": "傳訊息給子代理", "聊天室名字": "傳訊息給副把手", "學到之後": "傳訊息給修資料"])
        check(8, ["子代理送200行主聊天多高": 0, "主聊天指令框行數": 8, "跟著最新一行": true, "自己點開看全部行數": 200, "短指令行數": 1])
        check(9, ["收合的組": "2/2"])
    }

    /// 00.10.12 審查：補載舊頁補的卡停在「執行中」；清單先清空、失敗通知後到時停在打勾
    @MainActor
    func testSubagentCardStates() throws {
        let verify = try run(Self.cardStates)
        func check(_ n: Int, _ want: [String: AnyHashable], line: UInt = #line) { verify(n, want, line) }
        check(1, ["補載後在轉": 0, "狀態": "stopped", "再補到父卡後在轉": 0, "卡片數": 1, "步驟數": 2])
        check(2, ["還在轉的卡": 1, "還在轉的步驟": "true", "續跑時會再轉": 2])
        check(3, ["清空後": "done", "失敗通知後": "error", "再清空": "error"])
        check(4, ["清空後說被停": "stopped", "清空後說完成": "done", "一輪結束後說失敗": "error", "先失敗後清空": "error", "失敗後又續跑": "running"])
        check(5, ["卡片數": 1, "狀態": "error"])
    }

    /// 連續兩張以上合成一組：大括號、四張約兩張原高、五張以上收成「還有 N 個」、等使用者的一定看得到
    @MainActor
    func testConsecutiveSubagentCardsFormOneGroup() throws {
        let verify = try run(Self.grouping)
        func check(_ n: Int, _ want: [String: AnyHashable], line: UInt = #line) { verify(n, want, line) }
        check(1, ["一張有括號": false, "兩張有括號": true, "組數": 1, "四張": "1234", "四張在兩張原高內": true, "六張": "1234|還有 2 個", "六張約兩張原高": true])
        check(2, ["執行中在前": "3456|還有 2 個", "高度沒變": true, "點開": "345621|收起", "再收": "3456|還有 2 個", "全做完": "2134|還有 2 個"])
        check(3, ["第六張等允許": "6123", "字": "等你允許", "核准卡看得到": true, "等的時候又多一張": "1組6123", "允許後": "1234|0", "第五張提問": "5等你回覆", "提問卡看得到": true, "六張都在等": "123456|"])
        check(4, ["括號跟著長": true, "做完仍看得到": true])
        check(5, ["各組": "12/34"])
        check(6, ["載入": "34", "補載": "1234", "再新增": "5123還有 1 個", "原本的卡回來後": "1345", "卡片總數": 5, "重新載入": "34"])
        check(7, ["一張": -4, "四張": 0, "隔著核准卡": true, "允許後": 0, "一張對齊": true, "四張對齊": true, "隔著核准卡對齊": true])
        check(8, ["有說明": "列出資料夾", "去掉前綴": "執行 git status --short|執行 ls \"$R\"|執行 swift test|執行 make test", "不亂刪": "執行 cd /只有這句|執行 git log && cd /x"])
        check(9, ["步驟": "1234", "卡片數": 1, "之後新的": "12345", "結束後摘要": "5 個步驟"])
        check(10, ["正在做": "執行 echo s5", "第一次補載": "345", "正在做的還是最新": "執行 echo s5", "說明的位置": 1, "第二次補載": "2345", "補到父卡": "12345",
                   "父卡正在做": "執行 echo s5", "再有新的": "123456|執行 echo s6", "結束後摘要": "6 個步驟"])
        check(11, ["卡片在畫面上方": true, "移動": true, "步驟": "12349"])
        check(12, ["第一列": "6", "有標": 1])
        for k in ["略過", "送出", "外部解除"] { check(13, [k: "44px→0px、1→0"]) }
    }

    private static let scenarios = #"""
// 在聊天網頁裡跑（index.html 載入後）。回傳每一題的實際值；舊版與新版跑同一份比較。
(() => {
  const out = {};
  const log = () => document.querySelector('.log');
  const ev = (o) => wb.event(o);
  const use = (id, name, input, parent, mid) => ev({ type: 'assistant', parent_tool_use_id: parent || null, message: { id: mid || 'm-' + id, role: 'assistant', content: [{ type: 'tool_use', id, name, input }] } });
  const res = (id, text, parent) => ev({ type: 'user', parent_tool_use_id: parent || null, message: { role: 'user', content: [{ type: 'tool_result', tool_use_id: id, content: text || 'ok' }] } });
  const say = (t, mid) => ev({ type: 'assistant', parent_tool_use_id: null, message: { id: mid, role: 'assistant', content: [{ type: 'text', text: t }] } });
  const vis = (n) => !!n && n.getClientRects().length > 0;
  const find = (t) => [...document.querySelectorAll('.tool')].filter((n) => n.querySelector(':scope > .tool-h') && n.querySelector(':scope > .tool-h').textContent.includes(t));
  const orphans = () => [...document.querySelectorAll('.k-task')];
  const long = (n, tag) => Array.from({ length: n }, (_, i) => `echo ${tag} 第 ${i} 行`).join('\n');
  const reset = () => { wb.clear(); wb.setBusy(true); };
  const three = (p) => { for (const i of [1, 2, 3]) { use(p + i, 'Bash', { command: 'echo 主聊天 ' + p + i }); res(p + i); } };
  const test = (name, f) => { try { reset(); out[name] = f(); } catch (e) { out[name] = '例外：' + e.message; } };

  test('1 父卡片不在＋子代理指令在跑＋主聊天三步做完', () => {
    use('a1', 'Bash', { command: 'echo 主聊天 1' }); res('a1');
    use('s1', 'Bash', { command: 'heavy-lock 排隊中' }, 'toolu_gone');
    use('a2', 'Bash', { command: 'echo 主聊天 2' }); res('a2');
    use('a3', 'Bash', { command: 'echo 主聊天 3' }); res('a3');
    say('做完了', 't1');
    const g = document.querySelector('.grp');
    return { 主聊天步驟收合: g.classList.contains('collapsed'), 組內步驟數: g.querySelectorAll('.tool').length, 子代理卡: orphans().length,
      卡片收合: orphans().every((n) => !n.classList.contains('open')), 卡片標題: orphans().map((n) => n.querySelector('.verb').textContent + '|' + (n.querySelector('.tgt') ? n.querySelector('.tgt').textContent : '')).join(), 露出編號: log().innerText.includes('toolu_gone') };
  });
  test('2 主聊天自己的工具在跑：保持展開', () => {
    use('b1', 'Bash', { command: 'echo 1' }); res('b1'); use('b2', 'Bash', { command: 'sleep 99' });
    say('先講一句', 't2');
    return { 展開: !document.querySelector('.grp').classList.contains('collapsed') };
  });
  test('3 子代理要權限：看得到、按得到', () => {
    three('c');
    use('s3', 'Bash', { command: 'rm x' }, 'toolu_gone3');
    ev({ type: 'control_request', request_id: 'r3', request: { subtype: 'can_use_tool', tool_name: 'Bash', tool_use_id: 's3', input: { command: 'rm x' } } });
    const p = document.querySelector('.perm.pending'), b = p && p.querySelector('button.primary');
    const r = { 看得到: vis(b), 在收合卡片裡: !!(p && p.closest('.tool-b')) };
    window.__posted = []; if (b) b.click();
    r.按下後卡片收掉 = !document.querySelector('.perm.pending');
    ev({ type: 'control_request', request_id: 'r3b', request: { subtype: 'can_use_tool', tool_name: 'AskUserQuestion', tool_use_id: 's3b', input: { questions: [{ question: '選哪個？', header: '選', options: [{ label: '甲' }, { label: '乙' }] }] } } });
    use('s3c', 'AskUserQuestion', { questions: [{ question: '第二題？', header: '選', options: [{ label: '丙' }, { label: '丁' }] }] }, 'toolu_gone3');
    ev({ type: 'control_request', request_id: 'r3c', request: { subtype: 'can_use_tool', tool_name: 'AskUserQuestion', tool_use_id: 's3c', input: { questions: [{ question: '第二題？', header: '選', options: [{ label: '丙' }, { label: '丁' }] }] } } });
    r.選擇題看得到 = [...document.querySelectorAll('.ask.pending .opt')].filter(vis).length;
    return r;
  });
  test('4 補載歷史出現原本的卡片', () => {
    use('s4', 'Bash', { command: 'echo 子代理第一步' }, 'toolu_p4'); res('s4', 'ok', 'toolu_p4');
    use('s4b', 'Bash', { command: 'echo 子代理第二步' }, 'toolu_p4');
    wb.historyPrepend([{ type: 'user', message: { role: 'user', content: '開子代理' } },
      { type: 'assistant', message: { id: 'h4', role: 'assistant', content: [{ type: 'tool_use', id: 'toolu_p4', name: 'Agent', input: { description: '修介面', prompt: '去修' } }] } },
      { type: 'user', toolUseResult: { status: 'async_launched', agentId: 'a53beda1234', description: '修介面' }, message: { role: 'user', content: [{ type: 'tool_result', tool_use_id: 'toolu_p4', content: 'Async agent launched. agentId: a53beda1234' }] } }], false);
    use('s4c', 'Bash', { command: 'echo 子代理第三步' }, 'toolu_p4');
    const cards = orphans();
    return { 卡片數: cards.length, 標題有描述: cards.length === 1 && cards[0].textContent.includes('修介面'), 卡片裡的步驟: cards.reduce((n, c) => n + c.querySelectorAll('.sub > .tool').length, 0), 第一步出現次數: find('子代理第一步').length };
  });
  test('5 兩個子代理交錯', () => {
    use('x1', 'Bash', { command: 'echo 甲一' }, 'pA'); use('y1', 'Bash', { command: 'echo 乙一' }, 'pB'); use('x2', 'Bash', { command: 'echo 甲二' }, 'pA'); use('y2', 'Bash', { command: 'echo 乙二' }, 'pB');
    return { 卡片數: orphans().length, 各自的步驟: orphans().map((c) => [...c.querySelectorAll('.sub > .tool code.tgt')].map((n) => n.textContent.slice(5)).join('')).join('｜') };
  });
  test('6 結束後不轉圈', () => {
    const r = {}, run = () => document.querySelectorAll('.tool.running').length;
    use('e1', 'Bash', { command: 'echo' }, 'pE'); ev({ type: 'system', subtype: 'task_notification', tool_use_id: 'pE', status: 'completed', summary: '好了' }); r.通知完成後 = run();
    use('e2', 'Bash', { command: 'echo' }, 'pF'); ev({ type: 'system', subtype: 'background_tasks_changed', tasks: [] }); r.背景清單清空後 = run();
    use('e3', 'Bash', { command: 'echo' }, 'pG'); wb.flushQueued(); r.程序結束後 = run();
    use('e4', 'Bash', { command: 'echo' }, 'pG'); r.續用時會再轉 = run() > 0; wb.clear(); r.清掉後 = run();
    return r;
  });
  test('7 傳訊息給的名字', () => {
    const t = () => [...document.querySelectorAll('.tool')].map((n) => n.querySelector('.tool-sum').textContent);
    use('m1', 'SendMessage', { to: 'a53beda9999', message: 'hi' }); use('m2', 'SendMessage', { to: '副把手', message: 'hi' });
    const before = t();
    use('ag', 'Agent', { description: '修資料', prompt: 'x' }); res('ag', 'Async agent launched successfully.\nagentId: a53beda9999 (internal ID)');
    return { 查不到時: before[0], 聊天室名字: before[1], 學到之後: t()[0] };
  });
  test('8 指令高度上限', () => {
    three('h');
    const h0 = log().offsetHeight;
    use('q0', 'Bash', { command: 'echo 短' }, 'pQ'); const h1 = log().offsetHeight;
    use('q1', 'Bash', { command: long(200, '子代理') }, 'pQ'); const h2 = log().offsetHeight;
    res('q0', 'ok', 'pQ');
    wb.clear();
    use('k1', 'Bash', { command: long(200, '主聊天') });
    const cmd = document.querySelector('.tool.k-tool .cmd'), line = parseFloat(getComputedStyle(cmd).lineHeight);
    const r = { 子代理送200行主聊天多高: h2 - h1, 主聊天指令框行數: Math.round((cmd.offsetHeight - 16) / line), 跟著最新一行: cmd.scrollTop > 0 && cmd.scrollTop + cmd.clientHeight >= cmd.scrollHeight - 2 };
    const head = document.querySelector('.tool.k-tool .tool-h'); head.click(); head.click();
    const c2 = document.querySelector('.tool.k-tool .cmd'); r.自己點開看全部行數 = Math.round((c2.offsetHeight - 16) / line);
    use('k2', 'Bash', { command: 'echo 短指令' }); const c3 = [...document.querySelectorAll('.tool.k-tool .cmd')].pop(); r.短指令行數 = Math.round((c3.offsetHeight - 16) / line);
    return r;
  });
  test('9 已攤開的輪次在一輪結束後恢復', () => {
    use('z1', 'Bash', { command: 'echo 1' }); res('z1'); use('z2', 'Bash', { command: '結果遺失的指令' }); say('第一段', 't9');
    use('z3', 'Bash', { command: 'echo 3' }); res('z3'); use('z4', 'Bash', { command: 'echo 4' }); res('z4');
    ev({ type: 'result', subtype: 'success', is_error: false, duration_ms: 1000 });
    return { 收合的組: document.querySelectorAll('.grp.collapsed').length + '/' + document.querySelectorAll('.grp').length };
  });
  wb.clear(); wb.setBusy(false);
  return JSON.stringify(out, null, 1);
})()
"""#

    private static let cardStates = #"""
// 子代理卡的狀態（00.10.12 審查的兩條 should）。跟 情境.js 一樣用 跑.js 跑。
(() => {
  const out = {};
  const ev = (o) => wb.event(o);
  const use = (id, parent) => ({ type: 'assistant', parent_tool_use_id: parent || null, message: { id: 'm-' + id, role: 'assistant', content: [{ type: 'tool_use', id, name: 'Bash', input: { command: 'echo ' + id } }] } });
  const res = (id, parent) => ({ type: 'user', parent_tool_use_id: parent || null, message: { role: 'user', content: [{ type: 'tool_result', tool_use_id: id, content: 'ok' }] } });
  const agent = (id) => [{ type: 'user', message: { role: 'user', content: '開子代理' } },
    { type: 'assistant', message: { id: 'm-' + id, role: 'assistant', content: [{ type: 'tool_use', id, name: 'Agent', input: { description: '修介面', prompt: '去修' } }] } },
    { type: 'user', toolUseResult: { status: 'async_launched', agentId: 'a53beda1234', description: '修介面' }, message: { role: 'user', content: [{ type: 'tool_result', tool_use_id: id, content: 'Async agent launched. agentId: a53beda1234' }] } }];
  const note = (id, status) => ev({ type: 'system', subtype: 'task_notification', tool_use_id: id, status, summary: '結果' });
  const empty = () => ev({ type: 'system', subtype: 'background_tasks_changed', tasks: [] });
  const running = () => document.querySelectorAll('.tool.running').length;
  const states = () => [...document.querySelectorAll('.k-task')].map((n) => ['running', 'done', 'error', 'waiting', 'denied', 'stopped'].filter((s) => n.classList.contains(s)).join('+')).join();
  const test = (name, f) => { try { wb.clear(); out[name] = f(); } catch (e) { out[name] = '例外：' + e.message; } };

  test('1 閒置時往上補載，父卡在更早頁', () => {
    const r = {};
    wb.history([{ type: 'user', message: { role: 'user', content: '最近一頁' } }]);
    wb.historyPrepend([use('h1', 'pOld'), res('h1', 'pOld'), use('h2', 'pOld')], true);
    r.補載後在轉 = running(); r.狀態 = states();
    wb.historyPrepend(agent('pOld'), false);
    r.再補到父卡後在轉 = running(); r.卡片數 = document.querySelectorAll('.k-task').length; r.步驟數 = document.querySelectorAll('.k-task .sub > .tool').length;
    return r;
  });
  test('2 補載時正在跑的那張不受影響', () => {
    const r = {};
    wb.setBackgroundCount(1); ev(use('n1', 'pLive'));
    wb.historyPrepend([use('o1', 'pLive'), use('o2', 'pDone')], true);
    const live = document.querySelector('.k-task.running');
    r.還在轉的卡 = document.querySelectorAll('.k-task.running').length;
    r.還在轉的步驟 = [...live.querySelectorAll('.sub > .tool.running')].map((n) => n.textContent.includes('n1')).join();
    ev(use('n2', 'pDone')); r.續跑時會再轉 = document.querySelectorAll('.k-task.running').length;
    return r;
  });
  test('3 清單先清空，失敗通知後到', () => {
    const r = {};
    ev(use('f1', 'pF')); empty(); r.清空後 = states(); note('pF', 'failed'); r.失敗通知後 = states();
    empty(); wb.setBackgroundCount(0); r.再清空 = states();
    return r;
  });
  test('4 其他先後順序', () => {
    const r = {}, one = (name, f) => { wb.clear(); ev(use('g1', 'pG')); f(); r[name] = states(); };
    one('清空後說被停', () => { empty(); note('pG', 'stopped'); });
    one('清空後說完成', () => { empty(); note('pG', 'completed'); });
    one('一輪結束後說失敗', () => { ev({ type: 'result', subtype: 'success', is_error: false, duration_ms: 1 }); note('pG', 'failed'); });
    one('先失敗後清空', () => { note('pG', 'failed'); empty(); });
    one('失敗後又續跑', () => { empty(); note('pG', 'failed'); wb.setBackgroundCount(1); ev(use('g2', 'pG')); });
    return r;
  });
  test('5 失敗後才補載到原本的卡', () => {
    ev(use('k1', 'pK')); empty(); note('pK', 'failed');
    wb.historyPrepend(agent('pK'), false);
    return { 卡片數: document.querySelectorAll('.k-task').length, 狀態: states() };
  });
  wb.clear();
  return JSON.stringify(out, null, 1);
})()
"""#

    private static let grouping = #"""
// 連續的子代理卡合成一組。跟 重現-聊天收合/情境.js 一樣用 跑.js 跑。
(() => {
  const out = {};
  const ev = (o) => wb.event(o);
  const use = (id, parent, name, input) => ({ type: 'assistant', parent_tool_use_id: parent || null, message: { id: 'm-' + id, role: 'assistant', content: [{ type: 'tool_use', id, name: name || 'Bash', input: input || { command: 'echo ' + id } }] } });
  const say = (t) => ({ type: 'assistant', parent_tool_use_id: null, message: { id: 'm-' + t, role: 'assistant', content: [{ type: 'text', text: t }] } });
  const user = (t) => ({ type: 'user', message: { role: 'user', content: t } });
  const spawn = (n, from) => { for (let i = from || 1; i <= n; i++) ev(use('s' + i, 'p' + i)); };
  const note = (i, status) => ev({ type: 'system', subtype: 'task_notification', tool_use_id: 'p' + i, status });
  const note2 = (status) => ev({ type: 'system', subtype: 'task_notification', tool_use_id: 'p', status });
  const ask = (id, tool, input) => ev({ type: 'control_request', request_id: 'r-' + id, request: { subtype: 'can_use_tool', tool_name: tool || 'Bash', tool_use_id: id, input: input || { command: 'x' } } });
  const groups = () => [...document.querySelectorAll('.agents')];
  const vis = (n) => !!n && n.getClientRects().length > 0;
  // 看得到的列，照畫面上下順序，寫出第一步的編號
  const rows = (g) => [...g.querySelectorAll(':scope > .tool')].filter(vis).sort((a, b) => a.getBoundingClientRect().top - b.getBoundingClientRect().top).map((n) => (n.querySelector('.sub .tgt') || {}).textContent.replace('echo s', '')).join('');
  const more = (g) => { const b = g.querySelector('.agents-more'); return vis(b) ? b.textContent : ''; };
  const brace = (g) => vis(g.querySelector('.brace'));
  const H = (g) => Math.round(g.getBoundingClientRect().height);
  const test = (name, f) => { try { wb.clear(); wb.setBackgroundCount(9); out[name] = f(); } catch (e) { out[name] = '例外：' + e.message; } };

  test('1 張數與高度', () => {
    const r = {};
    spawn(1); let g = groups()[0]; const one = H(g) + parseFloat(getComputedStyle(g).marginBottom); r.一張有括號 = brace(g);
    spawn(2, 2); r.兩張有括號 = brace(groups()[0]);
    spawn(4, 3); g = groups()[0]; r.組數 = groups().length; r.四張 = rows(g); r.四張在兩張原高內 = H(g) <= one * 2;
    spawn(6, 5); r.六張 = rows(g) + '|' + more(g); r.六張約兩張原高 = H(g) <= one * 2 + 6;
    return r;
  });
  test('2 做完的往後、點開看全部', () => {
    const r = {}; spawn(6); const g = groups()[0], h = H(g);
    note(1, 'completed'); note(2, 'failed'); r.執行中在前 = rows(g) + '|' + more(g); r.高度沒變 = H(g) === h;
    g.querySelector('.agents-more').click(); r.點開 = rows(g) + '|' + more(g);
    g.querySelector('.agents-more').click(); r.再收 = rows(g) + '|' + more(g);
    for (const i of [3, 4, 5, 6]) note(i, 'completed'); r.全做完 = rows(g) + '|' + more(g);
    return r;
  });
  test('3 等你的一定看得到', () => {
    const r = {}; spawn(6); const g = groups()[0];
    ask('s6'); r.第六張等允許 = rows(g); r.字 = g.querySelector('.needs .tool-meta').textContent; r.核准卡看得到 = vis(document.querySelector('.perm.pending button.primary'));
    ev(use('s7', 'p7')); r.等的時候又多一張 = groups().length + '組' + rows(g);
    document.querySelector('.perm.pending button.primary').click(); r.允許後 = rows(g) + '|' + g.querySelectorAll('.needs').length;
    const q = { questions: [{ question: '選？', header: '選', options: [{ label: '甲' }, { label: '乙' }] }] };
    ev(use('q5', 'p5', 'AskUserQuestion', q)); ask('q5', 'AskUserQuestion', q); r.第五張提問 = rows(g)[0] + g.querySelector('.needs .tool-meta').textContent; r.提問卡看得到 = vis(document.querySelector('.ask.pending .opt'));
    wb.clear(); wb.setBackgroundCount(9); spawn(6); for (let i = 1; i <= 6; i++) ask('s' + i); r.六張都在等 = rows(groups()[0]) + '|' + more(groups()[0]);
    return r;
  });
  test('4 展開一張', () => {
    const r = {}; spawn(6); const g = groups()[0], c = g.querySelectorAll(':scope > .tool')[3], h = H(g), b = () => Math.round(g.querySelector('.brace').getBoundingClientRect().height);
    const b0 = b(); c.querySelector('.tool-h').click(); r.括號跟著長 = b() - b0 === H(g) - h && H(g) > h;
    note(4, 'completed'); r.做完仍看得到 = rows(g).includes('4'); return r;
  });
  test('5 中間有別的內容就分開', () => {
    spawn(2); wb.localUser({ text: '插一句', uuid: 'u' }); spawn(4, 3); return { 各組: groups().map(rows).join('/') };
  });
  test('6 重新載入與往上補載', () => {
    const r = {}, step = (i) => use('s' + i, 'p' + i);
    wb.history([step(3), step(4)]); r.載入 = groups().map(rows).join('/');
    wb.historyPrepend([user('更早的'), say('好'), step(1), step(2)], true); r.補載 = groups().map(rows).join('/');
    ev(use('s5', 'p5')); r.再新增 = groups().map(rows).join('/') + more(groups()[0]);
    wb.historyPrepend([{ type: 'assistant', message: { id: 'ma', role: 'assistant', content: [{ type: 'tool_use', id: 'p2', name: 'Agent', input: { description: '第二件', prompt: 'x' } }] } }], false);
    r.原本的卡回來後 = groups().map(rows).join('/'); r.卡片總數 = document.querySelectorAll('.k-task').length;
    wb.history([step(3), step(4)]); r.重新載入 = groups().map(rows).join('/');
    return r;
  });
  test('7 背景工作那行', () => {
    const r = {}, gap = () => { const b = document.querySelector('.bg-line').getBoundingClientRect(), g = groups()[0].getBoundingClientRect(); return Math.round(b.top - g.bottom); };
    const left = (n) => { const g = document.createRange(); g.selectNodeContents(n); return g.getBoundingClientRect().left; };
    const even = () => Math.abs(left(document.querySelector('.bg-line')) - left(groups()[0].querySelector('.tool-sum > .verb'))) <= 0.5;
    spawn(1); r.一張 = gap(); r.一張對齊 = even(); spawn(4, 2); r.四張 = gap(); r.四張對齊 = even(); ask('s2'); r.隔著核准卡對齊 = even(); r.隔著核准卡 = gap() > 60;
    document.querySelector('.perm.pending button.primary').click(); r.允許後 = gap(); return r;
  });
  test('8 正在做什麼', () => {
    const say = (input) => { wb.clear(); wb.setBackgroundCount(1); ev(use('t', 'p', 'Bash', input)); return document.querySelector('.agents > .tool > .tool-h > .tool-meta').textContent; };
    return { 有說明: say({ command: 'cd /a && ls', description: '列出資料夾' }), 去掉前綴: [{ command: 'cd "/Users/you/a b/c" && git status --short' }, { command: 'R="/Users/you/x y"; W=$(git rev-parse HEAD)\nls "$R"' }, { command: 'export A=1; set -e\n# 說明\ncd /x || exit 1; swift test' }, { command: 'A=1 B=2 make test' }].map(say).join('|'),
      不亂刪: [{ command: 'cd /只有這句' }, { command: 'git log && cd /x' }].map(say).join('|') };
  });
  // 子代理步驟：一頁一頁往上補載後，順序由舊到新、摘要的步驟數等於看得到的數量、「正在做什麼」是最新那步
  const step = (i, pid) => use('s' + i, pid || 'p');
  const parent = (id) => ({ type: 'assistant', message: { id: 'm-' + id, role: 'assistant', content: [{ type: 'tool_use', id, name: 'Agent', input: { description: '父卡', prompt: 'x' } }] } });
  const inside = (c) => [...c.querySelectorAll('.sub > .tool > .tool-h .tgt')].map((n) => n.textContent.replace('echo s', '')).join('');
  const card = () => document.querySelector('.k-task'), meta = () => card().querySelector(':scope > .tool-h > .tool-meta').textContent;
  test('9 父卡與較早步驟同一頁', () => {
    const r = {}; wb.history([step(3), step(4)]);
    wb.historyPrepend([parent('p'), step(1), step(2)], false);
    r.步驟 = inside(card()); r.摘要 = meta(); r.卡片數 = document.querySelectorAll('.k-task').length;
    ev(step(5)); r.之後新的 = inside(card()); note2('completed'); r.結束後摘要 = meta(); return r;
  });
  test('10 分頁補載：先新後舊', () => {
    const r = {}; wb.history([user('最近一頁')]); ev(step(5)); r.正在做 = meta();
    wb.historyPrepend([step(3), { type: 'assistant', parent_tool_use_id: 'p', message: { id: 'mt', role: 'assistant', content: [{ type: 'text', text: '中間說明' }] } }, step(4)], true);
    r.第一次補載 = inside(card()); r.正在做的還是最新 = meta();
    const kids = [...card().querySelector('.sub').children]; r.說明的位置 = kids.findIndex((n) => n.classList.contains('md'));
    wb.historyPrepend([step(2)], true); r.第二次補載 = inside(card());
    wb.historyPrepend([parent('p'), step(1)], false); r.補到父卡 = inside(card()); r.父卡正在做 = meta();
    ev(step(6)); r.再有新的 = inside(card()) + '|' + meta();
    note2('completed'); r.結束後摘要 = meta(); return r;
  });
  test('11 展開著補載不跳', () => {
    for (let i = 0; i < 40; i++) wb.localUser({ text: '前面第 ' + i + ' 句', uuid: 'a' + i });
    ev(step(9)); card().querySelector('.tool-h').click();
    for (let i = 0; i < 40; i++) wb.localUser({ text: '後面第 ' + i + ' 句', uuid: 'b' + i });
    wb.scrollEdge(false); const sc = document.scrollingElement; sc.scrollTop = sc.scrollHeight / 2 + 700; sc.dispatchEvent(new Event('scroll'));
    const mark = [...document.querySelectorAll('.turn.user')].find((n) => n.getBoundingClientRect().top > 50), t0 = mark.getBoundingClientRect().top;
    wb.historyPrepend([step(1), step(2), step(3), step(4), user('更早')], false);
    return { 卡片在畫面上方: card().getBoundingClientRect().top < 0, 移動: Math.abs(mark.getBoundingClientRect().top - t0) <= 1, 步驟: inside(card()) };
  });
  test('12 題目壞掉的提問也標出來', () => {
    spawn(6); ev(use('q6', 'p6', 'AskUserQuestion', { questions: '壞掉' })); ask('q6', 'AskUserQuestion', { questions: '壞掉' });
    return { 第一列: rows(groups()[0])[0], 有標: groups()[0].querySelectorAll('.needs').length };
  });
  // 主對話的提問接在子代理卡後面：等你回答時背景工作那行對齊「子代理」，不等了就回到原位。子代理問的，那張卡的「等你回覆」也要跟著拿掉
  test('13 提問結束等待', () => {
    const q = { questions: [{ question: '選？', header: '選', options: [{ label: '甲' }, { label: '乙' }] }] };
    const pad = () => getComputedStyle(document.querySelector('.bg-line')).paddingLeft, click = (s) => document.querySelector('.ask.pending ' + s).click();
    const ends = { 略過: () => click('.btns .ghost'), 送出: () => { click('.opt'); click('.btns .primary'); }, 外部解除: () => wb.permissionResolved('r-q', '已處理') };
    const r = {};
    for (const k in ends) {
      const seen = [];
      for (const parent of [null, 'p1']) {
        wb.clear(); wb.setBackgroundCount(9); spawn(2); ev(use('q', parent, 'AskUserQuestion', q)); ask('q', 'AskUserQuestion', q);
        const now = () => parent ? document.querySelectorAll('.agents .needs').length : pad();
        const before = now(); ends[k](); seen.push(before + '→' + now());
      }
      r[k] = seen.join('、');
    }
    return r;
  });
  wb.clear();
  return JSON.stringify(out, null, 1);
})()
"""#
}
