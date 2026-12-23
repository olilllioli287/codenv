import Foundation

/// Copilot 要權限的請求 → 會動到哪些檔案，給「接受修改」判斷能不能不問就放行。
/// 只認得下面列出的欄位與型別，其他一律回 nil（要問）。不要為了少問一次去猜新的寫法：先抓到真的請求，再加進清單和測試。
///
/// 樣本（Copilot CLI 1.0.129，12/22 實際抓的；完整的在 Audit1222LocalToolsTests）：
///   改檔、新增、刪除、改名都是 {kind: edit, rawInput: {fileName: 絕對路徑, diff}, locations: [{path}]}，一次一個檔。
///   改名時 fileName 是新名字，舊名字只在 diff 的檔頭裡。
struct CopilotRequestPaths {
    /// nil＝有認不得的地方，要問。空陣列＝沒有指定檔案（搜尋整個工作資料夾）
    static func scan(_ call: [String: Any], kind: String, directory: String) -> [String]? {
        var named: [String] = []
        for (key, value) in call {
            switch key {
            case "kind", "status", "toolCallId", "title":
                guard isPlainText(value) else { return nil }
            case "locations":
                guard let list = value as? [[String: Any]] else { return nil }
                for l in list {
                    guard let path = validPath(l["path"]), l.allSatisfy({ $0.key == "path" || ($0.key == "line" && isNumber($0.value)) }) else { return nil }
                    named.append(path)
                }
            case "rawInput": break
            default: return nil
            }
        }
        if let patch = call["rawInput"] as? String {
            return kind == "edit" ? files(in: patch, named: named, directory: directory) : nil
        }
        guard let raw = call["rawInput"] as? [String: Any] else { return nil }

        var diff: String?
        for (key, value) in raw {
            switch (kind, key) {
            case (_, "path"), ("edit", "fileName"):
                guard let path = validPath(value) else { return nil }
                named.append(path)
            case ("edit", "diff"):
                guard let text = value as? String else { return nil }
                diff = text
            case ("read", "view_range"):
                guard let range = value as? [Any], range.allSatisfy(isNumber) else { return nil }
            case ("read", "forceReadLargeFiles"), ("search", "multiline"), ("search", "-n"), ("search", "-i"):
                guard isBool(value) else { return nil }
            case ("search", "paths"):
                if let list = value as? [String] {
                    for v in list { guard let path = validPath(v) else { return nil }; named.append(path) }
                } else {
                    guard let path = validPath(value), !path.contains(where: { $0 == " " || $0 == "," }) else { return nil }      // 一個字串可能塞了好幾個路徑
                    named.append(path)
                }
            case ("search", "pattern"), ("search", "query"), ("search", "glob"), ("search", "output_mode"):
                guard isPlainText(value) else { return nil }
            case ("search", "head_limit"), ("search", "-A"), ("search", "-B"), ("search", "-C"):
                guard isNumber(value) else { return nil }
            default: return nil
            }
        }
        if let diff { return files(in: diff, named: named, directory: directory) }
        if kind == "edit" { return nil }      // 只有檔名、沒說要改什麼
        return named.isEmpty && kind != "search" ? nil : named
    }

    private static func isPlainText(_ v: Any) -> Bool { (v as? String).map { !$0.contains(where: \.isNewline) } ?? false }

    // JSON 的 true 也能轉成 NSNumber，要分開認
    private static func isBool(_ v: Any) -> Bool { (v as? NSNumber).map { CFGetTypeID($0) == CFBooleanGetTypeID() } ?? false }
    private static func isNumber(_ v: Any) -> Bool { v is NSNumber && !isBool(v) }

    private static func validPath(_ v: Any?) -> String? {
        guard let s = v as? String, !s.isEmpty, s == s.trimmingCharacters(in: .whitespaces),
              !s.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) }) else { return nil }
        return s
    }

    /// 補丁會動到的檔加上請求裡點名的檔
    private static func files(in patch: String, named: [String], directory: String) -> [String]? {
        func absolute(_ p: String) -> String { p.hasPrefix("/") ? p : (directory.hasSuffix("/") ? directory : directory + "/") + p }
        // 「a/etc/x」也可能是 /etc/x：開頭那層在根目錄真的有就分不出來
        func maybeAbsolute(_ p: String) -> Bool { p.hasPrefix("/") || FileManager.default.fileExists(atPath: "/" + p.prefix { $0 != "/" }) }
        let known = Set(named.map(absolute))
        if patch.hasPrefix("@@") {
            // 只有段落、沒有檔頭：點名的剛好一個檔才知道是改誰。補上檔頭再用同一套掃，段落後面夾了別的檔一樣認得出來
            guard known.count == 1 else { return nil }
            let p = PatchPaths("--- a/x\n+++ b/x\n" + patch)
            return p.complete && p.diffs.count == 1 && p.diffs[0].oldLines + p.diffs[0].newLines > 0 ? named : nil
        }
        let p = PatchPaths(patch)
        guard p.complete else { return nil }
        var out = named + p.paths
        for d in p.diffs {
            // 檔頭「a/private/x」可能是 private/x，也可能是 /private/x（Copilot 直接把 a 接在絕對路徑前面）：只有跟點名的檔對得起來才算知道
            guard let target = d.new ?? d.old, d.oldLines + d.newLines > 0,       // 只有檔頭：沒說要改什麼
                  d.old != nil || d.oldLines == 0, d.new != nil || d.newLines == 0 else { return nil }      // 說沒有這一邊，段落裡卻有它的內容
            // 補丁工具有的照字面讀檔頭、有的去掉第一層（-p1）：兩種讀法指到的檔都要檢查，其中一種在外面就會問
            for raw in [d.old, d.new].compactMap({ $0 }) {
                let stripped = raw.drop { $0 != "/" }.drop { $0 == "/" }
                for reading in raw.contains("/") ? [raw, String(stripped)] : [raw] {
                    guard let path = validPath(reading) else { return nil }
                    if !out.contains(path) { out.append(path) }
                }
            }
            let side = d.new != nil ? "b" : "a"
            if known.isEmpty {
                // 沒有另外點名：兩邊檔頭齊全、講的是同一個檔（或一邊是 /dev/null）才認
                guard target.hasPrefix(side + "/"), d.old == nil || d.new == nil || (d.old!.hasPrefix("a/") && d.old!.dropFirst() == target.dropFirst()),
                      let path = validPath(String(target.dropFirst(2))), !maybeAbsolute(path) else { return nil }
                if !out.contains(path) { out.append(path) }
                continue
            }
            func glued(_ raw: String?, _ s: String) -> String? { raw?.hasPrefix(s + "/") == true ? String(raw!.dropFirst()) : nil }
            let read: (String, String) -> String?
            var isGlued = false
            if let p = glued(d.new, "b") ?? glued(d.old, "a"), known.contains(p == "/dev/null" ? glued(d.old, "a") ?? p : p) {
                read = glued; isGlued = true
            } else if target.hasPrefix(side + "/"), known.contains(absolute(String(target.dropFirst(2)))) {
                // 另一邊是別的檔（搬移）時，它沒有點名可以對，分不出來就問
                read = { raw, s in raw.hasPrefix(s + "/") && (raw.dropFirst() == target.dropFirst() || !maybeAbsolute(String(raw.dropFirst(2)))) ? String(raw.dropFirst(2)) : nil }
            } else if known.contains(absolute(target)), ![d.old, d.new].contains(where: { $0?.hasPrefix("a/") == true || $0?.hasPrefix("b/") == true }) {
                read = { raw, _ in raw }       // 沒有 a/、b/ 的寫法。帶著 a/、b/ 卻要照字面才對得上的不收：那也可能是指另一個檔
            } else { return nil }
            for (raw, s, lines) in [(d.old, "a", d.oldLines), (d.new, "b", d.newLines)] {
                guard let raw else { continue }
                // Copilot 的絕對路徑寫法把「沒有這一邊」（新增或刪除）寫成「a/dev/null」，但它也可能真的是工作資料夾裡的 dev/null。
                // 段落裡有這一邊的內容就不是新增或刪除，要問；沒有內容時，上面已經照工作資料夾裡的檔檢查過（dev 是連到外面的連結就會問）
                if isGlued, raw == s + "/dev/null" {
                    if lines > 0 { return nil }
                    continue
                }
                guard let path = validPath(read(raw, s)) else { return nil }
                if !out.contains(path) { out.append(path) }
            }
        }
        return out
    }
}

/// 補丁裡寫了哪些檔。支援 apply_patch（*** Add File: …）與 git diff／unified diff。
/// 有任何一行看不懂、帶引號或跳脫、連結、行數對不上，complete 就是 false。
struct PatchPaths {
    /// apply_patch 寫明的路徑
    private(set) var paths: [String] = []
    /// diff 的 ---／+++ 檔頭，照原樣（含 a/、b/）；nil＝那一邊沒有檔案（新增或刪除）
    /// oldLines、newLines：所有段落加起來，兩邊各有幾行（含沒改的）；段落的內容行數跟 @@ 寫的對不上時 complete 是 false
    private(set) var diffs: [(old: String?, new: String?, oldLines: Int, newLines: Int)] = []
    private(set) var complete = true

    init(_ patch: String) {
        let lines = patch.textLines().map(String.init)
        if lines.first(where: { !$0.isEmpty })?.hasPrefix("***") == true {
            scanApplyPatch(lines)
            // 要整份包在 Begin／End 裡：沒包的話，別的補丁工具可能跳過這幾行、去套裡面夾的差異
            if lines.first(where: { !$0.isEmpty }) != "*** Begin Patch" || lines.last(where: { !$0.isEmpty }) != "*** End Patch" { complete = false }
        } else { scanUnified(lines) }
        if (paths.isEmpty && diffs.isEmpty) || patch.contains(where: { $0 == "\r" }) { complete = false }      // 單獨的 \r：別的程式可能當成換行，行的切法就不一樣
    }

    private func isClear(_ s: String) -> Bool {
        !s.isEmpty && s == s.trimmingCharacters(in: .whitespaces) && !s.contains("\"") && !s.contains("\\")
            && !s.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }

    // MARK: apply_patch

    /// 內容行一定以空白、+、-、@@ 開頭，所以 *** 開頭的只會是檔頭
    private mutating func scanApplyPatch(_ lines: [String]) {
        var inFile = false, previous = ""
        var bare = false        // 寫了檔名（新增、修改、刪除、改名）卻還沒看到內容
        defer { if bare { complete = false } }
        for l in lines {
            defer { previous = l }
            if l.hasPrefix("+") || l.hasPrefix("-") { bare = false } else if l.hasPrefix("***"), !l.hasPrefix("*** Move to: "), bare { complete = false }
            if l.hasPrefix("***") {
                if l == "*** Begin Patch" || l == "*** End Patch" { inFile = false; continue }
                if l == "*** End of File" { continue }
                let heads = ["*** Add File: ", "*** Update File: ", "*** Delete File: "] + (previous.hasPrefix("*** Update File: ") ? ["*** Move to: "] : [])
                guard let head = heads.first(where: { l.hasPrefix($0) }) else { complete = false; continue }
                let path = String(l.dropFirst(head.count))
                guard isClear(path) else { complete = false; continue }
                if !paths.contains(path) { paths.append(path) }
                inFile = true
                bare = true
                continue
            }
            if l.isEmpty { continue }
            if isHeader(previous, "---"), isHeader(l, "+++") { complete = false }      // 像差異的檔頭，不確定是內容還是另一個檔
            if !inFile || !["+", "-", " ", "@"].contains(l.first) { complete = false }
        }
    }

    /// 補丁工具會當成檔頭的寫法：後面接空格或 tab，前面可以縮排
    private func isHeader(_ l: String, _ mark: String) -> Bool {
        let t = l.drop { $0.isWhitespace }
        return t.hasPrefix(mark) && t.dropFirst(mark.count).first?.isWhitespace == true
    }

    // MARK: git diff／unified diff

    private mutating func scanUnified(_ lines: [String]) {
        var old = 0, new = 0            // 這一段 @@ 還剩幾行內容；裡面的 "--- x" 是內容不是檔頭
        var git: String?                // 「diff --git 」後面那段，等 ---／+++ 出來再核對
        var pendingOld: String?         // 有 --- 還沒等到 +++
        var inFile = false
        for (i, l) in lines.enumerated() {
            if old > 0 || new > 0 {
                switch l.first {
                case "+": new -= 1
                case "-": old -= 1
                case " ": old -= 1; new -= 1
                case "\\": break                                    // \ No newline at end of file
                case nil where i < lines.count - 1: old -= 1; new -= 1   // 有的工具把空白內容行的那個空格吃掉
                default: complete = false; old = 0; new = 0
                }
                if old < 0 || new < 0 { complete = false; old = 0; new = 0 }
                continue
            }
            if l.isEmpty || l.hasPrefix("\\ ") || l == "copilot:whole-file-v1" { continue }
            if l.hasPrefix("index ") {
                let parts = l.split(separator: " ")
                if parts.count > 3 || l.contains("\t") || (parts.count == 3 && !Self.isRegular(parts[2])) { complete = false }
                continue
            }
            if let head = ["new file mode ", "create file mode ", "deleted file mode "].first(where: { l.hasPrefix($0) }) {
                if !Self.isRegular(l.dropFirst(head.count)) { complete = false }
                continue
            }
            if l.hasPrefix("diff --git ") {
                if git != nil || pendingOld != nil { complete = false }      // 上一個檔沒有 ---／+++：不知道它做了什麼
                git = String(l.dropFirst("diff --git ".count))
                inFile = false
                continue
            }
            if l.hasPrefix("--- ") {
                if pendingOld != nil { complete = false }
                pendingOld = head(l)
                continue
            }
            if l.hasPrefix("+++ ") {
                guard let o = pendingOld else { complete = false; continue }
                pendingOld = nil
                let n = head(l)
                let from = o == "/dev/null" ? nil : o, to = n == "/dev/null" ? nil : n
                guard isClear(o), isClear(n), let any = to ?? from else { complete = false; continue }
                if let g = git {
                    // 新增、刪除時，diff --git 那行有的寫兩次檔名、有的寫 /dev/null
                    let twin = any.dropFirst()
                    if ![o + " " + n, "a\(twin) \(n)", "\(o) b\(twin)"].contains(g) { complete = false }
                    git = nil
                }
                diffs.append((from, to, 0, 0))
                inFile = true
                continue
            }
            if inFile, pendingOld == nil, l.hasPrefix("@@ "), let c = Self.hunk(l) {
                (old, new) = c
                diffs[diffs.count - 1].oldLines &+= old; diffs[diffs.count - 1].newLines &+= new      // 行數是對方寫的，可能大到溢位；那種一定對不上內容，complete 會是 false
                continue
            }
            complete = false       // 改權限（old mode／new mode）／rename／copy／Binary／引號檔頭／其他沒看過的行
        }
        if old > 0 || new > 0 || pendingOld != nil || git != nil { complete = false }
    }

    /// 一般檔案。120000 是連結：連到外面，之後寫它就寫到外面；100755 是可執行檔，要問
    private static func isRegular(_ mode: Substring) -> Bool { mode == "100644" }

    private func head(_ l: String) -> String {
        let p = l.dropFirst(4)
        return String(p.firstIndex(of: "\t").map { p[..<$0] } ?? p)       // tab 後面是時間
    }

    /// 「@@ -1,3 +1,4 @@ …」→ (3, 4)；沒寫行數是 1
    private static func hunk(_ l: String) -> (Int, Int)? {
        guard let re = try? NSRegularExpression(pattern: #"^@@ -\d+(?:,(\d+))? \+\d+(?:,(\d+))? @@"#),
              let m = re.firstMatch(in: l, range: NSRange(l.startIndex..., in: l)) else { return nil }
        func n(_ i: Int) -> Int? { Range(m.range(at: i), in: l).map { Int(l[$0]) } ?? 1 }
        guard let a = n(1), let b = n(2) else { return nil }
        return (a, b)
    }
}
