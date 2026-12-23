import Foundation

// 交接時新聊天室要從舊的帶什麼。App 的交接（右鍵、每日交接：MainWindow.startHandoff）和
// codenv-todo handoff（Store.commanderHandoffCreate）都走這裡，不要在各自的地方再逐欄抄。
// Conversation 新增欄位時，HandoffFieldsTests 會失敗，提醒決定要不要帶。
extension Store {
    /// 帶過去的：在哪裡跑（帳號、worktree、沙盒、權限）、歸在哪（分組）、負責什麼（說明、MCP）、名字誰能改。
    ///
    /// 由呼叫端決定的：名稱、模型與強度（指令列交接會換模型，舊的強度不一定適用）、側欄順序、掛件框、上次交接時間。
    /// 刻意不帶的：
    /// - claudeSession、claudeHistoryExpected、claudeAwaitingResume：新聊天室是新的一段對話
    /// - maxTrip、automaticMoves：綁在舊對話編號上的暫時換帳號行程
    /// - commanderDispatches、commanderDispatchSequence：舊聊天室自己的派工帳本，搬過去會重複回報
    /// - 封存、草稿、中斷標記、模型下架提示、建立與打開時間：舊聊天室當下的狀態
    /// - terminal、browser、gadgetOf、lastURLs：這幾種格子不能交接
    func inheritHandoffFields(from old: Conversation, to id: UUID) {
        guard let i = conversations.firstIndex(where: { $0.id == id }) else { return }
        conversations[i].claudeAccountID = old.claudeAccountID
        conversations[i].claudeFallbackID = old.claudeFallbackID
        conversations[i].fallbackWeekly = old.fallbackWeekly
        conversations[i].fallbackFive = old.fallbackFive
        conversations[i].fallbackDaily = old.fallbackDaily
        conversations[i].worktreePath = old.worktreePath
        conversations[i].worktreeBranch = old.worktreeBranch
        conversations[i].sandbox = old.sandbox
        conversations[i].permissionMode = old.permissionMode
        conversations[i].groupID = old.groupID
        conversations[i].mcp = old.mcp
        conversations[i].topic = old.topic
        conversations[i].topicByCommander = old.topicByCommander
        conversations[i].namedByCommander = old.namedByCommander
        conversations[i].commanderMayRename = old.commanderMayRename
        inheritSandboxRecord(from: old.id, to: id)
    }

    /// 單字區設定檔受保護（這次不存檔）時，新的單字聊天室哪個檔都不會寫：交接完重開就不見了。建立新聊天室之前就要擋
    func vocabHandoffBlockReason(for old: Conversation) -> String? {
        guard isVocabSaveProtected, wantsVocab(old) else { return nil }
        return L("交接沒有開始：單字區這次不能存檔，新聊天室重開後會不見。") + (vocabSaveProtectionMessage ?? "")
    }

    /// 交接收尾（舊的封存前呼叫，兩條路共用）：區長身分交過去，並記下新的是從哪間接手的。
    /// 只在收尾時記：交接中、放棄、失敗的都不算接手
    func completeHandoffFields(from oldID: UUID, to newID: UUID) {
        transferAreaLead(from: oldID, to: newID)
        inheritSandboxRecord(from: oldID, to: newID)        // 送達前的那幾十秒裡才開沙盒的
        guard oldID != newID, let i = conversations.firstIndex(where: { $0.id == newID }) else { return }
        conversations[i].handoffFrom = oldID
    }

    /// 舊聊天室是區長就把身分交給新的（舊的封存前呼叫）。新的要是同一個總指揮底下、在區裡的未封存 Claude 聊天室；
    /// 轉移所有既有 lead ID，包括舊資料中同一聊天室被多個區重複指派的情況，activeAreaLead 仍驗證每區直接隸屬。
    func transferAreaLead(from oldID: UUID, to newID: UUID) {
        guard let session = commander(of: oldID), let new = conversation(newID),
              Store.isChat(new), !isArchived(new), new.modelCategory == "claude", let group = groupOf(new) else { return }
        let areaIDs = Set(allAreaNodes(session).map { $0.group.id })
        guard areaIDs.contains(group), commanderSessionID(forGroup: group) == session.id else { return }
        for i in groups.indices where areaIDs.contains(groups[i].id) && groups[i].areaLeadID == oldID {
            groups[i].areaLeadID = newID
        }
    }

    /// 這個總指揮底下，worktree 分支目前是誰在用。只有「收尾完成的交接」（舊的已封存、新的在用）新舊算同一個（留新的），
    /// 其他聊天室共用同一個分支，就算資料夾相同也各算一間，合併預檢才擋得住。
    func worktreeOwners(branch: String, in session: SessionLayout) -> [Conversation] {
        let matches = conversations(inCommander: session).filter { $0.worktreeBranch == branch && $0.worktreePath != nil }
        // 只認收尾時記下的「由誰交接而來」（可能連續交接好幾次，一路往回找），不看名稱：改名後要認得，剛好同名的不能放行。
        // 交接中、放棄、失敗的沒有這筆紀錄，照樣各算一間
        func took(_ new: Conversation, over old: Conversation) -> Bool {
            guard new.id != old.id, new.worktreePath == old.worktreePath, isArchived(old), !isArchived(new) else { return false }
            var seen: Set<UUID> = [new.id], cursor = new.handoffFrom
            while let id = cursor, seen.insert(id).inserted {
                if id == old.id { return true }
                cursor = conversation(id)?.handoffFrom
            }
            return false
        }
        return matches.filter { old in !matches.contains { took($0, over: old) } }
    }
}
