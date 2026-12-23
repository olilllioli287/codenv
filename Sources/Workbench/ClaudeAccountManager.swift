import Foundation
import Combine

/// 與 Workspace 同在主執行緒。列只包含別名與可顯示的狀態。
final class ClaudeAccountManager: ObservableObject {
    struct Row: Identifiable, Equatable {
        let id: UUID
        let name: String
        let status: String
        let blockedReason: String?
        var warning: String? = nil
    }
    @Published private(set) var rows: [Row] = []
    @Published private(set) var loginPane: TerminalPane?
    @Published private(set) var loginAccountID: UUID?
    private unowned let store: Store
    weak var workspace: Workspace?
    var scheduled: (UUID) -> Bool = { _ in false }
    private var warnings: [UUID: String] = [:]
    private var states: [UUID: (String, String?)] = [:]

    private struct Probe {
        let env: ClaudeEnvironment
        let ready: Bool
        let expires: TimeInterval
    }
    // 登入狀態與帳號／CLI 層級的失敗屬於整個帳號；按設定指紋分的只有「這份設定驗過沒有」。
    private var cache: [UUID: [Data: Probe]] = [:]
    // 一個帳號同時只跑一個探測，避免不同指紋的結果交錯寫回。
    private var pending: [UUID: UUID] = [:]
    // forget 一次加一；不走 pending 的手動切換查詢靠它判斷結果是否過期。
    private var generations: [UUID: Int] = [:]
    func generation(_ id: UUID) -> Int { generations[id, default: 0] }

    private func remember(_ id: UUID, _ probe: Probe) {
        // 和舊快取矛盾代表登出或重新登入過，舊結果整批作廢。
        if cache[id]?.values.contains(where: { $0.ready != probe.ready }) == true { cache[id] = nil }
        cache[id, default: [:]][probe.env.fingerprint] = probe
    }

    /// 快取與進行中的探測一起作廢，舊回呼不能再寫回。
    private func forget(_ id: UUID) {
        cache[id] = nil
        pending[id] = nil
        generations[id, default: 0] += 1
    }

    /// 備援帳號現在為什麼不能用；nil＝可用，或還在確認（剛開 App 都是「待確認」，當成不可用會讓有效的備援失效）。
    func fallbackUnavailable(_ id: UUID) -> String? {
        let matches = store.claudeAccounts.filter { $0.id == id }
        guard let account = matches.first else { return "帳號已移除" }
        if account.disabled || matches.count > 1 { return "帳號已停用" }
        return states[id]?.0 == "未登入" ? "帳號需要重新登入" : nil
    }

    /// 手動切換時查到未登入或查詢失敗；需要停用的失敗和探測走同一套。
    func loginCheckFailed(_ id: UUID, error: Error?) {
        forget(id)
        ClaudeAccountUsage.shared.invalidate(id)
        if let i = try? index(id) { _ = recordFailure(error ?? ClaudeBlock("請先登入"), id: id, index: i) }
        refresh()
    }

    init(store: Store) {
        self.store = store
        refresh()
    }

    private func refresh() {
        let updated = store.claudeAccounts.map {
            let state = states[$0.id]
            return Row(id: $0.id, name: $0.name, status: $0.disabled ? "已停用" : state?.0 ?? "待確認",
                       blockedReason: state?.1 ?? ($0.disabled ? "帳號目錄或登記異常" : nil), warning: warnings[$0.id])
        }
        if rows != updated { rows = updated }
    }

    private func perform(_ body: () throws -> Void) -> String? {
        defer { refresh() }
        do { try body(); return nil }
        catch let e as ClaudeBlock { return e.errorDescription }
        catch { return "帳號操作失敗，請檢查目錄與設定權限" }
    }

    private func persist(_ accounts: [ClaudeAccount]) throws {
        let old = store.claudeAccounts
        store.claudeAccounts = accounts
        guard store.saveNow() else {
            store.claudeAccounts = old
            throw ClaudeBlock("帳號未能儲存")
        }
    }

    private func alias(_ name: String) throws -> String {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty, !n.contains("@"), !n.contains(where: \.isNewline) else { throw ClaudeBlock("請填本機別名，勿填信箱") }
        return n
    }

    private func index(_ id: UUID) throws -> Int {
        let matches = store.claudeAccounts.indices.filter { store.claudeAccounts[$0].id == id }
        guard matches.count == 1 else { throw ClaudeBlock("帳號未登記或重複") }
        return matches[0]
    }

    @discardableResult func add(name: String) -> String? {
        perform {
            let name = try alias(name)
            let account = try ClaudeEnvironment.create(name: name) { account in
                try persist(store.claudeAccounts + [account])
            }
            let env = try checked(account.id, cwd: account.configDirectory, probe: false)
            startProbe(account.id, env: env)
        }
    }

    @discardableResult func rename(id: UUID, name: String) -> String? {
        perform {
            var accounts = store.claudeAccounts
            accounts[try index(id)].name = try alias(name)
            try persist(accounts)
        }
    }

    @discardableResult func remove(id: UUID) -> String? {
        perform {
            guard loginAccountID != id, !store.conversations.contains(where: { $0.claudeAccountID == id || $0.claudeFallbackID == id }) else {
                throw ClaudeBlock("仍有聊天室或登入終端使用這個帳號")
            }
            var accounts = store.claudeAccounts
            accounts.remove(at: try index(id))
            try persist(accounts)
            ClaudeAccountUsage.shared.invalidate(id)
            forget(id)
            states[id] = nil
            warnings[id] = nil
        }
    }

    func restore() {
        let counts = Dictionary(grouping: store.claudeAccounts, by: \.id)
        if counts.values.contains(where: { $0.count > 1 }) {
            for i in store.claudeAccounts.indices where counts[store.claudeAccounts[i].id]?.count != 1 {
                store.claudeAccounts[i].disabled = true
            }
            _ = store.saveNow()
            refresh()
        }
        for a in store.claudeAccounts where !a.disabled {
            _ = recheck(id: a.id)
        }
    }

    func checked(_ id: UUID, cwd: String, probe: Bool, requireLogin: Bool = false) throws -> ClaudeEnvironment {
        try validateAccount(id, cwd: cwd, probe: probe, requireLogin: requireLogin, recovering: false)
    }

    private func validateAccount(_ id: UUID, cwd: String, probe: Bool, requireLogin: Bool, recovering: Bool) throws -> ClaudeEnvironment {
        let i = try index(id)
        var a = store.claudeAccounts[i]
        if recovering { a.disabled = false }
        guard !a.disabled else { throw ClaudeBlock("帳號已停用") }
        defer { refresh() }
        do {
            var messages: [String] = []
            let env = try ClaudeEnvironment.validate(&a, cwd: cwd, warn: { messages.append($0) }) { updated in
                var accounts = store.claudeAccounts
                accounts[i] = updated
                try persist(accounts)
            }
            if store.claudeAccounts[i].disabled {
                var accounts = store.claudeAccounts
                accounts[i] = a
                try persist(accounts)
            }
            warnings[id] = messages.isEmpty ? nil : messages.joined(separator: "\n")
            if probe {
                guard loginAccountID != id else { throw ClaudeBlock("登入尚未結束") }
                guard let item = cache[id]?[env.fingerprint], item.expires > ProcessInfo.processInfo.systemUptime,
                      item.env.root == env.root, item.env.executable == env.executable else {
                    startProbe(id, env: env)
                    throw ClaudeBlock("正在確認登入狀態，請稍後重試", pendingProbe: true)
                }
                if requireLogin && !item.ready { throw ClaudeBlock("請先登入") }
            }
            return env
        } catch {
            throw recordFailure(error, id: id, index: i)
        }
    }

    private func recordFailure(_ error: Error, id: UUID, index i: Int) -> ClaudeBlock {
        let failure = error as? ClaudeBlock ?? ClaudeBlock("設定或目錄無法驗證")
        if failure.disable {
            ClaudeAccountUsage.shared.invalidate(id)
            forget(id)
            store.claudeAccounts[i].disabled = true
            let saved = store.saveNow()
            if let workspace {
                for c in store.conversations where c.claudeAccountID == id {
                    workspace.panes[c.id]?.terminate()
                }
            }
            if loginAccountID == id { cancelLogin() }
            if !saved {
                states[id] = ("已停用", "停用狀態未能儲存，請勿重新啟動")
                return ClaudeBlock("已停用，未能儲存停用狀態")
            }
        }
        states[id] = (failure.errorDescription == "請先登入" ? "未登入" : "待確認", failure.errorDescription)
        return failure
    }

    private func startProbe(_ id: UUID, env: ClaudeEnvironment) {
        let key = env.fingerprint
        guard pending[id] == nil, let index = try? self.index(id) else { return }
        let account = store.claudeAccounts[index]
        let ticket = UUID()
        pending[id] = ticket
        cache[id]?[key] = nil
        states[id] = ("待確認", "正在確認登入狀態，請稍後重試")
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let result = Result { try env.status() }
            let confirmation = Result {
                var copy = account
                return try ClaudeEnvironment.validate(&copy, cwd: env.cwd, readOnly: true)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.pending[id] == ticket else { return }
                self.pending[id] = nil
                guard let i = try? self.index(id), !self.store.claudeAccounts[i].disabled else { return }
                defer { self.refresh() }
                do {
                    guard self.store.claudeAccounts[i].rootIdentity == account.rootIdentity else {
                        self.forget(id)
                        throw ClaudeBlock("帳號目錄登記已變更，請重新檢查")
                    }
                    // 未登入和 status() 的失敗（版本、登入方式、帳號根）是整個帳號的事；confirmation 只關係這份設定。
                    if (try? result.get()) != true { self.forget(id) }
                    let confirmed = try confirmation.get()
                    let ready = try result.get()
                    guard confirmed == env else { throw ClaudeBlock("查詢期間設定已變更，請重新檢查") }
                    self.remember(id, Probe(env: env, ready: ready, expires: ProcessInfo.processInfo.systemUptime + 1800))
                    self.states[id] = ready ? ("已登入", nil) : ("未登入", "請先登入")
                    if ready {
                        ClaudeAccountUsage.shared.signedIn(id) { [weak self] in
                            self?.usageEnvironment(for: account)
                        }
                    } else {
                        ClaudeAccountUsage.shared.invalidate(id)
                    }
                } catch {
                    ClaudeAccountUsage.shared.invalidate(id)
                    _ = self.recordFailure(error, id: id, index: i)
                }
            }
        }
    }

    // 背景只驗證帳號副本，不補連結。回主佇列核對登記與登入快取。
    private func usageEnvironment(for account: ClaudeAccount) -> ClaudeEnvironment? {
        precondition(!Thread.isMainThread)
        var copy = account
        let result = Result {
            try ClaudeEnvironment.validate(&copy, cwd: account.configDirectory, readOnly: true)
        }
        return DispatchQueue.main.sync {
            let id = account.id
            guard let i = try? index(id), !store.claudeAccounts[i].disabled,
                  store.claudeAccounts[i].rootIdentity == account.rootIdentity,
                  loginAccountID != id, cache[id]?.values.contains(where: \.ready) == true else { return nil }
            do {
                let env = try result.get()
                guard let item = cache[id]?[env.fingerprint], item.expires > ProcessInfo.processInfo.systemUptime,
                      item.env.root == env.root, item.env.executable == env.executable else {
                    startProbe(id, env: env)
                    refresh()
                    return nil
                }
                return item.ready ? env : nil
            } catch {
                _ = recordFailure(error, id: id, index: i)
                refresh()
                return nil
            }
        }
    }

    @discardableResult func recheck(id: UUID) -> String? {
        perform {
            let a = store.claudeAccounts[try index(id)]
            guard loginAccountID != id else { throw ClaudeBlock("登入尚未結束") }
            forget(id)
            let env = try validateAccount(id, cwd: a.configDirectory, probe: false, requireLogin: false, recovering: true)
            startProbe(id, env: env)
        }
    }

    @discardableResult func login(id: UUID) -> String? {
        perform {
            guard loginPane == nil, let workspace else { throw ClaudeBlock("登入終端尚未就緒或已開啟") }
            let a = store.claudeAccounts[try index(id)]
            let env = try checked(id, cwd: a.configDirectory, probe: true)
            let pane = TerminalPane(theme: workspace.theme)
            pane.onExit = { [weak self, weak pane] _ in
                DispatchQueue.main.async {
                    guard let self, let pane, self.loginPane === pane else { return }
                    self.loginPane = nil
                    self.loginAccountID = nil
                    _ = self.recheck(id: id)
                }
            }
            try pane.startClaude(env, arguments: ["auth", "login"])
            forget(id)
            ClaudeAccountUsage.shared.invalidate(id)
            loginAccountID = id
            loginPane = pane
            states[id] = ("登入中", "請完成登入")
        }
    }

    func cancelLogin() { loginPane?.terminate() }

    /// leaving＝要離開目前這個帳號、切回預設：目前帳號已停用也要能走，只是讀對話檔時仍核對目錄身分。
    func selectionBlockReason(conversationID id: UUID, allowTransfer: Bool = false, leaving: Bool = false) -> String? {
        guard let c = store.conversation(id), let workspace else { return "找不到聊天室" }
        if !allowTransfer && c.claudeAccountID != nil && c.claudeHistoryExpected == true {
            return "此格已有獨立對話紀錄，不能切回預設帳號覆蓋原紀錄。請另開預設帳號聊天室。"
        }
        guard c.sandbox != true else { return "nono 沙盒不支援新帳號" }
        if scheduled(id) { return "這格有排程、額度喚醒或交接中，請先解除" }
        guard (try? OutboxPersistence(directory: store.directory, conversationID: id).read().isEmpty) == true
        else { return "寄件匣有待送訊息或無法讀取" }
        if let chat = workspace.panes[id] as? ChatPane, chat.session.hasPendingPermission { return "請先處理等待中的權限要求" }
        guard c.modelCategory == "claude", c.terminal != true,
              store.status[id] == nil || store.status[id] == .idle,
              store.backgroundModel[id] == nil, SessionActivity.shared.running(id).isEmpty,
              !workspace.woken.contains(id),
              c.interruptedAt == nil, c.commanderDispatches?.isEmpty != false,
              !store.conversations.contains(where: { $0.commanderDispatches?.contains(where: { $0.assignerID == id }) == true })
        else { return "請確認是閒置的 Claude 聊天室，且沒有進行中的派工或中斷工作" }
        if let pane = workspace.panes[id] {
            guard let chat = pane as? ChatPane, (allowTransfer || !chat.session.isRunning), chat.session.status == .idle,
                  !chat.session.hasPendingPermission, !chat.session.hasUnacknowledgedInput,
                  !chat.inputBar.busy, !chat.isBangRunning, chat.codeLab?.isProgramRunning != true,
                  !chat.session.hasPendingHeldPeerMessage, chat.session.forkFrom == nil else { return "聊天室仍在使用中" }
        }
        guard let transcript = try? store.accountTranscript(c, leaving: leaving) else { return "帳號或歷史目錄無法驗證" }
        var metadata = stat()
        let exists = lstat(transcript.path, &metadata) == 0
        if allowTransfer && exists {
            guard metadata.st_mode & S_IFMT == S_IFREG, metadata.st_nlink == 1,
                  metadata.st_uid == getuid(), metadata.st_size > 0 else { return "歷史檔案不安全或沒有內容" }
            return nil
        }
        guard c.claudeHistoryExpected != true, !exists, errno == ENOENT,
              ![AgyBridge.transcript(for: c.claudeSession), CodexBridge.transcript(for: c.claudeSession),
                CopilotBridge.transcript(for: c.claudeSession), LocalBridge.transcript(for: c.claudeSession),
                AppleBridge.transcript(for: c.claudeSession)].contains(where: { FileManager.default.fileExists(atPath: $0.path) })
        else { return "已有歷史，不能改綁帳號" }
        return nil
    }

    /// 手動切換不沿用先前的登入快取，確認後讓下一次送出可直接接續。
    func transferEnvironment(_ id: UUID?, cwd: String) throws -> ClaudeEnvironment {
        if let id {
            guard loginAccountID != id else { throw ClaudeBlock("登入尚未結束") }
            return try checked(id, cwd: cwd, probe: false)
        }
        guard let cli = ClaudeEnvironment.cli else { throw ClaudeBlock("找不到 Claude CLI") }
        return ClaudeEnvironment(root: ClaudeSessions.home.path, cwd: cwd, fingerprint: Data(), executable: cli)
    }

    func acceptTransferProbe(_ key: UUID?, env: ClaudeEnvironment) throws {
        guard try transferEnvironment(key, cwd: env.cwd) == env else { throw ClaudeBlock("確認登入期間設定已變動") }
        if let key {
            pending[key] = nil
            remember(key, Probe(env: env, ready: true, expires: ProcessInfo.processInfo.systemUptime + 1800))
            _ = try checked(key, cwd: env.cwd, probe: true, requireLogin: true)
            // 剛取消的可能是唯一會登記用量的探測。用量走帳號根設定：快取可用就直接登記，否則補一次探測。
            if let account = store.claudeAccounts.first(where: { $0.id == key }),
               (try? checked(key, cwd: account.configDirectory, probe: true, requireLogin: true)) != nil {
                ClaudeAccountUsage.shared.signedIn(key) { [weak self] in self?.usageEnvironment(for: account) }
            }
            states[key] = ("已登入", nil)
            refresh()
        }
    }

    @discardableResult func select(conversationID id: UUID, accountID: UUID?) -> String? {
        perform {
            guard let i = store.conversations.firstIndex(where: { $0.id == id }) else { throw ClaudeBlock("找不到聊天室") }
            let c = store.conversations[i]
            if let reason = selectionBlockReason(conversationID: id) { throw ClaudeBlock(reason) }
            let cwd = store.workingDirectory(for: c)
            if accountID != nil {
                guard ChatSession.extraArgs.isEmpty, (c.permissionMode ?? Prefs.shared.permissionMode) != "bypassPermissions" else {
                    throw ClaudeBlock("新帳號禁止略過權限或額外啟動參數")
                }
            }
            if let current = c.claudeAccountID, current != accountID {
                let env = try checked(current, cwd: cwd, probe: false)
                guard try !env.hasHistory(c.claudeSession) else { throw ClaudeBlock("已有歷史，不能改綁帳號") }
            }
            if let key = accountID {
                let env = try checked(key, cwd: cwd, probe: true, requireLogin: true)
                guard try !env.hasHistory(c.claudeSession) else { throw ClaudeBlock("已有歷史，不能改綁帳號") }
            }
            if accountID == nil && Store.claudeHasSession(c.claudeSession, path: cwd) { throw ClaudeBlock("已有預設帳號歷史") }
            store.conversations[i].claudeFallbackID = nil
            store.conversations[i].claudeAccountID = accountID
            guard store.saveNow() else {
                store.conversations[i] = c
                throw ClaudeBlock("未儲存帳號選擇")
            }
            if let chat = workspace?.panes[id] as? ChatPane {
                chat.session.claudeAccountID = accountID
                chat.inputBar.ctxStrip.usage.accountID = accountID
            }
        }
    }
}
