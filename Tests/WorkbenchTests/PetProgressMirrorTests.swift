import XCTest
import Combine
import CoreFoundation
@testable import Workbench

final class PetProgressMirrorTests: XCTestCase {
    private final class LogBox {
        var entries: [(String, String)] = []
    }

    private final class FakeClock: PetProgressClock {
        var monotonic: TimeInterval
        var wall: TimeInterval

        init(monotonic: TimeInterval = 1_000.0, wall: TimeInterval = 1_700_000_000.0) {
            self.monotonic = monotonic
            self.wall = wall
        }

        func monotonicSeconds() -> TimeInterval { monotonic }
        func wallSeconds() -> TimeInterval { wall }

        func advance(by seconds: TimeInterval) {
            monotonic += seconds
            wall += seconds
        }

        /// 模擬系統牆鐘被手動前後調整（單調時鐘不變）。
        func shiftWallOnly(by seconds: TimeInterval) {
            wall += seconds
        }
    }

    private final class FakeNotificationSource: PetProgressNotificationSource {
        private final class Token {
            let id: UUID
            init(_ id: UUID) { self.id = id }
        }
        private(set) var subscribedNames: [String] = []
        private var handlers: [UUID: (String, ([AnyHashable: Any]) -> Void)] = [:]

        func subscribe(name: String, handler: @escaping ([AnyHashable: Any]) -> Void) -> AnyObject {
            let id = UUID()
            subscribedNames.append(name)
            handlers[id] = (name, handler)
            return Token(id)
        }

        func unsubscribe(_ token: AnyObject) {
            if let t = token as? Token {
                handlers.removeValue(forKey: t.id)
            }
        }

        func post(name: String? = nil, userInfo: [AnyHashable: Any]) {
            for (_, entry) in handlers {
                if name == nil || entry.0 == name {
                    entry.1(userInfo)
                }
            }
        }
    }

    private func makeMirror(
        clock: FakeClock = FakeClock(),
        source: FakeNotificationSource = FakeNotificationSource(),
        name: String = "test.pet.progress",
        throttleInterval: TimeInterval = 0,
        logBox: LogBox? = nil
    ) -> PetProgressMirror {
        PetProgressMirror(
            notificationName: name,
            source: source,
            clock: clock,
            throttleInterval: throttleInterval,
            timerInterval: 60, // 單元測試由假時鐘與 sweepNow() 驅動，避免真實計時器競態
            logSink: { cat, msg in
                logBox?.entries.append((cat, msg))
            }
        )
    }

    // MARK: - 啟動入口主動訂閱（審查第 2 條）

    func testStartAtLaunchEstablishesSubscriptionOutsideUnitTests() {
        let source = FakeNotificationSource()
        var activateCalls = 0

        // 單元測試模式（isUnitTest = true）不應啟動訂閱
        let skipped = PetProgressMirror.startAtLaunch(isUnitTest: true) {
            activateCalls += 1
            return self.makeMirror(source: source, name: "test.launch.channel")
        }
        XCTAssertNil(skipped)
        XCTAssertEqual(activateCalls, 0)
        XCTAssertTrue(source.subscribedNames.isEmpty)

        // 非測試啟動模式（isUnitTest = false）應觸碰並建立訂閱，即使尚未打開視窗分頁也能收 start
        let activated = PetProgressMirror.startAtLaunch(isUnitTest: false) {
            activateCalls += 1
            return self.makeMirror(source: source, name: "test.launch.channel")
        }
        XCTAssertNotNil(activated)
        XCTAssertEqual(activateCalls, 1)
        XCTAssertEqual(source.subscribedNames, ["test.launch.channel"])
        XCTAssertEqual(activated?.isSubscribed, true)

        source.post(name: "test.launch.channel", userInfo: ["cmd": "start", "id": "early-start", "label": "開機即發"])
        XCTAssertEqual(activated?.tasks.map(\.id), ["early-start"])
    }

    /// 第 3 輪審查 A2：`PetProgressMirror.shared` 單例同一性與重複呼叫 `startAtLaunch` 不重複建立訂閱。
    func testSharedSingletonIdentityAndStartAtLaunchIdempotency() throws {
        // 單元測試環境下 shared 會使用 NoopPetProgressNotificationSource，不觸碰系統 DistributedNotificationCenter
        _ = try XCTUnwrap(ClaudeTestRoots.unitRoot, "單元測試應具備 unitRoot 以確保 shared 使用靜默通知來源")

        let shared1 = PetProgressMirror.shared
        let shared2 = PetProgressMirror.shared
        XCTAssertTrue(shared1 === shared2, "連續取兩次 PetProgressMirror.shared 應為同一實例")
        XCTAssertTrue(shared1.isSubscribed)

        let launch1 = PetProgressMirror.startAtLaunch(isUnitTest: false)
        let launch2 = PetProgressMirror.startAtLaunch(isUnitTest: false)
        XCTAssertTrue(launch1 === shared1, "startAtLaunch(isUnitTest: false) 預設應啟用 shared 單例")
        XCTAssertTrue(launch1 === launch2, "連續呼叫兩次 startAtLaunch 應回傳同一單例")

        // 以單次初始化閉包（對應 static let shared 語意）搭配注入來源，確認重複 startAtLaunch 只建立一次訂閱、每則通知只處理一次
        let source = FakeNotificationSource()
        var factoryBuildCount = 0
        var singletonBox: PetProgressMirror?
        let activateSingleton: () -> PetProgressMirror = {
            if let existing = singletonBox { return existing }
            factoryBuildCount += 1
            let created = self.makeMirror(source: source, name: "test.singleton.channel", throttleInterval: 0)
            singletonBox = created
            return created
        }

        let injected1 = try XCTUnwrap(PetProgressMirror.startAtLaunch(isUnitTest: false, activate: activateSingleton))
        let injected2 = try XCTUnwrap(PetProgressMirror.startAtLaunch(isUnitTest: false, activate: activateSingleton))
        XCTAssertTrue(injected1 === injected2)
        XCTAssertEqual(factoryBuildCount, 1)
        XCTAssertEqual(source.subscribedNames, ["test.singleton.channel"], "訂閱來源只能建立一次")

        var publishCount = 0
        let cancellable = injected1.objectWillChange.sink { _ in publishCount += 1 }
        defer { cancellable.cancel() }

        source.post(name: "test.singleton.channel", userInfo: ["cmd": "start", "id": "once-job", "label": "單次處理"])
        XCTAssertEqual(publishCount, 1, "同一則通知只能處理並發布一次，不可因重複 startAtLaunch 而雙重處理")
        XCTAssertEqual(injected1.tasks.map(\.id), ["once-job"])
    }

    /// 第 2 輪審查第 8 條：靜態檢查 main.swift 的 `applicationDidFinishLaunching` 確實呼叫 `PetProgressMirror.startAtLaunch()`。
    func testMainLaunchPathCallsPetProgressMirrorStartAtLaunch() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let mainURL = repoRoot.appendingPathComponent("Sources/Workbench/main.swift")
        let source = try String(contentsOf: mainURL, encoding: .utf8)
        let lines = source.components(separatedBy: "\n")
        guard let startIdx = lines.firstIndex(where: { $0.contains("func applicationDidFinishLaunching(") }) else {
            return XCTFail("找不到 applicationDidFinishLaunching")
        }
        let indent = lines[startIdx].prefix { $0 == " " || $0 == "\t" }.count
        var endIdx = lines.count
        for idx in (startIdx + 1)..<lines.count {
            let line = lines[idx]
            let trimmed = line.drop { $0 == " " || $0 == "\t" }
            if trimmed.isEmpty || trimmed.hasPrefix("//") { continue }
            let curIndent = line.count - trimmed.count
            if curIndent == indent && trimmed.hasPrefix("}") {
                endIdx = idx
                break
            }
        }
        let bodyLines = lines[(startIdx + 1)..<endIdx]
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.hasPrefix("//") }
        XCTAssertTrue(
            bodyLines.contains(where: { $0.contains("PetProgressMirror.startAtLaunch()") }),
            "AppDelegate.applicationDidFinishLaunching 必須呼叫 PetProgressMirror.startAtLaunch()"
        )
    }

    // MARK: - §8.1 生命週期、逾時、計時器與節流

    func testLifecycleStartUpdateHeartbeatDoneRemovesAfter3Seconds() {
        let clock = FakeClock()
        let source = FakeNotificationSource()
        let mirror = makeMirror(clock: clock, source: source)

        XCTAssertFalse(mirror.isTimerRunning, "沒有列時計時器不應啟動")

        source.post(userInfo: ["cmd": "start", "id": "job-1", "label": "索引建置", "total": 100])
        XCTAssertEqual(mirror.tasks.count, 1)
        XCTAssertTrue(mirror.isTimerRunning, "有列時計時器應啟動")
        XCTAssertEqual(mirror.tasks[0].label, "索引建置")
        XCTAssertEqual(mirror.tasks[0].total, 100)
        XCTAssertNil(mirror.tasks[0].done)

        clock.advance(by: 10)
        source.post(userInfo: ["cmd": "update", "id": "job-1", "done": 40, "total": 100])
        XCTAssertEqual(mirror.tasks[0].done, 40)

        clock.advance(by: 5)
        source.post(userInfo: ["cmd": "heartbeat", "id": "job-1"])
        XCTAssertEqual(mirror.lastSeenAtMono(for: "job-1"), clock.monotonicSeconds())
        XCTAssertEqual(mirror.tasks[0].done, 40)

        clock.advance(by: 5)
        source.post(userInfo: ["cmd": "done", "id": "job-1"])
        XCTAssertEqual(mirror.tasks.count, 1)
        XCTAssertTrue(mirror.tasks[0].isDone)
        XCTAssertEqual(mirror.tasks[0].done, 100)
        XCTAssertEqual(mirror.displaySnapshots[0].statusText, "100/100")
        XCTAssertEqual(mirror.displaySnapshots[0].ratio, 1.0)

        // 未滿 3 秒仍在（2.9375s）
        clock.advance(by: 2.9375)
        mirror.sweepNow()
        XCTAssertEqual(mirror.tasks.count, 1)

        // 精確滿 3.0 秒移除，計時器停止
        clock.advance(by: 0.0625)
        mirror.sweepNow()
        XCTAssertTrue(mirror.tasks.isEmpty)
        XCTAssertFalse(mirror.isTimerRunning, "清空列後計時器應停止")
    }

    func testDoneRemovalExact3SecondsBoundary() {
        let clock = FakeClock(monotonic: 500.0)
        let source = FakeNotificationSource()
        let mirror = makeMirror(clock: clock, source: source)

        source.post(userInfo: ["cmd": "start", "id": "done-edge", "label": "邊界"])
        source.post(userInfo: ["cmd": "done", "id": "done-edge"])

        // 經過 2.9375 秒（< 3.0）：仍保留
        clock.advance(by: 2.9375)
        mirror.sweepNow()
        XCTAssertEqual(mirror.tasks.map(\.id), ["done-edge"])

        // 再經過 0.0625 秒（精確 == 3.0）：移除
        clock.advance(by: 0.0625)
        mirror.sweepNow()
        XCTAssertTrue(mirror.tasks.isEmpty)
    }

    func testCancelRemovesImmediatelyAndBlocksSubsequentUpdates() {
        let clock = FakeClock()
        let source = FakeNotificationSource()
        let mirror = makeMirror(clock: clock, source: source)

        source.post(userInfo: ["cmd": "start", "id": "job-c", "label": "下載"])
        XCTAssertEqual(mirror.tasks.count, 1)

        clock.advance(by: 2)
        source.post(userInfo: ["cmd": "cancel", "id": "job-c"])
        XCTAssertTrue(mirror.tasks.isEmpty)
        XCTAssertFalse(mirror.isTimerRunning)

        // 已結束表內的 id 後續 update / heartbeat（含帶 total）一律忽略
        clock.advance(by: 5)
        source.post(userInfo: ["cmd": "update", "id": "job-c", "done": 1, "total": 10])
        source.post(userInfo: ["cmd": "update", "id": "job-c", "heartbeat": true, "done": 2, "total": 10])
        XCTAssertTrue(mirror.tasks.isEmpty)
    }

    func testIdleTimeoutRemovalRespectsMaxOf600OrDoubleEtaAndDoesNotMarkFinished() {
        let clock = FakeClock()
        let source = FakeNotificationSource()
        let mirror = makeMirror(clock: clock, source: source)

        // 無 eta → 預設 600 秒逾時；有 eta = 400 → 800 秒逾時；eta = 100 → max(600, 200) = 600 秒逾時
        source.post(userInfo: ["cmd": "start", "id": "no-eta"])
        source.post(userInfo: ["cmd": "start", "id": "short-eta", "eta": 100])
        source.post(userInfo: ["cmd": "start", "id": "long-eta", "eta": 400])
        XCTAssertEqual(mirror.tasks.count, 3)

        clock.advance(by: 599)
        mirror.sweepNow()
        XCTAssertEqual(mirror.tasks.count, 3)

        clock.advance(by: 1) // t = 600
        mirror.sweepNow()
        XCTAssertEqual(mirror.tasks.map(\.id), ["long-eta"])

        clock.advance(by: 199) // t = 799
        mirror.sweepNow()
        XCTAssertEqual(mirror.tasks.map(\.id), ["long-eta"])

        clock.advance(by: 1) // t = 800
        mirror.sweepNow()
        XCTAssertTrue(mirror.tasks.isEmpty)

        // 逾時移除不進已結束表：再收到帶 total 的 heartbeat 可以接手重建
        source.post(userInfo: ["cmd": "update", "id": "no-eta", "heartbeat": true, "done": 3, "total": 10])
        XCTAssertEqual(mirror.tasks.map(\.id), ["no-eta"])
    }

    func testSweepWithoutMutationDoesNotPublishObjectWillChange() {
        let clock = FakeClock()
        let source = FakeNotificationSource()
        let mirror = makeMirror(clock: clock, source: source)

        source.post(userInfo: ["cmd": "start", "id": "steady", "label": "長任務", "eta": 120])

        var publishCount = 0
        let cancellable = mirror.objectWillChange.sink { _ in
            publishCount += 1
        }
        defer { cancellable.cancel() }

        // 推進時間並多次 sweep（未逾時、無內容變更）：不應發送 objectWillChange
        for _ in 0..<10 {
            clock.advance(by: 5)
            mirror.sweepNow()
        }
        XCTAssertEqual(publishCount, 0, "沒有列集合或內容變動時 sweep 不應觸發 objectWillChange")
        // 但透過目前單調時鐘讀取顯示快照仍反映已跑 50 秒
        XCTAssertEqual(mirror.displaySnapshots[0].statusText, L("50s／2m"))

        // 推進到逾時（總計 600 秒）才觸發移除與 1 次發布
        clock.advance(by: 550)
        mirror.sweepNow()
        XCTAssertEqual(publishCount, 1)
        XCTAssertTrue(mirror.tasks.isEmpty)
    }

    func testMonotonicClockIgnoresWallClockJumps() {
        let clock = FakeClock(monotonic: 2_000.0, wall: 1_700_000_000.0)
        let source = FakeNotificationSource()
        let mirror = makeMirror(clock: clock, source: source)

        source.post(userInfo: ["cmd": "start", "id": "run-1", "label": "持續中", "eta": 60])
        source.post(userInfo: ["cmd": "start", "id": "done-1", "label": "剛打勾"])
        source.post(userInfo: ["cmd": "done", "id": "done-1"])
        source.post(userInfo: ["cmd": "cancel", "id": "fin-1"])

        // 牆鐘往前大跳 100,000 秒，單調時鐘不動：所有列與已結束表都不受影響
        clock.shiftWallOnly(by: 100_000)
        mirror.sweepNow()
        XCTAssertEqual(mirror.tasks.map(\.id), ["run-1", "done-1"])
        XCTAssertEqual(mirror.displaySnapshots[0].statusText, L("0s／1m"))
        XCTAssertFalse(mirror.displaySnapshots[0].isOverdue)

        // 已結束表仍有效擋住更新
        source.post(userInfo: ["cmd": "update", "id": "fin-1", "heartbeat": true, "done": 1, "total": 10])
        XCTAssertNil(mirror.tasks.first(where: { $0.id == "fin-1" }))

        // 牆鐘再往回大跳 200,000 秒，單調時鐘推進 3 秒後 done-1 照常準時移除
        clock.shiftWallOnly(by: -200_000)
        clock.monotonic += 3.0
        mirror.sweepNow()
        XCTAssertEqual(mirror.tasks.map(\.id), ["run-1"])
        XCTAssertEqual(mirror.displaySnapshots[0].statusText, L("3s／1m"))

        // TimelineView 換算對極端牆鐘差也有 ±1 秒夾限，不會把已跑時間拉歪
        let futureDate = Date(timeIntervalSince1970: clock.wall + 50_000)
        let mappedMono = mirror.monotonicSeconds(forTimelineDate: futureDate)
        XCTAssertEqual(mappedMono, clock.monotonic + 1.0, accuracy: 1e-9)
    }

    func testThrottleCoalescesMultipleNotificationsWithinSameSecond() {
        let clock = FakeClock()
        let source = FakeNotificationSource()
        let mirror = makeMirror(clock: clock, source: source, throttleInterval: 1.0)
        var changeCount = 0
        let cancellable = mirror.$tasks.dropFirst().sink { _ in changeCount += 1 }
        defer { cancellable.cancel() }

        // 第 1 則立即發布，同秒內後續 10 則合併成一次延後發布
        source.post(userInfo: ["cmd": "start", "id": "t-1", "total": 100])
        for i in 1...10 {
            clock.advance(by: 0.05)
            source.post(userInfo: ["cmd": "update", "id": "t-1", "done": i, "total": 100])
        }
        XCTAssertEqual(changeCount, 1, "同一秒內多筆更新應合併，不應立刻連發 11 次重繪")

        // flush 後一次反映最新進度
        mirror.flushPendingPublish()
        XCTAssertEqual(changeCount, 2)
        XCTAssertEqual(mirror.tasks.first?.done, 10)
    }

    /// 第 2 輪審查第 7c 條＋第 3 輪 A4：驗證真實 `DispatchQueue.main.asyncAfter` 延遲發布路徑確實觸發。
    /// 使用 `FakeClock` 確保連續 4 則同步通知穩定落在同一節流視窗內（不因機器卡頓意外跨窗），
    /// 同時走真實 `DispatchQueue.main.asyncAfter(deadline: .now() + 0.08)` 且放寬等待逾時，不手動 flush。
    func testThrottleRealAsyncAfterDeliversCoalescedUpdate() {
        let clock = FakeClock(monotonic: 1_000.0)
        let source = FakeNotificationSource()
        let mirror = PetProgressMirror(
            notificationName: "test.real.throttle",
            source: source,
            clock: clock,
            throttleInterval: 0.08,
            timerInterval: 60,
            logSink: { _, _ in }
        )

        var publishCount = 0
        let delayedDelivered = expectation(description: "節流排程的 asyncAfter 應自動發布合併後的最新進度")
        let cancellable = mirror.$tasks.dropFirst().sink { tasks in
            publishCount += 1
            if tasks.first?.done == 3 {
                delayedDelivered.fulfill()
            }
        }
        defer { cancellable.cancel() }

        // 第 1 則立即發布，同視窗內後續 3 則不手動 flush，交給真實 asyncAfter 觸發
        source.post(userInfo: ["cmd": "start", "id": "async-t", "total": 100])
        clock.advance(by: 0.01)
        source.post(userInfo: ["cmd": "update", "id": "async-t", "done": 1, "total": 100])
        clock.advance(by: 0.01)
        source.post(userInfo: ["cmd": "update", "id": "async-t", "done": 2, "total": 100])
        clock.advance(by: 0.01)
        source.post(userInfo: ["cmd": "update", "id": "async-t", "done": 3, "total": 100])

        XCTAssertEqual(publishCount, 1, "同節流視窗內的後續更新應暫緩，不應立即同步發布")
        XCTAssertNil(mirror.tasks.first?.done, "延遲發布前畫面快照仍維持第 1 次發布狀態")

        wait(for: [delayedDelivered], timeout: 3.0)
        XCTAssertEqual(publishCount, 2, "3 筆同視窗更新應合併為 1 次延遲發布")
        XCTAssertEqual(mirror.tasks.first?.done, 3)
    }

    /// 第 3 輪審查 A1：`hasSameDisplayFields` 逐欄位變更皆觸發發布，僅 `lastSeenAtMono` 變動不發布。
    func testHasSameDisplayFieldsPublishesForEachDisplayFieldAndSkipsLastSeenOnly() throws {
        let clock = FakeClock(monotonic: 2_000.0, wall: 1_700_000_000.0)
        let source = FakeNotificationSource()
        let mirror = makeMirror(clock: clock, source: source, throttleInterval: 0)

        // 先透過中途接手 heartbeat 建立任務（刻意不帶 started，以便稍後測 startedAtMono 補值路徑）
        source.post(userInfo: [
            "cmd": "update",
            "id": "field-job",
            "heartbeat": NSNumber(booleanLiteral: true),
            "label": "初始標籤",
            "eta": 120.0,
            "total": 100,
            "done": 10,
            "claude_pid": 1001,
        ])
        let initial = try XCTUnwrap(mirror.tasks.first(where: { $0.id == "field-job" }))
        XCTAssertEqual(initial.label, "初始標籤")
        XCTAssertEqual(initial.eta, 120.0)
        XCTAssertEqual(initial.total, 100)
        XCTAssertEqual(initial.done, 10)
        XCTAssertEqual(initial.claudePID, 1001)
        XCTAssertNil(initial.startedAtMono)
        XCTAssertNil(initial.finishedAtMono)

        var objectWillChangeCount = 0
        var tasksPublishCount = 0
        let c1 = mirror.objectWillChange.sink { _ in objectWillChangeCount += 1 }
        let c2 = mirror.$tasks.dropFirst().sink { _ in tasksPublishCount += 1 }
        defer { c1.cancel(); c2.cancel() }

        // 0. 僅 lastSeenAtMono 變動（heartbeat 與無欄位變更的 update）：不應發布
        clock.advance(by: 5)
        source.post(userInfo: ["cmd": "heartbeat", "id": "field-job"])
        clock.advance(by: 5)
        source.post(userInfo: ["cmd": "update", "id": "field-job"])
        XCTAssertEqual(objectWillChangeCount, 0, "僅 lastSeenAtMono 變動不應觸發 objectWillChange")
        XCTAssertEqual(tasksPublishCount, 0, "僅 lastSeenAtMono 變動不應發布 tasks")
        XCTAssertEqual(mirror.lastSeenAtMono(for: "field-job"), clock.monotonicSeconds())

        var expectedPublishes = 0
        func assertOneMorePublish(_ field: String) throws -> PetProgressTask {
            expectedPublishes += 1
            XCTAssertEqual(objectWillChangeCount, expectedPublishes, "只改 \(field) 時 objectWillChange 應 +1")
            XCTAssertEqual(tasksPublishCount, expectedPublishes, "只改 \(field) 時 $tasks 發布應 +1")
            return try XCTUnwrap(mirror.tasks.first(where: { $0.id == "field-job" }))
        }

        // 1. 只改 label
        clock.advance(by: 1)
        source.post(userInfo: ["cmd": "update", "id": "field-job", "label": "更新標籤"])
        let afterLabel = try assertOneMorePublish("label")
        XCTAssertEqual(afterLabel.label, "更新標籤")
        XCTAssertEqual(afterLabel.eta, 120.0)
        XCTAssertEqual(afterLabel.total, 100)
        XCTAssertEqual(afterLabel.done, 10)
        XCTAssertEqual(afterLabel.claudePID, 1001)
        XCTAssertNil(afterLabel.startedAtMono)
        XCTAssertNil(afterLabel.finishedAtMono)

        // 2. 只改 eta
        clock.advance(by: 1)
        source.post(userInfo: ["cmd": "update", "id": "field-job", "eta": 240.0])
        let afterEta = try assertOneMorePublish("eta")
        XCTAssertEqual(afterEta.eta, 240.0)
        XCTAssertEqual(afterEta.label, "更新標籤")

        // 3. 只改 total
        clock.advance(by: 1)
        source.post(userInfo: ["cmd": "update", "id": "field-job", "total": 200])
        let afterTotal = try assertOneMorePublish("total")
        XCTAssertEqual(afterTotal.total, 200)
        XCTAssertEqual(afterTotal.done, 10)

        // 4. 只改 done
        clock.advance(by: 1)
        source.post(userInfo: ["cmd": "update", "id": "field-job", "done": 25])
        let afterDone = try assertOneMorePublish("done")
        XCTAssertEqual(afterDone.done, 25)
        XCTAssertEqual(afterDone.total, 200)

        // 5. 只改 claudePID
        clock.advance(by: 1)
        source.post(userInfo: ["cmd": "update", "id": "field-job", "claude_pid": 2002])
        let afterPID = try assertOneMorePublish("claudePID")
        XCTAssertEqual(afterPID.claudePID, 2002)

        // 6. 只改 startedAtMono（中途接手列補 started 的路徑）
        clock.advance(by: 1)
        let startedUnix = clock.wallSeconds() - 30
        source.post(userInfo: ["cmd": "update", "id": "field-job", "started": startedUnix])
        let afterStarted = try assertOneMorePublish("startedAtMono")
        XCTAssertEqual(afterStarted.startedAtMono ?? -1, clock.monotonicSeconds() - 30, accuracy: 1e-9)

        // 7. 只改 finishedAtMono：先讓 done == total，再送 done 指令，確保只有 finishedAtMono 改變
        clock.advance(by: 1)
        source.post(userInfo: ["cmd": "update", "id": "field-job", "done": 200])
        _ = try assertOneMorePublish("done對齊total")

        clock.advance(by: 1)
        let finishMono = clock.monotonicSeconds()
        source.post(userInfo: ["cmd": "done", "id": "field-job"])
        let afterFinished = try assertOneMorePublish("finishedAtMono")
        XCTAssertEqual(afterFinished.finishedAtMono, finishMono)
        XCTAssertEqual(afterFinished.done, 200)
        XCTAssertEqual(afterFinished.total, 200)

        // 結構體級逐欄位直接核對 hasSameDisplayFields
        var copy = afterFinished
        copy.lastSeenAtMono += 999
        XCTAssertTrue(afterFinished.hasSameDisplayFields(as: copy), "僅 lastSeenAtMono 不同時 hasSameDisplayFields 應回 true")

        var diffLabel = afterFinished; diffLabel.label = "別的"; XCTAssertFalse(afterFinished.hasSameDisplayFields(as: diffLabel))
        var diffEta = afterFinished; diffEta.eta = 999; XCTAssertFalse(afterFinished.hasSameDisplayFields(as: diffEta))
        var diffTotal = afterFinished; diffTotal.total = 999; XCTAssertFalse(afterFinished.hasSameDisplayFields(as: diffTotal))
        var diffDone = afterFinished; diffDone.done = 1; XCTAssertFalse(afterFinished.hasSameDisplayFields(as: diffDone))
        var diffPID = afterFinished; diffPID.claudePID = 9999; XCTAssertFalse(afterFinished.hasSameDisplayFields(as: diffPID))
        var diffStarted = afterFinished; diffStarted.startedAtMono = nil; XCTAssertFalse(afterFinished.hasSameDisplayFields(as: diffStarted))
        var diffFinished = afterFinished; diffFinished.finishedAtMono = nil; XCTAssertFalse(afterFinished.hasSameDisplayFields(as: diffFinished))
    }

    /// 第 2 輪審查第 3 條：僅更新內部 `lastSeenAtMono` 的相同進度心跳不得觸發 `objectWillChange`，但仍須刷新逾時計時；進度改變時仍發布。
    func testUnchangedHeartbeatDoesNotPublishObjectWillChangeButRefreshesTimeout() {
        let clock = FakeClock()
        let source = FakeNotificationSource()
        let mirror = makeMirror(clock: clock, source: source, throttleInterval: 0.05)

        source.post(userInfo: ["cmd": "start", "id": "hb-quiet", "label": "讀文", "total": 100])
        clock.advance(by: 1)
        source.post(userInfo: ["cmd": "update", "id": "hb-quiet", "done": 40, "total": 100])
        mirror.flushPendingPublish()
        XCTAssertEqual(mirror.tasks.first?.done, 40)

        var objectWillChangeCount = 0
        let cancellable = mirror.objectWillChange.sink { _ in
            objectWillChangeCount += 1
        }
        defer { cancellable.cancel() }

        // 連送多次相同進度的純 heartbeat 與 update(heartbeat: true)
        for _ in 0..<5 {
            clock.advance(by: 5)
            source.post(userInfo: ["cmd": "heartbeat", "id": "hb-quiet"])
            clock.advance(by: 5)
            source.post(userInfo: ["cmd": "update", "id": "hb-quiet", "heartbeat": true, "done": 40, "total": 100])
        }

        // 等待超過真實節流延遲，確認完全沒有排程或觸發 objectWillChange
        let afterDelay = expectation(description: "經過節流延遲後確認未發布")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            afterDelay.fulfill()
        }
        wait(for: [afterDelay], timeout: 1.0)
        XCTAssertEqual(objectWillChangeCount, 0, "只有 lastSeenAtMono 變動的心跳不應觸發 objectWillChange")
        XCTAssertEqual(mirror.lastSeenAtMono(for: "hb-quiet"), clock.monotonicSeconds(), "內部 lastSeenAtMono 仍須更新")

        // 驗證內部 lastSeenAtMono 確實重置了 600 秒逾時（距最後 update 已 640s，但距最後心跳僅 590s）
        clock.advance(by: 590)
        mirror.sweepNow()
        XCTAssertEqual(mirror.tasks.map(\.id), ["hb-quiet"])
        XCTAssertEqual(objectWillChangeCount, 0)

        // 當進度實際改變時，仍會正常發布
        clock.advance(by: 5)
        source.post(userInfo: ["cmd": "update", "id": "hb-quiet", "heartbeat": true, "done": 41, "total": 100])
        XCTAssertEqual(objectWillChangeCount, 1, "進度改變時必須觸發 objectWillChange")
        XCTAssertEqual(mirror.tasks.first?.done, 41)
    }

    func testBackgroundThreadCallbackSwitchesToMainThread() {
        let clock = FakeClock()
        let source = FakeNotificationSource()
        let mirror = makeMirror(clock: clock, source: source)
        let received = expectation(description: "背景執行緒通知切回主執行緒更新")

        let cancellable = mirror.$tasks.dropFirst().sink { tasks in
            XCTAssertTrue(Thread.isMainThread)
            if tasks.first?.id == "bg-thread-job" {
                received.fulfill()
            }
        }
        defer { cancellable.cancel() }

        DispatchQueue.global(qos: .userInitiated).async {
            source.post(userInfo: ["cmd": "start", "id": "bg-thread-job", "label": "背景通知"])
        }

        wait(for: [received], timeout: 2.0)
        XCTAssertEqual(mirror.tasks.first?.label, "背景通知")
    }

    func testNotificationNameOverrideByEnvironment() {
        XCTAssertEqual(
            PetProgressStateMachine.resolvedNotificationName(environment: [:]),
            "com.local.desktoppet.progress"
        )
        XCTAssertEqual(
            PetProgressStateMachine.resolvedNotificationName(environment: ["CODENV_PET_PROGRESS_NAME": "  "]),
            "com.local.desktoppet.progress"
        )
        XCTAssertEqual(
            PetProgressStateMachine.resolvedNotificationName(environment: ["CODENV_PET_PROGRESS_NAME": "custom.pet.channel"]),
            "custom.pet.channel"
        )
    }

    // MARK: - §8.1 顯示快照：total / eta / 兩者皆無（含測試補強 f）

    func testDisplayWithTotalCapsRatioAt99PercentAndNeverMarksOverdue() {
        let clock = FakeClock()
        let source = FakeNotificationSource()
        let mirror = makeMirror(clock: clock, source: source)

        source.post(userInfo: ["cmd": "start", "id": "tot", "label": "評測", "total": 10, "eta": 5])
        clock.advance(by: 30) // 遠超過 eta，但有 total 不標逾時
        source.post(userInfo: ["cmd": "update", "id": "tot", "done": 15, "total": 10]) // done > total 夾至 10

        let snap = mirror.displaySnapshots[0]
        XCTAssertEqual(snap.statusText, "10/10")
        XCTAssertEqual(snap.ratio ?? -1, 0.99, accuracy: 1e-9)
        XCTAssertFalse(snap.isOverdue)
        XCTAssertFalse(snap.isDone)

        source.post(userInfo: ["cmd": "done", "id": "tot"])
        let doneSnap = mirror.displaySnapshots[0]
        XCTAssertTrue(doneSnap.isDone)
        XCTAssertEqual(doneSnap.statusText, "10/10")
        XCTAssertEqual(doneSnap.ratio ?? -1, 1.0, accuracy: 1e-9)
        XCTAssertFalse(doneSnap.isOverdue)
    }

    /// 第 2 輪審查第 4 條：收到 done 時，有 total 顯示 total/total（而非最後一次未完成數字）；無 total 顯示已完成狀態。
    func testDoneSnapshotShowsTotalOverTotalAndFinishedStateWithoutTotal() {
        let clock = FakeClock()
        let source = FakeNotificationSource()
        let mirror = makeMirror(clock: clock, source: source)

        // 1. 有 total：start 100 -> update 40 -> done => 100/100 + ratio 1.0 + isDone true
        source.post(userInfo: ["cmd": "start", "id": "done-tot", "label": "建索引", "total": 100])
        clock.advance(by: 12)
        source.post(userInfo: ["cmd": "update", "id": "done-tot", "done": 40, "total": 100])
        XCTAssertEqual(mirror.displaySnapshots.first(where: { $0.id == "done-tot" })?.statusText, "40/100")

        clock.advance(by: 8)
        source.post(userInfo: ["cmd": "done", "id": "done-tot"])
        let totDone = mirror.displaySnapshots.first(where: { $0.id == "done-tot" })
        XCTAssertEqual(totDone?.isDone, true)
        XCTAssertEqual(totDone?.statusText, "100/100")
        XCTAssertEqual(totDone?.ratio ?? -1, 1.0, accuracy: 1e-9)
        XCTAssertEqual(totDone?.isOverdue, false)
        XCTAssertEqual(mirror.tasks.first(where: { $0.id == "done-tot" })?.done, 100)

        // 2. 無 total、有 eta（即使完成前已逾時）：done 後不再標逾時，ratio 為 1.0，顯示完成時刻的已跑／預計
        source.post(userInfo: ["cmd": "start", "id": "done-eta", "label": "編譯", "eta": 60])
        clock.advance(by: 75)
        XCTAssertEqual(mirror.displaySnapshots.first(where: { $0.id == "done-eta" })?.isOverdue, true)
        source.post(userInfo: ["cmd": "done", "id": "done-eta"])
        let etaDone = mirror.displaySnapshots.first(where: { $0.id == "done-eta" })
        XCTAssertEqual(etaDone?.isDone, true)
        XCTAssertEqual(etaDone?.statusText, L("1m 15s／1m"))
        XCTAssertEqual(etaDone?.ratio ?? -1, 1.0, accuracy: 1e-9)
        XCTAssertEqual(etaDone?.isOverdue, false)

        // 3. 無 total、無 eta（即便先前收到 done 數字）：done 後僅顯示已完成狀態與已跑時間，無進度條
        source.post(userInfo: ["cmd": "start", "id": "done-plain", "label": "整理"])
        source.post(userInfo: ["cmd": "update", "id": "done-plain", "done": 40])
        clock.advance(by: 10)
        source.post(userInfo: ["cmd": "done", "id": "done-plain"])
        let plainDone = mirror.displaySnapshots.first(where: { $0.id == "done-plain" })
        XCTAssertEqual(plainDone?.isDone, true)
        XCTAssertEqual(plainDone?.statusText, "10s")
        XCTAssertNil(plainDone?.ratio)
        XCTAssertEqual(plainDone?.isOverdue, false)
    }

    /// 第 2 輪審查第 5 條：完成後已跑時間以 `finishedAtMono` 封頂，不因 TimelineView 持續刷新而繼續增加。
    func testElapsedTimeFreezesAtFinishedAtMonoAfterDone() {
        let clock = FakeClock(monotonic: 4_000.0)
        let source = FakeNotificationSource()
        let mirror = makeMirror(clock: clock, source: source)

        source.post(userInfo: ["cmd": "start", "id": "freeze-eta", "label": "有估時", "eta": 60])
        source.post(userInfo: ["cmd": "start", "id": "freeze-plain", "label": "純計時"])

        clock.advance(by: 10)
        source.post(userInfo: ["cmd": "done", "id": "freeze-eta"])
        source.post(userInfo: ["cmd": "done", "id": "freeze-plain"])

        let finishedAt = clock.monotonicSeconds()
        XCTAssertEqual(mirror.tasks.first(where: { $0.id == "freeze-eta" })?.finishedAtMono, finishedAt)
        XCTAssertEqual(mirror.tasks.first(where: { $0.id == "freeze-plain" })?.finishedAtMono, finishedAt)

        // 完成後經過 0s、1s、2s、2.9s、10s 的快照，已跑時間都必須固定在 10s
        for delta in [0.0, 1.0, 2.0, 2.9, 10.0] {
            let snaps = mirror.displaySnapshots(at: finishedAt + delta)
            let etaSnap = snaps.first(where: { $0.id == "freeze-eta" })
            let plainSnap = snaps.first(where: { $0.id == "freeze-plain" })
            XCTAssertEqual(etaSnap?.statusText, L("10s／1m"), "完成後 +\(delta)s 已跑時間不應再增加")
            XCTAssertEqual(plainSnap?.statusText, "10s", "完成後 +\(delta)s 已跑時間不應再增加")
        }
    }

    func testDisplayWithEtaOnlyExactStringsAndEqualBoundary() {
        let clock = FakeClock()
        let source = FakeNotificationSource()
        let mirror = makeMirror(clock: clock, source: source)

        source.post(userInfo: ["cmd": "start", "id": "eta-only", "label": "編譯", "eta": 60])

        // elapsed = 30s < 60s
        clock.advance(by: 30)
        let mid = mirror.displaySnapshots[0]
        XCTAssertEqual(mid.ratio ?? -1, 0.5, accuracy: 1e-9)
        XCTAssertFalse(mid.isOverdue)
        XCTAssertEqual(mid.statusText, L("30s／1m"))

        // elapsed == eta（60s == 60s）：不標逾時，比例上限 99%
        clock.advance(by: 30)
        let exact = mirror.displaySnapshots[0]
        XCTAssertEqual(exact.ratio ?? -1, 0.99, accuracy: 1e-9)
        XCTAssertFalse(exact.isOverdue)
        XCTAssertEqual(exact.statusText, L("1m／1m"))

        // elapsed = 75s > 60s：標逾時且完整比對字串
        clock.advance(by: 15)
        let late = mirror.displaySnapshots[0]
        XCTAssertEqual(late.ratio ?? -1, 0.99, accuracy: 1e-9)
        XCTAssertTrue(late.isOverdue)
        XCTAssertEqual(late.statusText, L("1m 15s／1m · 已超過預計"))
    }

    func testDisplayWithNeitherTotalNorEtaShowsElapsedOnly() {
        let clock = FakeClock()
        let source = FakeNotificationSource()
        let mirror = makeMirror(clock: clock, source: source)

        source.post(userInfo: ["cmd": "start", "id": "plain", "label": "打包"])
        clock.advance(by: 95)

        let snap = mirror.displaySnapshots[0]
        XCTAssertNil(snap.ratio)
        XCTAssertFalse(snap.isOverdue)
        XCTAssertEqual(snap.statusText, "1m 35s")
    }

    // MARK: - §8.1 中途接手、update 欄位更新、已結束表與真實樣本（含測試補強 a、b、g）

    func testUpdateMutatesEtaLabelAndClaudePID() {
        let clock = FakeClock()
        let source = FakeNotificationSource()
        let mirror = makeMirror(clock: clock, source: source)

        source.post(userInfo: [
            "cmd": "start",
            "id": "upd-fields",
            "label": "初始標籤",
            "eta": 100,
            "claude_pid": 1111,
        ])
        XCTAssertEqual(mirror.tasks[0].label, "初始標籤")
        XCTAssertEqual(mirror.tasks[0].eta, 100)
        XCTAssertEqual(mirror.tasks[0].claudePID, 1111)

        // 一般 update 更新 label / eta / claude_pid / done / total
        clock.advance(by: 10)
        source.post(userInfo: [
            "cmd": "update",
            "id": "upd-fields",
            "label": "更新後標籤",
            "eta": 240,
            "claude_pid": 2222,
            "done": 3,
            "total": 10,
        ])
        XCTAssertEqual(mirror.tasks[0].label, "更新後標籤")
        XCTAssertEqual(mirror.tasks[0].eta, 240)
        XCTAssertEqual(mirror.tasks[0].claudePID, 2222)
        XCTAssertEqual(mirror.tasks[0].done, 3)
        XCTAssertEqual(mirror.tasks[0].total, 10)

        // heartbeat 也可同步更新 label / eta / claude_pid
        clock.advance(by: 5)
        source.post(userInfo: [
            "cmd": "update",
            "id": "upd-fields",
            "heartbeat": NSNumber(booleanLiteral: true),
            "label": "心跳更新標籤",
            "eta": 360,
            "claude_pid": 3333,
            "done": 5,
            "total": 10,
        ])
        XCTAssertEqual(mirror.tasks[0].label, "心跳更新標籤")
        XCTAssertEqual(mirror.tasks[0].eta, 360)
        XCTAssertEqual(mirror.tasks[0].claudePID, 3333)
        XCTAssertEqual(mirror.tasks[0].done, 5)
    }

    func testMidwayTakeoverBranchesAndFinishedTable() {
        let clock = FakeClock()
        let source = FakeNotificationSource()
        let mirror = makeMirror(clock: clock, source: source)

        // 不帶 total 的 heartbeat / update(heartbeat: true) 不建列
        source.post(userInfo: ["cmd": "heartbeat", "id": "no-tot-hb"])
        source.post(userInfo: ["cmd": "update", "id": "no-tot-u", "heartbeat": true, "done": 3])
        XCTAssertTrue(mirror.tasks.isEmpty)

        // 帶 total 的 heartbeat 中途接手建列；無 started 時已跑時間為 nil（顯示「—」）、無 label 用 id
        source.post(userInfo: ["cmd": "update", "id": "watch-1", "heartbeat": true, "done": 12, "total": 50])
        XCTAssertEqual(mirror.tasks.count, 1)
        XCTAssertEqual(mirror.tasks[0].label, "watch-1")
        XCTAssertNil(mirror.tasks[0].startedAtMono)
        XCTAssertEqual(mirror.displaySnapshots[0].statusText, "12/50")

        // 純 heartbeat 帶 total 與 label 與 started（第 2 期相容）
        let startedUnix = clock.wallSeconds() - 40
        source.post(userInfo: ["cmd": "heartbeat", "id": "watch-2", "label": "讀文", "total": 100, "started": startedUnix])
        XCTAssertEqual(mirror.tasks.count, 2)
        XCTAssertEqual(mirror.tasks[1].label, "讀文")
        XCTAssertEqual(mirror.tasks[1].startedAtMono ?? -1, clock.monotonicSeconds() - 40, accuracy: 1e-9)

        // 未知 id 的 done / cancel 不建列，但加入已結束表，擋掉後續 update / heartbeat
        source.post(userInfo: ["cmd": "done", "id": "ghost-done"])
        source.post(userInfo: ["cmd": "cancel", "id": "ghost-cancel"])
        XCTAssertEqual(mirror.tasks.count, 2)

        source.post(userInfo: ["cmd": "update", "id": "ghost-done", "done": 1, "total": 10])
        source.post(userInfo: ["cmd": "update", "id": "ghost-cancel", "heartbeat": true, "done": 1, "total": 10])
        XCTAssertEqual(mirror.tasks.count, 2)

        // 同 id 在 10 分鐘內重新 start 會清除已結束表並恢復更新
        clock.advance(by: 30)
        source.post(userInfo: ["cmd": "start", "id": "ghost-done", "label": "重跑", "total": 20])
        XCTAssertEqual(mirror.tasks.count, 3)
        source.post(userInfo: ["cmd": "update", "id": "ghost-done", "done": 5, "total": 20])
        XCTAssertEqual(mirror.tasks.first(where: { $0.id == "ghost-done" })?.done, 5)
    }

    /// 測試補強 g：使用 payload-samples.txt 真實舊版 watch 心跳樣本（id=muse-resume）做成 fixture。
    func testRealPayloadSampleMuseResumeMidwayTakeover() {
        let clock = FakeClock()
        let source = FakeNotificationSource()
        let mirror = makeMirror(clock: clock, source: source)

        let heartbeatCFBool = NSNumber(booleanLiteral: true)
        XCTAssertEqual(CFGetTypeID(heartbeatCFBool), CFBooleanGetTypeID(), "fixture 必須是真 CFBoolean")
        XCTAssertNotEqual(CFGetTypeID(NSNumber(value: 1)), CFBooleanGetTypeID(), "整數 1 不是 CFBoolean")
        XCTAssertEqual(PetProgressStateMachine.parseStrictBool(heartbeatCFBool), true)

        // payload-samples.txt 最後幾行：
        // cmd=update  done=278<NSNumber(q)>  heartbeat=1<NSNumber(c)>  id=muse-resume  total=6300<NSNumber(q)>
        let museSample: [AnyHashable: Any] = [
            "cmd": "update",
            "done": NSNumber(value: Int64(278)),
            "heartbeat": heartbeatCFBool,
            "id": "muse-resume",
            "total": NSNumber(value: Int64(6300)),
        ]

        source.post(userInfo: museSample)
        XCTAssertEqual(mirror.tasks.count, 1)
        let task = mirror.tasks[0]
        XCTAssertEqual(task.id, "muse-resume")
        XCTAssertEqual(task.label, "muse-resume", "無 label 時標籤應退回 id")
        XCTAssertEqual(task.done, 278)
        XCTAssertEqual(task.total, 6300)
        XCTAssertNil(task.startedAtMono, "無 started 時為中途接手，startedAtMono 應為 nil")
        XCTAssertNil(task.eta)
        XCTAssertNil(task.claudePID)

        let snap = mirror.displaySnapshots[0]
        XCTAssertEqual(snap.label, "muse-resume")
        XCTAssertEqual(snap.statusText, "278/6300")
        XCTAssertEqual(snap.ratio ?? -1, 278.0 / 6300.0, accuracy: 1e-9)
        XCTAssertFalse(snap.isDone)
        XCTAssertFalse(snap.isOverdue)

        // 確認它確實走 heartbeat 語意：若缺 total 的同型態 CFBoolean 心跳不會新建列
        source.post(userInfo: [
            "cmd": "update",
            "done": NSNumber(value: Int64(1)),
            "heartbeat": heartbeatCFBool,
            "id": "muse-no-total",
        ])
        XCTAssertEqual(mirror.tasks.count, 1)
    }

    func testRestartExistingTaskResetsStartTimeAndFields() {
        let clock = FakeClock()
        let source = FakeNotificationSource()
        let mirror = makeMirror(clock: clock, source: source)

        source.post(userInfo: ["cmd": "start", "id": "dup", "label": "舊任務", "total": 100, "eta": 300])
        let firstStart = mirror.tasks[0].startedAtMono
        clock.advance(by: 50)
        source.post(userInfo: ["cmd": "update", "id": "dup", "done": 80])
        XCTAssertEqual(mirror.tasks[0].done, 80)

        clock.advance(by: 10)
        source.post(userInfo: ["cmd": "start", "id": "dup", "label": "新任務"])
        XCTAssertEqual(mirror.tasks.count, 1)
        XCTAssertEqual(mirror.tasks[0].label, "新任務")
        XCTAssertNotEqual(mirror.tasks[0].startedAtMono, firstStart)
        XCTAssertEqual(mirror.tasks[0].startedAtMono, clock.monotonicSeconds())
        XCTAssertNil(mirror.tasks[0].total)
        XCTAssertNil(mirror.tasks[0].done)
        XCTAssertNil(mirror.tasks[0].eta)
    }

    /// 測試補強 a：已結束表在 599 秒仍擋、601 秒才放，且上限 200 筆淘汰最舊。
    func testFinishedTableRetains10MinutesExactBoundaryAndCapsAt200() {
        var machine = PetProgressStateMachine()
        let t0: TimeInterval = 10_000

        // 單筆精確邊界：599 秒仍擋、601 秒才放
        _ = machine.process(["cmd": "cancel", "id": "edge-fin"], nowMono: t0, wallNow: 1_700_000_000)

        _ = machine.process(["cmd": "update", "id": "edge-fin", "done": 1, "total": 10], nowMono: t0 + 599, wallNow: 1_700_000_599)
        _ = machine.process(["cmd": "update", "id": "edge-fin", "heartbeat": true, "done": 1, "total": 10], nowMono: t0 + 599, wallNow: 1_700_000_599)
        XCTAssertTrue(machine.tasks.isEmpty, "599 秒時已結束表應仍擋住 update 與 heartbeat")

        _ = machine.process(["cmd": "update", "id": "edge-fin", "heartbeat": true, "done": 2, "total": 10], nowMono: t0 + 601, wallNow: 1_700_000_601)
        XCTAssertEqual(machine.tasks.map(\.id), ["edge-fin"], "601 秒後已結束表應過期放行")

        // 200 筆容量淘汰最舊
        var capMachine = PetProgressStateMachine()
        let base: TimeInterval = 20_000
        for i in 0..<201 {
            // 每 100 筆換一秒，避開 200/s 限制
            let ts = base + Double(i / 100) + Double(i % 100) * 0.001
            _ = capMachine.process(["cmd": "cancel", "id": "fin-\(i)"], nowMono: ts, wallNow: 1_700_000_000 + ts)
        }
        XCTAssertEqual(capMachine.finishedOrder.count, 200)
        // fin-0 已被淘汰，fin-1 仍在表中（599 秒前）
        _ = capMachine.process(["cmd": "update", "id": "fin-0", "heartbeat": true, "done": 1, "total": 5], nowMono: base + 10, wallNow: 1_700_000_010)
        _ = capMachine.process(["cmd": "update", "id": "fin-1", "heartbeat": true, "done": 1, "total": 5], nowMono: base + 10, wallNow: 1_700_000_010)
        XCTAssertEqual(capMachine.tasks.map(\.id), ["fin-0"])
    }

    /// 第 3 輪審查 A3（邊界 1/2）：已結束表在經過 599.9 秒時仍擋住 update 與帶 total 的 heartbeat。
    func testFinishedTableBlocksAt599Point9Seconds() {
        var machine = PetProgressStateMachine()
        let t0: TimeInterval = 10_000.0
        let w0: TimeInterval = 1_700_000_000.0

        _ = machine.process(["cmd": "cancel", "id": "fin-cancel"], nowMono: t0, wallNow: w0)
        _ = machine.process(["cmd": "done", "id": "fin-done"], nowMono: t0, wallNow: w0)

        let at599_9 = t0 + 599.9
        let r1 = machine.process(["cmd": "update", "id": "fin-cancel", "done": 1, "total": 10], nowMono: at599_9, wallNow: w0 + 599.9)
        let r2 = machine.process(["cmd": "update", "id": "fin-cancel", "heartbeat": true, "done": 2, "total": 10], nowMono: at599_9, wallNow: w0 + 599.9)
        let r3 = machine.process(["cmd": "update", "id": "fin-done", "done": 1, "total": 10], nowMono: at599_9, wallNow: w0 + 599.9)
        let r4 = machine.process(["cmd": "update", "id": "fin-done", "heartbeat": true, "done": 2, "total": 10], nowMono: at599_9, wallNow: w0 + 599.9)

        XCTAssertFalse(r1.didMutate)
        XCTAssertFalse(r2.didMutate)
        XCTAssertFalse(r3.didMutate)
        XCTAssertFalse(r4.didMutate)
        XCTAssertTrue(machine.tasks.isEmpty, "599.9 秒尚未滿 600 秒，已結束表仍應擋住")
        XCTAssertEqual(machine.finishedOrder, ["fin-cancel", "fin-done"])
    }

    /// 第 3 輪審查 A3（邊界 2/2）：已結束表在精確經過 600.0 秒（>= 600）時釋放。
    func testFinishedTableReleasesAtExact600Seconds() {
        var machine = PetProgressStateMachine()
        let t0: TimeInterval = 10_000.0
        let w0: TimeInterval = 1_700_000_000.0

        _ = machine.process(["cmd": "cancel", "id": "fin-cancel"], nowMono: t0, wallNow: w0)
        _ = machine.process(["cmd": "done", "id": "fin-done"], nowMono: t0, wallNow: w0)

        let at600 = t0 + 600.0
        let r1 = machine.process(["cmd": "update", "id": "fin-cancel", "heartbeat": true, "done": 3, "total": 10], nowMono: at600, wallNow: w0 + 600.0)
        let r2 = machine.process(["cmd": "update", "id": "fin-done", "done": 4, "total": 10], nowMono: at600, wallNow: w0 + 600.0)

        XCTAssertTrue(r1.didMutate, "精確 600.0 秒時已結束表應釋放 cancel 記錄")
        XCTAssertTrue(r2.didMutate, "精確 600.0 秒時已結束表應釋放 done 記錄")
        XCTAssertEqual(machine.tasks.map(\.id), ["fin-cancel", "fin-done"])
        XCTAssertTrue(machine.finishedOrder.isEmpty)
    }

    // MARK: - §8.1 型別嚴格與 §7 邊界案例（含測試補強 c、審查第 1 條 LogBox）

    func testStrictTypeParsingForBooleansAndNumbers() {
        // CFBoolean vs CFNumber 辨識
        XCTAssertNil(PetProgressStateMachine.parseStrictBool(1))
        XCTAssertNil(PetProgressStateMachine.parseStrictBool(0))
        XCTAssertNil(PetProgressStateMachine.parseStrictBool(NSNumber(value: 1)))
        XCTAssertNil(PetProgressStateMachine.parseStrictBool(NSNumber(value: 0)))
        XCTAssertEqual(PetProgressStateMachine.parseStrictBool(true), true)
        XCTAssertEqual(PetProgressStateMachine.parseStrictBool(false), false)
        XCTAssertEqual(PetProgressStateMachine.parseStrictBool(NSNumber(value: true)), true)
        XCTAssertEqual(PetProgressStateMachine.parseStrictBool(NSNumber(value: false)), false)

        // total / eta / claude_pid / done 是布林都當沒給
        var machine = PetProgressStateMachine()
        let t0: TimeInterval = 1_000
        let w0: TimeInterval = 1_700_000_000

        // heartbeat: 1（數字）不被當布林 → 走一般 update，對未知 id 會新建列
        _ = machine.process([
            "cmd": "update",
            "id": "hb-num",
            "heartbeat": NSNumber(value: 1),
            "total": NSNumber(value: true),
            "eta": NSNumber(value: true),
            "claude_pid": NSNumber(value: true),
            "done": NSNumber(value: true),
        ], nowMono: t0, wallNow: w0)
        XCTAssertEqual(machine.tasks.count, 1)
        let task = machine.tasks[0]
        XCTAssertEqual(task.id, "hb-num")
        XCTAssertNil(task.total)
        XCTAssertNil(task.eta)
        XCTAssertNil(task.claudePID)
        XCTAssertNil(task.done)

        // 原生 Swift Bool 亦同樣當作沒給
        _ = machine.process([
            "cmd": "start",
            "id": "swift-bools",
            "total": true,
            "eta": true,
            "claude_pid": true,
            "done": true,
        ], nowMono: t0, wallNow: w0)
        let swiftTask = machine.tasksByID["swift-bools"]
        XCTAssertNotNil(swiftTask)
        XCTAssertNil(swiftTask?.total)
        XCTAssertNil(swiftTask?.eta)
        XCTAssertNil(swiftTask?.claudePID)
        XCTAssertNil(swiftTask?.done)

        // claude_pid 合法正整數與超界測試
        XCTAssertEqual(PetProgressStateMachine.parseOptionalClaudePID(12345), 12345)
        XCTAssertNil(PetProgressStateMachine.parseOptionalClaudePID(0))
        XCTAssertNil(PetProgressStateMachine.parseOptionalClaudePID(-5))
        XCTAssertNil(PetProgressStateMachine.parseOptionalClaudePID(Int(Int32.max) + 1))
        XCTAssertNil(PetProgressStateMachine.parseOptionalClaudePID(true))
    }

    /// 測試補強 c＋第 2 輪審查第 7a、7d 條：eta: .infinity / NaN、UInt64.max／溢位 total & done、done: 5.5、不合法 started（含早於 2020-01-01 下限）忽略。
    func testInvalidNumbersInfinityNaNUInt64MaxFloatDoneAndBadStarted() throws {
        let clock = FakeClock(monotonic: 3_000.0, wall: 1_700_000_000.0)
        let source = FakeNotificationSource()
        let mirror = makeMirror(clock: clock, source: source)

        // 1. eta: .infinity / -infinity / .nan → 僅忽略 eta，列必須存在且其他欄位完整保留（第 7a 條）
        let badEtas: [(String, String, Double)] = [
            ("eta-inf", "正無限", Double.infinity),
            ("eta-ninf", "負無限", -Double.infinity),
            ("eta-nan", "非數字", Double.nan),
        ]
        for (id, label, badEta) in badEtas {
            source.post(userInfo: [
                "cmd": "start",
                "id": id,
                "label": label,
                "total": 10,
                "claude_pid": 4242,
                "eta": badEta,
            ])
            let task = try XCTUnwrap(mirror.tasks.first(where: { $0.id == id }), "無效 eta 時列仍應存在：\(id)")
            XCTAssertNil(task.eta, "無效 eta 應被忽略：\(id)")
            XCTAssertEqual(task.label, label, "無效 eta 不應影響 label：\(id)")
            XCTAssertEqual(task.total, 10, "無效 eta 不應影響 total：\(id)")
            XCTAssertEqual(task.claudePID, 4242, "無效 eta 不應影響 claude_pid：\(id)")
            XCTAssertEqual(task.startedAtMono, clock.monotonicSeconds())
        }
        // 更新既有列帶入無效 eta 時，列與原有合法欄位維持不變
        source.post(userInfo: ["cmd": "start", "id": "eta-keep", "label": "保留原值", "eta": 120, "total": 20])
        source.post(userInfo: ["cmd": "update", "id": "eta-keep", "done": 4, "eta": Double.nan])
        source.post(userInfo: ["cmd": "update", "id": "eta-keep", "done": 5, "eta": Double.infinity])
        let keptEtaTask = try XCTUnwrap(mirror.tasks.first(where: { $0.id == "eta-keep" }))
        XCTAssertEqual(keptEtaTask.eta, 120)
        XCTAssertEqual(keptEtaTask.done, 5)
        XCTAssertEqual(keptEtaTask.total, 20)
        XCTAssertEqual(keptEtaTask.label, "保留原值")

        // 2. total: UInt64.max / Double.infinity / Double.nan / 5.5 / 1e30 → 忽略 total
        source.post(userInfo: ["cmd": "start", "id": "tot-u64", "total": NSNumber(value: UInt64.max)])
        source.post(userInfo: ["cmd": "start", "id": "tot-inf", "total": Double.infinity])
        source.post(userInfo: ["cmd": "start", "id": "tot-nan", "total": Double.nan])
        source.post(userInfo: ["cmd": "start", "id": "tot-flt", "total": 5.5])
        source.post(userInfo: ["cmd": "start", "id": "tot-big", "total": 1e30])
        for id in ["tot-u64", "tot-inf", "tot-nan", "tot-flt", "tot-big"] {
            let t = mirror.tasks.first(where: { $0.id == id })
            XCTAssertNotNil(t, "僅 total 無效時 start 仍應建立列：\(id)")
            XCTAssertNil(t?.total, "無效 total 應被忽略：\(id)")
        }

        // 3. done: 5.5 / UInt64.max / NaN / Infinity → 忽略整則（不建新列，也不改既有列）
        source.post(userInfo: ["cmd": "start", "id": "done-guard", "total": 100])
        source.post(userInfo: ["cmd": "update", "id": "done-guard", "done": 12])
        XCTAssertEqual(mirror.tasks.first(where: { $0.id == "done-guard" })?.done, 12)

        let badDones: [Any] = [5.5, NSNumber(value: UInt64.max), Double.nan, Double.infinity, -Double.infinity]
        for (idx, bad) in badDones.enumerated() {
            source.post(userInfo: ["cmd": "update", "id": "done-new-\(idx)", "done": bad, "total": 10])
            XCTAssertNil(mirror.tasks.first(where: { $0.id == "done-new-\(idx)" }), "無效 done 不應建列：\(bad)")
            source.post(userInfo: ["cmd": "update", "id": "done-guard", "done": bad])
            XCTAssertEqual(mirror.tasks.first(where: { $0.id == "done-guard" })?.done, 12, "無效 done 不應修改既有列：\(bad)")
        }

        // 4. 不合法 started（0、負數、過早如 1 或早於 2020-01-01、NaN、Infinity、Bool、字串、遠未來時間戳）一律忽略（第 7d 條）
        let badStarteds: [Any] = [
            0,
            -10,
            1, // 曾造成顯示約 47 萬小時
            PetProgressStateMachine.minStartedUnixSeconds - 1, // 2019-12-31T23:59:59Z
            Double.nan,
            Double.infinity,
            NSNumber(booleanLiteral: true),
            "1700000000",
            clock.wallSeconds() + 3_600, // 超過 5 分鐘未來偏移
        ]
        for (idx, badStarted) in badStarteds.enumerated() {
            // start：忽略不合法 started，退回 nowMono
            let startID = "bad-start-\(idx)"
            source.post(userInfo: ["cmd": "start", "id": startID, "started": badStarted])
            XCTAssertEqual(
                mirror.tasks.first(where: { $0.id == startID })?.startedAtMono,
                clock.monotonicSeconds(),
                "start 遇到不合法 started 應退回 nowMono：\(badStarted)"
            )

            // 中途接手 heartbeat：忽略不合法 started，startedAtMono 維持 nil
            let hbID = "bad-hb-\(idx)"
            source.post(userInfo: [
                "cmd": "update",
                "id": hbID,
                "heartbeat": NSNumber(booleanLiteral: true),
                "done": 1,
                "total": 10,
                "started": badStarted,
            ])
            XCTAssertNil(
                mirror.tasks.first(where: { $0.id == hbID })?.startedAtMono,
                "中途接手遇到不合法 started 應維持 nil：\(badStarted)"
            )
        }

        // 下限精確值（2020-01-01T00:00:00Z）與近期合理 Unix 秒都應被接受
        let atFloor = PetProgressStateMachine.parseOptionalStartedMono(
            PetProgressStateMachine.minStartedUnixSeconds,
            nowMono: clock.monotonicSeconds(),
            wallNow: clock.wallSeconds()
        )
        XCTAssertNotNil(atFloor)
        let recent = PetProgressStateMachine.parseOptionalStartedMono(
            clock.wallSeconds() - 120,
            nowMono: clock.monotonicSeconds(),
            wallNow: clock.wallSeconds()
        )
        XCTAssertEqual(recent ?? -1, clock.monotonicSeconds() - 120, accuracy: 1e-9)
    }

    func testFieldBoundariesEtaZeroDoneNegativeTotalZeroLongIDAndLabels() {
        let logBox = LogBox()
        let clock = FakeClock()
        let source = FakeNotificationSource()
        let mirror = makeMirror(clock: clock, source: source, logBox: logBox)

        // eta: 0、total: 0 → 忽略 eta 與 total，但列仍建立
        source.post(userInfo: ["cmd": "start", "id": "zero-fields", "eta": 0, "total": 0])
        XCTAssertEqual(mirror.tasks.count, 1)
        XCTAssertNil(mirror.tasks[0].eta)
        XCTAssertNil(mirror.tasks[0].total)

        // done: -1 → 忽略整則（不建新列、不改既有列）
        source.post(userInfo: ["cmd": "update", "id": "neg-done", "done": -1, "total": 10])
        XCTAssertNil(mirror.tasks.first(where: { $0.id == "neg-done" }))
        source.post(userInfo: ["cmd": "update", "id": "zero-fields", "done": 5, "total": 10])
        source.post(userInfo: ["cmd": "update", "id": "zero-fields", "done": -1])
        XCTAssertEqual(mirror.tasks.first(where: { $0.id == "zero-fields" })?.done, 5)

        // 81 字超長 id 整則忽略；80 字 id 合法且不截斷
        let id81 = String(repeating: "a", count: 81)
        let id80 = String(repeating: "b", count: 80)
        source.post(userInfo: ["cmd": "start", "id": id81, "label": "超長ID"])
        source.post(userInfo: ["cmd": "start", "id": id80, "label": "剛剛好80"])
        XCTAssertNil(mirror.tasks.first(where: { $0.id == id81 }))
        XCTAssertEqual(mirror.tasks.first(where: { $0.id == id80 })?.id, id80)

        // 缺 id 或空 id 忽略
        source.post(userInfo: ["cmd": "start", "label": "缺id"])
        source.post(userInfo: ["cmd": "start", "id": "", "label": "空id"])
        source.post(userInfo: ["cmd": "start", "id": "   \n", "label": "空白id"])

        // 標籤：去頭尾空白、換行與控制字元換空格、超長截 80 字、空白改用 id
        source.post(userInfo: ["cmd": "start", "id": "lbl-ctrl", "label": "  第一行\n第二行\t\u{0007}尾  "])
        XCTAssertEqual(mirror.tasks.first(where: { $0.id == "lbl-ctrl" })?.label, "第一行 第二行  尾")

        let label100 = String(repeating: "字", count: 100)
        source.post(userInfo: ["cmd": "start", "id": "lbl-long", "label": label100])
        XCTAssertEqual(mirror.tasks.first(where: { $0.id == "lbl-long" })?.label.count, 80)

        source.post(userInfo: ["cmd": "start", "id": "lbl-blank", "label": " \n\t "])
        XCTAssertEqual(mirror.tasks.first(where: { $0.id == "lbl-blank" })?.label, "lbl-blank")

        // 診斷紀錄：同一分鐘內多筆格式錯誤只記一行；滿 60 秒後再寫出累計數（第 7b 條鎖定訊息內的累計數字）
        // 第 1 筆錯誤（neg-done）立即寫出 1；之後同分鐘內 5 筆（zero-fields done:-1、id81、缺id、空id、空白id）
        // 加上 30 秒後 1 筆（bad-cmd）共 6 筆，滿 60 秒後一次寫出 6，且累計歸零。
        XCTAssertEqual(logBox.entries.count, 1)
        XCTAssertEqual(logBox.entries[0].0, "長任務")
        XCTAssertEqual(logBox.entries[0].1, "略過 1 則格式錯誤的 pet-progress 通知")
        clock.advance(by: 30)
        source.post(userInfo: ["cmd": "bad-cmd", "id": "x"])
        XCTAssertEqual(logBox.entries.count, 1, "未滿 1 分鐘不應再寫診斷紀錄")
        clock.advance(by: 35)
        mirror.sweepNow()
        XCTAssertEqual(logBox.entries.count, 2, "滿 1 分鐘後應寫出累積的錯誤計數")
        XCTAssertEqual(logBox.entries[1].0, "長任務")
        XCTAssertEqual(logBox.entries[1].1, "略過 6 則格式錯誤的 pet-progress 通知")

        // 確認累計歸零：再過 30 秒送 2 筆錯誤，不該馬上寫；滿 60 秒後寫出累計 2
        clock.advance(by: 30)
        source.post(userInfo: ["cmd": "bad-cmd-2", "id": "x"])
        source.post(userInfo: ["cmd": "bad-cmd-3", "id": "y"])
        XCTAssertEqual(logBox.entries.count, 2)
        clock.advance(by: 35)
        mirror.sweepNow()
        XCTAssertEqual(logBox.entries.count, 3)
        XCTAssertEqual(logBox.entries[2].1, "略過 2 則格式錯誤的 pet-progress 通知")
    }

    // MARK: - §8.1 容量 50 列上限、每秒 200 則上限（含測試補強 d、e）

    func testMax50TasksIgnores51stButAllowsRestartAndUpdateOfExisting() {
        let clock = FakeClock()
        let source = FakeNotificationSource()
        let mirror = makeMirror(clock: clock, source: source)

        for i in 1...50 {
            source.post(userInfo: ["cmd": "start", "id": "task-\(i)", "label": "任務 \(i)"])
        }
        XCTAssertEqual(mirror.tasks.count, 50)

        // 第 51 個新 id（start / update / 帶 total heartbeat）一律忽略，不淘汰既有列
        source.post(userInfo: ["cmd": "start", "id": "task-51", "label": "第51個"])
        source.post(userInfo: ["cmd": "update", "id": "task-52", "done": 1, "total": 10])
        source.post(userInfo: ["cmd": "update", "id": "task-53", "heartbeat": true, "done": 1, "total": 10])
        XCTAssertEqual(mirror.tasks.count, 50)
        XCTAssertEqual(mirror.tasks.first?.id, "task-1")
        XCTAssertNil(mirror.tasks.first(where: { $0.id == "task-51" }))

        // 測試補強 d：滿 50 列時，既有 id 的 update 仍可更新
        source.post(userInfo: ["cmd": "update", "id": "task-1", "done": 7, "total": 20])
        XCTAssertEqual(mirror.tasks.count, 50)
        XCTAssertEqual(mirror.tasks.first(where: { $0.id == "task-1" })?.done, 7)
        XCTAssertEqual(mirror.tasks.first(where: { $0.id == "task-1" })?.total, 20)

        // 測試補強 d：滿 50 列時，既有 id 的 start 重設仍成功（不被誤擋）
        let oldStart = mirror.tasks.first(where: { $0.id == "task-2" })?.startedAtMono
        source.post(userInfo: ["cmd": "update", "id": "task-2", "done": 9, "total": 10])
        clock.advance(by: 15)
        source.post(userInfo: ["cmd": "start", "id": "task-2", "label": "重設後任務2", "eta": 180])
        XCTAssertEqual(mirror.tasks.count, 50)
        let restarted = mirror.tasks.first(where: { $0.id == "task-2" })
        XCTAssertEqual(restarted?.label, "重設後任務2")
        XCTAssertEqual(restarted?.eta, 180)
        XCTAssertNil(restarted?.done)
        XCTAssertNil(restarted?.total)
        XCTAssertNotEqual(restarted?.startedAtMono, oldStart)
        XCTAssertEqual(restarted?.startedAtMono, clock.monotonicSeconds())

        // 清出空位後第 51 個才能進入
        source.post(userInfo: ["cmd": "cancel", "id": "task-1"])
        XCTAssertEqual(mirror.tasks.count, 49)
        source.post(userInfo: ["cmd": "start", "id": "task-51", "label": "第51個"])
        XCTAssertEqual(mirror.tasks.count, 50)
        XCTAssertTrue(mirror.tasks.contains(where: { $0.id == "task-51" }))
    }

    func testRateLimitDropsMessagesBeyond200PerSecond() {
        var machine = PetProgressStateMachine()
        let t0: TimeInterval = 5_000

        _ = machine.process(["cmd": "start", "id": "rate-job", "total": 500], nowMono: t0)
        // 已消耗第 1 則，再送 199 則達 200 上限
        for i in 1...199 {
            _ = machine.process(["cmd": "update", "id": "rate-job", "done": i], nowMono: t0)
        }
        XCTAssertEqual(machine.tasksByID["rate-job"]?.done, 199)

        // 同秒內第 201、202 則被丟棄
        _ = machine.process(["cmd": "update", "id": "rate-job", "done": 200], nowMono: t0 + 0.5)
        _ = machine.process(["cmd": "update", "id": "rate-job", "done": 201], nowMono: t0 + 0.9)
        XCTAssertEqual(machine.tasksByID["rate-job"]?.done, 199)

        // 下一秒恢復
        _ = machine.process(["cmd": "update", "id": "rate-job", "done": 250], nowMono: t0 + 1.0)
        XCTAssertEqual(machine.tasksByID["rate-job"]?.done, 250)
    }

    /// 測試補強 e：每秒 200 則上限同時計入有效與無效訊息。
    func testRateLimitCountsValidAndInvalidMessagesTogether() {
        var machine = PetProgressStateMachine()
        let t0: TimeInterval = 6_000

        // 第 1 則：有效 start
        _ = machine.process(["cmd": "start", "id": "mix-job", "total": 500], nowMono: t0)
        // 第 2～151 則：150 則無效訊息（應消耗配額）
        for _ in 0..<150 {
            _ = machine.process(["cmd": "unknown", "id": "bad"], nowMono: t0 + 0.1)
        }
        // 第 152～200 則：49 則有效 update（全部生效，最後 done = 49）
        for i in 1...49 {
            _ = machine.process(["cmd": "update", "id": "mix-job", "done": i], nowMono: t0 + 0.2)
        }
        XCTAssertEqual(machine.tasksByID["mix-job"]?.done, 49)

        // 第 201 則：有效 update，因為前面 1 + 150 + 49 = 200 則已滿，這則必須被丟棄
        let dropped = machine.process(["cmd": "update", "id": "mix-job", "done": 50], nowMono: t0 + 0.3)
        XCTAssertFalse(dropped.didMutate)
        XCTAssertEqual(machine.tasksByID["mix-job"]?.done, 49)

        // 下一秒恢復接受
        let resumed = machine.process(["cmd": "update", "id": "mix-job", "done": 51], nowMono: t0 + 1.0)
        XCTAssertTrue(resumed.didMutate)
        XCTAssertEqual(machine.tasksByID["mix-job"]?.done, 51)
    }

    // MARK: - watch 隱藏規則、彙總去重、n 與畫面一致（審查第 3、4、5 條）

    func testHideOnlyPetProgressWatchBackgroundBashWithTrueCommand() {
        let now = Date()
        let hiddenDirect = RunningItem(
            id: "1", text: "監看進度", since: now, background: true, kind: "bash",
            command: "pet-progress watch muse-1 --file /tmp/out.log --total 100 &"
        )
        let hiddenFullPath = RunningItem(
            id: "2", text: "監看", since: now, background: true, kind: "bash",
            command: "/usr/local/bin/pet-progress watch job-2 --total 50"
        )
        // 審查第 5 條：沒有真正 command，只有描述以 pet-progress watch 開頭 → 不可隱藏
        let keepDescriptionOnly = RunningItem(
            id: "3", text: "  pet-progress   watch job-3  ", since: now, background: true, kind: "bash",
            command: nil
        )
        let keepOtherBgBash = RunningItem(
            id: "4", text: "python3 bench.py", since: now, background: true, kind: "bash",
            command: "python3 bench.py --epochs 10"
        )
        let keepStartCmd = RunningItem(
            id: "5", text: "pet-progress start job-4", since: now, background: true, kind: "bash",
            command: "pet-progress start job-4 --eta 30m"
        )
        let keepEchoMention = RunningItem(
            id: "6", text: "echo pet-progress watch", since: now, background: true, kind: "bash",
            command: "echo pet-progress watch foo"
        )
        let keepChained = RunningItem(
            id: "7", text: "run && watch", since: now, background: true, kind: "bash",
            command: "python3 run.py && pet-progress watch foo"
        )
        let keepForegroundWatch = RunningItem(
            id: "8", text: "pet-progress watch fg", since: now, background: false, kind: "bash",
            command: "pet-progress watch fg --total 10"
        )
        let keepBgAgent = RunningItem(
            id: "9", text: "pet-progress watch helper", since: now, background: true, kind: "agent",
            command: "pet-progress watch helper"
        )

        XCTAssertTrue(PetProgressStateMachine.isHiddenWatchItem(hiddenDirect))
        XCTAssertTrue(PetProgressStateMachine.isHiddenWatchItem(hiddenFullPath))
        XCTAssertFalse(PetProgressStateMachine.isHiddenWatchItem(keepDescriptionOnly), "沒有 command 時不可用描述觸發隱藏")

        let kept = [keepDescriptionOnly, keepOtherBgBash, keepStartCmd, keepEchoMention, keepChained, keepForegroundWatch, keepBgAgent]
        for item in kept {
            XCTAssertFalse(PetProgressStateMachine.isHiddenWatchItem(item), "不應隱藏 id=\(item.id)")
        }

        let filtered = PetProgressStateMachine.visibleRunningItems([hiddenDirect, keepDescriptionOnly, keepOtherBgBash, hiddenFullPath, keepBgAgent])
        XCTAssertEqual(filtered.map(\.id), ["3", "4", "9"])
    }

    func testSessionActivityObserveDoesNotPromoteDescriptionToCommand() {
        let activity = SessionActivity()
        let convID = UUID()

        // 1. 沒有先前 tool_use，也沒有事件 command，只帶 description="pet-progress watch fake"
        activity.observe([
            "type": "system",
            "subtype": "background_tasks_changed",
            "tasks": [[
                "task_id": "t-desc-only",
                "task_type": "local_bash",
                "description": "pet-progress watch fake --total 10"
            ]]
        ], conversation: convID, directory: nil)

        let descOnlyItem = activity.running(convID).first(where: { $0.id == "t-desc-only" })
        XCTAssertNotNil(descOnlyItem)
        XCTAssertNil(descOnlyItem?.command, "拿不到真正指令時 RunningItem.command 應為 nil，不可填入 description")
        XCTAssertFalse(PetProgressStateMachine.isHiddenWatchItem(descOnlyItem!), "只有描述像 pet-progress watch 不應被隱藏")

        // 2. 先有真實 Bash tool_use（command="pet-progress watch real ..."），再收到 background_tasks_changed
        activity.observe([
            "type": "assistant",
            "message": [
                "content": [[
                    "type": "tool_use",
                    "id": "tu-watch",
                    "name": "Bash",
                    "input": [
                        "command": "pet-progress watch real-1 --file /tmp/a.log --total 50 &",
                        "description": "監看 Muse 讀文",
                        "run_in_background": true
                    ]
                ]]
            ]
        ], conversation: convID, directory: nil)
        activity.observe([
            "type": "system",
            "subtype": "background_tasks_changed",
            "tasks": [[
                "task_id": "t-real-watch",
                "task_type": "local_bash",
                "description": "監看 Muse 讀文"
            ]]
        ], conversation: convID, directory: nil)

        let realWatchItem = activity.running(convID).first(where: { $0.id == "t-real-watch" })
        XCTAssertNotNil(realWatchItem)
        XCTAssertEqual(realWatchItem?.command, "pet-progress watch real-1 --file /tmp/a.log --total 50 &")
        XCTAssertTrue(PetProgressStateMachine.isHiddenWatchItem(realWatchItem!), "拿到真正 pet-progress watch 指令時應隱藏")
    }

    /// 第 2 輪審查第 1 條：同聊天室同描述先後送出一般 python 與 `pet-progress watch`，對照表標為有歧義（查表回 nil），兩列都不得被隱藏。
    func testSameDescriptionDifferentCommandsBecomeAmbiguousAndHideNeither() {
        let activity = SessionActivity()
        let convID = UUID()

        // 先送一般 python，再送同描述的 pet-progress watch
        activity.observe([
            "type": "assistant",
            "message": [
                "content": [[
                    "type": "tool_use",
                    "id": "tu-py",
                    "name": "Bash",
                    "input": [
                        "command": "python3 train.py --epochs 10",
                        "description": "背景工作",
                        "run_in_background": true
                    ]
                ]]
            ]
        ], conversation: convID, directory: nil)
        activity.observe([
            "type": "assistant",
            "message": [
                "content": [[
                    "type": "tool_use",
                    "id": "tu-watch-dup",
                    "name": "Bash",
                    "input": [
                        "command": "pet-progress watch dup-1 --file /tmp/train.log --total 10 &",
                        "description": "背景工作",
                        "run_in_background": true
                    ]
                ]]
            ]
        ], conversation: convID, directory: nil)

        // 背景清單兩筆都沒有帶 command，只帶相同 description="背景工作"
        activity.observe([
            "type": "system",
            "subtype": "background_tasks_changed",
            "tasks": [
                [
                    "task_id": "task-py",
                    "task_type": "local_bash",
                    "description": "背景工作"
                ],
                [
                    "task_id": "task-watch",
                    "task_type": "local_bash",
                    "description": "背景工作"
                ]
            ]
        ], conversation: convID, directory: nil)

        let items = activity.running(convID)
        XCTAssertEqual(items.count, 2)
        for item in items {
            XCTAssertNil(item.command, "同描述對應不同指令時有歧義，查表必須回 nil：\(item.id)")
            XCTAssertFalse(PetProgressStateMachine.isHiddenWatchItem(item), "有歧義時寧可不隱藏：\(item.id)")
        }
        XCTAssertEqual(PetProgressStateMachine.visibleRunningItems(items).map(\.id), ["task-py", "task-watch"])

        // 確認同描述重複送完全相同指令不算歧義；前綴比對到兩個不同指令亦視為有歧義
        var map: [String: SessionActivity.BackgroundCommandEntry] = [:]
        SessionActivity.recordBackgroundCommand("python3 same_script.py --a 1", forKey: "固定描述", in: &map)
        SessionActivity.recordBackgroundCommand("python3 same_script.py --a 1", forKey: "固定描述", in: &map)
        XCTAssertEqual(SessionActivity.lookupCommand("固定描述", in: map), "python3 same_script.py --a 1")

        SessionActivity.recordBackgroundCommand("pet-progress watch same_script --total 10", forKey: "固定描述", in: &map)
        XCTAssertNil(SessionActivity.lookupCommand("固定描述", in: map))

        var prefixMap: [String: SessionActivity.BackgroundCommandEntry] = [:]
        SessionActivity.recordBackgroundCommand("python3 shared_prefix_job.py --one", forKey: "python3 shared_prefix_job.py --one", in: &prefixMap)
        SessionActivity.recordBackgroundCommand("python3 shared_prefix_job.py --two", forKey: "python3 shared_prefix_job.py --two", in: &prefixMap)
        XCTAssertNil(SessionActivity.lookupCommand("python3 shared_prefix_job.py…", in: prefixMap))
    }

    /// 第 2 輪審查第 2 條：用量欄模式（showsLongTasks = false）下 watch 列與閒置 watch 聊天室照舊顯示；右欄模式（true）才隱藏。
    func testWatchHidingOnlyAppliesWhenShowsLongTasksIsTrue() {
        let now = Date()
        let idleWatchChat = UUID()
        let watchItem = RunningItem(
            id: "w-only",
            text: "監看進度",
            since: now,
            background: true,
            kind: "bash",
            command: "pet-progress watch job-u --total 100"
        )
        let normalItem = RunningItem(
            id: "b-normal",
            text: "python3 eval.py",
            since: now,
            background: true,
            kind: "bash",
            command: "python3 eval.py"
        )
        let aggWatch = RunningActivityEntry(
            id: "\(idleWatchChat)-\(watchItem.id)",
            conversationID: idleWatchChat,
            chat: "測試格",
            kind: "bash",
            label: watchItem.text,
            progressSource: nil
        )
        let aggNormal = RunningActivityEntry(
            id: "\(idleWatchChat)-\(normalItem.id)",
            conversationID: idleWatchChat,
            chat: "測試格",
            kind: "bash",
            label: normalItem.text,
            progressSource: nil
        )

        // 用量欄模式（showsLongTasks == false）：行為與 main 一致，不隱藏 watch、不排除聊天室
        XCTAssertEqual(
            ActivityBlock.displayRunningItems([watchItem, normalItem], showsLongTasks: false).map(\.id),
            ["w-only", "b-normal"]
        )
        XCTAssertEqual(
            ActivityBlock.liveChatIDs(
                visibleChatIDs: [idleWatchChat],
                showsLongTasks: false,
                isIdle: { _ in true },
                runningItems: { _ in [watchItem] }
            ),
            [idleWatchChat]
        )
        XCTAssertEqual(
            ActivityBlock.displayAggregatedEntries(
                [aggWatch, aggNormal],
                showsLongTasks: false,
                runningItemsForConversation: { _ in [watchItem, normalItem] }
            ).map(\.id),
            [aggWatch.id, aggNormal.id]
        )
        XCTAssertEqual(
            RunningPanelHeaderLogic.hiddenWatchOnlyChatCount(
                visibleChatIDs: [idleWatchChat],
                showsLongTasks: false,
                isIdle: { _ in true },
                runningItems: { _ in [watchItem] }
            ),
            0
        )

        // 右欄模式（showsLongTasks == true）：有長任務區可替代，啟用 watch 隱藏與閒置 watch 聊天室排除
        XCTAssertEqual(
            ActivityBlock.displayRunningItems([watchItem, normalItem], showsLongTasks: true).map(\.id),
            ["b-normal"]
        )
        XCTAssertTrue(
            ActivityBlock.liveChatIDs(
                visibleChatIDs: [idleWatchChat],
                showsLongTasks: true,
                isIdle: { _ in true },
                runningItems: { _ in [watchItem] }
            ).isEmpty
        )
        XCTAssertEqual(
            ActivityBlock.displayAggregatedEntries(
                [aggWatch, aggNormal],
                showsLongTasks: true,
                runningItemsForConversation: { _ in [watchItem, normalItem] }
            ).map(\.id),
            [aggNormal.id]
        )
        XCTAssertEqual(
            RunningPanelHeaderLogic.hiddenWatchOnlyChatCount(
                visibleChatIDs: [idleWatchChat],
                showsLongTasks: true,
                isIdle: { _ in true },
                runningItems: { _ in [watchItem] }
            ),
            1
        )
    }

    /// 第 2 輪審查第 6 條：改用真正由 `RunningActivitySummary.aggregatedEntries(store:)` 產出的 entry 餵給 `visibleAggregatedEntries`。
    func testVisibleAggregatedEntriesWithRealRunningActivitySummaryEntries() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("petprog-agg-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }

        let store = Store(directory: dir)
        let root = ConvGroup(name: "總指揮組")
        store.groups = [root]
        let project = Project(name: "test", path: dir.path, groupID: root.id)
        store.projects = [project]

        var chief = Conversation(projectID: project.id, title: "總指揮")
        chief.groupID = root.id
        var member = Conversation(projectID: project.id, title: "背景工作格")
        member.groupID = root.id
        store.conversations = [chief, member]

        let window = WindowLayout(name: "主視窗", root: .leaf(chief.id), focused: chief.id)
        let session = SessionLayout(name: "測試總指揮", windows: [window], current: window.id, groups: [root.id], chief: chief.id)
        store.sessions = [session]
        store.currentSession = session.id
        store.selected = chief.id

        addTeardownBlock { SessionActivity.shared.clear(member.id) }
        SessionActivity.shared.clear(member.id)

        // 透過真實 SessionActivity.observe 建立一筆 watch 與一筆一般 python 背景任務
        SessionActivity.shared.observe([
            "type": "assistant",
            "message": [
                "content": [
                    [
                        "type": "tool_use",
                        "id": "tu-agg-watch",
                        "name": "Bash",
                        "input": [
                            "command": "pet-progress watch agg-1 --file /tmp/agg.log --total 100 &",
                            "description": "監看進度",
                            "run_in_background": true
                        ]
                    ],
                    [
                        "type": "tool_use",
                        "id": "tu-agg-py",
                        "name": "Bash",
                        "input": [
                            "command": "python3 run_eval.py",
                            "description": "跑評測",
                            "run_in_background": true
                        ]
                    ]
                ]
            ]
        ], conversation: member.id, directory: dir.path)
        SessionActivity.shared.observe([
            "type": "system",
            "subtype": "background_tasks_changed",
            "tasks": [
                [
                    "task_id": "agg-w1",
                    "task_type": "local_bash",
                    "description": "監看進度"
                ],
                [
                    "task_id": "agg-b1",
                    "task_type": "local_bash",
                    "description": "跑評測"
                ]
            ]
        ], conversation: member.id, directory: dir.path)

        // 直接使用 RunningActivitySummary.aggregatedEntries(store:) 真實產出的 entries（非手造 id）
        let realEntries = RunningActivitySummary.aggregatedEntries(store: store)
        XCTAssertEqual(realEntries.count, 2)
        XCTAssertTrue(realEntries.contains(where: { $0.id == "\(member.id)-agg-w1" }))
        XCTAssertTrue(realEntries.contains(where: { $0.id == "\(member.id)-agg-b1" }))

        let rightPanelFiltered = PetProgressStateMachine.visibleAggregatedEntries(realEntries, hideWatch: true) {
            SessionActivity.shared.running($0)
        }
        XCTAssertEqual(rightPanelFiltered.map(\.id), ["\(member.id)-agg-b1"], "右欄模式應透過真實 aggregatedEntries id 過濾掉 watch 列")

        let usageBarFiltered = PetProgressStateMachine.visibleAggregatedEntries(realEntries, hideWatch: false) {
            SessionActivity.shared.running($0)
        }
        XCTAssertEqual(usageBarFiltered.map(\.id), realEntries.map(\.id), "用量欄模式應保留所有真實 aggregatedEntries")
    }

    func testVisibleAggregatedEntriesDeduplicatesWatchAndPreservesCountsForOverflow() {
        let now = Date()
        let chatA = UUID()
        let chatB = UUID()

        let watchItem = RunningItem(
            id: "w1", text: "監看", since: now, background: true, kind: "bash",
            command: "pet-progress watch muse-1 --total 100"
        )
        let descOnlyItem = RunningItem(
            id: "d1", text: "pet-progress watch 說明文字", since: now, background: true, kind: "bash",
            command: nil
        )
        let normalBash = RunningItem(
            id: "b1", text: "swift build", since: now, background: true, kind: "bash",
            command: "swift build"
        )

        var itemsByChat: [UUID: [RunningItem]] = [
            chatA: [watchItem, descOnlyItem, normalBash],
            chatB: [],
        ]
        var entries: [RunningActivityEntry] = [
            RunningActivityEntry(id: "main-\(chatA)", conversationID: chatA, chat: "A", kind: "main", label: "工作中", progressSource: nil),
            RunningActivityEntry(id: "\(chatA)-w1", conversationID: chatA, chat: "A", kind: "bash", label: "監看", progressSource: nil),
            RunningActivityEntry(id: "\(chatA)-d1", conversationID: chatA, chat: "A", kind: "bash", label: "pet-progress watch 說明文字", progressSource: nil),
            RunningActivityEntry(id: "\(chatA)-b1", conversationID: chatA, chat: "A", kind: "bash", label: "swift build", progressSource: nil),
            // 找不到對應 RunningItem（拿不到真正指令）→ 必須保留
            RunningActivityEntry(id: "\(chatB)-missing", conversationID: chatB, chat: "B", kind: "bash", label: "pet-progress watch 未知", progressSource: nil),
        ]

        let filtered = PetProgressStateMachine.visibleAggregatedEntries(entries) { itemsByChat[$0] ?? [] }
        XCTAssertEqual(filtered.map(\.id), [
            "main-\(chatA)",
            "\(chatA)-d1",
            "\(chatA)-b1",
            "\(chatB)-missing",
        ])

        // 驗證超過 12 項時的「還有 N 項」要用過濾後數量：14 筆中含 3 筆 watch → 過濾後剩 11 筆（<= 12）
        var overflowItems: [RunningItem] = []
        entries = []
        for i in 1...14 {
            let isWatch = i <= 3
            let item = RunningItem(
                id: "item-\(i)",
                text: isWatch ? "監看 \(i)" : "任務 \(i)",
                since: now,
                background: true,
                kind: "bash",
                command: isWatch ? "pet-progress watch j-\(i) --total 10" : "python3 work_\(i).py"
            )
            overflowItems.append(item)
            entries.append(RunningActivityEntry(id: "\(chatB)-\(item.id)", conversationID: chatB, chat: "B", kind: "bash", label: item.text, progressSource: nil))
        }
        itemsByChat[chatB] = overflowItems
        let afterFilter = PetProgressStateMachine.visibleAggregatedEntries(entries) { itemsByChat[$0] ?? [] }
        XCTAssertEqual(afterFilter.count, 11, "14 筆扣除 3 筆 watch 應為 11 筆，不超過 12 筆顯示上限")
    }

    func testHiddenWatchOnlyChatCountExcludesOnlyIdleChatsWithAllWatchItems() {
        let now = Date()
        let idleOnlyWatch = UUID()
        let idleMixed = UUID()
        let workingOnlyWatch = UUID()
        let idleEmpty = UUID()

        let watchItem = RunningItem(
            id: "w", text: "監看", since: now, background: true, kind: "bash",
            command: "pet-progress watch j1 --total 10"
        )
        let otherBash = RunningItem(
            id: "b", text: "python3 train.py", since: now, background: true, kind: "bash",
            command: "python3 train.py"
        )

        let itemsMap: [UUID: [RunningItem]] = [
            idleOnlyWatch: [watchItem],
            idleMixed: [watchItem, otherBash],
            workingOnlyWatch: [watchItem],
            idleEmpty: [],
        ]
        let idleSet: Set<UUID> = [idleOnlyWatch, idleMixed, idleEmpty]

        let dedupCount = RunningPanelHeaderLogic.hiddenWatchOnlyChatCount(
            visibleChatIDs: [idleOnlyWatch, idleMixed, workingOnlyWatch, idleEmpty],
            isIdle: { idleSet.contains($0) },
            runningItems: { itemsMap[$0] ?? [] }
        )
        XCTAssertEqual(dedupCount, 1, "只有閒置且全為被隱藏 watch 列的聊天室才應扣除")

        // 情境 1：閒置聊天室只剩 1 個被隱藏的 watch 列 + 鏡像有 1 筆長任務 → activeChatCount=1, 扣 1, +1 = 1
        let nOnlyWatch = RunningPanelHeaderLogic.totalCount(
            activeChats: 1,
            hiddenWatchOnlyChats: RunningPanelHeaderLogic.hiddenWatchOnlyChatCount(
                visibleChatIDs: [idleOnlyWatch],
                isIdle: { _ in true },
                runningItems: { itemsMap[$0] ?? [] }
            ),
            aggregatedCount: 0,
            longTaskCount: 1
        )
        XCTAssertEqual(nOnlyWatch, 1, "標題 n 應與畫面上的 1 列長任務一致，不可顯示 2")

        // 情境 2：閒置聊天室另有非 watch 背景 Bash → 不能扣
        let nMixed = RunningPanelHeaderLogic.totalCount(
            activeChats: 1,
            hiddenWatchOnlyChats: RunningPanelHeaderLogic.hiddenWatchOnlyChatCount(
                visibleChatIDs: [idleMixed],
                isIdle: { _ in true },
                runningItems: { itemsMap[$0] ?? [] }
            ),
            aggregatedCount: 0,
            longTaskCount: 1
        )
        XCTAssertEqual(nMixed, 2)

        // 情境 3：聊天室回合進行中（isIdle == false）只剩 watch 列 → 不能扣
        let nWorking = RunningPanelHeaderLogic.totalCount(
            activeChats: 1,
            hiddenWatchOnlyChats: RunningPanelHeaderLogic.hiddenWatchOnlyChatCount(
                visibleChatIDs: [workingOnlyWatch],
                isIdle: { _ in false },
                runningItems: { itemsMap[$0] ?? [] }
            ),
            aggregatedCount: 0,
            longTaskCount: 1
        )
        XCTAssertEqual(nWorking, 2)
    }

    // MARK: - §8.2 真 DistributedNotificationCenter 整合測試（隨機測試專用名稱，不碰正式桌寵）

    func testDistributedNotificationCenterIntegration() {
        let testName = "com.local.desktoppet.progress.test.\(UUID().uuidString)"
        let mirror = PetProgressMirror(
            notificationName: testName,
            source: DistributedPetProgressNotificationSource(),
            clock: SystemPetProgressClock(),
            throttleInterval: 0,
            timerInterval: 1.0,
            logSink: { _, _ in }
        )

        let startedExp = expectation(description: "收到 start")
        let updatedExp = expectation(description: "收到 update")
        let doneExp = expectation(description: "收到 done")
        var stage = 0

        let cancellable = mirror.$tasks.sink { tasks in
            guard let t = tasks.first(where: { $0.id == "dnc-job" }) else { return }
            if stage == 0 && t.label == "整合測試任務" && t.total == 10 && !t.isDone {
                stage = 1
                startedExp.fulfill()
            } else if stage == 1 && t.done == 7 && !t.isDone {
                stage = 2
                updatedExp.fulfill()
            } else if stage == 2 && t.isDone {
                stage = 3
                doneExp.fulfill()
            }
        }
        defer { cancellable.cancel() }

        let center = DistributedNotificationCenter.default()
        let notifName = Notification.Name(testName)

        center.postNotificationName(
            notifName,
            object: nil,
            userInfo: ["cmd": "start", "id": "dnc-job", "label": "整合測試任務", "total": 10],
            deliverImmediately: true
        )
        wait(for: [startedExp], timeout: 3.0)

        center.postNotificationName(
            notifName,
            object: nil,
            userInfo: ["cmd": "update", "id": "dnc-job", "done": 7, "total": 10],
            deliverImmediately: true
        )
        wait(for: [updatedExp], timeout: 3.0)

        center.postNotificationName(
            notifName,
            object: nil,
            userInfo: ["cmd": "done", "id": "dnc-job"],
            deliverImmediately: true
        )
        wait(for: [doneExp], timeout: 3.0)
        XCTAssertEqual(mirror.tasks.first?.isDone, true)
    }

    // MARK: - §8.3 面板計數、展開判斷與收合期間自主清理

    func testRunningPanelHeaderCountAndExpansionLogic() {
        XCTAssertEqual(RunningPanelHeaderLogic.totalCount(activeChats: 0, aggregatedCount: 0, longTaskCount: 0), 0)
        XCTAssertFalse(RunningPanelHeaderLogic.isExpanded(userOverride: nil, totalCount: 0))

        // 既有「正在跑」為 0，但長任務有 2 列 → n = 2 且自動展開
        let n = RunningPanelHeaderLogic.totalCount(activeChats: 0, aggregatedCount: 0, longTaskCount: 2)
        XCTAssertEqual(n, 2)
        XCTAssertTrue(RunningPanelHeaderLogic.isExpanded(userOverride: nil, totalCount: n))

        // 既有與長任務相加
        XCTAssertEqual(RunningPanelHeaderLogic.totalCount(activeChats: 2, aggregatedCount: 3, longTaskCount: 4), 9)

        // 使用者手動覆寫展開／收合狀態時應優先尊重
        XCTAssertFalse(RunningPanelHeaderLogic.isExpanded(userOverride: false, totalCount: 5))
        XCTAssertTrue(RunningPanelHeaderLogic.isExpanded(userOverride: true, totalCount: 0))
    }

    func testCollapsedPanelStillCleansUpViaMirrorOwnTimer() {
        // 模擬面板收合（無 ActivityBlock、無 progressTick）：鏡像自己的 timer 仍會清理打勾 3 秒與逾時列
        let clock = FakeClock()
        let source = FakeNotificationSource()
        let mirror = PetProgressMirror(
            notificationName: "test.collapsed",
            source: source,
            clock: clock,
            throttleInterval: 0,
            timerInterval: 0.05,
            logSink: { _, _ in }
        )

        source.post(userInfo: ["cmd": "start", "id": "c-done"])
        source.post(userInfo: ["cmd": "done", "id": "c-done"])
        XCTAssertEqual(RunningPanelHeaderLogic.totalCount(activeChats: 0, aggregatedCount: 0, longTaskCount: mirror.tasks.count), 1)
        XCTAssertTrue(mirror.isTimerRunning)

        // 推進假時鐘滿 3 秒，讓鏡像自己的 timer 觸發清理（不呼叫 sweepNow）
        clock.advance(by: 3.1)
        let cleaned = expectation(description: "鏡像自有計時器於收合時自動移除已完成列")
        let cancellable = mirror.$tasks.sink { tasks in
            if tasks.isEmpty { cleaned.fulfill() }
        }
        defer { cancellable.cancel() }

        wait(for: [cleaned], timeout: 2.0)
        XCTAssertEqual(RunningPanelHeaderLogic.totalCount(activeChats: 0, aggregatedCount: 0, longTaskCount: mirror.tasks.count), 0)
        XCTAssertFalse(mirror.isTimerRunning)
    }
}
