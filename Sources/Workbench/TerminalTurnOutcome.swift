import Foundation

/// 將引擎串流轉成「本輪完成／停止／失敗」。只有終止 result 才能判定失敗；
/// Codex 的 api_retry 等中途錯誤事件不會結束本輪。
struct TerminalTurnTracker {
    enum Outcome: Equatable {
        case completed
        case stopped
        case failed(String)
    }

    private(set) var failureGeneration = 0
    private(set) var stopGeneration = 0
    private(set) var lastFailureMessage: String?
    private var interruptionMarkerSeen = false

    mutating func clearFailure() {
        lastFailureMessage = nil
    }

    mutating func observe(_ raw: [String: Any]) -> (event: [String: Any], outcome: Outcome?) {
        if Self.isInterruptionMarker(raw) {
            interruptionMarkerSeen = true
            return (raw, nil)
        }
        guard raw["type"] as? String == "result" else { return (raw, nil) }

        var event = raw
        let stopped = interruptionMarkerSeen || Self.isStopped(raw)
        interruptionMarkerSeen = false
        if stopped {
            event["stopped"] = true
            event["is_error"] = false
            event["subtype"] = "stopped"
            event["result"] = L("已停止")
            stopGeneration += 1
            lastFailureMessage = nil
            return (event, .stopped)
        }

        if raw["is_error"] as? Bool == true {
            let message = Self.resultMessage(raw) ?? L("引擎回報執行錯誤")
            failureGeneration += 1
            lastFailureMessage = message
            return (event, .failed(message))
        }

        lastFailureMessage = nil
        return (event, .completed)
    }

    /// 停止時引擎沒有送 result 的補位事件
    static let stoppedResult: [String: Any] = ["type": "result", "subtype": "stopped", "stopped": true, "is_error": false]
    /// 不是有人按停止，是引擎的程序沒了
    static let processEndedResult: [String: Any] = stoppedResult.merging(["process_ended": true]) { $1 }

    static func isStopped(_ event: [String: Any]) -> Bool {
        event["stopped"] as? Bool == true
            || ["stopped", "interrupted"].contains(event["subtype"] as? String ?? "")
            || (event["type"] as? String == "result" && event["is_error"] as? Bool == true
                && interruptionMarkers.contains(event["result"] as? String ?? ""))   // 錯誤結果的內容整個就是標記，不是答案裡提到
    }

    /// 引擎自己插進對話的中斷標記：主回合的 user 事件、不是使用者訊息的回送（isReplay）、不是子代理的，而且整則就是那一句。
    /// 答案、貼上的紀錄、工具結果裡「提到」這句話都不算（以前掃字串，會把正常完成判成已停止，還波及下一輪）。
    static func isInterruptionMarker(_ event: [String: Any]) -> Bool {
        guard event["type"] as? String == "user", event["isReplay"] as? Bool != true,
              event["isSidechain"] as? Bool != true,
              event["parent_tool_use_id"] == nil || event["parent_tool_use_id"] is NSNull else { return false }
        let content = (event["message"] as? [String: Any])?["content"]
        let text: String?
        if let blocks = content as? [[String: Any]] {
            text = blocks.count == 1 && blocks[0]["type"] as? String == "text" ? blocks[0]["text"] as? String : nil
        } else {
            text = content as? String
        }
        return text.map { interruptionMarkers.contains($0.trimmingCharacters(in: .whitespacesAndNewlines)) } == true
    }
    private static let interruptionMarkers: Set<String> = ["[Request interrupted by user]", "[Request interrupted by user for tool use]"]

    static func resultMessage(_ event: [String: Any]) -> String? {
        if let text = event["result"] as? String, !text.isEmpty { return text }
        if let result = event["result"] as? [String: Any] {
            return (result["error"] as? String) ?? (result["message"] as? String)
        }
        return nil
    }

    static func completionLabel(_ event: [String: Any]) -> String {
        if isStopped(event) { return L("已停止") }
        return event["is_error"] as? Bool == true ? L("出錯") : L("完成")
    }

    static func supervisionNotice(conversation: String, event: [String: Any], detail: String? = nil) -> String? {
        if isStopped(event) { return "〔總指揮監督〕「\(conversation)」\(L("已停止"))" }
        guard event["is_error"] as? Bool == true else { return nil }
        return "〔總指揮監督〕「\(conversation)」\(L("引擎回報失敗"))：\(detail ?? L("引擎回報執行錯誤"))"
    }
}

