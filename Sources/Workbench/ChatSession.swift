import Foundation

// 一段聊天：在背後跑「不畫畫面、只傳 JSON」的 Claude Code，
// claude -p --input-format stream-json --output-format stream-json --permission-prompt-tool stdio
// 它吐的每一行原封不動交給畫面（docs/chat-protocol.md），權限詢問和選擇題由畫面回答。
// 程序第一次送訊息時才開；結束了（或被關掉）下次送訊息會用 --resume 重新接上。

enum ChatStatus: Equatable {
    case idle        // 沒在跑，或這一輪做完了
    case working     // Claude 正在想／做事
    case waiting     // 在等你（權限、選擇題）
}

/// 聊天程序主動結束原因（寫入 EventLog，絕不含聊天室標題）。
enum ChatTerminationReason: String, Equatable, CaseIterable {
    case appQuit = "App結束"
    case idleRelease = "閒置回收"
    case tabClosed = "關閉分頁"
    case deleteConversation = "刪除對話"
    case removeProject = "移除專案"
    case switchMode = "切換模式"
    case switchModel = "切換模型"
    case switchWorktree = "切換worktree"
    case toggleSandbox = "切換沙盒"
    case userStop = "使用者停止"
    case settingRestart = "變更設定重開"
    case agyErrorRestart = "agy錯誤重開"
    case agyProtocolError = "agy協定錯誤"
    case agyRetryWriteFailed = "agy重試寫入失敗"
    case stdinBrokenPipe = "標準輸入管線中斷"
    case other = "其他"
}

final class ChatSession {
    weak var accountStore: Store?
    var accountConversationID: UUID?
    var claudeAccountID: UUID?
    private var accountEnvironment: ClaudeEnvironment?
    private var accountResume = false

    private func prepareAccount(_ id: UUID) throws {
        guard !sandboxed, let store = accountStore, let cid = accountConversationID,
              let c = store.conversation(cid), c.sandbox != true, c.claudeAccountID == id,
              c.claudeSession == claudeSession, store.workingDirectory(for: c) == directory else {
            throw ClaudeBlock("帳號綁定失效或啟用了 nono 沙盒")
        }
        guard isClaudeEngine, localEndpoint == nil, Self.extraArgs.isEmpty,
              (permissionMode ?? Prefs.shared.permissionMode) != "bypassPermissions" else {
            throw ClaudeBlock("新帳號僅支援 Claude 訂閱，禁止略過權限或額外啟動參數")
        }
        let env = try store.claudeAccountManager.checked(id, cwd: directory, probe: true, requireLogin: true)
        if isRunning && env != accountEnvironment {
            guard status == .idle else { throw ClaudeBlock("設定已變更，請先停止目前工作", keepRunning: true) }
            terminate()
        }
        if !isRunning {
            guard forkFrom == nil || forkFrom == claudeSession else { throw ClaudeBlock("分叉來源與目前對話不符") }
            accountResume = try env.hasHistory(forkFrom ?? claudeSession)
            if accountResume && forkFrom == nil && !store.markClaudeHistory(cid, account: id, session: claudeSession) {
                throw ClaudeBlock("未能保存歷史狀態")
            }
            guard accountResume || (forkFrom == nil && c.claudeHistoryExpected != true) else {
                throw ClaudeBlock("找不到這個帳號的原始歷史")
            }
        }
        accountEnvironment = env
    }

    private(set) var claudeSession: UUID
    /// 接手別處的對話：下次開程序時從這段複製一份新的（--fork-session），原本那段不受影響
    var forkFrom: UUID?
    /// 分叉的程序已經開了、但新編號的紀錄還沒真的寫出來：這段期間 claudeSession 仍是舊的、forkFrom 留著。
    /// claude 收到第一則訊息才寫新紀錄；先換編號的話，程序中途結束就會接到一段空白的新對話
    private(set) var pendingFork: UUID?

    /// 新紀錄確定存在（或第一則已回送）才換編號、存檔
    private func confirmForkIfReady(_ o: [String: Any]) {
        guard let new = pendingFork else { return }
        let acknowledged = o["type"] as? String == "user" && o["isReplay"] as? Bool == true
            && (o["uuid"] as? String).map { u in unacked.contains { $0.uuid == u.lowercased() } } == true
        let started = ["system", "assistant", "result"].contains(o["type"] as? String ?? "")
            && forkTranscriptExists(new)
        guard acknowledged || started else { return }
        pendingFork = nil
        claudeSession = new
        forkFrom = nil
        onForked?(new)
    }
    var forkTranscriptExistsForTest: ((UUID) -> Bool)?
    private func forkTranscriptExists(_ id: UUID) -> Bool {
        if let forkTranscriptExistsForTest { return forkTranscriptExistsForTest(id) }
        if let accountEnvironment { return (try? accountEnvironment.hasHistory(id)) == true }
        return Store.claudeHasSession(id, path: directory)
    }
    /// 開 claude 時用的名字（--name）：別的聊天室用這個名字聯絡（SendMessage／ListAgents）。開的那一刻才問，改名後下次啟動生效
    var nameProvider: (() -> String?)?
    /// 聊天室說明（Conversation.topic）：跟名字一起放進系統提示「你負責…」，改了在下一則訊息補一行
    var topicProvider: (() -> String?)?
    /// 總指揮聊天室的角色說明（底下有哪些聊天室、怎麼派工）：每次啟動重算，附在系統提示
    var roleProvider: (() -> String?)?
    /// 這段是否為總指揮本人；其餘 Claude 聊天室依偏好套用共用記憶寫入限制
    var isCommanderChatProvider: (() -> Bool)?
    /// 這段是否為總指揮且所屬總指揮隊伍開啟單聊天室實驗模式
    var isSoloCommanderProvider: (() -> Bool)?
    /// 這個聊天室載入哪些 MCP（McpMode）；啟動 claude 時才讀，所以右鍵改了下次啟動生效
    var mcpProvider: (() -> McpMode)?
    /// codenv 裡這段聊天室的 id：放進環境變數 CODENV_CONVERSATION，codenv-todo team 用它認出自己是誰
    var conversationTag: String?
    /// 模型已經知道的聊天室名稱（沒帶過是 nil）。Claude 開程序時用 --append-system-prompt 帶，其他家和改名之後在下一則訊息後面附一行（ChatPane.send），送出成功才記
    var announcedName: String?
    private var announcedUnattended = false
    static let nameMarker = "〔codenv 聊天室名稱〕"
    /// 給模型的一句話（不用 L()：這是提示詞）。要它被問到直接照答，不要依內容編
    static func nameNote(_ name: String, topic: String? = nil) -> String {
        var s = nameMarker + "這段對話在 codenv 裡的聊天室名稱目前是「\(name)」（使用者在側欄看到的名字，不是對話主題）。使用者問聊天室名稱時直接回這個名字，不要依對話內容自己編。改名後我會再附一行，以最新的為準。"
        if let t = topic, !t.isEmpty {
            s += "\n你負責：\(t)\n（這是使用者或總指揮替這個聊天室寫的說明，照它的範圍做事；說明改了我也會再附一行，以最新的為準。）"
        }
        return s
    }
    /// 名字加說明合成一個比對用的值：任一個變了就要重新告訴模型
    static func nameKey(_ name: String, _ topic: String?) -> String { name + "\u{1}" + (topic ?? "") }
    var currentTopic: String? { Store.cleanTopic(topicProvider?() ?? "") }
    /// 下一則訊息要不要附名稱：名字有而且跟模型知道的不一樣才回傳（名字、要記的值）
    func pendingNameNote() -> (note: String, name: String)? {
        guard let n = nameProvider?()?.trimmingCharacters(in: .whitespacesAndNewlines), !n.isEmpty else { return nil }
        let key = Self.nameKey(n, currentTopic)
        guard key != announcedName else { return nil }
        return (Self.nameNote(n, topic: currentTopic), key)
    }
    /// 複製出新的對話編號後通知（要存回對話）
    var onForked: ((UUID) -> Void)?
    let directory: String
    /// 收到一行 JSON：原始文字（直接交給網頁）和解析後的物件
    var onLine: ((String, [String: Any]) -> Void)?
    var onStatus: ((ChatStatus) -> Void)?
    /// 最近一次 cross-session 往來（收到 <cross-session-message> 或自己呼叫 SendMessage）的時間；閒置回收用它判斷要不要留著程序。
    private(set) var lastCrossSessionAt: Date?
    /// Claude 收到 429 synthetic 限額事件時通知（額度重置自動接續用）
    var onRateLimitEvent: (([String: Any]) -> Void)?
    /// 收到來自其他聊天室的 cross-session 訊息時通知（取消排程時間但保留已用次數）
    var onIncomingCrossSessionMessage: (() -> Void)?
    /// 該格完成一輪正常成功回合（無限額、無錯誤、未中斷）時通知
    var onNormalTurnCompleted: (() -> Void)?
    /// 送出新訊息、停止或改選備援時，讓排隊中的登入檢查失效。
    var fallbackGeneration = UUID()
    var onQuotaResult: (() -> Void)?
    var onFiveHourResult: ((Date?) -> Void)?
    private var fiveReset: Date?
    private var confirmedFive = false
    private var confirmedQuota = false {
        didSet { if !confirmedQuota { confirmedFive = false; fiveReset = nil } }
    }
    func stopForFallback() -> Bool {
        terminate()
        awaitOldProcesses()
        return draining.isEmpty
    }
    /// 該格在回合進行中或收尾時異常結束（限額、錯誤、意外退出、非閒置回收終止）時通知
    var onAbnormalTurnEnded: (() -> Void)?
    /// 最後一輪是否以撞限額（429 synthetic rate_limit）結束
    private(set) var lastTurnEndedWithRateLimit = false
    /// 最後一輪是否以錯誤或中斷結束
    private(set) var lastTurnEndedWithError = false
    /// 本輪是否收到過限額事件或 API 錯誤（避免後續 result 將標記誤洗為正常）
    private var currentTurnSawRateLimit = false
    private var currentTurnSawApiError = false
    /// 最後一輪是否異常結束（撞限額或以錯誤／中斷結束）
    var lastTurnEndedAbnormally: Bool { lastTurnEndedWithRateLimit || lastTurnEndedWithError }
    /// 程序結束（正常或出錯）；stderr 最後幾行
    var onExit: ((Int32, String) -> Void)?
    /// 主動 terminate()（換模型、關格、停 agy）：舊程序的 terminationHandler 會略過、onExit 不會來，靠這個清它留下的活動紀錄
    var onTerminated: (() -> Void)?
    var onAgySteerFailed: (() -> Void)?
    /// 程序結束時仍未收到 UUID 回送：送達狀態不確定，寄件匣繼續保留。
    var onLost: (([(uuid: String, text: String, images: [(data: Data, mediaType: String)], quotes: [MessageQuote])]) -> Void)?
    private var unacked: [(uuid: String, text: String, images: [(data: Data, mediaType: String)], quotes: [MessageQuote])] = []
    var outboxPersistence: OutboxPersistence?
    var onOutboxError: ((String) -> Void)?
    /// 跨聊天室保留訊息「永遠允許」參數（只能由使用者在畫面點擊並依事件欄位帶入）。
    struct HeldPeerMessageAlways: Equatable {
        let scope: String   // "mine" | "anyone"
        let madeIn: String  // "prompting" | "bypass"
    }

    /// decide_held_peer_message 控制請求的回覆結果（回傳給畫面更新卡片）。
    enum HeldPeerMessageFeedback: Equatable {
        case resolved(holdID: String, outcome: String, note: String)
        case waiting(holdID: String)
        case failed(holdID: String, message: String)
    }

    /// result 後仍可能有未回送的排隊訊息，不能只靠 status 判斷畫面能否卸載。
    var hasUnacknowledgedInput: Bool { !unacked.isEmpty || shutdownState == .queued }
    var hasPendingPermission: Bool { !pending.isEmpty }
    var hasPendingHeldPeerMessage: Bool { !heldPeerMessages.isEmpty }
    /// 供單元測試檢查尚未處理的跨聊天室保留訊息編號。
    var pendingHeldPeerMessageIDs: Set<String> { heldPeerMessages }
    var onHeldPeerMessageFeedback: ((HeldPeerMessageFeedback) -> Void)?
    /// 僅供單元測試攔截寫入 Claude stdin 的控制請求，不作為任何對外入口。
    var outgoingWriteForTest: (([String: Any]) -> Bool)?
    /// 只觀察指定訊息的 UUID 回送，不把 token、result 或寫入 stdin 當成送達。
    private var deliveryCallbacks: [String: (Bool) -> Void] = [:]

    private func resolveDelivery(_ uuid: String, acknowledged: Bool) {
        guard let done = deliveryCallbacks.removeValue(forKey: uuid.lowercased()) else { return }
        // 本機後端可能在 send 裡同步回送，延後通知避免呼叫端在送出途中切換版面。
        DispatchQueue.main.async { done(acknowledged) }
    }

    #if DEBUG
    func attachShutdownCodexForTest(_ bridge: CodexBridge) { codex = bridge }
    func beginShutdownDrainForTest() { steeringDrain = ChatDrain(process: Process(), group: nil) }
    var shutdownBuffersForTest: [[[String: Any]]] { [steeringWrites, agyDeferredUserWrites] }
    #endif

    // 獨立追蹤，避免把收工通知放入使用者寄件匣或斷線補送流程。
    private var shutdownIDs = Set<String>()
    private var shutdownID: String?
    private(set) var shutdownState: ShutdownStatus?
    var shutdownBackground: Int { max(backgroundTaskIDs.count, isAwaitingBackgroundFollowUp ? 1 : 0) }

    var shutdownEligibility: ShutdownStatus {
        if hasPendingHeldPeerMessage { return .held }
        if !pending.isEmpty || status == .waiting { return .awaitingApproval }
        guard isRunning else { return .offline }
        return status == .working ? .working : .idleBeforeSend
    }

    @MainActor func sendShutdownNotice(_ text: String) -> ShutdownStatus {
        let eligibility = shutdownEligibility
        guard eligibility == .working else { return eligibility }
        let id = UUID().uuidString.lowercased()
        shutdownIDs.insert(id)
        shutdownID = id
        shutdownState = .queued
        let message: [String: Any] = ["role": "user", "content": [["type": "text", "text": text]]]
        guard write(["type": "user", "uuid": id, "message": message]) else {
            shutdownIDs.remove(id)
            shutdownState = .notStopped
            return .notStopped
        }
        return .queued
    }

    #if DEBUG
    // 測試可接上接收 outgoingWriteForTest 的同一個 Bridge，不啟動程序或模型。
    @MainActor func retractShutdownNotice(copilot: CopilotBridge? = nil, mlx: LocalBridge? = nil, apple: AppleBridge? = nil) {
        let original = (self.copilot, self.mlx, self.apple)
        (self.copilot, self.mlx, self.apple) = (copilot, mlx, apple)
        defer { (self.copilot, self.mlx, self.apple) = original }
        retractShutdownNotice()
    }
    #endif

    @MainActor func retractShutdownNotice() {
        guard shutdownState == .queued, let id = shutdownID else { return }
        // 已交給引擎的 UUID 保留到 replay，避免誤認成一般輸入。
        if codex?.removeQueuedMessage(id: id) == true
            || copilot?.removeQueuedMessage(id: id) == true
            || mlx?.removeQueuedMessage(id: id) == true
            || apple?.removeQueuedMessage(id: id) == true
            || steeringWrites.contains(where: { $0["uuid"] as? String == id })
            || agyDeferredUserWrites.contains(where: { $0["uuid"] as? String == id }) {
            shutdownIDs.remove(id)
        }
        steeringWrites.removeAll { $0["uuid"] as? String == id }
        agyDeferredUserWrites.removeAll { $0["uuid"] as? String == id }
        shutdownID = nil
        shutdownState = nil
    }

    private func shutdownDisconnected() {
        if shutdownState != nil { shutdownState = .notStopped }
        shutdownIDs.removeAll()
        shutdownID = nil
    }

    private func failUnacknowledgedInputs() {
        shutdownDisconnected()
        let lost = unacked
        unacked.removeAll()
        if !lost.isEmpty { onLost?(lost) }
        for message in lost { resolveDelivery(message.uuid, acknowledged: false) }
    }
    /// 這次程序裡已送出、還在等回送的訊息編號（寄件匣對照時要排除：它們還在路上，不是「上次沒送到」）
    var inFlightIDs: Set<String> { Set(unacked.map(\.uuid)) }
    /// Claude 回報可以選的模型（啟動時），和目前用的模型
    var onModels: (([ModelChoice]) -> Void)?
    var onCommands: (([SlashCommand]) -> Void)?
    var onModel: ((String) -> Void)?
    var onEffortNotice: ((String) -> Void)?
    // 建格已明確寫入模式時，不讓測試附加參數在啟動時覆蓋建立者上限。
    static func claudeExtraArguments(_ args: [String], permissionMode: String?) -> [String] {
        guard permissionMode != nil else { return args }
        var result: [String] = []
        var skipMode = false
        for arg in args {
            if skipMode && !arg.hasPrefix("-") { skipMode = false; continue }
            skipMode = arg == "--permission-mode"
            if skipMode || arg.hasPrefix("--permission-mode=")
                || arg == "--dangerously-skip-permissions" || arg.hasPrefix("--dangerously-skip-permissions=") {
                continue
            }
            result.append(arg)
        }
        return result
    }

    static func claudePermissionArguments(permissionMode: String?, generalDefault: String?, extraArgs: [String] = []) -> [String] {
        guard let mode = permissionMode ?? generalDefault else { return [] }
        if permissionMode == nil && extraArgs.contains(where: { $0 == "--permission-mode" || $0.hasPrefix("--permission-mode=") }) { return [] }
        return ["--permission-mode", mode]
    }

    /// 權限模式（default、acceptEdits、plan、auto）；nil＝照設定頁。只存放已確認（或尚未啟動的設定）模式；Claude 回報換了也會通知。
    var permissionMode: String?
    /// 正在等引擎確認的權限模式切換目標（例如運行中 Claude 的 set_permission_mode 尚未收到 success，或忙碌中 agy 等閒置重開）。
    private(set) var pendingPermissionMode: String?
    private(set) var launchPermissionMode: String?
    var confirmedMode: String {
        permissionMode ?? launchPermissionMode ?? effectivePermissionMode
    }
    /// 這段實際會用的模式（沒選過時看引擎，PermissionMode.effectiveMode）：開 agy／Copilot、畫面、權限比較都用同一個
    private var effectivePermissionMode: String {
        PermissionMode.effectiveMode(category: modelCategory, stored: permissionMode, generalDefault: Prefs.shared.permissionMode)
    }
    private var confirmedClaudeRank: Int? { PermissionMode.rank(engine: .claude, mode: confirmedMode) }

    func recordLaunchMode(_ mode: String?) {
        launchPermissionMode = mode
        onLaunchPermissionMode?(permissionMode == nil ? mode : nil)
    }

    /// 連按 ⇧ Tab 從待套用的模式繼續。Claude 畫面仍只顯示已確認模式。
    var cyclePermissionMode: String { pendingPermissionMode ?? confirmedMode }
    /// 測試用：模擬 Claude 程序正在執行（搭配 outgoingWriteForTest），避免單測起真程序。
    var isRunningForTest: Bool?
    // 隔離測試只接受注入的腳本、紀錄與對話編號，不查正式設定或啟動登入 shell。
    var fakeAgyForTest: (script: URL, transcript: URL, conversation: String?)? = ChatSession.newSessionFakeAgyForTest
    /// 單元測試：之後新開的格子一出生就接假 agy（測「格子還沒開，手機就送」）
    static var newSessionFakeAgyForTest: (script: URL, transcript: URL, conversation: String?)?
    /// 單元測試：不管哪一家，開程序時改跑這支腳本（參數照傳），不查登入 shell、不碰真的 CLI
    var fakeCLIForTest: URL?
    /// 單元測試：忘了接假程式、差點開到真的引擎時通知（測試接 XCTFail）。沒接也不會開
    static var onRealEngineInUnitTest: ((String) -> Void)?
    private var agyConversation: String? {
        if let fakeAgyForTest { return fakeAgyForTest.conversation }
        return AgyBridge.conversation(for: claudeSession)
    }
    /// Claude 包在 nono 沙盒裡跑（NonoSandbox.swift）；下次開程序才生效
    var sandboxed = false { didSet { if sandboxed, !oldValue, claudeAccountID == nil { NonoSandbox.prewarm() } } }
    var onPermissionMode: ((String) -> Void)?
    /// 待確認權限模式變更通知（非 nil＝送出切換尚未確認；nil＝已確認、拒絕或清除）。
    var onPendingPermissionMode: ((String?) -> Void)?
    /// 舊格沒有存模式時，記住啟動當下的預設，避免設定頁後來放寬而誤認程序已跟著切換。
    var onLaunchPermissionMode: ((String?) -> Void)?
    /// 換模式被 Claude 拒絕（例如這版不支援某個模式）：原因
    var onPermissionModeError: ((String) -> Void)?
    // 此程序拒絕過 bypass 時，循環可繼續到 default。右鍵仍可明確重試。
    private var bypassRejected = false

    func nextPermissionMode(after current: String) -> String {
        let next = PermissionMode.next(after: current)
        if bypassRejected && next == "bypassPermissions" && !(bypassDeferred && canRestartForBypass) { return "default" }
        return next
    }

    private var modeRequest: (id: String, mode: String, userConfirmed: Bool, rankBefore: Int?, modeBefore: String, modeChanged: Bool)?
    /// 上次只是當下不能重開（忙碌等），之後能重開時 ⇧ Tab 要再給「全部不問」。
    private var bypassDeferred = false
    private var canRestartForBypass: Bool {
        claudeAccountID == nil && status == .idle && !inActiveTurn && unacked.isEmpty
            && pending.isEmpty && heldPeerMessages.isEmpty && !isAwaitingBackgroundFollowUp
            && hasBackgroundWork?() == false
    }
    /// 這段有沒有背景工作（ChatPane 提供）。沒人提供時當作不確定，不自動重開。
    var hasBackgroundWork: (() -> Bool)?
    /// 為了套用「全部不問」把程序關掉了（下一則訊息才用新模式開）。
    var onPermissionModeRestart: (() -> Void)?
    /// 背景清單變動或收到背景工作通知後，claude 可能馬上自己開一輪，但模型首字之前沒有任何「工作中」事件。
    /// 這段寬限期內不收程序、不重開；時間到就照一般規則。
    var backgroundFollowUpGrace: TimeInterval = 60
    var uptimeProvider: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    /// 寬限到期時叫一次（Workspace 重新檢查能不能收）。
    var onBackgroundFollowUpExpired: (() -> Void)?
    private var backgroundFollowUpUntil: TimeInterval?
    private var backgroundFollowUpExpiry: DispatchWorkItem?
    private var notifiedDuringTurn = false        // 回合中途收到的：下一輪可能在這輪結束後才開始
    private var backgroundTaskIDs: Set<String> = []   // 上次清單裡的非 ambient 工作
    var isAwaitingBackgroundFollowUp: Bool { backgroundFollowUpUntil.map { uptimeProvider() < $0 } ?? false }
    private func expectBackgroundFollowUp() {
        if inActiveTurn { notifiedDuringTurn = true }
        backgroundFollowUpUntil = uptimeProvider() + backgroundFollowUpGrace
        backgroundFollowUpExpiry?.cancel()
        let expiry = DispatchWorkItem { [weak self] in self?.onBackgroundFollowUpExpired?() }
        backgroundFollowUpExpiry = expiry
        DispatchQueue.main.asyncAfter(deadline: .now() + backgroundFollowUpGrace, execute: expiry)
    }
    private func endBackgroundFollowUp() {
        backgroundFollowUpUntil = nil
        backgroundFollowUpExpiry?.cancel()
        backgroundFollowUpExpiry = nil
    }
    private func resetBackgroundFollowUp() {
        endBackgroundFollowUp()
        notifiedDuringTurn = false
        backgroundTaskIDs = []
    }
    private var settingRequests: [String: (Bool) -> Void] = [:]              // 模型與預設強度的 request_id → 做完通知
    private var mcpRequests: [String: ([String: Any]?) -> Void] = [:]        // MCP 控制請求的 request_id → 回覆
    private var peerDeliveryRequests: Set<String> = []                       // set_peer_delivery 的 request_id
    private var heldDecisionRequests: [String: (holdID: String, decision: String)] = [:]   // decide_held_peer_message 的 request_id → hold_id、決定
    /// 是否為 Claude CLI 引擎（agy／codex／copilot／mlx／apple 都不是）
    var isClaudeEngine: Bool {
        agyModel == nil && codexModel == nil && copilotModel == nil && mlxModel == nil && appleModel == nil
    }
    /// 開程序時用的模型（nil＝預設）；本機模型另外給連線位址
    var model: String?
    var effort: String?
    var localEndpoint: LocalModel? { didSet { if claudeAccountID == nil, let l = localEndpoint, l.token.isEmpty { KeyVault.prefetch(l.secretService) } } }      // 選了就先在背景讀金鑰（授權框不卡主執行緒）
    /// 不是 nil：這段改跑 agy（Gemini，AgyBridge.swift），值是 agy 的模型名稱
    var agyModel: String?
    private var agy: AgyBridge? {
        // 關掉時還沒被讀到的取消附註收回來，交給下一個 agy：連停兩次時，更早做到一半的那則才不會漏掉
        didSet { if let old = oldValue, old !== agy { agyCancelled = AgyBridge.mergedCancelled(old.cancelled + agyCancelled) } }
    }
    private var agyCancelled: [String?] = []   // ⌃ C／停止 關掉 agy 時正在做的那則：下一個 agy 送第一則時請它忽略（nil＝還沒被讀到，不附原文）。順序由舊到新
    private var agyRetryWorkItems: [String: DispatchWorkItem] = [:]
    private var agyRetryGenerations: [String: UUID] = [:]
    private var steeringDrain: ChatDrain?
    private var steeringWrites: [[String: Any]] = []
    private var agyDeferredUserWrites: [[String: Any]] = []
    private(set) var agyProcessStarts = 0
    /// 不是 nil：這段改跑 codex app-server（ChatGPT，CodexBridge.swift），值是模型名稱
    var codexModel: String?
    private var codex: CodexBridge?
    /// 不是 nil：這段改跑 copilot --acp（GitHub Copilot，CopilotBridge.swift），值是模型名稱（免費方案只有 auto）
    var copilotModel: String?
    private var copilot: CopilotBridge?
    /// 不是 nil：這段改跑本機的 MLX 模型（LocalBridge.swift，不開程序，App 自己跟 mlx_lm 伺服器講話），值是模型名稱
    var mlxModel: String?
    private var mlx: LocalBridge?
    /// 不是 nil：這段改跑 Apple 內建的模型（AppleBridge.swift，也不開程序），值是 AppleBridge.model
    var appleModel: String?
    private var apple: AppleBridge?

    private var process: Process? {
        didSet {
            guard oldValue !== process, !afterOutput.isEmpty else { return }
            // 排到下一輪：這時候正在收尾，讓收尾補送的結果先走。真的跑完才清空，之前都還算在收
            DispatchQueue.main.async { [self] in
                let waiting = afterOutput
                afterOutput = []
                waiting.forEach { $0() }
            }
        }
    }
    private var afterOutput: [() -> Void] = []
    /// 程序已經結束，最後一段輸出（可能就是這一輪的結果）還在收，或收完了、等著收尾的還沒跑
    var isCollectingLastOutput: Bool { !afterOutput.isEmpty || process.map { !$0.isRunning } ?? false }
    /// 程序不在了才叫。最後的輸出還在收就等收完（最多 0.3 秒）再照順序做，不然已經做完的會被當成沒做完
    func afterLastOutput(_ body: @escaping () -> Void) {
        if isCollectingLastOutput { afterOutput.append(body) } else { body() }
    }
    private var processGroupID: pid_t?
    /// 針對無法直接走 terminate(reason:) 的管線異常（如 rawWrite 寫入失敗後呼叫 process.terminate()），暫存供 terminationHandler 寫入原因。
    private var pendingExitReason: ChatTerminationReason?
    /// 每個 Process 實體只記一筆「程序結束」EventLog，避免舊程序晚到影響新程序紀錄。
    private var loggedExitProcesses = Set<ObjectIdentifier>()
    private var loggedExitProcessOrder: [ObjectIdentifier] = []
    private var loggedExitPIDs = Set<Int32>()
    private var loggedExitPIDOrder: [Int32] = []
    private var exitLoggedForInProcessRun = false
    /// terminate() 送出 SIGTERM、還沒確認結束的舊程序樹（只在主執行緒動）
    private var draining: [ChatDrain] = []
    /// 開新程序前確認舊的真的結束（同一個 session 的 --resume 不能兩個同時寫 jsonl）。
    /// 正常情況 SIGTERM 後幾十毫秒就沒了；最壞（舊程序不理 SIGTERM）最多卡 1 秒，之後直接 SIGKILL 再等最多 1 秒
    private func awaitOldProcesses() {
        guard !draining.isEmpty else { return }
        func wait(_ limit: TimeInterval) {
            let end = Date().addingTimeInterval(limit)
            while draining.contains(where: { $0.isAlive }) && Date() < end { Thread.sleep(forTimeInterval: 0.01) }
        }
        wait(1)
        if draining.contains(where: { $0.isAlive }) {
            EventLog.log("聊天程序", "\(convTag)：舊程序 1 秒還沒結束，開新程序前強制結束")
            draining.forEach { $0.sendKill() }
            wait(1)
        }
        draining.removeAll { !$0.isAlive }
    }
    private var input: FileHandle?
    /// 寫進程序 stdin 的序列佇列：大訊息（貼圖、長文）超過 pipe 緩衝 64 KB 時，對方還沒讀（剛啟動、卡住）寫入會阻塞，
    /// 放主執行緒會讓整個 App 沒回應（實測不讀 stdin 的假 claude＋120 KB 訊息：卡到它結束）。序列佇列保證送出順序（agy Argon 11/6）
    /// 每個程序一條（spawn 時換新的）：舊程序不理結束訊號、寫入一直卡著時，新程序的寫入不能排在它後面
    private var writeQueue = DispatchQueue(label: "codenv.chat.stdin")
    /// 這個程序的寫入閘：terminate 時關上，佇列裡還沒寫出去的就不寫了，保證「沒寫出去＝沒送到」，onLost 放回輸入框才不會跟 Claude 收到的重複（agy Opus 11/6）
    private var writeGate = WriteGate()
    private var buffer = LineBuffer()
    private var stderrTail = ""
    private var pending: Set<String> = []          // 還沒回答的權限詢問
    private var heldPeerMessages: Set<String> = [] // 還沒核准／拒絕的跨聊天室保留訊息（peer_message_hold）
    var hasActiveClaudeTurn: Bool { inActiveTurn }
    // 新回合可能直接進入權限等待，不能只看狀態列的 working。
    private var inActiveTurn = false {
        didSet {
            if inActiveTurn, shutdownState == .stopped { shutdownState = .working }
        }
    }
    private var restartForEffortWhenIdle = false
    /// 角色說明等啟動參數變更時，若總指揮正在忙則記下「待重啟」，等下一次閒置或下一則訊息送出前重開一次。
    private(set) var pendingSettingRestart = false
    /// 外部忙碌檢查（如 `!` 指令或背景任務仍在跑）；回傳 false 時延後設定重啟。
    var canRestartForSettingChangeProvider: (() -> Bool)?
    private(set) var status: ChatStatus = .idle {
        didSet {
            guard status != oldValue else { return }
            if status == .idle {
                if restartForEffortWhenIdle {
                    applyPendingAgyMode()
                    restartForSettings()
                } else {
                    sendNextAgyMessage()
                }
            }
            onStatus?(status)
        }
    }
    private var terminalTurnTracker = TerminalTurnTracker()
    var failureGeneration: Int { terminalTurnTracker.failureGeneration }
    var stopGeneration: Int { terminalTurnTracker.stopGeneration }
    var lastFailureMessage: String? { terminalTurnTracker.lastFailureMessage }
    /// 測試時可以換掉（例如加 --model）；平常就是使用者 shell 找得到的 claude
    static var testClaude: String? = {
        let a = CommandLine.arguments
        guard a.contains("--state-dir"), let i = a.firstIndex(of: "--chat-claude"), i + 1 < a.count else { return nil }
        return a[i + 1]
    }()
    static var extraArgs: [String] = []
    /// 測試用：把收發的每一行記到這個檔案（main.swift 的 --chat-log）
    static var log: FileHandle?

    init(claudeSession: UUID, directory: String) {
        self.claudeSession = claudeSession
        self.directory = directory
    }

    var isRunning: Bool { isRunningForTest ?? (steeringDrain != nil || process?.isRunning == true || mlx != nil || apple != nil) }

    /// ~/Library/Logs/codenv/<時間>-<聊天室>.log；順便刪掉 3 天前的
    static let debugLogDir = ClaudeTestRoots.state?.appendingPathComponent("logs") ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/codenv")
    static func debugLogPath(name: String) -> String? {
        let fm = FileManager.default
        try? fm.createDirectory(at: debugLogDir, withIntermediateDirectories: true)
        let old = Date().addingTimeInterval(-3 * 86400)
        for f in (try? fm.contentsOfDirectory(at: debugLogDir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] where f.pathExtension == "log" {
            if let m = (try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate, m < old { try? fm.removeItem(at: f) }
        }
        let df = DateFormatter(); df.dateFormat = "MMdd-HHmmss"
        let safe = String(name.map { "/:\\".contains($0) ? "_" : $0 }.prefix(40))
        return debugLogDir.appendingPathComponent("\(df.string(from: Date()))-\(safe).log").path
    }

    /// Edit(path) 的 deny 同時涵蓋 Write、Edit、舊版 MultiEdit，以及 Claude Code 可辨識的 Bash 檔案操作。
    /// Write(path) 與 MultiEdit(path) 本身不會按路徑比對，詳見 Claude Code permissions 文件。
    static let sharedMemoryWriteDenyRules = ["Edit(~/.claude/projects/*/memory/**)"]

    /// 子聊天室把待記內容寫到各自草稿，由總指揮或每晚做夢合併；prompt 也明確禁止用 Bash 繞過。
    static func memoryDraftInstruction(for chatName: String) -> String {
        return "請勿直接修改 ~/.claude/projects/*/memory/**（包括透過 Bash）；要記的事寫到 ~/Library/Application Support/codenv/memory-drafts/\(memoryDraftName(for: chatName)).md，由總指揮或每晚做夢合併。"
    }
    /// 草稿檔名（不含 .md）；沙盒名冊也記這個，每晚做夢才認得出哪份草稿是沙盒聊天室寫的
    static func memoryDraftName(for chatName: String) -> String {
        let filename = String(chatName.map { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" ? $0 : "_" }.prefix(80))
        return filename.isEmpty ? "未命名聊天室" : filename
    }

    /// 跨聊天室回信失敗時改用對方名字重送的提示（加進啟動系統提示，方便在休眠回收後靠名字 prewake 叫醒）
    static let replyFallbackPromptNote = "用回信地址傳訊失敗時，改用對方名字（訊息的 from-name）重送。"

    /// Claude `--settings` JSON：每段聊天室使用自己的檔案，避免總指揮與子聊天室啟動時互相覆蓋設定。
    /// compact-guard hooks、sendmessage-prewake hooks 與 permissions.deny 都是附加設定；Claude Code 會跟其他設定來源合併陣列。
    static func claudeSettingsPath(
        conversationID: String,
        compactGuard: Bool,
        protectSharedMemory: Bool,
        sendMessagePrewake: Bool = true,
        toolPath: (String) -> String? = { CLITools.path($0) },
        directory: URL? = nil,
        inline: Bool = false,
        soloOverlay: [String: Any]? = nil
    ) -> String? {
        var settings: [String: Any] = [:]
        var hooks: [String: Any] = [:]
        let shellQuote = { (s: String) in "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        if compactGuard, let script = toolPath("compact-guard.py") {
            let q = shellQuote(script)
            hooks["PreCompact"] = [["hooks": [["type": "command", "command": "/usr/bin/python3 \(q) pre-compact"]]]]
            hooks["SessionStart"] = [["matcher": "compact", "hooks": [["type": "command", "command": "/usr/bin/python3 \(q) session-start"]]]]
        }
        if sendMessagePrewake, let script = toolPath("sendmessage-prewake.py") {
            let q = shellQuote(script)
            let prewakeHooks: [[String: Any]] = [[
                "matcher": "SendMessage",
                "hooks": [[
                    "type": "command",
                    "command": "/usr/bin/python3 \(q)",
                    "timeout": 30
                ] as [String: Any]]
            ]]
            hooks["PreToolUse"] = prewakeHooks
        }
        if !hooks.isEmpty {
            settings["hooks"] = hooks
        }
        if protectSharedMemory {
            settings["permissions"] = ["deny": sharedMemoryWriteDenyRules]
        }
        if let soloOverlay, !soloOverlay.isEmpty {
            settings = ClaudeEnvironment.mergeSettings(settings, overlay: soloOverlay)
        }
        guard !settings.isEmpty,
              JSONSerialization.isValidJSONObject(settings),
              let data = try? JSONSerialization.data(withJSONObject: settings, options: [.sortedKeys]) else { return nil }

        if inline { return String(decoding: data, as: UTF8.self) }
        let safeID = String(conversationID.map { $0.isLetter || $0.isNumber || $0 == "-" ? $0 : "_" }.prefix(80))
        let dir = directory ?? Transcripts.dir.deletingLastPathComponent().appendingPathComponent("claude-settings", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let file = dir.appendingPathComponent("\(safeID.isEmpty ? UUID().uuidString : safeID).json")
            try data.write(to: file, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            return file.path
        } catch {
            return nil
        }
    }
    var pid: Int32? { process?.processIdentifier }
    /// 事件紀錄專用的模型分類（claude、agy、codex、copilot、local、apple）
    var modelCategory: String {
        if agyModel != nil { return "agy" }
        if codexModel != nil { return "codex" }
        if copilotModel != nil { return "copilot" }
        if mlxModel != nil { return "local" }
        if appleModel != nil { return "apple" }
        if localEndpoint != nil { return "local" }
        return "claude"
    }
    /// 事件紀錄專用的對話識別標籤：不記標題自由文字，只記 UUID 前 8 碼與模型類別
    var convTag: String {
        "對話 \(String(claudeSession.uuidString.prefix(8).uppercased()))（\(modelCategory)）"
    }

    /// 事件紀錄專用的聊天室 id 來源：優先使用 codenv 聊天室 id（conversationTag），未設定時退回 claudeSession。
    private var chatIDSource: String {
        if let tag = conversationTag, !tag.isEmpty { return tag }
        return claudeSession.uuidString
    }

    /// 聊天室 id 前 8 碼（大寫）；絕不含聊天室標題。
    var chatIDShort: String {
        String(chatIDSource.prefix(8).uppercased())
    }

    /// 格式化單筆聊天程序結束事件紀錄（含聊天室 id 前 8 碼、引擎、pid、原因；絕不含標題）。
    static func formatProcessExitLog(chatID: String, engine: String, pid: Int32?, reason: String) -> String {
        let shortID = String(chatID.prefix(8).uppercased())
        let pidText = pid.map { "\($0)" } ?? "-"
        return "對話 \(shortID)（\(engine)）：程序結束（pid \(pidText)，原因：\(reason)）"
    }

    /// 由程序自行退出或訊號終止組出結束原因字串（含結束碼／訊號碼）。
    static func naturalExitReason(
        pendingReason: ChatTerminationReason?,
        terminationReason: Process.TerminationReason,
        terminationStatus: Int32
    ) -> String {
        if let pendingReason {
            return "\(pendingReason.rawValue)（代碼 \(terminationStatus)）"
        }
        switch terminationReason {
        case .uncaughtSignal:
            return "外部訊號終止（訊號 \(terminationStatus)）"
        case .exit:
            return terminationStatus == 0
                ? "程序自行結束（代碼 0）"
                : "程序異常結束（代碼 \(terminationStatus)）"
        @unknown default:
            return "程序結束（代碼 \(terminationStatus)）"
        }
    }

    private func recordLoggedExitProcess(_ id: ObjectIdentifier) {
        if loggedExitProcesses.insert(id).inserted {
            loggedExitProcessOrder.append(id)
            while loggedExitProcessOrder.count > 64 {
                let evicted = loggedExitProcessOrder.removeFirst()
                loggedExitProcesses.remove(evicted)
            }
        }
    }

    private func recordLoggedExitPID(_ pid: Int32) {
        if loggedExitPIDs.insert(pid).inserted {
            loggedExitPIDOrder.append(pid)
            while loggedExitPIDOrder.count > 64 {
                let evicted = loggedExitPIDOrder.removeFirst()
                loggedExitPIDs.remove(evicted)
            }
        }
    }

    /// 同一次程序生命週期僅寫入一筆結束紀錄（綁定 Process 物件或 pid，避免舊程序 handler 抑制新程序）。
    func logProcessExitOnce(process proc: Process? = nil, pid: Int32?, reason: String) {
        if let proc {
            let key = ObjectIdentifier(proc)
            guard !loggedExitProcesses.contains(key) else { return }
            recordLoggedExitProcess(key)
            if let pid, pid > 0 { recordLoggedExitPID(pid) }
        } else if let pid {
            guard !loggedExitPIDs.contains(pid) else { return }
            recordLoggedExitPID(pid)
        } else {
            guard !exitLoggedForInProcessRun else { return }
            exitLoggedForInProcessRun = true
        }
        EventLog.log("聊天程序", Self.formatProcessExitLog(chatID: chatIDSource, engine: modelCategory, pid: pid, reason: reason))
    }

    /// 只在 `self.process === proc` 時清除 pendingExitReason 並寫入單筆結束紀錄（供 terminationHandler 與測試使用）。
    @discardableResult
    func handleProcessTerminationLogIfCurrent(process proc: Process, pid: Int32, reason: String) -> Bool {
        guard self.process === proc else { return false }
        pendingExitReason = nil
        logProcessExitOnce(process: proc, pid: pid, reason: reason)
        return true
    }

    /// 開始新一次程序／內建引擎執行前重置單筆結束紀錄防護。
    func resetExitLogGuardForNewRun(for proc: Process? = nil) {
        pendingExitReason = nil
        if let proc {
            loggedExitProcesses.remove(ObjectIdentifier(proc))
            if proc.processIdentifier > 0 {
                loggedExitPIDs.remove(proc.processIdentifier)
            }
        } else {
            exitLoggedForInProcessRun = false
        }
    }

    func attachBusyAgyForTest(_ bridge: AgyBridge) {
        agy = bridge
        status = .working
    }

    /// 僅供單元測試不啟動外部程序時綁定當前 `Process` 物件。
    func attachProcessForTest(_ proc: Process?) {
        process = proc
    }

    /// 這段對話在 ~/.claude/projects 底下的紀錄檔
    static func accountSettings(
        soloOverlay: [String: Any]? = nil,
        toolPath: (String) -> String? = { CLITools.path($0) }
    ) -> String? {
        claudeSettingsPath(conversationID: "", compactGuard: Prefs.shared.compactGuard,
                           protectSharedMemory: Prefs.shared.childMemoryWriteGuard,
                           sendMessagePrewake: false, toolPath: toolPath, inline: true,
                           soloOverlay: soloOverlay)
    }

    static func claudeMcpArguments(mcp: McpMode, extra: [String], soloPlan: SoloExperiment.ClaudePlan) -> [String] {
        var out: [String] = []
        if !extra.contains("--mcp-config"), !extra.contains("--strict-mcp-config") { out += mcp.arguments }
        out += soloPlan.mcpConfigArgs
        return out
    }

    static func claudeModelArguments(
        localEndpoint: LocalModel?,
        storedModel: String?,
        soloPlan: SoloExperiment.ClaudePlan
    ) -> [String] {
        if soloPlan.isActive { return soloPlan.modelArgs }
        if let local = localEndpoint { return ["--model", local.model] }
        if let storedModel { return ["--model", storedModel] }
        return []
    }

    struct ClaudeSoloLaunch {
        let soloPlan: SoloExperiment.ClaudePlan
        let settingsArg: String?
        let mcpArgs: [String]
        let modelArgs: [String]
        let extraArgs: [String]
        let shouldAddDefaultAppendSystemPrompt: Bool
        let cbmPromptEnabled: Bool
    }

    static func extraHasSettings(_ extra: [String], matchEqualsForm: Bool) -> Bool {
        if matchEqualsForm {
            return extra.contains { $0 == "--settings" || $0.hasPrefix("--settings=") }
        }
        return extra.contains("--settings")
    }

    static func extraHasAppendSystemPrompt(_ extra: [String], matchEqualsForm: Bool) -> Bool {
        if matchEqualsForm {
            return extra.contains { $0 == "--append-system-prompt" || $0.hasPrefix("--append-system-prompt=") }
        }
        return extra.contains("--append-system-prompt")
    }

    /// extra 自帶 `--append-system-prompt` 時，cbm 有載入就把 cbm 提示併進既有那一個值，不新增第二個互相覆蓋的旗標。
    static func claudeExtraWithSoloCbmPrompt(_ extra: [String], soloCbmEnabled: Bool) -> [String] {
        guard soloCbmEnabled else { return extra }
        var out = extra
        let note = SoloExperiment.cbmPromptNote
        guard let idx = out.lastIndex(where: { $0 == "--append-system-prompt" || $0.hasPrefix("--append-system-prompt=") }) else {
            return out
        }
        if out[idx] == "--append-system-prompt" {
            if idx + 1 < out.count {
                let current = out[idx + 1]
                if !current.contains(note) {
                    out[idx + 1] = current.isEmpty ? note : "\(current)\n\n\(note)"
                }
            } else {
                out.append(note)
            }
        } else {
            let prefix = "--append-system-prompt="
            let current = String(out[idx].dropFirst(prefix.count))
            if !current.contains(note) {
                out[idx] = prefix + (current.isEmpty ? note : "\(current)\n\n\(note)")
            }
        }
        return out
    }

    static func prepareClaudeSoloLaunch(
        accountEnvironment: ClaudeEnvironment?,
        mcp: McpMode,
        localEndpoint: LocalModel?,
        storedModel: String?,
        extra: [String],
        soloPlan: SoloExperiment.ClaudePlan,
        makeAccountSettings: ([String: Any]?) -> String?,
        makeDefaultSettingsPath: ([String: Any]?) -> String?
    ) -> ClaudeSoloLaunch? {
        let needsSoloSettings = soloPlan.isActive && (soloPlan.settingsOverlay != nil || soloPlan.rtkEnabled || soloPlan.cbmEnabled)
        let extraHasSettings = Self.extraHasSettings(extra, matchEqualsForm: soloPlan.isActive)
        var effectivePlan = soloPlan
        let settingsArg: String?

        if let env = accountEnvironment {
            if needsSoloSettings {
                if let overlay = soloPlan.settingsOverlay,
                   let baseWithOverlay = makeAccountSettings(overlay),
                   let json = try? env.protectedSettings(baseWithOverlay) {
                    settingsArg = json
                } else {
                    effectivePlan = soloPlan.withoutTools
                    guard let fallbackJSON = try? env.protectedSettings(makeAccountSettings(nil)) else { return nil }
                    settingsArg = fallbackJSON
                }
            } else {
                guard let json = try? env.protectedSettings(makeAccountSettings(nil)) else { return nil }
                settingsArg = json
            }
        } else if !extraHasSettings {
            if needsSoloSettings {
                if let overlay = soloPlan.settingsOverlay,
                   let path = makeDefaultSettingsPath(overlay) {
                    settingsArg = path
                } else {
                    effectivePlan = soloPlan.withoutTools
                    settingsArg = makeDefaultSettingsPath(nil)
                }
            } else {
                settingsArg = makeDefaultSettingsPath(nil)
            }
        } else {
            if needsSoloSettings {
                effectivePlan = soloPlan.withoutTools
            }
            settingsArg = nil
        }

        let hasExtraPrompt = extraHasAppendSystemPrompt(extra, matchEqualsForm: effectivePlan.isActive)
        let cbmPromptEnabled = effectivePlan.isActive && effectivePlan.cbmEnabled
        let effectiveExtra = claudeExtraWithSoloCbmPrompt(extra, soloCbmEnabled: cbmPromptEnabled)
        return ClaudeSoloLaunch(
            soloPlan: effectivePlan,
            settingsArg: settingsArg,
            mcpArgs: claudeMcpArguments(mcp: mcp, extra: extra, soloPlan: effectivePlan),
            modelArgs: claudeModelArguments(localEndpoint: localEndpoint, storedModel: storedModel, soloPlan: effectivePlan),
            extraArgs: effectiveExtra,
            shouldAddDefaultAppendSystemPrompt: !hasExtraPrompt,
            cbmPromptEnabled: cbmPromptEnabled
        )
    }

    static func applySoloEnvironment(to env: inout [String: String], soloPlan: SoloExperiment.ClaudePlan) {
        for (k, v) in soloPlan.extraEnv { env[k] = v }
    }

    static func claudeSpawnCommand(exe: String, args: [String], prependPath: String?) -> String {
        let q = { (s: String) in "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let execPart = "exec \(exe) \(args.map(q).joined(separator: " "))"
        if let prependPath, !prependPath.isEmpty {
            return "export PATH=\(q(prependPath)):\"$PATH\"; \(execPart)"
        }
        return execPart
    }

    var transcriptURL: URL? {
        if claudeAccountID != nil {
            guard let id = accountConversationID, let store = accountStore, let c = store.conversation(id),
                  c.claudeAccountID == claudeAccountID else { return nil }
            return try? store.accountTranscript(c)
        }
        if codexModel != nil { return CodexBridge.transcript(for: claudeSession) }
        if copilotModel != nil { return CopilotBridge.transcript(for: claudeSession) }
        if mlxModel != nil { return LocalBridge.transcript(for: claudeSession) }
        if appleModel != nil { return AppleBridge.transcript(for: claudeSession) }
        return agyModel != nil ? AgyBridge.transcript(for: claudeSession) : Store.claudeTranscript(claudeSession, path: directory)
    }

    /// 這段對話用過的每一家的紀錄檔（換過模型就有好幾份），目前這家排第一、其他照最後修改時間新到舊；名字給分隔線用
    var allTranscripts: [(url: URL, name: String)] {
        if claudeAccountID != nil {
            guard let url = transcriptURL else { return [] }
            return [(url, Self.claudeModelName(url) ?? "Claude")]
        }
        let claude = Store.claudeTranscript(claudeSession, path: directory)
        let all: [(URL, String)] = [(claude, Self.claudeModelName(claude) ?? "Claude"), (AgyBridge.transcript(for: claudeSession), "Gemini（agy）"),
                                    (CodexBridge.transcript(for: claudeSession), "ChatGPT"), (CopilotBridge.transcript(for: claudeSession), "Copilot"),
                                    (LocalBridge.transcript(for: claudeSession), "本機模型"), (AppleBridge.transcript(for: claudeSession), "Apple 模型")]
        func mtime(_ u: URL) -> Date { (try? u.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast }
        let cur = transcriptURL
        return all.filter { $0.0 == cur || FileManager.default.fileExists(atPath: $0.0.path) }
            .sorted { a, b in a.0 == cur ? true : b.0 == cur ? false : mtime(a.0) > mtime(b.0) }
            .map { (url: $0.0, name: $0.1) }
    }

    /// Claude 紀錄裡第一個回答用的模型（claude-opus-5-5 → Opus 5.5）：分隔線寫「以下換成 Opus 5.5」；只讀開頭 1 MB
    static func claudeModelName(_ url: URL) -> String? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        guard let d = try? h.read(upToCount: 1_000_000), let s = String(data: d, encoding: .utf8) ?? String(data: d.prefix(through: d.lastIndex(of: 0x0a) ?? d.startIndex), encoding: .utf8),
              let r = s.range(of: #""model":"claude-([a-z]+)-([0-9-]+)""#, options: .regularExpression) else { return nil }
        let parts = s[r].dropFirst(16).dropLast().split(separator: "-")   // ["opus", "5", "5"]
        guard let fam = parts.first, parts.count > 1 else { return nil }
        let ver = parts.dropFirst().prefix { $0.count <= 2 }.joined(separator: ".")   // 去掉日期那段（20251001）
        return fam.prefix(1).uppercased() + fam.dropFirst() + (ver.isEmpty ? "" : " " + ver)
    }

    /// 解析本次啟動 agy 實際傳給 `--model` 的參數，於執行期最後一道防線將殘留的舊 Argon 轉成對應 Carbon。
    var resolvedAgyLaunchModel: String? {
        guard let m = agyModel else { return nil }
        let effectiveModel = AgyBridge.carbonModel(forLegacyArgon: m) ?? m
        let effectiveEffort = effectiveModel != m ? AgyBridge.sanitizedEffort(for: effectiveModel, effort: effort) : effort
        return AgyBridge.resolve(effectiveModel, effort: effectiveEffort)
    }

    @discardableResult
    func start() -> Bool {
        // wake、touch 與預熱入口只允許預設帳號。新帳號由實際送出啟動。
        guard claudeAccountID == nil else { return false }
        return startForDelivery()
    }

    private func startForDelivery() -> Bool {
        if let cid = accountConversationID, let c = accountStore?.conversation(cid),
           c.claudeAccountID != claudeAccountID { return false }
        if let id = claudeAccountID {
            do { try prepareAccount(id) }
            catch {
                if let block = error as? ClaudeBlock, block.pendingProbe || block.keepRunning {
                    onOutboxError?(block.errorDescription ?? "正在確認登入狀態")
                    return false
                }
                if isRunning { terminate() }
                emit(["type": "result", "is_error": true, "result": (error as? ClaudeBlock)?.errorDescription ?? "帳號檢查失敗"])
                return false
            }
        } else {
            accountEnvironment = nil
        }
        if steeringDrain != nil { return true } // 新訊息先收進 steeringWrites
        if isRunning, agy?.requiresRestart == true { terminate(reason: .agyErrorRestart) }
        if pendingSettingRestart { _ = restartForSettingChangeIfIdle(deferIfBusy: false) }
        guard !isRunning else { return input != nil || mlx != nil || apple != nil || (isRunningForTest == true && outgoingWriteForTest != nil) }
        awaitOldProcesses()
        let started = startNewProcess()
        if !started { recordLaunchMode(nil) }
        return started
    }

    /// 取消附註交給新的 agy。舊的可能剛退出、terminationHandler 還沒清掉它，要先把它手上的收回來；沒開成功就留著給下一次
    private func handOverAgyCancelled(to bridge: AgyBridge, launch: () -> Bool) -> Bool {
        if let old = agy {
            agyCancelled = AgyBridge.mergedCancelled(old.cancelled + agyCancelled)
            old.cancelled = []
        }
        bridge.cancelled = agyCancelled
        guard launch() else { return false }
        agyCancelled = []
        return true
    }

    /// 沙盒名冊沒記好就不啟動；找不到這段聊天室（沒接上清單、已經刪掉）就沒辦法記，也不啟動
    private func sandboxRegisterBlocker() -> String? {
        guard let store = accountStore, let chat = accountConversationID.flatMap({ store.conversation($0) }) else { return L("找不到這段聊天室，沒辦法記進沙盒名冊") }
        return store.sandboxRegister.blocker(chat)
    }

    private func startNewProcess() -> Bool {
        if let fake = fakeAgyForTest, let model = agyModel {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = [fake.script.path] + AgyBridge.arguments(model: model, mode: effectivePermissionMode, conversation: agyConversation)
            p.currentDirectoryURL = fake.script.deletingLastPathComponent()
            p.environment = ["PATH": "/usr/bin:/bin", "CODENV_COMPACT_DIR": directory]
            let bridge = AgyBridge(session: claudeSession, model: model, transcriptURL: fake.transcript)
            return handOverAgyCancelled(to: bridge) { launch(p, bridge: bridge) }
        }
        let generalDefault = Prefs.shared.permissionMode
        recordLaunchMode(permissionMode ?? effectivePermissionMode)
        // 沙盒只包得住 Claude：換成 Gemini、ChatGPT、Copilot、本機、Apple 時不要假裝有包（agy Sonnet 11/6）
        if sandboxed, agyModel != nil || codexModel != nil || copilotModel != nil || mlxModel != nil || appleModel != nil {
            emit(["type": "result", "subtype": "error_during_execution", "is_error": true, "result": L("沙盒目前只支援 Claude 模型。換回 Claude，或右鍵關掉「在沙盒裡跑」")])
            return false
        }
        let id = claudeSession.uuidString.lowercased()
        announcedName = nil      // 新的程序還沒聽過名字（Claude 下面用系統提示帶；其他家等第一則訊息附）
        announcedUnattended = false
        pendingSettingRestart = false
        currentTurnSawRateLimit = false
        currentTurnSawApiError = false
        // Gemini（agy）：另一套參數，沒有 --name、--debug-file、Artifact 這些 claude 才認得的
        if let m = agyModel {
            let effectiveModel = AgyBridge.carbonModel(forLegacyArgon: m) ?? m
            let effectiveEffort = effectiveModel != m ? AgyBridge.sanitizedEffort(for: effectiveModel, effort: effort) : effort
            if effectiveModel != m { agyModel = effectiveModel }
            if effectiveEffort != effort { effort = effectiveEffort }
            let run = AgyBridge.resolve(effectiveModel, effort: effectiveEffort)
            let args = AgyBridge.arguments(model: run, mode: effectivePermissionMode,
                                           conversation: agyConversation)
            // 系統說沒網路就先不開 agy（不然它會開瀏覽器登入頁）；只看已知狀態，不卡主執行緒。ChatPane 送出前已經擋過一次
            guard AgyBridge.enabled else { onExit?(-1, L("agy 功能是關著的（設定 ⌘ , → 對話 → agy）。打開前會先請你看一段 Google 的條款說明。")); return false }
            guard AgyBridge.canLaunchInCurrentInstance else {
                emit(["type": "result", "subtype": "error_during_execution", "is_error": true,
                      "result": L("測試模式未提供假 agy（--agy-bin），為避免開啟真實登入流程，已停止啟動。")])
                return false
            }
            guard AgyNet.quickOK else { onExit?(-1, AgyNet.offlineMessage); return false }
            let b = AgyBridge(session: claudeSession, model: run)
            let agyEnvironment = AgyBridge.testEnvironment()
            if handOverAgyCancelled(to: b, launch: { spawn(AgyBridge.executable, args, env: agyEnvironment, bridge: b) }) {
                agyProcessStarts += 1
                AgyBridge.recordTestProbe(["event": "process_started", "conversation": claudeSession.uuidString.lowercased(), "starts": agyProcessStarts])
                let pIdentifier = process?.processIdentifier ?? 0
                EventLog.log("聊天程序", "\(convTag)：已啟動（pid \(pIdentifier)）")
                return true
            } else {
                EventLog.log("聊天程序", "\(convTag)：啟動失敗")
                return false
            }
        }
        // ChatGPT（codex app-server）：一直開著，訊息、權限都走 JSON-RPC
        if let m = codexModel {
            guard !CommandLine.arguments.contains("--state-dir") || CodexBridge.testExecutable != nil else {
                emit(["type": "result", "subtype": "error_during_execution", "is_error": true,
                      "result": L("測試模式未提供假 Codex（--codex-bin），已停止啟動。")])
                return false
            }
            let b = CodexBridge(session: claudeSession, directory: directory, model: m)
            b.mode = permissionMode ?? Prefs.shared.permissionMode
            b.effort = effort
            b.send = { [weak self] in self?.rawWrite($0) }
            b.emit = { [weak self] in self?.emit($0) }
            b.onStartupFailure = { [weak self] in self?.terminate(reason: .other) }
            if spawn(CodexBridge.executable, ["app-server"], env: [:], bridge: nil) {
                codex = b
                b.start()
                let pIdentifier = process?.processIdentifier ?? 0
                EventLog.log("聊天程序", "\(convTag)：已啟動（pid \(pIdentifier)）")
                return true
            } else {
                EventLog.log("聊天程序", "\(convTag)：啟動失敗")
                return false
            }
        }
        // 本機模型（MLX 或外部 OpenAI 相容伺服器）：沒有程序，LocalBridge 自己發 HTTP、自己做工具（外部模型不帶工具）
        if let m = mlxModel {
            let effectiveID: String
            if ExternalModelServer.isExternalModelID(m) {
                // 外部伺服器模型不查 mlx 快取，不在清單時亦保留原 id 不自動換
                effectiveID = m
            } else {
                guard let selected = LocalBridge.resolveAvailableModel(m) else {
                    emit(["type": "result", "subtype": "error_during_execution", "is_error": true,
                          "result": L("本機沒有可啟動的快取模型")])
                    return false
                }
                if selected.id != m {
                    mlxModel = selected.id
                    EventLog.log("本機模型", "\(convTag)：\(LocalBridge.name(m)) 不在可用快取，改用 \(selected.name)")
                }
                effectiveID = selected.id
            }
            let b = LocalBridge(session: claudeSession, directory: directory, model: effectiveID)
            b.mode = permissionMode ?? Prefs.shared.permissionMode
            b.effort = effort
            b.chatName = { [weak self] in self?.nameProvider?() }
            b.emit = { [weak self] in self?.emit($0) }
            mlx = b
            resetExitLogGuardForNewRun()
            b.start()
            EventLog.log("聊天程序", "\(convTag)：已啟動")
            return true
        }
        // Apple 內建的模型：一樣沒有程序，AppleBridge 直接呼叫系統的 Foundation Models
        if appleModel != nil {
            let b = AppleBridge(session: claudeSession, directory: directory)
            b.chatName = { [weak self] in self?.nameProvider?() }
            b.emit = { [weak self] in self?.emit($0) }
            apple = b
            resetExitLogGuardForNewRun()
            b.start()
            EventLog.log("聊天程序", "\(convTag)：已啟動")
            return true
        }
        // GitHub Copilot（copilot --acp）：跟 codex 一樣一直開著；模型、強度只能開的時候帶
        if let m = copilotModel {
            guard !CommandLine.arguments.contains("--state-dir") || CopilotBridge.testExecutable != nil else {
                emit(["type": "result", "subtype": "error_during_execution", "is_error": true,
                      "result": L("測試模式未提供假 Copilot（--copilot-bin），已停止啟動。")])
                return false
            }
            let b = CopilotBridge(session: claudeSession, directory: directory, model: m)
            b.mode = effectivePermissionMode
            b.send = { [weak self] in self?.rawWrite($0) }
            b.emit = { [weak self] in self?.emit($0) }
            b.onStartupFailure = { [weak self] in self?.terminate(reason: .other) }
            if spawn(CopilotBridge.executable, CopilotBridge.arguments(model: m, effort: effort), env: [:], bridge: nil) {
                copilot = b
                b.start()
                let pIdentifier = process?.processIdentifier ?? 0
                EventLog.log("聊天程序", "\(convTag)：已啟動（pid \(pIdentifier)）")
                return true
            } else {
                EventLog.log("聊天程序", "\(convTag)：啟動失敗")
                return false
            }
        }
        let extra = Self.claudeExtraArguments(Self.extraArgs, permissionMode: permissionMode)
        let rawSoloPlan = SoloExperiment.buildClaudePlan(
            isCommander: isCommanderChatProvider?() ?? false,
            isSoloMode: isSoloCommanderProvider?() ?? false,
            hasLocalEndpoint: localEndpoint != nil,
            extraArgs: extra,
            conversationID: conversationTag ?? id,
            workingDirectory: directory
        )
        let protectsSharedMemory = Prefs.shared.childMemoryWriteGuard && !(isCommanderChatProvider?() ?? false)
        let mcp = mcpProvider?() ?? .full
        guard let launch = Self.prepareClaudeSoloLaunch(
            accountEnvironment: accountEnvironment,
            mcp: mcp,
            localEndpoint: localEndpoint,
            storedModel: model,
            extra: extra,
            soloPlan: rawSoloPlan,
            makeAccountSettings: { Self.accountSettings(soloOverlay: $0) },
            makeDefaultSettingsPath: { overlay in
                Self.claudeSettingsPath(
                    conversationID: conversationTag ?? id,
                    compactGuard: Prefs.shared.compactGuard && localEndpoint == nil,
                    protectSharedMemory: protectsSharedMemory,
                    sendMessagePrewake: localEndpoint == nil,
                    soloOverlay: overlay
                )
            }
        ) else { return false }
        let soloPlan = launch.soloPlan
        var args = ["-p", "--input-format", "stream-json", "--output-format", "stream-json",
                    "--include-partial-messages", "--verbose", "--permission-prompt-tool", "stdio",
                    "--replay-user-messages"]   // Claude 真的讀進訊息時會回送一份：排隊中的訊息靠這個知道什麼時候被讀到
        let suggest = Prefs.shared.promptSuggestions && localEndpoint == nil
        if suggest { args += ["--prompt-suggestions"] }
        if Prefs.shared.claudeInChrome, localEndpoint == nil, mcp.allowsChrome, !extra.contains("--no-chrome") { args += ["--chrome"] }
        // 精簡／不載入 MCP：測試用 --chat-args 自己給了 MCP 參數就不再加；單聊天室實驗另加 cbm --mcp-config
        args += launch.mcpArgs
        // 接手：新的 id 等新紀錄真的寫出來才換上（confirmForkIfReady）；在那之前結束就還是原本那段，下次再分叉一次
        var forked: UUID?
        if let old = forkFrom {
            let new = UUID()
            args += ["--session-id", new.uuidString.lowercased(), "--fork-session", "--resume", old.uuidString.lowercased()]
            forked = new
        } else {
            let resume = claudeAccountID != nil ? accountResume : Store.claudeHasSession(claudeSession, path: directory)
            if !resume, claudeAccountID == nil, let cid = accountConversationID,
               let c = accountStore?.conversation(cid), c.claudeSession == claudeSession,
               c.claudeHistoryExpected == true {
                onOutboxError?("切回預設帳號的歷史已遺失，已停止開新對話")
                return false
            }
            args += resume ? ["--resume", id] : ["--session-id", id]
        }
        args += launch.modelArgs
        if let effort, Effort.order.contains(effort) { args += ["--effort", effort] }
        let shownName = nameProvider?()?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !shownName.isEmpty, !extra.contains("--name") { args += ["--name", shownName] }
        // 名字也放進系統提示（不進紀錄檔、不會出現在泡泡）：--resume 也每次重帶；改名後改在下一則訊息附一行
        let role = roleProvider?()?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if launch.shouldAddDefaultAppendSystemPrompt {
            let unattendedCtrl = UnattendedModeController.shared
            let note = Self.appendSystemPromptText(
                shownName: shownName,
                topic: currentTopic,
                role: role,
                protectsSharedMemory: protectsSharedMemory,
                unattendedNote: UnattendedModeStore.startupSystemPromptNote(mode: unattendedCtrl.mode, stateFilePath: unattendedCtrl.stateFile.path),
                soloCbmEnabled: launch.cbmPromptEnabled
            )
            args += ["--append-system-prompt", note]
            announcedUnattended = true
            if !shownName.isEmpty { announcedName = Self.nameKey(shownName, currentTopic) }
        }
        // 除錯紀錄（設定裡打開）：一個 claude 一個檔，查 MCP 斷線等問題用
        if claudeAccountID == nil, Prefs.shared.claudeDebugLog, !extra.contains("--debug-file"), let f = Self.debugLogPath(name: shownName.isEmpty ? String(id.prefix(8)) : shownName) {
            args += ["--debug-file", f]
        }
        if permissionMode == nil {
            let flags = extra.indices.filter { extra[$0] == "--permission-mode" || extra[$0].hasPrefix("--permission-mode=") }
            if let i = flags.first {
                // 重複或缺值時無法判定實際模式，保留無法排名的值，禁止自動補送。
                let mode = extra[i] == "--permission-mode"
                    ? (i + 1 < extra.count ? extra[i + 1] : "")
                    : String(extra[i].dropFirst("--permission-mode=".count))
                recordLaunchMode(flags.count == 1 ? mode : "")
            }
        }
        args += Self.claudePermissionArguments(permissionMode: permissionMode, generalDefault: generalDefault, extraArgs: extra)
        // 每段對話獨立帶 --settings：compact-guard hooks、sendmessage-prewake hooks、本聊天室的共用記憶限制、單聊天室實驗配件，或合併。
        if let settingsArg = launch.settingsArg {
            args += ["--settings", settingsArg]
        }
        args += launch.extraArgs
        var env: [String: String] = [:]
        if let local = localEndpoint {
            // 位址不合規定（http 連到非本機）：不啟動，金鑰和對話不會明文送出去（設定頁的紅字說明原因）
            if let why = local.addressProblem {
                emit(["type": "result", "subtype": "error_during_execution", "is_error": true, "result": L("「\(local.name)」沒有啟動：") + why])
                return false
            }
            // 本機模型：改連使用者自己的伺服器（要講 Anthropic Messages API 的格式）
            env["ANTHROPIC_BASE_URL"] = local.baseURL
            // 金鑰在鑰匙圈：背景讀、最多等 2 秒（授權框是模態的，不能卡住開聊天室）；拒絕或還在等授權時明確報錯，不能偷偷改用假的 "local"
            var secret = local.token
            if secret.isEmpty {
                switch KeyVault.readBounded(local.secretService) {
                case .value(let v): secret = v
                case .missing: break                        // 這個伺服器沒設金鑰（不需要）
                case .denied(let code):
                    let why = code == -25308
                        ? L("目前不允許跳出授權框（需要 codenv 在前景時才能授權）。請把 codenv 切到前景再送一次，並在授權框按「永遠允許」。")
                        : L("你拒絕了授權。要用的話，到設定的「金鑰」分頁重新貼一次，或下次跳出授權框時按「永遠允許」。")
                    emit(["type": "result", "subtype": "error_during_execution", "is_error": true, "result": L("codenv 讀不到鑰匙圈的「\(local.name)」金鑰：") + why])
                    return false
                case .pending:
                    emit(["type": "result", "subtype": "error_during_execution", "is_error": true, "result": L("codenv 正在等你在鑰匙圈的授權框（讀取「\(local.name)」金鑰）按「永遠允許」。按完之後再送一次。")])
                    return false
                case .failed(let code):
                    emit(["type": "result", "subtype": "error_during_execution", "is_error": true, "result": L("codenv 讀鑰匙圈的「\(local.name)」金鑰失敗（錯誤碼 \(code)）。")])
                    return false
                }
            }
            env["ANTHROPIC_AUTH_TOKEN"] = secret.isEmpty ? "local" : secret
        }
        // -p 模式預設不給建議，要用環境變數打開
        if suggest { env["CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION"] = "true" }
        // Artifact（發布網頁到 claude.ai/artifact）在 -p 模式預設關著（sdk_default_off），終端機才有；這個變數打開它
        if Prefs.shared.artifacts, localEndpoint == nil { env["CLAUDE_CODE_ARTIFACT"] = "1" }
        // 自動壓縮的門檻（⌘ , 對話頁「自動壓縮上下文」；要能自己調，預設 640K）
        env["CLAUDE_CODE_AUTO_COMPACT_WINDOW"] = String(Prefs.shared.cloudCompactTokens)
        Self.applySoloEnvironment(to: &env, soloPlan: soloPlan)
        // 沙盒：nono 擋掉鑰匙圈，登入權杖由這裡（沙盒外）取出、用環境變數帶進去
        var wrap: [String]? = nil
        // 本機模型（自己的伺服器）不包沙盒：不要假裝有包，直接說
        if sandboxed, localEndpoint != nil {
            emit(["type": "result", "subtype": "error_during_execution", "is_error": true, "result": L("沙盒目前不支援本機模型。換回 Claude 模型，或右鍵關掉「在沙盒裡跑」")])
            return false
        }
        if sandboxed, let why = sandboxRegisterBlocker() {
            emit(["type": "result", "subtype": "error_during_execution", "is_error": true, "result": L("沙盒沒有啟動：") + why])
            EventLog.log("聊天程序", "\(convTag)：沙盒沒有啟動（沙盒名冊沒寫成）")
            return false
        }
        if sandboxed {
            switch NonoSandbox.prepare(directory: directory) {
            case .failure(let why):
                emit(["type": "result", "subtype": "error_during_execution", "is_error": true, "result": L("沙盒沒有啟動：") + why.description])
                EventLog.log("聊天程序", "\(convTag)：沙盒沒有啟動（\(why.description)）")
                return false
            case .success(let s):
                wrap = s.prefix
                env.merge(s.env) { $1 }
                // 沙盒讀不到 codenv 資料夾，也就拿不到正式 token：發一把只屬於這段聊天室的 token（程序結束作廢），身分由伺服器綁定
                if let t = conversationTag, UUID(uuidString: t) != nil,
                   let tok = BrowserServer.shared.issueScopedToken(conv: t), !BrowserServer.shared.socketPath.isEmpty {
                    env["CODENV_SCOPED_TOKEN"] = tok
                    env["CODENV_SOCKET"] = BrowserServer.shared.socketPath
                } else {
                    emit(["type": "result", "subtype": "error_during_execution", "is_error": true, "result": L("沙盒沒有啟動：codenv 的控制通道還沒準備好，沒辦法發沙盒專用的 token")])
                    return false
                }
                EventLog.log("聊天程序", "\(convTag)：用 nono 沙盒啟動（\(s.longLived ? "長效權杖" : "暫用目前的登入權杖")）")
            }
        }
        pendingName = nil
        guard spawn("claude", args, env: env, bridge: nil, wrap: wrap, prependPath: soloPlan.prependPath) else {
            EventLog.log("聊天程序", "\(convTag)：啟動失敗")
            return false
        }
        pendingFork = forked
        // initialize 寫入成功代表 Claude 真的接受控制，才記已啟動；失敗就記啟動失敗加代碼
        if write(["type": "control_request", "request_id": UUID().uuidString, "request": ["subtype": "initialize"]]) {
            setPeerDeliveryShowsHeldMessages()
            let pIdentifier = process?.processIdentifier ?? 0
            EventLog.log("聊天程序", "\(convTag)：已啟動（pid \(pIdentifier)）")
            return true
        } else {
            let code = process?.isRunning == false ? process!.terminationStatus : -1      // 還沒結束時讀 terminationStatus 會丟例外讓 App 當掉
            EventLog.log("聊天程序", "\(convTag)：啟動失敗（代碼 \(code)）")
            return false
        }
    }

    /// 開程序：用登入 shell 找（PATH 跟平常一樣），exec 之後就是 claude（或 agy）本人。env 是要另外加的
    private func spawn(_ command: String, _ args: [String], env extra: [String: String], bridge: AgyBridge?, wrap: [String]? = nil, prependPath: String? = nil) -> Bool {
        let q = { (s: String) in "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        // 測試（--state-dir 才有用）：--chat-claude <路徑> 把聊天室的 claude 換成假的，看它收到什麼
        var exe = command == "claude" ? (Self.testClaude.map(q) ?? command) : q(command)
        if let wrap { exe = wrap.map(q).joined(separator: " ") + " " + exe }
        p.arguments = ["-l", "-c", Self.claudeSpawnCommand(exe: exe, args: args, prependPath: prependPath)]
        p.currentDirectoryURL = URL(fileURLWithPath: directory)
        if let fakeCLIForTest {
            p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            p.arguments = [fakeCLIForTest.path] + args
            p.environment = ["PATH": "/usr/bin:/bin"]
            return launch(p, bridge: bridge)
        }
        // 單元測試沒接假程式就走到這裡：真的 claude／agy／codex／copilot 會花額度、動到真的登入，一律不開
        if ClaudeTestRoots.unitRoot != nil {
            Self.onRealEngineInUnitTest?(command)
            return false
        }
        var env: [String: String] = [:]
        for kv in Workspace.environment() {
            if let i = kv.firstIndex(of: "=") { env[String(kv[..<i])] = String(kv[kv.index(after: i)...]) }
        }
        if let t = conversationTag { env["CODENV_CONVERSATION"] = t }
        // 所有子程序引擎（Claude／Agy／Codex／Copilot）統一帶無人看管狀態檔路徑（絕不影響權限邊界）
        env["CODENV_UNATTENDED_FILE"] = UnattendedModeController.shared.stateFile.path
        // 隔離測試的假 Claude 也要寫到 --claude-home 指定的暫存紀錄資料夾。
        if Self.testClaude != nil {
            env["AI_WORKBENCH_TEST_CWD"] = directory
            if let i = CommandLine.arguments.firstIndex(of: "--claude-home"),
               i + 1 < CommandLine.arguments.count {
                env["CLAUDE_CONFIG_DIR"] = CommandLine.arguments[i + 1]
            }
        }
        env.merge(extra) { $1 }
        if let prependPath, !prependPath.isEmpty {
            let current = env["PATH"] ?? ""
            env["PATH"] = current.isEmpty ? prependPath : "\(prependPath):\(current)"
        }
        if ClaudeEnvironment.testing && command == "claude" && accountEnvironment == nil {
            guard let cli = ClaudeEnvironment.cli else { return false }
            p.executableURL = URL(fileURLWithPath: cli)
            p.arguments = args
        }
        if let accountEnvironment, claudeAccountID != nil {
            p.executableURL = URL(fileURLWithPath: accountEnvironment.executable)
            p.arguments = args
            env = accountEnvironment.variables(adding: env, prependingPath: prependPath)
        }
        p.environment = env
        return launch(p, bridge: bridge)
    }

    private func launch(_ p: Process, bridge: AgyBridge?) -> Bool {
        // 新程序開始：前一個程序留下的半行輸出和 stderr 不能黏到新程序的第一行
        buffer = LineBuffer()
        stderrTail = ""
        let inPipe = Pipe(), outPipe = Pipe(), errPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = errPipe
        let outputEnded = DispatchSemaphore(value: 0)
        // 讀到空的＝對方關了：把 handler 拿掉，不然格子關掉或程序換掉之後它會一直空轉
        outPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            if d.isEmpty {
                h.readabilityHandler = nil
                DispatchQueue.main.async { if let self, self.process === p { self.finishOutput() } }
                outputEnded.signal()
                return
            }
            // 只收「現在這個程序」的輸出：舊程序被 terminate 之後、管線還沒 EOF 前晚到的輸出不能混進新的對話
            DispatchQueue.main.async { guard let self, self.process === p else { return }; self.received(d) }
        }
        errPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; return }
            let s = String(decoding: d, as: UTF8.self)
            DispatchQueue.main.async {
                guard let self, self.process === p else { return }
                self.stderrTail = String((self.stderrTail + s).suffix(2000))
            }
        }
        p.terminationHandler = { [weak self] proc in
            // 「結束了」可能比最後一段輸出先到，先收尾的話那段會被當成舊程序的丟掉：等輸出讀完再收尾。
            // 它留下的子程序可能一直握著輸出，所以最多等 0.3 秒
            _ = outputEnded.wait(timeout: .now() + 0.3)
            DispatchQueue.main.async {
                guard let self, self.process === proc else { return }
                self.finishOutput()
                guard self.process === proc else { return }      // 最後一行可能讓這格自己關掉或重開程序
                self.recordAccountHistory()
                let unfinishedAgyTurn = proc.terminationStatus == 15 ? nil
                    : self.agy?.processExitFailure(code: proc.terminationStatus, stderr: self.stderrTail)
                let unfinishedCodexTurn = proc.terminationStatus == 15 ? nil
                    : self.codex?.processExitFailure(code: proc.terminationStatus, stderr: self.stderrTail)
                if let t = self.conversationTag { BrowserServer.shared.revokeScopedTokens(conv: t) }
                outPipe.fileHandleForReading.readabilityHandler = nil
                errPipe.fileHandleForReading.readabilityHandler = nil
                let exitReason = Self.naturalExitReason(
                    pendingReason: self.pendingExitReason,
                    terminationReason: proc.terminationReason,
                    terminationStatus: proc.terminationStatus
                )
                _ = self.handleProcessTerminationLogIfCurrent(
                    process: proc,
                    pid: proc.processIdentifier,
                    reason: exitReason
                )
                AgyBridge.recordTestProbe(["event": "process_exit", "conversation": self.claudeSession.uuidString.lowercased(),
                                           "status": proc.terminationStatus, "starts": self.agyProcessStarts])
                self.cancelAgyRetry()
                self.process = nil
                self.input = nil
                self.agy = nil
                self.codex = nil
                self.copilot = nil
                self.pending.removeAll()
                self.heldPeerMessages.removeAll()
                self.peerDeliveryRequests.removeAll()
                self.heldDecisionRequests.removeAll()
                self.bypassRejected = false
                self.modeRequest = nil
                self.resetBackgroundFollowUp()
                self.recordLaunchMode(nil)
                if self.pendingPermissionMode != nil {
                    self.pendingPermissionMode = nil
                    self.onPendingPermissionMode?(nil)
                }
                self.inActiveTurn = false
                self.pendingSettingRestart = false
                let callbacks = self.settingRequests.values
                self.settingRequests.removeAll()
                callbacks.forEach { $0(false) }
                let mcpCallbacks = self.mcpRequests.values
                self.mcpRequests.removeAll()
                mcpCallbacks.forEach { $0(nil) }
                let wasInTurn = self.status != .idle
                let wasAlreadyIdle = self.status == .idle
                self.shutdownDisconnected()
                self.pendingFork = nil
                self.status = .idle
                if wasInTurn {
                    self.lastTurnEndedWithError = true
                    self.currentTurnSawRateLimit = false
                    self.currentTurnSawApiError = false
                    self.onAbnormalTurnEnded?()
                }
                if wasAlreadyIdle { self.onStatus?(.idle) }
                let lost = self.unacked
                self.unacked.removeAll()
                if !lost.isEmpty { self.onLost?(lost) }
                for m in lost { self.resolveDelivery(m.uuid, acknowledged: false) }
                if let unfinishedAgyTurn { self.emit(unfinishedAgyTurn) }
                if let unfinishedCodexTurn { self.emit(unfinishedCodexTurn) }
                self.onExit?(proc.terminationStatus, self.stderrTail)
            }
        }
        do { try p.run() } catch {
            onExit?(-1, L("開不了 \(bridge == nil ? "claude" : "agy")：\(error.localizedDescription)"))
            return false
        }
        // Foundation 的 Process 自己就把子程序放進「以它 pid 為編號」的獨立群組（父程序事後 setpgid 會 EACCES，實測）。
        // 只有確認群組真的是它自己的、而且不是 codenv 的群組時才記下來，之後 killpg 只殺這個 session 自己的程序樹
        let pid = p.processIdentifier
        if pid > 1, getpgid(pid) == pid, pid != getpgrp() {
            processGroupID = pid
        } else {
            processGroupID = nil
            EventLog.log("聊天程序", "\(convTag)：子程序不在獨立程序群組（pid \(pid)），只能結束主程序")
        }
        process = p
        resetExitLogGuardForNewRun(for: p)
        input = inPipe.fileHandleForWriting
        writeQueue = DispatchQueue(label: "codenv.chat.stdin")
        writeGate = WriteGate()
        agy = bridge
        return true
    }

    /// 送出使用者的訊息（文字＋圖片 PNG/JPEG）。uuid 用來對回 Claude 讀進去的那份回送；
    /// now：Claude 還在做的話叫它停下目前這一步、先讀這則（終端機的 ⌃ Enter）
    /// outboxAlreadyPersisted：派工 Step 1 已先落盤 outbox，略過二次 append 避開 fileWriteFileExists。
    /// onBeforeWrite：Step 3b 送出邊界（落盤 sending）在寫入任何位元組至引擎之前呼叫；回傳 false 時中止送出。
    @discardableResult
    func send(
        text: String,
        images: [(data: Data, mediaType: String)],
        uuid: String,
        now: Bool = false,
        displayText: String? = nil,
        quotes: [MessageQuote] = [],
        filePaths: [String] = [],
        imageDrafts: [DraftPersistence.Image] = [],
        deliveryTimeout: TimeInterval? = 60,
        onDelivery: ((Bool) -> Void)? = nil,
        outboxAlreadyPersisted: Bool = false,
        preassembledWireText: String? = nil,
        preassembledNameNoteKey: String? = nil,
        onBeforeWrite: (() -> Bool)? = nil
    ) -> Bool {
        fallbackGeneration = UUID()
        confirmedQuota = false
        guard startForDelivery() else { return false }
        let uuid = uuid.lowercased()   // 寄件匣、unacked、回送比對、插話一律小寫（呼叫端現在都給小寫，這裡保險）
        let wasBusy = status != .idle
        // 聊天室名稱：模型還不知道這個名字（第一則、或剛改名）才在後面附一行，之後不重複。
        // 開程序時 Claude 已用系統提示帶過（start 會記 announcedName）；斜線指令後面不能接字；Apple 和本機模型每次組系統提示時直接帶名字
        let original = text
        var text = preassembledWireText ?? text
        let nameNote: (note: String, name: String)?
        var attachedUnattendedNote = false
        if preassembledWireText != nil {
            nameNote = nil
        } else {
            nameNote = text.hasPrefix("/") || appleModel != nil || mlxModel != nil ? nil : pendingNameNote()
            if let n = nameNote { text += "\n\n" + n.note }
            if !announcedUnattended, !text.hasPrefix("/"), appleModel == nil, mlxModel == nil {
                let unattendedCtrl = UnattendedModeController.shared
                if unattendedCtrl.mode == .unattended {
                    text += "\n\n" + UnattendedModeStore.startupSystemPromptNote(mode: unattendedCtrl.mode, stateFilePath: unattendedCtrl.stateFile.path)
                    attachedUnattendedNote = true
                }
            }
        }
        var content: [[String: Any]] = images.map {
            ["type": "image", "source": ["type": "base64", "media_type": $0.mediaType, "data": $0.data.base64EncodedString()]]
        }
        if !text.isEmpty { content.append(["type": "text", "text": text]) }
        guard !content.isEmpty else { return false }
        if !outboxAlreadyPersisted {
            do {
                // 先保存送出快照，再交給任何後端；讀不懂既有寄件匣時 append 會拋錯，不能覆蓋原檔。
                // 沒有寄件匣（沒有對話編號的格子）：照舊直接送，不要整個聊天室送不出去（agy Sonnet 11/6）
                if let outboxPersistence {
                    do {
                        try outboxPersistence.append(id: uuid, text: displayText ?? original, wireText: text, quotes: quotes,
                                                     filePaths: filePaths, images: images, transcriptURLs: allTranscripts.map(\.url), imageDrafts: imageDrafts)
                    } catch where outboxPersistence.isUnreadable {
                        // 既有寄件匣讀不懂（壞檔、資料夾搬家後路徑對不上）：原檔改名留著，開新的一份再存，不卡死送出
                        try outboxPersistence.quarantine()
                        onOutboxError?(L("舊的寄件匣讀不懂，已改名保留（outbox 資料夾裡的 .bad 檔），這則照常送出。"))
                        try outboxPersistence.append(id: uuid, text: displayText ?? original, wireText: text, quotes: quotes,
                                                     filePaths: filePaths, images: images, transcriptURLs: allTranscripts.map(\.url), imageDrafts: imageDrafts)
                    }
                }
            } catch {
                onOutboxError?(L("寄件匣存不進去，這則沒有送出。輸入已保留，請檢查磁碟或權限後再試。"))
                return false
            }
        }
        // Step 3b：在寫入任何位元組給引擎前落盤送出邊界；失敗表示尚未送出，直接中止交由呼叫端回滾。
        if let onBeforeWrite, !onBeforeWrite() {
            return false
        }
        if claudeAccountID != nil {
            guard let cid = accountConversationID, let store = accountStore,
                  let current = store.conversation(cid), current.claudeAccountID == claudeAccountID,
                  current.claudeSession == claudeSession, current.sandbox != true else {
                onOutboxError?("未能保存或確認帳號綁定，訊息未送出")
                return false
            }
        }
        // 本機／Apple 會在 write 裡同步回送，必須先登記，不能在回送後才加入 unacked。
        unacked.append((uuid: uuid.lowercased(), text: displayText ?? original, images: images, quotes: quotes))
        if let onDelivery {
            deliveryCallbacks[uuid] = onDelivery
            // commander --wait 不為仍在佇列的訊息設定期限；它從收到 isReplay（真正開工）才開始計時。
            if let deliveryTimeout {
                let deadline = max(1, min(1800, deliveryTimeout))
                DispatchQueue.main.asyncAfter(deadline: .now() + deadline) { [weak self] in self?.resolveDelivery(uuid, acknowledged: false) }
            }
        }
        AgyBridge.recordTestProbe(["event": "send_accepted", "conversation": claudeSession.uuidString.lowercased(), "uuid": uuid,
                                   "text": displayText ?? original, "queuedAtSend": wasBusy])
        // 正在等權限回答（waiting）時排隊送一則：維持 waiting，不要蓋成 working（agy Argon 11/6）
        let wasInTurn = inActiveTurn
        inActiveTurn = true
        if pending.isEmpty && heldPeerMessages.isEmpty { status = .working }
        let event: [String: Any] = ["type": "user", "uuid": uuid, "message": ["role": "user", "content": content]]
        // 插話由新程序送，不能先寫進舊 agy。
        let steering = now && wasBusy && steerAgy(uuid, newMessage: event)
        if now && agyModel != nil && !steering { onAgySteerFailed?() }
        guard steering || write(event) else {
            unacked.removeAll { $0.uuid == uuid.lowercased() }
            deliveryCallbacks[uuid] = nil   // 同步失敗由 send 的 false 回傳處理，不再呼叫通知。
            inActiveTurn = wasInTurn
            if !wasBusy { status = (pending.isEmpty && heldPeerMessages.isEmpty) ? .idle : .waiting }
            // 管線可能只寫入一部分，保留磁碟快照，下次仍需對照紀錄。
            emit(["type": "result", "subtype": "error_during_execution", "is_error": true, "result": L("訊息沒有送到（Claude 剛好結束了），請再送一次。")])
            return false
        }
        if preassembledWireText != nil {
            if let key = preassembledNameNoteKey { announcedName = key }
        } else if let n = nameNote {
            announcedName = n.name
        }
        if attachedUnattendedNote { announcedUnattended = true }
        // ⌃ Enter：不看 status 決定送不送（它可能慢一拍，以為閒著就只會排隊）；真的閒著 claude 會回 nothing_waiting，沒影響。
        // 本來就閒著的不重試（訊息會直接被讀，只是要等幾秒才回送）
        if now && agyModel == nil { sendNow(uuid, tries: wasBusy ? 0 : 5) }
        return true
    }

    // MARK: 改名同步

    /// 使用者在 codenv 裡改了聊天室名字：正在跑的 claude 也改 session 名字（等於在聊天室打 /rename，登錄檔 sessions/<pid>.json 的 name 會變，
    /// ListAgents 和別的聊天室看到的名字跟著變）。/rename 是 claude 本地處理的：不花模型回合、不花錢。
    /// 它的回應（一則合成的 assistant 和 result）不交給畫面；Claude 正在做事就等這一輪結束；沒在跑的下次啟動時用 --name 帶
    private var pendingName: String?
    private var silentRenames = 0
    func syncName(_ name: String) {
        guard process?.isRunning == true, agy == nil, codex == nil, copilot == nil, mlx == nil, apple == nil else { return }
        let n = name.components(separatedBy: .newlines).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty else { return }
        if status != .idle { pendingName = n; return }
        sendRename(n)
    }
    private func sendRename(_ n: String) {
        pendingName = nil
        silentRenames += 1
        // 萬一 claude 沒回 result（出錯、被停掉）：幾秒後計數歸零，不會一直卡在「要吃掉下一則」
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in self?.silentRenames = 0 }
        write(["type": "user", "message": ["role": "user", "content": [["type": "text", "text": "/rename " + n]]]])
    }
    /// 這行是 /rename 的回應嗎（是就吃掉）。回傳 true＝不交給畫面。
    /// 只吃內容是「Session renamed to…」的那幾種：不是它的（例如這時剛好有別的回覆）照常交給畫面，不會吞到正常訊息
    private func swallowRename(_ obj: [String: Any]) -> Bool {
        guard silentRenames > 0 else { return false }
        func textOf(_ c: Any?) -> String { (c as? String) ?? ((c as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined()) ?? "" }
        switch obj["type"] as? String {
        case "assistant":
            return textOf((obj["message"] as? [String: Any])?["content"]).hasPrefix("Session renamed to")
        case "result":
            guard (obj["result"] as? String ?? "").hasPrefix("Session renamed to") else { return false }
            silentRenames = max(0, silentRenames - 1)
            return true
        case "user":
            let t = textOf((obj["message"] as? [String: Any])?["content"])
            return t.contains("<command-name>/rename") || t.contains("<local-command-stdout>Session renamed to") || t.hasPrefix("/rename ")
        default: return false
        }
    }

    /// 插話要求：request_id → (訊息 uuid, 試了幾次)
    private var sendNowRequests: [String: (uuid: String, tries: Int)] = [:]
    /// Claude 已經讀進去的訊息（回送過的）
    private var taken: Set<String> = []

    /// 排隊中的訊息馬上送進去：停下目前這一步（不是整個停止），Claude 接著讀這則
    func sendNow(_ uuid: String, tries: Int = 0) {
        if let codex { codex.steer(uuid); return }
        if let copilot { copilot.steer(uuid); return }
        if let mlx { mlx.steer(uuid); return }
        if let apple { apple.steer(uuid); return }
        let uuid = uuid.lowercased()
        if agyModel != nil {
            if !isRunning || taken.contains(uuid) || !steerAgy(uuid) { onAgySteerFailed?() }
            return
        }
        guard isRunning, !taken.contains(uuid) else { return }
        let id = UUID().uuidString
        sendNowRequests[id] = (uuid, tries)
        write(["type": "control_request", "request_id": id, "request": ["subtype": "interrupt", "send_now": true, "message_uuid": uuid]])
    }

    private func cancelAgyRetry(_ key: String? = nil) {
        let keys = key.map { [$0] } ?? Array(Set(agyRetryWorkItems.keys).union(agyRetryGenerations.keys))
        for k in keys {
            agyRetryWorkItems.removeValue(forKey: k)?.cancel()
            agyRetryGenerations.removeValue(forKey: k)
        }
        if key == nil {
            agy?.cancelRetryWait()
            agyDeferredUserWrites.removeAll()
        }
    }

    private func scheduleAgyRetry(_ bridge: AgyBridge, _ retry: (key: String, event: [String: Any], attempt: Int, delay: TimeInterval)) {
        cancelAgyRetry(retry.key)
        // UUID avoids reusing a generation after cleanup; an already-enqueued cancelled callback cannot match a newer retry.
        let generation = UUID()
        let item = RetryPolicy.schedule(after: retry.delay) { [weak self, weak bridge] in
            guard let self, let bridge, self.agy === bridge, self.process?.isRunning == true,
                  self.agyRetryGenerations[retry.key] == generation else { return }
            self.agyRetryWorkItems[retry.key] = nil
            if !self.write(retry.event) {
                self.emit(["type": "result", "subtype": "error_during_execution", "is_error": true,
                           "result": L("agy 重試訊息沒有送出，請再試一次")])
                self.terminate(reason: .agyRetryWriteFailed)
            }
            self.agyRetryGenerations.removeValue(forKey: retry.key)
        }
        agyRetryGenerations[retry.key] = generation
        agyRetryWorkItems[retry.key] = item
    }

    /// 回答權限詢問／選擇題（畫面傳來的）
    func answerPermission(requestID: String, behavior: String, updatedInput: Any?, updatedPermissions: Any?, message: String?) {
        var r: [String: Any] = ["behavior": behavior]
        if behavior == "allow" {
            r["updatedInput"] = updatedInput ?? [String: Any]()
            if let u = updatedPermissions { r["updatedPermissions"] = u }
        } else {
            r["message"] = message ?? "使用者拒絕"
        }
        write(["type": "control_response", "response": ["subtype": "success", "request_id": requestID, "response": r]])
        pending.remove(requestID)
        SessionActivity.shared.approvalAnswered(requestID)
        if pending.isEmpty, heldPeerMessages.isEmpty, status == .waiting {
            status = inActiveTurn ? .working : .idle
        }
        if pendingSettingRestart { _ = restartForSettingChangeIfIdle(deferIfBusy: false) }
    }

    /// 構造啟動時送給 Claude Code 的 set_peer_delivery 控制請求（只宣告 shows_held_messages:true，不啟用任何自動放行）。
    static func setPeerDeliveryControlRequest(requestID: String = UUID().uuidString) -> [String: Any] {
        [
            "type": "control_request",
            "request_id": requestID,
            "request": [
                "subtype": "set_peer_delivery",
                "shows_held_messages": true,
            ],
        ]
    }

    /// 構造 decide_held_peer_message 控制請求（always 只允許搭配 deliver，且 scope／made_in 必須符合協定白名單）。
    static func decideHeldPeerMessageControlRequest(
        requestID: String = UUID().uuidString,
        holdID: String,
        decision: String,
        always: HeldPeerMessageAlways? = nil
    ) -> [String: Any]? {
        guard !holdID.isEmpty, decision == "deliver" || decision == "drop" else { return nil }
        var req: [String: Any] = [
            "subtype": "decide_held_peer_message",
            "hold_id": holdID,
            "decision": decision,
        ]
        if let always {
            guard decision == "deliver",
                  always.scope == "mine" || always.scope == "anyone",
                  always.madeIn == "prompting" || always.madeIn == "bypass" else {
                return nil
            }
            req["always"] = [
                "scope": always.scope,
                "made_in": always.madeIn,
            ]
        }
        return [
            "type": "control_request",
            "request_id": requestID,
            "request": req,
        ]
    }

    /// 宣告本主機支援顯示與手動核准跨聊天室保留訊息（不改動 account／session 永遠放行規則）。
    @discardableResult
    func setPeerDeliveryShowsHeldMessages() -> Bool {
        guard isClaudeEngine else { return false }
        let reqID = UUID().uuidString
        let payload = Self.setPeerDeliveryControlRequest(requestID: reqID)
        peerDeliveryRequests.insert(reqID)
        if !write(payload) {
            peerDeliveryRequests.remove(reqID)
            return false
        }
        return true
    }

    /// 回覆跨聊天室保留訊息（只由畫面按鈕或內部單元測試呼叫，絕不提供任何外部指令或自動規則）。
    @discardableResult
    func decideHeldPeerMessage(holdID: String, decision: String, always: HeldPeerMessageAlways? = nil) -> Bool {
        guard isClaudeEngine, heldPeerMessages.contains(holdID) else { return false }
        let reqID = UUID().uuidString
        guard let payload = Self.decideHeldPeerMessageControlRequest(
            requestID: reqID,
            holdID: holdID,
            decision: decision,
            always: always
        ) else { return false }
        heldDecisionRequests[reqID] = (holdID: holdID, decision: decision)
        if !write(payload) {
            heldDecisionRequests.removeValue(forKey: reqID)
            return false
        }
        return true
    }

    private func resolveHeldPeerMessage(_ holdID: String, outcome: String, note: String) {
        heldPeerMessages.remove(holdID)
        if pending.isEmpty, heldPeerMessages.isEmpty, status == .waiting {
            status = inActiveTurn ? .working : .idle
        }
        onHeldPeerMessageFeedback?(.resolved(holdID: holdID, outcome: outcome, note: note))
        if pendingSettingRestart { _ = restartForSettingChangeIfIdle(deferIfBusy: false) }
    }

    /// 換模型：程序在跑就直接叫它換（下一則訊息開始用），沒在跑就等下次開的時候帶上
    /// ChatGPT（codex）換模型：在跑的話下一輪就用，不用重開
    func setCodexModel(_ m: String) {
        codexModel = m
        codex?.model = m
    }

    private var modelRequestID: String?

    var scheduleSettingTimeoutForTest: ((TimeInterval, @escaping () -> Void) -> Void)?

    private func expireSettingRequest(_ id: String) {
        settingRequests.removeValue(forKey: id)?(false)
    }

    private func sendSetting(_ request: [String: Any], id: String, done: @escaping (Bool) -> Void) {
        settingRequests[id] = done
        guard write(["type": "control_request", "request_id": id, "request": request]) else {
            expireSettingRequest(id)
            return
        }
        let timeout: TimeInterval = 30
        if let scheduleSettingTimeoutForTest {
            scheduleSettingTimeoutForTest(timeout) { [weak self] in self?.expireSettingRequest(id) }
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
            self?.expireSettingRequest(id)
        }
    }

    var onModelChangeFailed: (() -> Void)?

    func setModel(_ value: String?) {
        guard modelRequestID == nil else { onModelChangeFailed?(); return }
        let previous = model
        model = value
        if codex != nil || copilot != nil || mlx != nil || apple != nil { return }   // codex、copilot、本機換模型走 ChatPane.applyModel
        guard isRunning else { return }
        var req: [String: Any] = ["subtype": "set_model"]
        if let value { req["model"] = value }
        let id = UUID().uuidString
        modelRequestID = id
        sendSetting(req, id: id) { [weak self] success in
            guard let self else { return }
            self.modelRequestID = nil
            if !success {
                self.model = previous
                self.onModelChangeFailed?()
            }
        }
    }

    /// 換思考強度：Claude 送 /effort；其他支援強度的引擎更新設定並在聊天區說明何時生效。
    func setEffort(_ value: String?) {
        let previous = effort
        effort = value
        let label = value.map(Effort.name) ?? L("預設")
        if codexModel != nil {
            codex?.effort = value
            onEffortNotice?(L("下一則訊息起用\(label)"))
            return
        }
        if mlxModel != nil {
            mlx?.effort = value
            onEffortNotice?(L("下一則訊息起用\(label)"))
            return
        }
        if appleModel != nil { return }   // Apple 模型沒有強度可調
        if agyModel != nil || copilotModel != nil {
            if steeringDrain != nil {
                onEffortNotice?(L("已重開，用\(label)"))      // 新程序還沒開，開的時候就會帶新的強度
            } else if agy != nil || copilot != nil {
                if canRestartForSettingsNow {
                    restartForSettings()
                    onEffortNotice?(L("已重開，用\(label)"))
                } else {
                    restartForEffortWhenIdle = true
                    onEffortNotice?(L("這輪做完重開後用\(label)"))
                }
            } else {
                onEffortNotice?(L("下一則訊息起用\(label)"))
            }
            return
        }
        guard isRunning else { return }
        // nil＝回到 Claude 的設定：/effort auto 只清掉這個程序的強度（實測不改 settings.json）
        if !write(["type": "user", "message": ["role": "user", "content": "/effort \(value ?? "auto")"]]) {
            effort = previous
            onEffortNotice?(L("沒辦法送出思考強度設定"))
        }
    }

    /// 把強度存成這個模型的預設：交給 Claude Code 自己寫 ~/.claude/settings.json（update_settings，跟 /effort 存檔同一條路，
    /// 只動 modelSettings.<目前的模型>.effortLevel，其他設定原樣保留；max 它不存）。只有 Claude 本人才有這個指令
    func saveDefaultEffort(_ value: String, done: @escaping (Bool) -> Void) {
        guard agyModel == nil, codexModel == nil, copilotModel == nil, mlxModel == nil, appleModel == nil, localEndpoint == nil,
              start() else { done(false); return }
        sendSetting(["subtype": "update_settings", "source": "userSettings", "settings": ["effortLevel": value]],
                    id: UUID().uuidString, done: done)
    }

    /// 送 MCP 控制請求（mcp_status／mcp_toggle 等）給 Claude CLI 並取回 control_response 的 response 物件；非 Claude 引擎、啟動／寫入失敗、程序結束或逾時（30 秒）回 nil。
    func mcpControl(_ request: [String: Any], done: @escaping ([String: Any]?) -> Void) {
        guard isClaudeEngine, start() else {
            done(nil)
            return
        }
        let id = UUID().uuidString
        mcpRequests[id] = done
        guard write(["type": "control_request", "request_id": id, "request": request]) else {
            if let cb = mcpRequests.removeValue(forKey: id) { cb(nil) }
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
            guard let cb = self?.mcpRequests.removeValue(forKey: id) else { return }
            cb(nil)
        }
    }

    /// 從 Store 載入既有權限模式（不送控制請求，並清除任何殘留待確認狀態）。
    func applyStoredPermissionMode(_ mode: String?) {
        bypassRejected = false
        modeRequest = nil
        permissionMode = mode
        if pendingPermissionMode != nil {
            pendingPermissionMode = nil
            onPendingPermissionMode?(nil)
        }
    }

    /// 換權限模式（像在終端機按 ⇧ Tab）：
    /// - 立即生效（Codex／Copilot／本機／尚未啟動的程序／閒置 agy）：直接寫入 `permissionMode` 並回傳 `true`。
    /// - 運行中 Claude（或忙碌中 agy）：不提前覆寫 `permissionMode`，改記 `pendingPermissionMode` 並等確認後才由 `onPermissionMode` 寫回 Store，回傳 `false`。
    /// - `userConfirmed`：使用者剛在確認視窗同意過「全部不問」。只有這種請求被 Claude 以「啟動時沒帶旗標」拒絕時，才可能關掉程序用該模式重開。
    @discardableResult
    func setPermissionMode(_ mode: String, userConfirmed: Bool = false) -> Bool {
        if claudeAccountID != nil && mode == "bypassPermissions" { return false }
        if let codex {
            permissionMode = mode
            if pendingPermissionMode != nil { pendingPermissionMode = nil; onPendingPermissionMode?(nil) }
            codex.mode = mode
            return true
        }
        if let copilot {
            permissionMode = mode
            if pendingPermissionMode != nil { pendingPermissionMode = nil; onPendingPermissionMode?(nil) }
            copilot.mode = mode
            return true
        }
        if let mlx {
            permissionMode = mode
            if pendingPermissionMode != nil { pendingPermissionMode = nil; onPendingPermissionMode?(nil) }
            mlx.mode = mode
            return true
        }
        if apple != nil {
            permissionMode = mode
            if pendingPermissionMode != nil { pendingPermissionMode = nil; onPendingPermissionMode?(nil) }
            return true
        }   // 沒有工具，權限模式用不到
        if agy != nil || steeringDrain != nil {
            // 正在重開（steeringDrain）：新程序還沒開，開的時候就會帶新的模式
            if steeringDrain != nil || canRestartForSettingsNow {
                permissionMode = mode
                if pendingPermissionMode != nil { pendingPermissionMode = nil; onPendingPermissionMode?(nil) }
                if steeringDrain == nil { restartForSettings() }
                return true
            }
            // agy 正在這一輪執行中：實際程序仍以舊模式跑，等閒置重開時才正式切換並寫回 Store
            pendingPermissionMode = mode
            restartForEffortWhenIdle = true
            onPendingPermissionMode?(mode)
            return false
        }
        guard isRunning else {
            bypassRejected = false
            modeRequest = nil
            permissionMode = mode
            if pendingPermissionMode != nil { pendingPermissionMode = nil; onPendingPermissionMode?(nil) }
            return true
        }
        // 同時只允許一筆切換，避免較舊的成功回覆蓋掉後來的收緊。
        if let active = modeRequest {
            // 只保留更嚴的下一步。Store 立即用較嚴的上限，前一筆回覆後才送。
            if let rank = PermissionMode.rank(engine: .claude, mode: mode),
               let pendingRank = PermissionMode.rank(engine: .claude, mode: pendingPermissionMode ?? active.mode),
               rank < pendingRank {
                pendingPermissionMode = mode
                onPendingPermissionMode?(mode)
            } else if confirmedClaudeRank == nil {
                onPermissionModeError?(L("無法確認目前的權限模式，請稍後再試"))
            }
            return false
        }
        let id = UUID().uuidString
        modeRequest = (id, mode, userConfirmed, confirmedClaudeRank, confirmedMode, false)
        pendingPermissionMode = mode
        onPendingPermissionMode?(mode)
        if !write(["type": "control_request", "request_id": id, "request": ["subtype": "set_permission_mode", "mode": mode]]) {
            if modeRequest?.id == id {
                if mode == "bypassPermissions" { bypassRejected = true }
                modeRequest = nil
                pendingPermissionMode = nil
                onPendingPermissionMode?(nil)
            }
            onPermissionModeError?(L("送出失敗，請確認聊天室仍在執行"))
        }
        return false
    }

    /// 運行中的 Claude 啟動時沒帶旗標，不能當場切到「全部不問」：完全閒著才關掉程序，下一則訊息用該模式開（--resume 接回）。
    /// 有任何工作、訊息或詢問在路上就只提示，不排程之後自動切。
    private func restartForBypass(rankBefore: Int?, modeChanged: Bool) {
        // 看得懂才放寬：等回覆期間模式變過、或前後任一邊的等級無法判定，都不重開
        guard !modeChanged, let before = rankBefore, let now = confirmedClaudeRank, now >= before else {
            bypassDeferred = true
            onPermissionModeError?(L("權限模式剛變過或無法判定，沒有切到「全部不問」"))
            return
        }
        guard canRestartForBypass else {
            bypassDeferred = true
            onPermissionModeError?(L("要重開 Claude 才能切到「全部不問」，現在還有工作或訊息在進行，做完後再切一次"))
            return
        }
        permissionMode = "bypassPermissions"
        onPermissionMode?("bypassPermissions")
        terminate(reason: .settingRestart)
        buffer = LineBuffer()   // 舊程序同一批剩下的輸出不再處理，免得蓋回舊模式
        onPermissionModeRestart?()
    }

    /// 這格自己剛送結束訊號、還沒退完的舊程序（登記檔可能還在）：不算「別處進行中」。開新程序前會先等它結束。
    func isRetiringProcess(_ pid: Int32) -> Bool {
        draining.contains { pid == $0.process.processIdentifier || ($0.group != nil && getpgid(pid) == $0.group) }
    }

    /// 停掉一個背景工作（Claude Code 的 control request：stop_task，task_id 就是 background_tasks_changed 事件裡的 task_id）
    func stopTask(_ taskID: String) {
        write(["type": "control_request", "request_id": UUID().uuidString, "request": ["subtype": "stop_task", "task_id": taskID]])
    }

    /// 停止目前這一輪（像在終端機按 Esc）
    func interrupt() {
        fallbackGeneration = UUID()
        confirmedQuota = false
        if steeringDrain != nil { terminate(reason: .userStop); return }
        // agy 兩輪之間（上一輪做完、下一則剛寫進去還沒回送）狀態是待命，但還有訊息在路上：一樣要停，並把沒做的全部退回
        let agyHasMessages = agy.map { $0.hasIncompleteTurn || !agyDeferredUserWrites.isEmpty } ?? false
        cancelAgyRetry()
        guard isRunning else {
            clearStuckWorkingStatus()
            return
        }
        if let codex {
            if !codex.interrupt() {
                clearStuckWorkingStatus()
            }
            return
        }
        guard status != .idle || agyHasMessages else {
            onStatus?(.idle)
            return
        }
        if let copilot { copilot.interrupt(); return }
        if let mlx { mlx.interrupt(); return }
        if let apple { apple.interrupt(); return }
        // agy 沒有「停下這一輪」的指令：直接關掉，下一則用 --conversation 接回去
        if let agy {
            agy.recordStop()
            agyCancelled += agy.interrupted()
            emit(["type": "user", "message": ["role": "user", "content": "[Request interrupted by user]"]])
            emit(["type": "result", "subtype": "stopped", "stopped": true, "is_error": false, "result": L("已停止")])
            terminate(reason: .userStop)
            return
        }
        write(["type": "control_request", "request_id": UUID().uuidString, "request": ["subtype": "interrupt"]])
    }

    /// 沒有存活程序或沒有進行中 turn 時按停止：只清殘留的工作中狀態與失敗快取並強制同步給畫面與 Store，不動待答權限或未確認排隊訊息。
    private func clearStuckWorkingStatus() {
        if shutdownState == .working { shutdownState = .notStopped }
        terminalTurnTracker.clearFailure()
        inActiveTurn = false
        let wasAlreadyIdle = status == .idle
        status = (pending.isEmpty && heldPeerMessages.isEmpty) ? .idle : .waiting
        if wasAlreadyIdle && status == .idle { onStatus?(.idle) }
    }

    // MARK: 設定重開與排隊的訊息（agy、Copilot 共用的唯一關卡）
    //
    // agy 開了就不能換模式、強度，copilot 不能換強度，都要重開。原則：排隊中的訊息不無聲消失、也不重複送。
    // 還沒交給引擎的留在本機（agyDeferredUserWrites、CopilotBridge.queue），重開後照順序送進新程序；
    // 已經寫進管線、不確定有沒有被讀到的不自動重送，走 onLost 放回寄件匣讓使用者決定。

    /// 閒著、而且沒有已寫進管線但還沒開始的訊息
    private var canRestartForSettingsNow: Bool { status == .idle && agy?.hasIncompleteTurn != true }

    private func applyPendingAgyMode() {
        guard agyModel != nil, let mode = pendingPermissionMode else { return }
        permissionMode = mode
        pendingPermissionMode = nil
        onPendingPermissionMode?(nil)
        onPermissionMode?(mode)
    }

    private func restartForSettings() {
        restartForEffortWhenIdle = false
        guard status == .idle, steeringDrain == nil else { return }
        let queued: [[String: Any]]
        if let agy {
            queued = agy.requiresRestart || agy.hasIncompleteTurn ? [] : agyDeferredUserWrites
        } else {
            queued = copilot?.takeQueuedMessages() ?? []
        }
        guard !queued.isEmpty, process != nil else { terminate(reason: .settingRestart); return }
        reopen(resending: queued, reason: ChatTerminationReason.settingRestart.rawValue, steered: false)
        onTerminated?()
    }

    /// 這輪做完：把下一則排隊的交給 agy（一次一則，重開、停止時其餘的才收得回來）
    private func sendNextAgyMessage() {
        guard let agy, steeringDrain == nil, agy.canAcceptNext, !agyDeferredUserWrites.isEmpty else { return }
        let next = agyDeferredUserWrites.removeFirst()
        guard let wire = agy.outgoing(next) else { return }
        if !rawWrite(wire) { terminate(reason: .agyErrorRestart); return }
        watchAgySilence()
    }

    /// agy 這一輪多久完全沒有輸出，就不再扣著後面排隊的訊息。
    /// 沒有文件保證每則都會回 result，所以要有出路：取「可能卡住」監看預設值（5 分鐘）的兩倍，先提醒、再退回；工具跑著時本來就會安靜（編譯、測試），放寬到三倍。
    var agySilenceLimit: TimeInterval = 10 * 60
    private var agySilenceCheck: DispatchWorkItem?
    private func watchAgySilence() {
        agySilenceCheck?.cancel()
        agySilenceCheck = nil
        guard let agy, !agyDeferredUserWrites.isEmpty else { return }
        let quiet = ProcessInfo.processInfo.systemUptime - agy.lastEventAt
        let limit = agy.toolRunning ? agySilenceLimit * 3 : agySilenceLimit
        // 一定非同步：這裡可能正在 send 裡，畫面還沒清掉輸入框，同步退回會被接著清掉
        let item = DispatchWorkItem { [weak self, weak agy] in
            guard let self, let agy, self.agy === agy else { return }
            let quiet = ProcessInfo.processInfo.systemUptime - agy.lastEventAt
            if quiet >= (agy.toolRunning ? self.agySilenceLimit * 3 : self.agySilenceLimit) { self.returnHeldAgyMessages() }
            else { self.watchAgySilence() }
        }
        agySilenceCheck = item
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.05, limit - quiet), execute: item)
    }

    /// 還沒交給 agy 的那幾則退回寄件匣（輸入框空著就直接放回）。正在跑的那輪不動；它之後才回結果也沒有東西可以再送
    private func returnHeldAgyMessages() {
        let held = Set(agyDeferredUserWrites.compactMap { ($0["uuid"] as? String)?.lowercased() })
        agyDeferredUserWrites.removeAll()
        if let id = shutdownID, held.contains(id) { shutdownDisconnected() }
        let lost = unacked.filter { held.contains($0.uuid) }
        unacked.removeAll { held.contains($0.uuid) }
        guard !lost.isEmpty else { return }
        emit(["type": "system", "subtype": "api_retry",
              "message": L("agy 很久沒有回應，後面排隊的 \(lost.count) 則沒有送出，已退回。要繼續請先按停止，再重新送。")])
        onLost?(lost)
        for m in lost { resolveDelivery(m.uuid, acknowledged: false) }
    }

    /// 結束舊程序，確認它真的停了才開新的，把 queue 照順序送進去
    private func reopen(resending queue: [[String: Any]], reason: String, steered: Bool) {
        steeringWrites = queue
        cancelAgyRetry()
        restartForEffortWhenIdle = false
        applyPendingAgyMode()
        if let t = conversationTag { BrowserServer.shared.revokeScopedTokens(conv: t) }
        if let p = process { logProcessExitOnce(process: p, pid: p.processIdentifier, reason: reason) }
        agy = nil
        copilot?.close()
        copilot = nil
        currentTurnSawRateLimit = false
        currentTurnSawApiError = false
        drainProcess { [weak self] drain in
            guard let self, self.steeringDrain === drain else { return }
            self.steeringDrain = nil
            let messages = self.steeringWrites
            self.steeringWrites = []
            guard !drain.isAlive, self.agyModel != nil || self.copilotModel != nil, self.start() else {
                self.failUnacknowledgedInputs()
                self.clearStuckWorkingStatus()
                return
            }
            if steered { self.agy?.steered = true }
            if !messages.isEmpty {
                self.inActiveTurn = true
                self.status = .working
            }
            for message in messages {
                if !self.write(message) { self.terminate(reason: .agyErrorRestart); return }
            }
        }
    }

    /// 組合啟動 Claude 時透過 `--append-system-prompt` 帶入的完整提示文字。
    static func appendSystemPromptText(
        shownName: String,
        topic: String?,
        role: String,
        protectsSharedMemory: Bool,
        unattendedNote: String,
        soloCbmEnabled: Bool = false
    ) -> String {
        var notes = [shownName.isEmpty ? "" : nameNote(shownName, topic: topic), role].filter { !$0.isEmpty }
        if protectsSharedMemory { notes.append(memoryDraftInstruction(for: shownName)) }
        notes.append(unattendedNote)
        notes.append(replyFallbackPromptNote)
        if soloCbmEnabled { notes.append(SoloExperiment.cbmPromptNote) }
        return notes.joined(separator: "\n\n")
    }

    private var canRestartForSettingChangeNow: Bool {
        isRunning &&
        status == .idle &&
        !hasUnacknowledgedInput &&
        !hasPendingPermission &&
        !hasPendingHeldPeerMessage &&
        (canRestartForSettingChangeProvider?() ?? true)
    }

    /// 角色說明等啟動參數變更：目前閒置且無待確認輸入時立即結束程序（下一則訊息前以 --resume 重開）；
    /// 若仍在運行但忙碌中且 `deferIfBusy == true`，記下待重啟，於下一次閒置或下一則訊息送出前重開一次。
    @discardableResult
    func restartForSettingChangeIfIdle(deferIfBusy: Bool = true) -> Bool {
        guard isRunning else {
            pendingSettingRestart = false
            return false
        }
        guard canRestartForSettingChangeNow else {
            if deferIfBusy { pendingSettingRestart = true }
            return false
        }
        pendingSettingRestart = false
        terminate(reason: .settingRestart)
        return true
    }

    private func drainProcess(done: ((ChatDrain) -> Void)? = nil) {
        // 先結束程序再關 stdin：背景佇列可能正卡在寫入，程序一死讀端關掉，那次寫入就會失敗返回；
        // 關閉排在同一條佇列，等進行中的寫入結束才關，避免檔案描述子被關掉後重用、寫進別的檔
        let h = input, q = writeQueue
        AgyBridge.recordTestProbe(["event": "process_terminated", "conversation": claudeSession.uuidString.lowercased(),
                                   "starts": agyProcessStarts, "pid": process?.processIdentifier ?? 0])
        writeGate.close()
        input = nil
        if let p = process {
            // 不阻塞主執行緒：這裡只送 SIGTERM 給整個程序群組；等它結束、5 秒後 SIGKILL 都在背景做。
            // 舊程序登記在 draining，start() 開新程序前會確認它們都結束了（新舊不重疊）
            let drain = ChatDrain(process: p, group: processGroupID)
            if done != nil { steeringDrain = drain }
            drain.sendTerm()
            draining.append(drain)
            drain.watchInBackground { [weak self, weak drain] in
                guard let self, let drain else { return }
                defer { done?(drain) }
                if drain.isAlive {
                    EventLog.log("聊天程序", "程序群組 \(p.processIdentifier) SIGKILL 後仍存活，保留 draining 追蹤")
                } else {
                    self.draining.removeAll { $0 === drain }
                }
            }
        }
        processGroupID = nil
        process = nil
        if let h { q.async { try? h.close() } }
    }

    private func steerAgy(_ uuid: String, newMessage: [String: Any]? = nil) -> Bool {
        guard steeringDrain == nil, let agy, process?.isRunning == true,
              agyConversation?.isEmpty == false,
              let queue = agy.steeringQueue(first: uuid, additional: agyDeferredUserWrites + (newMessage.map { [$0] } ?? []))
        else { return false }
        agy.recordStop()
        reopen(resending: queue, reason: "插話", steered: true)
        return true
    }

    /// 關掉程序樹並確認舊程序結束後，呼叫端才可重新啟動同一個 session。
    func terminate() {
        terminate(reason: .other)
    }

    private func recordAccountHistory() {
        if let key = claudeAccountID, let cid = accountConversationID {
            accountStore?.markClaudeHistory(cid, account: key, session: claudeSession)
        }
    }

    /// 以指定結束原因關掉程序樹並記錄單筆 EventLog。
    func terminate(reason: ChatTerminationReason) {
        shutdownDisconnected()
        fallbackGeneration = UUID()
        confirmedQuota = false
        recordAccountHistory()
        pendingFork = nil
        restartForEffortWhenIdle = false      // 都要關了，下次開就是新設定
        steeringDrain = nil
        steeringWrites = []
        cancelAgyRetry()
        pendingExitReason = nil
        if let t = conversationTag { BrowserServer.shared.revokeScopedTokens(conv: t) }
        if let p = process {
            logProcessExitOnce(process: p, pid: p.processIdentifier, reason: reason.rawValue)
        } else if mlx != nil || apple != nil {
            logProcessExitOnce(pid: nil, reason: reason.rawValue)
        }
        if status != .idle, reason != .userStop, agy?.hasIncompleteTurn == true { agy?.recordStop() }
        drainProcess()
        // 停掉了：還在等控制回覆的（設定頁的「設為預設」、MCP 控制請求）不會再收到，直接回報失敗，免得一直等
        if reason == .switchModel, let id = modelRequestID {
            settingRequests.removeValue(forKey: id)
            modelRequestID = nil
        }
        let waiting = settingRequests.values; settingRequests.removeAll(); waiting.forEach { $0(false) }
        let waitingMcp = mcpRequests.values; mcpRequests.removeAll(); waitingMcp.forEach { $0(nil) }
        agy = nil
        codex?.close()
        codex = nil
        copilot?.close()      // 這裡可能正在它的 reply 裡（result → 待命 → 設定重開）：關上才不會回去後又取下一則
        copilot = nil
        mlx?.close()
        mlx = nil
        apple?.close()
        apple = nil
        pending.removeAll()
        heldPeerMessages.removeAll()
        peerDeliveryRequests.removeAll()
        heldDecisionRequests.removeAll()
        bypassRejected = false
        modeRequest = nil
        resetBackgroundFollowUp()
        if pendingPermissionMode != nil {
            pendingPermissionMode = nil
            onPendingPermissionMode?(nil)
        }
        inActiveTurn = false
        pendingName = nil
        pendingSettingRestart = false
        let wasInTurn = status != .idle
        status = .idle
        if wasInTurn, reason != .idleRelease {
            lastTurnEndedWithError = true
            currentTurnSawRateLimit = false
            currentTurnSawApiError = false
            onAbnormalTurnEnded?()
        }
        // 主動關掉時 terminationHandler 會因為 process 已換掉而直接 return，這裡要自己處理還沒確認的訊息：
        // 不處理的話它們一直掛在 unacked，網頁永遠不卸載、寄件匣也一直當成「還在路上」不放回（agy Argon 11/6）。
        let lost = unacked
        unacked.removeAll()
        // 排到下一輪再交出去：呼叫端（換模型、重開）常是 terminate(); 改設定; start()，同步呼叫 onLost 可能在中間重入（agy Opus 11/6）
        if !lost.isEmpty { DispatchQueue.main.async { [weak self] in self?.onLost?(lost) } }
        for m in lost { resolveDelivery(m.uuid, acknowledged: false) }
        recordLaunchMode(nil)
        onTerminated?()
    }

    // MARK: -

    /// 回傳 false＝真的寫進 claude 的標準輸入失敗（其他走法、agy 沒有的控制指令不送，都算 true）
    @discardableResult
    private func write(_ obj: [String: Any]) -> Bool {
        if steeringDrain != nil {
            if obj["type"] as? String == "user" { steeringWrites.append(obj) }
            return true
        }
        if let hook = outgoingWriteForTest { return hook(obj) }
        if let codex { codex.outgoing(obj); return true }   // codex 自己翻成 JSON-RPC 再寫
        if let copilot { copilot.outgoing(obj); return true }
        if mlx != nil || apple != nil {   // 本機沒有程序：測試紀錄在這裡記
            if let d = try? JSONSerialization.data(withJSONObject: obj) { Self.log?.write(Data("→ ".utf8) + d + Data([0x0a])) }
            if let mlx { mlx.outgoing(obj) } else { apple?.outgoing(obj) }
            return true
        }
        let obj = obj
        if let agy {
            // 這輪還沒做完（含重試等待）：先留在本機排隊，做完才寫下一則（sendNextAgyMessage）。
            if obj["type"] as? String == "user", obj["uuid"] != nil, obj["agyRetry"] as? Bool != true,
               !agy.canAcceptNext || !agyDeferredUserWrites.isEmpty {
                agyDeferredUserWrites.append(obj)
                watchAgySilence()
                if agy.retryAwaitingSend { AgyBridge.recordTestProbe(["event": "queued_during_retry", "conversation": claudeSession.uuidString.lowercased(),
                                           "uuid": obj["uuid"] as? String ?? "",
                                           "text": (obj["message"] as? [String: Any]).flatMap { $0["content"] as? String } ?? ""]) }
                return true
            }
            guard let wire = agy.outgoing(obj) else { return true }
            return rawWrite(wire)
        }
        return rawWrite(obj)
    }

    @discardableResult
    private func rawWrite(_ obj: [String: Any]) -> Bool {
        guard let input, let d = try? JSONSerialization.data(withJSONObject: obj) else { return false }
        let line = d + Data([0x0a])
        let q = writeQueue, gate = writeGate
        // 背景寫：主執行緒不等對方讀。失敗（claude 剛好結束、關了 stdin）回主執行緒處理；
        // 這時這則已經登記在 unacked／寄件匣，程序結束時 onLost 會對照紀錄、沒送到的放回輸入框
        q.async { [weak self] in
            guard gate.isOpen else { return }   // 這個程序已經被關掉：不寫（見 writeGate）
            do {
                try input.write(contentsOf: line)
                Self.log?.write(Data("→ ".utf8) + line)
            } catch {
                DispatchQueue.main.async {
                    guard let self, self.input === input else { return }   // 已經換了新程序：舊管子的錯誤不管
                    self.input = nil
                    // 管子壞了但程序還活著（claude 關了 stdin 卻沒結束）：start() 會一直以為還在跑、不重開。結束它，termination handler 會收尾，下一次送就會重開
                    if self.process?.isRunning == true {
                        self.pendingExitReason = .stdinBrokenPipe
                        self.process?.terminate()
                    }
                }
            }
        }
        return true
    }

    /// 測試用：把一塊輸出當成從程序的管線讀到的
    func receiveForTest(_ d: Data) { received(d) }

    /// 程序不會再輸出了：最後一行沒有換行也要收。半截的（解析不了）不算一行，丟掉，也不當成協定錯誤
    private func finishOutput() {
        let rest = buffer.finish()
        guard !rest.isEmpty, (try? JSONSerialization.jsonObject(with: rest)) is [String: Any] else { return }
        received(rest + Data([0x0a]))
    }

    private func received(_ d: Data) {
        buffer.append(d)
        while let lineData = buffer.next() {
            if lineData.isEmpty { continue }
            guard let line = String(data: lineData, encoding: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: lineData)) as? [String: Any] else {
                if let agy {
                    emit(agy.protocolFailure(L("收到無法解析的 JSON 行")))
                    terminate(reason: .agyProtocolError)
                    break
                }
                continue
            }
            Self.log?.write(Data("← ".utf8) + lineData + Data([0x0a]))
            if let agy {
                agy.incoming(obj).forEach(emit)
                    agy.testProbeEvent("stdout_\((obj["event"] as? String) ?? (obj["type"] as? String) ?? "event")")
                if agy.requiresRestart {
                    // 錯誤已顯示；未確認的訊息退回寄件匣，並給程序短暫時間自行退出以保留結束碼與 stderr。
                    failUnacknowledgedInputs()
                    let failedBridge = agy
                    if let failedProcess = process {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self, weak failedProcess] in
                            guard let self, let failedProcess, self.process === failedProcess,
                                  self.agy === failedBridge, failedBridge.requiresRestart else { return }
                            self.terminate(reason: .agyErrorRestart)
                        }
                    }
                    break
                }
                if let retry = agy.takeRetryRequest() { scheduleAgyRetry(agy, retry) }
            } else if let codex { codex.incoming(obj) } else if let copilot { copilot.incoming(obj) } else {
                processClaudeEvent(line: line, event: obj)
            }
        }
    }

    /// 處理單筆 Claude 串流 JSON 事件（主流程與單元測試共用）
    func processClaudeEvent(line: String, event obj: [String: Any]) {
        let (observed, _) = terminalTurnTracker.observe(obj)
        let event = ReplyTimeFormat.stampLiveResult(observed)
        let eventLine = (try? JSONSerialization.data(withJSONObject: event)).flatMap { String(data: $0, encoding: .utf8) } ?? line
        if swallowRename(event) {
            track(event, isSwallowedRename: true)
            if pendingSettingRestart, restartForSettingChangeIfIdle(deferIfBusy: false) { return }
            if let n = pendingName, status == .idle, silentRenames == 0 { sendRename(n) }
            return
        }
        track(event)
        onLine?(eventLine, event)
        if Self.isCrossSessionTraffic(line: line, event: event) { lastCrossSessionAt = Date() }
        if Self.isIncomingCrossSessionMessage(line: line, event: event) {
            onIncomingCrossSessionMessage?()
        }
        if localEndpoint == nil, QuotaLimitParser.isRateLimitEvent(event) { onRateLimitEvent?(event) }
        if pendingSettingRestart, restartForSettingChangeIfIdle(deferIfBusy: false) { return }
        // Claude 做事時改的名字：這一輪結束（變閒置）後補送
        if let n = pendingName, status == .idle { sendRename(n) }
    }

    /// 只有來自別的聊天室的 cross-session 訊息才算（用來取消額度接續本次排程，避免兩格互傳把上限洗掉）
    static func isIncomingCrossSessionMessage(line: String, event: [String: Any]) -> Bool {
        guard let type = event["type"] as? String else { return false }
        return (type == "user" || type == "attachment") && line.contains("cross-session-message from=")
    }

    /// cross-session 往來：別的 Claude 寄來的 <cross-session-message>（user／attachment），或自己呼叫 SendMessage（assistant 的 tool_use）。
    /// stream_event 是逐片段的串流，不掃字串，直接回 false。
    static func isCrossSessionTraffic(line: String, event: [String: Any]) -> Bool {
        guard let type = event["type"] as? String else { return false }
        switch type {
        case "user", "attachment": return line.contains("cross-session-message from=")
        case "assistant":
            // 用解析後的內容判斷（不依賴 JSON 的空白或鍵序）：有 tool_use 且工具名是 SendMessage
            guard let blocks = (event["message"] as? [String: Any])?["content"] as? [[String: Any]] else { return false }
            return blocks.contains { $0["type"] as? String == "tool_use" && $0["name"] as? String == "SendMessage" }
        case "system":
            return event["subtype"] as? String == "peer_message_hold"
        default: return false
        }
    }

    /// 自己做出來的事件（agy 翻好的）交給畫面，跟 claude 吐的一樣處理
    private func emit(_ raw: [String: Any]) {
        let (observed, _) = terminalTurnTracker.observe(raw)
        let obj = ReplyTimeFormat.stampLiveResult(observed)
        guard let d = try? JSONSerialization.data(withJSONObject: obj), let line = String(data: d, encoding: .utf8) else { return }
        if mlx != nil || apple != nil, obj["type"] as? String != "stream_event" { Self.log?.write(Data("← ".utf8) + d + Data([0x0a])) }
        track(obj)
        onLine?(line, obj)
        if pendingSettingRestart { _ = restartForSettingChangeIfIdle(deferIfBusy: false) }
    }

    /// 從事件推出目前狀態（給側欄的燈號）
    func modelSelectionProbeBeginWork() {
        guard CommandLine.arguments.contains("--state-dir") else { return }
        track(["type": "assistant"])
    }

    func interruptedIndicatorProbeWork() {
        guard CommandLine.arguments.contains("--state-dir") else { return }
        track(["type": "assistant"])
    }

    /// Claude 的背景工作通知：system/task_notification，或帶 origin.kind 的 user 事件；
    /// 沒帶來源欄位的舊版，整則以 <task-notification> 開頭才算（內文提到不算）
    static func isTaskNotification(_ event: [String: Any]) -> Bool {
        if event["type"] as? String == "system" { return event["subtype"] as? String == "task_notification" }
        guard event["type"] as? String == "user" else { return false }
        if let kind = (event["origin"] as? [String: Any])?["kind"] as? String { return kind == "task-notification" }
        func isNote(_ text: String?) -> Bool {
            text?.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("<task-notification>") == true
        }
        let message = event["message"] as? [String: Any] ?? [:]
        if let text = message["content"] as? String { return isNote(text) }
        return (message["content"] as? [[String: Any]] ?? []).contains { isNote($0["text"] as? String) }
    }

    private func track(_ o: [String: Any], isSwallowedRename: Bool = false) {
        confirmForkIfReady(o)
        // Claude 的背景工作回報不是模型新一輪輸出；不能讓它把 result 後的 idle 拉回 working。
        // 我們自己送出去的那則回送（uuid 對得上）一律當一般訊息：裡面貼到通知的標籤時，以前送達確認會被吃掉
        func isBackgroundNotification(_ event: [String: Any]) -> Bool {
            if event["isReplay"] as? Bool == true, let u = (event["uuid"] as? String)?.lowercased(),
               shutdownIDs.contains(u) || unacked.contains(where: { $0.uuid == u }) { return false }
            return Self.isTaskNotification(event)
        }
        if isBackgroundNotification(o) { expectBackgroundFollowUp(); return }
        if o["type"] as? String == "system", o["subtype"] as? String == "background_tasks_changed" {
            let tasks = (o["tasks"] as? [[String: Any]]) ?? []
            let ids = Set(tasks.filter { $0["ambient"] as? Bool != true }.compactMap { $0["task_id"] as? String })
            if !backgroundTaskIDs.isSubset(of: ids) { expectBackgroundFollowUp() }   // 有工作結束才算
            backgroundTaskIDs = ids
        }
        switch o["type"] as? String {
        case "control_request":
            if let req = o["request"] as? [String: Any], req["subtype"] as? String == "can_use_tool", let id = o["request_id"] as? String {
                inActiveTurn = true
                pending.insert(id)
                status = .waiting
            }
        case "control_cancel_request":
            if let id = o["request_id"] as? String { pending.remove(id) }
            if pending.isEmpty, heldPeerMessages.isEmpty, status == .waiting {
                status = inActiveTurn ? .working : .idle
            }
        case "result":
            if shutdownState == .working, !isSwallowedRename {
                let success = o["subtype"] as? String == "success" && o["is_error"] as? Bool == false
                    && !TerminalTurnTracker.isStopped(o) && !currentTurnSawRateLimit && !currentTurnSawApiError
                    && pending.isEmpty && heldPeerMessages.isEmpty
                shutdownState = success ? .stopped : .notStopped
            }
            recordAccountHistory()
            // result 只代表這一輪結束，不能確認排隊中的其他訊息，也不可誤清仍在等待核准的跨聊天室保留訊息。
            pending.removeAll()
            inActiveTurn = false
            if notifiedDuringTurn {
                notifiedDuringTurn = false
                expectBackgroundFollowUp()
            } else {
                endBackgroundFollowUp()
            }
            status = heldPeerMessages.isEmpty ? .idle : .waiting
            if !isSwallowedRename {
                let isErrorResult = (o["is_error"] as? Bool == true)
                    || ((o["subtype"] as? String)?.hasPrefix("error") == true)
                    || TerminalTurnTracker.isStopped(o)
                defer { confirmedQuota = false }
                if currentTurnSawRateLimit {
                    if !currentTurnSawApiError && !TerminalTurnTracker.isStopped(o) {
                        if confirmedQuota { onQuotaResult?() }
                        if confirmedFive { onFiveHourResult?(fiveReset) }
                    }
                    lastTurnEndedWithRateLimit = true
                    lastTurnEndedWithError = isErrorResult || currentTurnSawApiError
                    onAbnormalTurnEnded?()
                } else if isErrorResult || currentTurnSawApiError {
                    lastTurnEndedWithRateLimit = false
                    lastTurnEndedWithError = true
                    onAbnormalTurnEnded?()
                } else {
                    lastTurnEndedWithRateLimit = false
                    lastTurnEndedWithError = false
                    onNormalTurnCompleted?()
                }
                currentTurnSawRateLimit = false
                currentTurnSawApiError = false
            }
        case "control_response":
            // 插話回「沒有等待中的訊息」：訊息可能還沒排進 claude 的佇列（剛寫進去就要求），等一下再要求，最多 6 次
            if let r = o["response"] as? [String: Any], let id = r["request_id"] as? String, let req = sendNowRequests.removeValue(forKey: id) {
                let said = (r["response"] as? [String: Any])?["send_now"] as? String
                if said == "nothing_waiting", req.tries < 5, !taken.contains(req.uuid) {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.sendNow(req.uuid, tries: req.tries + 1) }
                }
            }
            if let r = o["response"] as? [String: Any], let id = r["request_id"] as? String, let req = modeRequest, req.id == id {
                let queued = pendingPermissionMode == req.mode ? nil : pendingPermissionMode
                modeRequest = nil
                pendingPermissionMode = queued
                if req.mode == "bypassPermissions" {
                    bypassRejected = r["subtype"] as? String != "success"
                    // 回覆前又排了較嚴的模式時不會走重開；之後能重開時 ⇧ Tab 一樣要給
                    bypassDeferred = queued != nil
                        && (r["error"] as? String)?.contains("not launched with --dangerously-skip-permissions") == true
                }
                if r["subtype"] as? String == "success" {
                    permissionMode = req.mode
                    onPermissionMode?(req.mode)
                } else {
                    // 未獲 Claude 確認（錯誤或未辨識回覆）：絕不套用 req.mode，維持原本已確認的 permissionMode
                    let err = (r["error"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? L("Claude 未確認權限模式切換")
                    if req.mode == "bypassPermissions", req.userConfirmed, queued == nil,
                       err.contains("not launched with --dangerously-skip-permissions") {
                        restartForBypass(rankBefore: req.rankBefore, modeChanged: req.modeChanged)
                    } else {
                        onPermissionModeError?(err)
                    }
                }
                // 等待期間 system 可能已回報更嚴的模式，不因補送而放寬。
                if let queued,
                   let target = PermissionMode.rank(engine: .claude, mode: queued),
                   let actual = confirmedClaudeRank,
                   target <= actual {
                    if setPermissionMode(queued) { onPermissionMode?(queued) }
                } else {
                    pendingPermissionMode = nil
                    onPendingPermissionMode?(nil)
                }
            }
            if let r = o["response"] as? [String: Any], let id = r["request_id"] as? String, let done = settingRequests.removeValue(forKey: id) {
                done(r["subtype"] as? String == "success")
            }
            if let r = o["response"] as? [String: Any], let id = r["request_id"] as? String, let done = mcpRequests.removeValue(forKey: id) {
                done(r)
            }
            if let r = o["response"] as? [String: Any], let id = r["request_id"] as? String, peerDeliveryRequests.remove(id) != nil {
                if r["subtype"] as? String == "error" {
                    EventLog.log("聊天程序", "\(convTag)：set_peer_delivery 回覆錯誤：\(r["error"] as? String ?? "不明原因")")
                }
            }
            if let r = o["response"] as? [String: Any], let id = r["request_id"] as? String, let req = heldDecisionRequests.removeValue(forKey: id) {
                if r["subtype"] as? String == "error" {
                    let err = (r["error"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? L("無法處理這則保留訊息")
                    onHeldPeerMessageFeedback?(.failed(holdID: req.holdID, message: err))
                } else if r["subtype"] as? String == "success",
                          let body = r["response"] as? [String: Any],
                          let outcome = body["outcome"] as? String {
                    switch outcome {
                    case "waiting":
                        onHeldPeerMessageFeedback?(.waiting(holdID: req.holdID))
                    case "not-decidable":
                        onHeldPeerMessageFeedback?(.failed(holdID: req.holdID, message: L("這則保留訊息目前無法放行，只能拒絕或等待解除")))
                    case "gone":
                        resolveHeldPeerMessage(req.holdID, outcome: outcome, note: L("這則保留訊息已過期或已被處理"))
                    case "delivered", "denied", "refused", "dropped":
                        resolveHeldPeerMessage(req.holdID, outcome: outcome, note: "")
                    default:
                        let detail = outcome.trimmingCharacters(in: .whitespacesAndNewlines)
                        let msg = detail.isEmpty
                            ? L("收到未預期的回覆（缺少處理結果），請再試一次或拒絕")
                            : L("收到未辨識的處理結果（\(detail)），請再試一次或拒絕")
                        onHeldPeerMessageFeedback?(.failed(holdID: req.holdID, message: msg))
                    }
                } else {
                    onHeldPeerMessageFeedback?(.failed(holdID: req.holdID, message: L("收到不完整的控制回覆，無法確認處理結果，請再試一次或拒絕")))
                }
            }
            // initialize 的回覆裡有可選的模型清單
            if let r = (o["response"] as? [String: Any])?["response"] as? [String: Any], let ms = r["models"] as? [[String: Any]] {
                let list = ms.compactMap(ModelChoice.init)
                if !list.isEmpty { ModelChoice.remember(list); onModels?(list) }
            }
            // 也有斜線指令清單（給輸入框的 / 選單）
            if let r = (o["response"] as? [String: Any])?["response"] as? [String: Any], let cs = r["commands"] as? [[String: Any]] {
                let list = cs.compactMap(SlashCommand.init)
                if !list.isEmpty { SlashCommand.remember(list); onCommands?(list) }
            }
        case "system":
            if o["subtype"] as? String == "init", let m = o["model"] as? String { onModel?(m) }
            if o["subtype"] as? String == "init", let t = o["terminal_slash_commands"] as? [String] { SlashCommand.terminalOnly = Set(t) }
            // 切換中若先收到 system 事件，只採用收緊的值，放寬必須等對應請求成功。
            if let pm = o["permissionMode"] as? String, let request = modeRequest,
               pm != request.modeBefore, pm != request.mode {
                modeRequest?.modeChanged = true
            }
            // 目前等級無法判定時，只有 plan／default 這類一定是收緊的才採用
            if let pm = o["permissionMode"] as? String,
               modeRequest == nil || pm == "dontAsk" || (PermissionMode.rank(engine: .claude, mode: pm) ?? 4)
                   < (confirmedClaudeRank ?? 2) {
                if pm != permissionMode {
                    permissionMode = pm
                    onPermissionMode?(pm)
                }
                if pendingPermissionMode == pm && modeRequest == nil {
                    pendingPermissionMode = nil
                    onPendingPermissionMode?(nil)
                }
            }
            if o["subtype"] as? String == "peer_message_hold",
               let holdID = o["hold_id"] as? String, !holdID.isEmpty,
               let state = o["state"] as? String {
                switch state {
                case "held":
                    heldPeerMessages.insert(holdID)
                    status = .waiting
                case "released", "dropped":
                    heldPeerMessages.remove(holdID)
                    // 結案可能先於控制回覆，晚到的結果不可套到同 ID 的新卡。
                    heldDecisionRequests = heldDecisionRequests.filter { $0.value.holdID != holdID }
                    if pending.isEmpty, heldPeerMessages.isEmpty, status == .waiting {
                        status = inActiveTurn ? .working : .idle
                    }
                default:
                    break
                }
            }
        case "stream_event", "assistant":
            // 背景子代理（parent_tool_use_id 有值）在主回合 result 之後還會繼續吐事件：那不是新的一輪，
            // 不能把已經 idle 的狀態拉回 working（不然「完成」底下又出現「正在處理」，一直到背景子代理結束，07-28）。
            // 主回合還在 working 時子代理的事件照舊（狀態本來就是 working）。
            if !inActiveTurn, let parent = o["parent_tool_use_id"], !(parent is NSNull) { break }
            if !inActiveTurn, o["isSidechain"] as? Bool == true { break }
            if !isSwallowedRename {
                let isRateLimit = localEndpoint == nil && QuotaLimitParser.isRateLimitEvent(o)
                let isApiError = (o["isApiErrorMessage"] as? Bool == true)
                let mainMessage = (o["parent_tool_use_id"] == nil || o["parent_tool_use_id"] is NSNull)
                    && o["isSidechain"] as? Bool != true
                if mainMessage { confirmedQuota = false }
                if isRateLimit {
                    if mainMessage {
                        confirmedQuota = QuotaLimitParser.isAccountWeeklyLimit(o)
                        confirmedFive = QuotaLimitParser.isAccountFiveHourLimit(o)
                        if confirmedFive, case let .scheduled(reset, _, _) = QuotaLimitParser.parse(text: QuotaLimitParser.extractAssistantText(from: o)) {
                            fiveReset = reset
                        }
                    }
                    currentTurnSawRateLimit = true
                    lastTurnEndedWithRateLimit = true
                    onAbnormalTurnEnded?()
                } else if isApiError {
                    currentTurnSawApiError = true
                    lastTurnEndedWithError = true
                    onAbnormalTurnEnded?()
                }
            }
            // A 的 token 不能確認仍在排隊的 B；所有後端都等各則 UUID 回送。
            if !inActiveTurn { endBackgroundFollowUp() }   // 下一輪開始了，之後由工作中狀態保護
            inActiveTurn = true
            if pending.isEmpty && heldPeerMessages.isEmpty { status = .working }
        case "user":
            // Claude 讀進了排隊的訊息（回送）：下一輪開始了
            if o["isReplay"] as? Bool == true {
                // 只有我們送出、還在等確認的那則回送才算「開工」：/effort、換模型這類本機指令的回送沒有 uuid、後面不一定有 result，
                // 當成開工會一直轉圈。真的開工時第一個 stream_event／assistant 也會設 working（agy Argon 11/6）
                var ours = false
                if let u = o["uuid"] as? String {
                    if shutdownIDs.remove(u.lowercased()) != nil {
                        if shutdownID == u.lowercased(), shutdownState == .queued {
                            shutdownState = .working
                        }
                        inActiveTurn = true
                        if pending.isEmpty && heldPeerMessages.isEmpty { status = .working }
                        break
                    }
                    if shutdownState == .working { shutdownState = .notStopped }
                    taken.insert(u.lowercased())
                    ours = unacked.contains { $0.uuid == u.lowercased() }
                    unacked.removeAll { $0.uuid == u.lowercased() }
                    do { try outboxPersistence?.remove(ids: [u.lowercased()]) }
                    catch { onOutboxError?(L("寄件匣更新失敗，已保留原檔；重開時會再對照對話紀錄。")) }
                    if ours { resolveDelivery(u, acknowledged: true) }
                }
                // 換模型的回報（從預設換過去時 claude 會回一則「Set model to …」）不是一輪的開始：後面沒有 result，當成開工會一直轉圈
                let local = ((o["message"] as? [String: Any])?["content"] as? String)?.hasPrefix("<local-command-stdout>") == true
                if !local, ours {
                    inActiveTurn = true
                    if pending.isEmpty && heldPeerMessages.isEmpty {
                        status = .working
                    }
                }
            }
        default: break
        }
    }
}

/// 權限模式循環：bypassPermissions 放在一般模式之後，選取時另行確認。
enum PermissionMode {
    enum Engine: String, CaseIterable {
        case claude, codex, agy, copilot

        static let settingOrder: [Engine] = [.claude, .codex, .copilot, .agy]

        var displayName: String {
            switch self {
            case .claude: return "Claude"
            case .codex: return "Codex"
            case .copilot: return "Copilot"
            case .agy: return "agy"
            }
        }
    }

    static let knownModes: Set<String> = ["plan", "default", "acceptEdits", "auto", "bypassPermissions"]
    static let allowedCommanderDefaultModes: Set<String> = ["default", "auto", "bypassPermissions"]

    static func isValidMode(_ mode: String) -> Bool { knownModes.contains(mode) }

    /// 聊天室的模型分類 → 權限引擎（只有這四種有權限模式）
    static func engine(category: String) -> Engine? { Engine(rawValue: category) }

    /// Copilot 與 agy 的 auto 實際行為是「全部放行」（含任意指令、寫專案外），不是 Codex／Claude 那種「自動」，顯示成「全都不問」
    static func isSilentAuto(engine: Engine, mode: String) -> Bool {
        mode == "auto" && (engine == .agy || engine == .copilot)
    }

    /// 該引擎在此模式下是否為「放行一切」（設定頁切換前都必須跳確認視窗）。
    static func isFullBypass(engine: Engine, mode: String) -> Bool {
        mode == "bypassPermissions" || isSilentAuto(engine: engine, mode: mode)
    }

    /// 換到另一個引擎後要不要把模式降回 default：「全部不問」一律不沿用；換過去後 auto 等於全都不問（agy、Copilot）而這段沒確認過也不沿用。
    /// stored 為 nil＝沒選過：換到 Copilot 時本來就是每次都問（effectiveMode），不用改存檔，換回 Claude 仍照一般預設。電腦選單、codenv-todo model、手機換模型都用這一條。
    static func dropsOnEngineSwitch(toCategory category: String, stored: String?, generalDefault: String?, confirmed: Bool) -> Bool {
        if stored == "bypassPermissions" { return true }
        guard !confirmed, let engine = engine(category: category) else { return false }
        return isSilentAuto(engine: engine, mode: effectiveMode(category: category, stored: stored, generalDefault: generalDefault))
    }

    /// 一般新聊天室預設（Prefs.permissionMode）的有效模式：無效或 nil 收緊為 "default"。
    static func effectiveGeneralDefault(_ generalDefault: String?) -> String {
        guard let generalDefault, isValidMode(generalDefault) else { return "default" }
        return generalDefault
    }

    /// 聊天室的有效權限（§10.1）：存檔非 nil 且有效用存檔值，無法辨識收緊為 "default"；存檔 nil（沒選過）走一般預設，
    /// 但 Copilot 最寬只到 "default"：一般預設的 auto 對它等於全部放行，沒選過不能當成同意；一般預設是 "plan" 就維持更嚴的 "plan"。
    /// agy 不改：它在 codenv 用的模式不會詢問（askIgnored），改成 "default" 只會變成畫面寫要問、實際照做。
    /// agy、Copilot 的啟動，以及所有引擎的畫面、換引擎、總指揮的權限比較都走這裡。只算不存，存檔維持 nil。
    /// 例外是另外三家的啟動，它們自己接一般預設，不要改成走這裡：
    /// - Claude（claudePermissionArguments）：存檔和一般預設都沒設時不帶 --permission-mode，讓 Claude 用自己的設定；帶 "default" 會蓋掉它。
    /// - Codex、本機模型（CodexBridge／LocalBridge.mode）：直接收 nil，由它們自己決定沒設時怎麼問。
    static func effectiveMode(category: String, stored: String?, generalDefault: String?) -> String {
        if let stored { return isValidMode(stored) ? stored : "default" }
        let general = effectiveGeneralDefault(generalDefault)
        return engine(category: category) == .copilot && general != "plan" ? "default" : general
    }

    /// 同引擎權限寬鬆度排序（§10.2）：
    /// - Claude／Codex：plan(0) < default(1) < acceptEdits(2) < auto(3) < bypassPermissions(4)
    /// - Copilot／agy：plan(0) < default(1) < acceptEdits(2) < auto(3) == bypassPermissions(3)
    static func rank(engine: Engine, mode: String) -> Int? {
        switch mode {
        case "plan": return 0
        case "default": return 1
        case "acceptEdits": return 2
        case "auto": return 3
        case "bypassPermissions": return (engine == .copilot || engine == .agy) ? 3 : 4
        default: return nil
        }
    }

    /// 跨引擎統一安全等級（0 最嚴、4 完全放行）：
    /// - plan(0) < default(1) < acceptEdits(2) < Claude/Codex auto(3) < bypassPermissions / Copilot·agy auto(4)
    /// 注意：Copilot 與 agy 的 auto 實際行為等同 bypassPermissions，故等級為 4，不得由 Claude/Codex 的 auto(3) 放寬取得。
    static func securityLevel(engine: Engine, mode: String) -> Int? {
        switch mode {
        case "plan": return 0
        case "default": return 1
        case "acceptEdits": return 2
        case "auto": return isSilentAuto(engine: engine, mode: mode) ? 4 : 3
        case "bypassPermissions": return 4
        default: return nil
        }
    }

    /// 建立者的跨引擎安全等級上限（未知分類、無效模式或終端機模式一律 fail-closed 不超過 default=1）。
    static func creatorSecurityLevel(category: String, mode: String, isTerminal: Bool) -> Int {
        let rawLevel: Int
        if let eng = engine(category: category) {
            rawLevel = securityLevel(engine: eng, mode: mode) ?? 1
        } else if category == "local" {
            rawLevel = securityLevel(engine: .claude, mode: mode) ?? 1
        } else {
            let base = securityLevel(engine: .claude, mode: mode) ?? 1
            return min(base, 1)
        }
        return isTerminal ? min(rawLevel, 1) : rawLevel
    }

    /// 將候選模式收緊到目標引擎上安全等級不超過 `maxLevel` 的最寬模式。
    static func cappedMode(engine: Engine, candidate: String, maxLevel: Int) -> (mode: String, wasCapped: Bool) {
        let valid = isValidMode(candidate) ? candidate : "default"
        let level = securityLevel(engine: engine, mode: valid) ?? 1
        if level <= maxLevel {
            return (valid, false)
        }
        let capped: String
        switch maxLevel {
        case ...0:
            capped = "plan"
        case 1:
            capped = "default"
        case 2:
            capped = "acceptEdits"
        case 3:
            // Copilot 與 agy 的 auto 等同全部放行（level 4），只能收緊到 acceptEdits（level 2）
            capped = (engine == .copilot || engine == .agy) ? "acceptEdits" : "auto"
        default:
            capped = valid
        }
        return (capped, true)
    }

    /// 共用確認視窗標題、內文與確認鈕（ChatPane 與 SettingsPages 共用）。
    static func confirmTitle(engine: Engine, mode: String) -> String {
        isSilentAuto(engine: engine, mode: mode) ? L("開啟「全都不問」？") : L("開啟「全部不問」？")
    }

    static func confirmMessage(engine: Engine, mode: String) -> String {
        isSilentAuto(engine: engine, mode: mode) ? confirmText : bypassConfirmText(engineName: engine.displayName)
    }

    static func confirmButtonTitle(engine: Engine, mode: String) -> String {
        isSilentAuto(engine: engine, mode: mode) ? L("全都不問") : L("全部不問")
    }

    /// agy 1.6.2 實測（12/22）：「每次都問」「改檔不問」都不會停下來問，指令和改檔直接執行；只有「只規劃」會停。畫面要照實寫。
    static func askIgnored(engine: Engine, mode: String) -> Bool {
        engine == .agy && (mode == "default" || mode == "acceptEdits")
    }
    /// 選了會問的模式、實際卻不會問時的說明。電腦的按鈕提示和手機的提醒都用這一句；其他情況是 nil
    static func askIgnoredWarning(engine: Engine, mode: String) -> String? {
        askIgnored(engine: engine, mode: mode) ? L("agy 在 codenv 裡目前不會詢問，指令和改檔都會直接執行。要它先別動手，用「只規劃」。") : nil
    }
    /// 輸入框按鈕的寫法，由長到短；放不下就用下一個，最重要的「會直接執行」一定留著。完整的字在提示裡
    static func buttonLabels(_ m: String, engine: Engine, pending: Bool) -> [String] {
        let tail = pending ? L("（待生效）") : "", full = label(m, engine: engine) + tail
        return askIgnored(engine: engine, mode: m) ? [full, L("直接執行") + tail, L("直接執行")] : [full]
    }

    /// 不帶符號的模式名稱（資訊卡、codenv-todo 輸出用）
    static func displayName(engine: Engine, mode: String) -> String {
        if isSilentAuto(engine: engine, mode: mode) { return L("全都不問") }
        if askIgnored(engine: engine, mode: mode) { return displayName(engine: .claude, mode: mode) + L("（agy 會直接執行）") }
        switch mode {
        case "acceptEdits": return L("改檔不問")
        case "plan": return L("只規劃")
        case "auto": return L("自動")
        case "bypassPermissions": return L("全部不問")
        default: return L("每次都問")
        }
    }

    /// 切到「全都不問」前的確認視窗文字（auto 對 Copilot／agy、bypassPermissions 對所有引擎）
    static var confirmText: String { L("選了會放行所有指令，也會放行寫入專案外的檔案，不會逐次詢問。只有在你願意自行承擔風險時才繼續。") }

    static let cycle = ["default", "acceptEdits", "plan", "auto", "bypassPermissions"]
    static func next(after m: String) -> String {
        guard let i = cycle.firstIndex(of: m) else { return cycle[0] }
        return cycle[(i + 1) % cycle.count]
    }
    /// 輸入框上那顆按鈕的字
    static func label(_ m: String, engine: Engine = .claude) -> String {
        if isSilentAuto(engine: engine, mode: m) { return L("⏵⏵ 全都不問") }
        if askIgnored(engine: engine, mode: m) { return label(m) + L("（agy 會直接執行）") }
        switch m {
        case "acceptEdits": return L("⏵⏵ 改檔不問")
        case "plan": return L("⏸ 只規劃")
        case "auto": return L("⏵⏵ 自動")
        case "bypassPermissions": return L("⏵⏵ 全部不問")
        default: return L("每次都問")
        }
    }

    /// 「全部不問」確認視窗的內文
    static func bypassConfirmText(engineName: String) -> String {
        L("\(engineName) 可能執行指令或改動工作區，不會逐次詢問核准。只有在你願意自行承擔風險時才繼續。")
    }
    /// 按各引擎實際收到的權限參數說明模式；僅供按鈕提示，不參與權限決策。
    static func tooltip(engine: Engine, mode: String) -> String {
        if let warning = askIgnoredWarning(engine: engine, mode: mode) { return warning }
        switch (engine, mode) {
        case (.claude, "default"): return L("每次都問（Claude）：執行需要權限的操作前會詢問")
        case (.claude, "acceptEdits"): return L("改檔不問（Claude）：自動接受檔案編輯；其他需要權限的操作仍會詢問")
        case (.claude, "plan"): return L("只規劃（Claude）：只讀探索與規劃，不修改檔案")
        case (.claude, "auto"): return L("自動（Claude）：使用 Claude Code 自動權限模式，由 Claude Code 判斷何時需要詢問")
        case (.claude, "bypassPermissions"): return L("全部不問（Claude）：略過權限提示，工具操作不逐次詢問")
        case (.codex, "default"): return L("每次都問（Codex）：未信任的指令先詢問；沙盒可讀寫專案資料夾")
        case (.codex, "acceptEdits"): return L("改檔不問（Codex）：專案資料夾內改檔、跑指令不問；要出去才問")
        case (.codex, "plan"): return L("只規劃（Codex）：唯讀沙盒；需要寫入時由 Codex 申請升權")
        case (.codex, "auto"): return L("自動（Codex）：專案資料夾內改檔、跑指令不問；要動資料夾外或連網才問")
        case (.codex, "bypassPermissions"): return L("全部不問（Codex）：不詢問核准，使用完整磁碟存取")
        case (.agy, "plan"): return L("只規劃（Hydrogen／agy）：使用 agy 的 plan 模式")
        case (.agy, "auto"): return L("全都不問（Hydrogen／agy）：所有指令與寫檔（含專案外）都直接放行，不詢問")
        case (.copilot, "auto"): return L("全都不問（Copilot）：所有權限請求（含任意指令、寫入專案外）都直接放行，不詢問")
        case (.copilot, "bypassPermissions"): return L("全部不問（Copilot）：所有權限請求都直接放行，不詢問")
        case (.agy, "bypassPermissions"): return L("全部不問（Hydrogen／agy）：完全不問")
        default: return L("權限模式：依目前引擎設定")
        }
    }
}

/// 沿用權限時的舊格快照（與 Store 解耦，讓純函式可直接以矩陣單測驗證）。
struct PermissionPredecessor: Equatable {
    let title: String
    let modelCategory: String
    let permissionMode: String?

    init(title: String, modelCategory: String, permissionMode: String?) {
        self.title = title
        self.modelCategory = modelCategory
        self.permissionMode = permissionMode
    }

    init(_ conversation: Conversation) {
        self.title = conversation.title
        self.modelCategory = conversation.modelCategory
        self.permissionMode = conversation.permissionMode
    }
}

/// `resolveNewChatPermission` 回傳值：`mode` 一律是明確有效字串（絕不為 nil），`source` 供 JSON 回傳、CLI 顯示與 EventLog 共用。
struct ResolvedChatPermission: Equatable {
    let mode: String
    let source: String
}

/// 建立者的權限上限快照（跨引擎與未確認模式皆適用；有未確認切換時與已確認模式取較嚴者）。
struct PermissionCreator: Equatable {
    let modelCategory: String
    let confirmedMode: String
    let pendingMode: String?
    let isTerminal: Bool

    init(
        modelCategory: String,
        confirmedMode: String,
        pendingMode: String? = nil,
        isTerminal: Bool = false
    ) {
        self.modelCategory = modelCategory
        self.confirmedMode = confirmedMode
        self.pendingMode = pendingMode
        self.isTerminal = isTerminal
    }

    /// 建立者可授權的最高跨引擎安全等級；若有尚未確認的切換，一律取已確認與待確認兩者較嚴者。
    var ceilingLevel: Int {
        let confirmedLevel = PermissionMode.creatorSecurityLevel(
            category: modelCategory,
            mode: confirmedMode,
            isTerminal: isTerminal
        )
        guard let pendingMode else { return confirmedLevel }
        let pendingLevel = PermissionMode.creatorSecurityLevel(
            category: modelCategory,
            mode: pendingMode,
            isTerminal: isTerminal
        )
        return min(confirmedLevel, pendingLevel)
    }
}

/// 總指揮新建（`codenv-todo new`）與交接（`codenv-todo handoff`）單一權限決策函式（規格 §4、§6、§10）：
/// - 回傳的 `mode` 一律為明確字串（截斷 `ChatSession` 的 `?? Prefs.permissionMode` fallback）。
/// - 同引擎沿用：先取舊格有效權限（舊格 nil 先轉有效值再明確寫入；絕不與預設取較寬）；舊格值無法辨識則收緊為 `"default"`。
/// - 跨引擎沿用：不沿用舊格，套用新引擎設定預設值，來源標 `"引擎不同，用預設"`。
/// - 無舊格或舊格非四引擎（local／apple）：若設定頁對此引擎有明確指定（`engineDefault != nil`）照指定值，否則用 `effectiveGeneralDefault`。
/// - **統一建立者上限**：所有分支決策完成後，只要有建立者（`creator` 或 `creatorMode`），結果一律不得比建立者寬（含同名封存舊格、明確引擎預設、非 Claude 建立者、跨引擎建立、Copilot／agy `auto` 視為全部放行、終端機與未確認模式切換取較嚴者）。
func resolveNewChatPermission(
    engine: PermissionMode.Engine,
    predecessor: PermissionPredecessor?,
    engineDefault: String?,
    generalDefault: String?,
    creatorMode: String? = nil,
    creator: PermissionCreator? = nil
) -> ResolvedChatPermission {
    let effectiveCreator: PermissionCreator? = creator ?? creatorMode.map {
        PermissionCreator(modelCategory: engine.rawValue, confirmedMode: $0, pendingMode: nil, isTerminal: false)
    }

    func resolveDefault(crossEngine: Bool) -> ResolvedChatPermission {
        let mode: String
        let followGeneral: Bool
        if let engineDefault {
            mode = PermissionMode.allowedCommanderDefaultModes.contains(engineDefault) ? engineDefault : "default"
            followGeneral = false
        } else {
            mode = PermissionMode.effectiveGeneralDefault(generalDefault)
            followGeneral = true
        }
        if crossEngine {
            return ResolvedChatPermission(mode: mode, source: "引擎不同，用預設")
        }
        if mode == "default" {
            return ResolvedChatPermission(mode: "default", source: "每次都問")
        }
        if followGeneral {
            // Copilot：使用者自己開、沒選過模式的聊天室是每次都問，跟這裡不一樣，來源要講清楚跟的是哪個設定
            return ResolvedChatPermission(mode: mode, source: engine == .copilot ? "預設（跟「Claude 動檔案、跑指令前」）" : "預設（跟一般新聊天室）")
        }
        return ResolvedChatPermission(mode: mode, source: "預設")
    }

    let base: ResolvedChatPermission
    let usedPredecessor: Bool
    if let predecessor, let oldEngine = PermissionMode.engine(category: predecessor.modelCategory) {
        if oldEngine != engine {
            base = resolveDefault(crossEngine: true)
            usedPredecessor = false
        } else {
            usedPredecessor = true
            let trimmedTitle = predecessor.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let oldTitle = trimmedTitle.isEmpty ? "舊格" : trimmedTitle
            if let stored = predecessor.permissionMode {
                if !PermissionMode.isValidMode(stored) {
                    base = ResolvedChatPermission(mode: "default", source: "沿用舊格（\(oldTitle)：值無法辨識，用最嚴）")
                } else {
                    let source = PermissionMode.isSilentAuto(engine: engine, mode: stored)
                        ? "沿用舊格（\(oldTitle)，全都不問）"
                        : "沿用舊格（\(oldTitle)）"
                    base = ResolvedChatPermission(mode: stored, source: source)
                }
            } else {
                let effectiveOld = PermissionMode.effectiveMode(category: predecessor.modelCategory, stored: nil, generalDefault: generalDefault)
                let source = PermissionMode.isSilentAuto(engine: engine, mode: effectiveOld)
                    ? "沿用舊格（\(oldTitle)，全都不問）"
                    : "沿用舊格（\(oldTitle)）"
                base = ResolvedChatPermission(mode: effectiveOld, source: source)
            }
        }
    } else {
        base = resolveDefault(crossEngine: false)
        usedPredecessor = false
    }

    guard let effectiveCreator else {
        return base
    }

    // Codex 的 acceptEdits 與 auto 都能在工作區跑指令，跨引擎只允許改檔時必須再收緊。
    let ceiling = effectiveCreator.ceilingLevel
    let editsOnly = engine == .codex && effectiveCreator.modelCategory != "codex" && ceiling == 2
    let (capped, wasCapped) = PermissionMode.cappedMode(
        engine: engine,
        candidate: base.mode,
        maxLevel: editsOnly ? 1 : ceiling
    )
    let isPureClaudeFollowDefault = (engine == .claude
        && !usedPredecessor
        && predecessor.flatMap({ PermissionMode.engine(category: $0.modelCategory) }) == nil
        && engineDefault == nil
        && effectiveCreator.modelCategory == "claude"
        && !effectiveCreator.isTerminal
        && effectiveCreator.pendingMode == nil)

    if wasCapped {
        if isPureClaudeFollowDefault && capped == effectiveCreator.confirmedMode {
            return ResolvedChatPermission(mode: capped, source: "預設（跟建立者）")
        }
        return ResolvedChatPermission(mode: capped, source: "\(base.source)（不超過建立者上限）")
    }

    if isPureClaudeFollowDefault
        && base.source == "預設（跟一般新聊天室）"
        && capped == effectiveCreator.confirmedMode {
        return ResolvedChatPermission(mode: capped, source: "預設（跟建立者）")
    }
    return ResolvedChatPermission(mode: capped, source: base.source)
}

/// Claude 本機 session 之間使用 SendMessage 時，判定兩端權限模式是否跨越 bypassPermissions 邊界並組裝警告文字。
/// 依據官方文件：一邊是 bypassPermissions、另一邊是非 bypass（default／acceptEdits／auto／dontAsk／plan）→ 訊息會被保留等使用者核准；同類直接送達。
/// 只負責判定與組裝提示文字，不改任何權限或建立行為。
enum SendMessagePermissionWarning {
    /// 已知的 Claude 權限模式（含官方 dontAsk 與 codenv 既有模式）。
    static let knownClaudeModes: Set<String> = [
        "plan", "default", "acceptEdits", "auto", "dontAsk", "bypassPermissions"
    ]

    /// 判斷單一模式是否為 bypassPermissions；nil、空白或無法辨識的值回 nil（視為查不到）。
    static func isBypassMode(_ rawMode: String?) -> Bool? {
        guard let rawMode else { return nil }
        let mode = rawMode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard knownClaudeModes.contains(mode) else { return nil }
        return mode == "bypassPermissions"
    }

    /// 取得既有 Claude 聊天室的有效已知權限模式：
    /// - 有存值（stored != nil）時只認 knownClaudeModes，無法辨識回 nil（不硬猜成 default）。
    /// - 沒存值（stored == nil）時回退到 generalDefault（Prefs.permissionMode）；nil 或空字串代表「預設（每次問）」視為 `"default"`，無法辨識回 nil（視為查不到）。
    static func effectiveKnownClaudeMode(stored: String?, generalDefault: String?) -> String? {
        if let stored {
            let trimmed = stored.trimmingCharacters(in: .whitespacesAndNewlines)
            return knownClaudeModes.contains(trimmed) ? trimmed : nil
        }
        guard let generalDefault else { return "default" }
        let trimmed = generalDefault.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "default" }
        return knownClaudeModes.contains(trimmed) ? trimmed : nil
    }

    /// 判斷新聊天室與對方（呼叫者或所屬總指揮）是否跨 bypassPermissions 邊界。
    /// 非 Claude 聊天室（任一方引擎非 "claude"）或查不到任一方模式時回 false。
    static func hasBypassMismatch(
        newEngine: String,
        newMode: String?,
        peerEngine: String? = "claude",
        peerMode: String?
    ) -> Bool {
        guard newEngine.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "claude",
              (peerEngine ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "claude",
              let newIsBypass = isBypassMode(newMode),
              let peerIsBypass = isBypassMode(peerMode) else {
            return false
        }
        return newIsBypass != peerIsBypass
    }

    /// 組裝單行警告文字；不需要警告（同類、非 Claude、或查不到任一方模式）時回 nil。
    static func warningMessage(
        newEngine: String,
        newMode: String?,
        peerEngine: String? = "claude",
        peerMode: String?,
        peerLabel: String? = nil
    ) -> String? {
        guard hasBypassMismatch(
            newEngine: newEngine,
            newMode: newMode,
            peerEngine: peerEngine,
            peerMode: peerMode
        ),
        let x = newMode?.trimmingCharacters(in: .whitespacesAndNewlines),
        let y = peerMode?.trimmingCharacters(in: .whitespacesAndNewlines) else {
            return nil
        }
        let cleanedPeer = (peerLabel ?? "")
            .components(separatedBy: .newlines)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let who = cleanedPeer.isEmpty ? "你" : cleanedPeer
        return "注意：新聊天室的權限模式是 \(x)，\(who) 是 \(y)；兩邊用 SendMessage 傳的訊息會被保留、要使用者核准才送到。"
    }
}

/// 模型選單的一項（Claude 啟動時回報的清單）
struct ModelChoice: Codable, Equatable {
    let value: String          // 傳給 --model／set_model 的
    let resolved: String       // 實際的模型全名
    let name: String           // 顯示的名字
    let detail: String
    /// 這個模型可以選的思考強度（舊存檔沒有這欄）
    var efforts: [String]? = nil

    init?(_ d: [String: Any]) {
        guard let v = d["value"] as? String else { return nil }
        value = v
        resolved = d["resolvedModel"] as? String ?? v
        name = d["displayName"] as? String ?? v
        detail = d["description"] as? String ?? ""
        efforts = d["supportedEffortLevels"] as? [String]
    }
    init(value: String, resolved: String, name: String, detail: String) {
        self.value = value; self.resolved = resolved; self.name = name; self.detail = detail
    }

    /// 上次 Claude 回報的清單（還沒開過程序時先用這份）
    static var known: [ModelChoice] {
        if let d = appDefaults.data(forKey: "modelChoices"), let l = try? JSONDecoder().decode([ModelChoice].self, from: d), !l.isEmpty { return l }
        return [ModelChoice(value: "default", resolved: "", name: L("預設"), detail: ""),
                ModelChoice(value: "opus", resolved: "", name: "Opus", detail: ""),
                ModelChoice(value: "fable", resolved: "", name: "Fable", detail: ""),
                ModelChoice(value: "sonnet", resolved: "", name: "Sonnet", detail: ""),
                ModelChoice(value: "haiku", resolved: "", name: "Haiku", detail: "")]
    }
    static func remember(_ l: [ModelChoice]) {
        if let d = try? JSONEncoder().encode(l) { appDefaults.set(d, forKey: "modelChoices") }
    }
}

/// 自己架的本機模型伺服器（要能講 Anthropic Messages API，例如 llama.cpp 的 llama-server、LiteLLM 轉接）
struct LocalModel: Equatable, Identifiable {
    var id = UUID()
    var name: String           // 選單上顯示的
    var baseURL: String        // 例如 http://127.0.0.1:8080
    var model: String          // 傳給 --model 的名字
    /// 只有「舊版存在設定裡、還沒搬進鑰匙圈」的金鑰會留在這裡；搬完就是空的（KeyVault.swift，金鑰分頁）
    var token: String = ""

    /// 這個伺服器的金鑰放在鑰匙圈的哪個 service（codenv-localmodel-<id 前 8 碼>）
    var secretService: String { KeyVault.service("localmodel-" + id.uuidString.lowercased().prefix(8)) }
    /// 實際要用的金鑰：鑰匙圈裡的；搬家失敗時才用留在設定裡的舊值
    var secret: String { token.isEmpty ? (KeyVault.read(service: secretService) ?? "") : token }

    static var all: [LocalModel] {
        get {
            var list = (appDefaults.data(forKey: "localModels")).flatMap { try? JSONDecoder().decode([LocalModel].self, from: $0) } ?? []
            // 舊設定裡的金鑰自動搬進鑰匙圈，搬成功就從設定檔拿掉（這等於替舊待決定「本機模型金鑰要不要搬進鑰匙圈」選了搬）
            var moved = false
            for i in list.indices where !list[i].token.isEmpty {
                if KeyVault.set(service: list[i].secretService, key: list[i].token) == nil { list[i].token = ""; moved = true }
            }
            if moved { appDefaults.set(try? JSONEncoder().encode(list), forKey: "localModels") }
            return list
        }
        set { appDefaults.set(try? JSONEncoder().encode(newValue), forKey: "localModels") }
    }
}

extension LocalModel: Codable {
    enum CodingKeys: String, CodingKey { case id, name, baseURL, model, token }
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decode(String.self, forKey: .name)
        baseURL = try c.decode(String.self, forKey: .baseURL)
        model = try c.decode(String.self, forKey: .model)
        token = try c.decodeIfPresent(String.self, forKey: .token) ?? ""
    }
    func encode(to e: Encoder) throws {
        var c = e.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id); try c.encode(name, forKey: .name)
        try c.encode(baseURL, forKey: .baseURL); try c.encode(model, forKey: .model)
        if !token.isEmpty { try c.encode(token, forKey: .token) }     // 只有還沒搬進鑰匙圈的舊值才寫（寫不進鑰匙圈時不能把它弄丟）
    }
}

enum Effort {
    /// 思考強度一律顯示英文代號（不經 L()）：low／medium／high／xhigh／max／ultra，xhigh 與 high 才分得出來
    static let order = ["low", "medium", "high", "xhigh", "max"]
    static func name(_ v: String) -> String { v }
}

/// 背景寫入佇列用的開關：主執行緒關、背景執行緒讀
final class WriteGate: @unchecked Sendable {
    private let lock = NSLock()
    private var open = true
    var isOpen: Bool { lock.lock(); defer { lock.unlock() }; return open }
    func close() { lock.lock(); open = false; lock.unlock() }
}

/// 一個被要求結束的聊天程序樹。只對「這個 session 自己建的」群組（group＝子程序 pid）送訊號，不碰 codenv 自己或別人的程序
final class ChatDrain {
    let process: Process
    let group: pid_t?
    init(process: Process, group: pid_t?) {
        self.process = process; self.group = group
    }

    /// 群組確認空了就鎖死成「已結束」：之後就算 pid 被系統回收、剛好變成別的群組的編號，也不會誤判成還活著或誤殺。
    /// （群組還有成員時 pgid 不會被回收；只有「群組空了之後 pid 空間繞一圈又剛好成為群組組長」才可能，鎖死後這個窗口只剩第一次判斷之前）
    private let lock = NSLock()
    private var groupGone = false
    var isAlive: Bool {
        if process.isRunning { return true }
        guard let g = group else { return false }
        lock.lock(); defer { lock.unlock() }
        if groupGone { return false }
        if kill(-g, 0) == 0 || errno == EPERM { return true }
        groupGone = true
        return false
    }
    func sendTerm() {
        if let g = group { _ = kill(-g, SIGTERM) } else { process.terminate() }
    }
    func sendKill() {
        let pid = process.processIdentifier
        if let g = group, isAlive { _ = kill(-g, SIGKILL) }
        if process.isRunning { _ = kill(pid, SIGKILL) }
    }
    /// 背景等：最多 5 秒（SIGTERM 階段），還活著就 SIGKILL，確認結束後在主執行緒呼叫 done
    func watchInBackground(done: @escaping () -> Void) {
        DispatchQueue.global(qos: .utility).async { [self] in
            let end = Date().addingTimeInterval(5)
            while isAlive && Date() < end { Thread.sleep(forTimeInterval: 0.025) }
            if isAlive {
                EventLog.log("聊天程序", "程序群組 \(process.processIdentifier) 5 秒沒結束，強制結束")
                sendKill()
                let end2 = Date().addingTimeInterval(3)
                while isAlive && Date() < end2 { Thread.sleep(forTimeInterval: 0.025) }
            }
            DispatchQueue.main.async(execute: done)
        }
    }
}
