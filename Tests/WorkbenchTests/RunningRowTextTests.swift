import Foundation
import XCTest
@testable import Workbench

/// 右欄「正在跑」每一列寫什麼、標題數字、等核准與排隊的判斷
final class RunningRowTextTests: XCTestCase {
    private func agent(_ text: String = "修介面", tag: String? = nil) -> RunningItem {
        RunningItem(id: "a", text: text, since: Date(), background: true, kind: "agent", tag: tag)
    }

    func testGistDropsAssignmentsAndCd() {
        for (command, want) in [
            (#"cd "/Users/you/a b/c" && git status --short"#, "git status --short"),
            ("R=\"/Users/you/x y\"; W=$(git rev-parse HEAD)\nls \"$R\"", #"ls "$R""#),
            ("export A=1; set -e\n# 說明\ncd /x || exit 1; swift test", "swift test"),
            ("A=1 B=2 make test", "make test"),
            ("cd /只有這句", "cd /只有這句"),
            ("git log && cd /x", "git log && cd /x"),
            ("X=1", "X=1"), ("", ""), ("&& ;", "&& ;"), ("cd 'x", "cd 'x"),
        ] { XCTAssertEqual(RunningActivityProgress.gist(command), want) }
        let start = Date()
        _ = RunningActivityProgress.gist("cd " + String(repeating: "a|", count: 200_000))
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
    }

    func testAgentRowShowsOnlyWhatIsKnown() {
        XCTAssertEqual(RunningRowText.make(agent(), progress: nil, approvals: []), RunningRowText(name: "修介面", state: "執行中"))
        var p = RunningActivityProgress.Snapshot(line: "編譯並看錯誤", kind: "tool", stale: false, staleMinutes: nil, openTools: ["t1": "編譯並看錯誤"])
        XCTAssertEqual(RunningRowText.make(agent(), progress: p, approvals: []), RunningRowText(name: "修介面", detail: "編譯並看錯誤"))
        XCTAssertEqual(RunningRowText.make(agent(), progress: p, approvals: ["t1"]), RunningRowText(name: "修介面", state: "等你核准", needsYou: true, detail: "編譯並看錯誤"))
        p.queuedForBuild = true
        XCTAssertEqual(RunningRowText.make(agent(), progress: p, approvals: []).state, "排隊等編譯")
        p.stale = true; p.staleMinutes = 12
        XCTAssertEqual(RunningRowText.make(agent(), progress: p, approvals: []).detail, "12 分鐘沒新動靜 · 編譯並看錯誤")
    }

    func testCommandRowPrefersDescription() {
        func bash(_ text: String, command: String? = nil, title: String? = nil, background: Bool) -> RunningRowText {
            RunningRowText.make(RunningItem(id: "b", text: text, since: Date(), background: background, kind: "bash", command: command, title: title), progress: nil, approvals: [])
        }
        XCTAssertEqual(bash("cd /a && swift test", title: "跑測試", background: false), RunningRowText(name: "跑測試", detail: "swift test", detailHelp: "cd /a && swift test"))
        XCTAssertEqual(bash("cd /a && swift test", background: false), RunningRowText(name: "swift test"))
        XCTAssertEqual(bash("下載模型", command: "cd /tmp && curl -O x", background: true), RunningRowText(name: "下載模型", detail: "curl -O x", detailHelp: "cd /tmp && curl -O x"))
        XCTAssertEqual(bash("cd /tmp && curl…", command: "cd /tmp && curl -O x", background: true), RunningRowText(name: "curl -O x"))
    }

    func testModelIsOnlyShownWhenDifferent() {
        XCTAssertNil(SessionActivity.subagentModel(nil))
        XCTAssertNil(SessionActivity.subagentModel("inherit"))
        XCTAssertNil(RunningRowText.modelTag(nil, parent: "Opus 5.6"))
        XCTAssertNil(RunningRowText.modelTag("Claude Opus 5.6", parent: "Opus 5.6"))
        XCTAssertEqual(RunningRowText.modelTag("Sonnet 5.6", parent: "Opus 5.6"), "Sonnet 5.6")
        // 模型同名、工具不同：主對話是 Claude Code，agy 也跑同一個模型
        XCTAssertEqual(RunningRowText.modelTag("agy Claude Sonnet 5.6", parent: "Sonnet 5.6"), "agy Claude Sonnet 5.6")
        XCTAssertNil(RunningRowText.modelTag("agy Gemini 4 Neon", parent: "Gemini 4 Neon"), "Gemini 聊天室本來就是 agy 跑的")
        XCTAssertEqual(RunningRowText.modelTag("Gemini 4 Neon", parent: "Gemini 4 Neon"), "Gemini 4 Neon", "agy 聊天室裡用 gemfree 跑同名模型：不是 agy，要寫")
        XCTAssertNil(RunningRowText.modelTag("Copilot", parent: "Copilot")); XCTAssertNil(RunningRowText.modelTag("怪模型", parent: "怪模型"))
    }

    /// 四個背景子代理各跑一個指令：右欄是 4 件，不是 8 件。主對話自己的指令照列
    func testCommandsInsideSubagentsAreNotListedTwice() {
        let a = SessionActivity(), id = UUID()
        func see(_ o: [String: Any]) { a.observe(o, conversation: id, directory: nil) }
        func use(_ tool: String, _ name: String, _ input: [String: Any], in parent: String?) {
            see(["type": "assistant", "parent_tool_use_id": parent ?? NSNull(), "message": ["content": [["type": "tool_use", "id": tool, "name": name, "input": input]]]])
        }
        func back(_ tool: String) { see(["type": "user", "message": ["content": [["type": "tool_result", "tool_use_id": tool]]]]) }
        see(["type": "system", "subtype": "background_tasks_changed", "tasks": (1...4).map { ["task_id": "a\($0)", "tool_use_id": "p\($0)", "task_type": "local_agent", "description": "第 \($0) 件"] }])
        for i in 1...4 { use("s\(i)", "Bash", ["command": "echo \(i)"], in: "p\(i)") }
        XCTAssertEqual(a.running(id).map(\.id), ["a1", "a2", "a3", "a4"])
        use("m", "Bash", ["command": "ls"], in: nil)
        XCTAssertEqual(a.running(id).map(\.id), ["m", "a1", "a2", "a3", "a4"])

        // 前景子代理：沒有紀錄檔可讀，用事件寫在它自己那一列；等核准也標在那一列
        a.clear(id)
        see(["type": "system", "subtype": "background_tasks_changed", "tasks": [[String: Any]]()])
        use("p", "Agent", ["description": "修介面"], in: nil)
        func row() -> RunningRowText? { a.running(id).first.map { RunningRowText.make($0, progress: nil, approvals: a.approvals(id)) } }
        XCTAssertEqual(row(), RunningRowText(name: "修介面", state: "執行中"))
        use("x", "Edit", ["file_path": "/a/b.swift"], in: "p"); use("y", "Bash", ["command": "cd /x && make test"], in: "p")
        XCTAssertEqual(a.running(id).map(\.id), ["p"])
        XCTAssertEqual(row(), RunningRowText(name: "修介面", detail: "make test"))
        see(["type": "control_request", "request_id": "r", "request": ["subtype": "can_use_tool", "tool_use_id": "x"]])
        XCTAssertEqual(row(), RunningRowText(name: "修介面", state: "等你核准", needsYou: true, detail: "編輯 b.swift"))
        back("x"); XCTAssertEqual(row()?.needsYou, false)
        back("p"); XCTAssertEqual(a.running(id).count, 0)

        // 認不出是哪個子代理的（清單還沒到）：照舊列出來，不能憑空消失
        use("z", "Bash", ["command": "ls"], in: "不認得")
        XCTAssertEqual(a.running(id).map(\.id), ["agent-不認得"])
        XCTAssertEqual(row()?.detail, "ls")
    }

    /// 餵事件給一個聊天室，看右欄列出什麼
    private final class Feed {
        let a = SessionActivity(), id = UUID()
        var stopTask: ((String) -> Void)?
        func see(_ o: [String: Any]) { a.observe(o, conversation: id, directory: nil) }
        func use(_ tool: String, _ name: String, _ input: [String: Any], in parent: String? = nil) {
            see(["type": "assistant", "parent_tool_use_id": parent ?? NSNull(), "message": ["content": [["type": "tool_use", "id": tool, "name": name, "input": input]]]])
        }
        func bash(_ tool: String, _ command: String, in parent: String? = nil) { use(tool, "Bash", ["command": command], in: parent) }
        func back(_ tool: String, launched agent: String? = nil) {
            var o: [String: Any] = ["type": "user", "message": ["content": [["type": "tool_result", "tool_use_id": tool]]]]
            if let agent { o["tool_use_result"] = ["isAsync": true, "status": "async_launched", "agentId": agent] }
            see(o)
        }
        /// 背景清單：編號、派它的工具（nil＝事件沒寫）
        func background(_ list: [(String, String?)]) {
            see(["type": "system", "subtype": "background_tasks_changed", "tasks": list.map { t, tool -> [String: Any] in
                var o: [String: Any] = ["task_id": t, "task_type": "local_agent", "description": "背景 \(t)"]
                if let tool { o["tool_use_id"] = tool }
                return o
            }])
        }
        func ask(_ tool: String) { see(["type": "control_request", "request_id": "r-" + tool, "request": ["subtype": "can_use_tool", "tool_use_id": tool]]) }
        var ids: [String] { a.running(id).map(\.id) }
        func row(_ item: String) -> RunningRowText? { a.running(id).first { $0.id == item }.map { RunningRowText.make($0, progress: nil, approvals: a.approvals(id)) } }
        /// 掃到的程序：pid、指令、在哪一次 Bash 裡（shell 的 pid 與整段指令；nil＝被收養的）、派工工具寫的工作種類
        func scan(_ found: [(Int32, String, (Int32, String)?, String?)], started: Date? = nil, shellStarted: Date = Date()) {
            a.register(id, pid: { 4242 }, stopTask: stopTask)
            a.applyScanResults([4242: found.map { pid, command, shell, job in
                let text = shell.flatMap { ProcessScan.shellKey(["/bin/zsh", "-c", "source /x.sh || true && eval '\($0.1.replacingOccurrences(of: "'", with: "'\"'\"'"))' < /dev/null && pwd -P >| /tmp/cwd"]) }
                return ScannedProcess(pid: pid, command: command, started: started ?? Date(timeIntervalSince1970: Double(pid)), shell: text.map { .init(pid: shell!.0, started: shellStarted, key: $0) }, job: job)
            }], owners: [4242: id])
        }
        deinit { a.unregister(id) }
    }

    /// 有別的背景子代理在跑時，認不出歸屬的指令照舊列出，不能消失；之後認出來了就收進它那一列
    func testUnknownOwnerIsListedEvenWithOtherBackgroundAgents() {
        let f = Feed()
        f.background([("a1", "p1")])
        f.bash("s", "ls", in: "p2")
        XCTAssertEqual(f.ids, ["agent-p2", "a1"]); XCTAssertEqual(f.row("agent-p2"), RunningRowText(name: "子代理", detail: "ls"))
        XCTAssertEqual(f.row("a1"), RunningRowText(name: "背景 a1", state: "執行中"), "不能算到別人那一列")
        f.background([("a1", "p1"), ("a2", "p2")])
        XCTAssertEqual(f.ids, ["a1", "a2"])
        XCTAssertEqual(f.row("a2")?.detail, "ls")
        f.back("s"); XCTAssertEqual(f.ids, ["a1", "a2"])
    }

    /// 找不到上層的子代理：讀檔、改檔也看得到，一個子代理固定一列，不會每一步閃一次；停下來一陣子就收掉
    func testOrphanAgentKeepsOneRowForReadsAndEdits() {
        let f = Feed()
        XCTAssertFalse(f.a.hasAnyActive)
        for i in 0..<20 {
            f.use("r\(i)", i % 2 == 0 ? "Read" : "Edit", ["file_path": "/x/\(i).swift"], in: "p")
            XCTAssertEqual(f.ids, ["agent-p"])
            XCTAssertEqual(f.row("agent-p"), RunningRowText(name: "子代理", detail: (i % 2 == 0 ? "讀取" : "編輯") + " \(i).swift"))
            f.back("r\(i)")
            XCTAssertEqual(f.ids, ["agent-p"], "兩步之間那一列要留著")
        }
        XCTAssertTrue(f.a.hasAnyActive); XCTAssertEqual(f.a.activeIDs, [f.id])
        let since = f.a.running(f.id).first?.since
        f.bash("b", "swift test", in: "p"); f.ask("b")
        XCTAssertEqual(f.ids, ["agent-p"]); XCTAssertEqual(f.a.running(f.id).first?.since, since, "時間從它的第一步算")
        XCTAssertEqual(f.row("agent-p"), RunningRowText(name: "子代理", state: "等你核准", needsYou: true, detail: "swift test"))
        // 還在跑的不能收；做完還要等一下才收
        f.a.expireOrphans(f.id, now: Date().addingTimeInterval(3600)); XCTAssertEqual(f.ids, ["agent-p"])
        f.back("b")
        f.a.expireOrphans(f.id, now: Date().addingTimeInterval(SessionActivity.orphanLinger - 5)); XCTAssertEqual(f.ids, ["agent-p"])
        f.a.expireOrphans(f.id, now: Date().addingTimeInterval(SessionActivity.orphanLinger + 5)); XCTAssertEqual(f.ids, [])
        XCTAssertFalse(f.a.hasAnyActive)

        // 兩個找不到上層的各一列；認得的不受影響、也不會被收掉；後來認出來就併進它那一列
        f.background([("a1", "p1")])
        for p in ["p", "q", "p1"] { f.use("e-" + p, "Edit", ["file_path": "/x/\(p).swift"], in: p); f.back("e-" + p) }
        XCTAssertEqual(f.ids, ["agent-p", "agent-q", "a1"])
        f.background([("a1", "p1"), ("a2", "q")]); XCTAssertEqual(f.ids, ["agent-p", "a1", "a2"])
        XCTAssertEqual(f.row("a2")?.detail, "編輯 q.swift")
        f.a.expireOrphans(f.id, now: Date().addingTimeInterval(3600))
        XCTAssertEqual(f.ids, ["a1", "a2"]); XCTAssertEqual(f.row("a1")?.detail, "編輯 p1.swift")
        // 主對話這一輪結束，找不到上層的一起收
        f.use("z", "Read", ["file_path": "/x/z"], in: "p"); f.see(["type": "result"]); XCTAssertEqual(f.ids, ["a1", "a2"])
    }

    /// 清單沒寫是哪次工具派的，也能從「已轉到背景」的結果或 task_started 知道
    func testOwnerIsLearnedFromLaunchResultAndTaskStarted() {
        let f = Feed()
        f.use("p1", "Agent", ["description": "背景 a1"]); f.back("p1", launched: "a1")
        f.bash("s1", "ls", in: "p1")
        f.see(["type": "system", "subtype": "task_started", "task_id": "a2", "tool_use_id": "p2"])
        f.background([("a1", nil), ("a2", nil)])
        f.bash("s2", "pwd", in: "p2")
        XCTAssertEqual(f.ids, ["a1", "a2"])
        XCTAssertEqual(f.row("a1")?.detail, "ls"); XCTAssertEqual(f.row("a2")?.detail, "pwd")
        // 背景子代理結束：沒等到結果的指令一起收掉。主對話這一輪結束不影響還在跑的
        f.see(["type": "result"]); XCTAssertEqual(f.row("a1")?.detail, "ls")
        f.background([("a2", nil)]); XCTAssertEqual(f.ids, ["a2"])
        f.a.clear(f.id); XCTAssertTrue(f.ids.isEmpty); XCTAssertFalse(f.a.hasAnyActive)
    }

    /// 子代理再開子代理：算到看得到的最外層那列，等核准也標在那裡；別的背景子代理在不在都一樣
    func testNestedAgentsCountOnTheOutermostRow() {
        for others in [[], [("a9", "p9")]] as [[(String, String?)]] {
            let f = Feed(), extra = others.map(\.0)
            f.background(others)
            f.use("pA", "Agent", ["description": "外層"])
            f.use("pB", "Agent", ["description": "內層"], in: "pA"); f.use("pC", "Agent", ["description": "再內層"], in: "pB")
            f.bash("s", "swift test", in: "pC")
            XCTAssertEqual(f.ids, ["pA"] + extra)
            XCTAssertEqual(f.row("pA")?.detail, "swift test")
            f.ask("s")
            XCTAssertEqual(f.row("pA"), RunningRowText(name: "外層", state: "等你核准", needsYou: true, detail: "swift test"))
            f.back("s"); f.back("pC"); f.back("pB")
            XCTAssertEqual(f.row("pA")?.needsYou, false)
            f.back("pA"); XCTAssertEqual(f.ids, extra)
        }
        // 背景子代理開的也一樣
        let f = Feed()
        f.background([("a1", "p1")])
        f.use("pB", "Agent", ["description": "內層"], in: "p1"); f.bash("s", "ls", in: "pB"); f.ask("s")
        XCTAssertEqual(f.ids, ["a1"])
        XCTAssertEqual(f.row("a1"), RunningRowText(name: "背景 a1", state: "等你核准", needsYou: true, detail: "ls"))
    }

    /// 讀不到進度檔的背景子代理：正在做什麼、等核准，用事件寫
    func testBackgroundAgentWithoutProgressFileShowsStepAndApproval() {
        let f = Feed()
        f.background([("a1", "p1"), ("a2", "p2")])
        f.use("e", "Edit", ["file_path": "/a/b.swift"], in: "p2")
        XCTAssertEqual(f.row("a2"), RunningRowText(name: "背景 a2", detail: "編輯 b.swift"))
        f.ask("e")
        XCTAssertEqual(f.row("a2"), RunningRowText(name: "背景 a2", state: "等你核准", needsYou: true, detail: "編輯 b.swift"))
        XCTAssertEqual(f.row("a1"), RunningRowText(name: "背景 a1", state: "執行中"), "只有它在等")
    }

    /// 後開的先結束：退回還在跑的那一步；都做完就留最後一步
    func testStepFallsBackToTheOneStillRunning() {
        let f = Feed()
        f.use("p", "Agent", ["description": "修介面"])
        f.bash("t1", "swift test", in: "p"); f.use("t2", "Read", ["file_path": "/x/b.swift"], in: "p")
        XCTAssertEqual(f.row("p")?.detail, "讀取 b.swift")
        f.back("t2"); XCTAssertEqual(f.row("p")?.detail, "swift test")
        f.back("t1"); XCTAssertNotNil(f.row("p")?.detail)
    }

    /// 掃到的外部程序不猜是哪個子代理的：另列一列、停的就是它自己。
    /// 審查第 2 輪的情況：主對話用 & 丟出去一個 codex，子代理的 codex 還沒跑起來，兩個指令很像
    func testScannedProcessIsNeverGuessedIntoAnAgentRow() throws {
        for inner in ["sleep 30 && codex exec -m gpt-6.3-astra '任務乙'", "codex exec -m gpt-6.3-astra 任務甲"] {
            let f = Feed()
            f.background([("a1", "p1"), ("a2", "p2")])
            f.bash("s1", inner, in: "p1"); f.bash("s2", inner, in: "p2")
            f.scan([(2_000_000_001, "codex exec -m gpt-6.3-astra 任務甲", nil, nil)])
            let rows = f.a.running(f.id)
            XCTAssertEqual(rows.map { $0.pid != nil }, [false, false, true])
            XCTAssertEqual(rows.map(f.a.canStop), [false, false, true], "子代理那一列停不到不確定是它的程序")
        }
    }

    /// 背景子代理裡的前景子代理中斷了，沒等到結果的步驟要收掉，不能一直蓋在外層那一列
    func testStepsOfFinishedInnerAgentAreDropped() {
        let f = Feed()
        f.background([("a1", "p1")])
        f.use("pB", "Agent", ["description": "內層"], in: "p1"); f.bash("s1", "swift test", in: "pB"); f.ask("s1")
        XCTAssertEqual(f.row("a1")?.needsYou, true)
        f.back("pB")
        XCTAssertEqual(f.row("a1"), RunningRowText(name: "背景 a1", detail: "子代理 內層"))
        f.bash("s2", "git status", in: "p1")
        XCTAssertEqual(f.row("a1")?.detail, "git status")
        // 反過來：外層結束了，它派到背景的內層還在跑，步驟要留著
        let g = Feed()
        g.use("pA", "Agent", ["description": "外層"])
        g.use("pX", "Agent", ["description": "背景 x1"], in: "pA"); g.back("pX", launched: "x1"); g.background([("x1", nil)])
        g.bash("s", "make", in: "pX"); g.back("pA")
        XCTAssertEqual(g.ids, ["x1"]); XCTAssertEqual(g.row("x1")?.detail, "make")
    }

    /// 總指揮用派工工具交給 agy：一件一列，主字是白話說明，第二行寫模型與在做什麼，不出現派工內容
    func testDispatchedJobIsOneReadableRow() throws {
        let f = Feed(), secret = "派工內容不該出現"
        let command = "~/toolchain/workflow/codenv-agy review /x/材料 change.diff --model carbon <<'EOF'\n\(secret)\nEOF"
        f.use("t", "Bash", ["command": command, "description": "agy（Carbon）核對手機版", "run_in_background": true])
        f.see(["type": "user", "message": ["content": [["type": "tool_result", "tool_use_id": "t"]]], "tool_use_result": ["backgroundTaskId": "b1"]])
        f.see(["type": "system", "subtype": "background_tasks_changed", "tasks": [["task_id": "b1", "task_type": "local_bash", "description": "agy（Carbon）核對手機版"]]])
        XCTAssertEqual(f.ids, ["b1"])
        XCTAssertEqual(f.a.running(f.id).first?.tag, "agy Gemini 4 Carbon")
        f.scan([(2_000_000_001, "agy --model gemini-4-carbon-high --sandbox --print-timeout 15m -p=\(secret)", (11, command), "審查")])
        XCTAssertEqual(f.ids, ["b1"], "底下包幾層都只有一列")
        XCTAssertEqual(f.a.running(f.id).first?.tag, "agy Gemini 4 Carbon・high")
        XCTAssertEqual(f.row("b1"), RunningRowText(name: "agy（Carbon）核對手機版", detail: "審查"), "滑鼠停留也不能露出派工內容")
        XCTAssertTrue(f.a.canStop(try XCTUnwrap(f.a.running(f.id).first)))

        // 同一次 Bash 裡同時開兩個：還是一件；模型不同就不寫哪個
        f.scan([(2_000_000_001, "agy --model gemini-4-carbon-high -p=x", (11, command), "審查"), (2_000_000_002, "codex exec -m gpt-6.3-astra", (11, command), "審查")])
        XCTAssertEqual(f.ids, ["b1"]); XCTAssertNil(f.a.running(f.id).first?.tag)
    }

    /// 同一句說明用在不同的指令上：背景清單只有說明，要靠編號找回是哪一段指令
    func testRepeatedDescriptionStillFindsItsOwnCommand() {
        let f = Feed()
        for (t, b, model) in [("t1", "b1", "neon"), ("t2", "b2", "carbon")] {
            f.use(t, "Bash", ["command": "codenv-agy review /\(t) a.diff --model \(model)", "description": "交 agy 審查", "run_in_background": true])
            f.see(["type": "user", "message": ["content": [["type": "tool_result", "tool_use_id": t]]], "tool_use_result": ["backgroundTaskId": b]])
        }
        f.see(["type": "system", "subtype": "background_tasks_changed", "tasks": ["b1", "b2"].map { ["task_id": $0, "task_type": "local_bash", "description": "交 agy 審查"] }])
        f.scan([(2_000_000_002, "agy --model gemini-4-carbon-high", (12, "codenv-agy review /t2 a.diff --model carbon"), "審查"), (2_000_000_001, "agy --model gemini-4-neon-high", (11, "codenv-agy review /t1 a.diff --model neon"), "審查")])
        XCTAssertEqual(f.ids, ["b1", "b2"])
        XCTAssertEqual(f.a.running(f.id).map(\.tag), ["agy Gemini 4 Neon・high", "agy Gemini 4 Carbon・high"])
        XCTAssertEqual(f.row("b2")?.detail, "審查")
    }

    /// 子代理自己用派工工具：併在子代理那一列，✕ 停得到
    func testDispatchInsideAgentStaysOnItsRow() {
        let f = Feed(), command = "codenv-codex work /x <<'T'\n內容\nT"
        f.background([("a1", "p1")])
        f.use("s", "Bash", ["command": command, "description": "交 Codex 修後端"], in: "p1")
        f.scan([(2_000_000_001, "codex exec -m gpt-6.3-astra", (11, command), "寫程式")])
        XCTAssertEqual(f.ids, ["a1"])
        XCTAssertEqual(f.row("a1")?.detail, "交 Codex 修後端")
        XCTAssertEqual(f.a.running(f.id).map(f.a.canStop), [true])
    }

    func testJobIsOnlyNamedWhenTheToolSaysSo() {
        for (command, want) in [("~/w/codenv-agy review /x a.diff", "審查"), ("\"/w/codenv-agy\" --model neon inspect /x a", "整理"), ("cd /x && A=1 codenv-codex work . <<E\n審查\nE", "寫程式"),
                                ("codenv-agy --help", nil), ("codenv-agy --help work", nil), ("codenv-agy --cwd work", nil), ("codenv-agy /x/review a", nil), ("codenv-agy --model=neon --effort high ui /x", "寫程式"),
                                ("cat > 單.md <<E\ncodenv-agy review /x\nE", nil), ("agyp --model gemini-4-neon-high -p='請審查'", nil), ("grep codenv-agy review.txt", nil), ("codex exec '寫程式'", nil)] as [(String, String?)] {
            XCTAssertEqual(AgentJob.name(command: command), want, command)
        }
    }

    /// 真的開一串程序（shell → 派工工具 → bash → python → agy，都是假的），掃一次：只有一件，認得出是哪次 Bash、在做什麼
    func testRealProcessChainIsOneJob() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agy-chain-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        func script(_ name: String, _ text: String) throws {
            let file = dir.appendingPathComponent(name)
            try text.write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        }
        try script("agy", "#!/usr/bin/env python3\nimport time\ntime.sleep(20)\n")
        try script("agy-swap", "#!/usr/bin/env python3\nimport subprocess, sys\nsubprocess.run(['\(dir.path)/agy'] + sys.argv[1:])\n")
        try script("agyp", "#!/bin/bash\n'\(dir.path)/agy-swap' \"$@\" &\nwait $!\n")
        try script("codenv-agy", "#!/usr/bin/env python3\nimport subprocess, sys\nsys.stdin.read()\nsubprocess.run(['\(dir.path)/agyp', '--model', 'gemini-4-carbon-high', '-p=內容'])\n")
        let command = "'\(dir.path)/codenv-agy' review /x \"a b.diff\" <<'EOF'\nit's 內容\nEOF"
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/zsh")
        shell.arguments = ["-c", "true && eval '\(command.replacingOccurrences(of: "'", with: "'\"'\"'"))' && pwd -P >| /dev/null"]
        let f = Feed()
        f.use("t", "Bash", ["command": command, "description": "核對手機版"])
        try shell.run()
        var found: [ScannedProcess] = []
        let end = Date().addingTimeInterval(15)
        while found.isEmpty, Date() < end { Thread.sleep(forTimeInterval: 0.2); found = ProcessScan.scan(claudePIDs: [getpid()])[getpid()] ?? [] }
        defer { for p in found { ProcessScan.stop(pid: p.pid, started: p.started) }; shell.waitUntilExit() }      // 只停這題自己開的
        XCTAssertEqual(found.count, 1)
        let p = try XCTUnwrap(found.first)
        XCTAssertEqual(p.job, "審查")
        XCTAssertEqual(p.shell?.pid, shell.processIdentifier)
        f.a.register(f.id, pid: { 4242 }); f.a.applyScanResults([4242: found], owners: [4242: f.id])
        XCTAssertEqual(f.ids, ["t"])
        XCTAssertEqual(f.a.running(f.id).first?.tag, "agy Gemini 4 Carbon・high")
        XCTAssertEqual(f.row("t"), RunningRowText(name: "核對手機版", detail: "審查"))
    }

    /// 子代理自己跑 codex：確定是它開的才收進它那一列，✕ 停的就是那個；有一點不確定就另列一列
    func testProcessJoinsAnAgentRowOnlyWhenCertain() throws {
        let x = "codex exec -m gpt-6.3-astra 同一題", agents = [("a1", "p1"), ("a2", "p2")]
        func rows(_ f: Feed) -> [RunningItem] { f.a.running(f.id) }
        let f = Feed()
        f.background(agents)
        f.bash("s1", "cd /x && codex exec -o /tmp/1 '第一題'", in: "p1"); f.bash("s2", "codex exec -o /tmp/2 '第二題'", in: "p2")
        f.scan([(2_000_000_001, "codex exec -o /tmp/1 第一題", (11, "cd /x && codex exec -o /tmp/1 '第一題'"), nil), (2_000_000_002, "codex exec -o /tmp/2 第二題", (12, "codex exec -o /tmp/2 '第二題'"), nil)])
        XCTAssertEqual(f.ids, ["a1", "a2"]); XCTAssertEqual(rows(f).map(f.a.canStop), [true, true])
        // 按 a2 的 ✕：只動第二題那個（測試用的 pid 不存在，不會送出任何訊號）
        var log: [String] = []
        f.a.stop(try XCTUnwrap(rows(f).last), conversation: f.id) { log.append($0) }
        XCTAssertEqual(log.count, 1); XCTAssertEqual(rows(f).map(f.a.canStop), [true, false])

        // 不確定的：兩個子代理的指令一樣、同一段指令跑了兩個 shell、指令只是很像、被收養的、另外有不知道內容的背景指令
        for (why, second, found) in [("兩個子代理一樣", x, [(11, x)]), ("兩個 shell", "ls", [(11, x), (12, x)]), ("只是很像", "ls", [(11, "sleep 1 && " + x)]), ("被收養的", "ls", [nil])] as [(String, String, [(Int32, String)?])] {
            let g = Feed()
            g.background(agents); g.bash("s1", x, in: "p1"); g.bash("s2", second, in: "p2")
            g.scan(found.enumerated().map { (2_000_000_001 + Int32($0.offset), x, $0.element, nil) })
            XCTAssertEqual(rows(g).map(g.a.canStop), [false, false] + found.map { _ in true }, why)
        }
        let h = Feed()
        h.see(["type": "system", "subtype": "background_tasks_changed", "tasks": [["task_id": "a1", "tool_use_id": "p1", "task_type": "local_agent", "description": "甲"], ["task_id": "b", "task_type": "local_bash", "description": "不知道是什麼"]]])
        h.bash("s1", x, in: "p1"); h.scan([(2_000_000_001, x, (11, x), nil)])
        XCTAssertEqual(rows(h).filter { $0.kind == "agent" }.map(h.a.canStop), [false]); XCTAssertEqual(rows(h).count, 3)
    }

    /// 事件裡找不到是哪次 Bash 的：各自一列，各停各的，一個都不能不見（同模型的指令正好在跑也一樣）
    func testUncertainProcessesEachKeepTheirOwnRow() {
        let f = Feed()
        f.use("t", "Bash", ["command": "agy --model gemini-4-neon-high -p=1", "description": "查呼叫處"])
        f.scan([(2_000_000_001, "agy --model gemini-4-neon-high -p=甲", (11, "bash 派工.sh"), nil), (2_000_000_002, "codex exec 乙", (11, "bash 派工.sh"), nil), (2_000_000_003, "agy -p=丙", (12, "bash 別的.sh"), nil)])
        let rows = f.a.running(f.id)
        XCTAssertEqual(rows.map(\.pid), [nil, 2_000_000_001, 2_000_000_002, 2_000_000_003])
        for it in rows.dropFirst() {
            var log: [String] = []
            f.a.stop(it, conversation: f.id) { log.append($0) }
            XCTAssertEqual(log.count, 1); XCTAssertTrue(SessionActivity.stopNotice(it).body.contains("\(it.pid!)"))
        }
    }

    private func taskList(_ list: [(String, String)]) -> [String: Any] {
        ["type": "system", "subtype": "background_tasks_changed", "tasks": list.map { ["task_id": $0.0, "task_type": "local_bash", "description": $0.1] }]
    }
    private func launched(_ tool: String, _ task: String) -> [String: Any] {
        ["type": "user", "message": ["content": [["type": "tool_result", "tool_use_id": tool]]], "tool_use_result": ["backgroundTaskId": task]]
    }

    /// ✕ 會停掉的全部寫在確認視窗裡；畫面上（名稱、滑鼠提示、視窗）都不出現派工內容與金鑰
    func testStopNoticeListsEverythingAndLeaksNothing() throws {
        // 假金鑰執行時才組起來：原始碼裡有完整的樣子，公版匯出的掃描會當成真的
        let tail = String(repeating: "a1", count: 8), secret = ["sk", tail].joined(separator: "-"), text = "派工內容不該出現"
        let command = "TOKEN=\(secret) codenv-agy review /x a <<'E' & codex exec '\(text)'\n\(text) \(secret)\nE"
        let two: [(Int32, String, (Int32, String)?, String?)] = [(2_000_000_001, "agy --model gemini-4-carbon-high -p=\(text) \(secret)", (11, command), "審查"), (2_000_000_002, "codex exec -m gpt-6.3-astra \(text)", (11, command), nil)]
        func check(_ f: Feed, _ why: String, title: String) throws {
            let it = try XCTUnwrap(f.a.running(f.id).first), notice = SessionActivity.stopNotice(it)
            XCTAssertEqual(f.a.running(f.id).count, 1, why)
            XCTAssertEqual(notice.title, title, why)
            for part in ["agy Gemini 4 Carbon・high", "審查", "pid 2000000001", "Codex gpt-6.3-astra", "pid 2000000002"] { XCTAssertTrue(notice.body.contains(part), "\(why)：少了 \(part)") }
            let row = RunningRowText.make(it, progress: nil, approvals: [])
            for shown in [notice.title, notice.body, row.name, row.detail ?? "", row.detailHelp ?? ""] { XCTAssertFalse(shown.contains(text) || shown.contains(tail), "\(why)：\(shown)") }
        }
        let fg = Feed(); fg.bash("t", command); fg.scan(two)
        try check(fg, "前景", title: "停止這 2 個程序？")
        XCTAssertEqual(fg.row("t")?.name, "Codex、agy")
        let bg = Feed(); bg.use("t", "Bash", ["command": command, "description": "交兩家審查", "run_in_background": true]); bg.see(launched("t", "b")); bg.see(taskList([("b", "交兩家審查")])); bg.scan(two)
        try check(bg, "背景", title: "停止「交兩家審查」？")
        XCTAssertNil(bg.a.running(bg.id).first?.tag, "同時跑兩個不同模型，不寫哪個")
        let inside = Feed(); inside.background([("a1", "p1")]); inside.bash("s", command, in: "p1"); inside.scan(two)
        try check(inside, "子代理", title: "停止這 2 個程序？")
        XCTAssertEqual(inside.row("a1")?.detail, "agy · 審查")

        // 不是交給外部模型的指令照樣顯示，只遮金鑰
        let plain = Feed(); plain.bash("t", "curl -d \(secret) example.com")
        XCTAssertEqual(plain.row("t")?.name, "curl -d [遮罩] example.com")

        // 另列一列的程序
        let alone = Feed(); alone.scan([(2_000_000_001, "agy --model gemini-4-carbon-high -p=\(text) \(secret)", nil, nil)])
        let it = try XCTUnwrap(alone.a.running(alone.id).first)
        XCTAssertEqual(alone.row(it.id), RunningRowText(name: "agy"), "主字是工具，模型在第二行的標籤")
        XCTAssertEqual(it.tag, "agy Gemini 4 Carbon・high")
        XCTAssertEqual(SessionActivity.stopNotice(it).body, "agy Gemini 4 Carbon・high · pid 2000000001")
    }

    /// 兩件背景指令一模一樣：分不出是誰開的，程序各自一列；整件停的時候可能一起停，視窗要寫
    func testStopNoticeMentionsUncertainProcesses() {
        let f = Feed(), command = "codenv-codex work /x"
        for (t, b) in [("t1", "b1"), ("t2", "b2")] { f.use(t, "Bash", ["command": command, "description": "修 \(b)", "run_in_background": true]); f.see(launched(t, b)) }
        f.see(taskList([("b1", "修 b1"), ("b2", "修 b2")]))
        f.scan([(2_000_000_001, "codex exec 甲", (11, command), "寫程式"), (2_000_000_002, "codex exec 乙", (12, command), "寫程式"), (2_000_000_003, "codex exec 丙", (13, "bash 別的.sh"), nil)])
        XCTAssertEqual(f.ids.count, 5)
        for it in f.a.running(f.id).prefix(2) {
            let body = SessionActivity.stopNotice(it).body
            XCTAssertTrue(body.contains("2000000001") && body.contains("2000000002")); XCTAssertFalse(body.contains("2000000003"))
        }
    }

    /// 找不到 shell 的程序（用 & 丟出去的）：同模型的指令正在跑、在等核准、在背景，都不能因此看不到；背景那件的確認視窗要提到它
    func testOrphanProcessIsNeverHiddenByASameModelRow() {
        let command = "agy --model gemini-4-neon-high -p=1", found: [(Int32, String, (Int32, String)?, String?)] = [(2_000_000_001, "agy --model gemini-4-neon-high -p=甲", nil, nil), (2_000_000_002, "agy --model gemini-4-neon-high -p=乙", nil, nil)]
        for (why, state) in [("前景", 0), ("等核准", 1), ("背景", 2)] {
            let f = Feed()
            f.use("t", "Bash", ["command": command, "description": "查呼叫處", "run_in_background": state == 2])
            if state == 1 { f.ask("t") }
            if state == 2 { f.see(launched("t", "b")); f.see(taskList([("b", "查呼叫處")])) }
            f.scan(found)
            let rows = f.a.running(f.id)
            XCTAssertEqual(rows.map(\.pid), [nil, 2_000_000_001, 2_000_000_002], why)
            XCTAssertEqual(rows.map(f.a.canStop), [state == 2, true, true], why)
            guard state == 2, let it = rows.first else { continue }
            let body = SessionActivity.stopNotice(it).body
            XCTAssertTrue(body.contains("2000000001") && body.contains("2000000002")); XCTAssertTrue(body.contains("現在底下的全部程序"))
        }
    }

    /// 確認視窗開著的時候底下又多了程序：按下停止要重問，寫的是新的；取消、或那一列已經沒了就不停
    func testStopAsksAgainWhenTheListChanged() throws {
        let command = "codenv-agy review /x a"
        let one: [(Int32, String, (Int32, String)?, String?)] = [(2_000_000_001, "agy --model gemini-4-neon-high", (11, command), "審查")], two = one + [(2_000_000_002, "codex exec 乙", (11, command), nil)]
        func feed() -> Feed { let f = Feed(); f.use("t", "Bash", ["command": command, "description": "審查", "run_in_background": true]); f.see(launched("t", "b")); f.see(taskList([("b", "審查")])); return f }
        /// 第幾次掃描看到什麼；回：問了幾次、每次的內容、最後停的那一列
        func run(_ scans: [[(Int32, String, (Int32, String)?, String?)]], cancelAt: Int = 99, gone: Bool = false) throws -> (bodies: [String], result: RunningItem?) {
            let f = feed(); f.scan(one)
            let it = try XCTUnwrap(f.a.running(f.id).first)
            var n = 0, bodies: [String] = []
            let r = f.a.confirmStop(it, conversation: f.id, rescan: { f.scan(scans[min(n, scans.count - 1)]); n += 1; if gone, n == 2 { f.see(self.taskList([])) } }, ask: { bodies.append($0.body); return bodies.count != cancelAt })
            return (bodies, r)
        }
        let same = try run([one]); XCTAssertEqual(same.bodies.count, 1); XCTAssertEqual(same.result?.id, "b")
        let more = try run([one, two]); XCTAssertEqual(more.bodies.count, 2)
        XCTAssertFalse(more.bodies[0].contains("2000000002")); XCTAssertTrue(more.bodies.last?.contains("2000000002") == true)
        XCTAssertEqual(more.result?.inner.count, 2)
        XCTAssertNil(try run([one, two], cancelAt: 2).result, "重問時取消")
        let gone = try run([one], gone: true); XCTAssertNil(gone.result); XCTAssertEqual(gone.bodies.count, 1)
        // 變少不重問
        let fewer = try run([two, one]); XCTAssertEqual(fewer.bodies.count, 1); XCTAssertEqual(fewer.result?.inner.count, 1)
        // 一直換新的：只重問一次，之後照樣停得掉（舊寫法會一直問，第 5 次當作取消，免得卡住）
        let churn = try run((0..<12).map { [(2_000_000_100 + Int32($0), "agy --model gemini-4-neon-high", (11, command), "審查")] }, cancelAt: 5)
        XCTAssertEqual(churn.bodies.count, 2); XCTAssertEqual(churn.result?.id, "b")
    }

    /// 前景指令、子代理：底下的程序自己結束了、或已經在停，就不跳「停止這 0 個程序」；重問時寫明之後新開的也會停
    func testStopDoesNotAskWhenNothingIsLeft() throws {
        let command = "codex exec 甲"
        func process(_ pid: Int32) -> [(Int32, String, (Int32, String)?, String?)] { [(pid, command, (11, command), nil)] }
        for inside in [false, true] {
            let f = Feed()
            if inside { f.background([("a1", "p1")]) }
            f.bash("t", command, in: inside ? "p1" : nil); f.scan(process(2_000_000_001))
            let it = try XCTUnwrap(f.a.running(f.id).first)
            XCTAssertTrue(f.a.canStop(it))
            var bodies: [String] = [], n = 0
            func ask(_ scans: [[(Int32, String, (Int32, String)?, String?)]]) -> RunningItem? {
                bodies = []; n = 0
                return f.a.confirmStop(it, conversation: f.id, rescan: { f.scan(scans[min(n, scans.count - 1)]); n += 1 }, ask: { bodies.append($0.body); return bodies.count < 5 })
            }
            XCTAssertNil(ask([[]])); XCTAssertEqual(bodies.count, 0, "點下去之前就結束了")
            XCTAssertNil(ask([process(2_000_000_001), []])); XCTAssertEqual(bodies.count, 1, "視窗開著時結束了")
            let renewed = ask([process(2_000_000_001), process(2_000_000_002), process(2_000_000_003)])
            XCTAssertEqual(bodies.count, 2); XCTAssertEqual(bodies.map { $0.contains("新開的也會一起停止") }, [false, true])
            XCTAssertEqual(renewed?.inner.map(\.pid), [2_000_000_003])
        }
        // 正在停的不再問
        let f = Feed()
        f.stopTask = { _ in }
        f.use("t", "Bash", ["command": command, "description": "修後端", "run_in_background": true]); f.see(launched("t", "b")); f.see(taskList([("b", "修後端")])); f.scan([])
        let it = try XCTUnwrap(f.a.running(f.id).first)
        f.a.stop(it, conversation: f.id)
        var asked = 0
        XCTAssertNil(f.a.confirmStop(it, conversation: f.id, rescan: {}, ask: { _ in asked += 1; return true })); XCTAssertEqual(asked, 0)
    }

    /// 上一次被中斷（沒有結果），同一段指令馬上再跑：還是一列
    func testRerunAfterInterruptionIsStillOneRow() {
        let command = "codenv-codex work /x", found: [(Int32, String, (Int32, String)?, String?)] = [(2_000_000_001, "codex exec", (11, command), "寫程式")]
        let f = Feed()
        f.bash("t1", command); f.see(["type": "result"]); f.bash("t2", command); f.scan(found)
        XCTAssertEqual(f.ids, ["t2"])
        // 子代理結束時它的指令還沒回來，主對話再跑同一段
        let g = Feed()
        g.background([("a1", "p1")]); g.bash("s", command, in: "p1"); g.background([]); g.bash("t", command); g.scan(found)
        XCTAssertEqual(g.ids, ["t"])
    }

    /// 停背景工作：超過 0.8 秒還沒結束、清單又送來一次，那一列和它底下的都還是停止中
    func testStoppingBackgroundStaysGreyWhileItEnds() throws {
        let f = Feed(), command = "codenv-codex work /x", list = taskList([("b", "修後端")])
        f.use("t", "Bash", ["command": command, "description": "修後端", "run_in_background": true]); f.see(launched("t", "b")); f.see(list)
        let found: [(Int32, String, (Int32, String)?, String?)] = [(2_000_000_001, "codex exec", (11, command), "寫程式")]
        var sent: [String] = []
        f.stopTask = { sent.append($0) }
        f.scan(found)
        f.a.stop(try XCTUnwrap(f.a.running(f.id).first), conversation: f.id)
        RunLoop.main.run(until: Date().addingTimeInterval(1.5))
        f.see(list); f.scan(found)
        XCTAssertEqual(f.ids, ["b"])
        XCTAssertTrue(f.a.running(f.id).allSatisfy(f.a.isStopping))
        f.see(taskList([])); f.scan(found)
        XCTAssertEqual(f.a.running(f.id).map(f.a.isStopping), [true], "工作先從清單消失，底下的還在收尾")
        XCTAssertEqual(sent, ["b"])
    }

    /// Gemini 桌面版和 agy 要分得清楚；用 python3 開、路徑有空白的派工工具也認得；子代理的名稱也遮金鑰
    func testNamesTellToolsApart() {
        let f = Feed(); f.scan([(2_000_000_001, "gdock 問題", nil, nil), (2_000_000_002, "agy -p=x", nil, nil)])
        XCTAssertEqual(f.a.running(f.id).map { RunningRowText.name($0) }, ["Gemini 桌面版", "agy"])
        for c in ["python3 ~/w/codenv-agy review /x a", "python3 -u '/my tools/codenv-agy' review /x a", "\"/my tools/codenv-agy\" review /x a", "/my\\ tools/codenv-agy review /x a"] {
            XCTAssertEqual(SessionActivity.externalModel(in: c), "agy", c); XCTAssertEqual(AgentJob.name(command: c), "審查", c)
        }
        for argv in [["python3", "/w/codenv-agy", "review", "/x"], ["/usr/bin/python3", "-u", "/my tools/codenv-agy", "--model", "neon", "review"]] { XCTAssertEqual(AgentJob.name(argv: argv), "審查") }
        for argv in [["python3", "-u"], ["python3", "/w/codenv-agy"], ["python3", "-u", "other.py", "codenv-agy", "review"], []] { XCTAssertNil(AgentJob.name(argv: argv)) }
        XCTAssertNil(SessionActivity.externalModel(in: "python3 other.py codenv-agy review")); XCTAssertNil(AgentJob.name(command: "python3 other.py codenv-agy review"))
        let secret = ["sk", String(repeating: "a1", count: 8)].joined(separator: "-")
        XCTAssertEqual(RunningRowText.make(agent("查 \(secret) 用在哪"), progress: nil, approvals: []).name, "查 [遮罩] 用在哪")
    }

    /// 前景跑到一半按 Ctrl+B 轉到背景：還是同一件，也不能害別人的程序認不出來。結果事件和背景清單誰先到都一樣
    func testForegroundMovedToBackgroundKeepsItsCommand() {
        for listFirst in [false, true] {
            let f = Feed(), command = "codenv-codex work /x"
            f.background([("a1", "p1")]); f.bash("s", "codex exec 甲", in: "p1")
            f.use("t", "Bash", ["command": command, "description": "修後端"])
            var list = taskList([("b", "修後端")]); list["tasks"] = (list["tasks"] as! [[String: Any]]) + [["task_id": "a1", "tool_use_id": "p1", "task_type": "local_agent", "description": "背景 a1"]]
            for o in listFirst ? [list, launched("t", "b")] : [launched("t", "b"), list] { f.see(o) }
            f.scan([(2_000_000_001, "codex exec 甲", (11, "codex exec 甲"), nil), (2_000_000_002, "codex exec -m gpt-6.3-astra", (12, command), "寫程式")])
            XCTAssertEqual(f.ids, ["b", "a1"])
            XCTAssertEqual(f.a.background[f.id]?.first?.command, command)
            XCTAssertEqual(f.row("b"), RunningRowText(name: "修後端", detail: "寫程式"))
        }
    }

    /// 說明一樣的兩件背景指令，切換模型前的清單也不能重複算
    func testSwitchJobsCountsRepeatedDescriptionsOnce() {
        let f = Feed(), commands = ["codenv-agy review /t1 a", "codenv-codex review /t2"]
        for (i, c) in commands.enumerated() { f.use("t\(i)", "Bash", ["command": c, "description": "交件審查", "run_in_background": true]); f.see(launched("t\(i)", "b\(i)")) }
        f.see(taskList([("b0", "交件審查"), ("b1", "交件審查")]))
        f.scan([(2_000_000_001, "agy --model gemini-4-neon-high", (11, commands[0]), "審查"), (2_000_000_002, "codex exec", (12, commands[1]), "審查")])
        let fresh = (f.a.scanned[f.id] ?? []).map { ScannedProcess(pid: $0.pid!, command: $0.text, started: $0.since, shell: $0.shell, job: $0.job) }
        XCTAssertEqual(SessionActivity.switchJobs(events: f.a.background[f.id] ?? [], fresh: fresh), commands)
    }

    /// 換帳號重跑、pid 變了，同一個 shell 底下：照樣併回原列。比這次 Bash 還早的 shell、還在等核准的都不能認
    func testOwnershipAcrossRestartsOldShellsAndApprovals() {
        let f = Feed(), command = "codenv-agy review /x a"
        f.use("t", "Bash", ["command": command, "description": "審查"])
        for pid in [2_000_000_001, 2_000_000_009] as [Int32] {
            f.scan([(pid, "agy --model gemini-4-neon-high", (11, command), "審查")])
            XCTAssertEqual(f.ids, ["t"]); XCTAssertEqual(f.a.running(f.id).first?.inner.map(\.pid), [pid])
        }
        f.scan([(2_000_000_001, "agy --model gemini-4-neon-high", (11, command), "審查")], shellStarted: Date().addingTimeInterval(-60))
        XCTAssertEqual(f.a.running(f.id).map(\.pid), [nil, 2_000_000_001], "上一次的 shell 不是這次的")
        let g = Feed()
        g.use("t", "Bash", ["command": command, "description": "審查"]); g.ask("t")
        g.scan([(2_000_000_001, "agy --model gemini-4-neon-high", (11, command), "審查")])
        XCTAssertEqual(g.a.running(g.id).map(\.pid), [nil, 2_000_000_001], "還沒核准就還沒跑")
        XCTAssertEqual(g.a.running(g.id).map(g.a.canStop), [false, true])
    }

    func testDispatchToolModelIsOnlyNamedWhenKnown() {
        for (model, want) in [("carbon", "agy Gemini 4 Carbon"), ("helium", "agy Gemini Helium"), ("gemini-4-carbon-high", "agy"), ("claude", "agy")] {
            XCTAssertEqual(SessionActivity.externalModel(in: "codenv-agy review /x a --model \(model)"), want)
        }
        XCTAssertEqual(SessionActivity.externalModel(in: "codenv-agy review /x a"), "agy")
    }

    /// 按了停止：整列馬上變灰、不能再按，程序真的結束之前重新掃到也一樣（真的開一個假程序）
    func testStoppingRowStaysGrey() throws {
        let sleeper = Process()
        sleeper.executableURL = URL(fileURLWithPath: "/bin/bash"); sleeper.arguments = ["-c", "trap '' TERM; for i in $(seq 100); do sleep 0.1; done"]
        try sleeper.run()
        defer { kill(sleeper.processIdentifier, SIGKILL); sleeper.waitUntilExit() }
        Thread.sleep(forTimeInterval: 0.3)
        let started = try XCTUnwrap(ProcessScan.startTime(of: sleeper.processIdentifier)), f = Feed(), command = "codex exec 甲"
        f.background([("a1", "p1")]); f.bash("s", command, in: "p1")
        func scan() { f.scan([(sleeper.processIdentifier, command, (11, command), nil)], started: started) }
        scan()
        func row() throws -> RunningItem { try XCTUnwrap(f.a.running(f.id).first) }
        XCTAssertFalse(f.a.isStopping(try row()))
        var log: [String] = []
        for _ in 0..<2 { f.a.stop(try row(), conversation: f.id) { log.append($0) } }
        XCTAssertEqual(log, ["SIGTERM"]); XCTAssertTrue(f.a.isStopping(try row()))
        RunLoop.main.run(until: Date().addingTimeInterval(1.2))
        XCTAssertEqual(f.a.running(f.id).map(f.a.canStop), [false], "先從畫面拿掉")
        scan()
        XCTAssertTrue(f.a.isStopping(try row()), "還沒結束又掃到：照樣是停止中")
    }

    /// 右欄每秒重算一次：派工內容很長時也不能卡主執行緒
    func testLongCommandsAreCheapToRedraw() {
        let f = Feed(), long = String(repeating: "- 第 1 條：讀 \"a b.swift\"; 不要執行 && 指令\n", count: 4000)
        var found: [(Int32, String, (Int32, String)?, String?)] = []
        for i in 0..<6 {
            let c = "codenv-agy review /x\(i) a <<'E'\n\(long)E"
            f.use("t\(i)", "Bash", ["command": c, "description": "審查 \(i)"])
            found.append((2_000_000_001 + Int32(i), "agy --model gemini-4-neon-high", (11 + Int32(i), c), "審查"))
        }
        f.use("x", "Bash", ["command": "python3 - <<'E'\n\(long)E", "description": "跑腳本"])
        f.scan(found)
        XCTAssertEqual(f.ids.count, 7)
        let start = Date()
        for _ in 0..<20 { for it in f.a.running(f.id) { _ = RunningRowText.make(it, progress: nil, approvals: []) } }
        let ms = Date().timeIntervalSince(start) / 20 * 1000
        print("重畫一次（6 件派工，每件 \(long.utf8.count / 1024) KB）：\(String(format: "%.2f", ms)) ms")
        XCTAssertLessThan(ms, 50)

        // 背景指令：進度條每秒也要看一次指令，有沒有限時都一樣
        for limited in [false, true] {
            let it = RunningItem(id: "b", text: "審查", since: Date(), background: true, kind: "bash", command: "codenv-agy review /x a <<'E'\n\(long)E", timeoutSeconds: 600, timeoutIsDefault: !limited)
            let start = Date()
            for _ in 0..<20 { XCTAssertEqual(BackgroundShellProgress.showsBar(for: it), limited) }
            let ms = Date().timeIntervalSince(start) / 20 * 1000
            print("重畫一次 進度條（\(limited ? "有" : "沒")限時）：\(String(format: "%.2f", ms)) ms")
            XCTAssertLessThan(ms, 20)
        }
    }

    /// 測試實例沒指定 --claude-home、或額外帳號的聊天室，不讀紀錄檔；指定了才讀那個資料夾
    func testProgressFileIsOnlyReadWhenAllowed() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("progress-source-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let saved = CommandLine.arguments
        defer { CommandLine.arguments = saved; try? FileManager.default.removeItem(at: dir) }
        let store = Store(directory: dir)
        var c = Conversation(id: UUID(), projectID: UUID(), title: "測試")
        func reads() -> Bool { RunningActivitySummary.entry(for: agent(), conversation: c, store: store).progressSource != nil }
        XCTAssertFalse(reads())
        CommandLine.arguments += ["--claude-home", dir.path]
        XCTAssertTrue(reads())
        c.claudeAccountID = UUID()
        XCTAssertFalse(reads())
    }

    func testApprovalIsForgottenWhenAnsweredCancelledOrFinished() {
        let a = SessionActivity(), id = UUID()
        func ask(_ r: String, _ t: String) { a.observe(["type": "control_request", "request_id": r, "request": ["subtype": "can_use_tool", "tool_use_id": t]], conversation: id, directory: nil) }
        ask("r1", "t1"); ask("r2", "t2"); ask("r3", "t3")
        XCTAssertEqual(a.approvals(id), ["t1", "t2", "t3"])
        a.approvalAnswered("r1")
        a.observe(["type": "control_cancel_request", "request_id": "r2"], conversation: id, directory: nil)
        XCTAssertEqual(a.approvals(id), ["t3"])
        a.observe(["type": "user", "message": ["content": [["type": "tool_result", "tool_use_id": "t3"]]]], conversation: id, directory: nil)
        XCTAssertEqual(a.approvals(id), [])
        ask("r4", "t4"); a.clear(id)
        XCTAssertEqual(a.approvals(id), [])
    }

    func testBuildQueueIsOnlyClaimedWhenLockIsHeldBySomeoneElse() throws {
        let info = FileManager.default.temporaryDirectory.appendingPathComponent("lock-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: info) }
        func waits(_ c: String) -> Bool { RunningActivityProgress.waitsForBuildLock(c, info: info) }
        XCTAssertFalse(waits("heavy-lock --label 甲 -- swift test"), "沒人拿鎖")
        try "pid=\(getpid())\nlabel=甲\n".write(to: info, atomically: true, encoding: .utf8)
        XCTAssertFalse(waits("heavy-lock --label 甲 -- swift test"), "自己拿著就是在編譯")
        XCTAssertTrue(waits("cd /x && ~/.local/bin/heavy-lock --wait 60 --label \"乙\" -- swift test"))
        for unsure in ["heavy-lock --label \"$X\" -- a", "heavy-lock -- a", "heavy-lock --exam --label 乙 -- a", "heavy-lock status", "swift test"] { XCTAssertFalse(waits(unsure), unsure) }
        try "pid=999999\nlabel=甲\n".write(to: info, atomically: true, encoding: .utf8)
        XCTAssertFalse(waits("heavy-lock --label 乙 -- a"), "拿鎖的程序已經不在")
    }

    func testLastToolIsReadFromTranscript() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rows-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("a.jsonl")
        func read(_ rows: [[String: Any]]) throws -> RunningActivityProgress.Snapshot {
            try Data(rows.map { try JSONSerialization.data(withJSONObject: $0) + Data([0x0a]) }.joined()).write(to: file)
            return RunningActivityProgress.read(file, allowedRoots: [dir])
        }
        func use(_ name: String, _ input: [String: Any]) -> [String: Any] { ["type": "assistant", "message": ["content": [["type": "tool_use", "id": "t", "name": name, "input": input]]]] }
        let done: [String: Any] = ["type": "user", "message": ["content": [["type": "tool_result", "tool_use_id": "t", "content": "ok"]]]]
        let running = try read([use("Bash", ["command": "cd /x && ls", "description": "列出檔案"])])
        XCTAssertEqual(running.line, "列出檔案")
        XCTAssertEqual(running.openTools, ["t": "列出檔案"])
        XCTAssertEqual(try read([use("Bash", ["command": "cd /x && ls"]), done]).line, "ls")
        XCTAssertEqual(try read([use("Bash", ["command": "cd /x && codex exec -m gpt-6.3-astra '派工內容'"])]).line, "Codex gpt-6.3-astra", "紀錄檔讀來的也不能露出派工內容")
        XCTAssertEqual(try read([use("Bash", ["command": "ls"]), done]).openTools, [:], "做完了就不是在等核准")
        XCTAssertEqual(try read([use("Edit", ["file_path": "/a/b.swift"])]).line, "編輯 b.swift")
        XCTAssertFalse(try read([use("Bash", ["command": "API_KEY=abc123 curl x -H 'Authorization: Bearer zzz'"])]).line.contains("zzz"))
    }

    /// 同一則訊息開兩個工具，只回來一個：另一個還在等。紀錄可能寫成一行兩個，也可能拆成兩行、結果夾在中間
    func testParallelToolsAreMatchedOneByOne() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rows-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("a.jsonl")
        func read(_ rows: [[String: Any]]) throws -> RunningActivityProgress.Snapshot {
            try Data(rows.map { try JSONSerialization.data(withJSONObject: $0) + Data([0x0a]) }.joined()).write(to: file)
            return RunningActivityProgress.read(file, allowedRoots: [dir])
        }
        func block(_ id: String) -> [String: Any] { ["type": "tool_use", "id": id, "name": "Bash", "input": ["command": "echo \(id)"]] }
        func say(_ message: String, _ blocks: [[String: Any]]) -> [String: Any] { ["type": "assistant", "message": ["id": message, "content": blocks]] }
        func back(_ ids: String...) -> [String: Any] { ["type": "user", "message": ["content": ids.map { ["type": "tool_result", "tool_use_id": $0] }]] }
        let old = say("m0", [block("舊")])       // 更早的訊息沒有結果，也不能算進來
        for (name, rows) in [("一行兩個", [old, say("m", [block("A"), block("B")]), back("A")]),
                             ("拆成兩行", [old, say("m", [block("A")]), say("m", [block("B")]), back("A")]),
                             ("結果夾在中間", [old, say("m", [block("A")]), back("A"), say("m", [block("B")])])] {
            let s = try read(rows)
            XCTAssertEqual(s.openTools, ["B": "echo B"], name)
            XCTAssertEqual(s.line, "echo B", name)
            XCTAssertEqual(RunningRowText.make(agent(), progress: s, approvals: ["B"]), RunningRowText(name: "修介面", state: "等你核准", needsYou: true, detail: "echo B"), name)
            XCTAssertNil(RunningRowText.make(agent(), progress: s, approvals: ["A"]).state, name)
        }
        let first = try read([say("m", [block("A"), block("B")]), back("B")])
        XCTAssertEqual(first.line, "echo A", "後開的先回來：顯示還在做的那個")
        XCTAssertEqual(try read([say("m", [block("A"), block("B")])]).openTools.count, 2)
        let both = try read([say("m", [block("A"), block("B")]), back("A"), back("B")])
        XCTAssertEqual(both.openTools, [:])
        XCTAssertEqual(both.line, "echo B")
        XCTAssertEqual(try read([say("m", [block("A")]), back("A"), say("m2", [["type": "text", "text": "做好了"]])]).line, "做好了")
    }

    /// 數走訪次數：200 個聊天室、每個 3 件，只能走一遍
    func testGroupingWalksEntriesOnce() {
        final class Counter { var walks = 0, steps = 0 }
        struct Counted: Sequence {
            let base: [RunningActivityEntry], counter: Counter
            func makeIterator() -> AnyIterator<RunningActivityEntry> {
                counter.walks += 1
                var it = base.makeIterator()
                return AnyIterator { counter.steps += 1; return it.next() }
            }
        }
        let chats = (0..<200).map { _ in UUID() }
        // 交錯排列：同一個聊天室的項目不連在一起
        let entries = (0..<3).flatMap { n in chats.map { RunningActivityEntry(id: "\($0)-\(n)", conversationID: $0, chat: "", kind: "agent", label: "", progressSource: nil, itemID: "\(n)") } }
        let counter = Counter()
        let groups = ActivityBlock.groupAggregated(Counted(base: entries, counter: counter))
        XCTAssertEqual(counter.walks, 1)
        XCTAssertEqual(counter.steps, entries.count + 1)
        XCTAssertEqual(groups.map(\.id), chats)
        XCTAssertTrue(groups.allSatisfy { $0.items == ["0", "1", "2"] })
        let capped = ActivityBlock.capped(groups)
        XCTAssertEqual(capped.shown.count, 4)
        XCTAssertEqual(capped.hidden, 588)
    }

    func testOthersAreGroupedByChatAndCounted() {
        let a = UUID(), b = UUID(), c = UUID()
        func entry(_ chat: UUID, _ item: String?) -> RunningActivityEntry { RunningActivityEntry(id: UUID().uuidString, conversationID: chat, chat: "", kind: "", label: "", progressSource: nil, itemID: item) }
        let entries = [entry(a, nil), entry(a, "1"), entry(b, nil)] + (0..<14).map { entry(c, "c\($0)") }
        let g = ActivityBlock.capped(ActivityBlock.groupAggregated(entries))
        XCTAssertEqual(g.shown.map(\.id), [a, b, c])
        XCTAssertEqual(g.shown.map(\.items.count), [1, 0, 10])
        XCTAssertEqual(g.hidden, 4)
        // 標題：一格 14 個子代理就是 14，不是 1
        XCTAssertEqual(RunningPanelHeaderLogic.totalCount(activeChats: 1, aggregatedCount: 0, longTaskCount: 0, extraRows: RunningPanelHeaderLogic.extraRows(itemCounts: [14])), 14)
        XCTAssertEqual(RunningPanelHeaderLogic.totalCount(activeChats: 1, aggregatedCount: 0, longTaskCount: 0, extraRows: RunningPanelHeaderLogic.extraRows(itemCounts: [0])), 1)
    }
}
