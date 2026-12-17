import XCTest
@testable import Workbench

/// 聊天程序結束 EventLog 測試：
/// - 任何聊天程序結束寫一筆 EventLog（含聊天室 id 前 8 碼、引擎、pid、原因），絕不含聊天室標題；
/// - 同一程序生命週期只記一筆（不重複）；
/// - 區分 App 結束（⌘Q）、閒置回收、關閉分頁、自然結束／訊號／broken pipe 等原因；
/// - 全程使用 EventLog.testSink，不啟動外部程序。
final class ProcessExitReasonTests: XCTestCase {
    func testFormatProcessExitLogIncludesIDPrefixEnginePIDReasonAndExcludesTitle() {
        let secretTitle = "機密專案討論標題"
        let id = UUID(uuidString: "12345678-9abc-def0-1111-222233334444")!
        let msg = ChatSession.formatProcessExitLog(
            chatID: id.uuidString,
            engine: "claude",
            pid: 43210,
            reason: ChatTerminationReason.idleRelease.rawValue
        )
        XCTAssertTrue(msg.contains("12345678"))
        XCTAssertTrue(msg.contains("claude"))
        XCTAssertTrue(msg.contains("pid 43210"))
        XCTAssertTrue(msg.contains("閒置回收"))
        XCTAssertFalse(msg.contains(secretTitle))

        let inProcess = ChatSession.formatProcessExitLog(
            chatID: id.uuidString,
            engine: "local",
            pid: nil,
            reason: ChatTerminationReason.appQuit.rawValue
        )
        XCTAssertTrue(inProcess.contains("12345678"))
        XCTAssertTrue(inProcess.contains("local"))
        XCTAssertTrue(inProcess.contains("pid -"))
        XCTAssertTrue(inProcess.contains("App結束"))
    }

    func testChatIDShortPrefersConversationTagOverClaudeSession() {
        let convID = UUID(uuidString: "abcdef12-0000-0000-0000-000000000001")!
        let claudeID = UUID(uuidString: "99998888-0000-0000-0000-000000000002")!
        let session = ChatSession(claudeSession: claudeID, directory: NSTemporaryDirectory())

        XCTAssertEqual(session.chatIDShort, "99998888", "未設 conversationTag 時退回 claudeSession 前 8 碼")
        session.conversationTag = convID.uuidString.lowercased()
        XCTAssertEqual(session.chatIDShort, "ABCDEF12", "有 conversationTag 時必須記聊天室 id 前 8 碼")
    }

    func testLogProcessExitOnceWritesExactlyOneLineAndExcludesTitle() {
        var logs: [(String, String)] = []
        EventLog.testSink = { cat, msg in logs.append((cat, msg)) }
        defer { EventLog.testSink = nil }

        let convID = UUID(uuidString: "cafe1234-1111-2222-3333-444455556666")!
        let session = ChatSession(claudeSession: UUID(), directory: NSTemporaryDirectory())
        session.conversationTag = convID.uuidString.lowercased()
        let secretTitle = "使用者私人聊天室標題"
        session.nameProvider = { secretTitle }

        session.logProcessExitOnce(pid: 8899, reason: ChatTerminationReason.appQuit.rawValue)
        session.logProcessExitOnce(pid: 8899, reason: "程序自行結束（代碼 0）")

        XCTAssertEqual(logs.count, 1, "同一次程序生命週期嚴格只記一筆")
        XCTAssertEqual(logs[0].0, "聊天程序")
        XCTAssertTrue(logs[0].1.contains("CAFE1234"))
        XCTAssertTrue(logs[0].1.contains("claude"))
        XCTAssertTrue(logs[0].1.contains("pid 8899"))
        XCTAssertTrue(logs[0].1.contains("App結束"))
        XCTAssertFalse(logs[0].1.contains(secretTitle), "絕對不可把聊天室標題寫進 EventLog")

        // 啟動下一輪後可再記下一筆
        session.resetExitLogGuardForNewRun()
        session.logProcessExitOnce(pid: 9900, reason: ChatTerminationReason.idleRelease.rawValue)
        XCTAssertEqual(logs.count, 2)
        XCTAssertTrue(logs[1].1.contains("pid 9900"))
        XCTAssertTrue(logs[1].1.contains("閒置回收"))
        XCTAssertFalse(logs[1].1.contains(secretTitle))
    }

    func testTerminateWithoutRunningProcessDoesNotLogExit() {
        var logs: [(String, String)] = []
        EventLog.testSink = { cat, msg in logs.append((cat, msg)) }
        defer { EventLog.testSink = nil }

        let session = ChatSession(claudeSession: UUID(), directory: NSTemporaryDirectory())
        session.conversationTag = UUID().uuidString.lowercased()
        session.terminate(reason: .appQuit)
        session.terminate(reason: .idleRelease)

        XCTAssertTrue(logs.isEmpty, "未啟動任何程序或內建引擎時，terminate 不應寫出虛假的結束紀錄")
    }

    func testAppQuitAndIdleReleaseAndOtherReasonsAreDistinct() {
        let reasons = ChatTerminationReason.allCases.map(\.rawValue)
        XCTAssertEqual(Set(reasons).count, reasons.count, "所有結束原因字串應互不重複，才能從紀錄清楚區分")
        XCTAssertFalse(reasons.contains(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }))
        XCTAssertEqual(ChatTerminationReason.appQuit.rawValue, "App結束")
        XCTAssertEqual(ChatTerminationReason.idleRelease.rawValue, "閒置回收")
        XCTAssertEqual(ChatTerminationReason.tabClosed.rawValue, "關閉分頁")
        XCTAssertEqual(ChatTerminationReason.switchModel.rawValue, "切換模型")
    }

    func testNaturalExitReasonCoversExitZeroNonZeroSignalAndPendingBrokenPipe() {
        let ok = ChatSession.naturalExitReason(pendingReason: nil, terminationReason: .exit, terminationStatus: 0)
        XCTAssertEqual(ok, "程序自行結束（代碼 0）")

        let err = ChatSession.naturalExitReason(pendingReason: nil, terminationReason: .exit, terminationStatus: 2)
        XCTAssertEqual(err, "程序異常結束（代碼 2）")

        let sig = ChatSession.naturalExitReason(pendingReason: nil, terminationReason: .uncaughtSignal, terminationStatus: 9)
        XCTAssertEqual(sig, "外部訊號終止（訊號 9）")

        let pipe = ChatSession.naturalExitReason(pendingReason: .stdinBrokenPipe, terminationReason: .exit, terminationStatus: 1)
        XCTAssertEqual(pipe, "標準輸入管線中斷（代碼 1）")
    }

    func testDifferentEnginesReportAccurateModelCategoryInExitLog() {
        var logs: [(String, String)] = []
        EventLog.testSink = { cat, msg in logs.append((cat, msg)) }
        defer { EventLog.testSink = nil }

        let cases: [(String, (ChatSession) -> Void)] = [
            ("claude", { _ in }),
            ("agy", { $0.agyModel = "gemini-4-hydrogen-high" }),
            ("codex", { $0.codexModel = "gpt-6-luna" }),
            ("copilot", { $0.copilotModel = "auto" }),
            ("local", { $0.mlxModel = "qwen3.5-4b" }),
            ("apple", { $0.appleModel = "apple-default" }),
            ("local", { $0.localEndpoint = LocalModel(name: "Local", baseURL: "http://127.0.0.1:8080", model: "qwen") }),
        ]

        for (index, item) in cases.enumerated() {
            let convID = UUID(uuidString: String(format: "%08X-0000-0000-0000-000000000001", index + 1))!
            let s = ChatSession(claudeSession: UUID(), directory: NSTemporaryDirectory())
            s.conversationTag = convID.uuidString.lowercased()
            item.1(s)
            s.logProcessExitOnce(pid: Int32(1000 + index), reason: ChatTerminationReason.idleRelease.rawValue)
            XCTAssertTrue(logs.last?.1.contains("（\(item.0)）") == true)
            XCTAssertTrue(logs.last?.1.contains(String(convID.uuidString.prefix(8).uppercased())) == true)
        }
    }

    func testLateOldProcessExitDoesNotSuppressNewProcessExitLog() {
        var logs: [(String, String)] = []
        EventLog.testSink = { cat, msg in logs.append((cat, msg)) }
        defer { EventLog.testSink = nil }

        // 不啟動外部程序，僅以獨立 Process 物件驗證程序生命週期綁定與 handler 身分比對。
        let convID = UUID(uuidString: "feed5678-1111-2222-3333-444455556666")!
        let session = ChatSession(claudeSession: UUID(), directory: NSTemporaryDirectory())
        session.conversationTag = convID.uuidString.lowercased()

        let oldProc = Process()
        let newProc = Process()
        session.attachProcessForTest(oldProc)
        session.resetExitLogGuardForNewRun(for: oldProc)

        // 重開成新程序後，舊程序的 terminationHandler 晚到：不得記舊程序，也不得阻擋新程序日後記結束紀錄
        session.attachProcessForTest(newProc)
        session.resetExitLogGuardForNewRun(for: newProc)

        XCTAssertFalse(
            session.handleProcessTerminationLogIfCurrent(
                process: oldProc,
                pid: 1001,
                reason: "程序自行結束（代碼 0）"
            )
        )
        XCTAssertTrue(logs.isEmpty)

        XCTAssertTrue(
            session.handleProcessTerminationLogIfCurrent(
                process: newProc,
                pid: 1002,
                reason: ChatTerminationReason.idleRelease.rawValue
            )
        )
        XCTAssertEqual(logs.count, 1)
        XCTAssertTrue(logs[0].1.contains("pid 1002"))
        XCTAssertTrue(logs[0].1.contains("閒置回收"))

        // 同一新程序重複觸發仍只記一筆
        _ = session.handleProcessTerminationLogIfCurrent(
            process: newProc,
            pid: 1002,
            reason: ChatTerminationReason.appQuit.rawValue
        )
        XCTAssertEqual(logs.count, 1)

        // 即使舊 Process 物件直接遲到記錄一次，也不能讓新 Process 物件在另一條紀錄被吞掉
        logs.removeAll()
        let secondSession = ChatSession(claudeSession: UUID(), directory: NSTemporaryDirectory())
        secondSession.conversationTag = convID.uuidString.lowercased()
        let procA = Process()
        let procB = Process()
        secondSession.resetExitLogGuardForNewRun(for: procA)
        secondSession.resetExitLogGuardForNewRun(for: procB)

        secondSession.logProcessExitOnce(process: procA, pid: 2001, reason: ChatTerminationReason.other.rawValue)
        secondSession.logProcessExitOnce(process: procA, pid: 2001, reason: "程序自行結束（代碼 0）")
        secondSession.logProcessExitOnce(process: procB, pid: 2002, reason: ChatTerminationReason.tabClosed.rawValue)

        XCTAssertEqual(logs.count, 2)
        XCTAssertTrue(logs[0].1.contains("pid 2001"))
        XCTAssertTrue(logs[1].1.contains("pid 2002"))
        XCTAssertTrue(logs[1].1.contains("關閉分頁"))
    }
}
