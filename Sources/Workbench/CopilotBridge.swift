import Darwin
import Foundation

// GitHub Copilot 經 Copilot CLI（GitHub 官方的命令列工具 copilot，用 GitHub 帳號登入）：
// 開一個 `copilot --acp`（Agent Client Protocol：stdin／stdout 一行一個 JSON-RPC 訊息），這裡把它的事件翻成 Claude Code 的格式，畫面照舊。
// 協定：initialize → session/new（或 session/load 接回）→ 每則訊息一個 session/prompt，回覆帶 stopReason 就是這一輪結束；
// 中間 session/update 送文字、思考、工具（tool_call／tool_call_update），要權限時反過來發 session/request_permission。
// 跟 Codex 不一樣的地方：沒有插話（⌃ Enter 改成停下這一輪、馬上送這則）；模型只能開的時候指定（免費方案只有 Auto），
// 強度是 Auto 的偏好（--auto-tier），換了要重開；接回時會先把舊對話重播一遍，那段丟掉，畫面讀自己記的紀錄。

final class CopilotBridge {
    /// 選單上的模型（Copilot Free 只有 Auto：每次由 Copilot 自己挑 GPT／Claude／Gemini）
    static let models: [(id: String, name: String)] = [
        ("auto", "Copilot Auto"),
    ]
    /// 思考強度 → Auto 的偏好：高＝聰明（intelligence），低和中＝平衡（balance）。
    /// 省（efficiency）在 Copilot CLI 1.0.129 拿掉了，還送它 copilot 會直接結束、整個聊天室開不起來
    static let levels = ["low", "medium", "high"]
    static let defaultLevel = "medium"
    static func tier(_ effort: String?) -> String {
        effort == "high" ? "intelligence" : "balance"
    }
    static func name(_ model: String) -> String { models.first { $0.id == model }?.name ?? model }

    /// 有沒有裝 copilot（Homebrew 或使用者 PATH）
    static var installed: Bool {
        if CommandLine.arguments.contains("--state-dir") { return testExecutable != nil }
        let paths = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        return (paths + ["/opt/homebrew/bin", "/usr/local/bin"]).contains { FileManager.default.isExecutableFile(atPath: ($0 as NSString).appendingPathComponent("copilot")) }
    }

    /// 測試實例只執行明確提供的假 Copilot；不借用使用者登入中的 CLI。
    static var testExecutable: String? {
        let args = CommandLine.arguments
        guard args.contains("--state-dir"), let i = args.firstIndex(of: "--copilot-bin"), i + 1 < args.count,
              !args[i + 1].isEmpty, FileManager.default.isExecutableFile(atPath: args[i + 1]) else { return nil }
        return args[i + 1]
    }

    static var executable: String { CommandLine.arguments.contains("--state-dir") ? (testExecutable ?? "/__codenv_test_copilot_unavailable__") : "copilot" }

    /// 開程序的參數
    static func arguments(model: String, effort: String?) -> [String] {
        var a = ["--acp", "--disable-client-telemetry", "--model", model]
        if model == "auto" { a += ["--auto-tier", tier(effort)] }
        return a
    }

    /// 工作台的對話編號 → Copilot 的 sessionId（第一次開的時候它給）
    static func sessionID(for id: UUID) -> String? {
        (appDefaults.dictionary(forKey: "copilotSessions") as? [String: String])?[id.uuidString]
    }
    static func setSessionID(_ s: String, for id: UUID) {
        var all = appDefaults.dictionary(forKey: "copilotSessions") as? [String: String] ?? [:]
        all[id.uuidString] = s
        appDefaults.set(all, forKey: "copilotSessions")
    }

    static func backupSessionID(_ s: String, for id: UUID) {
        var all = appDefaults.dictionary(forKey: "copilotSessionBackups") as? [String: [String]] ?? [:]
        if all[id.uuidString]?.last != s { all[id.uuidString, default: []].append(s) }
        appDefaults.set(all, forKey: "copilotSessionBackups")
    }
    /// 「那段對話不存在」：錯誤要點名這個編號、而且缺的就是 session 本身。整句比對，不是找字：
    /// CLI 的 `Cannot resume session 'X': session not found`、`Session not found: X`、`Session not found for sessionId: X`，
    /// 或 ACP 的 resource not found（-32002）而資源正好是 X。
    /// 它底下的檔案（sessions/X/files/…）、別的 session、沒點名的、讀取失敗（was found but could not be loaded）都不算；分不清就當成還在，不蓋舊編號。
    static func isSessionMissing(_ error: [String: Any], sessionID: String) -> Bool {
        guard !sessionID.isEmpty else { return false }
        let id = NSRegularExpression.escapedPattern(for: sessionID)
        let data = error["data"] as? [String: Any]
        let texts = [error["message"], error["data"], data?["details"], data?["message"]].compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
        let whole = "^(?:Cannot resume session '\(id)': session not found|session not found(?: for sessionId)?: '?\(id)'?)\\.?$"
        if texts.contains(where: { $0.range(of: whole, options: [.regularExpression, .caseInsensitive]) != nil }) { return true }
        guard (error["code"] as? NSNumber)?.intValue == -32002 else { return false }
        if let uri = data?["uri"] as? String { return uri == sessionID }
        return texts.contains { $0.range(of: "^Resource not found: '?\(id)'?$", options: [.regularExpression, .caseInsensitive]) != nil }
    }

    /// 自己記的 Claude 格式紀錄（給 loadHistory 讀）；測試 App 寫到暫存資料夾
    static func transcript(for id: UUID) -> URL {
        let base = appDefaults === UserDefaults.standard
            ? Edition.support("copilot")
            : URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("codenv-test-copilot")
        return base.appendingPathComponent(id.uuidString.lowercased() + ".jsonl")
    }

    static let agentMode = "https://agentclientprotocol.com/protocol/session-modes#agent"
    static let planMode = "https://agentclientprotocol.com/protocol/session-modes#plan"

    let session: UUID
    let directory: String
    let transcriptURL: URL
    let model: String
    var mode: String? { didSet { if mode != oldValue { applyMode() } } }
    // 測試可注入暫存 session 儲存；正式呼叫維持 appDefaults。
    private let loadSessionID: () -> String?
    private let saveSessionID: (String) -> Void
    private let backupSessionID: (String) -> Void
    /// 寫一行 JSON-RPC 給 copilot（ChatSession 給的，不經過翻譯）
    var send: (([String: Any]) -> Void)?
    /// 交給畫面的事件（Claude 格式）
    var emit: (([String: Any]) -> Void)?

    private var nextID = 0
    private var calls: [Int: String] = [:]             // 還沒回的請求：id → 方法
    private var sessionID: String?
    private var loading = false                         // session/load 重播中：這段的 session/update 不要
    private var busy = false                            // 有一個 session/prompt 還沒回
    /// 只撤回還在排隊的訊息。出列後由引擎接手。
    func removeQueuedMessage(id: String) -> Bool {
        let id = id.lowercased()
        guard let index = queue.firstIndex(where: { $0.uuid == id }) else { return false }
        queue.remove(at: index)
        return true
    }

    /// 設定重開時把還沒開始的訊息整批交出去（照順序，由 ChatSession 送進新程序）
    func takeQueuedMessages() -> [[String: Any]] {
        let taken = queue.map { ["type": "user", "uuid": $0.uuid, "message": $0.msg] as [String: Any] }
        queue.removeAll()
        return taken
    }

    #if DEBUG
    private var sendForTest: ((String) -> Void)?
    var queuedMessageIDsForTest: [String] { queue.map(\.uuid) }

    func beginBusyTurnForTest(_ send: @escaping (String) -> Void) {
        sessionID = "test"
        busy = true
        sendForTest = send
    }

    func finishBusyTurnForTest() {
        busy = false
        next()
    }
    #endif

    private var queue: [(uuid: String, prompt: [[String: Any]], msg: [String: Any])] = []
    private var approvals: [String: (id: Any, options: [[String: Any]])] = [:]   // 畫面上的 request_id → copilot 請求的 id、選項
    private var open: (id: String, kind: String, text: String)?                  // 正在串流的文字或思考
    private var tools: [String: (name: String, input: [String: Any])] = [:]     // toolCallId → 畫面上的工具
    private var toolOutput: [String: String] = [:]
    private var toolDone: Set<String> = []
    private var started = Date()
    private var loadRetried = false
    private var startedFresh = false
    private var startupFailure: String?
    private var closed = false
    var onStartupFailure: (() -> Void)?

    init(
        session: UUID,
        directory: String,
        model: String,
        transcriptURL: URL? = nil,
        loadSessionID: (() -> String?)? = nil,
        saveSessionID: ((String) -> Void)? = nil,
        backupSessionID: ((String) -> Void)? = nil
    ) {
        self.session = session
        self.directory = directory
        self.model = model
        self.transcriptURL = transcriptURL ?? Self.transcript(for: session)
        self.loadSessionID = loadSessionID ?? { Self.sessionID(for: session) }
        self.saveSessionID = saveSessionID ?? { Self.setSessionID($0, for: session) }
        self.backupSessionID = backupSessionID ?? { Self.backupSessionID($0, for: session) }
    }

    // MARK: 送進去

    /// 程序開起來後：握手，接回（或新開）對話
    func start() {
        call("initialize", ["protocolVersion": 1, "clientCapabilities": ["fs": ["readTextFile": false, "writeTextFile": false], "terminal": false]])
    }

    /// 工作台要寫給 claude 的東西 → 翻成 copilot 的（使用者訊息、權限回覆）
    func outgoing(_ obj: [String: Any]) {
        switch obj["type"] as? String {
        case "user":
            guard let msg = obj["message"] as? [String: Any] else { return }
            if let s = msg["content"] as? String, s == "/effort" || s.hasPrefix("/effort ") { return }   // /effort 之類是給 Claude 的
            let uuid = (obj["uuid"] as? String)?.lowercased() ?? UUID().uuidString.lowercased()
            if let startupFailure {
                reportFailedMessage((uuid, Self.prompt(msg), msg), reason: startupFailure)
                return
            }
            queue.append((uuid, Self.prompt(msg), msg))   // 真的送出（next）時才寫紀錄：排隊時就記會排在上一輪回答前面
            next()
        case "control_response":
            guard let r = obj["response"] as? [String: Any], let rid = r["request_id"] as? String,
                  let a = approvals.removeValue(forKey: rid) else { return }
            let ans = r["response"] as? [String: Any] ?? [:]
            let allow = ans["behavior"] as? String == "allow"
            let kind = allow ? (ans["updatedPermissions"] != nil ? "allow_always" : "allow_once") : "reject_once"
            answer(a.id, a.options, kind)
        default:
            break   // initialize 等控制指令：copilot 沒有對應的
        }
    }

    /// 停止這一輪（Esc）：還在等的權限一併回「取消」
    func interrupt() {
        if sessionID == nil || loading {
            let cancelled = queue
            queue.removeAll()
            if cancelled.isEmpty {
                emit?(["type": "result", "subtype": "stopped", "stopped": true, "is_error": false,
                       "result": L("已停止"), "duration_ms": 0])
            } else {
                for item in cancelled { reportCancelledMessage(item) }
            }
            return
        }
        guard let s = sessionID, busy else { return }
        for (_, a) in approvals { send?(["jsonrpc": "2.0", "id": a.id, "result": ["outcome": ["outcome": "cancelled"]]]) }
        approvals.removeAll()
        send?(["jsonrpc": "2.0", "method": "session/cancel", "params": ["sessionId": s]])
    }

    /// 程序被關掉（設定重開、換引擎）：這輪的 result 可能正是關掉的原因，回到 reply 之後不能再取件、記錄或回送
    func close() {
        closed = true
        send = nil
        emit = nil
    }

    /// ⌃ Enter：ACP 沒有插話，改成這則排到最前面、停下正在做的這一輪，停好馬上送
    func steer(_ uuid: String) {
        guard let i = queue.firstIndex(where: { $0.uuid == uuid.lowercased() }) else { return }
        queue.insert(queue.remove(at: i), at: 0)
        // 還在開（沒有 session、或重播中）：沒有可停的一輪，排到最前面就好；呼叫 interrupt 會把這則一起取消
        guard sessionID != nil, !loading else { return }
        interrupt()
    }

    /// 閒著、有排隊的就送下一則
    private func next() {
        guard !closed, let s = sessionID, !busy, !loading, !queue.isEmpty else { return }
        let q = queue.removeFirst()
        #if DEBUG
        if let sendForTest { sendForTest(q.uuid); return }
        #endif
        record(["type": "user", "uuid": q.uuid, "message": q.msg])
        busy = true
        started = Date()
        emit?(["type": "user", "isReplay": true, "uuid": q.uuid, "message": ["role": "user", "content": []]])
        call("session/prompt", ["sessionId": s, "prompt": q.prompt])
    }

    /// 權限模式：規劃＝Copilot 的 Plan；其他用 Agent，要不要問由這裡決定（見 request）
    private func applyMode() {
        guard let s = sessionID else { return }
        call("session/set_mode", ["sessionId": s, "modeId": mode == "plan" ? Self.planMode : Self.agentMode])
    }

    private func call(_ method: String, _ params: [String: Any]) {
        nextID += 1
        calls[nextID] = method
        send?(["jsonrpc": "2.0", "id": nextID, "method": method, "params": params])
    }

    private func answer(_ id: Any, _ options: [[String: Any]], _ kind: String) {
        // 允許只認一模一樣的選項：沒有「允許一次」時不能換成「永遠允許」。拒絕哪一種都可以
        guard let opt = Self.optionID(options, kind) ?? (kind.hasPrefix("reject") ? Self.optionID(options, "reject") : nil) else {
            send?(["jsonrpc": "2.0", "id": id, "result": ["outcome": ["outcome": "cancelled"]]])
            return
        }
        send?(["jsonrpc": "2.0", "id": id, "result": ["outcome": ["outcome": "selected", "optionId": opt]]])
    }

    /// kind 給 "reject" 時，任何一種拒絕都算
    private static func optionID(_ options: [[String: Any]], _ kind: String) -> String? {
        options.lazy.filter { let k = $0["kind"] as? String; return k == kind || (kind == "reject" && k?.hasPrefix("reject") == true) }
            .compactMap { $0["optionId"] as? String }.first
    }

    /// Claude 格式的訊息內容 → ACP 的 prompt（文字、圖片）
    private static func prompt(_ msg: [String: Any]) -> [[String: Any]] {
        if let s = msg["content"] as? String { return [["type": "text", "text": s]] }
        var out: [[String: Any]] = []
        for b in msg["content"] as? [[String: Any]] ?? [] {
            if b["type"] as? String == "text", let t = b["text"] as? String { out.append(["type": "text", "text": t]) }
            if b["type"] as? String == "image", let src = b["source"] as? [String: Any], let d = src["data"] as? String {
                out.append(["type": "image", "mimeType": src["media_type"] as? String ?? "image/png", "data": d])
            }
        }
        return out
    }

    // MARK: 讀出來

    func incoming(_ o: [String: Any]) {
        // 回覆（有 id、沒有 method）；copilot 反過來問的請求也有 id，編號跟我們的會撞，要看有沒有 method
        if o["method"] == nil, let id = (o["id"] as? NSNumber)?.intValue, let m = calls.removeValue(forKey: id) {
            reply(m, o["result"] as? [String: Any], o["error"] as? [String: Any])
            return
        }
        guard let method = o["method"] as? String else { return }
        let p = o["params"] as? [String: Any] ?? [:]
        if let id = o["id"] { request(method, id, p); return }
        if method == "session/update", !loading, let u = p["update"] as? [String: Any] { update(u) }
    }

    private func reply(_ method: String, _ r: [String: Any]?, _ err: [String: Any]?) {
        switch method {
        case "initialize":
            if let err {
                failStartup(L("Copilot 開不起來：") + Self.errorMessage(err))
                return
            }
            if let s = loadSessionID() {
                loading = true
                call("session/load", ["sessionId": s, "cwd": directory, "mcpServers": []])
            } else {
                call("session/new", ["cwd": directory, "mcpServers": []])
            }
        case "session/new", "session/load":
            loading = false
            if let err {
                guard method == "session/load", let old = loadSessionID() else {
                    failStartup(L("Copilot 開不了對話：") + Self.errorMessage(err))
                    return
                }
                let message = Self.errorMessage(err)
                if Self.isSessionMissing(err, sessionID: old) {
                    // 那段真的不在了（紀錄被刪）：舊編號先備份再開新的，並說清楚模型沒有前文
                    backupSessionID(old)
                    EventLog.log("Copilot 接回", "\(session.uuidString)：舊 session=\(old) 不存在，開新的")
                    startedFresh = true
                    call("session/new", ["cwd": directory, "mcpServers": []])
                } else if CodexBridge.isTemporaryResumeError(message), !loadRetried {
                    loadRetried = true
                    loading = true
                    call("session/load", ["sessionId": old, "cwd": directory, "mcpServers": []])
                } else {
                    // 網路、登入等問題：不開新的、不動舊編號，下次送出再接一次
                    failStartup(L("Copilot 接不回舊對話，原本的對話編號沒有動，排除問題後再送一次：") + message)
                }
                return
            }
            // session/load 的回覆本來就不帶編號，用剛才載入的那個；開新的沒帶編號就是失敗，不能退回舊編號當成新的
            let s = (r?["sessionId"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                ?? (method == "session/load" ? loadSessionID().flatMap { $0.isEmpty ? nil : $0 } : nil)
            guard let s else {
                failStartup(L("Copilot 開不了對話：") + L("回覆缺少 sessionId"))
                return
            }
            sessionID = s
            saveSessionID(s)
            if startedFresh {
                startedFresh = false
                emit?(["type": "system", "subtype": "api_retry",
                       "message": L("Copilot 找不到這段舊對話，已開新的：它不記得前面的內容。舊編號已備份。")])
            }
            if mode == "plan" { applyMode() }
            emit?(["type": "system", "subtype": "init", "model": "copilot-" + model, "cwd": directory, "session_id": session.uuidString.lowercased()])
            next()
        case "session/prompt":
            closeOpen()
            busy = false
            let reason = r?["stopReason"] as? String
            if let err {
                fail(L("Copilot：") + (err["message"] as? String ?? L("送不出去")))
            } else if reason == "cancelled" {
                emit?(["type": "user", "message": ["role": "user", "content": "[Request interrupted by user]"]])
                emit?(["type": "result", "subtype": "error_during_execution", "is_error": true, "duration_ms": ms()])
            } else {
                var out: [String: Any] = ["type": "result", "subtype": "success", "is_error": false, "duration_ms": ms()]
                if reason == "refusal" { out["subtype"] = "error_during_execution"; out["is_error"] = true; out["result"] = L("Copilot 拒絕回答") }
                if reason == "max_tokens" || reason == "max_turn_requests" { out["result"] = L("Copilot 到了長度上限，停在這裡") }
                emit?(out)
            }
            tools.removeAll(); toolOutput.removeAll(); toolDone.removeAll()
            next()
        default:
            if let err, method != "session/set_mode" { emit?(["type": "system", "subtype": "api_retry", "attempt": 0, "error": err["message"] ?? ""]) }
        }
    }

    private func ms() -> Int { Int(Date().timeIntervalSince(started) * 1000) }

    private static func errorMessage(_ error: [String: Any]) -> String {
        guard let message = error["message"] as? String,
              !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return L("發生錯誤") }
        return message
    }

    /// 這一輪還沒開始就失敗：畫面上收尾
    private func fail(_ msg: String) {
        emit?(["type": "result", "subtype": "error_during_execution", "is_error": true, "result": msg, "duration_ms": 0])
    }

    private func failStartup(_ message: String) {
        startupFailure = message
        calls.removeAll()
        sessionID = nil
        loading = false
        busy = false
        let queued = queue
        queue.removeAll()
        if queued.isEmpty {
            let result: [String: Any] = [
                "type": "result", "subtype": "error_during_execution", "is_error": true,
                "result": message, "duration_ms": 0,
            ]
            record(result)
            emit?(result)
        } else {
            for item in queued { reportFailedMessage(item, reason: message) }
        }
        onStartupFailure?()
    }

    private func reportFailedMessage(
        _ item: (uuid: String, prompt: [[String: Any]], msg: [String: Any]),
        reason: String
    ) {
        record(["type": "user", "uuid": item.uuid, "message": item.msg])
        emit?(["type": "user", "isReplay": true, "uuid": item.uuid, "message": ["role": "user", "content": []]])
        let result: [String: Any] = [
            "type": "result", "subtype": "error_during_execution", "is_error": true,
            "result": reason, "duration_ms": 0,
        ]
        record(result)
        emit?(result)
    }

    private func reportCancelledMessage(
        _ item: (uuid: String, prompt: [[String: Any]], msg: [String: Any])
    ) {
        record(["type": "user", "uuid": item.uuid, CodexBridge.cancelledKey: true, "message": item.msg])
        emit?(["type": "user", "isReplay": true, "uuid": item.uuid, "message": ["role": "user", "content": []]])
        let result: [String: Any] = [
            "type": "result", CodexBridge.cancelledKey: true, "subtype": "stopped", "stopped": true, "is_error": false,
            "result": L("已停止"), "duration_ms": 0,
        ]
        record(result)
        emit?(result)
    }

    private func request(_ method: String, _ id: Any, _ p: [String: Any]) {
        guard method == "session/request_permission" else {
            // 還沒支援的：回「不支援」，不然 copilot 會一直等
            send?(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "codenv 不支援 \(method)"]])
            return
        }
        let tc = p["toolCall"] as? [String: Any] ?? [:]
        let options = p["options"] as? [[String: Any]] ?? []
        let kind = tc["kind"] as? String ?? ""
        let callID = tc["toolCallId"] as? String ?? UUID().uuidString
        // 請求裡的參數比 tool_call 那時候完整（寫檔有差異），畫面與紀錄用新的；自動放行也要先記，不然工具卡只剩殘缺參數
        let (name, input) = tool(tc, fallback: tools[callID], approving: true)
        let canAllow = Self.optionID(options, "allow_once") != nil      // 對方沒給「允許一次」：不自動放行，卡片只能拒絕
        tools[callID] = (name, input)
        // 不用問的模式：全部允許、自動；接受修改＝讀檔、改檔直接允許，跑指令還是問
        if canAllow, mode == "bypassPermissions" || mode == "auto" {
            answer(id, options, "allow_once")
            return
        }
        // 真正開檔的是 Copilot CLI，ACP 的回覆只能選選項、不能帶「就是這個檔」（1.0.129 查過，也沒有對應的啟動參數）。
        // 能做的是送出前最後一刻重新解析一次：路徑或那一層資料夾的身分跟剛才不同，就改成跳卡。
        // 殘餘風險：送出回覆到 CLI 開檔之間還有極短的空隙。
        if canAllow, mode == "acceptEdits", ["read", "edit", "search"].contains(kind), let first = workspaceTargets(tc, kind: kind) {
            beforeAutoAllowForTest?()
            if workspaceTargets(tc, kind: kind) == first {
                answer(id, options, "allow_once")
                return
            }
            EventLog.log("Copilot", "自動允許前路徑已變更，改成詢問")
        }
        let rid = "copilot-\(UUID().uuidString.prefix(8))"
        approvals[rid] = (id, options)
        var request: [String: Any] = ["subtype": "can_use_tool", "tool_name": name, "input": input, "tool_use_id": callID]
        if !canAllow {
            request["codenv_no_allow"] = true
            request["codenv_note"] = L("Copilot 沒有提供「允許一次」的選項，這次只能拒絕")
        }
        emit?(["type": "control_request", "request_id": rid, "request": request])
    }

    private func update(_ u: [String: Any]) {
        switch u["sessionUpdate"] as? String {
        case "agent_message_chunk":
            chunk("text", (u["content"] as? [String: Any])?["text"] as? String)
        case "agent_thought_chunk":
            chunk("thinking", (u["content"] as? [String: Any])?["text"] as? String)
        case "tool_call":
            closeOpen()
            guard let id = u["toolCallId"] as? String else { return }
            let (name, input) = tool(u, fallback: nil)
            tools[id] = (name, input)
            emit?(toolUse(id, name, input))
        case "tool_call_update":
            guard let id = u["toolCallId"] as? String, !toolDone.contains(id) else { return }
            // 每次送來的 content 是整份（蓋掉前一次的，不是接在後面）；寫檔的差異在 content 的 diff 裡
            let texts = (u["content"] as? [[String: Any]] ?? []).compactMap { c in c["type"] as? String == "content" ? (c["content"] as? [String: Any])?["text"] as? String : nil }
            if !texts.isEmpty { toolOutput[id] = texts.joined() }
            for c in u["content"] as? [[String: Any]] ?? [] {
                if c["type"] as? String == "diff", let path = c["path"] as? String {
                    let old = c["oldText"] as? String ?? "", new = c["newText"] as? String ?? ""
                    tools[id] = old.isEmpty ? ("Write", ["file_path": path, "content": new]) : ("Edit", ["file_path": path, "old_string": old, "new_string": new])
                }
            }
            let status = u["status"] as? String
            guard status == "completed" || status == "failed" else { return }
            toolDone.insert(id)
            let (name, input) = tools[id] ?? ("tool", [:])
            let use = toolUse(id, name, input)
            emit?(use); record(use)
            let raw = u["rawOutput"] as? [String: Any]
            var content = toolOutput[id] ?? ""
            if content.isEmpty { content = raw?["content"] as? String ?? raw?["message"] as? String ?? "" }
            if raw?["code"] as? String == "rejected" { content = "使用者拒絕" }
            // 指令結果最後一行是 Copilot 自己的標記（<shellId: 0 completed with exit code 0>），畫面不需要
            if let r = content.range(of: "\n<shellId:", options: .backwards) { content = String(content[..<r.lowerBound]) }
            content = content.trimmingCharacters(in: .newlines)
            if content.isEmpty { content = status == "failed" ? "失敗" : "完成" }
            let res: [String: Any] = ["type": "user", "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": id, "content": content,
                                                                                              "is_error": status == "failed"]]]]
            emit?(res); record(res)
        default:
            break   // 用量、標題、指令清單、模式變化：畫面用不到
        }
    }

    /// 串流的文字／思考：同一種連續的算一則；換種類或來了工具就收尾
    private func chunk(_ kind: String, _ t: String?) {
        guard let t, !t.isEmpty else { return }
        if open?.kind != kind {
            closeOpen()
            let id = "copilot-" + UUID().uuidString.prefix(8).lowercased()
            open = (id, kind, "")
            emit?(stream(["type": "message_start", "message": ["id": id, "role": "assistant"]], id))
            emit?(stream(["type": "content_block_start", "index": 0, "content_block": kind == "text" ? ["type": "text", "text": ""] : ["type": "thinking", "thinking": ""]], id))
        }
        open?.text += t
        guard let id = open?.id else { return }
        emit?(stream(["type": "content_block_delta", "index": 0, "delta": kind == "text" ? ["type": "text_delta", "text": t] : ["type": "thinking_delta", "thinking": t]], id))
    }

    private func closeOpen() {
        guard let o = open else { return }
        open = nil
        // 整則要在 content_block_stop 之前送：畫面收到 stop 就把那塊標成完成，之後來的整則會當成新的一塊（思考會畫兩次）
        if !o.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let block: [String: Any] = o.kind == "text" ? ["type": "text", "text": o.text] : ["type": "thinking", "thinking": o.text]
            let a: [String: Any] = ["type": "assistant", "message": ["id": o.id, "role": "assistant", "content": [block]]]
            emit?(a); record(a)
        }
        emit?(stream(["type": "content_block_stop", "index": 0], o.id))
        emit?(stream(["type": "message_stop"], o.id))
    }

    /// ACP 的工具（kind＋rawInput）→ Claude 的工具名稱和參數（畫面才畫得出指令、檔名、差異）
    /// approving：要給人核准的。對方沒給實際的指令、檔案、網址時不拿標題代替，少了欄位的卡片不能允許（ApprovalContent）
    private func tool(_ tc: [String: Any], fallback: (name: String, input: [String: Any])?, approving: Bool = false) -> (String, [String: Any]) {
        let title = tc["title"] as? String
        let standIn = approving ? nil : title ?? ""
        let kind = tc["kind"] as? String ?? ""
        let raw = tc["rawInput"]
        let args = raw as? [String: Any] ?? [:]
        let path = args["path"] as? String ?? args["fileName"] as? String ?? ((tc["locations"] as? [[String: Any]])?.first?["path"] as? String)
        switch kind {
        case "execute":
            var input: [String: Any] = [:]
            input["command"] = args["command"] as? String ?? standIn
            if let d = args["description"] as? String ?? (input["command"] == nil ? title : nil) { input["description"] = d }
            return ("Bash", input)
        case "read":
            return ("Read", (path ?? standIn).map { ["file_path": $0] } ?? [:])
        case "edit":
            if let diff = args["diff"] as? String, let path, Self.hasContent(diff) {
                let (old, new) = CodexBridge.sides(Self.body(diff))
                return old.isEmpty ? ("Write", ["file_path": path, "content": new]) : ("Edit", ["file_path": path, "old_string": old, "new_string": new])
            }

            if let patch = raw as? String { return Self.patchTool(patch) }
            return fallback ?? ("Edit", ["file_path": path ?? ""])      // 沒附差異：只有檔名，卡片會寫明、不能允許
        case "search":
            return ("Grep", ["pattern": args["pattern"] as? String ?? args["query"] as? String ?? (tc["title"] as? String ?? "")])
        case "fetch":
            return ("WebFetch", (args["url"] as? String ?? standIn).map { ["url": $0] } ?? [:])
        default:
            return fallback ?? (tc["title"] as? String ?? "tool", args)
        }
    }

    /// 檢查過的一個目標：實際路徑＋最近的已存在上層是哪一個（換掉同名資料夾或連結，路徑一樣身分也會不同）
    private struct Target: Equatable {
        let path: String
        let device: dev_t
        let inode: ino_t
    }
    /// 測試用：在兩次檢查之間換掉連結
    var beforeAutoAllowForTest: (() -> Void)?

    /// 「接受修改」能不能不問就放行：每個路徑都要在工作資料夾裡（照系統實際開檔的順序解開連結，跟本機模型同一套；
    /// 目標還不存在時，看最近的已存在上層），改檔另外排除 .claude 與 .git。
    /// nil＝要問；否則是檢查過的目標清單。
    private func workspaceTargets(_ toolCall: [String: Any], kind: String) -> [Target]? {
        guard let paths = CopilotRequestPaths.scan(toolCall, kind: kind, directory: directory) else { return nil }      // 有認不得的地方：要問
        if paths.isEmpty { return kind == "search" ? [] : nil }
        var targets: [Target] = []
        for path in paths {
            var expanded = (path as NSString).expandingTildeInPath
            if expanded.lowercased().hasPrefix("file:") {
                guard let url = URL(string: expanded), url.isFileURL, url.path.hasPrefix("/") else { return nil }
                expanded = url.path
            }
            if !expanded.hasPrefix("/") { expanded = (directory as NSString).appendingPathComponent(expanded) }
            let resolved = LocalBridge.kernelResolvedPath(expanded)
            guard LocalBridge.isInsideResolved(resolved, root: directory) else { return nil }
            if kind == "edit", LocalToolGate.isProtectedFromAutoWrite(LocalToolGate.lexicalStandardizedPath(expanded))
                || LocalToolGate.isProtectedFromAutoWrite(resolved) { return nil }
            var existing = resolved
            var info = stat()
            while Darwin.lstat(existing, &info) != 0 {
                guard existing != "/" else { return nil }
                existing = (existing as NSString).deletingLastPathComponent
            }
            targets.append(Target(path: resolved, device: info.st_dev, inode: info.st_ino))
        }
        return targets.sorted { $0.path < $1.path }      // 參數是字典，走訪順序每次可能不同
    }

    /// 這份差異真的有內容嗎：有任何一行 +／-／內文，或寫明是新的空檔案。只有檔頭（或空字串）＝對方沒給
    private static func hasContent(_ diff: String) -> Bool {
        if diff.contains("new file mode") { return true }
        return body(diff).textLines(omittingEmpty: true).contains { !$0.hasPrefix("--- ") && !$0.hasPrefix("+++ ") && !$0.hasPrefix("@@") }
    }

    /// git diff 去掉檔頭（diff --git、index、---、+++），留下 @@ 之後的
    private static func body(_ diff: String) -> String {
        diff.textLinesKeepingCR()
            .filter { !$0.hasPrefix("diff --git") && !$0.hasPrefix("index ") && !$0.hasPrefix("new file") && !$0.hasPrefix("deleted file") }
            .joined(separator: "\n")
    }

    /// apply_patch 的內容（*** Add File: …／*** Update File: …）→ 單一新檔用寫檔卡，其他逐檔列出動作與內容
    private static func patchTool(_ patch: String) -> (String, [String: Any]) {
        var changes: [(path: String, kind: String, moveTo: String?, lines: [Substring])] = []
        for l in patch.textLines() {
            if let (pre, kind) = [("*** Add File: ", "add"), ("*** Update File: ", "update"), ("*** Delete File: ", "delete")].first(where: { l.hasPrefix($0.0) }) {
                changes.append((String(l.dropFirst(pre.count)), kind, nil, []))
            } else if l.hasPrefix("*** Move to: "), !changes.isEmpty {
                changes[changes.count - 1].moveTo = String(l.dropFirst("*** Move to: ".count))
            } else if l.hasPrefix("*** Begin Patch") || l.hasPrefix("*** End ") {
                continue
            } else if let last = changes.last {
                if last.kind == "add", !l.hasPrefix("+") { continue }
                changes[changes.count - 1].lines.append(last.kind == "add" ? l.dropFirst() : l)
            }
        }
        if changes.count == 1, let c = changes.first, c.kind == "add" { return ("Write", ["file_path": c.path, "content": c.lines.joined(separator: "\n")]) }
        if changes.isEmpty { return ("ApplyPatch", ["patch": patch]) }
        return ("ApplyPatch", ["changes": changes.map { c -> [String: Any] in
            var out: [String: Any] = ["path": c.path, "kind": c.kind, "diff": c.lines.joined(separator: "\n").trimmingCharacters(in: .newlines)]
            if let to = c.moveTo { out["move_to"] = to }
            return out
        }])
    }

    private func toolUse(_ id: String, _ name: String, _ input: [String: Any]) -> [String: Any] {
        ["type": "assistant", "message": ["id": "copilot-tool-" + id, "role": "assistant", "content": [["type": "tool_use", "id": id, "name": name, "input": input]]]]
    }

    private func stream(_ event: [String: Any], _ msgID: String) -> [String: Any] {
        ["type": "stream_event", "event": event, "api_message_id": msgID]
    }

    /// 記一筆進自己的紀錄檔（只記訊息；太長的工具結果截掉，重開才不會慢）
    private func record(_ obj: [String: Any]) {
        guard !closed else { return }
        var obj = obj
        obj["timestamp"] = obj["timestamp"] ?? Transcripts.stamp()   // 跟 Claude 紀錄同欄位：md 和交接看得到時間
        if var msg = obj["message"] as? [String: Any], var blocks = msg["content"] as? [[String: Any]] {
            for i in blocks.indices {
                if blocks[i]["type"] as? String == "tool_result", let c = blocks[i]["content"] as? String, c.count > 20_000 {
                    blocks[i]["content"] = String(c.prefix(20_000)) + "\n…（紀錄只存前 2 萬字）"
                }
            }
            msg["content"] = blocks
            obj["message"] = msg
        }
        guard let d = Transcripts.redactedJSON(obj) else { return }
        Transcripts.append(d + Data([0x0a]), to: transcriptURL)      // 寫不進去會記進事件紀錄（Transcripts.append）
    }
}
