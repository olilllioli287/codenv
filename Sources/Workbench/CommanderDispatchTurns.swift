import Foundation

/// 每一件派工自己那一輪的回答：從引擎讀進那一則開始，直接收引擎送出來的文字，到那一輪的 result 為止。
/// 不去翻對話紀錄檔：紀錄檔會晚一點才寫，前一題的回答在這一題開始後才落盤的話，看起來就像這一題的。
/// 只在主執行緒用。
final class DispatchTurnReplies {
    static let shared = DispatchTurnReplies()
    private var texts: [String: (conversationID: UUID, parts: [String])] = [:]
    /// 讀進來的先後
    private var order: [String] = []
    /// 每個聊天室最近讀進的那一則：同一輪又讀進下一則之後，接著寫的是回答下一則的
    private var latest: [UUID: String] = [:]

    /// 引擎讀進了這一則（重複叫沒關係，以第一次為準）
    func start(messageID: String, conversationID: UUID) {
        guard !messageID.isEmpty, texts[messageID.lowercased()] == nil else { return }
        texts[messageID.lowercased()] = (conversationID, [])
        order.append(messageID.lowercased())
        latest[conversationID] = messageID.lowercased()
    }

    /// 引擎送出的事件；子代理的不算
    func observe(conversationID: UUID, event: [String: Any]) {
        guard event["type"] as? String == "assistant", event["parent_tool_use_id"] == nil || event["parent_tool_use_id"] is NSNull,
              let content = (event["message"] as? [String: Any])?["content"] else { return }
        let blocks = content as? [[String: Any]] ?? []
        let text = ((content as? String) ?? blocks.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }.joined(separator: "\n"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if let id = latest[conversationID] { texts[id]?.parts.append(text) }
    }

    /// 這一則到目前為止寫出來的內容（還沒輪到、還沒寫都是 nil）
    func text(_ messageID: String) -> String? {
        guard let parts = texts[messageID.lowercased()]?.parts, !parts.isEmpty else { return nil }
        return parts.joined(separator: "\n")
    }

    /// 那個聊天室的一輪結束了，用完就清掉
    func clear(conversationID: UUID) {
        texts = texts.filter { $0.value.conversationID != conversationID }
        order.removeAll { texts[$0] == nil }
        latest[conversationID] = nil
    }

    /// 同一輪後面又讀進了別則：這一輪 result 的結論是最後那則的，不是它的
    func isSuperseded(_ messageID: String) -> Bool {
        guard let turn = texts[messageID.lowercased()] else { return false }
        return latest[turn.conversationID] != messageID.lowercased()
    }

    /// 後面又讀進別則、自己一個字都沒有：同一輪接在後面的那則回答，可能是兩件一起答的，也可能漏了這件，從這裡分不出來。
    /// 後面也都沒有就是 nil
    func laterReply(_ messageID: String, event: [String: Any]) -> String? {
        let id = messageID.lowercased()
        guard let at = order.firstIndex(of: id), let turn = texts[id], turn.parts.isEmpty, isSuperseded(id) else { return nil }
        let later = order[(at + 1)...].filter { texts[$0]?.conversationID == turn.conversationID }
        guard let next = later.first(where: { text($0) != nil }), next != latest[turn.conversationID] else {
            // 最後那則：result 有帶結論就用它，跟那一則自己的通知一樣
            return TerminalTurnTracker.resultMessage(event) ?? later.last.flatMap(text)
        }
        return text(next)
    }
    static let sharedNote = "跟後一則一起回答，請確認有沒有答到這件"

    /// 這一輪正常結束，後面又讀進別則，而這一件自己沒有回答、它之後也沒有：不能當成做完了。更早的別件有沒有回答不算數。
    /// 單獨一件或同輪最後一件沒寫字不在這裡管：照常完成，摘要寫沒有取得摘要。
    /// 之後有回答就不算，寧可照常結束並附上那則回答讓派工的人確認，也不要讓他以為沒做而重派一次
    func isUnanswered(_ messageID: String, event: [String: Any]) -> Bool {
        event["is_error"] as? Bool != true && !TerminalTurnTracker.isStopped(event) && TerminalTurnTracker.resultMessage(event) == nil
            && isSuperseded(messageID) && text(messageID) == nil && laterReply(messageID, event: event) == nil
    }
    static let unansweredLabel = "已結束、沒有回答"

    /// 一輪結束時要寄的通知：每件各一則、各用自己的回答（同一輪讀進好幾件時，不能只通知最後一件）
    func notices(_ records: [CommanderDispatch], worker: String, event: [String: Any]) -> [(record: CommanderDispatch, text: String, summary: String)] {
        records.sorted { $0.sequence < $1.sequence }.map { record in
            if isUnanswered(record.messageID, event: event) {
                return (record, "〔施工沒有回答・派工 #\(record.sequence)〕「\(worker)」這一輪結束了，但沒有看到對這件的回答，不確定有沒有做：先用 codenv-todo last \"\(worker)\" 確認，再決定要不要重新派工。", Self.unansweredLabel)
            }
            let mine = text(record.messageID)
            let ended = event["is_error"] as? Bool != true && !TerminalTurnTracker.isStopped(event)
            let shared = ended ? laterReply(record.messageID, event: event) : nil
            let raw = isSuperseded(record.messageID) ? mine ?? shared ?? Self.noSummary : Self.summary(event: event, reply: mine)
            let cleaned = KeyScan.redact(raw, strongOnly: false).components(separatedBy: .newlines).joined(separator: " ")
            let short = (shared == nil ? "" : "（\(Self.sharedNote)）") + (cleaned.count > 200 ? String(cleaned.prefix(200)) + "…" : cleaned)
            return (record, TerminalTurnTracker.isStopped(event)
                ? "〔施工停止通知・派工 #\(record.sequence)〕「\(worker)」\(event["process_ended"] as? Bool == true ? "的程序結束了" : "被按了停止")，這件沒有做完，已結案。要繼續請重新派工。"
                : "〔施工完成通知・派工 #\(record.sequence)〕「\(worker)」\(TerminalTurnTracker.completionLabel(event))。摘要：\(short)", short)
        }
    }

    static let noSummary = "沒有取得摘要"
    /// 完成通知的摘要：先用 result 自己帶的內容，再用這一輪收到的回答；都沒有就說沒有，不拿別題的充數
    static func summary(event: [String: Any], reply: String?) -> String {
        if let message = TerminalTurnTracker.resultMessage(event) { return message }
        if event["is_error"] as? Bool == true { return event["subtype"] as? String ?? "本輪已結束" }
        return reply ?? noSummary
    }
}

/// `send --wait` 等「自己那一則」的回答：認訊息編號，從引擎讀進那一則開始，到那一輪的 result 為止。
/// 不看聊天室閒不閒：後面還有排隊的訊息時，兩輪中間的閒置只有一瞬間，會錯過而拿到下一則的回答。
/// 都在主執行緒用。
final class DispatchTurnWaiters {
    static let shared = DispatchTurnWaiters()

    enum Outcome: Equatable {
        case reply(String?)
        case stopped
        /// 這一輪正常結束，後面又讀進別則，但這一則和它之後都沒有回答
        case unanswered
        /// partial：這一輪已經寫出來的（沒有就 nil；不會拿前面別則的）
        case failed(String?, partial: String?)
    }

    private struct Waiter {
        let conversationID: UUID
        var started = false
        let clientAlive: () -> Bool
        let resolve: (Outcome) -> Void
    }
    private var waiters: [String: Waiter] = [:]
    let replies: DispatchTurnReplies
    init(replies: DispatchTurnReplies = .shared) { self.replies = replies }

    func add(messageID: String, conversationID: UUID, clientAlive: @escaping () -> Bool = { true }, resolve: @escaping (Outcome) -> Void) {
        waiters[messageID.lowercased()] = Waiter(conversationID: conversationID, clientAlive: clientAlive, resolve: resolve)
    }
    func remove(messageID: String) { waiters[messageID.lowercased()] = nil }
    func hasStarted(_ messageID: String) -> Bool { waiters[messageID.lowercased()]?.started == true }

    /// 引擎讀進了這一則
    func start(messageID: String) {
        guard let w = waiters[messageID.lowercased()], !w.started else { return }
        waiters[messageID.lowercased()]?.started = true
        replies.start(messageID: messageID, conversationID: w.conversationID)
    }

    /// 已經開始、但呼叫端已經不在的那些（要改成另外通知派工者）
    func abandoned(in conversationID: UUID) -> [String] {
        waiters.filter { $0.value.conversationID == conversationID && $0.value.started && !$0.value.clientAlive() }.map(\.key)
    }

    /// 一輪結束：這一輪讀進的那幾則都有結果了；還在排隊的不動
    func finish(conversationID: UUID, event: [String: Any]) {
        let done = waiters.filter { $0.value.conversationID == conversationID && $0.value.started }
        guard !done.isEmpty else { return }
        done.keys.forEach { waiters[$0] = nil }
        if TerminalTurnTracker.isStopped(event) { done.values.forEach { $0.resolve(.stopped) }; return }
        let inEvent = TerminalTurnTracker.resultMessage(event)
        let failed = event["is_error"] as? Bool == true
        for (id, w) in done {
            // result 帶的只有最後一段（有的引擎不帶），收到的比較完整
            let mine = replies.text(id)
            if replies.isUnanswered(id, event: event) { w.resolve(.unanswered); continue }
            if failed { w.resolve(.failed(inEvent, partial: mine)); continue }
            if mine == nil, let shared = replies.laterReply(id, event: event) {
                w.resolve(.reply("（\(DispatchTurnReplies.sharedNote)）\n\(shared)")); continue
            }
            w.resolve(.reply(mine ?? inEvent))
        }
    }
}

/// 剛剛是誰叫某個聊天室停下來的（codenv-todo stop、send --interrupt）：自己停的不用再通知自己「被停止了」。
final class DispatchStopRequests {
    static let shared = DispatchStopRequests()
    private var requests: [UUID: (by: UUID, at: TimeInterval)] = [:]

    func clear(target: UUID) { requests[target] = nil }
    func note(target: UUID, by: UUID, uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) { requests[target] = (by, uptime) }
    /// 這一輪結束了（不管怎麼結束）：取出是誰停的（60 秒內才算；用過就清掉，不留給下一件派工）
    func take(target: UUID, uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) -> UUID? {
        guard let r = requests.removeValue(forKey: target), uptime - r.at < 60 else { return nil }
        return r.by
    }
}

extension Store {
    /// 一輪結束時先做：等的人已經斷線的改成一般派工，後面才會照一般派工通知一次（完成、停止、失敗都是）。
    /// 每一種收尾都會走 applyCommanderDispatchEvent，在那裡叫一次就全部涵蓋；CommanderStuck 比它早判斷
    /// 「這件有沒有人負責通知」，所以也要先叫（重複叫沒有作用）
    func releaseAbandonedWaits(in conversationID: UUID, waiters: DispatchTurnWaiters = .shared) {
        for id in waiters.abandoned(in: conversationID) { releaseDispatchWait(conversationID: conversationID, messageID: id) }
    }

    /// `send --wait` 沒等到結果就要回覆了（逾時、在等權限、呼叫端斷線）：改成一般派工，做完照樣寄完成通知。
    /// 已經結束的不動。回傳有沒有這一筆還沒結束的派工（＝之後會不會另外通知）
    @discardableResult
    func releaseDispatchWait(conversationID: UUID, messageID: String) -> Bool {
        let id = messageID.lowercased()
        guard let ci = conversations.firstIndex(where: { $0.id == conversationID }),
              let ri = conversations[ci].commanderDispatches?.firstIndex(where: { $0.messageID.lowercased() == id && !$0.isTerminal }) else { return false }
        if conversations[ci].commanderDispatches?[ri].waitMode == true {
            conversations[ci].commanderDispatches?[ri].waitMode = false
            _ = saveNow()
        }
        return true
    }
}
