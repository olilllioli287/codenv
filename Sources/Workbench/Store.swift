import AppKit
import Combine

// 工作台的資料：專案（一個資料夾）底下有很多對話（每個對話是一格跑 Claude Code 的終端機）。
// 存在 ~/Library/Application Support/<資料夾（Edition.supportDir）>/state.json，關掉再開都還在。

struct Project: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var path: String
    var expanded = true
    /// 「封存」那一區有沒有展開
    var archiveOpen: Bool? = nil
    /// 這個資料夾的對話預設歸在哪一組（Groups.swift）
    var groupID: UUID? = nil
}

/// `codenv-todo send` 派工帳本狀態（相容舊存檔：缺 `state` 時以 `started ? .running : .queued` 解讀）。
enum CommanderDispatchState: String, Codable, Hashable {
    case queued
    case sending
    case running
    case completed
    case interruptedUnacked = "interrupted_unacked"
    case interruptedUncertain = "interrupted_uncertain"
    case interruptedMidTurn = "interrupted_mid_turn"
    case resuming
    case expired
    case cancelled
    case superseded

    var isTerminal: Bool {
        switch self {
        case .completed, .cancelled, .superseded:
            return true
        default:
            return false
        }
    }

    var isActionable: Bool {
        switch self {
        case .interruptedUnacked, .interruptedUncertain, .interruptedMidTurn, .expired:
            return true
        default:
            return false
        }
    }

    var isListable: Bool { !isTerminal }
}

/// `codenv-todo send` 派工的一則訊息；收到該訊息回送後，等同一輪 result 才通知派工者。
struct CommanderDispatch: Codable, Hashable {
    static let terminalRetentionAge: TimeInterval = 7 * 86400
    static let terminalRetentionMaxCount = 100

    var messageID: String
    var assignerID: UUID
    var sequence: Int
    var started = false
    var state: CommanderDispatchState? = nil
    var createdAt: Date? = nil
    var finishedAt: Date? = nil
    var excerpt: String? = nil
    var waitMode: Bool? = nil
    var transcriptOffsets: [String: UInt64]? = nil
    var parentMessageID: String? = nil
    var resumeMessageID: String? = nil
    var preResumeState: CommanderDispatchState? = nil
    /// 那一輪結束了，但沒有對這件的回答（同一輪後面又收到別則）。state 記成 cancelled：不新增狀態，舊版才讀得懂
    var unanswered: Bool? = nil

    /// 舊存檔無 `state` 時依 `started` 回退為 `.running` 或 `.queued`。
    var effectiveState: CommanderDispatchState {
        state ?? (started ? .running : .queued)
    }

    var isTerminal: Bool { effectiveState.isTerminal }

    /// 轉為輕量終結冪等紀錄（移除原文摘錄與位移表，僅留冪等防重送與父子連結所需欄位）。
    func lightweightTerminal(
        state finalState: CommanderDispatchState,
        finishedAt: Date,
        resumeMessageID: String? = nil
    ) -> CommanderDispatch {
        var copy = self
        copy.started = false
        copy.state = finalState
        copy.finishedAt = finishedAt
        copy.excerpt = nil
        copy.transcriptOffsets = nil
        copy.preResumeState = nil
        if let resumeMessageID {
            copy.resumeMessageID = resumeMessageID
        }
        return copy
    }

    /// 保留全部非終結紀錄，並將終結紀錄裁切至最近 `maxAge`（預設 7 天）與最多 `maxTerminalCount`（預設 100 筆）。
    static func pruned(
        _ rows: [CommanderDispatch],
        now: Date = Date(),
        maxAge: TimeInterval = terminalRetentionAge,
        maxTerminalCount: Int = terminalRetentionMaxCount
    ) -> [CommanderDispatch] {
        var active: [CommanderDispatch] = []
        var terminal: [(index: Int, record: CommanderDispatch)] = []
        for (idx, row) in rows.enumerated() {
            if row.isTerminal {
                let stamp = row.finishedAt ?? row.createdAt
                if let stamp, now.timeIntervalSince(stamp) > maxAge { continue }
                terminal.append((idx, row.lightweightTerminal(state: row.effectiveState, finishedAt: stamp ?? now, resumeMessageID: row.resumeMessageID)))
            } else {
                active.append(row)
            }
        }
        if terminal.count > maxTerminalCount {
            let kept = terminal.sorted { lhs, rhs in
                let lt = lhs.record.finishedAt ?? lhs.record.createdAt ?? .distantPast
                let rt = rhs.record.finishedAt ?? rhs.record.createdAt ?? .distantPast
                if lt != rt { return lt < rt }
                return lhs.index < rhs.index
            }.suffix(maxTerminalCount)
            let keptIndices = Set(kept.map(\.index))
            terminal = terminal.filter { keptIndices.contains($0.index) }
        }
        // 保留既有順序：終結紀錄先（較早）或維持原相對次序，讓 `.last` 仍指向最新派工。
        var merged: [(index: Int, record: CommanderDispatch)] = []
        merged.reserveCapacity(active.count + terminal.count)
        let activeByID = Dictionary(active.map { ($0.messageID.lowercased(), $0) }, uniquingKeysWith: { _, b in b })
        let terminalByIdx = Dictionary(terminal.map { ($0.index, $0.record) }, uniquingKeysWith: { _, b in b })
        var seen = Set<String>()
        for (idx, row) in rows.enumerated() {
            if let term = terminalByIdx[idx] {
                merged.append((idx, term))
                seen.insert(term.messageID.lowercased())
            } else if !row.isTerminal, let act = activeByID[row.messageID.lowercased()], seen.insert(act.messageID.lowercased()).inserted {
                merged.append((idx, act))
            }
        }
        return merged.map(\.record)
    }

    /// 本輪 result 完成之派工中，需要寄送「施工完成通知」的非 --wait 派工清單。
    static func notifiableAfterResult(_ finished: [CommanderDispatch]) -> [CommanderDispatch] {
        finished.filter { $0.waitMode != true }
    }

    static func makeExcerpt(_ raw: String, limit: Int = 120) -> String {
        let singleLine = KeyScan.redact(raw, strongOnly: false)
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard singleLine.count > limit else { return singleLine }
        return String(singleLine.prefix(limit)) + "…"
    }
}

struct Conversation: Codable, Identifiable, Hashable {
    var id = UUID()
    var projectID: UUID
    var title: String
    /// 交給 Claude Code 的對話編號：新開用 --session-id，之後用 --resume 接回同一段
    var claudeSession = UUID()
    var claudeAccountID: UUID?
    var claudeFallbackID: UUID?
    var fallbackWeekly: Bool?
    var fallbackFive: Bool?
    var fallbackDaily: Bool?
    var maxTrip: MaxTrip?
    var automaticMoves: [Date]?
    var claudeAwaitingResume: UUID?
    var claudeHistoryExpected: Bool?
    var createdAt = Date()
    var lastOpened = Date()
    /// 使用者自己改過名字就不再跟著終端機標題變
    var renamed = false
    /// 名字是總指揮（codenv-todo rename／new）取的，不是使用者自己取的；使用者手動改名就清掉。總指揮只能改這種名字
    var namedByCommander: Bool? = nil
    /// 使用者在右鍵勾了「讓總指揮改名」：這段使用者自己取的名字，總指揮也可以改（改完算總指揮取的，勾選留著）
    var commanderMayRename: Bool? = nil
    /// 用終端機（舊的方式）打開，而不是聊天介面；nil＝聊天
    var terminal: Bool? = nil
    /// 這段對話選的模型（Claude 的別名或全名，例如 opus、fable；本機模型用「local:<名稱>」）；nil＝預設
    var model: String? = nil
    /// 思考強度（low、medium、high、xhigh、max）；nil＝跟 Claude 的設定
    var effort: String? = nil
    /// 權限模式（⇧ Tab 換的）；nil＝照設定頁
    var permissionMode: String? = nil
    /// 總指揮派工用的獨立 Git 工作目錄；左欄仍歸原專案。既有 Claude 對話不會被搬到 worktree。
    var worktreePath: String? = nil
    var worktreeBranch: String? = nil
    /// 這段的 Claude 跑在 nono 沙盒裡（右鍵「在沙盒裡跑」；NonoSandbox.swift）。nil／false＝一般
    var sandbox: Bool? = nil
    /// 自己指定的組（沒指定就跟著資料夾的預設組）
    var groupID: UUID? = nil
    /// 側欄的固定順序（小的在上面）；點開不會變，拖曳或右鍵「上移／下移」才變
    var order: Double? = nil
    /// 右鍵「封存」的：true＝自己封存（打開也留在封存）；nil＝照一個禮拜沒碰的規則
    var manualArchive: Bool? = nil
    var archiveReadmeAt: Date? = nil
    /// 側欄「新對話」（⌘ N）開的草稿：只列在「最近項目」，沒聊就自動刪（Drafts.swift）；nil＝一般對話
    var draft: Bool? = nil
    /// 瀏覽器格子（BrowserPane.swift）：目前的網址；nil＝聊天／終端機
    var browser: String? = nil
    /// 在哪個掛件框裡（Bundles.swift）；nil＝沒有
    var bundle: UUID? = nil
    /// 這格瀏覽器是哪個掛件框的掛件（不列在側欄）；nil＝一般的
    var gadgetOf: UUID? = nil
    /// 這格瀏覽器在 Gemini、NotebookLM 各自最後停在哪個網址（key＝GadgetKind.rawValue：gemini／notebooklm）；
    /// ⌥ 八宮格在這一格原地切換網站時，切回去接續最後那段對話／筆記本。掛件格也一樣（跟著同一筆 Conversation 存檔，不另存一份）。舊存檔沒有這欄就是 nil
    var lastURLs: [String: String]? = nil
    /// 上次交接成功的時間（每日交接用，DailyHandoff.swift）；交接出來的新聊天室繼承這個時間。nil＝從沒交接過
    var lastHandoffAt: Date? = nil
    /// 啟動 claude 時載入哪些 MCP（full／lite／none，McpMode.swift）；nil＝完整。下次啟動生效。`codenv-todo new` 開的分支預設 lite
    var mcp: String? = nil
    /// 聊天室說明（類似 Discord 頻道主題，上限 1024 字）：這個聊天室負責什麼。給它自己的 Claude（系統提示「你負責…」）、總指揮的名單、使用者的資訊卡看。舊存檔沒有這欄＝nil
    var topic: String? = nil
    /// 說明是總指揮（codenv-todo topic／new --topic）寫的；使用者在 App 裡改過就清掉。總指揮只能改這種說明或空的說明（除非右鍵勾了「讓總指揮改名」）
    var topicByCommander: Bool? = nil
    /// 總指揮派工帳本（含進行中、重啟中斷與近期終結冪等視窗）；舊 state 沒有此欄時為空。
    var commanderDispatches: [CommanderDispatch]? = nil
    /// 每個聊天室單獨遞增，讓完成通知可以對回派工序號。
    var commanderDispatchSequence: Int? = nil
    /// 主動中斷或派工中斷時標記尚未做完的時間；舊 state 沒有此欄時為 nil（nil 不寫出）。
    var interruptedAt: Date? = nil
    /// 舊模型已下架並自動遷移時，留待使用者首次看到該聊天室時顯示一次的提示文字；顯示後清除並落盤，舊 state 沒有此欄時為 nil。
    var pendingModelMigrationNotice: String? = nil
    /// 由哪個聊天室交接而來：交接收尾時才寫（舊的已封存、這間接手）；合併預檢靠它認新舊兩間。舊 state 沒有這欄＝沒有交接關係
    var handoffFrom: UUID? = nil
}

extension Conversation {
    /// 模型類別（事件紀錄與分類用，不含標題或細節參數）：claude、agy、codex、copilot、local、apple、browser
    var modelCategory: String {
        if browser != nil { return "browser" }
        let m = (model ?? "").lowercased()
        if m.hasPrefix("agy") || m.hasPrefix("gemini") { return "agy" }
        if m.hasPrefix("codex") || m.hasPrefix("chatgpt") { return "codex" }
        if m.hasPrefix("copilot") { return "copilot" }
        if m.hasPrefix("local") || m.hasPrefix("mlx") { return "local" }
        if m.hasPrefix("apple") { return "apple" }
        return "claude"
    }
}

final class Store: ObservableObject {
    static let hydrogenModelMigrationDoneKey = "agyHydrogenModelMigration.1"

    @Published var projects: [Project] = []
    /// 總指揮 Git 分頁的額外 repo 路徑（跟隨 state.json 保存）
    @Published var relatedGitRepos: [String] = []
    lazy var claudeAccountManager = ClaudeAccountManager(store: self)
    @Published var claudeAccounts: [ClaudeAccount] = []
    @Published var conversations: [Conversation] = [] { didSet { recordSandboxChats() } }
    let sandboxRegister: SandboxRegister
    /// 沙盒名冊寫不進去（MainWindowController 接，跳出來告訴使用者；回傳跳成了沒有）
    var onSandboxRegisterProblem: ((String) -> Bool)?
    /// 「選取整個 Window」（點上方 Window 分頁、或 ⌘ 數字之後，當成框選目前 Window 的全部格子；此時 F2 改的是 Window 名字）。
    /// 點任一格、換紫框、打字就離開；不存檔
    @Published var windowSelected = false
    private var readyForSelectionClear = false
    private var selectionClearSeq = 0
    /// 現用聊天室或目前 Session 同步完成（屬性已更新）後的單一通知，驅動右欄關聯圖紫框跟隨。
    let selectionSynced = PassthroughSubject<UUID?, Never>()
    @Published var selected: UUID? {        // 目前打開的對話
        didSet {
            if let id = selected, let c = conversation(id) {
                if wantsVocab(c) { lastVocabSelected = id }
                else { lastLegacySelected = id }
            }
            if selected != oldValue { selectionSynced.send(selected) }
            guard readyForSelectionClear, selected != oldValue else { return }
            selectionClearSeq &+= 1
            let seq = selectionClearSeq
            guard let id = selected else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                guard let self, self.selectionClearSeq == seq, self.selected == id, NSApp?.isActive == true else { return }
                self.clearInterrupted(id)
            }
        }
    }
    @Published var selectedProject: UUID? {   // 「新對話」要開在哪個專案
        didSet {
            if let pid = selectedProject, let p = project(pid),
               vocabGroupID == nil || p.groupID != vocabGroupID {
                lastLegacySelectedProject = pid
            }
        }
    }
    /// 我們自己建立的單字專區群組與聊天室明確標記（不以群組名稱推斷；使用者既有「單字學習」群組一律視為一般群組）。
    @Published var vocabGroupID: UUID? = nil
    @Published var vocabConversationIDs: Set<UUID> = []
    /// 切到單字區存檔時保留給舊版與首頁／codelab 的選取紀錄。
    private var lastLegacySelected: UUID? = nil
    private var lastLegacySelectedProject: UUID? = nil
    private var lastVocabSelected: UUID? = nil
    private var lastVocabCurrentSession: UUID? = nil
    /// 每段對話現在的狀態（側欄燈號用，不存檔）：工作中、等你；做完但還沒看的放 unread
    @Published var status: [UUID: ChatStatus] = [:] {
        didSet {   // 從閒著變成工作中／等你的那一刻（「正在跑」的 main 那行算時間用）
            for id in Set(status.keys).union(oldValue.keys) {
                let now = status[id] ?? .idle, was = oldValue[id] ?? .idle
                if now == .idle { busySince[id] = nil } else if was == .idle { busySince[id] = Date() }
                if now == .idle && was != .idle {
                    DispatchQueue.main.async { [weak self] in self?.refreshActivity() }
                }
            }
        }
    }
    private(set) var busySince: [UUID: Date] = [:]
    /// 每段對話 Claude 實際回報在用的模型（claude-opus-5-5…，不存檔）：沒自己選模型時「預設」到底是哪個，看這裡
    @Published var liveModel: [UUID: String] = [:]
    /// 每段對話尚未獲引擎確認的權限模式切換目標（不存檔）：新建聊天室時須與已確認模式取較嚴者，不可繼承尚未確認的放寬。
    var pendingPermissionModes: [UUID: String] = [:]
    var launchPermissionModes: [UUID: String] = [:]
    /// 在背景替這段對話跑的模型（本機模型自動壓縮時請 Claude Haiku 整理摘要）：右側欄「使用中」也列出來
    @Published var backgroundModel: [UUID: String] = [:]

    /// 右側欄顯示的模型名稱：自己選過的照選的；沒選（預設）而 Claude 回報過實際模型的，照實際的（輸入框寫 Opus、右側欄卻寫 Sonnet）
    func displayModel(_ id: UUID) -> String {
        guard let c = conversation(id) else { return UsagePool.modelName(nil) }
        if c.isBrowser { return L("瀏覽器") }
        let m = c.terminal == true ? nil : c.model
        // 還沒跑起來的：用上次「預設」實際跑出來的模型（Claude 清單說預設是 Sonnet，實際卻可能是 Opus）
        if m == nil || m == "default", let live = liveModel[id] ?? appDefaults.string(forKey: "lastDefaultModel"), !live.isEmpty {
            return ModelChoice.known.first { $0.resolved == live && $0.value != "default" }?.name ?? live
        }
        return UsagePool.modelName(m)
    }
    @Published var unread: Set<UUID> = []
    /// 每段對話最後一次有新內容的時間（讀紀錄檔的修改時間；不存檔，啟動和切回 App 時重讀）
    @Published var lastActivity: [UUID: Date] = [:]
    /// 本次啟動當下就已封存的聊天室（規格 07-6：封存「當下」才寫 README，啟動時的舊封存不補寫）
    var archivedAtLaunch: Set<UUID>? = nil
    /// 版面：Session → Window → Pane（Layout.swift）
    @Published var sessions: [SessionLayout] = []
    /// 側欄最上層的分組（A 組、B 組…）；空的就照舊只列資料夾
    @Published var groups: [ConvGroup] = []
    /// 瀏覽器格子的縮放比例，每個網站一份（gemini.google.com → 1.25）；100% 的不記
    @Published var browserZoom: [String: Double] = [:]
    @Published var currentSession: UUID? {
        didSet {
            if let id = currentSession, sessions.first(where: { $0.id == id })?.area == Store.vocabArea {
                lastVocabCurrentSession = id
            }
            followSessionArea()
            if currentSession != oldValue { selectionSynced.send(selected) }
        }
    }
    static let workspaceAreaKey = "workspaceArea"
    static let workspaceAreaV2Key = "workspaceAreaV2"

    /// 讀取啟動專區：優先讀新版鍵（支援 vocab），沒有時沿用舊版 workspaceArea／sidebarMode（home／codelab）。
    static func initialWorkspaceArea(defaults d: UserDefaults = appDefaults) -> String {
        if let v2 = d.string(forKey: workspaceAreaV2Key),
           v2 == Store.vocabArea || v2 == Store.codeLabArea || v2 == "home" {
            return v2
        }
        let saved = d.string(forKey: workspaceAreaKey) ?? d.string(forKey: "sidebarMode")
        return saved == Store.codeLabArea ? Store.codeLabArea : "home"
    }

    /// 持久化目前專區：舊鍵 workspaceArea 只寫舊版認得的 home／codelab；vocab 另存於 workspaceAreaV2。
    static func persistWorkspaceArea(_ raw: String, defaults d: UserDefaults = appDefaults) {
        let normalized = normalizedArea(raw)
        d.set(normalized, forKey: workspaceAreaV2Key)
        if normalized == "home" || normalized == Store.codeLabArea {
            d.set(normalized, forKey: workspaceAreaKey)
        } else {
            let legacy = d.string(forKey: workspaceAreaKey)
            if legacy != "home" && legacy != Store.codeLabArea {
                d.set("home", forKey: workspaceAreaKey)
            }
        }
    }

    /// 目前看哪一區：home＝首頁、codelab＝程式碼學習專區、vocab＝單字學習專區（側欄最左邊的圖示列）。各區各有自己的一套 Session／Window（Layout.swift）
    @Published var area: String = {
        let area = Store.initialWorkspaceArea(defaults: appDefaults)
        Store.persistWorkspaceArea(area, defaults: appDefaults)
        return area
    }() {
        didSet { Store.persistWorkspaceArea(area, defaults: appDefaults) }
    }

    private let url: URL
    private let vocabURL: URL
    /// 存檔所在的資料夾（分類檔 classification.json 與單字區狀態 vocab-state.json 也放這裡）
    var directory: URL { url.deletingLastPathComponent() }
    private var saveWork: DispatchWorkItem?
    /// 上次把 state.json 複製成 state.json.bak 的時間：每次開 App 第一次存檔前備一份，之後最多一小時一次
    private var lastBackup: Date?
    /// 連續存檔失敗幾次（成功就歸零）；第一次失敗通知畫面（onSaveProblem），之後每 30 秒自己再試
    private(set) var saveFailures = 0
    /// 已經排了 30 秒後重試：不要每次失敗都再排一個
    private var retryPending = false
    /// 回傳有沒有真的讓使用者看到（視窗上已經有別的 sheet 時跳不出來，下次失敗再試）
    var onSaveProblem: ((String) -> Bool)?
    private var saveProblemShown = false
    /// vocab-state.json 磁碟上那份有哪些聊天室：剛搬進單字區、那邊還沒寫成的，state.json 不能先拿掉
    private var vocabIDsOnDisk: Set<UUID> = []
    /// 最近一次存檔時單字區應該寫進去的內容；受保護時沒有真的寫，結束前拿來跟磁碟比
    private var latestVocabState: VocabState?
    /// 獨立視窗拿到焦點時指向它那個 Window（Layout.swift 的 sessionIndex／windowIndex 看這個）；不存檔
    var scope: UUID?
    /// 側欄點的對話在獨立視窗裡：把那個獨立視窗叫到最前面（MainWindowController 接）
    var onRaiseWindow: ((UUID) -> Void)?
    /// 獨立視窗搬了位置或調了大小：記下來（存檔），重開 App 還原用
    func setDetachedFrame(_ id: UUID, frame: NSRect, screen: NSScreen?) {
        guard let (si, wi) = windowPosition(id), sessions[si].windows[wi].detached else { return }
        let s = screen ?? NSScreen.main
        let o = s?.frame.origin ?? .zero
        let f = [Double(frame.minX - o.x), Double(frame.minY - o.y), Double(frame.width), Double(frame.height)]
        if sessions[si].windows[wi].detachedFrame != f { sessions[si].windows[wi].detachedFrame = f }
        if sessions[si].windows[wi].detachedScreen != s?.localizedName { sessions[si].windows[wi].detachedScreen = s?.localizedName }
        let so = [Double(o.x), Double(o.y)]
        if sessions[si].windows[wi].detachedScreenOrigin != so { sessions[si].windows[wi].detachedScreenOrigin = so }
    }
    /// state.json 讀不懂、又沒能另存備份：保護原檔，不存檔
    private var lastProtectedWarn: Date?
    private var protectOriginal = false
    /// vocab-state.json 解不開或無法另存備份：保護原檔，本次不覆寫 vocab-state.json（不影響 state.json 存檔）
    private var protectVocabOriginal = false
    /// 唯讀保護模式（protectOriginal == true）下不改磁碟，將一次性遷移提示與已顯示紀錄留在記憶體，避免同次啟動重複洗版。
    private var ephemeralMigrationNotices: [UUID: String] = [:]
    private var shownEphemeralMigrationNotices: Set<UUID> = []

    static func argonMigrationNoticeText() -> String {
        L("Gemini 4 Argon 已下架，這個聊天室已自動改用 Gemini 4 Carbon")
    }

    func pendingMigrationNotice(for id: UUID) -> String? {
        if protectOriginal {
            return shownEphemeralMigrationNotices.contains(id) ? nil : ephemeralMigrationNotices[id]
        }
        return conversation(id)?.pendingModelMigrationNotice
    }

    func clearMigrationNotice(_ id: UUID) {
        if protectOriginal {
            shownEphemeralMigrationNotices.insert(id)
            ephemeralMigrationNotices.removeValue(forKey: id)
            return
        }
        guard let i = conversations.firstIndex(where: { $0.id == id }),
              conversations[i].pendingModelMigrationNotice != nil else { return }
        conversations[i].pendingModelMigrationNotice = nil
        _ = saveNow()
    }
    /// 這次啟動沒讀到 state.json（讀不出來、或解不開已另存備份）：對話清單是空的不代表使用者真的沒有對話，排程、搬資料夾這類依賴對話清單的事都不能動
    private(set) var loadFailed = false
    /// 設定檔現在不能存（保護原檔中）
    var isSaveProtected: Bool { protectOriginal }
    /// 單字區設定檔現在不能覆寫（vocab-state.json 保護原檔中）
    var isVocabSaveProtected: Bool { protectVocabOriginal }
    /// vocab-state.json 讀不到時另存的備份檔名（位於 state 同資料夾）
    private(set) var vocabBackupFilename: String? = nil
    /// 單字區進入寫入保護時的明確提示（說明原檔讀不到與備份檔名）；未保護時為 nil
    private(set) var vocabSaveProtectionMessage: String? = nil
    /// 對話真的被刪掉時通知（排程跟著清）；差集清理會在 state.json 壞掉時把排程全刪，所以改成只認明確的刪除
    var onConversationRemoved: ((UUID) -> Void)?
    /// 對話被封存時通知（額度續做取消並歸零）
    var onConversationArchived: ((UUID) -> Void)?
    /// 啟動時發現的大問題（讀不到 state.json）：App 開起來後跳一次提示，不能靜默不存檔
    var startupProblem: String?
    /// 開 App 提示的標題（nil＝「設定檔讀不到，這次不會存檔」）；用備份還原時換成還原的說法
    var startupTitle: String?
    private var bag: Set<AnyCancellable> = []

    private struct State: Codable {
        var projects: [Project]
        var relatedGitRepos: [String]? = nil
        var claudeAccounts: [ClaudeAccount]? = nil
        var conversations: [Conversation]
        var selected: UUID?
        var selectedProject: UUID?
        var sessions: [SessionLayout]? = nil
        var currentSession: UUID? = nil
        var groups: [ConvGroup]? = nil
        var browserZoom: [String: Double]? = nil
        /// ⌘ W 關掉的 Window（重開 App 後 ⌘ ⇧ T、側欄點聊天室還找得回來）。只存關整個 Window 的，關單一格的不存
        var closedWindows: [ClosedWindow]? = nil
    }

    /// 單字學習專區的獨立存檔（與 state.json 同資料夾的 vocab-state.json）：
    /// 1. 舊版 App 不認得也不會改寫此檔，跨版本開啟並回寫 state.json 不影響單字區；
    /// 2. 各欄位獨立容錯解碼，單一非版面欄位損壞時仍保留其餘版面、聊天室、群組、關閉與封存紀錄。
    private struct VocabState: Codable {
        var sessions: [SessionLayout]? = nil
        var currentSession: UUID? = nil
        var selected: UUID? = nil
        var groupID: UUID? = nil
        var group: ConvGroup? = nil
        var conversationIDs: [UUID]? = nil
        var conversations: [Conversation]? = nil
        var projects: [Project]? = nil
        var closedWindows: [ClosedWindow]? = nil

        /// 聊天室以外的內容一不一樣；目前停在哪個 Window、哪一格不算
        func sameLayout(as other: VocabState) -> Bool {
            func layout(_ state: VocabState) -> [SessionLayout] {
                (state.sessions ?? []).map { session in
                    var s = session
                    s.current = nil
                    for i in s.windows.indices { s.windows[i].focused = nil }
                    return s
                }
            }
            func closed(_ state: VocabState) -> [UUID] { (state.closedWindows ?? []).map(\.window.id) }
            return layout(self) == layout(other) && group == other.group && Set(projects ?? []) == Set(other.projects ?? []) && closed(self) == closed(other)
        }

        /// 非編碼欄位：紀錄本次解碼失敗的欄位與是否至少解出一個有效欄位。
        var failedFields: [String] = []
        var hasAnyValidField: Bool = false

        enum CodingKeys: String, CodingKey {
            case sessions, currentSession, selected
            case groupID, group, conversationIDs, conversations, projects, closedWindows
        }

        init(
            sessions: [SessionLayout]? = nil,
            currentSession: UUID? = nil,
            selected: UUID? = nil,
            groupID: UUID? = nil,
            group: ConvGroup? = nil,
            conversationIDs: [UUID]? = nil,
            conversations: [Conversation]? = nil,
            projects: [Project]? = nil,
            closedWindows: [ClosedWindow]? = nil
        ) {
            self.sessions = sessions
            self.currentSession = currentSession
            self.selected = selected
            self.groupID = groupID
            self.group = group
            self.conversationIDs = conversationIDs
            self.conversations = conversations
            self.projects = projects
            self.closedWindows = closedWindows
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            var failed: [String] = []
            var valid = false
            func decodeField<T: Decodable>(_ type: T.Type, forKey key: CodingKeys) -> T? {
                do {
                    let value = try c.decodeIfPresent(type, forKey: key)
                    if value != nil { valid = true }
                    return value
                } catch {
                    failed.append(key.rawValue)
                    return nil
                }
            }
            // 清單一筆一筆解：只有一段聊天室壞掉（或是較新版改過型別）時，其他的要留著
            func decodeList<T: Decodable>(_ type: T.Type, forKey key: CodingKeys) -> [T]? {
                if let all = decodeField([T].self, forKey: key) { return all }
                guard failed.last == key.rawValue,
                      let good = try? c.decode([Lenient<T>].self, forKey: key).compactMap(\.value), !good.isEmpty else { return nil }
                valid = true
                return good
            }
            sessions = decodeList(SessionLayout.self, forKey: .sessions)
            currentSession = decodeField(UUID.self, forKey: .currentSession)
            selected = decodeField(UUID.self, forKey: .selected)
            groupID = decodeField(UUID.self, forKey: .groupID)
            group = decodeField(ConvGroup.self, forKey: .group)
            conversationIDs = decodeList(UUID.self, forKey: .conversationIDs)
            conversations = decodeList(Conversation.self, forKey: .conversations)
            projects = decodeList(Project.self, forKey: .projects)
            closedWindows = decodeList(ClosedWindow.self, forKey: .closedWindows)
            failedFields = failed
            hasAnyValidField = valid
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encodeIfPresent(sessions, forKey: .sessions)
            try c.encodeIfPresent(currentSession, forKey: .currentSession)
            try c.encodeIfPresent(selected, forKey: .selected)
            try c.encodeIfPresent(groupID, forKey: .groupID)
            try c.encodeIfPresent(group, forKey: .group)
            try c.encodeIfPresent(conversationIDs, forKey: .conversationIDs)
            try c.encodeIfPresent(conversations, forKey: .conversations)
            try c.encodeIfPresent(projects, forKey: .projects)
            try c.encodeIfPresent(closedWindows, forKey: .closedWindows)
        }
    }
    private struct Lenient<T: Decodable>: Decodable {
        let value: T?
        init(from decoder: Decoder) throws { value = try? decoder.singleValueContainer().decode(T.self) }
    }
    struct ClosedWindow: Codable { var session: UUID; var index: Int; var window: WindowLayout; var placeholder: UUID? }

    private static func backupUnreadableFile(at dir: URL, filename: String, data: Data) -> URL? {
        let f = DateFormatter(); f.dateFormat = "MMdd-HHmmss"
        let stamp = f.string(from: Date())
        var backupURL = dir.appendingPathComponent("\(filename).讀不到-\(stamp)")
        if FileManager.default.fileExists(atPath: backupURL.path) {
            backupURL = dir.appendingPathComponent("\(filename).讀不到-\(stamp)-\(UUID().uuidString.prefix(6).lowercased())")
        }
        do {
            try data.write(to: backupURL)
            return backupURL
        } catch {
            return nil
        }
    }

    /// 僅主檔為空檔或不存在（非「非空但損壞」），且備份有不可恢復資料時才走空／缺主檔保護分支；
    /// 兩檔皆非空且損壞時交由後續損壞主檔分支統一另存與記日誌，避免先寫一筆「空檔或不存在」日誌。
    static func shouldProtectEmptyOrMissingPrimary(raw: Data?, primaryMissing: Bool, backupHasUnrecoverableData: Bool) -> Bool {
        (raw?.isEmpty ?? primaryMissing) && backupHasUnrecoverableData
    }

    init(directory: URL? = nil) {
        let dir = directory ?? ClaudeTestRoots.state ?? Edition.supportDir
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        url = dir.appendingPathComponent("state.json")
        vocabURL = dir.appendingPathComponent("vocab-state.json")
        sandboxRegister = SandboxRegister(directory: dir)
        relatedGitRepos = Self.defaultRelatedGitRepos
        var raw = try? Data(contentsOf: url)
        let bakURL = dir.appendingPathComponent("state.json.bak")
        let primaryMissing = !FileManager.default.fileExists(atPath: url.path)
        let primaryEmptyOrUnreadable = raw.map { $0.isEmpty || (try? JSONDecoder().decode(State.self, from: $0)) == nil } ?? primaryMissing
        let backupExists = FileManager.default.fileExists(atPath: bakURL.path)
        let backupData = try? Data(contentsOf: bakURL)
        let backupState = backupData.flatMap { try? JSONDecoder().decode(State.self, from: $0) }
        let backupHasUnrecoverableData: Bool
        if !backupExists {
            backupHasUnrecoverableData = false
        } else if let backupData {
            backupHasUnrecoverableData = !backupData.isEmpty && backupState == nil
        } else {
            let size = (try? FileManager.default.attributesOfItem(atPath: bakURL.path))?[.size] as? NSNumber
            // 屬性也讀不到時，不把「不知道是否有內容」當成空備份。
            backupHasUnrecoverableData = size?.intValue != 0
        }
        // 空檔或遺失的主檔有可解的備份才還原。另存損壞主檔失敗時仍可載入備份供畫面讀取，但整次啟動禁止寫檔。
        if primaryEmptyOrUnreadable, let b = backupData, !b.isEmpty, backupState != nil {
            if let bad = raw, !bad.isEmpty {
                let f = DateFormatter(); f.dateFormat = "MMdd-HHmmss"
                let asideURL = dir.appendingPathComponent("state.json.讀不到-\(f.string(from: Date()))")
                do {
                    try bad.write(to: asideURL)
                } catch {
                    protectOriginal = true
                    loadFailed = true
                    startupProblem = L("state.json 已損壞，原檔無法另存（\(error.localizedDescription)）。畫面會暫用 state.json.bak 載入，但本次不會存檔；原檔仍保留在原位置，請先手動複製保存後再修復。")
                    EventLog.log("檔案", "state.json 損壞且另存副本失敗；以 state.json.bak 暫時載入並保護原檔")
                }
            }
            raw = b
            let when = ((try? FileManager.default.attributesOfItem(atPath: bakURL.path))?[.modificationDate] as? Date).map { DateFormatter.localizedString(from: $0, dateStyle: .short, timeStyle: .short) } ?? "?"
            if protectOriginal {
                startupTitle = nil
                EventLog.log("檔案", "state.json 備份已載入記憶體，但原檔另存失敗，本次不存檔")
            } else {
                startupTitle = L("設定檔已用備份還原")
                startupProblem = L("設定檔 state.json 是空的或壞掉了，已經用備份（\(when)）還原。之後的改動照常存檔。")
                EventLog.log("檔案", "state.json 空檔或讀不懂，用 state.json.bak（\(when)）還原")
            }
        } else if Self.shouldProtectEmptyOrMissingPrimary(raw: raw, primaryMissing: primaryMissing, backupHasUnrecoverableData: backupHasUnrecoverableData) {
            // 主檔是空檔或不存在、備份卻非空且讀不懂／讀不到：不能讓空狀態存回主檔，再於下一次輪替蓋掉唯一備份。
            protectOriginal = true
            loadFailed = true
            startupProblem = L("state.json 是空檔或不存在，但 state.json.bak 非空且讀不懂或讀不到。為了保留備份，這次執行不會存檔；請先手動複製保存備份再修復。")
            EventLog.log("檔案", "state.json 空檔或不存在，state.json.bak 非空但讀不懂／讀不到，本次不存檔以保護備份")
        }
        var loadedLegacyCurrentSession: UUID? = nil
        var loadedLegacySelected: UUID? = nil
        var legacyClosed: [Closed] = []
        if let data = raw, let s = try? JSONDecoder().decode(State.self, from: data) {
            projects = s.projects
            relatedGitRepos = s.relatedGitRepos ?? Self.defaultRelatedGitRepos
            claudeAccounts = s.claudeAccounts ?? []
            conversations = s.conversations
            groups = s.groups ?? []
            lastLegacySelected = s.selected
            lastLegacySelectedProject = s.selectedProject
            selectedProject = s.selectedProject
            sessions = s.sessions ?? []
            loadedLegacyCurrentSession = s.currentSession
            loadedLegacySelected = s.selected
            browserZoom = s.browserZoom ?? [:]
            legacyClosed = (s.closedWindows ?? []).map { .window(session: $0.session, index: $0.index, window: $0.window, placeholder: $0.placeholder) }
        } else if let data = raw, !data.isEmpty {
            // 讀不懂（檔案壞了、或是新版的格式）：先另存一份，不然等一下存檔會把整份清單蓋成空的
            let f = DateFormatter(); f.dateFormat = "MMdd-HHmmss"
            let bad = dir.appendingPathComponent("state.json.讀不到-\(f.string(from: Date()))")
            let savedBadCopy: Bool
            do { try data.write(to: bad); savedBadCopy = true } catch { savedBadCopy = false; protectOriginal = true }     // 連備份都寫不成：原檔是唯一一份，一律不覆蓋
            loadFailed = true
            // 原檔與備份都解不開：不能用空狀態開起來再存檔——空狀態會蓋掉 state.json，一小時後 .bak 也被輪替成空的。
            // 這次執行不存檔（保護原檔），並告訴使用者；另存的 讀不到- 副本也留著
            protectOriginal = true
            let copyNote = savedBadCopy ? L("原檔另存了一份「\(bad.lastPathComponent)」在 \(dir.path)，請先留著。") : L("原檔另存副本失敗，原檔仍保留在原位置；請先複製保存後再處理。")
            startupProblem = L("codenv 的設定檔 state.json 讀不懂（檔案壞了，或是比這個版本更新的格式），備份也還原不了。為了不蓋掉它，這次執行不會存檔，改動關掉就沒了。\(copyNote)可以改用較新版的 codenv 開，或把備份放回 state.json 再重開。")
            if savedBadCopy {
                NSLog("codenv：state.json 讀不到，已另存成 \(bad.lastPathComponent)")
                EventLog.log("檔案", "state.json 無法讀取，已備份為 \(bad.lastPathComponent)")
            } else {
                NSLog("codenv：state.json 讀不到，另存副本失敗；原檔仍保留")
                EventLog.log("檔案", "state.json 無法讀取，另存副本失敗；原檔仍受保護")
            }
        } else if raw == nil, FileManager.default.fileExists(atPath: url.path) {
            // 檔案存在但讀不出來（權限、暫時讀不到；即使大小為 0 byte 也不例外）：走保護原檔流程，避免覆蓋原檔或備份。
            protectOriginal = true
            loadFailed = true
            startupProblem = L("codenv 讀不到設定檔 state.json（可能是權限或磁碟問題）。為了不蓋掉它，這次執行不會存檔，改動關掉就沒了。請先確認「\(url.path)」讀得到（權限、iCloud 或外接碟），再重開 codenv。")
            EventLog.log("檔案", "state.json 存在但讀不出來，本次不存檔以保護原檔")
        }

        let restoredFromBackup = startupTitle != nil
        // 獨立讀取單字區設定檔 vocab-state.json：不影響 state.json 載入與存檔。
        var loadedVocab: [SessionLayout] = []
        var loadedVocabCurrentSession: UUID? = nil
        var loadedVocabSelected: UUID? = nil
        var vocabClosed: [Closed] = []
        if FileManager.default.fileExists(atPath: vocabURL.path) {
            if let vocabRaw = try? Data(contentsOf: vocabURL) {
                if !vocabRaw.isEmpty, let vs = try? JSONDecoder().decode(VocabState.self, from: vocabRaw) {
                    if !vs.failedFields.isEmpty {
                        let fieldsDesc = vs.failedFields.joined(separator: ", ")
                        if let backupURL = Self.backupUnreadableFile(at: dir, filename: "vocab-state.json", data: vocabRaw) {
                            vocabBackupFilename = backupURL.lastPathComponent
                            EventLog.log("檔案", "vocab-state.json 部分欄位無法讀取（\(fieldsDesc)），已另存原檔備份 \(backupURL.lastPathComponent)")
                        } else {
                            protectVocabOriginal = true
                            vocabSaveProtectionMessage = L("單字區設定檔 vocab-state.json 讀不到，且另存備份失敗，原檔仍保留在原位置。為避免覆蓋原檔，目前暫時無法建立或搬入單字聊天室；請先手動備份並修復原檔後重開 codenv。")
                            EventLog.log("檔案", "vocab-state.json 部分欄位無法讀取（\(fieldsDesc)）且另存備份失敗，本次不覆寫原檔")
                        }
                        if !vs.hasAnyValidField {
                            protectVocabOriginal = true
                            if let backupName = vocabBackupFilename {
                                vocabSaveProtectionMessage = L("單字區設定檔 vocab-state.json 讀不到，已將原檔備份為「\(backupName)」。為避免覆蓋原檔，目前暫時無法建立或搬入單字聊天室；請修復原檔後重開 codenv。")
                            }
                        }
                        // 只壞一部分、照常存檔時，單字區看起來一切正常，少了什麼使用者不會知道：開 App 時講一次，附副本檔名（進保護的在單字區與側欄已有說明）
                        if vocabSaveProtectionMessage == nil {
                            let note = L("單字區設定檔 vocab-state.json 有一部分讀不懂（\(fieldsDesc)），讀得懂的都留著，讀不懂的這次不會出現。原檔另存了一份「\(vocabBackupFilename ?? "")」在 \(dir.path)，請先留著。")
                            if startupProblem == nil { startupTitle = L("單字區有資料讀不回來") }
                            startupProblem = [startupProblem, note].compactMap { $0 }.joined(separator: "\n\n")
                        }
                    }
                    if vs.hasAnyValidField || vs.failedFields.isEmpty {
                        vocabGroupID = vs.groupID ?? vs.group?.id
                        if var vg = vs.group {
                            vg.parentID = nil
                            if !groups.contains(where: { $0.id == vg.id }) {
                                groups.append(vg)
                            }
                        }
                        if let vps = vs.projects {
                            for p in vps where !projects.contains(where: { $0.id == p.id }) {
                                projects.append(p)
                            }
                        }
                        vocabIDsOnDisk = Set((vs.conversations ?? []).map(\.id))
                        let homeIDs = Set(conversations.map(\.id))      // 搬動中途斷掉、兩個檔都有的：以 state.json 那份為準，留在首頁
                        if let vcs = vs.conversations {
                            for c in vcs where !conversations.contains(where: { $0.id == c.id }) {
                                conversations.append(c)
                            }
                        }
                        vocabConversationIDs = Set(vs.conversationIDs ?? []).union((vs.conversations ?? []).map(\.id)).subtracting(homeIDs)
                        lastVocabSelected = vs.selected
                        loadedVocabSelected = vs.selected
                        loadedVocab = (vs.sessions ?? []).map { session -> SessionLayout in
                            var copy = session
                            copy.area = Store.vocabArea
                            return copy
                        }
                        let validVocabCurrent = vs.currentSession.flatMap { id in
                            loadedVocab.contains(where: { $0.id == id }) ? id : nil
                        }
                        loadedVocabCurrentSession = validVocabCurrent ?? loadedVocab.first?.id
                        lastVocabCurrentSession = loadedVocabCurrentSession
                        vocabClosed = (vs.closedWindows ?? []).map { .window(session: $0.session, index: $0.index, window: $0.window, placeholder: $0.placeholder) }
                    }
                } else {
                    protectVocabOriginal = true
                    if !vocabRaw.isEmpty {
                        if let backupURL = Self.backupUnreadableFile(at: dir, filename: "vocab-state.json", data: vocabRaw) {
                            vocabBackupFilename = backupURL.lastPathComponent
                            vocabSaveProtectionMessage = L("單字區設定檔 vocab-state.json 讀不到，已將原檔備份為「\(backupURL.lastPathComponent)」。為避免覆蓋原檔，目前暫時無法建立或搬入單字聊天室；請修復原檔後重開 codenv。")
                            EventLog.log("檔案", "vocab-state.json 無法讀取，已另存備份 \(backupURL.lastPathComponent)，本次單字區開空且不覆寫原檔")
                        } else {
                            vocabSaveProtectionMessage = L("單字區設定檔 vocab-state.json 讀不到，且另存備份失敗，原檔仍保留在原位置。為避免覆蓋原檔，目前暫時無法建立或搬入單字聊天室；請先手動備份並修復原檔後重開 codenv。")
                            EventLog.log("檔案", "vocab-state.json 無法讀取且另存備份失敗，本次單字區開空且不覆寫原檔")
                        }
                    } else {
                        vocabSaveProtectionMessage = L("單字區設定檔 vocab-state.json 為空檔而無法讀取，原檔仍保留在原位置。為避免覆蓋原檔，目前暫時無法建立或搬入單字聊天室；請確認原檔後重開 codenv。")
                        EventLog.log("檔案", "vocab-state.json 為空檔，本次單字區開空且不覆寫原檔")
                    }
                }
            } else {
                protectVocabOriginal = true
                vocabSaveProtectionMessage = L("單字區設定檔 vocab-state.json 存在但讀不出來（可能是權限或磁碟問題），原檔仍保留在原位置。為避免覆蓋原檔，目前暫時無法建立或搬入單字聊天室；請確認檔案可讀後重開 codenv。")
                EventLog.log("檔案", "vocab-state.json 存在但讀不出來，本次單字區開空且不覆寫原檔")
            }
        }
        let existingSessionIDs = Set(sessions.map(\.id))
        sessions.append(contentsOf: loadedVocab.filter { !existingSessionIDs.contains($0.id) })
        if area == Store.vocabArea {
            currentSession = loadedVocabCurrentSession ?? loadedLegacyCurrentSession
            selected = loadedVocabSelected ?? loadedLegacySelected
        } else {
            currentSession = loadedLegacyCurrentSession
            selected = loadedLegacySelected
        }
        Store.closed = area == Store.vocabArea ? (legacyClosed + vocabClosed) : (vocabClosed + legacyClosed)
        let shouldMigrateHydrogenModels = !appDefaults.bool(forKey: Self.hydrogenModelMigrationDoneKey) && !loadFailed && !protectOriginal
        var migratedConversationModels = false
        if shouldMigrateHydrogenModels {
            if let model = Prefs.shared.defaultModel, let migrated = AgyBridge.hydrogenModel(forLegacy: model) {
                Prefs.shared.defaultModel = migrated
            }
            for index in conversations.indices {
                guard let model = conversations[index].model,
                      let migrated = AgyBridge.hydrogenModel(forLegacy: model) else { continue }
                conversations[index].model = migrated
                migratedConversationModels = true
            }
        }
        // Argon 下架遷移：不設全域跳過旗標（轉成 Carbon 後天然冪等，還原舊備份時仍可再次自動遷移）。
        var migratedArgonConversations = false
        if !loadFailed && !protectOriginal {
            if let model = Prefs.shared.defaultModel, let migrated = AgyBridge.carbonModel(forLegacyArgon: model) {
                Prefs.shared.defaultModel = migrated
            }
            for index in conversations.indices {
                guard let oldModel = conversations[index].model,
                      let migrated = AgyBridge.carbonModel(forLegacyArgon: oldModel) else { continue }
                conversations[index].model = migrated
                conversations[index].effort = AgyBridge.sanitizedEffort(for: migrated, effort: conversations[index].effort)
                if conversations[index].pendingModelMigrationNotice == nil {
                    conversations[index].pendingModelMigrationNotice = Self.argonMigrationNoticeText()
                }
                migratedArgonConversations = true
                EventLog.log("模型遷移", "已將舊模型 \(oldModel) 自動遷移至 \(migrated)")
            }
        } else if protectOriginal {
            for conversation in conversations {
                guard let oldModel = conversation.model,
                      AgyBridge.carbonModel(forLegacyArgon: oldModel) != nil else { continue }
                ephemeralMigrationNotices[conversation.id] = Self.argonMigrationNoticeText()
            }
        }
        ensureLayout()
        refreshActivity()
        recordSandboxChats()        // 載入時不會觸發 didSet；舊版開的沙盒聊天室也在這裡補記
        if let why = sandboxRegister.problem {
            if startupProblem == nil { startupTitle = L("沙盒名冊有問題") }
            startupProblem = [startupProblem, why].compactMap { $0 }.joined(separator: "\n\n")
            sandboxRegister.told = true
        }
        // 有變動就（稍等一下合併成一次）存檔
        objectWillChange.sink { [weak self] _ in self?.scheduleSave() }.store(in: &bag)
        // Published 在 willSet 發送，排到下一輪再讀完整資料；切回首頁、切模式或首次加入專案都可補做遷移
        Publishers.CombineLatest3($area, Prefs.shared.$sidebarMode, $projects).dropFirst().sink { [weak self] _, _, _ in
            DispatchQueue.main.async { [weak self] in self?.migrateCommandersIfNeeded() }
        }.store(in: &bag)
        migrateCommandersIfNeeded()
        migrateCommanderKinds()
        let hydrogenSaved = shouldMigrateHydrogenModels && migratedConversationModels
        if shouldMigrateHydrogenModels {
            // 狀態檔寫入成功後才標記完成；失敗或受保護時，下次啟動仍會再遷移。
            if !migratedConversationModels || saveNow() {
                appDefaults.set(true, forKey: Self.hydrogenModelMigrationDoneKey)
            }
        }
        if migratedArgonConversations && !hydrogenSaved {
            _ = saveNow()
        }
        // 用備份還原的：馬上寫回 state.json，不要讓硬碟上一直是壞的那份
        if restoredFromBackup { scheduleSave() }
        readyForSelectionClear = true
    }

    func scheduleSave() {
        saveWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.saveNow() }
        saveWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: w)
    }

    /// 回傳寫成功沒有（要「先確定存好才做下一步」的呼叫端看這個）
    @discardableResult
    /// 把檔案內容真的寫到磁碟（F_FULLFSYNC，不支援時退回 fsync）；失敗不影響流程
    static func fsyncFile(_ path: String) {
        let fd = Darwin.open(path, O_RDONLY)
        guard fd >= 0 else { return }
        if fcntl(fd, F_FULLFSYNC) != 0 { fsync(fd) }
        close(fd)
    }

    private(set) var probeSaveCount = 0

    func saveNow() -> Bool {
        if CommandLine.arguments.contains("--state-dir") { probeSaveCount += 1 }
        let legacySessions = sessions.filter { $0.area != Store.vocabArea }
        let savedVocabSessions = sessions.filter { $0.area == Store.vocabArea }
        let vocabSessionIDs = Set(savedVocabSessions.map(\.id))
        let currentIsVocab = currentSession.map { vocabSessionIDs.contains($0) } ?? false
        let legacyCurrentSession: UUID?
        let savedVocabCurrentSession: UUID?
        if currentIsVocab {
            savedVocabCurrentSession = currentSession
            let legacyArea = appDefaults.string(forKey: Self.workspaceAreaKey) == Self.codeLabArea ? Self.codeLabArea : "home"
            let remembered = appDefaults.string(forKey: "areaSession." + legacyArea).flatMap(UUID.init(uuidString:))
            if let r = remembered, legacySessions.contains(where: { $0.id == r }) {
                legacyCurrentSession = r
            } else {
                legacyCurrentSession = legacySessions.first(where: { $0.area == nil })?.id ?? legacySessions.first?.id
            }
        } else {
            legacyCurrentSession = currentSession
            let rememberedVocab = appDefaults.string(forKey: "areaSession." + Self.vocabArea).flatMap(UUID.init(uuidString:))
            if let last = lastVocabCurrentSession, savedVocabSessions.contains(where: { $0.id == last }) {
                savedVocabCurrentSession = last
            } else if let r = rememberedVocab, savedVocabSessions.contains(where: { $0.id == r }) {
                savedVocabCurrentSession = r
            } else {
                savedVocabCurrentSession = savedVocabSessions.first?.id
            }
        }
        let savedVocabGroup = vocabGroupID.flatMap { vid in groups.first { $0.id == vid } }
        let legacyGroups = groups.filter { $0.id != vocabGroupID }
        let savedVocabConversations = conversations.filter { wantsVocab($0) }
        let vocabConvIDSet = Set(savedVocabConversations.map(\.id))
        let legacyConversations = conversations.filter { !vocabConvIDSet.contains($0.id) }
        let legacyConvIDSet = Set(legacyConversations.map(\.id))
        let legacyConvProjectIDs = Set(legacyConversations.map(\.projectID))
        let savedVocabProjects = projects.filter { p in
            vocabGroupID != nil && p.groupID == vocabGroupID && !legacyConvProjectIDs.contains(p.id)
        }
        let vocabOnlyProjectIDs = Set(savedVocabProjects.map(\.id))
        let legacyProjects = projects.filter { !vocabOnlyProjectIDs.contains($0.id) }
        let legacyProjectIDs = Set(legacyProjects.map(\.id))

        func focusedID(in sessionID: UUID?, among pool: [SessionLayout], allowed: Set<UUID>) -> UUID? {
            guard let sid = sessionID, let s = pool.first(where: { $0.id == sid }) else { return nil }
            let win = s.windows.first { $0.id == s.current && !$0.detached } ?? s.windows.first { !$0.detached }
            if let f = win?.focused, allowed.contains(f) { return f }
            return nil
        }

        let legacySelected: UUID?
        if let sel = selected, legacyConvIDSet.contains(sel) {
            legacySelected = sel
        } else if let last = lastLegacySelected, legacyConvIDSet.contains(last) {
            legacySelected = last
        } else {
            legacySelected = focusedID(in: legacyCurrentSession, among: legacySessions, allowed: legacyConvIDSet)
        }

        let savedVocabSelected: UUID?
        if let sel = selected, vocabConvIDSet.contains(sel) {
            savedVocabSelected = sel
        } else if let last = lastVocabSelected, vocabConvIDSet.contains(last) {
            savedVocabSelected = last
        } else {
            savedVocabSelected = focusedID(in: savedVocabCurrentSession, among: savedVocabSessions, allowed: vocabConvIDSet)
        }

        let legacySelectedProject: UUID?
        if let sp = selectedProject, legacyProjectIDs.contains(sp) {
            legacySelectedProject = sp
        } else if let last = lastLegacySelectedProject, legacyProjectIDs.contains(last) {
            legacySelectedProject = last
        } else {
            legacySelectedProject = legacyProjects.first?.id
        }

        var legacyClosedWindows: [ClosedWindow] = []
        var vocabClosedWindows: [ClosedWindow] = []
        for item in Store.closed {
            guard case .window(let s, let i, let w, let p) = item else { continue }
            let cw = ClosedWindow(session: s, index: i, window: w, placeholder: p)
            let isVocabClosed = vocabSessionIDs.contains(s)
                || (w.root?.leaves.contains(where: { vocabConvIDSet.contains($0) }) ?? false)
            if isVocabClosed {
                vocabClosedWindows.append(cw)
            } else {
                legacyClosedWindows.append(cw)
            }
        }

        let sortedVocabIDs = vocabConvIDSet.sorted { $0.uuidString < $1.uuidString }
        let s = State(projects: legacyProjects, relatedGitRepos: relatedGitRepos, claudeAccounts: claudeAccounts.isEmpty ? nil : claudeAccounts, conversations: legacyConversations, selected: legacySelected, selectedProject: legacySelectedProject,
                      sessions: legacySessions, currentSession: legacyCurrentSession,
                      groups: legacyGroups, browserZoom: browserZoom,
                      closedWindows: legacyClosedWindows)
        let hasVocabData = !savedVocabSessions.isEmpty
            || !savedVocabConversations.isEmpty
            || vocabGroupID != nil
            || savedVocabGroup != nil
            || !savedVocabProjects.isEmpty
            || !vocabClosedWindows.isEmpty
            || savedVocabSelected != nil
        let vocabState = VocabState(
            sessions: savedVocabSessions.isEmpty ? nil : savedVocabSessions,
            currentSession: savedVocabSessions.isEmpty ? nil : savedVocabCurrentSession,
            selected: savedVocabSelected,
            groupID: vocabGroupID,
            group: savedVocabGroup,
            conversationIDs: sortedVocabIDs.isEmpty ? nil : sortedVocabIDs,
            conversations: savedVocabConversations.isEmpty ? nil : savedVocabConversations,
            projects: savedVocabProjects.isEmpty ? nil : savedVocabProjects,
            closedWindows: vocabClosedWindows.isEmpty ? nil : vocabClosedWindows
        )
        latestVocabState = vocabState
        guard !protectOriginal else {
            // 保護模式：有改動要存的時候（不是只有啟動那一次）每 10 分鐘提醒一次「這次的改動不會存」，免得使用者忙了半天才發現
            if lastProtectedWarn.map({ Date().timeIntervalSince($0) > 600 }) ?? true {
                let shown = onSaveProblem?(L("codenv 的設定檔 state.json 這次讀不懂，為了不蓋掉它，這次執行不會存檔。剛才的改動（聊天室、分組、版面）關掉 codenv 就沒了。請先處理設定檔（原檔另存了「讀不到」副本），再重開 codenv。"))
                if shown == true { lastProtectedWarn = Date() }      // 被別的視窗擋住：下次存檔再試
            }
            return false
        }
        guard let data = try? JSONEncoder().encode(s) else { return false }
        // 備份：覆蓋前先把現在這份（讀得懂的才算）複製成 .bak，壞掉時開 App 會自動拿它還原
        if lastBackup.map({ Date().timeIntervalSince($0) > 3600 }) ?? true,
           let cur = try? Data(contentsOf: url), !cur.isEmpty,
           (try? JSONDecoder().decode(State.self, from: cur)) != nil {
            let bak = url.deletingLastPathComponent().appendingPathComponent("state.json.bak")
            let bt = bak.appendingPathExtension("tmp-\(getpid())")
            if (try? cur.write(to: bt)) != nil {
                let ok = FileManager.default.fileExists(atPath: bak.path)
                    ? (try? FileManager.default.replaceItemAt(bak, withItemAt: bt)) != nil
                    : (try? FileManager.default.moveItem(at: bt, to: bak)) != nil
                try? FileManager.default.removeItem(at: bt)
                // 真的換上去才算備份過；失敗就下次存檔再試，不要空等一小時（agy Flash 11/6）
                // 失敗：60 秒後再試（不要每次存檔都整份重寫一次暫存檔，agy Sonnet 11/6）
                lastBackup = ok ? Date() : Date().addingTimeInterval(-3600 + 60)
            }
        }
        // 聊天室在兩個檔之間搬的時候，先寫新位置、確認了才從舊位置拿掉：中間失敗或當機寧可兩邊都有（讀的時候以 state.json 為準），不能兩邊都沒有。
        // 單字區檔案受保護時跳過，保留原檔不動
        let writesVocab = !protectVocabOriginal && (hasVocabData || FileManager.default.fileExists(atPath: vocabURL.path))
        let entering = writesVocab && !vocabConvIDSet.isSubset(of: vocabIDsOnDisk)
        // 同一次存檔裡要搬回首頁的：state.json 還沒寫好之前，單字區那份先留著它們
        let leaving = legacyConversations.filter { vocabIDsOnDisk.contains($0.id) }
        if entering {
            var first = vocabState
            first.conversations = savedVocabConversations + leaving
            first.projects = savedVocabProjects + projects.filter { p in !vocabOnlyProjectIDs.contains(p.id) && leaving.contains { $0.projectID == p.id } }
            do {
                let bytes = try JSONEncoder().encode(first)
                try replaceAtomically(vocabURL, with: bytes)
                guard try Data(contentsOf: vocabURL) == bytes else { throw CocoaError(.fileWriteUnknown) }
                vocabIDsOnDisk = vocabConvIDSet.union(leaving.map(\.id))
            } catch { return vocabSaveFailed(error) }
        }
        do { try replaceAtomically(url, with: data) } catch {
            let reason = (error as NSError).localizedDescription
            return saveFailed("state.json", error, L("codenv 的設定檔 state.json 存不進去（\(reason)）。剛才的改動（聊天室、分組、版面）還沒存好，先不要關掉 codenv；它會每 30 秒自動再試，磁碟空間或權限恢復後就會存好。"))
        }
        if writesVocab, !entering || !leaving.isEmpty {
            do {
                try replaceAtomically(vocabURL, with: JSONEncoder().encode(vocabState))
                vocabIDsOnDisk = vocabConvIDSet
            } catch { return vocabSaveFailed(error) }
        }
        if saveFailures > 0 { EventLog.log("檔案", "state.json 存檔恢復（之前連續失敗 \(saveFailures) 次）") }
        saveFailures = 0
        // 單字區受保護時不寫那個檔：有新的單字聊天室兩個檔都沒有，不能回報存好了（重試也沒用，所以不排重試）。
        // 原本就在檔裡的只是改動沒存，不擋首頁的存檔；結束前 unsavedAfterRetry 會列出來
        if protectVocabOriginal, !vocabConvIDSet.isSubset(of: vocabIDsOnDisk) {
            if !saveProblemShown {
                EventLog.log("檔案", "單字區受保護，有新的單字聊天室沒有存檔")
                saveProblemShown = onSaveProblem?(vocabSaveProtectionMessage ?? L("單字區處於寫入保護，暫時無法同步。")) ?? false
            }
            return false
        }
        saveProblemShown = false
        return true
    }

    /// 先寫暫存檔並落盤（當機時不會留下改名成功但內容是空的檔）再換上去。
    /// 暫存檔名帶程序編號：兩個 codenv 同時存檔不會互相蓋掉對方寫到一半的暫存檔
    private func replaceAtomically(_ target: URL, with data: Data) throws {
        let tmp = target.appendingPathExtension("tmp-\(getpid())")
        do {
            try data.write(to: tmp)
            Store.fsyncFile(tmp.path)
            if FileManager.default.fileExists(atPath: target.path) { _ = try FileManager.default.replaceItemAt(target, withItemAt: tmp) }
            else { try FileManager.default.moveItem(at: tmp, to: target) }      // 第一次存、或檔案被刪了：沒有東西可以替換，直接放進去
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            throw error
        }
    }

    private func vocabSaveFailed(_ error: Error) -> Bool {
        let reason = (error as NSError).localizedDescription
        return saveFailed("vocab-state.json", error, L("codenv 的單字區設定檔 vocab-state.json 存不進去（\(reason)）。剛才的改動還沒存好，先不要關掉 codenv；它會每 30 秒自動再試，磁碟空間或權限恢復後就會存好。"))
    }

    /// 存檔失敗：記事件、跟使用者講一次（Astra 11/5：原本只記事件紀錄，使用者不知道改動沒存）、30 秒後自己再試，成功就恢復。一律回 false
    private func saveFailed(_ file: String, _ error: Error, _ message: String) -> Bool {
        let ns = error as NSError
        EventLog.log("檔案", "\(file) 存檔失敗（\(ns.domain) \(ns.code)）")
        saveFailures += 1
        if !saveProblemShown { saveProblemShown = onSaveProblem?(message) ?? false }
        if !retryPending {
            retryPending = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
                guard let self else { return }
                self.retryPending = false
                if self.saveFailures > 0 { self.scheduleSave() }
            }
        }
        return false
    }

    /// 再存一次；還是失敗就跟磁碟上那份比，列出現在結束會不見的東西（空的＝存好了）。
    /// state＝因為 state.json 存不進去；vocab＝單字區設定檔受保護、這次本來就不寫的。
    /// 比整份會存檔的內容，不逐欄列舉：以後多了欄位也比得到。只是打開看過（最後打開時間、停在哪一格）不算
    func unsavedAfterRetry() -> (state: [String], vocab: [String]) {
        // 呼叫端自己會跳結束前的視窗：這次失敗不再疊一張「設定還沒存好」
        let notify = onSaveProblem
        onSaveProblem = nil
        defer { onSaveProblem = notify }
        let saved = saveNow()
        // 單字區受保護時，首頁存好了、單字區的改動還是沒寫
        if saved && !protectVocabOriginal { return ([], []) }
        let stateSaved = saved || (protectVocabOriginal && saveFailures == 0)
        if !saved { saveProblemShown = true }
        let disk = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(State.self, from: $0) }
        let vocabDisk = (try? Data(contentsOf: vocabURL)).flatMap { try? JSONDecoder().decode(VocabState.self, from: $0) }
        let onDisk = Dictionary(((disk?.conversations ?? []) + (vocabDisk?.conversations ?? [])).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        func changes(_ chats: [Conversation]) -> [String] {
            let new = chats.filter { onDisk[$0.id] == nil }.map(\.title)
            let changed = chats.filter { c in
                guard var s = onDisk[c.id] else { return false }
                s.lastOpened = c.lastOpened
                return s != c
            }.map(\.title)
            var lost: [String] = []
            if !new.isEmpty { lost.append(L("新開的 \(new.count) 間聊天室：\(Self.titleList(new))")) }
            if !changed.isEmpty { lost.append(L("\(changed.count) 間聊天室的改動（名稱、說明、分組、權限或其他設定）：\(Self.titleList(changed))")) }
            return lost
        }
        let chats = conversations.filter { !$0.isGadget }
        func isProtected(_ c: Conversation) -> Bool { protectVocabOriginal && wantsVocab(c) }
        let state = stateSaved ? [] : changes(chats.filter { !isProtected($0) }) + [L("最近調整的分組、版面和視窗位置")]
        var vocab = changes(chats.filter(isProtected))
        if protectVocabOriginal, let now = latestVocabState, let vocabDisk, !now.sameLayout(as: vocabDisk) { vocab.append(L("單字區的分組和版面")) }
        return (state, vocab)
    }

    /// 結束前的視窗沒有人看到（逾時收掉）：下次存檔失敗再提醒一次
    func remindSaveProblemAgain() {
        saveProblemShown = false
        lastProtectedWarn = nil
    }

    static func titleList(_ titles: [String]) -> String {
        titles.prefix(5).map { "「\($0)」" }.joined() + (titles.count > 5 ? L("等 \(titles.count) 間") : "")
    }

    // MARK: 專案

    static var defaultRelatedGitRepos: [String] {
        if ClaudeEnvironment.testing { return [] }
        let projectsDirectory = "claude-" + "projects"
        return [URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(projectsDirectory, isDirectory: true)
            .appendingPathComponent("ai-workbench").standardizedFileURL.path]
    }

    func addRelatedGitRepo(path: String) {
        let normalized = URL(fileURLWithPath: path).standardizedFileURL.path
        guard !relatedGitRepos.contains(where: { URL(fileURLWithPath: $0).standardizedFileURL.path == normalized }) else { return }
        relatedGitRepos.append(normalized)
        scheduleSave()
    }

    func removeRelatedGitRepo(path: String) {
        let normalized = URL(fileURLWithPath: path).standardizedFileURL.path
        guard relatedGitRepos.contains(where: { URL(fileURLWithPath: $0).standardizedFileURL.path == normalized }) else { return }
        relatedGitRepos.removeAll { URL(fileURLWithPath: $0).standardizedFileURL.path == normalized }
        scheduleSave()
    }

    @discardableResult
    func addProject(path: String) -> Project {
        if let p = projects.first(where: { $0.path == path }) { selectedProject = p.id; return p }
        // 名字裡看不見的控制字元（例如誤按的 Esc）不要顯示出來；路徑本身照舊（對話紀錄靠它找）
        let name = String((path as NSString).lastPathComponent.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
        let p = Project(name: name, path: path)
        projects.append(p)
        selectedProject = p.id
        return p
    }

    func removeProject(_ id: UUID) {
        projects.removeAll { $0.id == id }
        let gone = conversations.filter { $0.projectID == id && !$0.isGadget }.map(\.id)
        conversations.removeAll { $0.projectID == id && !$0.isGadget }
        vocabConversationIDs.subtract(gone)
        gone.forEach { onConversationRemoved?($0) }
        if selectedProject == id { selectedProject = projects.first?.id }
        pruneBundles()      // 刪掉的專案裡的聊天室若是別處掛件框的最後成員，框和掛件跟著收掉
        // 仍被其他專案聊天室使用的掛件：若原本掛在被移除的專案名下，改指向同框仍存在成員的專案
        let frames = windowFrames
        for i in conversations.indices where conversations[i].isGadget && conversations[i].projectID == id {
            guard let b = conversations[i].gadgetOf else { continue }
            let replacement = bundleMembers(b).first(where: { project($0.projectID) != nil })?.projectID
                ?? conversations.first(where: { !$0.isGadget && frames[$0.id]?.window == b && project($0.projectID) != nil })?.projectID
            if let replacement {
                conversations[i].projectID = replacement
            }
        }
        ensureLayout()
    }

    func project(_ id: UUID) -> Project? { projects.first { $0.id == id } }

    /// 聊天引擎實際使用的工作目錄；worktree 聊室仍保留原 projectID 與左欄歸屬。
    func workingDirectory(for conversation: Conversation) -> String {
        if let path = conversation.worktreePath?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty { return path }
        return project(conversation.projectID)?.path ?? ClaudeTestRoots.state?.path ?? NSHomeDirectory()
    }

    // MARK: 對話

    func conversations(in project: UUID) -> [Conversation] {
        conversations.filter { $0.projectID == project && !$0.isGadget }.sorted(by: orderedBefore)
    }

    var recent: [Conversation] {
        // 封存的（一個禮拜沒碰）與單字專區對話不算首頁最近項目
        Array(conversations.filter { !isArchived($0) && !$0.isGadget && !wantsVocab($0) }.sorted { $0.lastOpened > $1.lastOpened }.prefix(8))
    }

    @discardableResult
    func newConversation(in project: UUID) -> Conversation {
        let c = createConversation(in: project)
        show(c.id)
        return c
    }

    /// 瀏覽器格子：也是一段「對話」，側欄看得到、可以拖；不是草稿（沒聊天也不會自動刪）
    func createBrowser(in project: UUID, url: String = BrowserPane.home) -> Conversation {
        var c = Conversation(projectID: project, title: "瀏覽器")
        c.browser = url
        c.order = (conversations.compactMap(\.order).min() ?? 0) - 1
        conversations.append(c)
        selectedProject = project
        return c
    }

    /// 只建立對話，不擺進版面（切開、新 Window 時用）；draft＝草稿（Drafts.swift）
    func createConversation(in project: UUID, draft: Bool = false) -> Conversation {
        var c = Conversation(projectID: project, title: "新對話")
        if draft { c.draft = true }
        c.order = (conversations.compactMap(\.order).min() ?? 0) - 1      // 新的放最上面
        c.model = Prefs.shared.defaultModel                               // 設定頁的預設模型、思考強度
        c.effort = Prefs.shared.defaultEffort
        conversations.append(c)
        selectedProject = project
        return c
    }

    /// 側欄點一段對話。⇧ 點（replaceFocused）：舊的開法，放進目前紫框那格、換掉它原本的內容，不開新 Window；
    /// 已經擺出來的照樣跳到它那格。⌥ 點是八宮格（RadialMenu 在事件最前面就吃掉了），不會進到這裡
    func open(_ id: UUID, replaceFocused: Bool? = nil) {
        guard let c = conversation(id), Prefs.shared.webFeaturesEnabled || !c.isBrowser else { return }
        clearInterrupted(id)
        routeUnplacedToCommander(id)   // 總指揮模式：還沒擺出來的聊天室先回到它所屬的總指揮 Session
        let shift = replaceFocused ?? (NSApp?.currentEvent.map { $0.modifierFlags.intersection([.command, .control, .option, .shift]) == .shift } ?? false)
        if shift, locate(id) == nil { show(id, replaceFocused: true); return }
        // 剛用 ⌘ W 關掉的 Window 裡有它：整個 Window 照原樣找回來（掛件、比例、紫框）；已經在別的 Window 就照原本的跳過去
        if reopenClosedWindow(containing: id) { return }
        show(id)
    }

    func rename(_ id: UUID, to title: String, byUser: Bool) {
        guard let i = conversations.firstIndex(where: { $0.id == id }) else { return }
        if !byUser && conversations[i].renamed { return }
        let t = KeyScan.redact(title.trimmingCharacters(in: .whitespacesAndNewlines), strongOnly: true)      // 標題會寫進 state.json 與 Claude 的 sessions：金鑰樣式只留末四碼
        guard !t.isEmpty else { return }
        if byUser { conversations[i].namedByCommander = nil }   // 使用者動手改了：之後是他的名字，總指揮不能再改
        if conversations[i].title == t {      // 使用者確認了同一個名字：也算他定的，之後自動標題不能再蓋掉
            if byUser, !conversations[i].renamed { conversations[i].renamed = true; onUserRename?(id, t) }
            return
        }
        conversations[i].title = t
        if byUser { conversations[i].renamed = true; onUserRename?(id, t) }
    }
    /// 使用者自己改名之後通知：正在跑的 Claude 要跟著改 session 名字（ChatSession.syncName），別的聊天室才找得到
    var onUserRename: ((UUID, String) -> Void)?

    static let topicLimit = 1024
    /// 說明整理：去頭尾空白、超過上限截掉；空的回 nil
    static func cleanTopic(_ raw: String) -> String? {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : String(t.prefix(topicLimit))
    }
    /// 設定聊天室說明。byUser＝使用者在 App 裡改（之後總指揮不能改，除非他放行）；否則是總指揮改（標記成總指揮寫的）
    func setTopic(_ id: UUID, _ raw: String, byUser: Bool) {
        guard let i = conversations.firstIndex(where: { $0.id == id }) else { return }
        let t = Store.cleanTopic(raw)
        conversations[i].topic = t
        conversations[i].topicByCommander = byUser || t == nil ? nil : true
    }

    func removeConversation(_ id: UUID) {
        conversations.removeAll { $0.id == id }
        vocabConversationIDs.remove(id)
        if lastLegacySelected == id { lastLegacySelected = nil }
        if lastVocabSelected == id { lastVocabSelected = nil }
        onConversationRemoved?(id)
        ensureLayout()
        pruneBundles()   // 框裡最後一段被刪：掛件也收掉
    }

    func conversation(_ id: UUID) -> Conversation? { conversations.first { $0.id == id } }

    func markInterrupted(_ id: UUID, at date: Date = Date()) {
        guard let i = conversations.firstIndex(where: { $0.id == id }) else { return }
        conversations[i].interruptedAt = date
        saveWork?.cancel()
        _ = saveNow()
    }

    func clearInterrupted(_ id: UUID) {
        guard let i = conversations.firstIndex(where: { $0.id == id }), conversations[i].interruptedAt != nil else { return }
        conversations[i].interruptedAt = nil
        saveWork?.cancel()
        _ = saveNow()
    }

    // MARK: Claude Code 的對話紀錄

    /// Claude Code 把每段對話存在 ~/.claude/projects/<資料夾路徑，非英數字換成 -> /<編號>.jsonl
    static func claudeTranscript(_ session: UUID, path: String) -> URL {
        ClaudeEnvironment.transcript(session, root: ClaudeSessions.home.path, cwd: path)
    }

    static func claudeHasSession(_ session: UUID, path: String) -> Bool {
        FileManager.default.fileExists(atPath: claudeTranscript(session, path: path).path)
    }
}

/// 設定類小檔讀不懂（壞了或新版格式）時，原檔另存一份「<檔名>.讀不到-MMdd-HHmmss」再照空的開起來：
/// 不然下次存檔會把原檔蓋掉。空檔不算（沒東西可保護）。回傳另存成功沒有（沒有原檔可存＝true）
enum UnreadableFile {
    static func setAside(_ url: URL, data: Data) -> Bool {
        guard !data.isEmpty else { return true }
        let f = DateFormatter(); f.dateFormat = "MMdd-HHmmss"
        let bad = url.deletingLastPathComponent().appendingPathComponent(url.lastPathComponent + ".讀不到-\(f.string(from: Date()))")
        let ok = (try? data.write(to: bad)) != nil
        if ok {
            NSLog("%@ 讀不到，已另存成 %@", url.lastPathComponent, bad.lastPathComponent)
            EventLog.log("檔案", "\(url.lastPathComponent) 無法讀取，已備份為 \(bad.lastPathComponent)")
        } else {
            NSLog("%@ 讀不到，另存副本失敗；原檔仍保留", url.lastPathComponent)
            EventLog.log("檔案", "\(url.lastPathComponent) 無法讀取，另存副本失敗；原檔仍保留")
        }
        return ok
    }
}
