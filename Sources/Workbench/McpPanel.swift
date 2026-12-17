import Foundation

/// 單台 MCP 伺服器的狀態摘要（只留顯示與操作需要的欄位；不帶 config，避免裡面的金鑰流到畫面）
struct McpServerInfo: Equatable {
    let name: String
    let status: String
    let error: String?
    let scope: String?

    /// error 最多保留字數
    static let maxErrorLength = 300

    /// 轉成給網頁 wb.mcpPanel(...) 的字典（絕不含 config）
    var webDictionary: [String: Any] {
        var d: [String: Any] = ["name": name, "status": status]
        if let error { d["error"] = error }
        if let scope { d["scope"] = scope }
        return d
    }
}

/// 聊天室 /mcp 系列指令的解析結果
enum McpCommand: Equatable {
    case status
    case reconnect(String)
    case restart
}

/// 對單台 MCP 伺服器重新連線的步驟
enum McpReconnectPlan: Equatable {
    /// scope == "dynamic"（啟動時用 --mcp-config 帶入，toggle 只會重用舊參數）→ 需要重啟這一格的 claude 程序
    case restartRequired
    /// status == "disabled" → 直接送 enable
    case enableOnly
    /// 其他狀態 → 先 disable 再 enable（會重讀 ~/.claude.json 與 .mcp.json）
    case disableThenEnable
}

/// /mcp 面板的純邏輯（指令解析、回應解析、重連步驟決定）與協調流程
enum McpPanel {
    /// 遇見 pending 狀態時最多查詢次數（含第一次，間隔 1 秒）
    static let maxStatusPolls = 8

    /// 解析使用者輸入的 /mcp 指令；非支援格式回 nil（照舊送給 CLI）
    static func parseCommand(_ raw: String) -> McpCommand? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/mcp") else { return nil }
        let rest = trimmed.dropFirst(4)
        if rest.isEmpty { return .status }
        guard rest.first?.isWhitespace == true else { return nil }
        let arg = rest.trimmingCharacters(in: .whitespacesAndNewlines)
        if arg == "restart" { return .restart }
        if arg.hasPrefix("reconnect") {
            let afterReconnect = arg.dropFirst(9)
            guard afterReconnect.first?.isWhitespace == true else { return nil }
            let name = afterReconnect.trimmingCharacters(in: .whitespacesAndNewlines)
            return name.isEmpty ? nil : .reconnect(name)
        }
        return nil
    }

    /// 截斷過長錯誤訊息（最多 300 字）
    static func clipError(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        if trimmed.count <= McpServerInfo.maxErrorLength { return trimmed }
        return String(trimmed.prefix(McpServerInfo.maxErrorLength - 1)) + "…"
    }

    /// 從 control_response 的 response 物件（或內層 payload）解析伺服器清單；不帶出 config。
    static func parseStatusResponse(_ raw: [String: Any]) -> [McpServerInfo]? {
        if raw["subtype"] as? String == "error" { return nil }
        let payload = (raw["response"] as? [String: Any]) ?? raw
        guard let list = payload["mcpServers"] as? [[String: Any]] else { return nil }
        return list.compactMap { item -> McpServerInfo? in
            guard let name = item["name"] as? String, !name.isEmpty,
                  let status = item["status"] as? String, !status.isEmpty else { return nil }
            let error = clipError(item["error"] as? String)
            let rawScope = (item["scope"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let scope = (rawScope?.isEmpty == false) ? rawScope : nil
            return McpServerInfo(name: name, status: status, error: error, scope: scope)
        }
    }

    /// 從 control_response 的 response 物件判斷是否成功
    static func isSuccess(_ raw: [String: Any]?) -> Bool {
        raw?["subtype"] as? String == "success"
    }

    /// 從 control_response 的 response 物件取錯誤訊息（已截斷）
    static func errorMessage(from raw: [String: Any]?) -> String? {
        guard let raw, raw["subtype"] as? String == "error" else { return nil }
        return clipError(raw["error"] as? String)
    }

    /// 決定單台伺服器的重新連線步驟
    static func reconnectPlan(for server: McpServerInfo) -> McpReconnectPlan {
        if server.scope == "dynamic" { return .restartRequired }
        if server.status == "disabled" { return .enableOnly }
        return .disableThenEnable
    }

    /// 組裝傳給網頁 wb.mcpPanel(...) 的 JSON 字串
    static func panelJSON(servers: [McpServerInfo], note: String? = nil) -> String? {
        var payload: [String: Any] = ["servers": servers.map(\.webDictionary)]
        if let note, !note.isEmpty { payload["note"] = note }
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8) else { return nil }
        return json
    }

    /// 查詢 MCP 狀態；若有任何 pending 則隔 1 秒重查，最多 maxStatusPolls 次，再把結果交給 onPanel 或 onError。
    static func fetchStatus(
        sendControl: @escaping ([String: Any], @escaping ([String: Any]?) -> Void) -> Void,
        isCancelled: @escaping () -> Bool,
        note: String? = nil,
        attempt: Int = 1,
        onPanel: @escaping ([McpServerInfo], String?) -> Void,
        onError: @escaping (String) -> Void
    ) {
        sendControl(["subtype": "mcp_status"]) { response in
            guard !isCancelled() else { return }
            guard let response else {
                onError(L("取得 MCP 狀態失敗或逾時，請稍後再試。"))
                return
            }
            if let err = errorMessage(from: response) {
                onError(L("取得 MCP 狀態失敗：\(err)"))
                return
            }
            guard let servers = parseStatusResponse(response) else {
                onError(L("取得 MCP 狀態失敗或逾時，請稍後再試。"))
                return
            }
            if servers.contains(where: { $0.status == "pending" }), attempt < maxStatusPolls {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    guard !isCancelled() else { return }
                    fetchStatus(
                        sendControl: sendControl,
                        isCancelled: isCancelled,
                        note: note,
                        attempt: attempt + 1,
                        onPanel: onPanel,
                        onError: onError
                    )
                }
                return
            }
            onPanel(servers, note)
        }
    }

    /// 重新連線指定名稱的 MCP 伺服器：先查狀態找目標，依 reconnectPlan 決定 toggle 步驟，結束後重列清單。
    static func reconnect(
        name: String,
        sendControl: @escaping ([String: Any], @escaping ([String: Any]?) -> Void) -> Void,
        isCancelled: @escaping () -> Bool,
        onPanel: @escaping ([McpServerInfo], String?) -> Void,
        onNotice: @escaping (String) -> Void
    ) {
        sendControl(["subtype": "mcp_status"]) { response in
            guard !isCancelled() else { return }
            guard let response else {
                onNotice(L("取得 MCP 狀態失敗或逾時，請稍後再試。"))
                return
            }
            if let err = errorMessage(from: response) {
                onNotice(L("取得 MCP 狀態失敗：\(err)"))
                return
            }
            guard let servers = parseStatusResponse(response) else {
                onNotice(L("取得 MCP 狀態失敗或逾時，請稍後再試。"))
                return
            }
            guard let target = servers.first(where: { $0.name == name }) else {
                onNotice(L("找不到 MCP 伺服器「\(name)」。"))
                return
            }
            let finish: (String?) -> Void = { failureNote in
                guard !isCancelled() else { return }
                fetchStatus(
                    sendControl: sendControl,
                    isCancelled: isCancelled,
                    note: failureNote,
                    onPanel: onPanel,
                    onError: onNotice
                )
            }
            let failureText: ([String: Any]?) -> String = { resp in
                if let err = errorMessage(from: resp) {
                    return L("重新連線「\(name)」失敗：\(err)")
                }
                return L("重新連線「\(name)」失敗或逾時。")
            }
            switch reconnectPlan(for: target) {
            case .restartRequired:
                onNotice(L("這台是啟動時帶的參數，要重啟這一格才會讀新設定（/mcp restart）"))
            case .enableOnly:
                sendControl(["subtype": "mcp_toggle", "serverName": name, "enabled": true]) { resp in
                    guard !isCancelled() else { return }
                    finish(isSuccess(resp) ? nil : failureText(resp))
                }
            case .disableThenEnable:
                sendControl(["subtype": "mcp_toggle", "serverName": name, "enabled": false]) { disableResp in
                    // 關了就一定要打開：這裡不看 isCancelled（停用狀態會寫進設定檔），逾時也照樣補送打開
                    sendControl(["subtype": "mcp_toggle", "serverName": name, "enabled": true]) { enableResp in
                        let ok = isSuccess(disableResp) && isSuccess(enableResp)
                        finish(ok ? nil : failureText(isSuccess(enableResp) ? disableResp : enableResp))
                    }
                }
            }
        }
    }
}
