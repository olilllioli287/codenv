import CryptoKit
import Foundation

// 手機看的對話內容一律從紀錄檔讀（單一來源）：往前翻頁用「早於某位置」，追新的用「某位置之後」。
// 位置是「紀錄檔代號:位元組」，斷線再久，接回來從上次的位置讀起就不漏、不重複。

enum RemoteTranscript {
    /// 一份紀錄檔。key 由路徑算出來：換檔順序不影響游標，也不把路徑給手機
    struct Source: Equatable {
        let key: String
        let url: URL
        init(_ url: URL) {
            self.url = url
            key = SHA256.hash(data: Data(url.path.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
        }
    }
    static func sources(_ urls: [URL]) -> [Source] {
        urls.filter { FileManager.default.fileExists(atPath: $0.path) }.map(Source.init)
    }

    /// 紀錄裡夾帶的圖片（base64）在哪：第幾個區塊、工具結果裡的第幾個
    struct Embedded: Equatable { let block: Int; let inner: Int? }
    struct Item {
        var message: [String: Any]
        let url: URL
        let offset: UInt64
    }
    struct Page {
        var items: [Item] = []
        var nextCursor: String?
        var hasMore = false
        /// 目前這份紀錄讀到的結尾：下次用它追新的
        var tail = "-:0"
        /// 游標接不回去（換了引擎、紀錄檔重寫）：手機要整個重新載入
        var reset = false
        var messages: [[String: Any]] { items.map(\.message) }
    }
    private static let maxLine = 16 * 1_048_576

    private static func parse(_ cursor: String) -> (key: String, offset: UInt64)? {
        let parts = cursor.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty, parts[1].utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }),
              let offset = UInt64(parts[1]) else { return nil }
        return (String(parts[0]), offset)
    }

    private static func item(_ raw: Data, _ source: Source, _ start: UInt64) -> Item? {
        convert(line: raw, fallbackID: "\(source.key):\(start)").map { Item(message: $0, url: source.url, offset: start) }
    }

    /// 最新的一頁（cursor nil）或更早的一頁
    static func page(sources: [Source], before cursor: String?, limit: Int) -> Page {
        var first = 0
        var offset: UInt64?
        if let cursor {
            guard let c = parse(cursor), let index = sources.firstIndex(where: { $0.key == c.key }) else { return Page() }
            first = index
            offset = c.offset
        }
        let count = min(200, max(1, limit))
        var items: [Item] = []
        var ids = Set<String>()
        var out = Page()
        if cursor == nil, let s = sources.first { out.tail = "\(s.key):\(lineEnd(s.url))" }
        for index in sources.indices where index >= first {
            let source = sources[index]
            guard let handle = try? FileHandle(forReadingFrom: source.url) else {
                if index == first && offset != nil { return Page() }
                continue
            }
            defer { try? handle.close() }
            do {
                let size = try handle.seekToEnd()
                var position = index == first ? (offset ?? size) : size
                guard position <= size else { return Page() }
                if index == first, offset != nil, position > 0 {
                    try handle.seek(toOffset: position - 1)
                    guard try handle.read(upToCount: 1) == Data([10]) else { return Page() }
                }
                // 第一段可能仍在寫入；游標前則正好是換行。
                var discard = true
                var reversed = Data()
                var oversized = false
                func accept(start: UInt64) -> Bool {
                    guard !discard, !oversized, !reversed.isEmpty, let item = item(Data(reversed.reversed()), source, start) else { return false }
                    if items.count == count { return true }
                    // 同一則會寫兩次（工作中吸收的排隊訊息，之後又有正式的一行）：同頁只留一則
                    if ids.insert(item.message["id"] as? String ?? "").inserted { items.append(item) }
                    out.nextCursor = "\(source.key):\(start)"
                    return false
                }
                func finished() -> Page {
                    out.items = items.reversed()
                    out.hasMore = true
                    return out
                }
                while position > 0 {
                    let length = Int(min(position, 1_048_576))
                    let base = position - UInt64(length)
                    try handle.seek(toOffset: base)
                    guard let chunk = try handle.read(upToCount: length), chunk.count == length else { break }
                    for byteIndex in stride(from: chunk.count - 1, through: 0, by: -1) {
                        let byte = chunk[byteIndex]
                        if byte == 10 {
                            if accept(start: base + UInt64(byteIndex) + 1) { return finished() }
                            discard = false
                            oversized = false
                            reversed.removeAll(keepingCapacity: true)
                        } else if !discard && !oversized {
                            if reversed.count == maxLine {
                                oversized = true
                                reversed.removeAll(keepingCapacity: true)
                            } else { reversed.append(byte) }
                        }
                    }
                    position = base
                }
                if accept(start: 0) { return finished() }
            } catch {
                if index == first && offset != nil { return Page() }
            }
        }
        out.items = items.reversed()
        return out
    }

    /// 最後一個換行之後的位置（還在寫的那一行不算）
    private static func lineEnd(_ url: URL) -> UInt64 {
        guard let h = try? FileHandle(forReadingFrom: url), var position = try? h.seekToEnd() else { return 0 }
        defer { try? h.close() }
        while position > 0 {
            let length = min(position, 65_536)
            guard (try? h.seek(toOffset: position - length)) != nil, let chunk = try? h.read(upToCount: Int(length)), !chunk.isEmpty else { return 0 }
            if let i = chunk.lastIndex(of: 10) { return position - length + UInt64(i - chunk.startIndex) + 1 }
            position -= length
        }
        return 0
    }

    /// tail 之後新增的訊息，舊到新。hasMore＝這次沒讀完，拿回傳的 tail 再要一次
    static func after(sources: [Source], tail: String, limit: Int, maxBytes: Int = 32 * 1_048_576) -> Page {
        var out = Page()
        guard let source = sources.first else { out.reset = tail != "-:0"; return out }
        guard let c = parse(tail), c.key == source.key, let h = try? FileHandle(forReadingFrom: source.url) else { out.reset = true; return out }
        defer { try? h.close() }
        guard let size = try? h.seekToEnd(), c.offset <= size else { out.reset = true; return out }
        if c.offset > 0 {
            guard (try? h.seek(toOffset: c.offset - 1)) != nil, (try? h.read(upToCount: 1)) == Data([10]) else { out.reset = true; return out }
        }
        guard (try? h.seek(toOffset: c.offset)) != nil else { out.reset = true; return out }
        let count = min(200, max(1, limit))
        var ids = Set<String>()
        var lineStart = c.offset, read = 0
        var line = Data(), oversized = false
        while true {
            // 位元組上限只在行與行之間停：不然超過上限的一行永遠過不去
            if read >= maxBytes, line.isEmpty, !oversized, lineStart > c.offset { out.hasMore = lineStart < size; break }
            guard let chunk = try? h.read(upToCount: 1_048_576), !chunk.isEmpty else { break }
            read += chunk.count
            var rest = chunk[...]
            var full = false
            while let nl = rest.firstIndex(of: 10) {
                if !oversized { line.append(contentsOf: rest[..<nl]) }
                let consumed = UInt64(nl - rest.startIndex) + 1
                if !oversized, line.count <= maxLine, let item = item(line, source, lineStart), ids.insert(item.message["id"] as? String ?? "").inserted {
                    if out.items.count == count { full = true; break }
                    out.items.append(item)
                }
                lineStart = chunkOffset(h, rest) + consumed
                rest = rest[(nl + 1)...]
                line = Data()
                oversized = false
            }
            if full { out.hasMore = true; break }
            if !oversized { line.append(contentsOf: rest) }
            if line.count > maxLine { line = Data(); oversized = true }
        }
        out.tail = "\(source.key):\(lineStart)"
        return out
    }
    /// rest 在檔案裡的起點（讀完這塊後的位置往回算）
    private static func chunkOffset(_ h: FileHandle, _ rest: Data.SubSequence) -> UInt64 {
        ((try? h.offset()) ?? 0) - UInt64(rest.count)
    }

    /// 取出紀錄裡夾帶的圖片
    static func embeddedImage(url: URL, offset: UInt64, at place: Embedded) -> Data? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        guard (try? h.seek(toOffset: offset)) != nil else { return nil }
        var line = Data()
        while line.count <= maxLine, let chunk = try? h.read(upToCount: 1_048_576), !chunk.isEmpty {
            if let nl = chunk.firstIndex(of: 10) { line.append(chunk[..<nl]); break }
            line.append(chunk)
        }
        guard let record = record(line), let content = (record["message"] as? [String: Any])?["content"] as? [[String: Any]],
              content.indices.contains(place.block) else { return nil }
        var block = content[place.block]
        if let inner = place.inner {
            guard let nested = block["content"] as? [[String: Any]], nested.indices.contains(inner) else { return nil }
            block = nested[inner]
        }
        guard block["type"] as? String == "image", let source = block["source"] as? [String: Any], source["type"] as? String == "base64",
              let text = source["data"] as? String else { return nil }
        return Data(base64Encoded: text)
    }

    private static func clipped(_ text: String, _ maximum: Int) -> String {
        let prefix = String(text.prefix(maximum))
        return text.count > maximum ? prefix + L("…（太長，後面省略）") : prefix
    }

    /// 使用者訊息裡系統插入的東西拿掉（規則跟 chat.js 的 userText 一樣）。回傳 nil＝整則不顯示
    private static func userText(_ raw: String) -> (text: String, notices: [String])? {
        var text = raw
        var notices: [String] = []
        if text.range(of: #"^\s*<(local-command-caveat|system-reminder|bash-stdout|bash-stderr|local-command-stdout)>"#, options: .regularExpression) != nil { return nil }
        if text.range(of: #"^\s*\[Request interrupted by user[^\]]*\]\s*$"#, options: .regularExpression) != nil { return ("", [L("已停止")]) }
        // 背景工作通知、看板提示、派工：獨立成淡色提示
        while let r = text.range(of: #"^\s*<task-notification>[\s\S]*?</task-notification>\s*"#, options: .regularExpression) {
            if let s = tag("summary", in: String(text[r])) { notices.append(s) }
            text.removeSubrange(r)
        }
        for name in ["notice", "auto-notice"] {
            let id = "[0-9a-f-]{36}", source = name == "notice" ? "" : ":[A-Za-z0-9+/=]*"
            let pattern = "⟦codenv-\(name):(\(id))\(source):begin⟧\\n([\\s\\S]*?)\\n⟦codenv-\(name):\\1:end⟧\\n{0,2}"
            while let r = text.range(of: pattern, options: .regularExpression) {
                let body = text[r].split(separator: "\n", omittingEmptySubsequences: false).dropFirst()
                notices.append((body.prefix { !$0.hasPrefix("⟦codenv-") }).joined(separator: "\n"))
                text.removeSubrange(r)
            }
        }
        if let name = tag("command-name", in: text) {
            // codenv 改名時幫 Claude 送的 /rename 不顯示；其他斜線指令顯示成一行
            let bare = name.hasPrefix("/") ? String(name.dropFirst()) : name
            if bare == "rename" { return notices.isEmpty ? nil : ("", notices) }
            return ("/\(bare) \(tag("command-args", in: text) ?? "")".trimmingCharacters(in: .whitespacesAndNewlines), notices)
        }
        text = text.replacingOccurrences(of: #"<system-reminder>[\s\S]*?</system-reminder>"#, with: "", options: .regularExpression)
        // codenv 自己附在訊息後面的（換模型交接、程式碼區位置、聊天室名稱）：從最前面的標記一路截到結尾，手機泡泡看不到
        let cut = ["〔codenv 換模型〕", "〔codenv 程式碼區〕", "〔codenv 聊天室名稱〕", "〔codenv 引用〕"].compactMap { text.range(of: $0)?.lowerBound }.min()
        if let cut { text = String(text[..<cut]).trimmingCharacters(in: .whitespacesAndNewlines) }
        let pattern = #"^(?:\s*<bash-input>[\s\S]*?</bash-input>\s*(?:<bash-stdout>[\s\S]*?</bash-stdout>)?\s*(?:<bash-stderr>[\s\S]*?</bash-stderr>)?[ \t]*(?:（這個指令[^\n]*）)?)+"#
        return (text.replacingOccurrences(of: pattern, with: "", options: .regularExpression), notices)
    }
    private static func tag(_ name: String, in text: String) -> String? {
        guard let a = text.range(of: "<\(name)>"), let b = text.range(of: "</\(name)>", range: a.upperBound..<text.endIndex) else { return nil }
        let s = text[a.upperBound..<b.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? nil : s
    }

    /// 一行紀錄；工作中吸收的排隊訊息（queued_command）照桌面的規則轉成使用者訊息
    private static func record(_ line: Data) -> [String: Any]? {
        guard let o = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { return nil }
        return o["type"] as? String == "attachment" ? ChatPane.normalizeQueuedCommandAttachment(o)?.record : o
    }

    static func convert(line: Data) -> [String: Any]? {
        convert(line: line, fallbackID: nil)
    }

    private static func convert(line: Data, fallbackID: String?) -> [String: Any]? {
        guard let record = record(line) else { return nil }
        if record["type"] as? String == "result" { return outcome(record, line, fallbackID) }
        guard let role = record["type"] as? String, ["user", "assistant"].contains(role),
              !["isSidechain", "isMeta", "isCompactSummary", "isVisibleInTranscriptOnly"].contains(where: { record[$0] as? Bool == true }),
              record["parent_tool_use_id"] is String == false,
              let message = record["message"] as? [String: Any] else { return nil }
        let content: [[String: Any]]
        if let text = message["content"] as? String { content = [["type": "text", "text": text]] }
        else { content = message["content"] as? [[String: Any]] ?? [] }
        var blocks: [[String: Any]] = []
        for (index, block) in content.enumerated() {
            switch block["type"] as? String {
            case "text":
                var text = block["text"] as? String ?? ""
                if role == "user" {
                    guard let clean = userText(text) else { continue }
                    blocks += clean.notices.map { ["type": "notice", "text": clipped($0, 4_000)] }
                    text = clean.text
                }
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    blocks.append(["type": "text", "text": clipped(text, 60_000)])
                }
            case "thinking":
                let text = block["thinking"] as? String ?? ""
                if !text.isEmpty { blocks.append(["type": "thinking", "text": clipped(text, 20_000)]) }
            case "tool_use":
                let name = block["name"] as? String ?? ""
                let input = block["input"] as? [String: Any] ?? [:]
                let summary: String
                if name == "Bash" { summary = input["command"] as? String ?? "" }
                else if ["Read", "Write", "Edit"].contains(name) { summary = input["file_path"] as? String ?? "" }
                else if let data = try? JSONSerialization.data(withJSONObject: input, options: [.sortedKeys]),
                        let json = String(data: data, encoding: .utf8) { summary = json }
                else { summary = "" }
                blocks.append(["type": "tool_use", "name": name,
                               "summary": String(summary.replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " ").prefix(name == "Read" || name == "Write" || name == "Edit" ? Int.max : 200)),
                               "id": block["id"] as? String ?? ""])
            case "tool_result":
                let text = block["content"] as? String ?? (block["content"] as? [[String: Any]] ?? [])
                    .filter { $0["type"] as? String == "text" }.compactMap { $0["text"] as? String }.joined(separator: "\n")
                blocks.append(["type": "tool_result", "id": block["tool_use_id"] as? String ?? "",
                               "text": String(text.prefix(2_000)), "isError": block["is_error"] as? Bool ?? false])
                for (inner, nested) in (block["content"] as? [[String: Any]] ?? []).enumerated() where nested["type"] as? String == "image" {
                    blocks.append(["type": "image", "at": [index, inner]])
                }
            case "image": blocks.append(["type": "image", "at": [index]])
            default: break
            }
        }
        guard !blocks.isEmpty else { return nil }
        return item(record, line, fallbackID, role: role, blocks: blocks)
    }

    /// Codex、agy 這些把「停止」和「這一輪失敗」記成 result：不顯示的話，手機上看起來就像送出後沒有下文
    private static func outcome(_ record: [String: Any], _ line: Data, _ fallbackID: String?) -> [String: Any]? {
        let text = record["stopped"] as? Bool == true ? L("已停止") : record["is_error"] as? Bool == true ? record["result"] as? String ?? "" : ""
        return text.isEmpty ? nil : item(record, line, fallbackID, role: "assistant", blocks: [["type": "notice", "text": clipped(text, 4_000)]])
    }

    private static func item(_ record: [String: Any], _ line: Data, _ fallbackID: String?, role: String, blocks: [[String: Any]]) -> [String: Any] {
        // 單行轉換沒有檔案位置，使用穩定雜湊；分頁時補上位置。
        let hash = line.reduce(UInt64(14695981039346656037)) { ($0 ^ UInt64($1)) &* 1099511628211 }
        return ["id": (record["uuid"] as? String)?.lowercased() ?? fallbackID ?? "line:\(hash)", "role": role,
                "ts": record["timestamp"] as? String ?? NSNull() as Any, "blocks": blocks]
    }
}
