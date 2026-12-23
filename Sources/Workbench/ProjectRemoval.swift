import Foundation

// 移除專案（側欄右鍵、整理視窗）：專案底下的聊天室會跟著從 codenv 消失（名稱、說明、分組、封存狀態、排程），
// 所以先講清楚會動到幾間，真的要移走時先留一份還原得回來的副本。

struct ProjectRemovalPrompt {
    let title: String
    let info: String
    /// 會一起移走的聊天室（含封存）；0＝空專案，照一般確認
    let total: Int
    let archived: Int
    /// 使用者在視窗上看到的就是這幾間；按下確認時多出來的沒有同意過
    let chats: Set<UUID>
}

struct ProjectRemovalError: LocalizedError {
    let errorDescription: String?
}

/// 確認視窗開著的時候專案多了聊天室：什麼都沒動，要重新問一次
struct ProjectRemovalChanged: Error {}

extension Store {
    static let projectBackupFolder = "移除專案備份"

    /// busy＝正在跑的段數
    func projectRemovalPrompt(_ id: UUID, busy: Int) -> ProjectRemovalPrompt? {
        guard let p = project(id) else { return nil }
        let chats = conversations(in: id)
        let archived = chats.filter { isArchived($0) }.count
        let running = busy == 0 ? "" : L("\n\n有 \(busy) 段對話正在跑；一起移走的話會關閉它們。")
        let info = chats.isEmpty
            ? L("只從工作台清單移除，不會刪除資料夾。")
            : L("底下有 \(chats.count) 間聊天室（其中 \(archived) 間已封存）。\n\n「聊天室留著」：只從新對話的資料夾清單拿掉，側欄的專案和聊天室都還在。\n\n「連同聊天室移走」：這 \(chats.count) 間會從 codenv 消失，包括名稱、說明、分組和排程；移走前會先存一份備份。資料夾和對話紀錄檔不會刪。") + running
        return ProjectRemovalPrompt(title: L("移除專案「\(p.name)」？"), info: info, total: chats.count, archived: archived, chats: Set(chats.map(\.id)))
    }

    /// 真的移除。confirmed＝使用者在視窗上看過的那幾間；現在多了別間就什麼都不動、丟 ProjectRemovalChanged，由呼叫端重問。
    /// 有聊天室就先備份，備份沒存成就什麼都不動、丟出錯誤。回傳備份資料夾（空專案不用備份，回 nil）
    @discardableResult
    func removeProjectKeepingBackup(_ id: UUID, confirmed: Set<UUID>, close: (UUID) -> Void) throws -> URL? {
        let chats = conversations(in: id)
        guard confirmed.isSuperset(of: chats.map(\.id)) else { throw ProjectRemovalChanged() }
        let backup = chats.isEmpty ? nil : try backUpBeforeRemoving(id, chats: chats)
        for c in chats { close(c.id) }
        if let p = project(id) { removeFromEnvs(p.path) }
        removeProject(id)
        return backup
    }

    /// 整份設定檔各複製一份，不另外發明格式：放回原位（或直接用它開 codenv）就回到移除前
    private func backUpBeforeRemoving(_ id: UUID, chats: [Conversation]) throws -> URL {
        guard let p = project(id) else { throw ProjectRemovalError(errorDescription: L("找不到這個專案。")) }
        // 剛改的還沒寫進磁碟就先寫；寫不進去的話，備份會是舊的，移除也存不了
        guard saveNow() else { throw ProjectRemovalError(errorDescription: L("設定檔現在存不進去，沒辦法先備份。")) }
        let fm = FileManager.default
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyyMMdd-HHmmss"
        let dir = directory.appendingPathComponent(Self.projectBackupFolder, isDirectory: true)
            .appendingPathComponent(f.string(from: Date()) + "-" + id.uuidString.prefix(6).lowercased(), isDirectory: true)
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            for name in ["state.json", "vocab-state.json", "schedules.json", QuotaWakeStore.defaultFileName] {
                let source = directory.appendingPathComponent(name)
                if fm.fileExists(atPath: source.path) { try fm.copyItem(at: source, to: dir.appendingPathComponent(name)) }
            }
            let archived = chats.filter { isArchived($0) }.count
            let note = """
            這是移除專案「\(p.name)」（\(p.path)）之前的 codenv 設定，含 \(chats.count) 間聊天室（\(archived) 間已封存）。
            還原：先結束 codenv，把目前的同名檔案另外收好，再把這個資料夾裡的 .json 複製回上兩層的資料夾，重開 codenv。
            整份設定會回到移除當時，之後的改動不會在裡面。
            """
            try Data(note.utf8).write(to: dir.appendingPathComponent("怎麼還原.txt"))
        } catch {
            try? fm.removeItem(at: dir)
            throw ProjectRemovalError(errorDescription: L("備份寫不進去（\(error.localizedDescription)）。"))
        }
        EventLog.log("檔案", "移除專案「\(p.name)」前已備份 \(chats.count) 間聊天室的設定：\(dir.path)")
        return dir
    }
}
