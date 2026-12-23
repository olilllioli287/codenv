import Foundation

/// 內容算不算沙盒的。要把內容交出去的地方（交接、檢討、摘要、記憶提議、衝刺）用 Store.isSandboxed，「不知道」一律當「是」
enum SandboxStatus { case yes, no, unknown }

/// 沙盒名冊：哪些聊天室在沙盒裡跑過，連同它用過的對話編號與記憶草稿檔名。
/// 只增不減——關掉沙盒、改名、封存、刪除都不移除，因為對話紀錄檔還留在 ~/.claude。
/// 聊天室清單（state.json、vocab-state.json）只知道現在還在的，所以「能不能交給沙盒外的模型」一律兩邊一起看。
/// 指令列讀同一份：scripts/codenv-todo 的 SandboxIndex；格式改了兩邊要一起改。舊版 codenv 不認得這個檔，不讀也不寫。
///
/// 存兩份一樣的，先寫 .bak 再寫正本：寫到一半當機，至少有一份是完整的，而且 .bak 不會比正本舊
final class SandboxRegister {
    static let filename = "sandbox-chats.json"
    private struct Chat: Codable, Equatable { var sessions: Set<String> = []; var drafts: Set<String> = [] }
    private struct File: Codable, Equatable {
        var version = 1
        var chats: [String: Chat] = [:]
        mutating func merge(_ other: File) {
            for (id, c) in other.chats {
                chats[id, default: Chat()].sessions.formUnion(c.sessions)
                chats[id]?.drafts.formUnion(c.drafts)
            }
        }
    }
    private enum Copy { case missing, damaged, newer, good(File) }

    let url: URL
    private let backup: URL
    private var file = File() { didSet { index() } }
    private var chats: Set<UUID> = [], sessions: Set<UUID> = []
    /// 檔案在、卻讀不懂：不覆蓋（裡面可能有已經刪除的聊天室，別處找不回來）；所有聊天室都是「不知道」
    let unreadable: Bool
    /// 還沒寫進磁碟的
    private var dirty = false
    /// 最近一次為什麼沒寫成；nil＝都記好了
    private(set) var problem: String? { didSet { if problem == nil { told = false } } }
    /// 這個問題跟使用者講過了
    var told = false
    var retryPending = false
    private(set) var writeAttempts = 0

    init(directory: URL) {
        url = directory.appendingPathComponent(Self.filename)
        backup = url.appendingPathExtension("bak")
        let main = Self.read(url), spare = Self.read(backup)
        var known = File()
        switch (main, spare) {
        case (.good(let a), .good(let b)): known = a; known.merge(b); unreadable = false; dirty = a != b
        case (.good(let a), .missing), (.good(let a), .damaged): known = a; unreadable = false; dirty = true
        case (.missing, .good(let b)): known = b; unreadable = false; dirty = true
        // 壞的那份另外留著，用備份接手
        case (.damaged, .good(let b)): known = b; unreadable = !Self.setAside(url); dirty = true
        case (.missing, .missing): unreadable = false; dirty = true      // 空的也要寫：檔案在，指令列才分得出「沒有沙盒聊天室」和「名冊不見了」
        default: unreadable = true
        }
        file = known
        index()         // init 裡設定不會觸發 didSet
        if unreadable {
            problem = L("沙盒名冊「\(url.path)」讀不懂，分不出哪些內容是沙盒聊天室的。一般聊天室照常使用；修好之前，沙盒聊天室不會啟動，交接、AI 的對話搜尋、每日檢討會停用，封存摘要改在沙盒裡寫。把這個檔和旁邊的 .bak 移到別處再重開 codenv 會重建一份，但已經刪掉的沙盒聊天室會認不出來。")
        }
    }

    /// 不跟捷徑：名冊被換成捷徑時當成壞掉
    private static func read(_ url: URL) -> Copy {
        switch UnattendedModeStore.safeReadRegularFile(url) {
        case .notFound: return .missing
        case .failed: return .damaged
        case .data(let data):
            if let version = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["version"] as? Int, version > 1 { return .newer }
            guard let file = try? JSONDecoder().decode(File.self, from: data), file.version == 1,
                  file.chats.allSatisfy({ id, c in UUID(uuidString: id) != nil && c.sessions.allSatisfy { UUID(uuidString: $0) != nil } }) else { return .damaged }
            return .good(file)
        }
    }

    private static func setAside(_ url: URL) -> Bool {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "MMdd-HHmmss"
        return rename(url.path, url.path + ".讀不到-\(f.string(from: Date()))-\(UUID().uuidString.prefix(6).lowercased())") == 0
    }

    private func index() {
        chats = Set(file.chats.keys.compactMap(UUID.init(uuidString:)))
        sessions = Set(file.chats.values.flatMap(\.sessions).compactMap(UUID.init(uuidString:)))
    }

    /// 這段在沙盒裡跑過，或接著沙盒裡跑過的對話（刪掉之後又從「匯入」找回來的，聊天室編號是新的）
    func contains(_ chat: Conversation) -> Bool { chats.contains(chat.id) || sessions.contains(chat.claudeSession) }

    /// 補記這幾段目前的編號與名字，回傳都在磁碟上了沒有。沒有新的就不碰磁碟；
    /// 上次沒寫成的，要等下一筆新的、或 retry（定時重試、沙盒啟動前）才再寫，不會每次點聊天室都試一次
    @discardableResult
    func record(_ list: [Conversation], retry: Bool = false) -> Bool {
        var next = file
        for c in list {
            let key = c.id.uuidString.lowercased()
            next.chats[key, default: Chat()].sessions.insert(c.claudeSession.uuidString.lowercased())
            next.chats[key]?.drafts.insert(ChatSession.memoryDraftName(for: c.title))
        }
        let changed = !list.isEmpty && next != file
        if changed { file = next; dirty = true }
        guard !unreadable else { return false }
        guard dirty else { return true }
        guard changed || retry || problem == nil else { return false }
        writeAttempts += 1
        if case .good(let disk) = Self.read(url) { var both = file; both.merge(disk); if both != file { file = both } }      // 別的 codenv 記的也留著
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        // writeAtomically：新的暫存檔（0600、不跟捷徑）先落盤再換上；換上時取代的是捷徑本身，不會寫到它指的地方
        guard let data = try? encoder.encode(file), UsageSnapshotWriter.writeAtomically(data: data, to: backup) else { return failed() }
        Store.fsyncFile(backup.path)
        guard UsageSnapshotWriter.writeAtomically(data: data, to: url) else { return failed() }
        dirty = false
        problem = nil
        return true
    }

    private func failed() -> Bool {
        problem = L("沙盒名冊「\(url.path)」寫不進去（磁碟滿了，或沒有權限）。codenv 會每 30 秒再試；寫好之前，沙盒聊天室不會啟動。現在刪掉沙盒聊天室的話，之後搜尋和摘要會認不出它的紀錄。")
        return false
    }

    /// 沙盒聊天室啟動前：確定這段已經記在磁碟上。回傳不能啟動的原因
    func blocker(_ chat: Conversation) -> String? {
        if !FileManager.default.fileExists(atPath: url.path) { dirty = true }      // 執行中被刪掉：重寫
        return record([chat], retry: true) ? nil : problem
    }
}

extension Store {
    /// 唯一的判斷。找不到這段聊天室（已經刪掉）或名冊讀不懂＝不知道
    func sandboxStatus(_ id: UUID) -> SandboxStatus {
        guard let c = conversation(id) else { return .unknown }
        if c.sandbox == true || sandboxRegister.contains(c) { return .yes }
        return sandboxRegister.unreadable ? .unknown : .no
    }

    /// 內容要不要留在沙盒裡：不知道一律當成要。只給「把內容交出去」的地方問；聊天室本身要不要包沙盒跑，看的是它目前的設定（Conversation.sandbox）
    func isSandboxed(_ id: UUID) -> Bool { sandboxStatus(id) != .no }

    /// 聊天室清單一有變動就補記（開沙盒、續聊換編號、改名、匯入、開 App 載入都會經過）。
    /// 記過的聊天室關掉沙盒之後也繼續記：接下去的對話和草稿還是帶著沙盒裡的內容
    func recordSandboxChats(adding chat: Conversation? = nil, retry: Bool = false) {
        let register = sandboxRegister
        register.record(conversations.filter { $0.sandbox == true || register.contains($0) } + (chat.map { [$0] } ?? []), retry: retry)
        guard !register.unreadable, let why = register.problem else { return }       // 讀不懂的開 App 時講過了，重試也沒用
        if !register.told {
            EventLog.log("沙盒", why)
            register.told = onSandboxRegisterProblem?(why) ?? false
        }
        guard !register.retryPending else { return }
        register.retryPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
            register.retryPending = false
            self?.recordSandboxChats(retry: true)
        }
    }

    /// 接手的新聊天室帶著舊聊天室的內容（交接文字）或名字（同名的記憶草稿）：舊的算沙盒，新的也記進名冊。
    /// 要不要包沙盒跑是另一件事，照舊聊天室目前的設定，由呼叫端抄 Conversation.sandbox
    func inheritSandboxRecord(from oldID: UUID, to newID: UUID) {
        guard sandboxStatus(oldID) == .yes, let new = conversation(newID) else { return }
        recordSandboxChats(adding: new)
    }

    /// 名冊讀不懂時不交接：新聊天室會帶著舊的內容，卻沒辦法記下它算不算沙盒的。
    /// 開著沙盒的也一樣，不然寫完交接才發現新聊天室開不起來
    func sandboxHandoffBlockReason(for old: Conversation) -> String? {
        guard sandboxRegister.unreadable || sandboxStatus(old.id) == .unknown else { return nil }
        return L("交接沒有開始：沙盒名冊讀不懂，分不出新聊天室帶過去的內容算不算沙盒的，沙盒聊天室也不會啟動。請先處理名冊（重開 codenv 會看到說明）。")
    }

    /// 每日檢討的入口。寫交接要好幾分鐘，中途可能開了沙盒或刪掉聊天室：用現在的狀態，不用開工時的副本
    func reviewHandoff(_ file: URL, of source: Conversation) {
        E4BReview.review(handoffFile: file, conversationTitle: source.title, sandbox: isSandboxed(source.id))
    }

    /// 交接時的記憶提議放進看板。看板的內容任何 AI 都讀得到（codenv-todo goal ls、next），沙盒聊天室的不放。
    /// 回傳放了沒有：沒放的，Handoff.write 會留在交接文字裡
    func submitMemoryProposals(_ proposals: [Handoff.MemoryProposal], of source: Conversation, board: CollabBoardModel = .shared) -> Bool {
        guard !isSandboxed(source.id) else {
            EventLog.log("記憶整理", "交接：「\(source.title)」是沙盒聊天室，\(proposals.count) 條記憶提議沒有放看板")
            return false
        }
        MemoryAdvice.submit(proposals, from: source.title, board: board)
        return true
    }
}
