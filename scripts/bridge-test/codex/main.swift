import Foundation
var sent: [[String: Any]] = []; var emitted: [[String: Any]] = []
func check(_ ok: Bool, _ name: String) { print(ok ? "PASS" : "FAIL", name); if !ok { failed = true } }
var failed = false
// ---- Codex
let sid = UUID()
let c = CodexBridge(session: sid, directory: "/tmp", model: "m")
c.send = { sent.append($0) }; c.emit = { emitted.append($0) }
try? FileManager.default.removeItem(at: c.transcriptURL)
c.start()
func lastID(_ m: String) -> Int { ((sent.last { $0["method"] as? String == m })?["id"] as? NSNumber)?.intValue ?? -1 }
c.incoming(["id": lastID("thread/start"), "result": ["thread": ["id": "T1"]]])
// 1. 使用者打 / 開頭（有 uuid）要送出；內部（沒 uuid）要吃掉
sent = []
c.outgoing(["type": "user", "message": ["role": "user", "content": "/effort high"]])
check(!sent.contains { $0["method"] as? String == "turn/start" }, "codex 內部 /effort 吃掉")
c.outgoing(["type": "user", "uuid": "U1", "message": ["role": "user", "content": "/Volumes/x/a.log 看一下"]])
check(sent.contains { $0["method"] as? String == "turn/start" }, "codex 使用者 / 開頭照送")
// 4. turn/start 錯誤要補 isReplay
emitted = []
c.incoming(["id": lastID("turn/start"), "error": ["message": "bad"]])
check(emitted.contains { $0["isReplay"] as? Bool == true && $0["uuid"] as? String == "u1" }, "codex turn/start 錯誤補 isReplay")
// 2. 插話失敗時紀錄順序：user2 要在 answer1 之後
c.outgoing(["type": "user", "uuid": "U2", "message": ["role": "user", "content": "第一則"]])
c.incoming(["method": "turn/started", "params": ["turn": ["id": "R1"]]])
c.outgoing(["type": "user", "uuid": "U3", "message": ["role": "user", "content": "插話"]])
c.steer("U3")
let steerID = lastID("turn/steer")
c.incoming(["method": "item/completed", "params": ["item": ["type": "agentMessage", "id": "A1", "text": "回答一"]]])
c.incoming(["id": steerID, "error": ["message": "no active turn"]])
c.incoming(["method": "turn/completed", "params": ["turn": ["id": "R1", "status": "completed"]]])
let lines = (try? String(contentsOf: c.transcriptURL, encoding: .utf8))?.split(separator: "\n").map(String.init) ?? []
let iAns = lines.firstIndex { $0.contains("回答一") } ?? -1, iSteer = lines.firstIndex { $0.contains("插話") } ?? -1
print("  紀錄行：", lines.map { $0.contains("回答一") ? "答1" : $0.contains("插話") ? "插話" : $0.contains("第一則") ? "問1" : $0.contains("a.log") ? "問0" : "?" })
check(iAns >= 0 && iSteer > iAns, "codex 插話失敗紀錄排在回答後")
check(lines.filter { $0.contains("插話") }.count == 1, "codex 插話只記一次")
// 插話成功也要記一次
c.incoming(["method": "turn/started", "params": ["turn": ["id": "R2"]]])
c.outgoing(["type": "user", "uuid": "U4", "message": ["role": "user", "content": "成功插話"]])
c.steer("U4"); c.incoming(["id": lastID("turn/steer"), "result": [:]])
let l2 = (try? String(contentsOf: c.transcriptURL, encoding: .utf8)) ?? ""
check(l2.components(separatedBy: "成功插話").count - 1 == 1, "codex 插話成功記一次")
// ---- turn/interrupt：目前 turn 的 threadId／turnId 必須送到 app-server；interrupted 結束後清理並結束忙碌狀態
let stopID = UUID()
let stopBridge = CodexBridge(session: stopID, directory: "/tmp", model: "m")
var stopSent: [[String: Any]] = [], stopEmitted: [[String: Any]] = []
stopBridge.send = { stopSent.append($0) }; stopBridge.emit = { stopEmitted.append($0) }
stopBridge.start()
let threadStartID = (stopSent.last { $0["method"] as? String == "thread/start" }?["id"] as? NSNumber)?.intValue ?? -1
stopBridge.incoming(["id": threadStartID, "result": ["thread": ["id": "INT-T"]]])
stopBridge.outgoing(["type": "user", "uuid": "INT-U", "message": ["role": "user", "content": "慢慢回答"]])
let turnStartID = (stopSent.last { $0["method"] as? String == "turn/start" }?["id"] as? NSNumber)?.intValue ?? -1
check(turnStartID > 0, "codex 假 app-server 已收到 turn/start")
stopBridge.incoming(["method": "turn/started", "params": ["turn": ["id": "INT-R"]]])
stopBridge.interrupt()
let interrupt = stopSent.last { $0["method"] as? String == "turn/interrupt" }
let interruptParams = interrupt?["params"] as? [String: Any] ?? [:]
check(interrupt?["jsonrpc"] as? String == "2.0" && interruptParams["threadId"] as? String == "INT-T" && interruptParams["turnId"] as? String == "INT-R", "codex 中斷送 turn/interrupt 並帶目前 thread／turn")
stopBridge.incoming(["id": interrupt?["id"] ?? -1, "result": [:]])
stopBridge.incoming(["method": "turn/completed", "params": ["turn": ["id": "INT-R", "status": "interrupted"]]])
check(stopEmitted.contains { $0["type"] as? String == "result" && $0["is_error"] as? Bool == true }, "codex interrupted 完成事件送 result 結束生成")
// ---- MCP 工具結果是 JSON null：以前 JSONSerialization 丟 ObjC 例外整個 App 崩潰（exit 134）；現在要照常收尾
emitted = []
c.incoming(["method": "item/started", "params": ["item": ["type": "mcpToolCall", "id": "M1", "server": "s", "tool": "t", "arguments": [String: Any]()]]])
c.incoming(["method": "item/completed", "params": ["item": ["type": "mcpToolCall", "id": "M1", "status": "completed", "result": NSNull()]]])
let nullRes = emitted.compactMap { String(data: try! JSONSerialization.data(withJSONObject: $0), encoding: .utf8) }.joined()
check(nullRes.contains("tool_result") && nullRes.contains("M1"), "codex MCP 結果為 null 不崩潰且有收尾")
// ---- Copilot 5
let cpID = UUID()
let cp = CopilotBridge(session: cpID, directory: "/tmp", model: "m")
cp.send = { sent.append($0) }; cp.emit = { emitted.append($0) }
cp.mode = "auto"; emitted = []
cp.incoming(["method": "session/update", "params": ["update": ["sessionUpdate": "tool_call", "toolCallId": "C1", "kind": "execute", "title": "Run"]]])
cp.incoming(["id": 99, "method": "session/request_permission", "params": ["toolCall": ["toolCallId": "C1", "kind": "execute", "rawInput": ["command": "ls -la /secret-dir"]], "options": [["optionId": "a", "kind": "allow_once"]]]])
cp.incoming(["method": "session/update", "params": ["update": ["sessionUpdate": "tool_call_update", "toolCallId": "C1", "status": "completed"]]])
let last = emitted.compactMap { String(data: try! JSONSerialization.data(withJSONObject: $0), encoding: .utf8) }.filter { $0.contains("ls -la") }.joined()
check(last.contains("ls -la"), "copilot 自動放行後工具卡參數完整")
// ---- 對話還沒開好就按停止：排隊那則收成「已停止」，之後 thread 開好也不能送出
do {
    let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("codex-early-stop-\(UUID()).jsonl")
    defer { try? FileManager.default.removeItem(at: url) }
    let b = CodexBridge(session: UUID(), directory: "/tmp", model: "m", transcriptURL: url, loadThread: { "OLD" }, saveThread: { _ in })
    var out: [[String: Any]] = [], ev: [[String: Any]] = []
    b.send = { out.append($0) }; b.emit = { ev.append($0) }
    b.start()
    b.outgoing(["type": "user", "uuid": "E1", "message": ["role": "user", "content": "刪掉整個資料夾"]])
    check(b.interrupt(), "codex 開對話中按停止有處理")
    check(ev.contains { $0["isReplay"] as? Bool == true && $0["uuid"] as? String == "e1" } && ev.contains { $0["stopped"] as? Bool == true }, "codex 開對話中按停止：該則收成已停止")
    b.incoming(["id": out.last { $0["method"] as? String == "thread/resume" }?["id"] ?? -1, "result": ["thread": ["id": "T"]]])
    check(!out.contains { $0["method"] as? String == "turn/start" }, "codex 停止後 thread 開好不再送出")
    b.outgoing(["type": "user", "uuid": "E2", "message": ["role": "user", "content": "下一則"]])
    check(out.contains { $0["method"] as? String == "turn/start" }, "codex 停止後下一則照常送出")
}
// ---- 換服務來源要另開對話：交接文字跟使用者訊息同一個回合送；停止過、沒送出的不能出現在交接裡
/// 讀不到紀錄檔要算失敗，不能當成空的
func transcriptText(_ url: URL, _ name: String) -> String {
    guard let text = try? String(contentsOf: url, encoding: .utf8), !text.isEmpty else { check(false, name + "：紀錄檔讀得到"); return "" }
    return text
}
do {
    let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("codex-handoff-stop-\(UUID()).jsonl")
    defer { try? FileManager.default.removeItem(at: url) }
    // 舊紀錄：做完的一輪、沒標記但緊接著「已停止」的一輪、有工具才停的一輪
    let old: [[String: Any]] = [
        ["type": "user", "message": ["role": "user", "content": "OLD-DONE"]],
        ["type": "assistant", "message": ["role": "assistant", "content": "OLD-ANSWER"]],
        ["type": "user", "message": ["role": "user", "content": "OLD-CANCELLED"]],
        ["type": "result", "subtype": "stopped", "stopped": true],
        ["type": "user", "message": ["role": "user", "content": "OLD-PARTIAL"]],
        ["type": "assistant", "message": ["role": "assistant", "content": "HALF"]],
        ["type": "result", "subtype": "stopped", "stopped": true],
    ]
    try! old.map { String(data: try! JSONSerialization.data(withJSONObject: $0), encoding: .utf8)! + "\n" }.joined().write(to: url, atomically: true, encoding: .utf8)
    var saved: [String] = []
    let b = CodexBridge(session: UUID(), directory: "/tmp", model: "m", transcriptURL: url, loadThread: { "OLD" }, saveThread: { saved.append($0) })
    var out: [[String: Any]] = []
    b.send = { out.append($0) }; b.emit = { _ in }
    func id(_ m: String) -> Any { out.last { $0["method"] as? String == m }?["id"] ?? -1 }
    func turns() -> [String] {
        out.filter { $0["method"] as? String == "turn/start" }.map {
            (($0["params"] as? [String: Any])?["input"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n---\n")
        }
    }
    b.start()
    b.outgoing(["type": "user", "uuid": "H1", "message": ["role": "user", "content": "CANCELLED-NEW"]])
    b.incoming(["id": id("thread/resume"), "error": ["message": "This chat uses a, but your current provider is b"]])
    b.interrupt()
    check(transcriptText(url, "codex 取消").contains("CANCELLED-NEW"), "codex 取消的那則畫面紀錄還在")
    b.incoming(["id": id("thread/start"), "result": ["thread": ["id": "T2"]]])
    check(turns().isEmpty, "codex 停止後，交接文字不自己開一輪")
    check(saved.isEmpty, "codex 交接還沒送到前不換掉舊 thread")
    b.outgoing(["type": "user", "uuid": "H2", "message": ["role": "user", "content": "NEXT"]])
    let first = turns().first ?? ""
    check(turns().count == 1 && first.contains("對話交接") && first.hasSuffix("NEXT"), "codex 交接和使用者訊息在同一個回合")
    check(first.contains("OLD-DONE") && first.contains("OLD-ANSWER") && first.contains("OLD-PARTIAL"), "codex 交接帶有真的做過的內容")
    check(!first.isEmpty && !first.contains("CANCELLED-NEW") && !first.contains("OLD-CANCELLED"), "codex 交接不含已取消的指令（有標記與沒標記）")
    b.incoming(["id": id("turn/start"), "result": ["turn": ["id": "R1"]]])
    check(saved == ["T2"], "codex 交接送到後才存新 thread")
    b.incoming(["method": "turn/started", "params": ["turn": ["id": "R1"]]])
    b.incoming(["method": "turn/completed", "params": ["turn": ["id": "R1", "status": "completed"]]])
    check(turns().count == 1, "codex 交接後一則訊息只送一個回合")
    b.outgoing(["type": "user", "uuid": "H3", "message": ["role": "user", "content": "THIRD"]])
    check(turns().count == 2 && turns()[1] == "THIRD", "codex 之後不再重複帶交接")
}
// 交接那一輪沒開成：下一則要再帶一次
do {
    let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("codex-handoff-fail-\(UUID()).jsonl")
    defer { try? FileManager.default.removeItem(at: url) }
    let b = CodexBridge(session: UUID(), directory: "/tmp", model: "m", transcriptURL: url, loadThread: { "OLD" }, saveThread: { _ in })
    var out: [[String: Any]] = []
    b.send = { out.append($0) }; b.emit = { _ in }
    func id(_ m: String) -> Any { out.last { $0["method"] as? String == m }?["id"] ?? -1 }
    b.start()
    b.outgoing(["type": "user", "uuid": "F1", "message": ["role": "user", "content": "一"]])
    b.incoming(["id": id("thread/resume"), "error": ["message": "This chat uses a, but your current provider is b"]])
    b.incoming(["id": id("thread/start"), "result": ["thread": ["id": "T2"]]])
    b.incoming(["id": id("turn/start"), "error": ["message": "bad"]])
    b.outgoing(["type": "user", "uuid": "F2", "message": ["role": "user", "content": "二"]])
    let last = String(data: try! JSONSerialization.data(withJSONObject: out.last!), encoding: .utf8)!
    check(last.contains("對話交接"), "codex 交接那輪沒開成，下一則再帶")
}
// ---- 這輪結束時橋接被關掉（設定重開）：不能再從佇列取件、記錄或回送
do {
    let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("copilot-close-\(UUID()).jsonl")
    defer { try? FileManager.default.removeItem(at: url) }
    let b = CopilotBridge(session: UUID(), directory: "/tmp", model: "auto", transcriptURL: url, loadSessionID: { nil }, saveSessionID: { _ in })
    var out: [[String: Any]] = [], ev: [[String: Any]] = []
    b.send = { out.append($0) }
    b.emit = { ev.append($0); if $0["type"] as? String == "result" { b.close() } }
    b.start(); b.incoming(["id": 1, "result": [:]]); b.incoming(["id": 2, "result": ["sessionId": "S"]])
    b.outgoing(["type": "user", "uuid": "a", "message": ["role": "user", "content": "第一則"]])
    b.outgoing(["type": "user", "uuid": "b", "message": ["role": "user", "content": "第二則"]])
    b.incoming(["id": 3, "result": ["stopReason": "end_turn"]])
    check(!ev.contains { $0["uuid"] as? String == "b" }, "copilot 關掉後排隊那則不回送成已送達")
    let recorded = transcriptText(url, "copilot 關掉後")
    check(recorded.contains("第一則"), "copilot 關掉前那則有記下來")
    check(!recorded.isEmpty && !recorded.contains("第二則"), "copilot 關掉後排隊那則不記成已送出")
}
// ---- Copilot 接回失敗：暫時性錯誤與登入失敗不能開新的、不能蓋掉舊編號；真的不存在才開新的，而且先備份、有提示
func copilotLoad(_ replies: [[String: Any]]) -> (saved: String, backups: [String], sent: [String], events: [[String: Any]]) {
    let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("copilot-load-\(UUID()).jsonl")
    defer { try? FileManager.default.removeItem(at: url) }
    var saved = "OLD", backups: [String] = [], out: [[String: Any]] = [], ev: [[String: Any]] = []
    let b = CopilotBridge(session: UUID(), directory: "/tmp", model: "auto", transcriptURL: url,
                          loadSessionID: { saved }, saveSessionID: { saved = $0 }, backupSessionID: { backups.append($0) })
    b.send = { out.append($0) }; b.emit = { ev.append($0) }
    b.start(); b.incoming(["id": 1, "result": [:]])
    b.outgoing(["type": "user", "uuid": "q", "message": ["role": "user", "content": "接著問"]])
    for r in replies { var r = r; r["id"] = out.last?["id"]; b.incoming(r) }
    return (saved, backups, out.compactMap { $0["method"] as? String }, ev)
}
let netErr: [String: Any] = ["error": ["code": -32000, "message": "network timeout"]]
let once = copilotLoad([netErr, ["result": [:]]])
check(once.saved == "OLD" && !once.sent.contains("session/new") && once.sent.last == "session/prompt", "copilot 接回暫時失敗：重試一次後照舊編號接上並送出")
let twice = copilotLoad([netErr, netErr])
check(twice.saved == "OLD" && !twice.sent.contains("session/new") && twice.events.contains { $0["is_error"] as? Bool == true }, "copilot 接回一直失敗：報錯、不蓋舊編號")
let auth = copilotLoad([["error": ["code": -32000, "message": "Authentication required"]]])
check(auth.saved == "OLD" && !auth.sent.contains("session/new"), "copilot 登入失敗：不開新的、不蓋舊編號")
for (name, err) in [("讀取失敗", ["code": -32603, "message": "Cannot resume session 'OLD': session 'OLD' was found but could not be loaded: file not found"]),
                    ("沒點名的 resource not found", ["code": -32002, "message": "Resource not found"]),
                    ("內部錯誤", ["code": -32603, "message": "Internal error"])] as [(String, [String: Any])] {
    let r = copilotLoad([["error": err]])
    check(r.saved == "OLD" && !r.sent.contains("session/new"), "copilot 接回\(name)：分不清就不蓋舊編號")
}
for (name, err) in [("子資源不存在", ["code": -32002, "message": "Resource not found", "data": ["uri": "sessions/OLD/files/missing"]]),
                    ("子資源寫在訊息裡", ["code": -32002, "message": "Resource not found: sessions/OLD/files/missing"]),
                    ("別的 session", ["code": -32603, "message": "Cannot resume session 'OTHER': session not found"]),
                    ("沒點名的 session not found", ["code": -32603, "message": "Session not found"])] as [(String, [String: Any])] {
    let r = copilotLoad([["error": err]])
    check(r.saved == "OLD" && !r.sent.contains("session/new"), "copilot \(name)：不算這段不存在")
}
let named = copilotLoad([["error": ["code": -32002, "message": "Resource not found", "data": ["uri": "OLD"]]], ["result": ["sessionId": "NEW"]]])
check(named.saved == "NEW" && named.backups == ["OLD"], "copilot 點名這個編號的 resource not found：開新的並備份")
let noID = copilotLoad([["error": ["code": -32603, "message": "Session not found: OLD"]], ["result": [:]]])
check(noID.saved == "OLD" && noID.events.contains { $0["is_error"] as? Bool == true }, "copilot 開新的卻沒給編號：報錯，不把舊編號當新的")
let gone = copilotLoad([["error": ["code": -32603, "message": "Cannot resume session 'OLD': session not found"]], ["result": ["sessionId": "NEW"]]])
check(gone.saved == "NEW" && gone.backups == ["OLD"] && gone.events.contains { ($0["message"] as? String)?.contains("找不到這段舊對話") == true }, "copilot 舊對話不存在：備份舊編號、開新的並提示")
try? FileManager.default.removeItem(at: c.transcriptURL)
try? FileManager.default.removeItem(at: stopBridge.transcriptURL)
try? FileManager.default.removeItem(at: CopilotBridge.transcript(for: cpID))
appDefaults.removePersistentDomain(forName: "codenv-bridge-unit")
exit(failed ? 1 : 0)
