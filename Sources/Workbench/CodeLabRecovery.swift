import CryptoKit
import Foundation

/// 程式碼區「沒存的修改」復原副本。每個聊天室對同一個檔各有一份：`<路徑雜湊>.<聊天室雜湊>.json`。
/// 舊版整台共用一份 `<路徑雜湊>.json`（不知道是誰的）：照樣讀得到。
/// 不是自己的那幾份，只有使用者在「刪除這份備份」再確認一次才會刪；內容已經跟磁碟上的檔一樣時例外（沒有東西會不見）。
final class CodeLabRecovery {
    struct Copy: Codable, Equatable {
        let path: String
        let text: String
        let savedAt: Date
        let diskModificationDate: Date?
        let diskSize: UInt64?
        // 保留原本的比對基準：還原後也要能偵測旁邊 AI 在當掉前後改過檔案。
        let baseline: String?
        /// 當時實際改的那個檔（符號連結解開後）：重開還原時連結可能已經改指到別的檔。舊版寫的副本沒有這一欄，舊版讀新副本會略過它
        var target: String? = nil
    }
    struct Found: Equatable {
        let url: URL
        let copy: Copy
        /// 這個聊天室自己的（false＝別的聊天室留下的，或舊版共用的那份：不知道是誰的）
        let mine: Bool
    }

    let directory: URL
    let owner: String
    /// 自己這份原本的檔名已經被一份讀不懂的副本占住時，改用的檔名（路徑 → 檔名後綴）
    private var alternate: [String: String] = [:]
    /// 這次開著期間讀懂過或自己寫過的副本檔名：只有這些可以蓋掉
    private var known = Set<String>()
    /// 上次找副本時，有列不出來或讀不懂的
    private(set) var hasUnreadable = false

    init(directory: URL, owner: String) { self.directory = directory; self.owner = owner }

    private static func hash(_ s: String) -> String {
        SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    static func canonical(_ path: String) -> String { URL(fileURLWithPath: path).standardizedFileURL.path }

    /// 這個聊天室自己的那一份；寫入與「存檔後刪除」只碰這個檔
    func ownURL(for path: String) -> URL {
        let path = Self.canonical(path)
        return directory.appendingPathComponent(Self.hash(path) + "." + String(Self.hash(owner).prefix(16)) + (alternate[path] ?? "") + ".json")
    }
    /// 舊版共用的那一份
    func legacyURL(for path: String) -> URL {
        directory.appendingPathComponent(Self.hash(Self.canonical(path)) + ".json")
    }

    func write(_ copy: Copy) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // 那個位置有一份沒讀懂、也沒問過使用者的：不能蓋掉，換一個檔名
        if !known.contains(ownURL(for: copy.path).lastPathComponent), FileManager.default.fileExists(atPath: ownURL(for: copy.path).path) {
            alternate[Self.canonical(copy.path)] = "-" + UUID().uuidString.prefix(8).lowercased()
        }
        try encoder.encode(copy).write(to: ownURL(for: copy.path), options: .atomic)
        known.insert(ownURL(for: copy.path).lastPathComponent)
    }

    /// 存檔後清掉自己的副本。沒讀懂、沒問過使用者的那份不是這次的東西，不刪
    func removeOwn(for path: String) throws {
        guard known.contains(ownURL(for: path).lastPathComponent) else { return }
        try Self.remove(ownURL(for: path))
    }

    static func remove(_ url: URL) throws {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try FileManager.default.removeItem(at: url)
    }

    /// 不記路徑和內容：檔名是雜湊
    static func logFailure(_ what: String, _ url: URL, _ error: Error) {
        let e = error as NSError
        EventLog.log("檔案", "程式碼區復原副本：\(what)（\(url.lastPathComponent.prefix(8))，\(e.domain) \(e.code)）")
    }

    /// 可以問使用者的副本：自己的排最前面，其他由新到舊。
    /// claimed＝別的開著的聊天室正在用的（還沒存、或正在問），那是它的，不拿來問也不刪。
    func candidates(for path: String, claimed: Set<String> = [], maxBytes: Int) -> [Found] {
        let want = Self.canonical(path), prefix = Self.hash(want) + ".", own = ownURL(for: path).lastPathComponent
        hasUnreadable = false
        var names: [String] = []
        do { names = try FileManager.default.contentsOfDirectory(atPath: directory.path) }
        catch CocoaError.fileReadNoSuchFile {}      // 還沒寫過任何副本
        catch { hasUnreadable = true; Self.logFailure("資料夾列不出來", directory, error) }
        // 列不出來時，自己那份照檔名還是找得到
        if !names.contains(own), FileManager.default.fileExists(atPath: directory.appendingPathComponent(own).path) { names.append(own) }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return names.filter { $0.hasPrefix(prefix) && $0.hasSuffix(".json") && ($0 == own || !claimed.contains($0)) }
            .compactMap { name -> Found? in
                let url = directory.appendingPathComponent(name)
                guard let data = try? Data(contentsOf: url), let copy = try? decoder.decode(Copy.self, from: data),
                      Self.canonical(copy.path) == want, copy.text.utf8.count <= maxBytes else {
                    hasUnreadable = true
                    return nil
                }
                if name == own { known.insert(name) }
                return Found(url: url, copy: copy, mine: name == own)
            }
            .sorted { ($0.mine ? 1 : 0, $0.copy.savedAt) > ($1.mine ? 1 : 0, $1.copy.savedAt) }
    }

    /// 還原到這裡：在自己名下留一份。別的聊天室那份不動（那是它的）；舊版共用的沒有主人，寫好了才移走。
    /// 寫不進去就丟出錯誤、來源原封不動
    func adopt(_ found: Found) throws {
        guard !found.mine else { return }
        try write(found.copy)
        if found.url == legacyURL(for: found.copy.path) {
            do { try Self.remove(found.url) }
            catch { Self.logFailure("已經收到自己名下，但舊版共用的那份刪不掉，先留著", found.url, error) }     // 內容已經存好，還原照樣算成功
        }
    }
}
