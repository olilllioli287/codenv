import Darwin

/// 認定「同一個程序」：號碼加開始時間。號碼會被系統重複使用，只憑號碼送訊號可能停到別人的程序
struct ProcessIdentity: Hashable {
    let pid: pid_t
    private let startedAt: UInt64

    /// 程序不在（或已經是殭屍）回 nil
    init?(_ pid: pid_t) {
        guard pid > 1, let info = Self.info(pid) else { return nil }
        self.pid = pid
        startedAt = Self.start(info)
    }

    /// 當初那一個還活著
    var isAlive: Bool { Self.info(pid).map(Self.start) == startedAt }

    /// 一個程序群組裡現在有哪些程序
    static func members(ofGroup group: pid_t) -> [ProcessIdentity] {
        var pids = [pid_t](repeating: 0, count: 1024)
        let size = proc_listpids(UInt32(PROC_PGRP_ONLY), UInt32(group), &pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        return pids.prefix(max(0, Int(size)) / MemoryLayout<pid_t>.size).compactMap { ProcessIdentity($0) }
    }

    static func parent(of pid: pid_t) -> pid_t? { info(pid).map { pid_t($0.pbi_ppid) } }

    /// 確認還是當初那一個才送
    @discardableResult
    func signal(_ sig: Int32) -> Bool { isAlive && kill(pid, sig) == 0 }

    private static func start(_ i: proc_bsdinfo) -> UInt64 { i.pbi_start_tvsec * 1_000_000 + i.pbi_start_tvusec }

    private static func info(_ pid: pid_t) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_status != UInt32(SZOMB) else { return nil }
        return info
    }
}
