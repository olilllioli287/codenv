import Foundation

/// 單一使用者訊息內的進度。比對原始呼叫，避免兩次不同修改縮短後看起來相同。
struct LocalToolLoop {
    private var writes = Set<Data>()
    private var observations = Set<Data>()
    private struct Opening: Hashable {
        let line: String
        let calls: [Data]
    }
    private var openings = Set<Opening>()

    mutating func repeatedOpening(_ text: String, tools: [(id: String, name: String, args: String)]) -> Bool {
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines).prefix { !$0.isNewline }
        let opening = line.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard opening.count >= 4, !tools.isEmpty else { return false }
        // 每次重送的呼叫 ID 可能不同，只比對整批工具的順序、名稱和參數。
        let calls = tools.compactMap { key($0.name, $0.args) }
        guard calls.count == tools.count else { return false }
        return !openings.insert(Opening(line: opening, calls: calls)).inserted
    }

    private func key(_ name: String, _ args: String) -> Data? {
        let raw = Data((args.isEmpty ? "{}" : args).utf8)
        let object = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any]
        let value: Any = object.map { $0 as Any } ?? args
        return try? JSONSerialization.data(withJSONObject: [name, value], options: .sortedKeys)
    }

    mutating func repeatedCall(_ name: String, args: String) -> Bool {
        guard let id = key(name, args) else { return false }
        if name == "Write" || name == "Edit" { return writes.contains(id) }
        return !observations.insert(id).inserted
    }

    mutating func succeeded(_ name: String, args: String) {
        switch name {
        case "Write", "Edit":
            if let id = key(name, args) { writes.insert(id) }
            openings.removeAll()
            observations.removeAll()
        case "Bash":
            let object = (try? JSONSerialization.jsonObject(with: Data(args.utf8))) as? [String: Any]
            let command = object?["command"] as? String ?? ""
            // 只把簡單查詢視為唯讀。複合指令、重新導向和未知程式都可能改變狀態。
            let simple = command.rangeOfCharacter(from: CharacterSet(charactersIn: "><|;&$`\\\n()")) == nil
            let executable = command.split(whereSeparator: { $0.isWhitespace }).first.map(String.init) ?? ""
            if simple && ["cat", "ls", "pwd", "head", "tail", "wc", "grep", "echo", "printf", "stat", "diff"].contains(executable) { return }
            openings.removeAll()
            observations.removeAll()
            // 同一指令緊接著重跑仍要擋下。
            if let id = key(name, args) { observations.insert(id) }
        default: break
        }
    }
}

enum LocalToolContext {
    typealias Message = [String: Any]

    private static func excerpt(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        return String(text.prefix(limit / 2)) + "…（省略）…" + String(text.suffix(limit / 2))
    }

    /// 只縮短送給模型的副本。工具名稱、呼叫 ID 與結果順序全部保留。
    private static func summarize(_ message: Message, limit: Int) -> Message {
        var copy = message
        if let calls = message["tool_calls"] as? [Message] {
            copy["tool_calls"] = calls.map { call -> Message in
                guard var function = call["function"] as? Message,
                      let raw = function["arguments"] as? String, raw.count > limit else { return call }
                var fields = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? Message ?? [:]
                for (key, value) in fields {
                    if let string = value as? String {
                        fields[key] = excerpt(string, limit: limit)
                    }
                }
                if function["name"] as? String == "Write", fields["content"] != nil {
                    fields["content"] = "（原文省略）"
                }
                guard let data = try? JSONSerialization.data(withJSONObject: fields) else { return call }
                function["arguments"] = String(decoding: data, as: UTF8.self)
                var short = call
                short["function"] = function
                return short
            }
        }
        if message["role"] as? String != "user", let text = message["content"] as? String {
            copy["content"] = excerpt(text, limit: limit)
        }
        return copy
    }

    private static func cost(_ message: Message) -> Int {
        var copy = message
        var imageTokens = 0
        if let parts = message["content"] as? [Message] {
            let text = parts.filter { $0["type"] as? String != "image_url" }
            imageTokens = (parts.count - text.count) * 1024
            copy["content"] = text
        }
        guard let data = try? JSONSerialization.data(withJSONObject: copy) else { return 1_000_000_000 }
        return LocalCompact.estimateTokens(String(decoding: data, as: UTF8.self)) + 4 + imageTokens
    }

    static func cost(_ history: [Message]) -> Int { history.map(cost).reduce(0, +) }

    /// 超過預算才縮短工具資料。仍放不下時從最舊的完整對話、工具批次開始移除。
    static func fit(_ history: [Message], budget: Int, notes: [Int: String], originalCost: Int? = nil) -> [Message]? {
        if (originalCost ?? cost(history)) <= budget { return history }
        guard let user = history.lastIndex(where: { $0["role"] as? String == "user" }) else { return nil }
        let latest = history.lastIndex { $0["role"] as? String == "assistant" } ?? user
        // 先縮舊資料及呼叫參數，再捨棄完整舊批次。最後才縮最新結果。
        for limit in [768, 128] {
            var short = history.enumerated().map { i, message -> Message in
                if i > max(user, latest), message["role"] as? String == "tool" {
                    return message
                }
                return summarize(message, limit: limit)
            }
            for (i, note) in notes where short.indices.contains(i) {
                if let text = short[i]["content"] as? String { short[i]["content"] = text + "（" + note + "）" }
            }
            let sizes = short.map(cost)
            var total = sizes.reduce(0, +)
            if total <= budget { return short }
            for i in 0..<user {
                total -= sizes[i]
                if total <= budget, short[i + 1]["role"] as? String == "user" {
                    return Array(short[(i + 1)...])
                }
            }
            if limit == 128 {
                // 只在 assistant 邊界切，至少保留最後一批及其全部結果。
                for i in (user + 1)..<short.count {
                    if total <= budget, short[i]["role"] as? String == "assistant" {
                        return [short[user]] + Array(short[i...])
                    }
                    total -= sizes[i]
                }
                guard latest > user else { return nil }
                // 只剩目前需求和最後一批。用二分搜尋盡量保留長結果，短結果不受影響。
                let results = history[(latest + 1)...]
                var low = 128
                var high = results.compactMap { ($0["content"] as? String)?.count }.max() ?? 0
                var best: [Message]?
                while low <= high {
                    let mid = low + (high - low) / 2
                    var candidate = [short[user], short[latest]]
                    for i in results.indices {
                        var result = summarize(history[i], limit: mid)
                        if let note = notes[i], let text = result["content"] as? String {
                            result["content"] = text + "（" + note + "）"
                        }
                        candidate.append(result)
                    }
                    if cost(candidate) <= budget {
                        best = candidate
                        low = mid + 1
                    } else {
                        high = mid - 1
                    }
                }
                return best
            }
        }
        return nil
    }
}
