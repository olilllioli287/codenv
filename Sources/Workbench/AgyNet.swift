import Foundation
import Darwin
import Network

// 斷網時別叫 agy（斷網那段時間 Chrome 開了二十幾個 Google 登入頁）。
// 原因（agy 紀錄）：token 換新連不上 → agy 當成沒登入 → print 模式改走「互動登入」，自己打開瀏覽器的登入頁，60 秒後才放棄；
// codenv 每 5 分鐘查一次 agy 額度，所以每 5 分鐘多一個分頁。
// 三層：
//   1. 系統說沒網路（NWPathMonitor 不是 satisfied）→ 不叫。網路回來時通知（用量馬上補查一次）
//   2. 背景叫之前再真的連一次 https://oauth2.googleapis.com（要登入的 Wi-Fi 頁面、DNS 快取都騙不過）
//   3. 保險：agy 的紀錄裡出現「silent auth failed」「interactive OAuth」→ 30 分鐘內（或網路有變化前）背景都不再叫 agy
// 測試 App：--agy-offline 假裝系統說沒網路；--agy-check-host 換連線檢查的主機（invalid.invalid＝連不上）
enum AgyNet {
    static let back = Notification.Name("AgyNetBack")
    private static let monitor = NWPathMonitor()
    private static let lock = NSLock()
    private static var _up = true
    private static var _blockedUntil: Date?
    private static var started = false

    /// 只供單元測試隔離斷路器狀態；不啟動網路監視器，也不改變正式狀態流程。
    static var isBlockedForTesting: Bool {
        lock.lock(); defer { lock.unlock() }
        return (_blockedUntil ?? .distantPast) > Date()
    }

    static func resetBlockForTesting() {
        lock.lock(); _blockedUntil = nil; lock.unlock()
    }

    private static var testOffline: Bool { CommandLine.arguments.contains("--state-dir") && CommandLine.arguments.contains("--agy-offline") }

    static func start() {
        // 兩個執行緒同時呼叫時只有一個能往下（同一個 NWPathMonitor 不能 start 兩次）
        lock.lock()
        let first = !started
        started = true
        lock.unlock()
        guard first else { return }
        monitor.pathUpdateHandler = { path in
            let now = path.status == .satisfied
            lock.lock(); let was = _up; _up = now; if now != was { _blockedUntil = nil }; lock.unlock()
            if now && !was { DispatchQueue.main.async { NotificationCenter.default.post(name: back, object: nil) } }
        }
        monitor.start(queue: DispatchQueue(label: "agy-net"))
    }

    /// 馬上就能回答（不連網路，主執行緒可以用）：系統說有網路、而且沒有因為剛跳過登入頁而暫停
    static var quickOK: Bool {
        start()
        if testOffline { return false }
        if AgyBridge.isTestInstance && !AgyBridge.canLaunchInCurrentInstance { return false }
        // --agy-bin 只在隔離測試中替換成假程序；此時不需要真的網路。
        if CommandLine.arguments.contains("--state-dir"),
           (CommandLine.arguments.contains("--agy-bin") || AgyBridge.testMode != nil) { return true }
        lock.lock(); defer { lock.unlock() }
        if let t = _blockedUntil, t > Date() { return false }
        return _up
    }

    /// 背景用：quickOK 加上真的連一次 Google 的登入伺服器（最多等 timeout 秒，會卡住呼叫的執行緒）
    static func canCall(timeout: TimeInterval = 3) -> Bool {
        guard quickOK else { return false }
        // 測試實例有明確假 agy 時，不需要也不能連 Google OAuth 主機做預檢。
        if AgyBridge.isTestInstance { return true }
        var host = "oauth2.googleapis.com"
        let a = CommandLine.arguments
        if a.contains("--state-dir"), let i = a.firstIndex(of: "--agy-check-host"), i + 1 < a.count { host = a[i + 1] }
        guard let url = URL(string: "https://\(host)/") else { return false }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        req.httpMethod = "HEAD"
        let done = DispatchSemaphore(value: 0)
        let ok = Box()
        // 有回 HTTP 回應（就算是 404）就算連得到；要登入的 Wi-Fi 會卡在 TLS，算連不到
        let task = URLSession.shared.dataTask(with: req) { _, r, _ in ok.set(r is HTTPURLResponse); done.signal() }
        task.resume()
        if done.wait(timeout: .now() + timeout + 1) == .timedOut { task.cancel() }   // 等不到就取消，不要讓掛住的連線一直占著
        return ok.get()
    }

    /// agy 跑完：看它這次的紀錄有沒有走到「互動登入」，有就暫停 30 分鐘（或到網路有變化）
    static func check(log url: URL) {
        defer { try? FileManager.default.removeItem(at: url) }
        guard let log = readLog(url, maxBytes: maxLogTextBytes), log.containsAuthFailureMarker else { return }
        lock.lock(); _blockedUntil = Date().addingTimeInterval(30 * 60); lock.unlock()
    }

    /// 回傳受限的開頭與尾端視窗；maxBytesForTesting 只能縮小正式上限。
    static func logText(_ url: URL, maxBytesForTesting: Int? = nil) -> String? {
        let maxBytes = max(0, min(maxLogTextBytes, maxBytesForTesting ?? maxLogTextBytes))
        return readLog(url, maxBytes: maxBytes)?.text
    }

    private static let maxLogTextBytes = 1024 * 1024
    private struct LogRead { let text: String; let containsAuthFailureMarker: Bool }

    /// 只保留固定大小的開頭與尾端，並以小緩衝掃描整份檔案，避免登入標記在中段時漏判。
    private static func readLog(_ url: URL, maxBytes: Int) -> LogRead? {
        let fd = Darwin.open(url.path, O_RDONLY | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var st = stat()
        guard Darwin.fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }

        let cap = max(0, maxBytes)
        let headBudget = (cap + 1) / 2
        let tailBudget = cap - headBudget
        let markers = [Data("silent auth failed".utf8), Data("triggering interactive OAuth".utf8)]
        let carryLimit = (markers.map(\.count).max() ?? 1) - 1
        var carry = Data()
        var head = Data()
        var tail = Data()
        var bytesRead: Int64 = 0
        var containsMarker = false
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)

        while true {
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if n == 0 { break }
            let chunk = Data(buffer.prefix(n))
            bytesRead += Int64(n)

            if head.count < cap {
                head.append(contentsOf: chunk.prefix(cap - head.count))
            }
            if cap > 0 {
                tail.append(chunk)
                if tail.count > cap { tail.removeFirst(tail.count - cap) }
            }
            if !containsMarker {
                var scan = carry
                scan.append(chunk)
                containsMarker = markers.contains { scan.range(of: $0) != nil }
                if !containsMarker { carry = Data(scan.suffix(carryLimit)) }
            }
        }

        var selected = Data()
        if bytesRead <= Int64(cap) {
            selected = head
        } else {
            selected.append(contentsOf: head.prefix(headBudget))
            if tailBudget > 0 { selected.append(contentsOf: tail.suffix(tailBudget)) }
        }
        return LogRead(text: decode(selected, maxUTF8Bytes: cap), containsAuthFailureMarker: containsMarker)
    }

    private static func decode(_ data: Data, maxUTF8Bytes: Int) -> String {
        let decoded = String(decoding: data, as: UTF8.self)
        var scalars = String.UnicodeScalarView()
        var bytes = 0
        for scalar in decoded.unicodeScalars {
            let count = scalar.value < 0x80 ? 1 : scalar.value < 0x800 ? 2 : scalar.value < 0x1_0000 ? 3 : 4
            guard bytes + count <= maxUTF8Bytes else { break }
            scalars.append(scalar)
            bytes += count
        }
        return String(scalars)
    }

    /// 給這次 agy 用的紀錄檔（--log-file）：跑完交給 check(log:)
    static func newLogFile() -> URL {
        let d = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("codenv-agy-logs")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d.appendingPathComponent(UUID().uuidString + ".log")
    }

    private final class Box: @unchecked Sendable {
        private let l = NSLock(); private var v = false
        func set(_ x: Bool) { l.lock(); v = x; l.unlock() }
        func get() -> Bool { l.lock(); defer { l.unlock() }; return v }
    }

    static let offlineMessage = L("現在連不上 Google，網路恢復後再送（這則留在輸入框）。斷網時叫 agy，它會以為沒登入、一直開瀏覽器登入頁，所以先不開。")
}
