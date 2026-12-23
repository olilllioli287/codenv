import AppKit
import Darwin

/// 本機模型跑的一個指令。停止、關格子、逾時、結束 App 都走這裡：先對整個程序群組送 SIGTERM，
/// 短暫等待後補 SIGKILL，等群組裡真的沒有程序了才算停好（外層 zsh 先死、攔截 SIGTERM 的子程序還在的情況也要收掉）。
/// 指令自己正常結束時不動它留下的背景程序（`npm run dev &`）。
final class LocalShellRun {
    /// 測試可以改短，或把送訊號換成假的（模擬停不掉）
    var killGrace: TimeInterval = 2
    var killWait: TimeInterval = 3
    var signalForTest: ((Int32) -> Void)?

    let process = Process()
    private let lock = NSLock()
    private var pid: pid_t = 0
    private var ownsGroup = false
    private var stopRequested = false
    private var stopStarted = false
    private var gaveUp = false                       // SIGKILL 之後還是停不掉
    private var leftBehind: [ProcessIdentity]?       // zsh 自己結束的當下，同一組還有誰
    private let stopping = DispatchGroup()
    private let exited = DispatchSemaphore(value: 0)

    /// 啟動。還沒啟動就被停掉回 false（排進背景、還沒真的跑的那一瞬間按停止，指令不能照樣跑起來）
    func launch() throws -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !stopRequested else { return false }
        process.terminationHandler = { [weak self, exited] _ in
            if let self { lock.lock(); noteLeftBehind(); lock.unlock() }
            exited.signal()
        }
        try process.run()
        pid = process.processIdentifier
        ownsGroup = getpgid(pid) == pid       // Foundation 開的程序自成一組；萬一不是，就只動它自己，不能對別人的群組送訊號
        Self.register(self)
        return true
    }

    /// 等指令結束。停不掉時不會一直等：回 false，程序可能還在跑（這時不能讀 terminationStatus）。
    /// 被停掉（逾時、按停止）時 zsh 會比它的子程序先結束，這裡等整組都結束才回來
    func waitUntilFinished() -> Bool {
        while exited.wait(timeout: .now() + 0.1) == .timedOut {
            if hasGivenUp { return false }
        }
        let clean = !isStopRequested || stop()
        if clean { Self.unregister(self) }       // 沒停乾淨的留著，結束 App 時再試一次
        return clean
    }

    private var hasGivenUp: Bool { lock.lock(); defer { lock.unlock() }; return gaveUp }
    private var isStopRequested: Bool { lock.lock(); defer { lock.unlock() }; return stopRequested }

    /// 只設旗標、不等待，可以在主執行緒呼叫：還沒啟動的指令從這一刻起不會再啟動。接著要在背景呼叫 stop()
    func requestStop() { lock.lock(); stopRequested = true; lock.unlock() }

    /// 停掉並等到真的結束；回傳是不是都結束了。會等待，不要在主執行緒呼叫。重複呼叫會等同一次的結果。
    @discardableResult
    func stop() -> Bool {
        lock.lock()
        stopRequested = true
        if stopStarted {
            lock.unlock()
            stopping.wait()
            return !hasGivenUp
        }
        guard pid > 0 else { lock.unlock(); return true }     // 還沒啟動
        if !process.isRunning {
            // 按停止的同時 zsh 自己結束了：同一組可能還有子程序在跑，一樣要收
            guard isAlive else { lock.unlock(); return true }
            guard isProvenOurs else { lock.unlock(); return false }      // 證明不了就不送訊號，照實說沒停
        }
        stopStarted = true
        stopping.enter()
        lock.unlock()
        defer { stopping.leave() }
        send(SIGTERM)
        if waitUntilGone(killGrace) { return true }
        send(SIGKILL)
        if waitUntilGone(killWait) { return true }
        lock.lock(); gaveUp = true; lock.unlock()
        return false
    }

    /// 呼叫前要先拿 lock
    private func noteLeftBehind() {
        if leftBehind == nil, ownsGroup { leftBehind = ProcessIdentity.members(ofGroup: pid) }
    }

    /// 能不能對這一組送訊號。zsh 還在就是我們的；zsh 結束了，要它結束時就在這一組的還活著，才表示這一組從那時到現在都是我們的
    /// （組還有人，系統不會重發這個號碼）。呼叫前要先拿 lock
    private var isProvenOurs: Bool {
        if process.isRunning { return true }
        noteLeftBehind()
        return leftBehind?.contains { $0.isAlive && getpgid($0.pid) == pid } == true
    }

    /// 這個指令的程序是不是還在。zsh 已經收屍、同號碼卻又有程序，表示號碼被別人用走了（群組還有人時系統不會重發這個號碼），那就不是我們的
    private var isAlive: Bool {
        if process.isRunning { return true }
        guard ownsGroup, kill(pid, 0) != 0, errno == ESRCH else { return false }
        return killpg(pid, 0) == 0 || errno == EPERM
    }

    private func send(_ sig: Int32) {
        guard isAlive else { return }
        if let signalForTest { signalForTest(sig); return }
        if ownsGroup { killpg(pid, sig) } else { kill(pid, sig) }
    }

    /// 結束 App 時用：stop() 拒絕停的，這裡一樣不送
    private func sendIfOurs(_ sig: Int32) {
        lock.lock(); let ours = isProvenOurs; lock.unlock()
        if ours { send(sig) }
    }

    private func waitUntilGone(_ timeout: TimeInterval) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while isAlive {
            if Date() >= end { return false }
            usleep(20_000)
        }
        return true
    }

    // MARK: 結束 App

    private static let activeLock = NSLock()
    private static var active: [ObjectIdentifier: LocalShellRun] = [:]
    private static var observer: NSObjectProtocol?

    private static func register(_ run: LocalShellRun) {
        activeLock.lock(); defer { activeLock.unlock() }
        if observer == nil {
            observer = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { _ in
                terminateAllForAppExit()
            }
        }
        active[ObjectIdentifier(run)] = run
    }

    private static func unregister(_ run: LocalShellRun) {
        activeLock.lock(); active[ObjectIdentifier(run)] = nil; activeLock.unlock()
    }

    /// App 要結束了，背景的補殺來不及跑：在這裡送完 SIGTERM，最多等半秒就 SIGKILL
    static func terminateAllForAppExit() {
        activeLock.lock(); let runs = Array(active.values); activeLock.unlock()
        for r in runs { r.sendIfOurs(SIGTERM) }
        let end = Date().addingTimeInterval(0.5)
        for r in runs { _ = r.waitUntilGone(max(0, end.timeIntervalSinceNow)) }
        for r in runs { r.sendIfOurs(SIGKILL) }
    }
}
