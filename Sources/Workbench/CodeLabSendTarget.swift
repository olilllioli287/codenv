import Foundation

extension Store {
    /// `codenv-todo send` 目標解析的程式學習區（codelab）備援：
    /// 目標不在呼叫者自己總指揮的 team 裡時，可以送進「程式碼學習專區」那一組的聊天室。
    /// 只開放純 send（含 --wait）；--steer／--interrupt／stop／model／rename／archive／topic 都不走這裡。
    enum CodeLabSendResolution: Equatable {
        case found(conversationID: UUID, commanderName: String)
        /// 有多個程式學習區聊天室符合；要求改用 id
        case ambiguous(message: String)
        /// 是 Claude 聊天室（走 SendMessage），不能用 send
        case claudeChat(title: String)
        case notFound
    }

    func codeLabSendTarget(caller: String?, target: String) -> CodeLabSendResolution {
        // 呼叫者必須是某個總指揮底下的聊天室（含總指揮、區長、施工聊天室）
        guard let me = conversation(callerPrefix: caller), let commander = commander(of: me.id) else { return .notFound }
        let key = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, key != "self" else { return .notFound }
        let lowered = key.lowercased()
        // 自己 team 裡只要有任何聊天室配到這個名字／id（含封存、Claude、同名、或沒權限寄給它），就不走備援：
        // 否則原本該拒絕的訊息會被默默改送給程式學習區裡同名的另一個聊天室。
        let teamHasMatch = conversations(inCommander: commander).contains {
            Store.isChat($0) && ($0.title == key || (lowered.count >= 4 && $0.id.uuidString.lowercased().hasPrefix(lowered)))
        }
        if teamHasMatch { return .notFound }
        // 只收「沒有總指揮歸屬」的程式學習區聊天室：別的總指揮底下的子群組就算改名叫「程式碼學習專區」，也不能從這裡被送到。
        let pool = conversations.filter { Store.isChat($0) && $0.id != me.id && wantsCodeLab($0) && self.commander(of: $0.id) == nil && !isArchived($0) }
        let byID = lowered.count >= 4 ? pool.filter { $0.id.uuidString.lowercased().hasPrefix(lowered) } : []
        let hits = byID.count == 1 ? byID : pool.filter { $0.title == key }
        guard hits.count == 1, let c = hits.first else {
            if hits.count > 1 {
                let ids = hits.map { String($0.id.uuidString.prefix(8)).lowercased() }.joined(separator: "、")
                return .ambiguous(message: "程式學習區有多個聊天室符合「\(key)」，請用 id（\(ids)）")
            }
            return .notFound
        }
        if c.model == nil || !c.model!.contains(":") { return .claudeChat(title: c.title) }
        return .found(conversationID: c.id, commanderName: commander.name)
    }
}
