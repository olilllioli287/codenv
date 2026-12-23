import Foundation

// 手機能做什麼、不能做什麼的規則（純函式，swift test 直接測）。手機版只收緊、不放寬桌面的規則。

enum RemotePolicy {
    /// 手機新開的一律用這個模式
    static let newChatMode = "default"
    /// 不能從手機新增這家的聊天室的原因；nil＝可以。跟送訊息同一個判斷：新開的也不能一問都不問
    static func creationBlocker(engine: String, allowBypass: Bool) -> String? {
        replyBlocker(category: engine, terminal: false, modes: [newChatMode], allowBypass: allowBypass)
    }

    /// 手機不能回這段的原因；nil＝可以回。modes 是目前確認的與排隊中的權限模式，任何一個放行一切就算
    static func replyBlocker(category: String, terminal: Bool, modes: [String], allowBypass: Bool) -> String? {
        if terminal { return L("這段在電腦上用終端機打開，手機只能看紀錄。請在電腦上切回聊天介面。") }
        if !allowBypass, modes.contains(where: { isBypass(category: category, mode: $0) }) {
            // 按鈕上寫的不是「全部不問」、實際卻不會問的：照實說，不然使用者看不懂為什麼被擋
            if let warning = PermissionMode.engine(category: category).flatMap({ e in modes.compactMap { PermissionMode.askIgnoredWarning(engine: e, mode: $0) }.first }) {
                return warning + L("所以手機預設不能送訊息，也不能新增這種聊天室。要從手機操作，請在電腦的設定「手機」打開「允許手機操作全部不問的聊天室」。")
            }
            return L("這段對話的權限是「全部不問」，手機預設只能看。要從手機操作，請在電腦的設定「手機」打開「允許手機操作全部不問的聊天室」。")
        }
        return nil
    }

    /// 放行一切的模式：bypassPermissions、Copilot／agy 的 auto、agy 除了「只規劃」以外的（它不會問），以及不認得的模式（保守）
    static func isBypass(category: String, mode: String) -> Bool {
        guard PermissionMode.isValidMode(mode) else { return true }
        let engine = PermissionMode.engine(category: category) ?? .claude
        return PermissionMode.isFullBypass(engine: engine, mode: mode) || PermissionMode.askIgnored(engine: engine, mode: mode)
    }
}

/// 手機看的權限卡：把工具參數「全部」攤開，不挑欄位（挑了就有看不到的部分）；太長才截斷，截斷就不能允許
enum RemotePermission {
    struct Card: Equatable {
        let tool: String
        let text: String
        let truncated: Bool
        /// 這類詢問不能從手機允許的原因（要看電腦上的選項）；nil＝可以
        let unanswerable: String?
    }
    static let limit = 60_000
    static var truncatedReason: String { L("內容太長，手機看不到全部，不能從手機允許。請在電腦上看完整內容，或在這裡拒絕。") }

    /// 不能從手機允許的原因；nil＝可以。拒絕不經過這裡，永遠可以。
    /// 對方有沒有給內容跟桌面用同一套判斷（ApprovalContent）；手機的卡片沒有「顯示全部」，被截斷就是不能允許，不管幾行
    static func allowBlocker(_ request: [String: Any], _ card: Card) -> String? {
        if let why = card.unanswerable { return why }
        let why = ApprovalContent.refusal(request, sawEverything: !card.truncated)
        return card.truncated && why != ApprovalContent.missingReason ? truncatedReason : why
    }

    static func card(_ request: [String: Any]) -> Card {
        let tool = request["tool_name"] as? String ?? "?"
        let input = request["input"] as? [String: Any] ?? [:]
        var rest = input
        var parts: [String] = []
        func take(_ key: String, _ prefix: String = "") {
            guard let s = input[key] as? String else { return }
            parts.append(prefix + s); rest[key] = nil
        }
        switch tool {
        case "Bash": take("command", "$ "); take("description")
        case "Write": take("file_path"); take("content")
        case "Edit": take("file_path"); take("old_string", "- "); take("new_string", "+ ")
        case "WebFetch": take("url"); take("prompt")
        case "ExitPlanMode": take("plan")
        default: break
        }
        if !rest.isEmpty || parts.isEmpty { parts.append(json(rest)) }
        for key in ["description", "blocked_path", "decision_reason"] {
            if let s = request[key] as? String, !s.isEmpty, !parts.contains(s) { parts.append(s) }
        }
        let full = visible(parts.joined(separator: "\n"))
        let clipped = String(full.prefix(limit))
        return Card(tool: visible(tool), text: clipped, truncated: clipped.count < full.count,
                    unanswerable: ["AskUserQuestion", "ExitPlanMode"].contains(tool) ? L("這類詢問要看電腦上的選項，請回電腦上回答，或在這裡拒絕。") : nil)
    }

    private static func json(_ value: [String: Any]) -> String {
        guard JSONSerialization.isValidJSONObject(value),
              let d = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else { return "\(value)" }
        return String(decoding: d, as: UTF8.self)
    }

    /// 看不見的控制字元、零寬字元、雙向文字控制字元換成看得見的寫法：不然指令可以把一部分藏起來或倒著顯示
    static func visible(_ s: String) -> String {
        var out = String.UnicodeScalarView()
        for u in s.unicodeScalars {
            let v = u.value
            let hidden = (v < 0x20 && v != 0x0A && v != 0x09) || (0x7F...0x9F).contains(v) || v == 0xAD || v == 0x61C
                || (0x200B...0x200C).contains(v) || (0x200E...0x200F).contains(v) || (0x2028...0x202E).contains(v)
                || (0x2060...0x206F).contains(v) || v == 0xFEFF || (0xE0000...0xE007F).contains(v)
            if hidden { out.append(contentsOf: "⟨U+\(String(format: "%04X", v))⟩".unicodeScalars) } else { out.append(u) }
        }
        return String(out)
    }
}

extension ChatPane {
    /// 這格手機能不能回；nil＝可以
    var remoteReplyBlocker: String? {
        RemotePolicy.replyBlocker(category: session.modelCategory, terminal: false,
                                  modes: [session.confirmedMode, session.cyclePermissionMode], allowBypass: Prefs.shared.remoteAllowBypass)
    }
}
