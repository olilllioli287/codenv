import Foundation
import XCTest
@testable import Workbench

final class BrowserServerUnattendedCreationGateTests: XCTestCase {
    private func makeTestServer(
        now: @escaping () -> Date,
        mode: @escaping () -> PresenceMode,
        enqueue: @escaping (_ title: String, _ reason: String?, _ by: String?) -> String?
    ) -> BrowserServer {
        let server = BrowserServer()
        server.unattendedChatCreationGate = UnattendedChatCreationGate(
            nowProvider: now,
            modeProvider: mode,
            enqueueProposal: enqueue
        )
        return server
    }

    private func sendSync(_ server: BrowserServer, _ req: [String: Any]) -> [String: Any] {
        var result: [String: Any] = [:]
        server.handleRequestForTest(req) { reply in
            result = reply
        }
        return result
    }

    /// 無人看管模式下，滾動 1 小時內第 1～10 個開新請求成功，第 11 個被擋並送進「等你決定」佇列一次；同名重複不再入隊。
    func testUnattendedBlocksEleventhCreationAndEnqueuesProposalOnce() {
        let currentTime = Date(timeIntervalSince1970: 1_700_000_000)
        var enqueuedCalls: [(title: String, reason: String?, by: String?)] = []
        var backendCreateCount = 0

        let server = makeTestServer(
            now: { currentTime },
            mode: { .unattended },
            enqueue: { title, reason, by in
                enqueuedCalls.append((title, reason, by))
                return "proposal-\(enqueuedCalls.count)"
            }
        )
        server.newChat = { _, name, _, _, _, _, _, _, _, _, _, done in
            backendCreateCount += 1
            done(["ok": true, "name": name])
        }
        server.newEngineChat = { _, name, _, _, _, _, _, _, _, _, done in
            backendCreateCount += 1
            done(["ok": true, "name": name])
        }
        server.handoffCreate = { _, _, name, _, done in
            backendCreateCount += 1
            done(["ok": true, "name": name])
        }
        server.commanderNew = { req, done in
            backendCreateCount += 1
            done(["ok": true, "name": (req["name"] as? String) ?? ""])
        }

        // 混合四種建立指令合計開 10 個聊天室，全數放行
        for i in 1...10 {
            let req: [String: Any]
            switch i % 4 {
            case 1:
                req = ["cmd": "new", "name": "chat-\(i)"]
            case 2:
                req = ["cmd": "new_engine", "name": "chat-\(i)", "engine": "codex"]
            case 3:
                req = ["cmd": "handoff_create", "target": "old-\(i)", "name": "chat-\(i)"]
            default:
                req = ["cmd": "commander_new", "op": "", "name": "chat-\(i)"]
            }
            let reply = sendSync(server, req)
            XCTAssertEqual(reply["ok"] as? Bool, true, "第 \(i) 個開新請求應成功")
        }
        XCTAssertEqual(backendCreateCount, 10)
        XCTAssertEqual(enqueuedCalls.count, 0)

        // 第 11 個被擋並送進「等你決定」佇列（呼叫一次）
        let eleventh = sendSync(server, ["cmd": "new", "name": "chat-11"])
        XCTAssertEqual(eleventh["ok"] as? Bool, false, "第 11 個開新請求在無人看管模式下應被擋")
        let err11 = (eleventh["error"] as? String) ?? ""
        XCTAssertTrue(err11.contains("已送進「等你決定」佇列"), "錯誤訊息應說明已送進「等你決定」佇列，實際：\(err11)")
        XCTAssertEqual(backendCreateCount, 10, "被擋的請求不得呼叫底層建立邏輯")
        XCTAssertEqual(enqueuedCalls.count, 1, "第 11 個請求應呼叫入隊函式一次")

        // 同一個一小時視窗內同名聊天室再送一次：照樣拒絕，但不再入隊
        let dupEleventh = sendSync(server, ["cmd": "new", "name": "chat-11"])
        XCTAssertEqual(dupEleventh["ok"] as? Bool, false)
        XCTAssertEqual(backendCreateCount, 10)
        XCTAssertEqual(enqueuedCalls.count, 1, "同小時內同名聊天室不可重複入隊")
    }

    /// 人在模式完全不限制、也不計數（第 11、12 個不擋，且之後切回無人看管模式仍從 0 起算）。
    func testPresentModeDoesNotLimitOrCountCreations() {
        var mode: PresenceMode = .present
        let currentTime = Date(timeIntervalSince1970: 1_700_000_000)
        var enqueueCount = 0
        var backendCreateCount = 0

        let server = makeTestServer(
            now: { currentTime },
            mode: { mode },
            enqueue: { _, _, _ in
                enqueueCount += 1
                return "proposal-\(enqueueCount)"
            }
        )
        server.newChat = { _, name, _, _, _, _, _, _, _, _, _, done in
            backendCreateCount += 1
            done(["ok": true, "name": name])
        }

        for i in 1...12 {
            let reply = sendSync(server, ["cmd": "new", "name": "present-\(i)"])
            XCTAssertEqual(reply["ok"] as? Bool, true, "人在模式第 \(i) 個請求不應被擋")
        }
        XCTAssertEqual(backendCreateCount, 12)
        XCTAssertEqual(enqueueCount, 0)

        // 切換到無人看管模式後，人在模式的 12 次不可被計入上限
        mode = .unattended
        let firstUnattended = sendSync(server, ["cmd": "new", "name": "unattended-1"])
        XCTAssertEqual(firstUnattended["ok"] as? Bool, true, "人在模式不計數，切到無人看管後應可正常開第 1 個")
    }

    /// 滾動一小時過後，視窗外紀錄清除，可以再開新聊天室。
    func testRollingOneHourWindowAllowsCreationAfterOneHour() {
        var currentTime = Date(timeIntervalSince1970: 1_700_000_000)
        var enqueueCount = 0

        let server = makeTestServer(
            now: { currentTime },
            mode: { .unattended },
            enqueue: { _, _, _ in
                enqueueCount += 1
                return "proposal-\(enqueueCount)"
            }
        )
        server.newChat = { _, name, _, _, _, _, _, _, _, _, _, done in
            done(["ok": true, "name": name])
        }

        for i in 1...10 {
            let reply = sendSync(server, ["cmd": "new", "name": "hour1-\(i)"])
            XCTAssertEqual(reply["ok"] as? Bool, true)
        }

        // 59 分 59 秒時仍被擋
        currentTime = currentTime.addingTimeInterval(3599)
        let stillBlocked = sendSync(server, ["cmd": "new", "name": "hour1-11"])
        XCTAssertEqual(stillBlocked["ok"] as? Bool, false)
        XCTAssertEqual(enqueueCount, 1)

        // 滿 1 小時（3600 秒）後可以再開
        currentTime = currentTime.addingTimeInterval(1)
        let afterHour = sendSync(server, ["cmd": "new", "name": "hour2-1"])
        XCTAssertEqual(afterHour["ok"] as? Bool, true, "一小時過後應可重新開新聊天室")
    }

    /// 佇列最多入隊 10 筆、入隊失敗也必須拒絕，且 commander_new 的 op=brief 不受限制。
    func testProposalCapFailureAndCommanderBriefExempt() {
        let currentTime = Date(timeIntervalSince1970: 1_700_000_000)
        var enqueueShouldFail = false
        var enqueueCalls = 0
        var briefCalls = 0

        let server = makeTestServer(
            now: { currentTime },
            mode: { .unattended },
            enqueue: { _, _, _ in
                enqueueCalls += 1
                return enqueueShouldFail ? nil : "proposal-\(enqueueCalls)"
            }
        )
        server.newChat = { _, name, _, _, _, _, _, _, _, _, _, done in
            done(["ok": true, "name": name])
        }
        server.commanderNew = { req, done in
            if BrowserServer.parseCommanderNewOp(req) == .brief {
                briefCalls += 1
            }
            done(["ok": true])
        }

        for i in 1...10 {
            XCTAssertEqual(sendSync(server, ["cmd": "new", "name": "base-\(i)"])["ok"] as? Bool, true)
        }

        // 入隊失敗也要拒絕
        enqueueShouldFail = true
        let failedEnqueue = sendSync(server, ["cmd": "new", "name": "fail-enqueue"])
        XCTAssertEqual(failedEnqueue["ok"] as? Bool, false, "入隊失敗時仍必須拒絕開新請求")
        XCTAssertEqual(enqueueCalls, 1)

        // 恢復正常入隊，最多入隊 10 筆不同名
        enqueueShouldFail = false
        enqueueCalls = 0
        for i in 1...10 {
            let reply = sendSync(server, ["cmd": "new", "name": "queued-\(i)"])
            XCTAssertEqual(reply["ok"] as? Bool, false)
        }
        XCTAssertEqual(enqueueCalls, 10, "同一小時最多入隊 10 筆")

        // 第 11 筆不同名超限請求：照樣拒絕但不再入隊
        let eleventhProposal = sendSync(server, ["cmd": "new", "name": "queued-11"])
        XCTAssertEqual(eleventhProposal["ok"] as? Bool, false)
        XCTAssertEqual(enqueueCalls, 10, "超過 10 筆佇列上限時不得再入隊")

        // commander_new 的 op=brief 不受開新上限限制
        let briefReply = sendSync(server, ["cmd": "commander_new", "op": "brief", "target": UUID().uuidString, "briefToken": "tok", "text": "hello"])
        XCTAssertEqual(briefReply["ok"] as? Bool, true, "commander_new 的 op=brief 不應被開新限制擋住")
        XCTAssertEqual(briefCalls, 1)
    }
}
