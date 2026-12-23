import XCTest
@testable import Workbench

/// 12/22 第二輪審查 6 區第 3、4、6 條：按停止的派工要收尾並通知一次；send --wait 認訊息編號、沒等到也要通知。
final class DispatchStopAndWaitTests: XCTestCase {
    private var dir: URL!
    private var store: Store!
    private var chief: Conversation!
    private var worker: Conversation!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("dispatch-stop-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        store = Store(directory: dir)
        store.conversations = []; store.sessions = []; store.status = [:]
        let group = ConvGroup(name: "組")
        let project = Project(name: "p", path: dir.path, groupID: group.id)
        chief = Conversation(projectID: project.id, title: "總指揮"); chief.groupID = group.id
        worker = Conversation(projectID: project.id, title: "施工"); worker.groupID = group.id; worker.model = "codex:gpt-6.3-astra"
        store.groups = [group]; store.projects = [project]; store.conversations = [chief, worker]
        store.sessions = [SessionLayout(name: "組", windows: [], groups: [group.id], chief: chief.id)]
        XCTAssertTrue(store.saveNow())
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private let stopped: [String: Any] = ["type": "result", "subtype": "stopped", "stopped": true, "is_error": false, "result": "已停止"]
    private func ok(_ s: String) -> [String: Any] { ["type": "result", "subtype": "success", "is_error": false, "result": s] }

    private func dispatch(_ id: String, wait: Bool = false, started: Bool = true) {
        let i = store.conversations.firstIndex { $0.id == worker.id }!
        let n = (store.conversations[i].commanderDispatchSequence ?? 0) + 1
        store.conversations[i].commanderDispatchSequence = n
        store.conversations[i].commanderDispatches = (store.conversations[i].commanderDispatches ?? [])
            + [CommanderDispatch(messageID: id, assignerID: chief.id, sequence: n, started: started, state: started ? .running : .queued, createdAt: Date(), waitMode: wait)]
    }
    private func state(_ id: String) -> CommanderDispatchState? {
        store.conversation(worker.id)?.commanderDispatches?.first { $0.messageID == id }?.effectiveState
    }
    private func result(_ e: [String: Any], replies: DispatchTurnReplies = .shared) -> [CommanderDispatch] {
        CommanderDispatch.notifiableAfterResult(store.applyCommanderDispatchEvent(conversationID: worker.id, messageID: "", event: e, replies: replies))
    }

    // MARK: 第 3 條

    func testStoppedDispatchIsClosedAndLaterAnswerDoesNotNotify() {
        dispatch("d1")
        dispatch("d2-queued", started: false)
        XCTAssertEqual(result(stopped).map(\.messageID), ["d1"], "停止當下通知一次")
        XCTAssertEqual(state("d1"), .cancelled)
        XCTAssertEqual(state("d2-queued"), .queued, "還在排隊的不受影響")
        XCTAssertTrue(result(stopped).isEmpty, "再停一次不重複通知")
        XCTAssertTrue(result(ok("別的問題的回答")).isEmpty, "之後的對話不可以觸發完成通知")
        XCTAssertEqual(Store(directory: dir).conversation(worker.id)?.commanderDispatches?.first { $0.messageID == "d1" }?.effectiveState, .cancelled, "有存檔")
        XCTAssertNotNil(store.existingDispatchState(messageID: "d1"), "同一個編號重送仍然擋得住")
    }

    /// CommanderStuck 不會另外再送一則「已停止」
    func testStopNoticeIsNotDuplicatedBySupervisor() {
        dispatch("d1")
        var notices: [String] = []
        let stuck = CommanderStuck.makeForTest(store: store) { notices.append($1) }
        stuck.output(worker.id, event: ["type": "assistant"])
        stuck.output(worker.id, event: stopped)
        XCTAssertEqual(notices.count + result(stopped).count, 1)
    }

    func testStopRequesterIsRememberedOnceAndExpires() {
        let r = DispatchStopRequests()
        r.note(target: worker.id, by: chief.id, uptime: 100)
        XCTAssertEqual(r.take(target: worker.id, uptime: 110), chief.id)
        XCTAssertNil(r.take(target: worker.id, uptime: 111))
        r.note(target: worker.id, by: chief.id, uptime: 100)
        XCTAssertNil(r.take(target: worker.id, uptime: 200), "太久以前的不算")
        r.note(target: worker.id, by: chief.id, uptime: 100)
        r.clear(target: worker.id)
        XCTAssertNil(r.take(target: worker.id, uptime: 101), "派了新工作就跟之前的停止無關")
    }

    // MARK: 第 4 條

    func testReleasedWaitNotifiesWhenDone() {
        dispatch("w1", wait: true)
        XCTAssertTrue(store.releaseDispatchWait(conversationID: worker.id, messageID: "W1"))
        XCTAssertEqual(result(ok("做完")).map(\.messageID), ["w1"])
        XCTAssertFalse(store.releaseDispatchWait(conversationID: worker.id, messageID: "w1"), "已經結束的不動")
    }

    func testUnreleasedWaitStillDoesNotNotifyTwice() {
        dispatch("w1", wait: true)
        XCTAssertTrue(result(ok("做完")).isEmpty)
    }

    func testQueuedWaitCanBeReleasedBeforeItStarts() {
        dispatch("w1", wait: true, started: false)
        XCTAssertTrue(store.releaseDispatchWait(conversationID: worker.id, messageID: "w1"))
        store.applyCommanderDispatchEvent(conversationID: worker.id, messageID: "w1", event: ["type": "user", "isReplay": true, "uuid": "w1"])
        XCTAssertEqual(result(ok("做完")).map(\.messageID), ["w1"])
    }

    /// 等的人斷線的同時被按停止／失敗／做完：派工者都剛好收到一則（CommanderStuck 和派工通知合計）
    func testAbandonedWaitNotifiesExactlyOnceForEveryEnding() {
        let failed: [String: Any] = ["type": "result", "subtype": "error_during_execution", "is_error": true, "result": "壞了"]
        for (i, ending) in [stopped, failed, ok("做完")].enumerated() {
            let id = "gone-\(i)"
            dispatch(id, wait: true)
            DispatchTurnWaiters.shared.add(messageID: id, conversationID: worker.id, clientAlive: { false }) { _ in }
            defer { DispatchTurnWaiters.shared.remove(messageID: id) }
            DispatchTurnWaiters.shared.start(messageID: id)
            var notices: [String] = []
            let stuck = CommanderStuck.makeForTest(store: store) { notices.append($1) }
            stuck.output(worker.id, event: ["type": "assistant"])
            stuck.output(worker.id, event: ending)
            XCTAssertEqual(notices, [], "\(i)")
            XCTAssertEqual(result(ending).map(\.messageID), [id], "\(i)")
        }
    }

    /// 等待途中重開 App：對帳會結案並通知，不受 --wait 影響
    func testRestartDuringWaitStillNotifies() {
        dispatch("w1", wait: true)
        var notified: [UUID] = []
        DispatchReconciler.reconcile(store: store, transcriptURLsProvider: { _ in [] }) { id, _ in notified.append(id) }
        XCTAssertEqual(notified, [chief.id])
        XCTAssertEqual(state("w1"), .interruptedMidTurn)
    }

    /// 沒有 result 就直接收尾（按停止時程序已不在、停止指令、程序自己沒了）：這幾個入口不經過 CommanderStuck，斷線的等待者一樣要收到
    func testDirectSettleAlsoNotifiesAbandonedWait() {
        for (i, ending) in [TerminalTurnTracker.stoppedResult, TerminalTurnTracker.processEndedResult].enumerated() {
            let gone = "direct-\(i)", here = "alive-\(i)"
            dispatch(gone, wait: true); dispatch(here, wait: true)
            DispatchTurnWaiters.shared.add(messageID: gone, conversationID: worker.id, clientAlive: { false }) { _ in }
            DispatchTurnWaiters.shared.add(messageID: here, conversationID: worker.id, clientAlive: { true }) { _ in }
            defer { [gone, here].forEach { DispatchTurnWaiters.shared.remove(messageID: $0) } }
            [gone, here].forEach { DispatchTurnWaiters.shared.start(messageID: $0) }
            XCTAssertEqual(result(ending).map(\.messageID), [gone], "還在等的會直接收到回覆，不另外通知")
            XCTAssertTrue(result(ending).isEmpty, "不重複")
        }
    }

    /// 上面那個函式要真的被每個直接收尾的入口用到：全部都經過 commanderDispatchEvent → applyCommanderDispatchEvent
    func testEveryDirectSettleGoesThroughTheSameFunction() throws {
        let src = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/Workbench")
        let engine = try String(contentsOf: src.appendingPathComponent("CommanderEngine.swift"), encoding: .utf8)
        let settle = try XCTUnwrap(engine.range(of: "func settleDispatchesWithoutResult("))
        XCTAssertTrue(engine[settle.upperBound...].prefix(250).contains("commanderDispatchEvent(conversationID: id"))
        let pane = try String(contentsOf: src.appendingPathComponent("ChatPane.swift"), encoding: .utf8)
        XCTAssertTrue(pane.contains("self.session.afterLastOutput { [weak self] in self?.onCommanderDispatchEvent?(\"\", TerminalTurnTracker.stoppedResult) }"))
        XCTAssertTrue(engine.contains("pane.session.afterLastOutput { [weak self] in self?.settleDispatchesWithoutResult(id) }"))
        XCTAssertEqual(engine.components(separatedBy: "settleAfterStop(pane, c.id)").count, 3, "停止指令和 send --interrupt 都先等最後的輸出收完")
        XCTAssertEqual(engine.components(separatedBy: "store.applyCommanderDispatchEvent(").count, 2)
        XCTAssertEqual(engine.components(separatedBy: "waitMode = false").count + pane.components(separatedBy: "waitMode = false").count, 2, "只在 releaseDispatchWait 改，不各自補")
    }

    // MARK: 程序剛結束、最後的輸出還沒收完時按停止

    /// 假 claude：讀進訊息就回送並開始回答，等到 go 檔出現；有 result 檔才送結果，然後結束
    private static let endingScript = #"""
    import json, os, sys, time
    here = os.path.dirname(os.path.abspath(__file__))
    has = lambda n: os.path.exists(os.path.join(here, n))
    for line in sys.stdin:
        m = json.loads(line)
        if m.get("type") != "user": continue
        print(json.dumps(dict(m, isReplay=True)), flush=True)
        while not has("go"): time.sleep(0.01)
        if has("result"): print(json.dumps({"type": "result", "subtype": "success", "is_error": False, "result": "做完了"}), flush=True)
        os._exit(0)
    """#

    /// 結果已經寫出來、只是還沒收到：要記成完成。真的沒有結果、或沒等到就被關掉：記成停止，只收尾一次
    func testStopWhileTheLastOutputIsStillArriving() throws {
        _ = NSApplication.shared
        let sink = EventLog.testSink
        EventLog.testSink = { _, _ in }
        defer { EventLog.testSink = sink }
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        for (kind, want) in [("result", CommanderDispatchState.completed), ("none", .cancelled), ("closed", .cancelled)] {
            let room = dir.appendingPathComponent(kind)
            try FileManager.default.createDirectory(at: room, withIntermediateDirectories: true)
            let script = room.appendingPathComponent("fake.py")
            try Self.endingScript.write(to: script, atomically: true, encoding: .utf8)
            if kind != "none" { FileManager.default.createFile(atPath: room.appendingPathComponent("result").path, contents: nil) }
            let session = ChatSession(claudeSession: UUID(), directory: room.path)
            session.fakeCLIForTest = script
            defer { session.terminate() }
            let pane = ChatPane(session: session, theme: Theme(font: font, boldFont: font, lineSpacing: 1, light: Theme.defaultLight, dark: Theme.defaultDark))
            pane.loadWebPageForTest = { _, _, _ in }
            pane.reloadWebViewForTest = { _ in }
            pane.jsEvaluatorForTest = { _ in }
            let id = "end-\(kind)-\(UUID().uuidString.lowercased())"
            dispatch(id, started: false)
            var finished: [String] = []
            pane.onCommanderDispatchEvent = { [store, worker] m, e in
                finished += store!.applyCommanderDispatchEvent(conversationID: worker!.id, messageID: m, event: e).map(\.messageID)
            }
            func spin(_ done: () -> Bool) -> Bool {
                let end = Date().addingTimeInterval(8)
                while !done(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
                return done()
            }
            XCTAssertTrue(session.send(text: "做事", images: [], uuid: id, deliveryTimeout: nil, preassembledWireText: "做事"), kind)
            XCTAssertTrue(spin { state(id) == .running }, kind)
            // 不讓主執行緒收東西，等程序自己結束：這就是「結束了、輸出還沒收完」的那一刻
            FileManager.default.createFile(atPath: room.appendingPathComponent("go").path, contents: nil)
            let end = Date().addingTimeInterval(8)
            while session.isRunning, Date() < end { usleep(1000) }
            XCTAssertTrue(session.isCollectingLastOutput, kind)
            pane.inputBar.onStop?()
            // 程序收尾的最後一步：派工還沒收尾，這時候還不能算收完（不然新的派工會搶先送進來）
            var atExit: [Bool] = []
            let onExit = session.onExit
            session.onExit = { atExit.append(session.isCollectingLastOutput); onExit?($0, $1) }
            var later: CommanderDispatchState?
            session.afterLastOutput { later = self.state(id) }
            XCTAssertEqual(state(id), .running, "還不知道有沒有結果，先不收尾：\(kind)")
            if kind == "closed" { session.terminate() }
            XCTAssertTrue(spin { state(id) != .running }, kind)
            _ = spin { !session.isCollectingLastOutput }
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            XCTAssertEqual(state(id), want, kind)
            XCTAssertEqual(finished, [id], "只收尾一次：\(kind)")
            XCTAssertEqual(atExit, kind == "closed" ? [] : [true], kind)
            XCTAssertEqual(later, want, "後面排的要等前面收尾完：\(kind)")
            session.onExit = onExit
        }
    }

    // MARK: 第 6 條

    private func say(_ s: String) -> [String: Any] { ["type": "assistant", "message": ["content": [["type": "text", "text": s]]]] }
    private let silent: [String: Any] = ["type": "result", "subtype": "success", "is_error": false]

    /// 排隊時別則寫了回答，輪到自己後還沒寫東西就逾時：不能把別則的當成自己做到一半的內容
    func testPartialNeverComesFromAnotherTurn() {
        let r = DispatchTurnReplies(), w = DispatchTurnWaiters(replies: r)
        var got: [DispatchTurnWaiters.Outcome] = []
        w.add(messageID: "me", conversationID: worker.id) { got.append($0) }
        r.observe(conversationID: worker.id, event: say("前一則"))
        XCTAssertNil(r.text("me"), "還沒輪到")
        w.start(messageID: "ME")
        XCTAssertNil(r.text("me"))
        r.observe(conversationID: UUID(), event: say("別的聊天室"))
        r.observe(conversationID: worker.id, event: say("子代理").merging(["parent_tool_use_id": "t1"]) { $1 })
        XCTAssertNil(r.text("me"))
        r.observe(conversationID: worker.id, event: say("我做到一半"))
        XCTAssertEqual(r.text("me"), "我做到一半")
        w.finish(conversationID: worker.id, event: ["type": "result", "is_error": true, "result": "壞了"])
        XCTAssertEqual(got, [.failed("壞了", partial: "我做到一半")])
    }

    /// 自己這則前後都有別的訊息、中間沒有閒置：拿到的一定是自己那一輪的回答
    func testWaiterReturnsItsOwnAnswerInBackToBackTurns() {
        let r = DispatchTurnReplies(), w = DispatchTurnWaiters(replies: r)
        var got: [DispatchTurnWaiters.Outcome] = []
        func turnEnds(_ answer: String) {
            r.observe(conversationID: worker.id, event: say(answer))
            w.finish(conversationID: worker.id, event: silent)
            r.clear(conversationID: worker.id)
        }
        w.add(messageID: "ME", conversationID: worker.id) { got.append($0) }
        turnEnds("前一題的回答")
        XCTAssertTrue(got.isEmpty, "還沒輪到自己")
        w.start(messageID: "me")
        XCTAssertTrue(w.hasStarted("me"))
        w.finish(conversationID: UUID(), event: ok("別的聊天室"))
        XCTAssertTrue(got.isEmpty)
        turnEnds("我的回答")
        turnEnds("下一題的回答")
        XCTAssertEqual(got, [.reply("我的回答")])
    }

    func testWaiterReplyFallsBackToResultThenNothing() {
        let w = DispatchTurnWaiters(replies: DispatchTurnReplies())
        var got: [DispatchTurnWaiters.Outcome] = []
        w.add(messageID: "a", conversationID: worker.id) { got.append($0) }
        w.start(messageID: "a")
        w.finish(conversationID: worker.id, event: ok("新的"))
        w.add(messageID: "b", conversationID: worker.id) { got.append($0) }
        w.start(messageID: "b")
        w.finish(conversationID: worker.id, event: silent)
        XCTAssertEqual(got, [.reply("新的"), .reply(nil)])
    }

    /// 完成通知的摘要：甲做完、乙接著做；乙沒寫東西也不能拿到甲的
    func testNoticeSummaryBelongsToThisDispatch() {
        let r = DispatchTurnReplies()
        r.start(messageID: "a", conversationID: worker.id)
        r.observe(conversationID: worker.id, event: say("甲的回答"))
        XCTAssertEqual(DispatchTurnReplies.summary(event: silent, reply: r.text("a")), "甲的回答")
        r.clear(conversationID: worker.id)
        r.start(messageID: "b", conversationID: worker.id)
        XCTAssertEqual(DispatchTurnReplies.summary(event: silent, reply: r.text("b")), "沒有取得摘要")
        r.observe(conversationID: worker.id, event: say("乙的回答"))
        XCTAssertEqual(DispatchTurnReplies.summary(event: ok("乙的 result"), reply: r.text("b")), "乙的 result", "result 有帶就用它")
        XCTAssertEqual(DispatchTurnReplies.summary(event: ["type": "result", "is_error": true, "subtype": "error_during_execution"], reply: r.text("b")), "error_during_execution")
    }

    func testWaiterReportsStopFailureAndAbandoned() {
        let w = DispatchTurnWaiters(replies: DispatchTurnReplies())
        var got: [DispatchTurnWaiters.Outcome] = []
        var alive = true
        w.add(messageID: "a", conversationID: worker.id, clientAlive: { alive }) { got.append($0) }
        XCTAssertTrue(w.abandoned(in: worker.id).isEmpty)
        alive = false
        XCTAssertTrue(w.abandoned(in: worker.id).isEmpty, "還沒開始的由輪詢處理")
        w.start(messageID: "a")
        XCTAssertEqual(w.abandoned(in: worker.id), ["a"])
        w.finish(conversationID: worker.id, event: stopped)
        w.add(messageID: "b", conversationID: worker.id) { got.append($0) }
        w.start(messageID: "b")
        w.finish(conversationID: worker.id, event: ["type": "result", "is_error": true, "result": "壞了"])
        XCTAssertEqual(got, [.stopped, .failed("壞了", partial: nil)])
    }

    /// 聊天格把引擎事件照順序轉給派工：讀進訊息 → 回答 → result。少了回答那一段，摘要永遠是空的
    func testChatPaneForwardsTheAnswerBeforeTheResult() {
        _ = NSApplication.shared
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let session = ChatSession(claudeSession: UUID(), directory: dir.path)
        let pane = ChatPane(session: session, theme: Theme(font: font, boldFont: font, lineSpacing: 1, light: Theme.defaultLight, dark: Theme.defaultDark))
        pane.loadWebPageForTest = { _, _, _ in }
        pane.reloadWebViewForTest = { _ in }
        pane.jsEvaluatorForTest = { _ in }
        let r = DispatchTurnReplies()
        var order: [String] = [], summary = ""
        pane.onCommanderDispatchEvent = { [worker] id, e in
            order.append(e["type"] as? String ?? "")
            if e["type"] as? String == "user" { r.start(messageID: id, conversationID: worker!.id) }
            r.observe(conversationID: worker!.id, event: e)
            if e["type"] as? String == "result" { summary = DispatchTurnReplies.summary(event: e, reply: r.text("m1")) }
        }
        for e in [["type": "user", "isReplay": true, "uuid": "M1"], say("這一題的回答"), silent] as [[String: Any]] { session.onLine?("", e) }
        XCTAssertEqual(order, ["user", "assistant", "result"])
        XCTAssertEqual(summary, "這一題的回答")
    }

    /// 同一個派工者同一輪有兩件：各一則，各用自己的回答
    func testEveryDispatchInTheTurnGetsItsOwnNotice() {
        dispatch("d1"); dispatch("d2")
        let r = DispatchTurnReplies()
        r.start(messageID: "d1", conversationID: worker.id)
        r.observe(conversationID: worker.id, event: say("先說第一件"))
        r.start(messageID: "d2", conversationID: worker.id)
        r.observe(conversationID: worker.id, event: say("兩件都好了"))
        let done = result(silent)
        let notices = r.notices(done, worker: "施工", event: silent)
        XCTAssertEqual(notices.map(\.record.messageID), ["d1", "d2"])
        XCTAssertEqual(notices.map(\.summary), ["先說第一件", "兩件都好了"], "後面寫的不追加到先前的派工")
        // result 有帶結論：只給最後一件
        XCTAssertEqual(r.notices(done, worker: "施工", event: ok("乙的結論")).map(\.summary), ["先說第一件", "乙的結論"])
        XCTAssertEqual(r.notices(done, worker: "施工", event: stopped).filter { $0.text.hasPrefix("〔施工停止通知") }.count, 2)
    }

    /// 兩件一起讀進、最後才一次回答：分不出有沒有漏掉前面那件。照常結束，附上那則回答並註明；不能記成取消、--wait 也不能失敗（會被重派一次）
    func testCombinedAnswerIsGivenToTheEarlierDispatchWithANote() {
        for event in [silent, ok("兩件都好了")] {
            let r = DispatchTurnReplies(), ids = ["d1", "d2"].map { "\($0)-\(UUID().uuidString)" }
            ids.forEach { dispatch($0); r.start(messageID: $0, conversationID: worker.id) }
            r.observe(conversationID: worker.id, event: say("兩件都好了"))
            let notices = r.notices(result(event, replies: r), worker: "施工", event: event)
            XCTAssertEqual(notices.map(\.record.messageID), ids)
            XCTAssertTrue(notices.allSatisfy { $0.text.hasPrefix("〔施工完成通知") }, "\(notices.map(\.text))")
            XCTAssertEqual(notices.map(\.summary), ["（跟後一則一起回答，請確認有沒有答到這件）兩件都好了", "兩件都好了"])
            XCTAssertEqual(ids.map(state), [.completed, .completed])
            XCTAssertEqual(store.existingDispatchState(messageID: ids[0]), "completed", "同一個編號重送仍然擋得住")

            let w = DispatchTurnWaiters(replies: r)
            var got: [String: DispatchTurnWaiters.Outcome] = [:]
            for id in ids { w.add(messageID: id, conversationID: worker.id) { got[id] = $0 }; w.start(messageID: id) }
            w.finish(conversationID: worker.id, event: event)
            XCTAssertEqual(got, [ids[0]: .reply("（跟後一則一起回答，請確認有沒有答到這件）\n兩件都好了"), ids[1]: .reply("兩件都好了")])
        }
    }

    /// 後面讀進的是使用者自己打的（不是派工）：前面那件一樣附上那則回答並註明，不能直接當成它自己的結論
    func testAnswerToAMessageTypedByTheUserIsMarked() {
        dispatch("d1"); dispatch("d2")
        let r = DispatchTurnReplies()
        r.start(messageID: "d1", conversationID: worker.id)
        r.start(messageID: "d2", conversationID: worker.id)
        r.observe(conversationID: worker.id, event: say("乙"))
        r.start(messageID: "使用者打的", conversationID: worker.id)
        r.observe(conversationID: worker.id, event: say("回答使用者"))
        let e = ok("別題的結論"), note = "（跟後一則一起回答，請確認有沒有答到這件）"
        let done = result(e, replies: r)
        XCTAssertEqual(r.notices(done, worker: "施工", event: e).map(\.summary), [note + "乙", "乙"], "緊接在後面的那則，不是最後的")
        // 只有一件派工，後面就是使用者打的
        let one = DispatchTurnReplies()
        one.start(messageID: "d1", conversationID: worker.id)
        one.start(messageID: "使用者打的", conversationID: worker.id)
        one.start(messageID: "別的聊天室", conversationID: chief.id)
        one.observe(conversationID: chief.id, event: say("別的聊天室的回答"))
        XCTAssertEqual(one.notices([done[0]], worker: "施工", event: e).map(\.summary), [note + "別題的結論"])
        XCTAssertNil(one.laterReply("d1", event: silent), "別的聊天室的回答不算")
    }

    /// 整輪從頭到尾沒有任何回答：前面那件是「已結束、沒有回答」——帳本、通知、--wait 都一樣；最後那件照舊完成、沒有取得摘要
    func testTurnWithoutAnyAnswerIsNotReportedAsDone() throws {
        dispatch("d1"); dispatch("d2")
        let r = DispatchTurnReplies()
        for id in ["d1", "d2"] { r.start(messageID: id, conversationID: worker.id) }
        let notices = r.notices(result(silent, replies: r), worker: "施工", event: silent)
        XCTAssertTrue(notices[0].text.hasPrefix("〔施工沒有回答・派工 #1〕"), notices[0].text)
        XCTAssertEqual(notices.map(\.summary), ["已結束、沒有回答", "沒有取得摘要"])
        XCTAssertEqual([state("d1"), state("d2")], [.cancelled, .completed])
        XCTAssertEqual(store.existingDispatchState(messageID: "d1"), "已結束、沒有回答", "同一個編號重送仍然擋得住，也看得出原因")
        XCTAssertTrue(result(ok("之後的對話"), replies: r).isEmpty, "已結案，不再通知")
        // 存檔：重開還在；狀態用舊版就有的值，舊版讀得懂
        let saved = try XCTUnwrap(Store(directory: dir).conversation(worker.id)?.commanderDispatches?.first { $0.messageID == "d1" })
        XCTAssertEqual(saved.unanswered, true)
        struct OldRow: Decodable { let messageID: String; let state: String }
        XCTAssertEqual(try JSONDecoder().decode(OldRow.self, from: JSONEncoder().encode(saved)).state, "cancelled")

        let w = DispatchTurnWaiters(replies: DispatchTurnReplies())
        var got: [String: DispatchTurnWaiters.Outcome] = [:]
        for id in ["a", "b"] { w.add(messageID: id, conversationID: worker.id) { got[id] = $0 }; w.start(messageID: id) }
        w.finish(conversationID: worker.id, event: silent)
        XCTAssertEqual(got, ["a": .unanswered, "b": .reply(nil)])
    }

    /// 甲答了，乙、丙接著讀進來卻都沒回答：更早的甲有回答，不能讓乙被當成做完；丙是最後一件，照舊完成、沒有取得摘要
    func testEarlierAnswerDoesNotCoverLaterDispatches() {
        for id in ["甲", "乙", "丙"] { dispatch(id) }
        let r = DispatchTurnReplies(), w = DispatchTurnWaiters(replies: r)
        var got: [String: DispatchTurnWaiters.Outcome] = [:]
        for id in ["甲", "乙", "丙"] {
            w.add(messageID: id, conversationID: worker.id) { got[id] = $0 }
            w.start(messageID: id)
            if id == "甲" { r.observe(conversationID: worker.id, event: say("甲的回答")) }
        }
        let notices = r.notices(result(silent, replies: r), worker: "施工", event: silent)
        XCTAssertEqual(notices.map(\.summary), ["甲的回答", "已結束、沒有回答", "沒有取得摘要"])
        XCTAssertEqual(["甲", "乙", "丙"].map(state), [.completed, .cancelled, .completed])
        w.finish(conversationID: worker.id, event: silent)
        XCTAssertEqual(got, ["甲": .reply("甲的回答"), "乙": .unanswered, "丙": .reply(nil)])
    }

    /// 不能誤報成沒回答：自己或之後有回答、result 有帶結論、整輪失敗或被停止
    func testAnsweredStoppedAndFailedAreNotUnanswered() {
        let r = DispatchTurnReplies()
        r.start(messageID: "d1", conversationID: worker.id)
        r.start(messageID: "d2", conversationID: worker.id)
        XCTAssertTrue(r.isUnanswered("d1", event: silent))
        XCTAssertFalse(r.isUnanswered("d1", event: ok("結論")))
        XCTAssertFalse(r.isUnanswered("d2", event: silent), "最後那件沒說話：照舊寫沒有取得摘要")
        XCTAssertFalse(r.isUnanswered("d2", event: ok("結論")))
        XCTAssertFalse(r.isUnanswered("d1", event: stopped))
        XCTAssertFalse(r.isUnanswered("d1", event: ["type": "result", "is_error": true]))
        XCTAssertFalse(r.isUnanswered("沒看過的", event: silent))
        r.observe(conversationID: worker.id, event: say("乙"))
        r.start(messageID: "d3", conversationID: worker.id)
        for id in ["d1", "d2", "d3"] { XCTAssertFalse(r.isUnanswered(id, event: silent), id) }
        XCTAssertNil(r.laterReply("d2", event: silent), "自己有回答")
        XCTAssertNil(r.laterReply("d3", event: silent))
    }
}
