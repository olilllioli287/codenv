import Foundation
import CryptoKit

/// 沙盒聊天室的看板讀寫（nono 收緊 11/8）。沙盒裡讀不到 codenv 資料夾，codenv-todo 改經 socket 要資料：
///   board_read  → {data: 整份 collab.json, rev: 檔案內容的 SHA-256}
///   board_write → {data: 改完的整份, rev: 讀到的那份的 rev}；rev 對不上（中間有人改過）回 conflict，呼叫端重讀重做
/// 寫入沿用 CollabBoard 的做法：同一個 .lock 的 flock、防縮水備份、暫存檔＋改名。
/// 伺服器端驗證（沙盒裡的 Claude 不可信）：
///   1. 沙盒不可建立 autoApprove；其他未知最上層欄位也不能變
///   2. 新目標一律是 proposed、不能帶 autoApproved；既有目標不能從 proposed 變成 active（同意只有使用者在看板上按）
///   3. 新增或改過的步驟不能有 mode＝edit／run（那會讓沙盒外的 agy 不經詢問動手）
enum ScopedBoard {
    private static let allowedTop: Set<String> = ["items", "goals", "findings"]
    private static let maxBytes = 6_000_000
    private static let maxDeletion = 5
    private static let backupCount = 5

    private static func rev(_ d: Data) -> String { SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined() }

    private static func withLock<T>(_ url: URL, _ body: () -> T) -> T? {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = Darwin.open(url.path + ".lock", O_CREAT | O_RDWR | O_NOFOLLOW | O_NONBLOCK, 0o600)
        var info = stat()
        guard fd >= 0, fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, flock(fd, LOCK_EX) == 0 else { if fd >= 0 { close(fd) }; return nil }
        defer { flock(fd, LOCK_UN); close(fd) }
        return body()
    }

    private enum Loaded { case missing, board([String: Any], Data), refused(String) }
    /// 讀跟寫共用，拿到鎖才叫（等鎖的時候可能被換掉）。只認自己的一般檔：跟 App 自己改看板的規則一樣（CollabBoard.edit）不跟捷徑，
    /// 不然沙盒聊天室讀得到外面的檔，寫回去還會把捷徑換成一般檔、把外面的內容抄進備份
    private static func load(_ url: URL, owner: uid_t) -> Loaded {
        if UnattendedPathGuard.isSymlinkPath(url) { return .refused("看板檔（collab.json）是捷徑，沙盒聊天室不能用（原檔沒動）") }
        var info = stat()
        if lstat(url.path, &info) == 0, info.st_uid != owner { return .refused("看板檔（collab.json）是別人擁有的檔，沙盒聊天室不能用（原檔沒動）") }
        switch UnattendedModeStore.safeReadRegularFile(url) {
        case .notFound: return .missing
        case .data(let d):
            if let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] { return .board(o, d) }
            return .refused("collab.json 格式壞了（原檔沒動）")
        case .failed(let why): return .refused("collab.json 讀不了：\(why)（原檔沒動）")
        }
    }

    /// owner：測試用
    static func read(file url: URL = CollabBoardModel.todoFile, owner: uid_t = geteuid()) -> [String: Any] {
        guard let r = withLock(url, { () -> [String: Any] in
            switch load(url, owner: owner) {
            case .missing: return ["ok": true, "data": [String: Any](), "rev": ""]
            case .board(let o, let d): return ["ok": true, "data": o, "rev": rev(d)]
            case .refused(let why): return ["ok": false, "error": why]
            }
        }) else { return ["ok": false, "error": "看板檔的鎖拿不到"] }
        return r
    }

    static func write(data: Any?, rev given: String, file url: URL = CollabBoardModel.todoFile, owner: uid_t = geteuid()) -> [String: Any] {
        guard let new = data as? [String: Any] else { return ["ok": false, "error": "board_write 要帶整份 data（物件）"] }
        guard let r = withLock(url, { () -> [String: Any] in
            var old: [String: Any] = [:]
            var oldRev = "", oldBytes: Data?
            switch load(url, owner: owner) {
            case .missing: break
            case .board(let o, let d): old = o; oldRev = rev(d); oldBytes = d
            case .refused(let why): return ["ok": false, "error": why]
            }
            if oldRev != given { return ["ok": false, "conflict": true, "error": "看板剛被別人改過，請重讀再改"] }
            for key in ["items", "goals", "findings"] where old[key] != nil && new[key] == nil {
                return ["ok": false, "error": "看板修改不能省略既有欄位「\(key)」"]
            }
            if let why = validate(old: old, new: new) { return ["ok": false, "error": "沙盒聊天室的看板修改被擋下：" + why] }
            let oldCount = CollabBoardModel.elementCount(old)
            let newCount = CollabBoardModel.elementCount(new)
            if oldCount > 0, newCount == 0 {
                return ["ok": false, "error": "沙盒聊天室不能清空看板"]
            }
            if oldCount - newCount > maxDeletion {
                return ["ok": false, "error": "沙盒聊天室一次最多刪除 \(maxDeletion) 個看板元素"]
            }
            guard let out = try? JSONSerialization.data(withJSONObject: new, options: [.prettyPrinted, .sortedKeys]), out.count <= maxBytes else {
                return ["ok": false, "error": "看板資料太大或無法編碼"]
            }
            if let oldBytes { preserveBackups(for: url, current: oldBytes, newCount: newCount) }
            do { try UnattendedModeStore.atomicWriteBytes(out, to: url, tmpPrefix: "collab") }
            catch { return ["ok": false, "error": "看板檔寫不進去"] }
            return ["ok": true, "rev": rev(out)]
        }) else { return ["ok": false, "error": "看板檔的鎖拿不到"] }
        return r
    }

    private static func preserveBackups(for url: URL, current: Data, newCount: Int) {
        let backups = (0..<backupCount).map { URL(fileURLWithPath: url.path + ".bak" + ($0 == 0 ? "" : ".\($0)")) }
        // 備份的位置上要是捷徑，它指到的不是這裡的備份：不讀、不算、不往後搬，只把捷徑換成真的備份，指到的檔不動
        func saved(_ backup: URL) -> Data? {
            if case .data(let data) = UnattendedModeStore.safeReadRegularFile(backup) { return data }
            return nil
        }
        let counts = backups.compactMap { backup -> Int? in
            guard let data = saved(backup),
                  let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
            return CollabBoardModel.elementCount(object)
        }
        guard counts.isEmpty || newCount >= (counts.max() ?? 0) else { return }

        for index in stride(from: backupCount - 2, through: 0, by: -1) {
            let source = backups[index]
            guard let data = saved(source) else { continue }
            writeBackup(data, to: backups[index + 1])
        }
        writeBackup(current, to: backups[0])
    }

    private static func writeBackup(_ data: Data, to backup: URL) {
        let temporary = backup.deletingLastPathComponent()
            .appendingPathComponent(".\(backup.lastPathComponent).\(UUID().uuidString).tmp")
        guard FileManager.default.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]),
              rename(temporary.path, backup.path) == 0 else {
            try? FileManager.default.removeItem(at: temporary)
            return
        }
    }

    /// 回傳原因＝拒絕
    static func validate(old: [String: Any], new: [String: Any]) -> String? {
        // autoApprove 不屬於沙盒可寫的欄位；既有值可原樣保留，但不能由沙盒建立。
        if old["autoApprove"] == nil && new["autoApprove"] != nil { return "不能改 autoApprove" }
        for key in Set(old.keys).union(new.keys) where !allowedTop.contains(key) {
            if !valuesEqual(old[key], new[key]) { return "不能改最上層欄位「\(key)」" }
        }
        let oldGoals = (old["goals"] as? [[String: Any]]) ?? []
        let newGoalsRaw = new["goals"] ?? []
        guard let newGoals = newGoalsRaw as? [[String: Any]] else { return "goals 格式不對" }
        var oldByID: [String: [String: Any]] = [:]
        for g in oldGoals { if let id = g["id"] as? String { oldByID[id] = g } }
        for g in newGoals {
            guard let id = g["id"] as? String else { return "目標缺 id" }
            let prev = oldByID[id]
            let status = g["status"] as? String
            if let prev {
                if status == "active", (prev["status"] as? String) != "active" { return "目標「\(id)」不能由沙盒同意（只有使用者在看板上按同意）" }
                if !valuesEqual(prev["autoApproved"], g["autoApproved"]) { return "不能改 autoApproved" }
            } else {
                if status != "proposed" { return "新目標只能是提議中（proposed）" }
                if g["autoApproved"] != nil { return "新目標不能帶 autoApproved" }
            }
            let oldSteps = ((prev?["steps"] as? [[String: Any]]) ?? [])
            var oldStepByID: [String: [String: Any]] = [:]
            for st in oldSteps { if let sid = st["id"] as? String { oldStepByID[sid] = st } }
            guard let steps = (g["steps"] ?? []) as? [[String: Any]] else { return "目標「\(id)」的 steps 格式不對" }
            for st in steps {
                let mode = st["mode"] as? String
                guard mode == "edit" || mode == "run" else { continue }
                if let sid = st["id"] as? String, let was = oldStepByID[sid], valuesEqual(was, st) { continue }   // 本來就有且沒動
                return "步驟不能設 mode＝\(mode!)（會讓沙盒外的 agy 不經詢問動手）"
            }
        }
        return nil
    }

    private static func valuesEqual(_ a: Any?, _ b: Any?) -> Bool {
        if a == nil && b == nil { return true }
        guard let a, let b else { return false }
        return (a as AnyObject).isEqual(b)
    }
}
