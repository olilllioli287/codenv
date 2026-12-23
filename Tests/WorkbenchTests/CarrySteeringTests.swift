import XCTest
@testable import Workbench

final class CarrySteeringTests: XCTestCase {
    private func temporaryDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: dir) }
        return dir
    }

    private let question = #"{"type":"user","message":{"content":"請修改"}}"#
    private let answer = #"{"type":"assistant","message":{"content":[{"type":"text","text":"完成"}]}}"#
    private let edit = #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"w","name":"Edit","input":{"file_path":"a.swift"}}]}}"#
    private let success = #"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"w","content":"ok"}]}}"#

    func testIncompleteTurns() {
        let complete = [question, edit, success, answer]
        XCTAssertFalse(ModelCarry.Summary(complete.joined(separator: "\n")).unfinished)
        for last in [
            question, edit, success,
            #"{"type":"result","is_error":true}"#,
            #"{"type":"result","subtype":"stopped"}"#,
            #"{"type":"user","message":{"content":"[Request interrupted by user]"}}"#,
            #"{"type":"assistant","partial":true,"message":{"content":"一半"}}"#,
            #"{"type":"assistant","isApiErrorMessage":true,"message":{"content":"錯誤"}}"#
        ] {
            let rows = complete + [last]
            XCTAssertTrue(ModelCarry.Summary(rows.joined(separator: "\n")).unfinished, last)
            XCTAssertFalse(ModelCarry.Summary((rows + [question, answer]).joined(separator: "\n")).unfinished)
        }
    }

    func testClaudeNoteAndFile() throws {
        let dir = try temporaryDirectory(), id = UUID()
        let source = dir.appendingPathComponent("synthetic.jsonl")
        let rows = [
            question, edit, success, answer, question,
            edit.replacingOccurrences(of: "a.swift", with: "b.swift"), success,
            edit.replacingOccurrences(of: "a.swift", with: "denied.swift"),
            #"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"w","content":"permission denied","is_error":true}]}}"#,
            #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"c","name":"Bash","input":{"command":"git commit -m demo && git push --token syntheticValue"}}]}}"#,
            #"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"c","content":"Exit code 1\nAuthorization: Basic syntheticValue\nBuild complete! (2s)\nExecuted 8 tests, with 1 failure\nTOKEN=syntheticValue"}]}}"#,
            #"{"type":"user","isMeta":true,"message":{"content":"系統"}}"#,
            #"{"type":"user","message":{"content":"<task-notification>通知</task-notification>"}}"#
        ]
        try rows.joined(separator: "\n").write(to: source, atomically: true, encoding: .utf8)
        let note = try XCTUnwrap(ModelCarry.note(from: source, session: id, model: "Claude", limit: 6000,
                                                 canRead: true, jobs: ["run --password syntheticValue"], directory: dir))
        let file = try String(contentsOf: dir.appendingPathComponent(id.uuidString.lowercased() + ".md"), encoding: .utf8)
        for text in [note, file] {
            for key in ["上一輪沒做完", "b.swift", "可能被中斷", "重要工具結果摘要", "失敗 git push", "Build complete", "Executed 8 tests", "Exit code 1"] {
                XCTAssertTrue(text.contains(key), key)
            }
            XCTAssertFalse(text.contains("denied.swift"))
            XCTAssertFalse(text.contains("syntheticValue"))
            XCTAssertFalse(text.components(separatedBy: "可能被中斷")[0].contains("a.swift"))
        }
    }

    /// 使用者取消、從來沒送出去的指令不能交給下一個模型：新紀錄有標記，舊紀錄（Copilot）只有緊接的 0 毫秒「已停止」。
    /// 真的送出去才停的那則要留著，下一個模型才知道原本在做什麼。
    func testCancelledMessagesAreNotCarried() throws {
        func row(_ o: [String: Any]) throws -> String { String(decoding: try JSONSerialization.data(withJSONObject: o), as: UTF8.self) }
        func user(_ t: String, _ extra: [String: Any] = [:]) -> [String: Any] {
            let base: [String: Any] = ["type": "user", "message": ["role": "user", "content": t]]
            return base.merging(extra) { $1 }
        }
        let stopped: [String: Any] = ["type": "result", "subtype": "stopped", "stopped": true, "is_error": false, "result": "已停止"]
        let unsent = stopped.merging(["duration_ms": 0]) { $1 }, mark: [String: Any] = [CodexBridge.cancelledKey: true]
        let rows: [[String: Any]] = [
            user("KEEP-FIRST"), ["type": "assistant", "message": ["role": "assistant", "content": [["type": "text", "text": "KEEP-ANSWER"]]]],
            user("MARKED", mark), unsent.merging(mark) { $1 },
            user("LEGACY-1"), unsent, user("LEGACY-2"), unsent,
            user("SENT-THEN-STOPPED"), stopped,
            user("LEGACY-3"), unsent,
        ]
        let data = try rows.map(row).joined(separator: "\n")
        XCTAssertEqual(ModelCarry.turns(text: data).map { $0.text }, ["KEEP-FIRST", "KEEP-ANSWER", "SENT-THEN-STOPPED"])
        // 真正交出去的文字與檔案也不能有
        let dir = try temporaryDirectory(), source = dir.appendingPathComponent("old.jsonl"), id = UUID()
        try (data + "\n").write(to: source, atomically: true, encoding: .utf8)
        let note = try XCTUnwrap(ModelCarry.note(from: source, session: id, limit: 6000, canRead: true, directory: dir))
        let file = try String(contentsOf: dir.appendingPathComponent(id.uuidString.lowercased() + ".md"), encoding: .utf8)
        XCTAssertTrue(file.contains("KEEP-FIRST") && file.contains("SENT-THEN-STOPPED"))
        for t in ["MARKED", "LEGACY"] { XCTAssertFalse(note.contains(t) || file.contains(t), t) }
    }

    func testTranslatedAgyAndStop() throws {
        let dir = try temporaryDirectory()
        let url = dir.appendingPathComponent("agy.jsonl")
        let bridge = AgyBridge(session: UUID(), model: "fake", transcriptURL: url)
        func step(_ i: Int, _ name: String, _ params: [String: String], _ output: String) {
            let info: [String: Any] = ["name": name, "parameters": params, "output": output]
            let body: [String: Any] = ["step_type": "tool", "step_index": i, "state": "DONE", "tool_info": info]
            _ = bridge.incoming(["event": "step_update", "step_update": body])
        }
        try (question + "\n").write(to: url, atomically: true, encoding: .utf8)
        step(1, "write_to_file", ["TargetFile": "demo.swift", "CodeContent": "demo"], "ok")
        step(2, "run_command", ["CommandLine": "npm install demo"], "Command exited with code 0.\n\nCommand output:\nBuild succeeded")
        bridge.recordStop()
        let summary = ModelCarry.Summary(try String(contentsOf: url, encoding: .utf8))
        let text = summary.header(forced: false, jobs: [])
        XCTAssertTrue(text.contains("上一輪沒做完"))
        XCTAssertTrue(text.contains("demo.swift"))
        XCTAssertTrue(text.contains("成功 npm install"))
        XCTAssertTrue(text.contains("Build succeeded"))
    }

    func testBackgroundMultiplicityAndRedaction() throws {
        let now = Date()
        let shell = RunningItem(id: "1", text: "背景", since: now, background: true, kind: "bash", command: "agy --token syntheticValue")
        let agent = RunningItem(id: "2", text: "審查", since: now, background: true, kind: "agent")
        let fresh = [Int32(5), 6].map { ScannedProcess(pid: $0, command: "agy --token syntheticValue", started: now) }
        let jobs = SessionActivity.switchJobs(events: [shell, agent], fresh: fresh)
        XCTAssertEqual(jobs.count, 3)
        XCTAssertTrue(jobs.contains("審查"))
        XCTAssertFalse(jobs.joined().contains("syntheticValue"))
        XCTAssertTrue(SessionActivity.switchJobs(events: [], fresh: []).isEmpty)
        for sample in ["eyJdemo.syntheticValue.demo", "Authorization: Bearer syntheticValue", "https://user:syntheticValue@example.test",
                       "PASSWORD='test syntheticValue'", "API_KEY=syntheticValue", "SECRET=syntheticValue", "--password=syntheticValue"] {
            XCTAssertFalse(ModelCarry.redact(sample).contains("syntheticValue"))
        }
        let pending = ModelCarry.Pending(source: try temporaryDirectory(), name: nil, forced: true, jobs: jobs)
        let restored = try JSONDecoder().decode(ModelCarry.Pending.self, from: JSONEncoder().encode(pending))
        XCTAssertEqual(restored.jobs, jobs)
        XCTAssertTrue(restored.forced)
    }

    func testLimitsAndCommandHeads() {
        var rows = [question]
        for i in 0..<12 {
            rows.append(#"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"x","name":"Bash","input":{"command":"grep rm demo; git log --grep=push; cat install; rm item-\#(i)!"}}]}}"#)
            rows.append(#"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"x","content":"Exit code 2\nfailure-\#(i)!\nExecuted \#(i) tests\nBuild complete \#(i)!"}]}}"#)
        }
        let header = ModelCarry.Summary(rows.joined(separator: "\n")).header(forced: false, jobs: [])
        XCTAssertEqual(header.components(separatedBy: "失敗 rm").count - 1, 10)
        XCTAssertEqual(header.components(separatedBy: "錯誤：").count - 1, 5)
        for excluded in ["grep", "git log", "cat install", "item-1!", "failure-6!"] {
            XCTAssertFalse(header.contains(excluded))
        }
        XCTAssertTrue(header.contains("測試：Executed 11 tests"))
        XCTAssertTrue(header.contains("編譯：Build complete 11!"))
    }
}

extension CarrySteeringTests {
    private func fakeSession(_ dir: URL) throws -> ChatSession {
        let script = dir.appendingPathComponent("fake.sh")
        try #"""
        if [ -f started ]; then
            if kill -0 "$(cat started)" 2>/dev/null; then echo overlap >> trace; fi
            run=new
        else
            echo $$ > started
            run=old
        fi
        echo "$run $*" >> trace
        while IFS= read -r line; do
            printf '%s %s\n' "$run" "$line" >> trace
            case "$run $line" in old*queued*) continue ;; esac
            echo '{"event":"step_update","step_update":{"step_type":"user_input","step_index":1,"state":"DONE"}}'
            # 真的 agy 每則都有自己的 result；舊程序那輪故意不結束，讓插話有得打斷
            if [ "$run" = new ]; then echo '{"event":"result","result":{"status":"SUCCESS"}}'; fi
        done
        """#.write(to: script, atomically: true, encoding: .utf8)
        let sink = EventLog.testSink
        EventLog.testSink = { _, _ in }
        addTeardownBlock { EventLog.testSink = sink }
        let s = ChatSession(claudeSession: UUID(), directory: dir.path)
        s.agyModel = "fake"
        s.fakeAgyForTest = (script, dir.appendingPathComponent("fake.jsonl"), nil)
        return s
    }

    private func send(_ s: ChatSession, _ id: String, now: Bool = false, delivered: @escaping (Bool) -> Void) {
        XCTAssertTrue(s.send(text: id, images: [], uuid: id, now: now, deliveryTimeout: nil,
                             onDelivery: delivered, preassembledWireText: id))
    }

    func testSteerRestartsOnceAndPreservesCallbacks() throws {
        let dir = try temporaryDirectory()
        let s = try fakeSession(dir)
        defer { s.terminate() }
        s.onLost = { _ in XCTFail("插話不應退回排隊訊息") }
        let ready = expectation(description: "舊程序已讀")
        send(s, "first") { XCTAssertTrue($0); ready.fulfill() }
        wait(for: [ready], timeout: 3)
        let done = expectation(description: "新程序逐則確認")
        done.expectedFulfillmentCount = 3
        var order: [String] = []
        func callback(_ id: String) -> (Bool) -> Void {
            { ok in XCTAssertTrue(ok); order.append(id); done.fulfill() }
        }
        var rejected = 0
        s.onAgySteerFailed = { rejected += 1 }
        send(s, "queued", now: true, delivered: callback("queued")) // init 前只排隊
        XCTAssertEqual(rejected, 1)
        s.sendNow("queued")
        XCTAssertEqual(rejected, 2)
        s.fakeAgyForTest?.conversation = "synthetic"
        send(s, "urgent", now: true, delivered: callback("urgent"))
        s.sendNow("queued")
        send(s, "later", delivered: callback("later"))
        XCTAssertEqual(s.inFlightIDs, ["urgent", "queued", "later"])
        wait(for: [done], timeout: 10)
        XCTAssertEqual(order, ["urgent", "queued", "later"])
        let trace = try String(contentsOf: dir.appendingPathComponent("trace"), encoding: .utf8)
        XCTAssertFalse(trace.contains("overlap"))
        XCTAssertEqual(trace.components(separatedBy: "--input-format").count - 1, 2)
        XCTAssertTrue(trace.contains("--conversation synthetic"))
        let urgent = trace.split(separator: "\n").filter { $0.contains("urgent") }
        XCTAssertEqual(urgent.count, 1)
        XCTAssertTrue(urgent.first?.hasPrefix("new ") == true)
        XCTAssertTrue(urgent.first?.contains("被插話打斷") == true)
        XCTAssertFalse(trace.contains("忽略"))
        XCTAssertFalse(trace.contains("取消了"))
    }

    func testOrdinaryStopKeepsCancellationNote() throws {
        let dir = try temporaryDirectory()
        let s = try fakeSession(dir)
        defer { s.terminate() }
        let ready = expectation(description: "開始")
        send(s, "first") { XCTAssertTrue($0); ready.fulfill() }
        wait(for: [ready], timeout: 3)
        s.interrupt()
        let resumed = expectation(description: "接回")
        send(s, "next") { XCTAssertTrue($0); resumed.fulfill() }
        wait(for: [resumed], timeout: 5)
        let trace = try String(contentsOf: dir.appendingPathComponent("trace"), encoding: .utf8)
        XCTAssertTrue(trace.contains("取消了"))
        XCTAssertFalse(trace.contains("被插話打斷"))
        let record = try String(contentsOf: dir.appendingPathComponent("fake.jsonl"), encoding: .utf8)
        XCTAssertTrue(record.contains("stopped"))
    }
}

extension CarrySteeringTests {
    func testLateAgyDenialAndRawFileNames() {
        let raw = #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"w","name":"multi_replace_file_content","input":{"AbsolutePath":"demo.swift"}}]}}"#
        let denied = #"{"type":"system","subtype":"permission_denied","tool_use_id":"w"}"#
        let rows = [question, raw, success]
        let edited = ModelCarry.Summary(rows.joined(separator: "\n"))
        XCTAssertTrue(edited.header(forced: false, jobs: []).contains("demo.swift"))
        let rejected = ModelCarry.Summary((rows + [denied, answer]).joined(separator: "\n"))
        XCTAssertTrue(rejected.files(max: 40).isEmpty)
        XCTAssertFalse(rejected.unfinished)
        XCTAssertTrue(rejected.header(forced: true, jobs: []).contains("上一輪沒做完"))
    }

    func testRestartFailureReturnsAllUnconfirmedInput() throws {
        let dir = try temporaryDirectory()
        let s = try fakeSession(dir)
        defer { s.terminate() }
        let ready = expectation(description: "開始")
        send(s, "first") { XCTAssertTrue($0); ready.fulfill() }
        wait(for: [ready], timeout: 3)
        s.fakeAgyForTest?.conversation = "synthetic"
        let lost = expectation(description: "未確認的兩則都退回")
        s.onLost = { items in
            XCTAssertEqual(Set(items.map(\.uuid)), ["queued", "urgent"])
            lost.fulfill()
        }
        let failed = expectation(description: "通知送達失敗")
        failed.expectedFulfillmentCount = 2
        send(s, "queued") { XCTAssertFalse($0); failed.fulfill() }
        s.fakeAgyForTest?.script = dir.appendingPathComponent("missing/fake.sh")
        send(s, "urgent", now: true) { XCTAssertFalse($0); failed.fulfill() }
        wait(for: [lost, failed], timeout: 10)
        XCTAssertFalse(s.hasUnacknowledgedInput)
        XCTAssertEqual(s.status, .idle)
    }

    func testCancelPendingRestartReturnsInput() throws {
        let dir = try temporaryDirectory()
        let s = try fakeSession(dir)
        defer { s.terminate() }
        let ready = expectation(description: "開始")
        send(s, "first") { XCTAssertTrue($0); ready.fulfill() }
        wait(for: [ready], timeout: 3)
        s.fakeAgyForTest?.conversation = "synthetic"
        let lost = expectation(description: "退還插話")
        s.onLost = { items in
            XCTAssertEqual(items.map(\.uuid), ["urgent"])
            lost.fulfill()
        }
        let cancelled = expectation(description: "通知取消")
        send(s, "urgent", now: true) { XCTAssertFalse($0); cancelled.fulfill() }
        s.interrupt()
        wait(for: [lost, cancelled], timeout: 3)
        XCTAssertEqual(s.status, .idle)
        XCTAssertFalse(s.isRunning)
        XCTAssertFalse(s.hasUnacknowledgedInput)
    }
}

extension CarrySteeringTests {
    func testAppleSkipsCarry() throws {
        let dir = try temporaryDirectory()
        let source = dir.appendingPathComponent("source.jsonl")
        try question.write(to: source, atomically: true, encoding: .utf8)
        XCTAssertNil(ModelCarry.note(from: source, session: UUID(), limit: 6000, canRead: false,
                                     forced: true, jobs: ["demo"], directory: dir))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), ["source.jsonl"])
    }

    func testBoundedHeader() {
        var rows = [question]
        for i in 0..<32 {
            rows.append(edit.replacingOccurrences(of: "a.swift", with: "file-\(i).swift"))
            rows.append(success)
        }
        rows.append(#"{"type":"result","is_error":true,"result":"demo error"}"#)
        let jobs = (0..<18).map { "job-\($0)! " + String(repeating: "測試 ", count: 500) }
        let header = ModelCarry.Summary(rows.joined(separator: "\n")).header(forced: false, jobs: jobs)
        XCTAssertLessThanOrEqual(header.count, 6000)
        XCTAssertEqual(header.components(separatedBy: "- file-").count - 1, 30)
        XCTAssertEqual(header.components(separatedBy: "- job-").count - 1, 15)
        XCTAssertTrue(header.contains("另有 2 個"))
        XCTAssertTrue(header.contains("另有 3 個"))
        XCTAssertTrue(header.contains("demo error"))
    }

    func testWindowStopsAtAssistantWithoutQuestion() throws {
        let source = try temporaryDirectory().appendingPathComponent("window.jsonl")
        let tail = "\n" + [answer, edit, success].joined(separator: "\n")
        try (question + tail).write(to: source, atomically: true, encoding: .utf8)
        let window = ModelCarry.recentWindow(source, initial: tail.utf8.count)
        XCTAssertTrue(window.truncated)
        XCTAssertEqual(window.turns.map { $0.text }, ["完成"])
        XCTAssertTrue(window.summary.header(forced: false, jobs: []).contains("a.swift"))
        let expanded = ModelCarry.recentWindow(source, initial: success.utf8.count + 1)
        XCTAssertEqual(expanded.turns.first?.text, "請修改")
    }

    func testReturnToSourceKeepsOnlyInterruptedJobs() throws {
        let dir = try temporaryDirectory()
        let source = dir.appendingPathComponent("source.jsonl")
        try question.write(to: source, atomically: true, encoding: .utf8)
        let pending = ModelCarry.Pending(source: source, name: nil, forced: true, jobs: [])
        XCTAssertNil(pending.switched(to: source, adding: []))
        let kept = try XCTUnwrap(pending.switched(to: source, adding: ["demo"]))
        let note = try XCTUnwrap(ModelCarry.note(from: kept.source, session: UUID(), limit: 6000, canRead: true,
                                                 forced: kept.forced, jobs: kept.jobs, destination: source, directory: dir))
        XCTAssertTrue(note.contains("demo"))
        for text in ["不在你的紀錄裡", "上一輪沒做完", "請修改"] { XCTAssertFalse(note.contains(text)) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), ["source.jsonl"])
    }

    func testRepeatedSwitchesMergeJobBatches() throws {
        let source = try temporaryDirectory()
        let pending = ModelCarry.Pending(source: source, name: nil, forced: false, jobs: ["a", "a"])
        let next = try XCTUnwrap(pending.switched(to: source, adding: ["a", "a", "b"]))
        XCTAssertEqual(next.switched(to: nil, adding: ["b", "a"])?.jobs, ["a", "a", "b"])
    }

    func testSteeringPreservesInternalInput() throws {
        let url = try temporaryDirectory().appendingPathComponent("fake.jsonl")
        let bridge = AgyBridge(session: UUID(), model: "fake", transcriptURL: url)
        _ = bridge.outgoing(["type": "user", "message": ["content": "/compact"]])
        _ = bridge.outgoing(["type": "user", "uuid": "urgent", "message": ["content": "urgent"]])
        let queue = try XCTUnwrap(bridge.steeringQueue(first: "urgent", additional: []))
        XCTAssertEqual(queue.count, 2)
        XCTAssertEqual(queue.first?["uuid"] as? String, "urgent")
        let last = try XCTUnwrap(queue.last)
        XCTAssertNil(last["uuid"])
        XCTAssertEqual((last["message"] as? [String: String])?["content"], "/compact")
        let restarted = AgyBridge(session: UUID(), model: "fake", transcriptURL: url)
        XCTAssertNotNil(restarted.outgoing(last))
    }
}
