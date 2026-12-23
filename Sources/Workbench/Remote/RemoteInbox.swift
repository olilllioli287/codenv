import CryptoKit
import Foundation

/// 協作看板「待你處理」給手機看的樣子。動作一律呼叫 CollabBoardModel 原本的方法，這裡只多一道：
/// 手機看到的內容跟現在的不一樣（rev 對不上）就不收，免得同意了沒看過的東西
enum RemoteInbox {
    static func items(_ board: CollabBoardModel) -> [[String: Any]] {
        board.inbox.map { item in
            let steps = board.goals.first { $0.id == item.goal }?.steps ?? []
            var d: [String: Any] = ["id": item.id, "rev": rev(item, steps), "title": item.title, "goal": item.goalTitle]
            if let v = item.done, !v.isEmpty { d["done"] = v }
            if let v = item.note, !v.isEmpty { d["note"] = v }
            if let v = item.by { d["by"] = v }
            if let v = item.at { d["at"] = v.timeIntervalSince1970 }
            switch item.kind {
            case .proposal:
                d["type"] = "proposal"
                d["kind"] = L("提議"); d["actions"] = ["approve", "reject"]
                // 同意之後這些步驟就會開始派出去：要讓人看得到全部
                d["steps"] = steps.map { [$0.owner.map { "@" + $0 } ?? "", $0.text].filter { !$0.isEmpty }.joined(separator: " ") }
            case .decision: d["type"] = "decision"; d["kind"] = L("決定"); d["actions"] = ["approve", "reject", "reply"]
            case .verify: d["type"] = "verify"; d["kind"] = L("驗收"); d["actions"] = ["approve", "reject"]
            case .reviewEscalation: d["type"] = "escalation"; d["kind"] = L("需要使用者"); d["actions"] = [String](); d["blocked"] = L("審查退回太多次，步驟停住了。要看完整看板才能決定怎麼處理，請在電腦上看。")
            }
            return d
        }
    }

    static func rev(_ item: CollabBoardModel.InboxItem, _ steps: [CollabStep]) -> String {
        let parts = [item.title, item.goalTitle, item.done ?? "", item.note ?? ""] + steps.flatMap { [$0.id, $0.text, $0.owner ?? "", $0.mode ?? ""] }
        let data = (try? JSONSerialization.data(withJSONObject: parts)) ?? Data(UUID().uuidString.utf8)      // 比不了就當成改過，不讓舊的回答通過
        return SHA256.hash(data: data).prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    /// 看板是背景寫檔，寫進去之前同一件事還在清單上：正在處理的記著，別台裝置同時按不能做第二次。只在主執行緒用
    private static var busy = Set<String>()

    static func answer(_ a: RemoteInboxAnswer, _ board: CollabBoardModel, _ done: @escaping (String?) -> Void) {
        let key = a.id + "|" + a.rev
        guard busy.insert(key).inserted else { return done(L("這件事正在處理，等一下再看一次。")) }
        if let refused = act(a, board) { busy.remove(key); return done(refused) }
        confirm(a.id, board, tries: 25) { why in
            // 沒等到寫完：可能還在寫，先不放行重來
            DispatchQueue.main.asyncAfter(deadline: .now() + (why == nil ? 0 : 60)) { busy.remove(key) }
            done(why)
        }
    }

    /// 真的動手。回 nil＝做了；字串＝沒做的原因
    private static func act(_ a: RemoteInboxAnswer, _ board: CollabBoardModel) -> String? {
        guard let item = board.inbox.first(where: { $0.id == a.id }) else { return L("這件事已經處理過了。") }
        guard rev(item, board.goals.first { $0.id == item.goal }?.steps ?? []) == a.rev else { return L("內容剛剛改過，請重新看一次再決定。") }
        board.notice = nil
        let text = a.text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch (item.kind, a.action) {
        case (.proposal, .approve): board.setGoalStatus(item.goal, "active")
        case (.proposal, .reject): board.deleteGoal(item.goal)
        case (.decision, .approve), (.decision, .reject), (.decision, .reply):
            guard a.action != .reply || !text.isEmpty else { return L("沒有內容。") }
            let verdict = a.action == .approve ? "同意" : a.action == .reject ? "不同意" : ""
            guard board.inboxReply(item, text: [verdict, text].filter { !$0.isEmpty }.joined(separator: "。")) else { return board.notice ?? L("沒有送出去。") }
        case (.verify, .approve): board.inboxVerified(item)
        case (.verify, .reject): guard board.inboxRejected(item, why: text) else { return board.notice ?? L("沒有送出去。") }
        default: return L("這件事要在電腦上處理。")
        }
        return nil
    }

    /// 看板是背景寫檔：等到真的從清單消失才回成功，寫不進去不能讓手機以為處理好了
    private static func confirm(_ id: String, _ board: CollabBoardModel, tries: Int, _ done: @escaping (String?) -> Void) {
        if !board.inbox.contains(where: { $0.id == id }) { return done(nil) }
        guard tries > 0 else { return done(board.notice ?? L("看板還沒有更新，請在電腦上確認有沒有寫進去。")) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { confirm(id, board, tries: tries - 1, done) }
    }
}
