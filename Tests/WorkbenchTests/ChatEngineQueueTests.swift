import XCTest
@testable import Workbench

/// 聊天引擎：重開、停止、接手、換引擎時，排隊的訊息與對話編號不能無聲消失或重複（12/22 審查）。
/// 全部用假 CLI，不連任何模型。
final class ChatEngineQueueTests: XCTestCase {
    private func temporaryDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let sink = EventLog.testSink
        EventLog.testSink = { _, _ in }
        addTeardownBlock {
            EventLog.testSink = sink
            try? FileManager.default.removeItem(at: dir)
        }
        return dir
    }

    /// 假 agy 與假 Copilot：每則記進 trace（「第幾個程序 內容」）；第一個程序的第一輪等到 release 檔出現才結束。
    /// 內容含 FATAL 的那輪以 fatal_error 結束。
    private static let agyScript = #"""
    import json, os, sys, time
    here = os.path.dirname(os.path.abspath(__file__))
    def path(n): return os.path.join(here, n)
    runs = int(open(path("runs")).read()) + 1 if os.path.exists(path("runs")) else 1
    open(path("runs"), "w").write(str(runs))
    trace = open(path("trace"), "a", buffering=1)
    trace.write("start %d %s\n" % (runs, " ".join(sys.argv[1:])))
    def out(o): print(json.dumps(o), flush=True)
    turn = 0
    for line in sys.stdin:
        c = json.loads(line)["message"]["content"]
        text = c if isinstance(c, str) else "".join(b.get("text", "") for b in c)
        turn += 1
        trace.write("%d %s\n" % (runs, text.replace("\n", " ")))
        text = text.split("下面才是使用者這次的訊息。）")[-1]  # 附註會引用取消的那則，不能拿來決定怎麼演
        if "UNREAD" in text: time.sleep(30)
        if "HOLDONCE" in text and not os.path.exists(path("held")):
            open(path("held"), "w").close(); time.sleep(30)
        if "CRASHED" in text: sys.exit(3)
        if "EARLYDEAD" in text: out({"event": "fatal_error", "error": "boom"}); time.sleep(30)
        if "ERRDROP" in text: out({"event": "error", "error": "暫時錯誤"}); continue
        if "ERRLATE" in text: out({"event": "error", "error": "暫時錯誤"}); time.sleep(0.4)
        if "SLOWREAD" in text: time.sleep(0.5)
        out({"event": "step_update", "step_update": {"step_type": "user_input", "step_index": turn, "state": "DONE"}})
        if runs == 1 and turn == 1:
            while not os.path.exists(path("release")): time.sleep(0.01)
        if "READERR" in text: out({"event": "error", "error": "暫時錯誤"}); continue
        if "SILENT" in text:
            while not os.path.exists(path("late")): time.sleep(0.01)
        if "FATAL" in text:
            out({"event": "fatal_error", "error": "boom"})
            time.sleep(30)
        out({"event": "result", "result": {"status": "SUCCESS"}})
    """#

    private static let copilotScript = #"""
    import json, os, sys, time
    here = os.path.dirname(os.path.abspath(__file__))
    def path(n): return os.path.join(here, n)
    runs = int(open(path("runs")).read()) + 1 if os.path.exists(path("runs")) else 1
    open(path("runs"), "w").write(str(runs))
    trace = open(path("trace"), "a", buffering=1)
    trace.write("start %d %s\n" % (runs, " ".join(sys.argv[1:])))
    turn = 0
    for line in sys.stdin:
        m = json.loads(line)
        if "id" not in m or "method" not in m: continue
        r = {}
        if m["method"] in ("session/new", "session/load"): r = {"sessionId": "S"}
        if m["method"] == "session/prompt":
            turn += 1
            trace.write("%d %s\n" % (runs, "".join(b.get("text", "") for b in m["params"]["prompt"])))
            if runs == 1 and turn == 1:
                while not os.path.exists(path("release")): time.sleep(0.01)
            r = {"stopReason": "end_turn"}
        print(json.dumps({"jsonrpc": "2.0", "id": m["id"], "result": r}), flush=True)
    """#

    /// 假 claude：有 --fork-session 時，收到第一則才寫出新編號的紀錄（跟 2.1.354 實測一致）。
    private static let claudeScript = #"""
    import json, os, sys
    here = os.path.dirname(os.path.abspath(__file__))
    a = sys.argv[1:]
    trace = open(os.path.join(here, "trace"), "a", buffering=1)
    trace.write("start " + " ".join(x for x in a if len(x) < 60) + "\n")
    for line in sys.stdin:
        m = json.loads(line)
        if m.get("type") == "user":
            c = m["message"]["content"]
            text = c if isinstance(c, str) else "".join(b.get("text", "") for b in c)
            trace.write("user " + text.replace("\n", " ") + "\n")
            sid = a[a.index("--session-id") + 1] if "--session-id" in a else a[a.index("--resume") + 1]
            open(os.path.join(here, sid + ".written"), "w").close()
            print(json.dumps({"type": "system", "subtype": "init", "session_id": sid}), flush=True)
            if m.get("uuid"): print(json.dumps(dict(m, isReplay=True)), flush=True)
            print(json.dumps({"type": "result", "subtype": "success", "is_error": False, "result": "ok"}), flush=True)
        elif m.get("type") == "control_request":
            print(json.dumps({"type": "control_response", "response": {"subtype": "success", "request_id": m["request_id"], "response": {}}}), flush=True)
    """#

    private func session(_ dir: URL, script: String) throws -> ChatSession {
        let url = dir.appendingPathComponent("fake.py")
        try script.write(to: url, atomically: true, encoding: .utf8)
        let s = ChatSession(claudeSession: UUID(), directory: dir.path)
        s.fakeCLIForTest = url
        addTeardownBlock { s.terminate(); CopilotBridge.setSessionID("", for: s.claudeSession) }
        return s
    }
    /// agy 走既有的 fakeAgyForTest 接縫（sh 腳本），包一層轉給 python。
    private func agySession(_ dir: URL) throws -> ChatSession {
        let s = try session(dir, script: Self.agyScript)
        let sh = dir.appendingPathComponent("fake.sh")
        try "exec /usr/bin/python3 fake.py \"$@\"\n".write(to: sh, atomically: true, encoding: .utf8)
        s.agyModel = "fake"
        s.fakeAgyForTest = (sh, dir.appendingPathComponent("fake.jsonl"), "synthetic")
        return s
    }
    private func copilotSession(_ dir: URL) throws -> ChatSession {
        let s = try session(dir, script: Self.copilotScript)
        s.copilotModel = "auto"
        return s
    }

    private func send(_ s: ChatSession, _ text: String, delivered: @escaping (Bool) -> Void = { _ in }) {
        XCTAssertTrue(s.send(text: text, images: [], uuid: text, deliveryTimeout: nil, onDelivery: delivered, preassembledWireText: text))
    }
    private func spin(_ timeout: TimeInterval = 8, until done: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while !done(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        return done()
    }
    /// 假 CLI 一開就會寫 trace：讀不到是測試本身壞了，要算失敗，不能當成「什麼都沒送」
    private func trace(_ dir: URL, file: StaticString = #filePath, line: UInt = #line) -> [String] {
        guard let text = try? String(contentsOf: dir.appendingPathComponent("trace"), encoding: .utf8), !text.isEmpty else {
            XCTFail("讀不到假 CLI 的 trace", file: file, line: line)
            return []
        }
        return text.split(separator: "\n").map(String.init)
    }
    private func messages(_ dir: URL) -> [String] { trace(dir).filter { !$0.hasPrefix("start") } }
    private func release(_ dir: URL) { FileManager.default.createFile(atPath: dir.appendingPathComponent("release").path, contents: nil) }

    /// 第一則在跑、兩則排隊，中途改設定，放行後兩則都要在新程序裡照順序各送一次。
    private func checkQueueSurvivesRestart(_ s: ChatSession, _ dir: URL, change: (ChatSession) -> Void,
                                           file: StaticString = #filePath, line: UInt = #line) {
        var lost: [String] = [], results: [String] = []
        s.onLost = { lost += $0.map(\.uuid) }
        send(s, "a") { if $0 { results.append("a") } }
        XCTAssertTrue(spin { results == ["a"] }, "第一則要先開工", file: file, line: line)
        send(s, "b") { results.append($0 ? "b" : "b失敗") }
        send(s, "c") { results.append($0 ? "c" : "c失敗") }
        change(s)
        release(dir)
        XCTAssertTrue(spin { results.count >= 3 && s.status == .idle && !s.hasUnacknowledgedInput }, "排隊的兩則要有下文：\(results) \(trace(dir))", file: file, line: line)
        XCTAssertEqual(results, ["a", "b", "c"], file: file, line: line)
        XCTAssertEqual(messages(dir), ["1 a", "2 b", "2 c"], "都在新程序、照順序、各一次", file: file, line: line)
        XCTAssertEqual(trace(dir).filter { $0.hasPrefix("start") }.count, 2, "只重開一次", file: file, line: line)
        XCTAssertEqual(lost, [], file: file, line: line)
    }

    // MARK: 1、6：設定重開

    func testCopilotEffortChangeKeepsQueuedMessages() throws {
        let dir = try temporaryDirectory(), s = try copilotSession(dir)
        checkQueueSurvivesRestart(s, dir) { $0.setEffort("high") }
        XCTAssertTrue(trace(dir).last { $0.hasPrefix("start") }?.contains("intelligence") == true, "新程序帶新的強度")
    }

    func testAgyEffortChangeKeepsQueuedMessages() throws {
        let dir = try temporaryDirectory(), s = try agySession(dir)
        checkQueueSurvivesRestart(s, dir) { $0.setEffort("low") }
    }

    func testAgyPermissionChangeKeepsQueuedMessagesAndApplies() throws {
        let dir = try temporaryDirectory(), s = try agySession(dir)
        var applied: [String] = []
        s.permissionMode = "acceptEdits"
        s.onPermissionMode = { applied.append($0) }
        checkQueueSurvivesRestart(s, dir) { XCTAssertFalse($0.setPermissionMode("plan")) }
        XCTAssertEqual(applied, ["plan"])
        XCTAssertEqual(s.permissionMode, "plan")
        XCTAssertNil(s.pendingPermissionMode)
    }

    /// 重開途中（舊程序還沒退完）再改一次設定：以前會把正在搬的佇列清掉。
    func testChangingAgainWhileReopeningKeepsQueue() throws {
        let dir = try temporaryDirectory(), s = try agySession(dir)
        var again = false
        s.onStatus = { status in
            guard status == .idle, !again else { return }
            again = true
            s.setEffort("medium")
            XCTAssertTrue(s.setPermissionMode("plan"), "新程序還沒開，直接生效")
        }
        checkQueueSurvivesRestart(s, dir) { $0.setEffort("low") }
        XCTAssertTrue(again)
        XCTAssertEqual(s.permissionMode, "plan")
    }

    /// 重開途中按停止：排隊的退回寄件匣，不再送出。
    func testStopWhileReopeningReturnsQueueOnce() throws {
        let dir = try temporaryDirectory(), s = try agySession(dir)
        var lost: [String] = [], started = false
        s.onLost = { lost += $0.map(\.uuid) }
        send(s, "a") { _ in started = true }
        XCTAssertTrue(spin { started })
        send(s, "b"); send(s, "c")
        s.setEffort("low")
        var stopped = false
        s.onStatus = { if $0 == .idle, !stopped { stopped = true; s.interrupt() } }
        release(dir)
        XCTAssertTrue(spin { lost.count >= 2 })
        _ = spin(0.5) { false }
        XCTAssertEqual(lost, ["b", "c"])
        XCTAssertEqual(messages(dir), ["1 a"])
        XCTAssertFalse(s.hasUnacknowledgedInput)
        XCTAssertEqual(s.status, .idle)
    }

    /// 那一輪以 fatal_error 結束、又剛好等著重開：排隊的只能走退回這一條，不能又退回又送出。
    func testFatalErrorWithPendingRestartDoesNotDuplicate() throws {
        let dir = try temporaryDirectory(), s = try agySession(dir)
        var lost: [String] = [], started = false
        s.onLost = { lost += $0.map(\.uuid) }
        send(s, "FATAL") { _ in started = true }
        XCTAssertTrue(spin { started })
        send(s, "b")
        s.setEffort("low")
        release(dir)
        XCTAssertTrue(spin { !lost.isEmpty })
        _ = spin(0.5) { false }
        XCTAssertEqual(lost, ["b"])
        XCTAssertEqual(messages(dir), ["1 FATAL"])
    }

    /// 沒有改設定時：agy 的排隊訊息留在本機，這輪做完才交出去，同一個程序照順序做完。
    func testAgyQueueIsHeldUntilTurnEnds() throws {
        let dir = try temporaryDirectory(), s = try agySession(dir)
        var results: [String] = []
        send(s, "a") { _ in results.append("a") }
        XCTAssertTrue(spin { results == ["a"] })
        send(s, "b") { _ in results.append("b") }
        send(s, "c") { _ in results.append("c") }
        XCTAssertEqual(s.shutdownBuffersForTest[1].compactMap { $0["uuid"] as? String }, ["b", "c"])
        release(dir)
        XCTAssertTrue(spin { results.count == 3 && s.status == .idle })
        XCTAssertEqual(messages(dir), ["1 a", "1 b", "1 c"])
    }

    /// agy 讀了第一則就再也不回結果：後面的不能永遠扣著，要退回一次；遲到的結果不能再觸發送出，也不自動重送。
    func testSilentAgyReturnsHeldMessagesAndLateResultSendsNothing() throws {
        let dir = try temporaryDirectory(), s = try agySession(dir)
        s.agySilenceLimit = 0.3
        var lost: [String] = [], results: [String] = [], notices: [String] = []
        s.onLost = { lost += $0.map(\.uuid) }
        s.onLine = { _, o in if o["subtype"] as? String == "api_retry", let m = o["message"] as? String { notices.append(m) } }
        release(dir)
        send(s, "SILENT") { if $0 { results.append("SILENT") } }
        XCTAssertTrue(spin { results == ["SILENT"] })
        send(s, "b") { results.append($0 ? "b" : "b失敗") }
        send(s, "c") { results.append($0 ? "c" : "c失敗") }
        XCTAssertTrue(spin { lost.count >= 2 && results.count >= 3 })
        XCTAssertEqual(lost, ["b", "c"])
        XCTAssertEqual(results, ["SILENT", "b失敗", "c失敗"])
        XCTAssertTrue(notices.contains { $0.contains("2 則沒有送出") }, "\(notices)")
        XCTAssertEqual(s.status, .working, "正在跑的那輪不動")
        XCTAssertTrue(s.isRunning)
        FileManager.default.createFile(atPath: dir.appendingPathComponent("late").path, contents: nil)
        XCTAssertTrue(spin { s.status == .idle })
        _ = spin(0.5) { false }
        XCTAssertEqual(messages(dir), ["1 SILENT"], "遲到的結果不能把退回的又送出去")
        XCTAssertEqual(lost, ["b", "c"], "只退回一次")
        // 之後照常可用
        send(s, "d") { if $0 { results.append("d") } }
        XCTAssertTrue(spin { results.last == "d" && s.status == .idle })
        XCTAssertEqual(messages(dir), ["1 SILENT", "1 d"])
    }

    /// 兩輪之間（a 做完、b 剛寫進去還沒回送、c 還扣著）狀態是待命，這時按停止：b、c 都要退回，之後不再送。
    func testStopBetweenTurnsReturnsEverything() throws {
        let dir = try temporaryDirectory(), s = try agySession(dir)
        var lost: [String] = [], started = false, stopped = false
        s.onLost = { lost += $0.map(\.uuid) }
        send(s, "a") { _ in started = true }
        XCTAssertTrue(spin { started })
        send(s, "b"); send(s, "c")
        s.onStatus = { status in
            guard status == .idle, !stopped else { return }
            stopped = true
            s.interrupt()
        }
        release(dir)
        XCTAssertTrue(spin { lost.count >= 2 })
        _ = spin(0.5) { false }
        XCTAssertEqual(lost, ["b", "c"])
        XCTAssertFalse(messages(dir).contains("1 c"))
        XCTAssertFalse(s.hasUnacknowledgedInput)
        XCTAssertFalse(s.isRunning)
        XCTAssertEqual(s.status, .idle)
    }

    /// 還沒被 agy 讀到就取消的（第一則就停、兩輪之間停）：下一輪實際送出的內容不能有原文，只說取消了。
    func testUnreadCancelledTextIsNotSentToNextTurn() throws {
        for betweenTurns in [false, true] {
            let dir = try temporaryDirectory(), s = try agySession(dir)
            release(dir)
            if betweenTurns { send(s, "a") }
            send(s, "機密UNREAD原文")
            let url = dir.appendingPathComponent("trace")
            XCTAssertTrue(spin { (try? String(contentsOf: url, encoding: .utf8))?.contains("機密UNREAD原文") == true }, "前提：已寫進管線")
            s.interrupt()
            XCTAssertTrue(spin { !s.isRunning })
            send(s, "下一則")
            XCTAssertTrue(spin { self.messages(dir).last?.contains("下一則") == true })
            let next = try XCTUnwrap(messages(dir).last)
            XCTAssertTrue(next.hasPrefix("2 "), next)
            XCTAssertTrue(next.contains("上一則已被使用者取消，不用處理"), next)
            XCTAssertFalse(next.contains("機密") || next.contains("原文"), next)
        }
    }

    /// 已經讀到、做到一半才停的：agy 的歷史裡有那則，照舊附上是哪一則。
    func testReadThenCancelledTextIsStillNamed() throws {
        let dir = try temporaryDirectory(), s = try agySession(dir)
        var read = false
        send(s, "做到一半的SILENT") { read = $0 }
        XCTAssertTrue(spin { read })
        s.interrupt()
        XCTAssertTrue(spin { !s.isRunning })
        send(s, "下一則")
        XCTAssertTrue(spin { self.messages(dir).last?.contains("下一則") == true })
        let next = try XCTUnwrap(messages(dir).last)
        XCTAssertTrue(next.contains("取消了 「做到一半的SILENT」"), next)
        XCTAssertFalse(next.contains("上一則已被使用者取消"), next)
    }

    /// 等假 agy 收到內容含 text 的那則，回傳它實際收到的整行
    private func received(_ dir: URL, _ text: String) throws -> String {
        let url = dir.appendingPathComponent("trace")
        func line() -> String? { (try? String(contentsOf: url, encoding: .utf8))?.split(separator: "\n").last { $0.contains(text) }.map(String.init) }
        XCTAssertTrue(spin { line() != nil }, "假 agy 沒收到 \(text)")
        return try XCTUnwrap(line())
    }

    /// A 做到一半停掉，接著的一則或兩則都還沒被讀到又停：下一則要同時交代 A（附原文）和「上一則已取消」（不附原文）。
    /// 交代到一次就清掉，之後成功的、再停的都不再提 A。
    func testCancelledChainIsToldOnceWithoutUnreadText() throws {
        for unread in [["機密UNREAD甲"], ["機密UNREAD甲", "機密UNREAD乙"]] {
            let dir = try temporaryDirectory(), s = try agySession(dir)
            func stop() { s.interrupt(); XCTAssertTrue(spin { !s.isRunning }) }
            var read = false
            send(s, "做到一半SILENT") { read = $0 }
            XCTAssertTrue(spin { read })
            stop()
            for text in unread {
                send(s, text)
                XCTAssertTrue(try received(dir, text).contains("取消了 「做到一半SILENT」"))
                stop()
            }
            send(s, "第三則")
            let told = try received(dir, "第三則")
            XCTAssertTrue(told.contains("取消了 「做到一半SILENT」"), told)
            XCTAssertTrue(told.contains("不要接著做"), told)
            XCTAssertTrue(told.contains("上一則已被使用者取消，不用處理"), told)
            XCTAssertEqual(told.components(separatedBy: "自動附註").count - 1, 1, told)
            XCTAssertFalse(told.contains("機密"), told)
            XCTAssertTrue(spin { s.status == .idle && !s.hasUnacknowledgedInput })
            // 同一個程序的下一則：不再附
            send(s, "第四則")
            XCTAssertTrue(try received(dir, "第四則").hasSuffix(" 第四則"))
            XCTAssertFalse(try received(dir, "第四則").contains("附註"))
            XCTAssertTrue(spin { s.status == .idle && !s.hasUnacknowledgedInput })
            // 之後再停一次：只提新停的那則，不再提 A
            read = false
            send(s, "後來SILENT") { read = $0 }
            XCTAssertTrue(spin { read })
            stop()
            send(s, "第五則")
            let later = try received(dir, "第五則")
            XCTAssertTrue(later.contains("取消了 「後來SILENT」"), later)
            XCTAssertFalse(later.contains("做到一半") || later.contains("上一則已被"), later)
        }
    }

    /// 開一段假 agy，讓 A 讀到、做到一半後按停止
    private func sessionWithStoppedA(_ dir: URL) throws -> ChatSession {
        let s = try agySession(dir)
        var read = false
        send(s, "做到一半SILENT") { read = $0 }
        XCTAssertTrue(spin { read })
        s.interrupt()
        XCTAssertTrue(spin { !s.isRunning })
        return s
    }
    private func settled(_ s: ChatSession) -> Bool { spin { s.status == .idle && !s.hasUnacknowledgedInput } }
    private let toldA = "取消了 「做到一半SILENT」"

    /// A 停 → B 還沒被讀到 → C 插話：C 要說 A 已停，而且不能叫它「再接著做」；B 沒取消，照樣在後面送，不再附。
    func testSteerWhileUnreadStillTellsCancelledAndNotToContinue() throws {
        let dir = try temporaryDirectory(), s = try sessionWithStoppedA(dir)
        var lost: [String] = []
        s.onLost = { lost += $0.map(\.uuid) }
        send(s, "乙HOLDONCE")
        XCTAssertTrue(try received(dir, "乙HOLDONCE").contains(toldA))
        XCTAssertTrue(s.send(text: "急件", images: [], uuid: "急件", now: true, deliveryTimeout: nil, preassembledWireText: "急件"))
        let urgent = try received(dir, "急件")
        XCTAssertTrue(urgent.contains(toldA) && urgent.contains("不要接著做"), urgent)
        XCTAssertTrue(urgent.contains("這則是插話"), urgent)
        XCTAssertFalse(urgent.contains("再接著做"), urgent)
        XCTAssertFalse(urgent.contains("上一則已被") || urgent.contains("乙HOLDONCE"), urgent)
        XCTAssertTrue(settled(s))
        XCTAssertEqual(messages(dir).last, "3 乙HOLDONCE", "沒取消的那則照樣送、不重複附註")
        XCTAssertEqual(lost, [])
    }

    /// 帶附註的 B 還沒被讀到就遇到非 fatal 的錯誤：附註算還沒交代，C 再帶一次。不重開程序、不退回。
    func testNonFatalErrorBeforeReadTellsAgain() throws {
        let dir = try temporaryDirectory(), s = try sessionWithStoppedA(dir)
        var lost: [String] = [], failed = false
        s.onLost = { lost += $0.map(\.uuid) }
        s.onLine = { _, o in if (o["result"] as? String)?.contains("暫時錯誤") == true { failed = true } }
        send(s, "乙ERRDROP")
        XCTAssertTrue(try received(dir, "乙ERRDROP").contains(toldA))
        XCTAssertTrue(spin { failed && s.status == .idle })
        send(s, "第三則")
        let told = try received(dir, "第三則")
        XCTAssertTrue(told.hasPrefix("2 ") && told.contains(toldA), told)
        XCTAssertFalse(told.contains("乙ERRDROP"), told)
        XCTAssertEqual(lost, [])
    }

    /// 兩輪之間：前一輪（/compact）剛做完、帶附註的 B 剛寫進去還沒被讀到就出錯，後面還排著 C。
    /// B 之後照常被讀到，C 接著送並再講一次；順序不變、都不退回，交代過就不再附。
    func testNonFatalErrorBetweenTurnsKeepsOrderAndNote() throws {
        let dir = try temporaryDirectory(), s = try sessionWithStoppedA(dir)
        var lost: [String] = [], results: [String] = []
        s.onLost = { lost += $0.map(\.uuid) }
        for text in ["/compact", "乙ERRLATE", "第三則"] { send(s, text) { results.append($0 ? text : text + "失敗") } }
        XCTAssertTrue(try received(dir, "乙ERRLATE").contains(toldA))
        XCTAssertTrue(try received(dir, "第三則").contains(toldA))
        XCTAssertTrue(spin { results.count == 3 })
        XCTAssertTrue(settled(s))
        XCTAssertEqual(results, ["/compact", "乙ERRLATE", "第三則"])
        send(s, "第四則")
        XCTAssertEqual(try received(dir, "第四則"), "2 第四則")
        XCTAssertTrue(settled(s))
        XCTAssertEqual(lost, [])
    }

    /// 已經讀到的那則做到一半遇到非 fatal 錯誤，接著連送兩則：同一個程序照順序做完，不退回；附註早就交代過，不再附。
    func testNonFatalErrorAfterReadKeepsFollowingMessages() throws {
        let dir = try temporaryDirectory(), s = try sessionWithStoppedA(dir)
        var lost: [String] = [], results: [String] = [], failed = false
        s.onLost = { lost += $0.map(\.uuid) }
        s.onLine = { _, o in if (o["result"] as? String)?.contains("暫時錯誤") == true { failed = true } }
        send(s, "甲READERR") { results.append($0 ? "甲" : "甲失敗") }
        XCTAssertTrue(spin { failed && s.status == .idle && results == ["甲"] })
        for text in ["乙", "丙"] { send(s, text) { results.append($0 ? text : text + "失敗") } }
        XCTAssertTrue(spin { results.count == 3 })
        XCTAssertTrue(settled(s))
        XCTAssertEqual(results, ["甲", "乙", "丙"])
        XCTAssertEqual(messages(dir).suffix(2), ["2 乙", "2 丙"])
        XCTAssertEqual(lost, [])
    }

    /// B 還沒被讀到，agy 就 fatal_error 或直接當掉：附註要收回來，下一則重新交代 A。
    func testCancelledNoteSurvivesCrashAndFatalError() throws {
        for how in ["CRASHED", "EARLYDEAD"] {
            let dir = try temporaryDirectory(), s = try sessionWithStoppedA(dir)
            var lost: [String] = []
            s.onLost = { lost += $0.map(\.uuid) }
            send(s, "乙" + how)
            XCTAssertTrue(spin { !lost.isEmpty }, how)
            XCTAssertEqual(lost, ["乙" + how.lowercased()], how)
            send(s, "第三則")
            let told = try received(dir, "第三則")
            XCTAssertTrue(told.contains(toldA), told)
            XCTAssertFalse(told.contains("乙"), told)
            XCTAssertTrue(settled(s), how)
        }
    }

    /// agy 剛退出、收尾還沒輪到主執行緒跑就馬上重送：新的 agy 也要拿到附註，而且交代過就不再冒出來。
    func testResendBeforeExitHandlerStillTellsCancelled() throws {
        let dir = try temporaryDirectory(), s = try sessionWithStoppedA(dir)
        send(s, "乙CRASHED")
        // 只等、不跑 RunLoop：terminationHandler 排到主執行緒的收尾這時還沒執行
        let end = Date().addingTimeInterval(8)
        while s.isRunning, Date() < end { Thread.sleep(forTimeInterval: 0.01) }
        XCTAssertFalse(s.isRunning, "假 agy 要先退出")
        var read = false
        send(s, "第三則") { read = $0 }
        let told = try received(dir, "第三則")
        XCTAssertTrue(told.hasPrefix("3 ") && told.contains(toldA), told)
        XCTAssertTrue(spin { read && s.status == .idle })
        send(s, "第四則")
        XCTAssertEqual(try received(dir, "第四則"), "3 第四則")
        // 再換一個程序也不會把舊附註帶回來
        XCTAssertTrue(spin { s.status == .idle })
        s.terminate()
        send(s, "第五則")
        XCTAssertEqual(try received(dir, "第五則"), "4 第五則")
    }

    /// agy 沒開成功：附註留著，下一次開成功時照樣交代。
    func testCancelledNoteSurvivesFailedLaunch() throws {
        let dir = try temporaryDirectory(), s = try sessionWithStoppedA(dir)
        let good = try XCTUnwrap(s.fakeAgyForTest)
        s.fakeAgyForTest = (dir.appendingPathComponent("沒有這個資料夾/fake.sh"), good.transcript, good.conversation)
        XCTAssertFalse(s.send(text: "乙", images: [], uuid: "乙", deliveryTimeout: nil, preassembledWireText: "乙"))
        XCTAssertFalse(s.isRunning)
        s.fakeAgyForTest = good
        send(s, "第三則")
        let told = try received(dir, "第三則")
        XCTAssertTrue(told.contains(toldA), told)
        XCTAssertFalse(told.contains("乙"), told)
        XCTAssertTrue(settled(s))
    }

    /// 中間夾 /compact（不能附註）：附註留到下一則一般訊息，之後不再附。
    func testCompactInCancelledChainKeepsNoteForNextMessage() throws {
        let dir = try temporaryDirectory(), s = try sessionWithStoppedA(dir)
        send(s, "/compact")
        XCTAssertEqual(try received(dir, "/compact"), "2 /compact")
        XCTAssertTrue(settled(s))
        send(s, "第三則")
        XCTAssertTrue(try received(dir, "第三則").contains(toldA))
        XCTAssertTrue(settled(s))
        send(s, "第四則")
        XCTAssertEqual(try received(dir, "第四則"), "2 第四則")
        XCTAssertTrue(settled(s))
    }

    /// 一直停也不會讓附註越來越長：同一則只留一次，附原文的最多 5 則、各 200 字。
    func testCancelledNoteIsDeduplicatedAndBounded() throws {
        XCTAssertEqual(AgyBridge.mergedCancelled(["a", nil, "b", nil, "a"]), ["b", nil, "a"])
        var list: [String?] = []
        for i in 0..<50 { list = AgyBridge.mergedCancelled(list + ["第\(i)則" + String(repeating: "長", count: 500), nil]) }
        XCTAssertEqual(list.count, 6)
        XCTAssertTrue(list.first??.hasPrefix("第45則") == true && list.last == .some(nil))
        let b = AgyBridge(session: UUID(), model: "fake", transcriptURL: try temporaryDirectory().appendingPathComponent("t.jsonl"))
        b.cancelled = list
        let wire = try XCTUnwrap(b.outgoing(["type": "user", "uuid": "x", "message": ["role": "user", "content": "新的"]]))
        let text = try XCTUnwrap((wire["message"] as? [String: Any])?["content"] as? String)
        XCTAssertLessThan(text.count, 1300)
        XCTAssertTrue(text.contains("更早被取消的也一樣") && text.hasSuffix("新的"))
    }

    /// 閒置比時限還久之後連送兩則：閒置的時間不算，後面那則不能馬上被退回。
    func testIdleTimeBeforeTurnDoesNotCountAsSilence() throws {
        let dir = try temporaryDirectory(), s = try agySession(dir)
        s.agySilenceLimit = 2
        var lost: [String] = [], results: [String] = []
        s.onLost = { lost += $0.map(\.uuid) }
        release(dir)
        send(s, "a") { if $0 { results.append("a") } }
        XCTAssertTrue(spin { results == ["a"] && s.status == .idle })
        _ = spin(2.3) { false }
        send(s, "SLOWREAD") { results.append($0 ? "SLOWREAD" : "SLOWREAD失敗") }
        send(s, "c") { results.append($0 ? "c" : "c失敗") }
        XCTAssertTrue(spin { results.count == 3 && s.status == .idle })
        XCTAssertEqual(lost, [])
        XCTAssertEqual(results, ["a", "SLOWREAD", "c"])
        XCTAssertEqual(messages(dir), ["1 a", "1 SLOWREAD", "1 c"])
    }

    /// 兩個工具同時跑：先做完的那個不能取消另一個的放寬時限，全部結束才算沒有工具在跑。
    func testOverlappingToolsKeepRunningUntilAllFinish() throws {
        let b = AgyBridge(session: UUID(), model: "fake", transcriptURL: try temporaryDirectory().appendingPathComponent("t.jsonl"))
        func tool(_ i: Int, _ state: String) {
            let body: [String: Any] = ["step_type": "tool", "step_index": i, "state": state, "tool_info": ["name": "run_command"]]
            _ = b.incoming(["event": "step_update", "step_update": body])
        }
        XCTAssertFalse(b.toolRunning)
        tool(1, "ACTIVE"); tool(2, "ACTIVE")
        tool(2, "DONE")
        XCTAssertTrue(b.toolRunning, "1 還在跑")
        tool(3, "ACTIVE"); tool(1, "ERROR")
        XCTAssertTrue(b.toolRunning, "3 還在跑")
        tool(3, "DONE")
        XCTAssertFalse(b.toolRunning)
        tool(4, "ACTIVE")
        _ = b.incoming(["event": "result", "result": ["status": "SUCCESS"]])
        XCTAssertFalse(b.toolRunning, "這輪結束就清掉")
    }

    // MARK: 2：接手

    func testForkKeepsOldSessionUntilNewTranscriptExists() throws {
        let dir = try temporaryDirectory(), s = try session(dir, script: Self.claudeScript)
        let old = s.claudeSession
        var forked: [UUID] = []
        s.onForked = { forked.append($0) }
        s.forkTranscriptExistsForTest = { FileManager.default.fileExists(atPath: dir.appendingPathComponent($0.uuidString.lowercased() + ".written").path) }
        s.forkFrom = old
        XCTAssertTrue(s.start())
        _ = spin(1) { false }
        XCTAssertEqual(s.claudeSession, old, "還沒送訊息，新對話不存在，不能換編號")
        XCTAssertEqual(s.forkFrom, old)
        XCTAssertEqual(forked, [])
        s.terminate(reason: .settingRestart)
        XCTAssertEqual(s.claudeSession, old)
        XCTAssertEqual(s.forkFrom, old, "中途結束要能再接一次")

        var delivered = false
        send(s, "接著問") { delivered = $0 }
        XCTAssertTrue(spin { delivered && s.status == .idle })
        XCTAssertEqual(forked.count, 1)
        XCTAssertEqual(s.claudeSession, forked.first)
        XCTAssertNotEqual(s.claudeSession, old)
        XCTAssertNil(s.forkFrom)
        let starts = trace(dir).filter { $0.hasPrefix("start") }
        XCTAssertEqual(starts.count, 2)
        for start in starts {
            XCTAssertTrue(start.contains("--fork-session --resume \(old.uuidString.lowercased())"), "兩次都要從原本那段分叉：\(start)")
        }
    }

    // MARK: 7：回到預設強度

    func testClaudeResetEffortSendsAuto() throws {
        let s = ChatSession(claudeSession: UUID(), directory: try temporaryDirectory().path)
        var sent: [String] = []
        s.outgoingWriteForTest = { sent.append(($0["message"] as? [String: Any])?["content"] as? String ?? ""); return true }
        s.setEffort(nil)
        XCTAssertEqual(sent, [], "沒在跑：下次開不帶強度就好")
        s.isRunningForTest = true
        s.setEffort("max")
        s.setEffort(nil)
        XCTAssertEqual(sent, ["/effort max", "/effort auto"])
    }

    // MARK: 9：背景通知

    func testOwnMessageMentioningTaskNotificationIsAcknowledged() throws {
        let s = ChatSession(claudeSession: UUID(), directory: try temporaryDirectory().path)
        s.isRunningForTest = true
        s.outgoingWriteForTest = { _ in true }
        for content in ["<task-notification>x</task-notification> 這是什麼", [["type": "text", "text": "看這段 <task-notification>"]]] as [Any] {
            var delivered: Bool?
            XCTAssertTrue(s.send(text: "t", images: [], uuid: "m1", deliveryTimeout: nil, onDelivery: { delivered = $0 }, preassembledWireText: "t"))
            s.processClaudeEvent(line: "", event: ["type": "user", "isReplay": true, "uuid": "m1", "message": ["role": "user", "content": content]])
            XCTAssertFalse(s.hasUnacknowledgedInput)
            XCTAssertTrue(spin(1) { delivered == true })
            s.processClaudeEvent(line: "", event: ["type": "result", "subtype": "success", "is_error": false])
        }
    }

    func testRealTaskNotificationStillCountsAsBackground() throws {
        let events: [[String: Any]] = [
            ["type": "system", "subtype": "task_notification"],
            ["type": "user", "isReplay": true, "uuid": "other", "origin": ["kind": "task-notification"], "message": ["role": "user", "content": "done"]],
            ["type": "user", "message": ["role": "user", "content": "<task-notification>\n<task-id>1</task-id></task-notification>"]],
        ]
        for event in events {
            let s = ChatSession(claudeSession: UUID(), directory: try temporaryDirectory().path)
            s.isRunningForTest = true
            s.processClaudeEvent(line: "", event: event)
            XCTAssertTrue(s.isAwaitingBackgroundFollowUp, "\(event)")
            XCTAssertEqual(s.status, .idle)
        }
        let peer = ChatSession(claudeSession: UUID(), directory: try temporaryDirectory().path)
        peer.processClaudeEvent(line: "", event: ["type": "user", "origin": ["kind": "peer"], "message": ["role": "user", "content": "<task-notification> 是什麼"]])
        XCTAssertFalse(peer.isAwaitingBackgroundFollowUp)
    }

    // MARK: 3：換引擎

    private func theme() -> Theme {
        Theme(font: NSFont.monospacedSystemFont(ofSize: 14, weight: .regular),
              boldFont: NSFont.monospacedSystemFont(ofSize: 14, weight: .bold),
              lineSpacing: 1, light: Theme.defaultLight, dark: Theme.defaultDark)
    }

    @MainActor
    private func pane(mode: String?) throws -> (pane: ChatPane, session: ChatSession, stored: () -> [String?], notices: () -> [String]) {
        _ = NSApplication.shared
        let s = ChatSession(claudeSession: UUID(), directory: try temporaryDirectory().path)
        let p = ChatPane(session: s, theme: theme())
        p.jsEvaluatorForTest = { _ in }
        p.persistOwnActivityHandler = { _, _ in }
        p.applyPermissionMode(mode)
        final class Box { var stored: [String?] = [] }
        let box = Box()
        p.onPermissionModeChange = { box.stored.append($0) }
        return (p, s, { box.stored }, { p.modelSelectionProbeNotices })
    }

    @MainActor
    func testSwitchingToSilentAutoEngineDropsToDefault() throws {
        let general = Prefs.shared.permissionMode
        Prefs.shared.permissionMode = "auto"
        defer { Prefs.shared.permissionMode = general }
        for target in ["agy:gemini-4-neon-high", "copilot:auto"] {
            for mode in ["auto", nil] as [String?] {
                let f = try pane(mode: mode)
                f.pane.applyModel(target)
                XCTAssertEqual(f.session.confirmedMode, "default", "\(target) \(mode ?? "照一般預設")")
                XCTAssertEqual(f.stored(), mode == nil && target.hasPrefix("copilot") ? [] : ["default"], "寫回聊天室設定；Copilot 沒選過就是每次都問，不用改存檔")
                XCTAssertTrue(f.notices().contains { $0.contains("⇧ Tab") }, "要說明")
            }
            let kept = try pane(mode: "acceptEdits")
            kept.pane.applyModel(target)
            XCTAssertEqual(kept.session.permissionMode, "acceptEdits")
            let confirmed = try pane(mode: "auto")
            confirmed.pane.skipPermissionConfirmationForTest()
            confirmed.pane.applyModel(target)
            XCTAssertEqual(confirmed.session.permissionMode, "auto", "這段確認過就不再降")
            let restored = try pane(mode: nil)
            restored.pane.applyModel(target, restoring: true)
            XCTAssertNil(restored.session.permissionMode, "建格還原不是換引擎")
            XCTAssertEqual(restored.notices(), [])
        }
        let codex = try pane(mode: "auto")
        codex.pane.applyModel("codex:gpt-6.3-astra")
        XCTAssertEqual(codex.session.permissionMode, "auto", "Codex 的自動會問，不用降")
    }

    @MainActor
    func testStoreOnlySwitchToSilentAutoEngineDropsToDefault() throws {
        let general = Prefs.shared.permissionMode
        Prefs.shared.permissionMode = "auto"
        defer { Prefs.shared.permissionMode = general }
        let dir = try temporaryDirectory(), store = Store(directory: dir)
        let id = store.createConversation(in: store.addProject(path: dir.path).id).id
        let i = try XCTUnwrap(store.conversations.firstIndex { $0.id == id })
        for (mode, target, stored) in [("auto", "agy:gemini-4-neon-high", "default"), (nil, "agy:gemini-4-neon-high", "default"),
                                       ("auto", "copilot:auto", "default"), (nil, "copilot:auto", nil)] as [(String?, String, String?)] {
            store.conversations[i].model = "opus"
            store.conversations[i].permissionMode = mode
            store.storeModel(id, model: target, effort: nil)
            XCTAssertEqual(store.conversation(id)?.permissionMode, stored, "\(target) \(mode ?? "沒選過")")
        }
        store.conversations[i].model = "opus"
        store.conversations[i].permissionMode = "auto"
        store.storeModel(id, model: "sonnet", effort: nil)
        XCTAssertEqual(store.conversation(id)?.permissionMode, "auto", "Claude 之間換模型不動")
    }

    // MARK: 12：停止後放回輸入框

    @MainActor
    func testSynchronousStopRestoresSentTextOnce() throws {
        let f = try pane(mode: "default")
        let bar = f.pane.inputBar
        bar.onSend = { _, _, _ in true }
        bar.onStop = { bar.busy = false }      // agy、本機、Apple：停止當下就變待命
        bar.textView.string = "剛送出的字"
        bar.testSend()
        XCTAssertEqual(bar.textView.string, "")
        bar.busy = true
        bar.interruptAndRestore()
        XCTAssertEqual(bar.textView.string, "剛送出的字")

        // 同一則也會從寄件匣退回（引擎還沒讀到）：認成同一份，不說「輸入框有字先沒放回」，之後也不再冒出一次
        let outbox = OutboxPersistence(directory: try temporaryDirectory(), conversationID: UUID())
        try outbox.append(id: "m1", text: "剛送出的字", wireText: "剛送出的字", quotes: [], filePaths: [], images: [], transcriptURLs: [], imageDrafts: [])
        f.session.outboxPersistence = outbox
        f.session.onLost?([(uuid: "m1", text: "剛送出的字", images: [], quotes: [])])
        XCTAssertEqual(bar.textView.string, "剛送出的字")
        XCTAssertEqual(f.notices(), [])
        // 別的內容照舊留在寄件匣並說明
        try outbox.append(id: "m2", text: "另一則", wireText: "另一則", quotes: [], filePaths: [], images: [], transcriptURLs: [], imageDrafts: [])
        f.session.onLost?([(uuid: "m2", text: "另一則", images: [], quotes: [])])
        XCTAssertEqual(bar.textView.string, "剛送出的字")
        XCTAssertEqual(f.notices().count, 1)
    }

    /// 這輪做完才停（非同步停止的引擎）：做完的那則不該被放回。
    @MainActor
    func testFinishedTurnIsNotRestored() throws {
        let bar = try pane(mode: "default").pane.inputBar
        bar.onSend = { _, _, _ in true }
        bar.onStop = {}
        bar.textView.string = "做完的"
        bar.testSend()
        bar.busy = true
        bar.busy = false
        bar.interruptAndRestore()
        XCTAssertEqual(bar.textView.string, "")
    }

    /// 文字一樣、附件不同就是兩份：草稿與寄件匣都要留著。
    @MainActor
    func testSameTextDifferentAttachmentsKeepsBothCopies() throws {
        func png(_ color: NSColor) throws -> Data {
            let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2, bitsPerSample: 8, samplesPerPixel: 4,
                                                     hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            for x in 0..<2 { for y in 0..<2 { rep.setColor(color, atX: x, y: y) } }
            return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        }
        let red = try png(NSColor(deviceRed: 1, green: 0, blue: 0, alpha: 1)), blue = try png(NSColor(deviceRed: 0, green: 0, blue: 1, alpha: 1))
        XCTAssertNotEqual(red, blue, "測試前提：兩張圖要真的不同")
        let quote = MessageQuote(qid: "q", role: "assistant", text: "引用")
        let text = "看這張 " + ChatInputBar.imageToken(1)
        func image(_ d: Data) -> DraftPersistence.Image { .init(data: d, mediaType: "image/png", no: 1, edited: false) }
        // (名稱, 草稿圖, 寄件匣圖, 寄件匣引用, 寄件匣檔案, 是不是同一份)
        let cases: [(String, Data, Data, [MessageQuote], [String], Bool)] = [
            ("完全相同", red, red, [], [], true),
            ("圖片內容不同", red, blue, [], [], false),
            ("引用不同", red, red, [quote], [], false),
            ("檔案不同", red, red, [], ["/tmp/a.txt"], false),
        ]
        for (name, draftImage, outboxImage, quotes, files, same) in cases {
            let dir = try temporaryDirectory(), id = UUID()
            let f = try pane(mode: "default")
            f.pane.conversationID = id
            f.pane.configureDraftPersistence(directory: dir)
            let outbox = try XCTUnwrap(f.session.outboxPersistence)
            try outbox.append(id: "m1", text: text, wireText: text, quotes: quotes, filePaths: files,
                              images: [(outboxImage, "image/png")], transcriptURLs: [], imageDrafts: [image(outboxImage)])
            let bar = f.pane.inputBar
            bar.textView.string = text
            bar.restoreImages([image(draftImage)])
            XCTAssertTrue(f.pane.flushDraft())
            f.session.onLost?([(uuid: "m1", text: text, images: [], quotes: [])])
            XCTAssertTrue(f.pane.flushDraft())
            XCTAssertEqual(try outbox.read().map(\.id), ["m1"], "\(name)：寄件匣原件要在")
            let draft = DraftPersistence(directory: dir, conversationID: id).read()
            if same {
                XCTAssertNil(draft, "\(name)：由寄件匣保管，不重複存")
            } else {
                XCTAssertEqual(draft?.text, text, "\(name)：草稿也要在")
                XCTAssertEqual(f.notices().count, 1, "\(name)：要說明還有一則沒放回")
            }
            // 寄件匣那份不見了：草稿就不能刪
            if same {
                // ⌘ Q：草稿資料夾寫不進去時，寄件匣還留著原文就不擋；寄件匣也沒有了就要照實說沒存好
                let drafts = dir.appendingPathComponent("drafts")
                let quit = { f.pane.beginDraftSaveBeforeQuit(deadline: Date().addingTimeInterval(2))() }
                try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: drafts.path)
                defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: drafts.path) }
                XCTAssertTrue(quit(), "寄件匣還有原文，不擋結束")
                try outbox.remove(ids: ["m1"])
                XCTAssertFalse(quit(), "兩邊都沒有原文，不能說存好了")
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: drafts.path)
                XCTAssertTrue(f.pane.flushDraft())
                XCTAssertEqual(DraftPersistence(directory: dir, conversationID: id).read()?.text, text, "寄件匣沒有了就要自己存")
            }
        }
    }

    // MARK: 3：重開後的模式

    @MainActor
    func testDowngradeSurvivesReopenAndExplicitAutoIsKept() throws {
        let general = Prefs.shared.permissionMode
        Prefs.shared.permissionMode = "auto"
        defer { Prefs.shared.permissionMode = general }
        _ = NSApplication.shared
        for target in ["agy:gemini-4-neon-high", "copilot:auto"] {
            for (start, before, after, effective) in [("opus", "auto", "default", "default"), ("opus", nil, target.hasPrefix("copilot") ? nil : "default", "default"), (target, "auto", "auto", "auto")] as [(String, String?, String?, String)] {
                let dir = try temporaryDirectory()
                let store = Store(directory: dir)
                let id = store.createConversation(in: store.addProject(path: dir.path).id).id
                let i = try XCTUnwrap(store.conversations.firstIndex { $0.id == id })
                store.conversations[i].model = start
                store.conversations[i].permissionMode = before
                let first = Workspace(store: store, theme: theme())
                let pane = try XCTUnwrap(first.pane(for: store.conversations[i]) as? ChatPane)
                pane.jsEvaluatorForTest = { _ in }
                if start != target { pane.selectModelFromMenu(target) }
                XCTAssertEqual(store.conversation(id)?.permissionMode, after, "\(target) \(before ?? "沒存")：存檔")
                first.close(id)
                // 從存檔重新讀一次，不是沿用記憶體裡的
                store.saveNow()
                let reopenedStore = Store(directory: dir)
                let saved = try XCTUnwrap(reopenedStore.conversation(id))
                XCTAssertEqual(saved.model, target)
                XCTAssertEqual(saved.permissionMode, after)
                let second = Workspace(store: reopenedStore, theme: theme())
                let reopened = try XCTUnwrap(second.pane(for: saved) as? ChatPane)
                XCTAssertEqual(reopened.session.confirmedMode, effective, "\(target) \(before ?? "沒存")：重開")
                second.close(id)
            }
        }
    }
}
