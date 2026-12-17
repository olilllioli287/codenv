import Foundation

/// ⌃ Tab（往上）／⌃ ⇧ Tab（往下）：左欄「總指揮」清單切換。
extension Store {
    /// 左欄「總指揮」清單（Sidebar.commanderList 直接用這個，所以按鍵和畫面一定同一份；不含「其他版面」）
    var commanderListSessions: [SessionLayout] { sessions.filter { $0.area == nil && $0.groups != nil } }

    /// ⌃ Tab＝上一個（往上）、⌃ ⇧ Tab＝下一個（往下）（Page Up 對成 ⌃ Tab 要往上，方向在 Karabiner 那邊已調好，這裡照標準慣例的反向：沒按 ⇧＝往上）
    static func commanderKeyOffset(shift: Bool) -> Int { shift ? 1 : -1 }

    /// offset 為 +1（往下）或 -1（往上），頭尾循環。
    /// 目前選的不在清單裡（例如在「其他版面」）：往下去第一個、往上去最後一個。
    /// 清單是空的回 nil。
    func commanderIDForKeySwitch(offset: Int) -> UUID? {
        let list = commanderListSessions
        guard !list.isEmpty else { return nil }
        guard let cur = currentSession, let i = list.firstIndex(where: { $0.id == cur }) else {
            return offset >= 0 ? list.first?.id : list.last?.id
        }
        let n = list.count
        return list[((i + offset) % n + n) % n].id
    }

    /// 切到下一個／上一個總指揮；做的事跟滑鼠點左欄那一列完全一樣（回到整份版面、切 Session、清掉中斷標記）。
    /// 沒有總指揮清單可切時回 false（按鍵照原樣交出去）。
    @discardableResult
    func switchCommander(offset: Int) -> Bool {
        guard area == "home", let id = commanderIDForKeySwitch(offset: offset) else { return false }
        if id != currentSession {
            scope = nil
            selectSession(id)
            if let shown = selected { clearInterrupted(shown) }
        }
        return true
    }
}
