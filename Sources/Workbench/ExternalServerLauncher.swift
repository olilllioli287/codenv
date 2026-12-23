import Darwin
import Foundation

/// 外部本機伺服器（預設 Strata：`http://127.0.0.1:8080/v1`）的自動啟動器。
/// 職責只有「送出前確保在跑」：不做閒置計時、不做結束時關閉（由 `qwenlocal` 自己的看門狗負責）。
final class ExternalServerLauncher {
    typealias WaiterToken = UUID

    static let shared = ExternalServerLauncher()
    /// 測試掛鉤：`--qwenlocal-bin <路徑>`（僅 --state-dir 實例）設定的假 qwenlocal；正式實例永遠是 nil
    static var testExecutableOverride: String?
    static let defaultPollInterval: TimeInterval = 2
    static let defaultCooldownSeconds: TimeInterval = 60
    static let defaultKillGraceSeconds: TimeInterval = 3
    static let maxErrorTailCharacters = 800
    private static let maxCapturedOutputBytes = 64 * 1024

    private struct Waiter {
        let token: WaiterToken
        let onStarting: (() -> Void)?
        let done: (String?) -> Void
        var notifiedStarting: Bool
    }

    private final class SpawnedProcess {
        let pid: pid_t
        private let lock = NSLock()
        private var _exitCode: Int32?
        private var _output = Data()
        private let readerDone = DispatchSemaphore(value: 0)

        init(pid: pid_t, readFD: Int32) {
            self.pid = pid
            DispatchQueue.global(qos: .utility).async { [weak self] in
                defer {
                    close(readFD)
                    self?.readerDone.signal()
                }
                var buf = [UInt8](repeating: 0, count: 4096)
                while true {
                    let n = read(readFD, &buf, buf.count)
                    if n > 0 {
                        self?.appendOutput(buf, count: n)
                        continue
                    }
                    if n < 0 && errno == EINTR { continue }
                    break
                }
            }
            DispatchQueue.global(qos: .utility).async { [weak self] in
                var status: Int32 = 0
                while true {
                    let r = waitpid(pid, &status, 0)
                    if r < 0 && errno == EINTR { continue }
                    break
                }
                let code: Int32
                let sig = status & 0x7f
                if sig == 0 {
                    code = (status >> 8) & 0xff
                } else {
                    code = 128 + sig
                }
                self?.setExitCode(code)
            }
        }

        private func appendOutput(_ bytes: [UInt8], count: Int) {
            lock.lock()
            _output.append(contentsOf: bytes.prefix(count))
            if _output.count > ExternalServerLauncher.maxCapturedOutputBytes {
                _output = Data(_output.suffix(ExternalServerLauncher.maxCapturedOutputBytes))
            }
            lock.unlock()
        }

        private func setExitCode(_ code: Int32) {
            lock.lock()
            _exitCode = code
            lock.unlock()
        }

        var exitCode: Int32? {
            lock.lock(); defer { lock.unlock() }
            return _exitCode
        }

        func outputTail(waitForEOF timeout: TimeInterval = 0.2) -> String {
            if timeout > 0 {
                _ = readerDone.wait(timeout: .now() + timeout)
            }
            lock.lock()
            let data = _output
            lock.unlock()
            let trimmed = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.count > ExternalServerLauncher.maxErrorTailCharacters {
                return String(trimmed.suffix(ExternalServerLauncher.maxErrorTailCharacters))
            }
            return trimmed
        }
    }

    /// 這次啟動開出來的所有子孫程序。引擎會自成 session，中間那層（strata launch）結束後父程序就變成 launchd，
    /// 等到要收的時候才查子孫已經找不到它；所以等待期間每輪都記一次。用「號碼＋開始時間」認人，號碼被別的程序拿去用就不會誤殺。
    /// 補不到的情況：中間那層在兩次記錄之間（0.25 秒）開了自成 session 的引擎就結束。strata launch 會等模型載入完才結束，不屬於這種。
    private final class SpawnTracker {
        private var seen: [pid_t: ProcessIdentity] = [:]
        private let root: pid_t

        init(root: pid_t) { self.root = root; if let id = ProcessIdentity(root) { seen[root] = id } }

        func scan() {
            for id in alive() {
                for d in RunPanel.descendants(of: id.pid) where d > 1 && d != getpid() && seen[d]?.isAlive != true {
                    if let found = ProcessIdentity(d) { seen[d] = found }
                }
            }
        }

        /// 對整批送訊號。最外層那一組也送一次（剛開出來、還沒記到的）；它的號碼要是被別人用走了就不送
        func signal(_ sig: Int32) {
            let targets = alive()
            if targets.contains(where: { $0.pid == root }) || (kill(root, 0) != 0 && errno == ESRCH) { _ = killpg(root, sig) }
            for id in targets where id.pid != root { id.signal(sig) }
        }

        /// 記下的都結束了，最外層那一組也沒有剩下沒記到的
        var isGone: Bool { alive().isEmpty && !(kill(root, 0) != 0 && errno == ESRCH && killpg(root, 0) == 0) }

        /// 還活著、而且還是當初那一個的
        func alive() -> [ProcessIdentity] { seen.values.filter(\.isAlive) }
    }

    private let baseURLProvider: () -> String
    private let executableProvider: (() -> String?)?
    private let environmentProvider: () -> [String: String]
    private let probe: (URL) -> Bool
    private let now: () -> Date
    private let sleep: (TimeInterval) -> Void
    private let pollInterval: TimeInterval
    private let timeoutSecondsProvider: () -> TimeInterval
    private let cooldownSeconds: TimeInterval
    private let killGraceSeconds: TimeInterval
    private let isTestInstance: () -> Bool
    private let onStarted: () -> Void
    private let logHandler: (String, String) -> Void
    private let callbackQueue: DispatchQueue?

    private let lock = NSLock()
    private let workQueue = DispatchQueue(label: "codenv.externalServerLauncher", qos: .userInitiated)
    private var inFlight = false
    private var launchingStarted = false
    private var waiters: [Waiter] = []
    private var lastFailure: (error: String, at: Date)?

    init(
        baseURLProvider: @escaping () -> String = { Prefs.shared.externalModelServerURL },
        executableProvider: (() -> String?)? = nil,
        environmentProvider: @escaping () -> [String: String] = { ExternalServerLauncher.environmentDictionary() },
        probe: @escaping (URL) -> Bool = { ExternalModelServer.probeModelsReady(baseURL: $0) },
        now: @escaping () -> Date = { Date() },
        sleep: @escaping (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) },
        pollInterval: TimeInterval = ExternalServerLauncher.defaultPollInterval,
        timeoutSecondsProvider: @escaping () -> TimeInterval = { TimeInterval(Prefs.shared.externalServerStartTimeoutSeconds) },
        cooldownSeconds: TimeInterval = ExternalServerLauncher.defaultCooldownSeconds,
        killGraceSeconds: TimeInterval = ExternalServerLauncher.defaultKillGraceSeconds,
        isTestInstance: @escaping () -> Bool = { CommandLine.arguments.contains("--state-dir") },
        onStarted: @escaping () -> Void = { ExternalModelServer.shared.refreshNow() },
        log: @escaping (String, String) -> Void = { EventLog.log($0, $1) },
        callbackQueue: DispatchQueue? = .main
    ) {
        self.baseURLProvider = baseURLProvider
        self.executableProvider = executableProvider
        self.environmentProvider = environmentProvider
        self.probe = probe
        self.now = now
        self.sleep = sleep
        self.pollInterval = pollInterval
        self.timeoutSecondsProvider = timeoutSecondsProvider
        self.cooldownSeconds = cooldownSeconds
        self.killGraceSeconds = killGraceSeconds
        self.isTestInstance = isTestInstance
        self.onStarted = onStarted
        self.logHandler = log
        self.callbackQueue = callbackQueue
    }

    // MARK: - 環境與執行檔搜尋

    static func environmentDictionary(from entries: [String] = Workspace.environment()) -> [String: String] {
        var env: [String: String] = [:]
        for kv in entries {
            if let i = kv.firstIndex(of: "=") {
                env[String(kv[..<i])] = String(kv[kv.index(after: i)...])
            }
        }
        return env
    }

    static func defaultFindQwenlocal(in environment: [String: String]) -> String? {
        guard let pathValue = environment["PATH"], !pathValue.isEmpty else { return nil }
        for rawDir in pathValue.split(separator: ":") {
            let dir = String(rawDir)
            guard !dir.isEmpty else { continue }
            let candidate = (dir as NSString).appendingPathComponent("qwenlocal")
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }

    // MARK: - 對外介面

    /// 確保外部伺服器正在執行（單一飛行；其他同時呼叫者掛進 waiters 共用結果）。
    /// - `onStarting`：只有在真的需要啟動（初始探測無回應）時才會呼叫；若已在跑或直接失敗則不呼叫。
    /// - `done`：啟動就緒回 `nil`，失敗回錯誤訊息；若該 waiter 已被 `cancelWaiter` 取消則不呼叫。
    @discardableResult
    func ensureRunning(
        onStarting: (() -> Void)? = nil,
        done: @escaping (String?) -> Void
    ) -> WaiterToken {
        let token = UUID()
        let rawURL = baseURLProvider()
        let timeoutSeconds = max(0.05, timeoutSecondsProvider())

        lock.lock()
        if inFlight {
            let alreadyLaunching = launchingStarted
            waiters.append(Waiter(token: token, onStarting: onStarting, done: done, notifiedStarting: alreadyLaunching))
            lock.unlock()
            if alreadyLaunching, let onStarting {
                deliver(onStarting)
            }
            return token
        }

        inFlight = true
        launchingStarted = false
        waiters = [Waiter(token: token, onStarting: onStarting, done: done, notifiedStarting: false)]
        lock.unlock()

        workQueue.async { [weak self] in
            self?.runFlow(rawBaseURL: rawURL, timeoutSeconds: timeoutSeconds)
        }
        return token
    }

    /// 取消單一聊天室的等待；不影響進行中的啟動程序與其他 waiter。
    func cancelWaiter(_ token: WaiterToken) {
        lock.lock()
        waiters.removeAll { $0.token == token }
        lock.unlock()
    }

    // MARK: - 內部流程

    private func deliver(_ block: @escaping () -> Void) {
        if let callbackQueue {
            callbackQueue.async(execute: block)
        } else {
            block()
        }
    }

    private func runFlow(rawBaseURL: String, timeoutSeconds: TimeInterval) {
        let validatedURL: URL
        switch ExternalModelServer.validateLoopbackBaseURL(rawBaseURL) {
        case .success(let url):
            validatedURL = url
        case .failure(let error):
            finish(error: error.message, recordCooldown: false)
            return
        }

        // 先探測現有伺服器（2 秒）；有回應直接放行（並清掉冷卻、刷新狀態與 context_length），不顯示啟動提示、不呼叫 up。
        // 忙碌或載入中偶爾 2 秒沒回，間隔 1 秒再探一次，避免把使用者自己開的 Strata 誤判成沒在跑。
        if probe(validatedURL) || { sleep(min(1, pollInterval)); return probe(validatedURL) }() {
            onStarted()
            finish(error: nil, recordCooldown: false)
            return
        }

        // 只有預設 Strata 位址才自動啟動；其他位址直接回錯。
        guard ExternalModelServer.isDefaultStrataURL(validatedURL) else {
            finish(
                error: L("外部伺服器沒有在執行（\(validatedURL.absoluteString) 非預設 Strata 位址，不會自動啟動）"),
                recordCooldown: false
            )
            return
        }

        // 冷卻：上次啟動失敗後 60 秒內不再啟動（先探測過了：期間若使用者自己開了，上面就已放行）。
        lock.lock()
        if let failure = lastFailure {
            if now().timeIntervalSince(failure.at) < cooldownSeconds {
                let err = failure.error
                lock.unlock()
                finish(error: err, recordCooldown: false)
                return
            }
            lastFailure = nil
        }
        lock.unlock()

        // 測試實例（帶 --state-dir）在沒有注入假執行檔時絕不執行真的 qwenlocal。
        let testOverride = isTestInstance() ? Self.testExecutableOverride : nil
        if executableProvider == nil && isTestInstance() && testOverride == nil {
            finish(error: L("測試實例不啟動 qwenlocal"), recordCooldown: false)
            return
        }

        let env = environmentProvider()
        let execPath = executableProvider?() ?? testOverride ?? Self.defaultFindQwenlocal(in: env)
        guard let execPath, !execPath.isEmpty, FileManager.default.isExecutableFile(atPath: execPath) else {
            finish(error: L("找不到可執行的 qwenlocal（請確認已安裝於 PATH）"), recordCooldown: true)
            return
        }

        notifyWaitersStarting()
        logHandler("外部模型", "外部伺服器沒在跑，自動執行 qwenlocal up")

        let child: SpawnedProcess
        switch spawnProcessGroup(executable: execPath, environment: env) {
        case .success(let proc):
            child = proc
        case .failure(let reason):
            logHandler("外部模型", "無法啟動 qwenlocal：\(reason)")
            finish(error: L("無法啟動 qwenlocal：\(reason)"), recordCooldown: true)
            return
        }

        let tracker = SpawnTracker(root: child.pid)
        let startTime = now()
        while true {
            tracker.scan()
            if let code = child.exitCode, code != 0 {
                stopLeftovers(tracker)
                let tail = child.outputTail(waitForEOF: 0.2)
                let msg = Self.formatExitError(code: code, tail: tail)
                logHandler("外部模型", msg)
                finish(error: msg, recordCooldown: true)
                return
            }

            if now().timeIntervalSince(startTime) >= timeoutSeconds {
                if child.exitCode == nil { stopLeftovers(tracker) }      // 結束碼 0：qwenlocal 說伺服器在跑，之後由它的看門狗負責
                let tail = child.outputTail(waitForEOF: 0.2)
                let msg = Self.formatTimeoutError(seconds: timeoutSeconds, tail: tail)
                logHandler("外部模型", msg)
                finish(error: msg, recordCooldown: true)
                return
            }

            waitTracking(tracker)

            if let code = child.exitCode, code != 0 {
                stopLeftovers(tracker)
                let tail = child.outputTail(waitForEOF: 0.2)
                let msg = Self.formatExitError(code: code, tail: tail)
                logHandler("外部模型", msg)
                finish(error: msg, recordCooldown: true)
                return
            }

            if probeTracking(validatedURL, tracker) {
                logHandler("外部模型", "外部伺服器自動啟動成功")
                onStarted()
                finish(error: nil, recordCooldown: false)
                return
            }

            if now().timeIntervalSince(startTime) >= timeoutSeconds {
                if child.exitCode == nil { stopLeftovers(tracker) }      // 結束碼 0：qwenlocal 說伺服器在跑，之後由它的看門狗負責
                let tail = child.outputTail(waitForEOF: 0.2)
                let msg = Self.formatTimeoutError(seconds: timeoutSeconds, tail: tail)
                logHandler("外部模型", msg)
                finish(error: msg, recordCooldown: true)
                return
            }
        }
    }

    private func notifyWaitersStarting() {
        lock.lock()
        launchingStarted = true
        var callbacks: [() -> Void] = []
        for i in waiters.indices where !waiters[i].notifiedStarting {
            waiters[i].notifiedStarting = true
            if let cb = waiters[i].onStarting {
                callbacks.append(cb)
            }
        }
        lock.unlock()
        if !callbacks.isEmpty {
            deliver { callbacks.forEach { $0() } }
        }
    }

    private func finish(error: String?, recordCooldown: Bool) {
        lock.lock()
        inFlight = false
        launchingStarted = false
        if let error {
            if recordCooldown {
                lastFailure = (error, now())
            }
        } else {
            lastFailure = nil
        }
        let currentWaiters = waiters
        waiters = []
        lock.unlock()

        if !currentWaiters.isEmpty {
            deliver {
                for w in currentWaiters {
                    w.done(error)
                }
            }
        }
    }

    // MARK: - 獨立程序群組啟動與終止

    private struct SpawnError: Error {
        let message: String
    }

    /// 以 `posix_spawn` + `POSIX_SPAWN_SETPGROUP` + `POSIX_SPAWN_CLOEXEC_DEFAULT` 建立獨立程序群組（pgid == pid），
    /// 只保留 0／1／2（其餘父程序 fd 一律於 exec 關閉），切到 `/private/tmp` 後 `exec` 目標執行檔並固定帶參數 `["up"]`。
    private func spawnProcessGroup(executable: String, environment: [String: String]) -> Result<SpawnedProcess, SpawnError> {
        var outPipe: [Int32] = [-1, -1]
        guard pipe(&outPipe) == 0 else {
            return .failure(SpawnError(message: String(cString: strerror(errno))))
        }
        _ = fcntl(outPipe[0], F_SETFD, FD_CLOEXEC)
        _ = fcntl(outPipe[1], F_SETFD, FD_CLOEXEC)

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }

        // 先把 outPipe[1] dup 到 1／2 再開 0，避免 outPipe[1] 剛好落在 0 時被提前覆蓋。
        // 有 POSIX_SPAWN_CLOEXEC_DEFAULT 且 outPipe 兩端已設 FD_CLOEXEC，exec 會自動關閉除 0／1／2 外的所有 fd；
        // 不再對 outPipe[0]/[1] 呼叫 addclose，避免 CLOEXEC 下或 fd 落在 0..2 時產生 EBADF 或誤關標準串流。
        posix_spawn_file_actions_adddup2(&actions, outPipe[1], STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&actions, outPipe[1], STDERR_FILENO)
        posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)

        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))
        posix_spawnattr_setpgroup(&attr, 0)

        let argvStrings = ["/bin/sh", "-c", "cd /private/tmp && exec \"$1\" up", "_", executable]
        var argv: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) } + [nil]
        defer { for p in argv { free(p) } }

        let envStrings = environment.map { "\($0.key)=\($0.value)" }
        var envp: [UnsafeMutablePointer<CChar>?] = envStrings.map { strdup($0) } + [nil]
        defer { for p in envp { free(p) } }

        var pid: pid_t = 0
        let rc = posix_spawn(&pid, "/bin/sh", &actions, &attr, &argv, &envp)
        close(outPipe[1])

        guard rc == 0, pid > 0 else {
            close(outPipe[0])
            return .failure(SpawnError(message: String(cString: strerror(rc))))
        }

        return .success(SpawnedProcess(pid: pid, readFD: outPipe[0]))
    }

    /// 等一輪。中途也記子孫程序：中間那層可能在兩次探測之間開了引擎就結束
    private func waitTracking(_ tracker: SpawnTracker) {
        let slice = min(0.25, pollInterval)
        var left = pollInterval
        while left > 0 {
            sleep(min(slice, left))
            left -= slice
            tracker.scan()
        }
    }

    /// 探測最久要等 2.5 秒，這段時間照樣記子孫程序（tracker 只在這條執行緒用）
    private func probeTracking(_ url: URL, _ tracker: SpawnTracker) -> Bool {
        let done = DispatchSemaphore(value: 0)
        var ok = false
        DispatchQueue.global(qos: .userInitiated).async { [probe] in ok = probe(url); done.signal() }
        while done.wait(timeout: .now() + 0.25) == .timedOut { tracker.scan() }
        return ok
    }

    /// 啟動沒成功：把這次開出來的程序全部收掉（SIGTERM，寬限後 SIGKILL），不然引擎會一直占著記憶體。只動 tracker 記下的，使用者自己開的不會被碰到
    private func stopLeftovers(_ tracker: SpawnTracker) {
        tracker.scan()
        tracker.signal(SIGTERM)
        let deadline = Date().addingTimeInterval(max(0, killGraceSeconds))
        while Date() < deadline {
            tracker.scan()
            if tracker.isGone { return }
            Thread.sleep(forTimeInterval: 0.05)
        }
        tracker.scan()
        tracker.signal(SIGKILL)
    }

    private static func formatExitError(code: Int32, tail: String) -> String {
        if tail.isEmpty {
            return L("qwenlocal up 失敗（結束碼 \(code)）")
        }
        return L("qwenlocal up 失敗（結束碼 \(code)）：\(tail)")
    }

    private static func formatTimeoutError(seconds: TimeInterval, tail: String) -> String {
        let sec = max(1, Int(seconds.rounded()))
        if tail.isEmpty {
            return L("啟動逾時（超過 \(sec) 秒）")
        }
        return L("啟動逾時（超過 \(sec) 秒）：\(tail)")
    }
}
