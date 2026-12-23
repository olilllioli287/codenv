import Foundation
import XCTest
@testable import Workbench

/// 00.09.39 外部伺服器（Strata）自動啟動：規格驗收測試（SPEC-0939.md §4）。
///
/// 注意：所有對 `ExternalServerLauncher`／`ExternalModelServer` 實際 API 的假設都集中在檔案最上面的
/// 「ADAPT」區（`Rig` 與 `ModelServerRig`）。Neon 交件後，只需要對照實際簽名改這兩處，案例本身不用動。
/// 假 qwenlocal 一律是測試時寫進暫存資料夾的 shell 腳本；不開真 socket、不連 127.0.0.1:8080、不碰使用者的 Strata。
final class ExternalServerLauncherSpecTests: XCTestCase {

    // MARK: - ADAPT 區（API 假設，已對齊 ExternalServerLauncher／ExternalModelServer 實際簽名）

    /// 時鐘：真實時間＋可手動撥動的位移。
    /// launcher 的逾時與冷卻都用注入的 now()：逾時要隨真實時間前進，冷卻測試要能「快轉」，所以兩者合一。
    final class Clock {
        private let lock = NSLock()
        private var offset: TimeInterval = 0
        var now: Date { lock.lock(); defer { lock.unlock() }; return Date().addingTimeInterval(offset) }
        func advance(_ s: TimeInterval) { lock.lock(); offset += s; lock.unlock() }
    }

    /// 測試用的 launcher 轉接層。
    final class Rig {
        let launcher: ExternalServerLauncher
        let clock = Clock()
        private let lock = NSLock()
        private var _probeResult = false
        private var _probeSequence: [Bool] = []
        var readyFile: URL?
        var probeCalls = 0
        var startedCallbacks = 0

        /// - script: 假 qwenlocal 路徑；nil＝不注入執行檔（executableProvider 傳 nil）。
        /// - isolatedTestInstance: 模擬「帶 --state-dir 的測試實例」（isTestInstance closure）。
        init(baseURL: String = "http://127.0.0.1:8080/v1",
             script: URL?,
             timeoutSeconds: TimeInterval = 5,
             pollInterval: TimeInterval = 0.05,
             isolatedTestInstance: Bool = true,
             readyFile: URL? = nil,
             probeDelay: TimeInterval = 0) {
            self.readyFile = readyFile
            let box = RigBox()
            self.launcher = ExternalServerLauncher(
                baseURLProvider: { baseURL },
                executableProvider: script.map { url in { url.path } },
                environmentProvider: { ["PATH": "/usr/bin:/bin"] },
                probe: { _ in
                    guard let rig = box.rig else { return false }
                    rig.lock.lock(); rig.probeCalls += 1
                    if probeDelay > 0, rig.probeCalls > 2 {      // 前兩次是啟動前的探測，不用拖
                        rig.lock.unlock(); Thread.sleep(forTimeInterval: probeDelay); return false
                    }
                    if !rig._probeSequence.isEmpty { let v = rig._probeSequence.removeFirst(); rig.lock.unlock(); return v }
                    let forced = rig._probeResult; rig.lock.unlock()
                    if forced { return true }
                    if let f = rig.readyFile { return FileManager.default.fileExists(atPath: f.path) }
                    return false
                },
                now: { box.rig?.clock.now ?? Date() },
                pollInterval: pollInterval,
                timeoutSecondsProvider: { timeoutSeconds },
                killGraceSeconds: 0.5,
                isTestInstance: { isolatedTestInstance },
                onStarted: { box.rig?.bumpStarted() },
                log: { _, _ in },
                callbackQueue: nil          // 在背景佇列直接回呼，避免測試執行緒輪詢時卡住 main queue
            )
            box.rig = self
        }

        func setProbe(_ v: Bool) { lock.lock(); _probeResult = v; lock.unlock() }
        /// 接下來的探測依序回這些值（用完才回到 setProbe／readyFile 的行為）。
        func setProbeSequence(_ v: [Bool]) { lock.lock(); _probeSequence = v; lock.unlock() }
        fileprivate func bumpStarted() { lock.lock(); startedCallbacks += 1; lock.unlock() }

        /// 呼叫 ensureRunning，回傳這個等待者的代號（給 cancel 用）。結果寫進 results[label]。
        @discardableResult
        func ensure(_ label: String, into results: Results) -> UUID {
            launcher.ensureRunning { err in results.record(label, err) }
        }

        /// 只取消某個等待者（啟動與其他 waiter 不受影響）。
        func cancel(_ waiter: UUID) {
            launcher.cancelWaiter(waiter)
        }

        /// 預設位址判定（靜態，在 ExternalModelServer 上）。
        static func isDefault(_ raw: String) -> Bool {
            ExternalModelServer.isDefaultStrataAddress(raw)
        }
    }

    /// 讓 Rig 的 closure 可以回頭取用自己（建構子裡 self 還沒完成）。
    final class RigBox { weak var rig: Rig? }

    /// ExternalModelServer 的離線清單轉接層（持久化／內建 id）。
    struct ModelServerRig {
        let server: ExternalModelServer
        init(baseURL: String, suite: String, fetch: @escaping ExternalModelServer.Fetcher) {
            self.server = ExternalModelServer(
                baseURLProvider: { baseURL },
                fetcher: fetch,
                defaults: UserDefaults(suiteName: suite)!,
                log: { _, _ in },
                notify: {}
            )
        }
        /// 離線時選單要顯示的模型 id（selectableModels：線上＝即時清單；離線＝持久化／內建）。
        var shownModelIDs: [String] { server.selectableModels.map(\.rawID) }
    }

    // MARK: - 測試輔助

    /// 收集各等待者的結果（執行緒安全）。nil 值代表成功。
    final class Results {
        private let lock = NSLock()
        private var map: [String: String?] = [:]
        private var order: [String] = []
        func record(_ label: String, _ err: String?) {
            lock.lock(); map[label] = .some(err); order.append(label); lock.unlock()
        }
        func has(_ label: String) -> Bool { lock.lock(); defer { lock.unlock() }; return map[label] != nil }
        /// 外層 nil＝還沒收到；.some(nil)＝成功；.some("…")＝錯誤。
        func value(_ label: String) -> String?? { lock.lock(); defer { lock.unlock() }; return map[label] }
        var labels: [String] { lock.lock(); defer { lock.unlock() }; return order }
    }

    private var tempDirs: [URL] = []
    private var suites: [String] = []
    private let owned = OwnedProcesses()      // 假腳本開出來、萬一沒收掉的

    override func tearDown() {
        owned.killAll()
        for dir in tempDirs { try? FileManager.default.removeItem(at: dir) }
        tempDirs.removeAll()
        for s in suites { removeTestSuiteFile(s) }
        suites.removeAll()
        super.tearDown()
    }

    private func makeTempDir() throws -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("launcher-spec-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    /// 寫一支假 qwenlocal。腳本第一件事驗證參數是 `up`（不是就結束碼 9），再附上 body。
    private func writeScript(_ name: String, in dir: URL, body: String) throws -> URL {
        let url = dir.appendingPathComponent(name)
        let text = "#!/bin/bash\n[ \"$1\" = up ] || exit 9\n" + body + "\n"
        try text.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    private func lines(of url: URL) -> [String] {
        guard let s = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return s.split(separator: "\n").map(String.init)
    }

    /// 等條件成立（輪詢，最多 timeout 秒）。
    @discardableResult
    private func waitUntil(_ timeout: TimeInterval = 8, _ cond: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if cond() { return true }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return cond()
    }

    private func processExists(_ pid: Int32) -> Bool {
        kill(pid, 0) == 0 || errno != ESRCH
    }

    // MARK: - ① 沒回應 → 呼叫 up → 輪詢到回應才 done(nil)

    func testStartsUpThenCompletesOnlyAfterProbeResponds() throws {
        let dir = try makeTempDir()
        let count = dir.appendingPathComponent("count.txt")
        let ready = dir.appendingPathComponent("ready")
        let script = try writeScript("qwenlocal-ok", in: dir, body: """
        echo started >> '\(count.path)'
        sleep 0.4
        touch '\(ready.path)'
        """)
        let rig = Rig(script: script, readyFile: ready)
        let results = Results()

        rig.ensure("A", into: results)

        // 腳本還在 sleep、ready 檔還沒出現：不可以提前 done
        XCTAssertTrue(waitUntil { self.lines(of: count).count == 1 }, "沒回應時應該執行 up")
        XCTAssertFalse(results.has("A"), "輪詢到回應之前不可 done")
        XCTAssertTrue(waitUntil { results.has("A") }, "回應出現後應 done")
        let a = try XCTUnwrap(results.value("A"))
        XCTAssertNil(a, "成功應 done(nil)")
        XCTAssertEqual(lines(of: count).count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: ready.path))
    }

    // MARK: - ② up 失敗 → 錯誤含 stderr 尾段、進入 60 秒冷卻

    func testUpFailureReturnsStderrTailAndEntersCooldown() throws {
        let dir = try makeTempDir()
        let count = dir.appendingPathComponent("count.txt")
        let script = try writeScript("qwenlocal-fail", in: dir, body: """
        echo run >> '\(count.path)'
        echo 'boom: cannot bind port 8080' >&2
        exit 1
        """)
        let rig = Rig(script: script)
        let results = Results()

        rig.ensure("A", into: results)
        XCTAssertTrue(waitUntil { results.has("A") })
        let err = try XCTUnwrap(try XCTUnwrap(results.value("A")), "失敗應帶錯誤訊息")
        XCTAssertTrue(err.contains("cannot bind port 8080"), "錯誤要含 stderr 尾段，實際：\(err)")
        XCTAssertEqual(lines(of: count).count, 1)

        // 冷卻內再呼叫：同一個錯誤，不再執行腳本（細節見 testCooldown…）
        rig.clock.advance(1)
        rig.ensure("B", into: results)
        XCTAssertTrue(waitUntil { results.has("B") })
        XCTAssertEqual(try XCTUnwrap(results.value("B")), err, "冷卻期內應回同一個錯誤")
        XCTAssertEqual(lines(of: count).count, 1, "冷卻期內不可再執行腳本")
    }

    // MARK: - ③ 輪詢逾時 → 逾時錯誤、整個程序群組被終止（子程序也不在）

    func testTimeoutTerminatesWholeProcessGroup() throws {
        let dir = try makeTempDir()
        let count = dir.appendingPathComponent("count.txt")
        let pidFile = dir.appendingPathComponent("child.pid")
        let script = try writeScript("qwenlocal-hang", in: dir, body: """
        echo started >> '\(count.path)'
        sleep 300 &
        echo $! > '\(pidFile.path)'
        wait
        """)
        try warmUpScript(script.path, [])      // 沒給 up 就在第一行結束
        let rig = Rig(script: script, timeoutSeconds: 1.0)
        let results = Results()

        rig.ensure("A", into: results)
        XCTAssertTrue(waitUntil { FileManager.default.fileExists(atPath: pidFile.path) }, "假腳本應已啟動子程序")
        let childPID = Int32((lines(of: pidFile).first ?? "").trimmingCharacters(in: .whitespaces)) ?? -1
        XCTAssertGreaterThan(childPID, 1)
        XCTAssertTrue(owned.track(childPID))
        XCTAssertTrue(processExists(childPID), "逾時前子程序應還活著")

        XCTAssertTrue(waitUntil(15) { results.has("A") }, "逾時後應 done")
        let err = try XCTUnwrap(try XCTUnwrap(results.value("A")), "逾時應回錯誤")
        XCTAssertFalse(err.isEmpty)
        XCTAssertTrue(waitUntil(5) { !self.processExists(childPID) },
                      "逾時要終止整個程序群組：子程序 \(childPID) 仍存在（kill(pid,0) 沒回 ESRCH）")
    }

    /// 假引擎：跟 Strata 一樣自成 session，啟動它的那一層隨後被砍掉，父程序變成 launchd
    private static func orphaningScript(pidFile: URL, ending: String) -> String {
        """
        /usr/bin/python3 -c '
        import os, subprocess, time
        p = subprocess.Popen(["/bin/sleep", "300"], start_new_session=True)
        open("\(pidFile.path)", "w").write(str(p.pid) + "\\n")
        time.sleep(1.2)
        os._exit(0)
        '
        \(ending)
        """
    }

    // MARK: - ③-2 引擎已脫離父程序：逾時或 up 失敗都要停到它（不然模型一直占記憶體）

    func testTimeoutStopsEngineWhoseParentAlreadyExited() throws {
        let dir = try makeTempDir()
        let pidFile = dir.appendingPathComponent("engine.pid")
        let script = try writeScript("qwenlocal-orphan", in: dir, body: Self.orphaningScript(pidFile: pidFile, ending: "sleep 300"))
        let rig = Rig(script: script, timeoutSeconds: 2.5)
        let results = Results()
        rig.ensure("A", into: results)
        XCTAssertTrue(waitUntil { !self.lines(of: pidFile).isEmpty })
        let engine = try XCTUnwrap(Int32(lines(of: pidFile).first ?? ""))
        XCTAssertTrue(owned.track(engine))
        XCTAssertTrue(waitUntil(20) { results.has("A") })
        XCTAssertTrue(waitUntil(3) { !self.processExists(engine) }, "逾時後引擎 \(engine) 還在")
    }

    /// 探測卡很久時，中間那層在這段時間裡開了引擎就結束：一樣要記到
    func testEngineOrphanedDuringSlowProbeIsStopped() throws {
        let dir = try makeTempDir()
        let pidFile = dir.appendingPathComponent("engine.pid")
        let body = Self.orphaningScript(pidFile: pidFile, ending: "sleep 300").replacingOccurrences(of: "import os, subprocess, time", with: "import os, subprocess, time; time.sleep(1.0)")
            .replacingOccurrences(of: "time.sleep(1.2)", with: "time.sleep(0.6)")
        let script = try writeScript("qwenlocal-slow-probe", in: dir, body: body)
        let rig = Rig(script: script, timeoutSeconds: 2.5, probeDelay: 2.5)
        let results = Results()
        rig.ensure("A", into: results)
        XCTAssertTrue(waitUntil(20) { !self.lines(of: pidFile).isEmpty })
        let engine = try XCTUnwrap(Int32(lines(of: pidFile).first ?? ""))
        XCTAssertTrue(owned.track(engine))
        XCTAssertTrue(waitUntil(30) { results.has("A") })
        XCTAssertTrue(waitUntil(3) { !self.processExists(engine) }, "探測期間脫離的引擎 \(engine) 還在")
    }

    func testFailedUpStopsEngineItLeftBehind() throws {
        let dir = try makeTempDir()
        let pidFile = dir.appendingPathComponent("engine.pid")
        let script = try writeScript("qwenlocal-fail-orphan", in: dir, body: Self.orphaningScript(pidFile: pidFile, ending: "exit 1"))
        let rig = Rig(script: script, timeoutSeconds: 20)
        let results = Results()
        rig.ensure("A", into: results)
        XCTAssertTrue(waitUntil { !self.lines(of: pidFile).isEmpty })
        let engine = try XCTUnwrap(Int32(lines(of: pidFile).first ?? ""))
        XCTAssertTrue(owned.track(engine))
        XCTAssertTrue(waitUntil(20) { results.has("A") })
        XCTAssertTrue(waitUntil(3) { !self.processExists(engine) }, "up 失敗後引擎 \(engine) 還在")
    }

    /// 啟動成功的引擎不能被收掉
    func testSuccessfulStartKeepsEngineRunning() throws {
        let dir = try makeTempDir()
        let pidFile = dir.appendingPathComponent("engine.pid"), ready = dir.appendingPathComponent("ready")
        let script = try writeScript("qwenlocal-good", in: dir, body: Self.orphaningScript(pidFile: pidFile, ending: "touch '\(ready.path)'"))
        let rig = Rig(script: script, timeoutSeconds: 20, readyFile: ready)
        let results = Results()
        rig.ensure("A", into: results)
        XCTAssertTrue(waitUntil { !self.lines(of: pidFile).isEmpty })
        let engine = try XCTUnwrap(Int32(lines(of: pidFile).first ?? ""))
        XCTAssertTrue(owned.track(engine))
        XCTAssertTrue(waitUntil(20) { results.has("A") })
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertTrue(processExists(engine))
    }

    // MARK: - ④ single-flight：同時兩個呼叫者，只啟動一次，兩個都收到結果

    func testSingleFlightRunsScriptOnceForConcurrentCallers() throws {
        let dir = try makeTempDir()
        let count = dir.appendingPathComponent("count.txt")
        let ready = dir.appendingPathComponent("ready")
        let script = try writeScript("qwenlocal-slow", in: dir, body: """
        echo started >> '\(count.path)'
        sleep 0.8
        touch '\(ready.path)'
        """)
        let rig = Rig(script: script, readyFile: ready)
        let results = Results()

        let group = DispatchGroup()
        for label in ["A", "B"] {
            group.enter()
            DispatchQueue.global().async { rig.ensure(label, into: results); group.leave() }
        }
        group.wait()

        XCTAssertTrue(waitUntil(10) { results.has("A") && results.has("B") }, "兩個等待者都應收到結果")
        XCTAssertNil(try XCTUnwrap(results.value("A")))
        XCTAssertNil(try XCTUnwrap(results.value("B")))
        XCTAssertEqual(lines(of: count).count, 1, "假 qwenlocal 只能被呼叫 1 次（single-flight）")
    }

    // MARK: - ⑤ 啟動前探測就有回應 → 完全不呼叫 up

    func testAlreadyRespondingNeverRunsScript() throws {
        let dir = try makeTempDir()
        let count = dir.appendingPathComponent("count.txt")
        let script = try writeScript("qwenlocal-never", in: dir, body: "echo started >> '\(count.path)'")
        let rig = Rig(script: script)
        rig.setProbe(true)
        let results = Results()

        rig.ensure("A", into: results)
        XCTAssertTrue(waitUntil { results.has("A") })
        XCTAssertNil(try XCTUnwrap(results.value("A")))
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertTrue(lines(of: count).isEmpty, "已有回應不可執行 up")
    }

    // MARK: - ⑥ 非預設位址 → 不啟動、回錯誤

    func testNonDefaultAddressesNeverStart() throws {
        let addresses = [
            "http://127.0.0.1:8081/v1",       // 非 8080
            "http://127.0.0.1:8080/v2",       // 非 /v1
            "http://example.com:8080/v1",     // 非 loopback
            "http://127.0.0.1.evil.com:8080/v1",
        ]
        for address in addresses {
            let dir = try makeTempDir()
            let count = dir.appendingPathComponent("count.txt")
            let script = try writeScript("qwenlocal-never", in: dir, body: "echo started >> '\(count.path)'")
            let rig = Rig(baseURL: address, script: script)
            let results = Results()

            rig.ensure("A", into: results)
            XCTAssertTrue(waitUntil { results.has("A") }, "\(address)：應立即回錯誤")
            let err = try XCTUnwrap(results.value("A"))
            XCTAssertNotNil(err, "\(address)：非預設位址要回錯誤，不是成功")
            Thread.sleep(forTimeInterval: 0.2)
            XCTAssertTrue(lines(of: count).isEmpty, "\(address)：不可執行 up")
        }
    }

    // MARK: - ⑦ 取消某個 waiter：它不收到 done；啟動與其他 waiter 不受影響

    func testCancellingOneWaiterOnlyRemovesThatWaiter() throws {
        let dir = try makeTempDir()
        let count = dir.appendingPathComponent("count.txt")
        let ready = dir.appendingPathComponent("ready")
        let script = try writeScript("qwenlocal-slow", in: dir, body: """
        echo started >> '\(count.path)'
        sleep 0.8
        touch '\(ready.path)'
        """)
        let rig = Rig(script: script, readyFile: ready)
        let results = Results()

        let a = rig.ensure("A", into: results)
        rig.ensure("B", into: results)
        rig.cancel(a)

        XCTAssertTrue(waitUntil(10) { results.has("B") }, "沒被取消的 waiter 應照常收到結果")
        XCTAssertNil(try XCTUnwrap(results.value("B")))
        Thread.sleep(forTimeInterval: 0.4)
        XCTAssertFalse(results.has("A"), "被取消的 waiter 不應收到 done")
        XCTAssertEqual(lines(of: count).count, 1, "取消不影響啟動，也不會重複啟動")
        XCTAssertTrue(FileManager.default.fileExists(atPath: ready.path), "啟動要跑完（不殺、不 down）")
    }

    func testCancellingTheOnlyWaiterStillLetsStartupFinish() throws {
        let dir = try makeTempDir()
        let count = dir.appendingPathComponent("count.txt")
        let ready = dir.appendingPathComponent("ready")
        let script = try writeScript("qwenlocal-slow", in: dir, body: """
        echo started >> '\(count.path)'
        sleep 0.6
        touch '\(ready.path)'
        """)
        let rig = Rig(script: script, readyFile: ready)
        let results = Results()

        let a = rig.ensure("A", into: results)
        XCTAssertTrue(waitUntil { self.lines(of: count).count == 1 })
        rig.cancel(a)

        XCTAssertTrue(waitUntil(10) { FileManager.default.fileExists(atPath: ready.path) }, "沒有人等時啟動仍應跑完")
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertFalse(results.has("A"))
    }

    // MARK: - ⑧ 冷卻：失敗後 60 秒內不再執行腳本，過了才可再試（注入時鐘，不真等）

    func testCooldownBlocksRetryUntilSixtySecondsPass() throws {
        let dir = try makeTempDir()
        let count = dir.appendingPathComponent("count.txt")
        let script = try writeScript("qwenlocal-fail", in: dir, body: """
        echo run >> '\(count.path)'
        echo 'boom' >&2
        exit 1
        """)
        let rig = Rig(script: script)
        let results = Results()

        rig.ensure("first", into: results)
        XCTAssertTrue(waitUntil { results.has("first") })
        XCTAssertEqual(lines(of: count).count, 1)

        rig.clock.advance(59)
        rig.ensure("inCooldown", into: results)
        XCTAssertTrue(waitUntil { results.has("inCooldown") })
        XCTAssertNotNil(try XCTUnwrap(results.value("inCooldown")), "冷卻內應回錯誤")
        XCTAssertEqual(lines(of: count).count, 1, "59 秒時仍在冷卻，不可再執行")

        rig.clock.advance(2)    // 共 61 秒
        rig.ensure("afterCooldown", into: results)
        XCTAssertTrue(waitUntil { results.has("afterCooldown") })
        XCTAssertEqual(lines(of: count).count, 2, "過了 60 秒應可再試一次")
    }

    func testSuccessClearsCooldown() throws {
        let dir = try makeTempDir()
        let count = dir.appendingPathComponent("count.txt")
        let ready = dir.appendingPathComponent("ready")
        // 第一次失敗；第二次（由 flag 檔決定）成功
        let flag = dir.appendingPathComponent("succeed-now")
        let script = try writeScript("qwenlocal-flaky", in: dir, body: """
        echo run >> '\(count.path)'
        if [ -f '\(flag.path)' ]; then touch '\(ready.path)'; exit 0; fi
        echo 'boom' >&2
        exit 1
        """)
        let rig = Rig(script: script, readyFile: ready)
        let results = Results()

        rig.ensure("fail", into: results)
        XCTAssertTrue(waitUntil { results.has("fail") })
        XCTAssertNotNil(try XCTUnwrap(results.value("fail")))

        rig.clock.advance(61)
        FileManager.default.createFile(atPath: flag.path, contents: Data())
        rig.ensure("ok", into: results)
        XCTAssertTrue(waitUntil { results.has("ok") })
        XCTAssertNil(try XCTUnwrap(results.value("ok")), "冷卻過後重試成功應 done(nil)")

        // 成功清掉冷卻：之後（已無回應）立刻再呼叫不應被舊冷卻擋住，而是再啟動一次
        try? FileManager.default.removeItem(at: ready)
        try? FileManager.default.removeItem(at: flag)
        rig.ensure("again", into: results)
        XCTAssertTrue(waitUntil { results.has("again") })
        XCTAssertEqual(lines(of: count).count, 3, "成功後冷卻已清除，應能再啟動")
    }

    // MARK: - 冷卻檢查排在探測之後：冷卻期內使用者自己把伺服器開了 → 直接放行並清掉冷卻

    func testServerOpenedByUserDuringCooldownSucceedsWithoutRunningScriptAndClearsCooldown() throws {
        let dir = try makeTempDir()
        let count = dir.appendingPathComponent("count.txt")
        let script = try writeScript("qwenlocal-fail", in: dir, body: """
        echo run >> '\(count.path)'
        echo 'boom' >&2
        exit 1
        """)
        let rig = Rig(script: script)
        let results = Results()

        rig.ensure("fail", into: results)                       // 先失敗，進入冷卻
        XCTAssertTrue(waitUntil { results.has("fail") })
        XCTAssertNotNil(try XCTUnwrap(results.value("fail")))
        XCTAssertEqual(lines(of: count).count, 1)

        rig.clock.advance(5)                                    // 仍在 60 秒冷卻內
        rig.setProbe(true)                                      // 使用者自己把伺服器開了
        rig.ensure("userStarted", into: results)
        XCTAssertTrue(waitUntil { results.has("userStarted") })
        XCTAssertNil(try XCTUnwrap(results.value("userStarted")), "探測有回應應直接成功，不是回冷卻錯誤")
        XCTAssertEqual(lines(of: count).count, 1, "不可執行腳本")

        // 冷卻已被清掉：伺服器又沒回應時（仍在原本 60 秒內）應能再啟動腳本，而不是被舊冷卻擋住
        rig.setProbe(false)
        rig.clock.advance(5)
        rig.ensure("again", into: results)
        XCTAssertTrue(waitUntil { results.has("again") })
        XCTAssertEqual(lines(of: count).count, 2, "冷卻被清掉後應可再啟動（count 應為 2）")
    }

    // MARK: - 初始探測有一次性失敗：重試一次，第二次有回應就不呼叫 up

    func testTransientInitialProbeFailureIsRetriedOnceAndSkipsUp() throws {
        let dir = try makeTempDir()
        let count = dir.appendingPathComponent("count.txt")
        let script = try writeScript("qwenlocal-never", in: dir, body: "echo started >> '\(count.path)'")
        let rig = Rig(script: script)
        rig.setProbeSequence([false, true])
        let results = Results()

        rig.ensure("A", into: results)
        XCTAssertTrue(waitUntil { results.has("A") })
        XCTAssertNil(try XCTUnwrap(results.value("A")), "第二次探測有回應應成功")
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertTrue(lines(of: count).isEmpty, "初始探測重試成功時不可呼叫 up")
        XCTAssertEqual(rig.probeCalls, 2, "初始探測應只重試一次")
    }

    // MARK: - ⑨ 預設位址判定

    func testDefaultStrataAddressDetection() {
        let yes = [
            "http://127.0.0.1:8080/v1",
            "http://127.0.0.1:8080/v1/",
            "http://localhost:8080/v1",
            "http://localhost:8080/v1/",
            "http://[::1]:8080/v1",
            "HTTP://LOCALHOST:8080/v1/",
        ]
        let no = [
            "http://127.0.0.1:8081/v1",
            "http://127.0.0.1:8080/v2",
            "http://127.0.0.1:8080",
            "http://127.0.0.1/v1",
            "http://example.com:8080/v1",
            "http://127.0.0.1.evil.com:8080/v1",
            "http://0.0.0.0:8080/v1",
            "https://127.0.0.1:8080/v1",
            "",
        ]
        for raw in yes { XCTAssertTrue(Rig.isDefault(raw), "應判定為預設 Strata：\(raw)") }
        for raw in no { XCTAssertFalse(Rig.isDefault(raw), "不應判定為預設 Strata：\(raw)") }
    }

    // MARK: - ⑩ 離線時 ExternalModelServer 的清單：持久化／內建 id，status 仍 offline，isDeprecated 為 false

    func testColdStartOfflineUsesBuiltInModelIDWithoutMarkingDeprecated() {
        let suite = temporaryTestSuiteName("launcher-cold")
        suites.append(suite)
        let rig = ModelServerRig(baseURL: "http://127.0.0.1:8080/v1", suite: suite) { _ in .failure("Connection refused") }

        rig.server.refreshSync(isLaunch: true, now: Date(timeIntervalSince1970: 1_800_000_000))

        XCTAssertEqual(rig.server.status, .offline, "離線 status 必須維持 offline（才不會被當成可用）")
        XCTAssertEqual(rig.shownModelIDs, ["qwen4-35b-a3b-custom-qwen4-zhtw"], "從沒成功過且是預設位址：用內建 id")
        XCTAssertFalse(rig.server.isDeprecated("ext:qwen4-35b-a3b-custom-qwen4-zhtw"), "離線不算已下架")
    }

    func testOfflineUsesPersistedLastSuccessfulList() {
        let suite = temporaryTestSuiteName("launcher-persist")
        suites.append(suite)
        let json = #"{"object":"list","data":[{"id":"persisted-model-x","context_length":16384}]}"#

        let online = ModelServerRig(baseURL: "http://127.0.0.1:8080/v1", suite: suite) { _ in
            .success(statusCode: 200, data: Data(json.utf8))
        }
        online.server.refreshSync(isLaunch: true, now: Date(timeIntervalSince1970: 1_800_000_000))
        XCTAssertEqual(online.server.status, .running)

        // 同一個 UserDefaults suite 開一個新的 server（模擬重開 codenv，Strata 沒開）
        let offline = ModelServerRig(baseURL: "http://127.0.0.1:8080/v1", suite: suite) { _ in .failure("Connection refused") }
        offline.server.refreshSync(isLaunch: true, now: Date(timeIntervalSince1970: 1_800_000_100))
        XCTAssertEqual(offline.server.status, .offline)
        XCTAssertEqual(offline.shownModelIDs, ["persisted-model-x"], "離線時用最後一次成功的清單")
        XCTAssertFalse(offline.server.isDeprecated("ext:persisted-model-x"))
        XCTAssertFalse(offline.server.isDeprecated("ext:qwen4-35b-a3b-custom-qwen4-zhtw"), "離線時任何 id 都不算已下架")
    }

    func testOfflineNonDefaultAddressDoesNotInventBuiltInModel() {
        let suite = temporaryTestSuiteName("launcher-nondefault")
        suites.append(suite)
        let rig = ModelServerRig(baseURL: "http://127.0.0.1:8081/v1", suite: suite) { _ in .failure("Connection refused") }

        rig.server.refreshSync(isLaunch: true, now: Date(timeIntervalSince1970: 1_800_000_000))

        XCTAssertEqual(rig.server.status, .offline)
        XCTAssertTrue(rig.shownModelIDs.isEmpty, "非預設位址沒成功過：不憑空顯示內建模型（維持現狀）")
    }

    // MARK: - ⑪ 測試實例沒有注入假執行檔 → 絕不執行真的 qwenlocal

    func testIsolatedTestInstanceWithoutInjectedExecutableNeverRunsRealQwenlocal() throws {
        let rig = Rig(script: nil, isolatedTestInstance: true)
        let results = Results()

        rig.ensure("A", into: results)
        XCTAssertTrue(waitUntil { results.has("A") })
        let err = try XCTUnwrap(try XCTUnwrap(results.value("A")), "測試實例沒有假執行檔應回錯誤")
        XCTAssertTrue(err.contains("測試"), "錯誤要說明是測試實例不啟動，實際：\(err)")
    }
}
