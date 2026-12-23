import Foundation
var bad = false
let a = AgyBridge(session: UUID(), model: "m")
a.cancelled = ["舊問題"]
let r1 = a.outgoing(["type": "user", "uuid": "X", "message": ["role": "user", "content": "/compact"]])
let c1 = (r1?["message"] as? [String: Any])?["content"] as? String ?? ""
print(c1 == "/compact" ? "PASS" : "FAIL", "agy /compact 不加附註", c1.prefix(20)); if c1 != "/compact" { bad = true }
let r2 = a.outgoing(["type": "user", "uuid": "Y", "message": ["role": "user", "content": "下一題"]])
let c2 = (r2?["message"] as? [String: Any])?["content"] as? String ?? ""
print(c2.contains("舊問題") ? "PASS" : "FAIL", "agy 附註留到下一則"); if !c2.contains("舊問題") { bad = true }
// 斷線重送：工具一開始跑（ACTIVE）就不能自動重送；什麼工具都沒跑過才可以
func retried(_ steps: [[String: Any]]) -> (retry: Bool, text: String) {
    let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("agy-retry-\(UUID()).jsonl")
    defer { try? FileManager.default.removeItem(at: url) }
    let b = AgyBridge(session: UUID(), model: "m", transcriptURL: url)
    _ = b.outgoing(["type": "user", "uuid": "u", "message": ["role": "user", "content": "跑 git push"]])
    _ = b.incoming(["event": "step_update", "step_update": ["step_type": "user_input", "state": "DONE", "step_index": 1]])
    for s in steps { _ = b.incoming(["event": "step_update", "step_update": s]) }
    let ev = b.incoming(["event": "result", "result": ["status": "ERROR", "error": "connection reset by peer"]])
    return (b.takeRetryRequest() != nil, ev.last?["result"] as? String ?? "")
}
func tool(_ state: String) -> [String: Any] {
    ["step_type": "tool", "state": state, "step_index": 2, "tool_info": ["name": "run_command", "parameters": ["CommandLine": "git push"], "output": "ok"]]
}
func check(_ ok: Bool, _ name: String) { print(ok ? "PASS" : "FAIL", name); if !ok { bad = true } }
let mid = retried([tool("ACTIVE")])
check(!mid.retry, "agy 指令開始後斷線不自動重送")
check(mid.text.contains("沒有自動重送"), "agy 不重送時有說明")
check(!retried([tool("ACTIVE"), tool("DONE")]).retry, "agy 指令做完後斷線不自動重送")
check(retried([]).retry, "agy 還沒跑工具時斷線照舊自動重送")
exit(bad ? 1 : 0)
