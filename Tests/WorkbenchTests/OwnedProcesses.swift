import Darwin
import XCTest
@testable import Workbench

/// 測試收尾要強制結束的程序：登記時核對真的是這次測試開出來的，結束前再核對還是同一個（號碼＋開始時間）。
/// 號碼會被系統重複使用，只憑舊號碼送 SIGKILL 可能停到使用者的程序。
final class OwnedProcesses {
    private var known: Set<ProcessIdentity> = []

    /// 登記。必須是本測試行程的子孫；父程序已經結束（變成 launchd 的）時，要給它所屬的程序群組，而且群組也對得上才算
    @discardableResult
    func track(_ pid: pid_t, group: pid_t? = nil, file: StaticString = #filePath, line: UInt = #line) -> Bool {
        guard let id = ProcessIdentity(pid) else { return false }       // 已經結束：不用收
        guard Self.isDescendant(pid) || (group != nil && group! > 1 && group! != getpgrp() && getpgid(pid) == group!) else {
            XCTFail("\(pid) 認不出是這次測試開的，不登記也不會去停它", file: file, line: line)
            return false
        }
        known.insert(id)
        return true
    }

    /// 只結束還是當初那一個的
    func killAll() {
        for id in known { id.signal(SIGKILL) }
        known.removeAll()
    }

    static func isDescendant(_ pid: pid_t) -> Bool {
        var cur = pid
        for _ in 0..<64 {
            guard let parent = ProcessIdentity.parent(of: cur), parent > 1 else { return false }
            if parent == getpid() { return true }
            cur = parent
        }
        return false
    }
}
