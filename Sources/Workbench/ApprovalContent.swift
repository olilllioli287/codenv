import Foundation

/// 權限詢問「看得到內容才能允許」的判斷，只看請求本身，不信畫面上按鈕的狀態。
/// 桌面（ChatPane）收到允許回覆時一定會過這裡；手機版回答時也呼叫 `refusal`，把「手機上有沒有完整顯示」傳進來就好。
/// 規則跟 chat.js 的 permMissing 對應，改一邊要改另一邊（SecurityAudit1222Tests 會拿同一批請求比對兩邊）。
/// 看不懂的請求（沒有工具名稱、參數不是物件、少了必填欄位）一律不能允許；拒絕不經過這裡，永遠可以。
enum ApprovalContent {
    /// 超過這個行數，畫面會先截斷、要按「顯示全部」。跟 chat.js 的 DIFF_MAX 相同
    static let fullViewLines = 800

    struct Check: Equatable {
        /// 對方沒有給非看不可的東西：要跑的指令、要改的內容…（跟「內容是空檔案」不同）
        var missing = false
        /// 內容長到畫面可能先截斷，要確認使用者已經看到全部
        var needsFullView = false
    }

    static var missingReason: String { L("對方沒有提供完整內容，不能允許。請拒絕，或請它附上內容再試一次。") }
    static var unseenReason: String { L("內容還沒全部顯示，沒有允許。請按「顯示全部」看完再允許。") }

    /// 不能允許的原因；nil＝可以。sawEverything：使用者眼前的畫面是否已經沒有任何截斷
    static func refusal(_ request: [String: Any], sawEverything: Bool) -> String? {
        let c = check(request)
        if c.missing { return missingReason }
        return c.needsFullView && !sawEverything ? unseenReason : nil
    }

    static func check(_ request: [String: Any]) -> Check {
        guard let tool = request["tool_name"] as? String, !tool.isEmpty, let input = request["input"] as? [String: Any],
              request["codenv_no_allow"] as? Bool != true else { return Check(missing: true) }      // 橋接說對方沒有給可用的允許選項
        var out = Check()
        func text(_ value: Any?) {
            guard let s = value as? String else { out.missing = true; return }
            if lineCount(s) > fullViewLines { out.needsFullView = true }
        }
        func require(_ key: String) { if (input[key] as? String ?? "").isEmpty { out.missing = true } }
        /// 改之前與改之後：少一邊、或兩邊一樣（沒有任何差異），都算沒給內容。畫面最多畫「舊＋新」這麼多行
        func pair(_ edits: [[String: Any]]) {
            var lines = 0
            for e in edits {
                guard let old = e["old_string"] as? String, let new = e["new_string"] as? String,
                      !old.utf8.elementsEqual(new.utf8) else { out.missing = true; return }
                lines += lineCount(old) + lineCount(new)
            }
            if lines > fullViewLines { out.needsFullView = true }
        }

        switch tool {
        case "Write":
            require("file_path"); text(input["content"])
        case "Edit":
            require("file_path"); pair([input])
        case "MultiEdit":
            require("file_path")
            let edits = input["edits"] as? [[String: Any]] ?? []
            if edits.isEmpty { out.missing = true } else { pair(edits) }
        case "NotebookEdit":
            require("notebook_path")
            if input["edit_mode"] as? String != "delete" { text(input["new_source"]) }
        case "Delete":
            require("file_path")
        case "ApplyPatch":
            let changes = input["changes"] as? [[String: Any]] ?? []
            if changes.isEmpty { out.missing = true }
            for c in changes {
                if (c["path"] as? String ?? "").isEmpty { out.missing = true }
                let diff = c["diff"] as? String
                switch c["kind"] as? String {
                case "add": text(c["diff"])                                    // 空字串＝空檔案，沒有這個欄位才是沒給
                case "delete": if let diff { text(diff) }                      // 刪檔不一定附舊內容
                case "update":
                    if let diff, !diff.isEmpty { text(diff) } else if (c["move_to"] as? String ?? "").isEmpty { out.missing = true }
                default: out.missing = true
                }
            }
        // 以下幾種畫面本來就整段顯示，只看有沒有給
        case "Bash":
            require("command")
        case "Read":
            require("file_path")
        case "WebFetch":
            require("url")
        case "AskUserQuestion":
            let questions = input["questions"] as? [[String: Any]] ?? []
            if questions.isEmpty || questions.contains(where: { q in
                guard let options = q["options"], !(options is NSNull) else { return false }
                return !(options is [[String: Any]])
            }) { out.missing = true }
        case "ExitPlanMode":
            break
        default:
            // 其他工具畫成整份 JSON
            guard JSONSerialization.isValidJSONObject(input),
                  let d = try? JSONSerialization.data(withJSONObject: input, options: [.prettyPrinted]) else { return Check(missing: true) }
            if lineCount(String(decoding: d, as: UTF8.self)) > fullViewLines { out.needsFullView = true }
        }
        return out
    }

    private static func lineCount(_ s: String) -> Int { s.utf8.reduce(1) { $1 == 0x0A ? $0 + 1 : $0 } }
}
