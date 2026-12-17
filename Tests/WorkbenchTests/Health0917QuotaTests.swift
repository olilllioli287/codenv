import AppKit
import Darwin
import Foundation
import XCTest
@testable import Workbench

final class Health0917QuotaTests: XCTestCase {
    private var tempDirs: [URL] = []
    private var chmodRestoreTargets: [(URL, mode_t)] = []
    private var loggedEvents: [(String, String)] = []
    private let logLock = NSLock()

    override func setUp() {
        super.setUp()
        logLock.lock()
        loggedEvents = []
        logLock.unlock()
        EventLog.testSink = { [weak self] cat, msg in
            guard let self else { return }
            self.logLock.lock()
            self.loggedEvents.append((cat, msg))
            self.logLock.unlock()
        }
    }

    override func tearDown() {
        EventLog.testSink = nil
        for (url, mode) in chmodRestoreTargets.reversed() {
            _ = Darwin.chmod(url.path, mode)
        }
        chmodRestoreTargets.removeAll()
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempDir(prefix: String = "health0917-quota") throws -> URL {
        let base = URL(fileURLWithPath: "/private/tmp/claude-\(getuid())", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let dir = base.appendingPathComponent("\(prefix)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private func setMode(_ mode: mode_t, on url: URL, restoreTo restoreMode: mode_t) {
        chmodRestoreTargets.append((url, restoreMode))
        XCTAssertEqual(Darwin.chmod(url.path, mode), 0, "設定權限 \(String(mode, radix: 8)) 失敗：\(url.path)")
    }

    private func makeDate(
        year: Int,
        month: Int,
        day: Int,
        hour: Int,
        minute: Int,
        second: Int = 0,
        tz: TimeZone
    ) -> Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = tz
        return cal.date(from: DateComponents(
            calendar: cal,
            timeZone: tz,
            year: year,
            month: month,
            day: day,
            hour: hour,
            minute: minute,
            second: second
        ))!
    }

    private func makeRateLimitEvent(text: String) -> [String: Any] {
        [
            "type": "assistant",
            "isApiErrorMessage": true,
            "error": "rate_limit",
            "apiErrorStatus": 429,
            "message": [
                "role": "assistant",
                "model": "<synthetic>",
                "content": [["type": "text", "text": text]],
            ],
        ]
    }

    // MARK: - #7 QuotaWakeStore.init 未區分 lstat 的 ENOENT 與非 ENOENT 錯誤

    func testH07_initLstatNonENOENTEntersProtectOriginalMode() throws {
        let dir = try makeTempDir(prefix: "h07-lstat")
        let utc = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 0, tz: utc)
        let chiefID = UUID()

        // (A) 主檔所在目錄權限異常（EACCES）：不可誤判為空白檔，須進入 protectOriginal 且權限恢復後不得覆寫原檔
        if geteuid() != 0 {
            let lockedDir = dir.appendingPathComponent("locked", isDirectory: true)
            try FileManager.default.createDirectory(at: lockedDir, withIntermediateDirectories: true)
            let lockedURL = lockedDir.appendingPathComponent(QuotaWakeStore.defaultFileName)
            let originalJSON = """
            {
              "version": 1,
              "records": [
                {
                  "conversationID": "\(chiefID.uuidString)",
                  "role": "commander",
                  "attempts": 2,
                  "lastHitAt": "2026-12-02T03:00:00Z"
                }
              ]
            }
            """
            let originalData = Data(originalJSON.utf8)
            try originalData.write(to: lockedURL)

            setMode(0o000, on: lockedDir, restoreTo: 0o700)
            defer { _ = Darwin.chmod(lockedDir.path, 0o700) }

            var st = stat()
            let statRC = Darwin.lstat(lockedURL.path, &st)
            let statErr = errno
            XCTAssertEqual(statRC, -1)
            XCTAssertEqual(statErr, EACCES)

            let store = QuotaWakeStore(fileURL: lockedURL, nowProvider: { now }, defaultTimeZoneProvider: { utc })
            store.roleOf = { $0 == chiefID ? .commander : nil }
            XCTAssertTrue(store.protectOriginal, "主檔 lstat 因 EACCES 失敗時必須進入 protectOriginal 停用模式")

            XCTAssertEqual(Darwin.chmod(lockedDir.path, 0o700), 0)
            let evt = makeRateLimitEvent(text: "You've hit your 5-hour limit · resets 3:50am (UTC)")
            XCTAssertEqual(
                store.handleRateLimitEvent(evt, for: chiefID),
                .ignoredProtected,
                "目錄恢復可存取後，已停用的 store 絕不可覆寫原檔並將 attempts 歸零"
            )
            XCTAssertEqual(try Data(contentsOf: lockedURL), originalData, "原 quota-wakes.json 內容不可被覆寫")
        }

        // (B) 主檔路徑組件非目錄（ENOTDIR）：同樣必須進入 protectOriginal 停用模式
        let blockerFile = dir.appendingPathComponent("not-a-directory")
        try Data("blocker".utf8).write(to: blockerFile)
        let enotdirURL = blockerFile.appendingPathComponent(QuotaWakeStore.defaultFileName)
        var enotdirSt = stat()
        let enotdirRC = Darwin.lstat(enotdirURL.path, &enotdirSt)
        let enotdirErr = errno
        XCTAssertEqual(enotdirRC, -1)
        XCTAssertEqual(enotdirErr, ENOTDIR)

        let enotdirStore = QuotaWakeStore(fileURL: enotdirURL, nowProvider: { now }, defaultTimeZoneProvider: { utc })
        XCTAssertTrue(enotdirStore.protectOriginal, "主檔 lstat 因 ENOTDIR 失敗時必須進入 protectOriginal 停用模式")

        // (C) 主檔存在可讀，但旁路作廢檔 lstat 非 ENOENT 失敗（ENAMETOOLONG）：必須停用並清空排程，避免已作廢排程復活
        let longBase = String(repeating: "q", count: 245) // 245 + ".json" = 250 <= NAME_MAX(255)
        let longFileURL = dir.appendingPathComponent("\(longBase).json")
        let longCancelledURL = QuotaWakeStore.cancelledFileURL(for: longFileURL) // 245 + ".cancelled.json" = 260 > 255
        let dueJSON = """
        {
          "version": 1,
          "records": [
            {
              "conversationID": "\(chiefID.uuidString)",
              "role": "commander",
              "resetAt": "2026-12-02T03:50:00Z",
              "wakeAt": "2026-12-02T03:51:30Z",
              "attempts": 0,
              "lastHitAt": "2026-12-02T03:00:00Z"
            }
          ]
        }
        """
        try Data(dueJSON.utf8).write(to: longFileURL)

        var mainSt = stat()
        let mainRC = Darwin.lstat(longFileURL.path, &mainSt)
        XCTAssertEqual(mainRC, 0)
        var cancelSt = stat()
        let cancelRC = Darwin.lstat(longCancelledURL.path, &cancelSt)
        let cancelErr = errno
        XCTAssertEqual(cancelRC, -1)
        XCTAssertEqual(cancelErr, ENAMETOOLONG)

        let dueNow = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 52, tz: utc)
        let cancelErrStore = QuotaWakeStore(fileURL: longFileURL, nowProvider: { dueNow }, defaultTimeZoneProvider: { utc })
        cancelErrStore.preflight = { _ in .ready }
        var delivered = 0
        cancelErrStore.deliver = { _, _ in
            delivered += 1
            return true
        }
        XCTAssertTrue(cancelErrStore.protectOriginal, "旁路作廢檔 lstat 非 ENOENT 失敗時必須進入 protectOriginal 停用模式")
        XCTAssertTrue(cancelErrStore.records.isEmpty, "無法確認旁路作廢檔時必須清空已載入排程")
        XCTAssertTrue(cancelErrStore.tick().isEmpty)
        XCTAssertEqual(delivered, 0)
    }

    // MARK: - #14 tick() 與達上限清理寫檔失敗未寫旁路作廢檔，重開後舊排程復活

    func testH14_tickAndExhaustedCancelSaveFailureWritesCancellationTombstone() throws {
        let dir = try makeTempDir(prefix: "h14-tombstone")
        let taipei = try XCTUnwrap(TimeZone(identifier: "Asia/Taipei"))
        let utc = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let evt = makeRateLimitEvent(text: "You've hit your 5-hour limit · resets 3:50am (Asia/Taipei)")

        // (A) .drop：主檔唯讀（0o444）時須寫入旁路作廢檔，重開後不得復活
        do {
            var now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 0, tz: taipei)
            let url = dir.appendingPathComponent("drop-quota-wakes.json")
            let id = UUID()
            let store = QuotaWakeStore(fileURL: url, nowProvider: { now }, defaultTimeZoneProvider: { taipei })
            store.roleOf = { $0 == id ? .commander : nil }
            guard case .scheduled = store.handleRateLimitEvent(evt, for: id) else {
                return XCTFail("應先建立 5 小時排程")
            }

            setMode(0o444, on: url, restoreTo: 0o600)
            defer { _ = Darwin.chmod(url.path, 0o600) }

            now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 52, tz: taipei)
            store.preflight = { _ in .drop(reason: "聊天室已封存") }
            XCTAssertTrue(store.tick().isEmpty)
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: store.cancelledFileURL.path),
                ".drop 寫入主檔失敗時應寫入旁路作廢檔"
            )

            now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 53, tz: taipei)
            let reopened = QuotaWakeStore(fileURL: url, nowProvider: { now }, defaultTimeZoneProvider: { taipei })
            reopened.preflight = { _ in .ready }
            var delivered = 0
            reopened.deliver = { _, _ in delivered += 1; return true }

            XCTAssertNil(reopened.record(for: id), "重開後已 .drop 的紀錄不應復活")
            XCTAssertEqual(Darwin.chmod(url.path, 0o600), 0)
            XCTAssertTrue(reopened.tick().isEmpty)
            XCTAssertEqual(delivered, 0)
        }

        // (B) .cancelKeepAttempts：主檔唯讀時須寫入旁路作廢檔，重開後不得復活且保留 attempts
        do {
            var now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 0, tz: taipei)
            let url = dir.appendingPathComponent("cancel-keep-quota-wakes.json")
            let id = UUID()
            let store = QuotaWakeStore(fileURL: url, nowProvider: { now }, defaultTimeZoneProvider: { taipei })
            store.roleOf = { $0 == id ? .commander : nil }
            store.preflight = { _ in .ready }
            store.deliver = { _, _ in true }

            guard case .scheduled = store.handleRateLimitEvent(evt, for: id) else {
                return XCTFail("應先建立第 1 次排程")
            }
            now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 51, second: 30, tz: taipei)
            XCTAssertEqual(store.tick(), [id])
            XCTAssertEqual(store.record(for: id)?.attempts, 1)

            now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 55, tz: taipei)
            let evt2 = makeRateLimitEvent(text: "You've hit your 5-hour limit · resets 4:00am (Asia/Taipei)")
            guard case .scheduled = store.handleRateLimitEvent(evt2, for: id) else {
                return XCTFail("應建立第 2 次排程")
            }

            setMode(0o444, on: url, restoreTo: 0o600)
            defer { _ = Darwin.chmod(url.path, 0o600) }

            now = makeDate(year: 2026, month: 12, day: 2, hour: 4, minute: 5, tz: taipei)
            store.preflight = { _ in .cancelKeepAttempts(reason: "已改為非 Claude 引擎") }
            XCTAssertTrue(store.tick().isEmpty)
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: store.cancelledFileURL.path),
                ".cancelKeepAttempts 寫入主檔失敗時應寫入旁路作廢檔"
            )

            now = makeDate(year: 2026, month: 12, day: 2, hour: 4, minute: 6, tz: taipei)
            let reopened = QuotaWakeStore(fileURL: url, nowProvider: { now }, defaultTimeZoneProvider: { taipei })
            reopened.preflight = { _ in .ready }
            var delivered = 0
            reopened.deliver = { _, _ in delivered += 1; return true }

            XCTAssertNil(reopened.record(for: id)?.wakeAt, "重開後已取消的排程時間不應復活")
            XCTAssertEqual(reopened.record(for: id)?.attempts, 1, "重開後仍應保留已用次數")
            XCTAssertEqual(Darwin.chmod(url.path, 0o600), 0)
            XCTAssertTrue(reopened.tick().isEmpty)
            XCTAssertEqual(delivered, 0)
        }

        // (C) 逾期超過 6 小時：主檔唯讀時須寫入旁路作廢檔，重開後不得復活並重複通知
        do {
            var now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 0, tz: taipei)
            let url = dir.appendingPathComponent("overdue-quota-wakes.json")
            let id = UUID()
            let store = QuotaWakeStore(fileURL: url, nowProvider: { now }, defaultTimeZoneProvider: { taipei })
            store.roleOf = { $0 == id ? .commander : nil }
            guard case .scheduled(let wakeAt, _) = store.handleRateLimitEvent(evt, for: id) else {
                return XCTFail("應先建立排程")
            }

            setMode(0o444, on: url, restoreTo: 0o600)
            defer { _ = Darwin.chmod(url.path, 0o600) }

            now = wakeAt.addingTimeInterval(QuotaWakeStore.maxOverdueSeconds + 60)
            XCTAssertTrue(store.tick().isEmpty)
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: store.cancelledFileURL.path),
                "逾期清除寫入主檔失敗時應寫入旁路作廢檔"
            )

            now = now.addingTimeInterval(60)
            let reopened = QuotaWakeStore(fileURL: url, nowProvider: { now }, defaultTimeZoneProvider: { taipei })
            reopened.preflight = { _ in .ready }
            var reopenedNotices: [(UUID, String, Bool)] = []
            reopened.notifyPane = { cid, msg, unread in reopenedNotices.append((cid, msg, unread)) }
            var delivered = 0
            reopened.deliver = { _, _ in delivered += 1; return true }

            XCTAssertNil(reopened.record(for: id)?.wakeAt, "重開後逾期排程不應復活")
            XCTAssertEqual(Darwin.chmod(url.path, 0o600), 0)
            XCTAssertTrue(reopened.tick().isEmpty)
            XCTAssertEqual(delivered, 0)
            XCTAssertTrue(reopenedNotices.isEmpty, "重開後不應對同一筆逾期排程重複推播未讀通知")
        }

        // (D) tick() 中 attempts >= maxAttempts 清理殘留 wakeAt 寫檔失敗時須寫入旁路作廢檔
        do {
            let url = dir.appendingPathComponent("exhausted-tick-quota-wakes.json")
            let id = UUID()
            let json = """
            {
              "version": 1,
              "records": [
                {
                  "conversationID": "\(id.uuidString)",
                  "role": "commander",
                  "resetAt": "2026-12-02T03:50:00Z",
                  "wakeAt": "2026-12-02T03:51:30Z",
                  "attempts": 2,
                  "lastHitAt": "2026-12-02T03:00:00Z"
                }
              ]
            }
            """
            try Data(json.utf8).write(to: url)
            setMode(0o444, on: url, restoreTo: 0o600)
            defer { _ = Darwin.chmod(url.path, 0o600) }

            let now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 52, tz: utc)
            let store = QuotaWakeStore(fileURL: url, nowProvider: { now }, defaultTimeZoneProvider: { utc })
            XCTAssertTrue(store.tick().isEmpty)
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: store.cancelledFileURL.path),
                "tick() 達上限清除殘留 wakeAt 寫入失敗時應寫入旁路作廢檔"
            )

            let reopened = QuotaWakeStore(fileURL: url, nowProvider: { now.addingTimeInterval(60) }, defaultTimeZoneProvider: { utc })
            XCTAssertNil(reopened.record(for: id)?.wakeAt, "重開後達上限紀錄的殘留 wakeAt 不應復活")
            XCTAssertEqual(reopened.record(for: id)?.attempts, 2)
        }

        // (E) handleRateLimitEvent 達上限清除殘留 wakeAt 寫檔失敗時亦須寫入旁路作廢檔
        do {
            let url = dir.appendingPathComponent("exhausted-hit-quota-wakes.json")
            let id = UUID()
            let json = """
            {
              "version": 1,
              "records": [
                {
                  "conversationID": "\(id.uuidString)",
                  "role": "commander",
                  "resetAt": "2026-12-02T03:50:00Z",
                  "wakeAt": "2026-12-02T03:51:30Z",
                  "attempts": 2,
                  "lastHitAt": "2026-12-02T03:00:00Z"
                }
              ]
            }
            """
            try Data(json.utf8).write(to: url)
            setMode(0o444, on: url, restoreTo: 0o600)
            defer { _ = Darwin.chmod(url.path, 0o600) }

            let now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 10, tz: utc)
            let store = QuotaWakeStore(fileURL: url, nowProvider: { now }, defaultTimeZoneProvider: { utc })
            store.roleOf = { $0 == id ? .commander : nil }
            let utcEvt = makeRateLimitEvent(text: "You've hit your 5-hour limit · resets 3:50am (UTC)")
            XCTAssertEqual(store.handleRateLimitEvent(utcEvt, for: id), .exhausted)
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: store.cancelledFileURL.path),
                "handleRateLimitEvent 達上限清除殘留 wakeAt 寫入失敗時應寫入旁路作廢檔"
            )

            let reopened = QuotaWakeStore(fileURL: url, nowProvider: { now.addingTimeInterval(60) }, defaultTimeZoneProvider: { utc })
            XCTAssertNil(reopened.record(for: id)?.wakeAt, "重開後達上限紀錄的殘留 wakeAt 不應復活")
            XCTAssertEqual(reopened.record(for: id)?.attempts, 2)
        }
    }

    // MARK: - #23 再次撞 5 小時上限寫檔失敗回滾舊 wakeAt 後，tick() 仍誤送訊

    func testH23_rehitSaveFailureDoesNotDeliverRolledBackSchedule() throws {
        let dir = try makeTempDir(prefix: "h23-rehit-save-fail")
        let taipei = try XCTUnwrap(TimeZone(identifier: "Asia/Taipei"))
        var now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 0, tz: taipei)
        let storeURL = dir.appendingPathComponent(QuotaWakeStore.defaultFileName)
        let chiefID = UUID()

        let store = QuotaWakeStore(fileURL: storeURL, nowProvider: { now }, defaultTimeZoneProvider: { taipei })
        store.roleOf = { $0 == chiefID ? .commander : nil }
        store.preflight = { _ in .ready }
        var deliveredCount = 0
        store.deliver = { _, _ in
            deliveredCount += 1
            return true
        }
        var notices: [(UUID, String, Bool)] = []
        store.notifyPane = { id, msg, unread in notices.append((id, msg, unread)) }

        // 第 1 次撞限額成功落盤 T1 = 03:51:30
        let firstEvt = makeRateLimitEvent(text: "You've hit your 5-hour limit · resets 3:50am (Asia/Taipei)")
        guard case .scheduled(let wake1, _) = store.handleRateLimitEvent(firstEvt, for: chiefID) else {
            return XCTFail("第 1 次撞限額應排程成功")
        }
        XCTAssertEqual(wake1, makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 51, second: 30, tz: taipei))

        // T1 前再次撞限額但寫檔暫時失敗：已告知使用者未排程，isWaitingForQuotaReset 為 false
        now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 10, tz: taipei)
        notices.removeAll()
        store.writeOverride = { _, _ in false }
        let secondEvt = makeRateLimitEvent(text: "You've hit your 5-hour limit · resets 4:30am (Asia/Taipei)")
        XCTAssertEqual(store.handleRateLimitEvent(secondEvt, for: chiefID), .saveFailed)
        XCTAssertFalse(store.isWaitingForQuotaReset(chiefID, now: now))
        XCTAssertTrue(store.hasUnscheduledRateLimit(chiefID, now: now))
        XCTAssertTrue(notices.contains { $0.0 == chiefID && $0.1.contains("未排程自動接續") && $0.2 == true })

        // 恢復可寫並推進到舊排程時刻 T1：tick() 絕不可依回滾的舊 wakeAt 自動送訊
        store.writeOverride = nil
        now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 52, tz: taipei)
        let sent = store.tick()
        XCTAssertTrue(sent.isEmpty, "已列入 unscheduledRateLimitIDs 且告知未排程的對話，tick() 不可依舊 wakeAt 自動送訊")
        XCTAssertEqual(deliveredCount, 0)
        XCTAssertEqual(store.record(for: chiefID)?.attempts, 0, "不可因誤送而消耗接續次數")
        XCTAssertTrue(store.hasUnscheduledRateLimit(chiefID, now: now))
    }

    // MARK: - #24 start() 與 didWakeNotification 的延遲 asyncAfter 在 stop() 後未取消

    func testH24_stopCancelsPendingStartAndWakeAsyncAfterTicks() throws {
        let dir = try makeTempDir(prefix: "h24-stop-cancel")
        let taipei = try XCTUnwrap(TimeZone(identifier: "Asia/Taipei"))
        let evt = makeRateLimitEvent(text: "You've hit your 5-hour limit · resets 3:50am (Asia/Taipei)")

        // (A) start() 後立即 stop()：先前排入的啟動延遲 tick 不得再觸發
        do {
            var now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 0, tz: taipei)
            let url = dir.appendingPathComponent("start-stop.json")
            let chiefID = UUID()
            let store = QuotaWakeStore(fileURL: url, nowProvider: { now }, defaultTimeZoneProvider: { taipei })
            store.roleOf = { $0 == chiefID ? .commander : nil }
            store.preflight = { _ in .ready }
            var delivered = 0
            store.deliver = { _, _ in delivered += 1; return true }

            guard case .scheduled = store.handleRateLimitEvent(evt, for: chiefID) else {
                return XCTFail("應先建立排程")
            }

            now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 52, tz: taipei)
            store.wakeNotificationCenterOverride = NotificationCenter()
            store.startupTickDelay = 0.05
            defer { store.stop() }

            store.start()
            store.stop()

            let settled = expectation(description: "wait past startupTickDelay")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                settled.fulfill()
            }
            wait(for: [settled], timeout: 2.0)

            XCTAssertEqual(delivered, 0, "stop() 後不應再執行 start() 排入的延遲 tick")
            XCTAssertEqual(store.record(for: chiefID)?.attempts, 0)
        }

        // (B) didWakeNotification 觸發後於延遲期內 stop()：喚醒延遲 tick 不得再觸發
        do {
            var now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 0, tz: taipei)
            let url = dir.appendingPathComponent("wake-stop.json")
            let chiefID = UUID()
            let store = QuotaWakeStore(fileURL: url, nowProvider: { now }, defaultTimeZoneProvider: { taipei })
            store.roleOf = { $0 == chiefID ? .commander : nil }
            store.preflight = { _ in .ready }
            var delivered = 0
            store.deliver = { _, _ in delivered += 1; return true }

            guard case .scheduled = store.handleRateLimitEvent(evt, for: chiefID) else {
                return XCTFail("應先建立排程")
            }

            now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 52, tz: taipei)
            let fakeCenter = NotificationCenter()
            store.wakeNotificationCenterOverride = fakeCenter
            store.startupTickDelay = 60
            store.wakeTickDelay = 0.2
            defer { store.stop() }

            store.start()
            fakeCenter.post(name: NSWorkspace.didWakeNotification, object: nil)

            // 確認 didWakeNotification 觀察者已在主佇列排入延遲閉包後，再於到期前呼叫 stop()
            let observerFlushed = expectation(description: "wake observer flushed")
            OperationQueue.main.addOperation {
                observerFlushed.fulfill()
            }
            wait(for: [observerFlushed], timeout: 2.0)

            store.stop()

            let settled = expectation(description: "wait past wakeTickDelay")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                settled.fulfill()
            }
            wait(for: [settled], timeout: 2.0)

            XCTAssertEqual(delivered, 0, "stop() 後不應再執行 didWakeNotification 排入的延遲 tick")
            XCTAssertEqual(store.record(for: chiefID)?.attempts, 0)
        }
    }

    // MARK: - #26 重開後 hasUnscheduledRateLimit 對達 2 次上限、逾期逾 6 小時與殘留達上限 wakeAt 誤回 false

    func testH26_hasUnscheduledRateLimitPersistsExhaustedOverdueAndResidualMaxAttempts() throws {
        let dir = try makeTempDir(prefix: "h26-unscheduled-restart")
        let taipei = try XCTUnwrap(TimeZone(identifier: "Asia/Taipei"))
        let utc = try XCTUnwrap(TimeZone(secondsFromGMT: 0))

        // (A) 達 2 次接續上限並存檔後重開 App：hasUnscheduledRateLimit 仍應為 true
        do {
            var now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 0, tz: taipei)
            let url = dir.appendingPathComponent("exhausted.json")
            let id = UUID()
            let store = QuotaWakeStore(fileURL: url, nowProvider: { now }, defaultTimeZoneProvider: { taipei })
            store.roleOf = { $0 == id ? .commander : nil }
            store.preflight = { _ in .ready }
            store.deliver = { _, _ in true }

            let evt1 = makeRateLimitEvent(text: "You've hit your 5-hour limit · resets 3:50am (Asia/Taipei)")
            guard case .scheduled = store.handleRateLimitEvent(evt1, for: id) else {
                return XCTFail("第 1 次應排程成功")
            }
            now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 51, second: 30, tz: taipei)
            XCTAssertEqual(store.tick(), [id])

            now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 55, tz: taipei)
            let evt2 = makeRateLimitEvent(text: "You've hit your 5-hour limit · resets 4:00am (Asia/Taipei)")
            guard case .scheduled = store.handleRateLimitEvent(evt2, for: id) else {
                return XCTFail("第 2 次應排程成功")
            }
            now = makeDate(year: 2026, month: 12, day: 2, hour: 4, minute: 5, tz: taipei)
            XCTAssertEqual(store.tick(), [id])

            now = makeDate(year: 2026, month: 12, day: 2, hour: 4, minute: 10, tz: taipei)
            XCTAssertEqual(store.handleRateLimitEvent(evt2, for: id), .exhausted)
            XCTAssertTrue(store.hasUnscheduledRateLimit(id, now: now))

            let reopened = QuotaWakeStore(fileURL: url, nowProvider: { now.addingTimeInterval(60) }, defaultTimeZoneProvider: { taipei })
            XCTAssertFalse(reopened.isWaitingForQuotaReset(id, now: now.addingTimeInterval(60)))
            XCTAssertTrue(
                reopened.hasUnscheduledRateLimit(id, now: now.addingTimeInterval(60)),
                "達 2 次上限存檔並重開 App 後，hasUnscheduledRateLimit 仍應回傳 true"
            )
        }

        // (B) 逾期超過 6 小時並存檔後重開 App：hasUnscheduledRateLimit 仍應為 true
        do {
            var now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 0, tz: taipei)
            let url = dir.appendingPathComponent("overdue.json")
            let id = UUID()
            let store = QuotaWakeStore(fileURL: url, nowProvider: { now }, defaultTimeZoneProvider: { taipei })
            store.roleOf = { $0 == id ? .areaLead : nil }
            let evt = makeRateLimitEvent(text: "You've hit your 5-hour limit · resets 3:50am (Asia/Taipei)")
            guard case .scheduled(let wakeAt, _) = store.handleRateLimitEvent(evt, for: id) else {
                return XCTFail("應先排程成功")
            }

            now = wakeAt.addingTimeInterval(QuotaWakeStore.maxOverdueSeconds + 60)
            XCTAssertTrue(store.tick().isEmpty)
            XCTAssertNotNil(store.record(for: id)?.expiredNotifiedAt)
            XCTAssertTrue(store.hasUnscheduledRateLimit(id, now: now))

            let reopened = QuotaWakeStore(fileURL: url, nowProvider: { now.addingTimeInterval(60) }, defaultTimeZoneProvider: { taipei })
            XCTAssertFalse(reopened.isWaitingForQuotaReset(id, now: now.addingTimeInterval(60)))
            XCTAssertTrue(
                reopened.hasUnscheduledRateLimit(id, now: now.addingTimeInterval(60)),
                "逾期超過 6 小時存檔並重開 App 後，hasUnscheduledRateLimit 仍應回傳 true"
            )
        }

        // (C) 磁碟紀錄 attempts >= maxAttempts 且殘留未逾期 wakeAt：isWaitingForQuotaReset 為 false、hasUnscheduledRateLimit 應為 true
        do {
            let url = dir.appendingPathComponent("residual-max-attempts.json")
            let id = UUID()
            let json = """
            {
              "version": 1,
              "records": [
                {
                  "conversationID": "\(id.uuidString)",
                  "role": "commander",
                  "resetAt": "2026-12-02T03:50:00Z",
                  "wakeAt": "2026-12-02T03:51:30Z",
                  "attempts": 2,
                  "lastHitAt": "2026-12-02T03:00:00Z"
                }
              ]
            }
            """
            try Data(json.utf8).write(to: url)

            let now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 0, tz: utc)
            let store = QuotaWakeStore(fileURL: url, nowProvider: { now }, defaultTimeZoneProvider: { utc })
            XCTAssertFalse(store.isWaitingForQuotaReset(id, now: now))
            XCTAssertTrue(
                store.hasUnscheduledRateLimit(id, now: now),
                "磁碟紀錄 attempts >= maxAttempts 且殘留 wakeAt 時，hasUnscheduledRateLimit 應回傳 true"
            )
        }
    }

    // MARK: - #27 主檔唯讀時收到每週／無法解析限額，重開套用旁路作廢檔不得把 unscheduledLimitKind 洗成 nil

    func testH27_weeklyAndUnparseableTombstonePreservesUnscheduledLimitKindAcrossRestart() throws {
        let dir = try makeTempDir(prefix: "h27-tombstone-kind")
        let taipei = try XCTUnwrap(TimeZone(identifier: "Asia/Taipei"))
        var now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 0, tz: taipei)
        let storeURL = dir.appendingPathComponent(QuotaWakeStore.defaultFileName)
        let idWeekly = UUID()
        let idUnparseable = UUID()

        let store = QuotaWakeStore(fileURL: storeURL, nowProvider: { now }, defaultTimeZoneProvider: { taipei })
        store.roleOf = { id in
            if id == idWeekly { return .commander }
            if id == idUnparseable { return .areaLead }
            return nil
        }

        // 先在主檔寫入兩筆既有 5 小時排程
        let fiveHourEvt = makeRateLimitEvent(text: "You've hit your 5-hour limit · resets 3:50am (Asia/Taipei)")
        guard case .scheduled = store.handleRateLimitEvent(fiveHourEvt, for: idWeekly),
              case .scheduled = store.handleRateLimitEvent(fiveHourEvt, for: idUnparseable) else {
            return XCTFail("應先建立既有 5 小時排程")
        }

        // 主檔改為唯讀（目錄仍可寫），再分別收到每週上限與無法解析限額
        setMode(0o444, on: storeURL, restoreTo: 0o600)
        defer { _ = Darwin.chmod(storeURL.path, 0o600) }

        now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 10, tz: taipei)
        let weeklyEvt = makeRateLimitEvent(text: "You've hit your weekly limit · resets Dec 5 at 4pm (Asia/Taipei)")
        let unparseableEvt = makeRateLimitEvent(text: "You've hit your 5-hour limit · resets later today")
        XCTAssertEqual(store.handleRateLimitEvent(weeklyEvt, for: idWeekly), .weeklyLimitNotified)
        XCTAssertEqual(store.handleRateLimitEvent(unparseableEvt, for: idUnparseable), .unparseableNotified)
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.cancelledFileURL.path))
        XCTAssertEqual(store.record(for: idWeekly)?.unscheduledLimitKind, .weeklyOrDateLimit)
        XCTAssertEqual(store.record(for: idUnparseable)?.unscheduledLimitKind, .unparseable)

        // 重開 App 套用旁路作廢檔：舊排程須維持取消，且 unscheduledLimitKind 不得被洗成 nil
        now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 15, tz: taipei)
        let reopened = QuotaWakeStore(fileURL: storeURL, nowProvider: { now }, defaultTimeZoneProvider: { taipei })
        XCTAssertNil(reopened.record(for: idWeekly)?.wakeAt)
        XCTAssertEqual(
            reopened.record(for: idWeekly)?.unscheduledLimitKind,
            .weeklyOrDateLimit,
            "套用旁路作廢檔後應保留每週上限的 unscheduledLimitKind"
        )
        XCTAssertTrue(reopened.hasUnscheduledRateLimit(idWeekly, now: now))

        XCTAssertNil(reopened.record(for: idUnparseable)?.wakeAt)
        XCTAssertEqual(
            reopened.record(for: idUnparseable)?.unscheduledLimitKind,
            .unparseable,
            "套用旁路作廢檔後應保留無法解析限額的 unscheduledLimitKind"
        )
        XCTAssertTrue(reopened.hasUnscheduledRateLimit(idUnparseable, now: now))

        // 恢復主檔可寫並同步落盤後，再次重開仍須保留 unscheduledLimitKind
        XCTAssertEqual(Darwin.chmod(storeURL.path, 0o600), 0)
        now = makeDate(year: 2026, month: 12, day: 2, hour: 4, minute: 0, tz: taipei)
        XCTAssertTrue(reopened.tick().isEmpty)
        XCTAssertFalse(reopened.unsaved)

        let reopenedSynced = QuotaWakeStore(fileURL: storeURL, nowProvider: { now }, defaultTimeZoneProvider: { taipei })
        XCTAssertEqual(reopenedSynced.record(for: idWeekly)?.unscheduledLimitKind, .weeklyOrDateLimit)
        XCTAssertTrue(reopenedSynced.hasUnscheduledRateLimit(idWeekly, now: now))
        XCTAssertEqual(reopenedSynced.record(for: idUnparseable)?.unscheduledLimitKind, .unparseable)
        XCTAssertTrue(reopenedSynced.hasUnscheduledRateLimit(idUnparseable, now: now))
    }

    // MARK: - #26b 達上限／逾期旁路作廢檔與 tick 達上限分支重開後仍維持未排程狀態

    func testH26b_exhaustedAndOverdueTombstoneAndTickExhaustedPersistUnscheduledAcrossRestart() throws {
        let dir = try makeTempDir(prefix: "h26b-unscheduled-stopped")
        let taipei = try XCTUnwrap(TimeZone(identifier: "Asia/Taipei"))
        let utc = try XCTUnwrap(TimeZone(secondsFromGMT: 0))

        // (A) tick() 達上限分支寫檔成功後重開：unscheduledStopped 應落盤為 true 且不誤寫 exhaustedNotifiedAt
        do {
            let url = dir.appendingPathComponent("tick-exhausted-ok.json")
            let id = UUID()
            let json = """
            {
              "version": 1,
              "records": [
                {
                  "conversationID": "\(id.uuidString)",
                  "role": "commander",
                  "resetAt": "2026-12-02T03:50:00Z",
                  "wakeAt": "2026-12-02T03:51:30Z",
                  "attempts": 2,
                  "lastHitAt": "2026-12-02T03:00:00Z"
                }
              ]
            }
            """
            try Data(json.utf8).write(to: url)

            let now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 52, tz: utc)
            let store = QuotaWakeStore(fileURL: url, nowProvider: { now }, defaultTimeZoneProvider: { utc })
            XCTAssertTrue(store.tick().isEmpty)
            XCTAssertNil(store.record(for: id)?.wakeAt)
            XCTAssertEqual(store.record(for: id)?.unscheduledStopped, true)
            XCTAssertNil(store.record(for: id)?.exhaustedNotifiedAt)
            XCTAssertTrue(store.hasUnscheduledRateLimit(id, now: now))

            let reopenNow = now.addingTimeInterval(60)
            let reopened = QuotaWakeStore(fileURL: url, nowProvider: { reopenNow }, defaultTimeZoneProvider: { utc })
            XCTAssertNil(reopened.record(for: id)?.wakeAt)
            XCTAssertEqual(reopened.record(for: id)?.unscheduledStopped, true)
            XCTAssertNil(reopened.record(for: id)?.exhaustedNotifiedAt)
            XCTAssertFalse(reopened.isWaitingForQuotaReset(id, now: reopenNow))
            XCTAssertTrue(
                reopened.hasUnscheduledRateLimit(id, now: reopenNow),
                "tick() 達上限分支寫檔成功並重開後，hasUnscheduledRateLimit 仍應為 true"
            )
        }

        // (B) tick() 達上限分支主檔唯讀（寫入旁路作廢檔）後重開：須透過作廢檔保留 unscheduledStopped == true
        do {
            let url = dir.appendingPathComponent("tick-exhausted-tombstone.json")
            let id = UUID()
            let json = """
            {
              "version": 1,
              "records": [
                {
                  "conversationID": "\(id.uuidString)",
                  "role": "commander",
                  "resetAt": "2026-12-02T03:50:00Z",
                  "wakeAt": "2026-12-02T03:51:30Z",
                  "attempts": 2,
                  "lastHitAt": "2026-12-02T03:00:00Z"
                }
              ]
            }
            """
            try Data(json.utf8).write(to: url)
            setMode(0o444, on: url, restoreTo: 0o600)
            defer { _ = Darwin.chmod(url.path, 0o600) }

            let now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 52, tz: utc)
            let store = QuotaWakeStore(fileURL: url, nowProvider: { now }, defaultTimeZoneProvider: { utc })
            XCTAssertTrue(store.tick().isEmpty)
            XCTAssertTrue(FileManager.default.fileExists(atPath: store.cancelledFileURL.path))
            XCTAssertTrue(store.hasUnscheduledRateLimit(id, now: now))

            let reopenNow = now.addingTimeInterval(60)
            let reopened = QuotaWakeStore(fileURL: url, nowProvider: { reopenNow }, defaultTimeZoneProvider: { utc })
            XCTAssertNil(reopened.record(for: id)?.wakeAt)
            XCTAssertEqual(reopened.record(for: id)?.unscheduledStopped, true)
            XCTAssertTrue(reopened.hasUnscheduledRateLimit(id, now: reopenNow))
            XCTAssertTrue(reopened.unsaved)

            XCTAssertEqual(Darwin.chmod(url.path, 0o600), 0)
            XCTAssertTrue(reopened.tick().isEmpty)
            XCTAssertFalse(reopened.unsaved)
            XCTAssertFalse(FileManager.default.fileExists(atPath: reopened.cancelledFileURL.path))

            let synced = QuotaWakeStore(fileURL: url, nowProvider: { reopenNow.addingTimeInterval(60) }, defaultTimeZoneProvider: { utc })
            XCTAssertEqual(synced.record(for: id)?.unscheduledStopped, true)
            XCTAssertTrue(synced.hasUnscheduledRateLimit(id, now: reopenNow.addingTimeInterval(60)))
        }

        // (C) tick() 逾期超過 6 小時主檔唯讀（寫入旁路作廢檔）後重開：須保留 unscheduledStopped == true 且不重複通知
        do {
            var now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 0, tz: taipei)
            let url = dir.appendingPathComponent("tick-overdue-tombstone.json")
            let id = UUID()
            let store = QuotaWakeStore(fileURL: url, nowProvider: { now }, defaultTimeZoneProvider: { taipei })
            store.roleOf = { $0 == id ? .areaLead : nil }
            let evt = makeRateLimitEvent(text: "You've hit your 5-hour limit · resets 3:50am (Asia/Taipei)")
            guard case .scheduled(let wakeAt, _) = store.handleRateLimitEvent(evt, for: id) else {
                return XCTFail("應先排程成功")
            }

            setMode(0o444, on: url, restoreTo: 0o600)
            defer { _ = Darwin.chmod(url.path, 0o600) }

            now = wakeAt.addingTimeInterval(QuotaWakeStore.maxOverdueSeconds + 60)
            XCTAssertTrue(store.tick().isEmpty)
            XCTAssertTrue(FileManager.default.fileExists(atPath: store.cancelledFileURL.path))
            XCTAssertTrue(store.hasUnscheduledRateLimit(id, now: now))

            let reopenNow = now.addingTimeInterval(60)
            let reopened = QuotaWakeStore(fileURL: url, nowProvider: { reopenNow }, defaultTimeZoneProvider: { taipei })
            var reopenedNotices: [(UUID, String, Bool)] = []
            reopened.notifyPane = { cid, msg, unread in reopenedNotices.append((cid, msg, unread)) }
            XCTAssertNil(reopened.record(for: id)?.wakeAt)
            XCTAssertEqual(reopened.record(for: id)?.unscheduledStopped, true)
            XCTAssertTrue(reopened.hasUnscheduledRateLimit(id, now: reopenNow))

            XCTAssertEqual(Darwin.chmod(url.path, 0o600), 0)
            XCTAssertTrue(reopened.tick().isEmpty)
            XCTAssertFalse(reopened.unsaved)
            XCTAssertTrue(reopenedNotices.isEmpty)

            let synced = QuotaWakeStore(fileURL: url, nowProvider: { reopenNow.addingTimeInterval(60) }, defaultTimeZoneProvider: { taipei })
            XCTAssertEqual(synced.record(for: id)?.unscheduledStopped, true)
            XCTAssertTrue(synced.hasUnscheduledRateLimit(id, now: reopenNow.addingTimeInterval(60)))
        }

        // (D) handleRateLimitEvent 達上限時主檔唯讀（有殘留 wakeAt 與無 wakeAt 兩種情境）：均須寫作廢檔並於重開後維持 true
        for (suffix, withResidualWake) in [("with-wake", true), ("no-wake", false)] {
            let url = dir.appendingPathComponent("hit-exhausted-\(suffix).json")
            let id = UUID()
            let wakeFields = withResidualWake
                ? "\"resetAt\": \"2026-12-02T03:50:00Z\",\n                  \"wakeAt\": \"2026-12-02T03:51:30Z\","
                : ""
            let json = """
            {
              "version": 1,
              "records": [
                {
                  "conversationID": "\(id.uuidString)",
                  "role": "commander",
                  \(wakeFields)
                  "attempts": 2,
                  "lastHitAt": "2026-12-02T03:00:00Z"
                }
              ]
            }
            """
            try Data(json.utf8).write(to: url)
            setMode(0o444, on: url, restoreTo: 0o600)
            defer { _ = Darwin.chmod(url.path, 0o600) }

            let now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 10, tz: utc)
            let store = QuotaWakeStore(fileURL: url, nowProvider: { now }, defaultTimeZoneProvider: { utc })
            store.roleOf = { $0 == id ? .commander : nil }
            let evt = makeRateLimitEvent(text: "You've hit your 5-hour limit · resets 3:50am (UTC)")
            XCTAssertEqual(store.handleRateLimitEvent(evt, for: id), .exhausted)
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: store.cancelledFileURL.path),
                "handleRateLimitEvent 達上限寫檔失敗（\(suffix)）時應寫入旁路作廢檔"
            )

            let reopenNow = now.addingTimeInterval(60)
            let reopened = QuotaWakeStore(fileURL: url, nowProvider: { reopenNow }, defaultTimeZoneProvider: { utc })
            XCTAssertNil(reopened.record(for: id)?.wakeAt)
            XCTAssertEqual(reopened.record(for: id)?.unscheduledStopped, true)
            XCTAssertTrue(
                reopened.hasUnscheduledRateLimit(id, now: reopenNow),
                "handleRateLimitEvent 達上限寫檔失敗並重開（\(suffix)）後，hasUnscheduledRateLimit 仍應為 true"
            )

            XCTAssertEqual(Darwin.chmod(url.path, 0o600), 0)
            XCTAssertTrue(reopened.tick().isEmpty)
            XCTAssertFalse(reopened.unsaved)

            let synced = QuotaWakeStore(fileURL: url, nowProvider: { reopenNow.addingTimeInterval(60) }, defaultTimeZoneProvider: { utc })
            XCTAssertEqual(synced.record(for: id)?.unscheduledStopped, true)
            XCTAssertTrue(synced.hasUnscheduledRateLimit(id, now: reopenNow.addingTimeInterval(60)))
        }
    }

    // MARK: - #26c clearUnscheduledRateLimit 與 cancelScheduledWakeKeepingAttempts 對稱清除且保留通知去重時間戳

    func testH26c_clearAndCancelKeepAttemptsSymmetricAndPreserveDedupTimestamps() throws {
        let dir = try makeTempDir(prefix: "h26c-symmetric-clear-dedup")
        let taipei = try XCTUnwrap(TimeZone(identifier: "Asia/Taipei"))
        let evt1 = makeRateLimitEvent(text: "You've hit your 5-hour limit · resets 3:50am (Asia/Taipei)")
        let evt2 = makeRateLimitEvent(text: "You've hit your 5-hour limit · resets 4:00am (Asia/Taipei)")

        // (A) clearUnscheduledRateLimit 清除 unscheduledStopped 但保留 exhaustedNotifiedAt，再次達上限不重複通知
        do {
            var now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 0, tz: taipei)
            let url = dir.appendingPathComponent("clear-preserves-dedup.json")
            let id = UUID()
            let store = QuotaWakeStore(fileURL: url, nowProvider: { now }, defaultTimeZoneProvider: { taipei })
            store.roleOf = { $0 == id ? .commander : nil }
            store.preflight = { _ in .ready }
            store.deliver = { _, _ in true }
            var notices: [(UUID, String, Bool)] = []
            store.notifyPane = { cid, msg, unread in notices.append((cid, msg, unread)) }

            guard case .scheduled = store.handleRateLimitEvent(evt1, for: id) else {
                return XCTFail("第 1 次應排程成功")
            }
            now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 51, second: 30, tz: taipei)
            XCTAssertEqual(store.tick(), [id])

            now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 55, tz: taipei)
            guard case .scheduled = store.handleRateLimitEvent(evt2, for: id) else {
                return XCTFail("第 2 次應排程成功")
            }
            now = makeDate(year: 2026, month: 12, day: 2, hour: 4, minute: 5, tz: taipei)
            XCTAssertEqual(store.tick(), [id])

            notices.removeAll()
            now = makeDate(year: 2026, month: 12, day: 2, hour: 4, minute: 10, tz: taipei)
            XCTAssertEqual(store.handleRateLimitEvent(evt2, for: id), .exhausted)
            let firstExhaustedAt = try XCTUnwrap(store.record(for: id)?.exhaustedNotifiedAt)
            XCTAssertEqual(store.record(for: id)?.unscheduledStopped, true)
            XCTAssertTrue(store.hasUnscheduledRateLimit(id, now: now))
            XCTAssertEqual(notices.count, 1, "首次達 2 次上限應通知一次")

            now = makeDate(year: 2026, month: 12, day: 2, hour: 4, minute: 15, tz: taipei)
            store.clearUnscheduledRateLimit(for: id)
            XCTAssertFalse(store.hasUnscheduledRateLimit(id, now: now))
            XCTAssertEqual(store.record(for: id)?.unscheduledStopped, false)
            XCTAssertEqual(store.record(for: id)?.exhaustedNotifiedAt, firstExhaustedAt, "clearUnscheduledRateLimit 不得清除 exhaustedNotifiedAt")
            XCTAssertEqual(store.record(for: id)?.attempts, 2)

            let reopened = QuotaWakeStore(fileURL: url, nowProvider: { now }, defaultTimeZoneProvider: { taipei })
            reopened.roleOf = { $0 == id ? .commander : nil }
            var reopenedNotices: [(UUID, String, Bool)] = []
            reopened.notifyPane = { cid, msg, unread in reopenedNotices.append((cid, msg, unread)) }
            XCTAssertFalse(reopened.hasUnscheduledRateLimit(id, now: now))
            XCTAssertEqual(reopened.record(for: id)?.unscheduledStopped, false)
            XCTAssertEqual(reopened.record(for: id)?.exhaustedNotifiedAt, firstExhaustedAt)
            XCTAssertEqual(reopened.record(for: id)?.attempts, 2)

            // 再次撞限額：去重時間戳仍在，不得重複發送「已達上限」通知，但須重新標記 unscheduledStopped == true
            now = makeDate(year: 2026, month: 12, day: 2, hour: 4, minute: 20, tz: taipei)
            XCTAssertEqual(reopened.handleRateLimitEvent(evt2, for: id), .exhausted)
            XCTAssertTrue(reopenedNotices.isEmpty, "exhaustedNotifiedAt 保留時再次撞限額不應重複通知")
            XCTAssertEqual(reopened.record(for: id)?.unscheduledStopped, true)
            XCTAssertEqual(reopened.record(for: id)?.exhaustedNotifiedAt, firstExhaustedAt)
            XCTAssertTrue(reopened.hasUnscheduledRateLimit(id, now: now))

            let reopenedAfterSecondHit = QuotaWakeStore(fileURL: url, nowProvider: { now }, defaultTimeZoneProvider: { taipei })
            XCTAssertEqual(reopenedAfterSecondHit.record(for: id)?.unscheduledStopped, true)
            XCTAssertTrue(reopenedAfterSecondHit.hasUnscheduledRateLimit(id, now: now))
            XCTAssertEqual(reopenedAfterSecondHit.record(for: id)?.exhaustedNotifiedAt, firstExhaustedAt)
        }

        // (B1) cancelScheduledWakeKeepingAttempts 對已達上限紀錄對稱清除（含主檔唯讀＋重開一致）且保留 exhaustedNotifiedAt
        do {
            var now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 0, tz: taipei)
            let url = dir.appendingPathComponent("cancel-keep-exhausted-tombstone.json")
            let id = UUID()
            let store = QuotaWakeStore(fileURL: url, nowProvider: { now }, defaultTimeZoneProvider: { taipei })
            store.roleOf = { $0 == id ? .commander : nil }
            store.preflight = { _ in .ready }
            store.deliver = { _, _ in true }

            guard case .scheduled = store.handleRateLimitEvent(evt1, for: id) else { return XCTFail("第 1 次應排程成功") }
            now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 51, second: 30, tz: taipei)
            XCTAssertEqual(store.tick(), [id])
            now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 55, tz: taipei)
            guard case .scheduled = store.handleRateLimitEvent(evt2, for: id) else { return XCTFail("第 2 次應排程成功") }
            now = makeDate(year: 2026, month: 12, day: 2, hour: 4, minute: 5, tz: taipei)
            XCTAssertEqual(store.tick(), [id])
            now = makeDate(year: 2026, month: 12, day: 2, hour: 4, minute: 10, tz: taipei)
            XCTAssertEqual(store.handleRateLimitEvent(evt2, for: id), .exhausted)
            let firstExhaustedAt = try XCTUnwrap(store.record(for: id)?.exhaustedNotifiedAt)

            setMode(0o444, on: url, restoreTo: 0o600)
            defer { _ = Darwin.chmod(url.path, 0o600) }

            now = makeDate(year: 2026, month: 12, day: 2, hour: 4, minute: 15, tz: taipei)
            store.cancelScheduledWakeKeepingAttempts(for: id, reason: "收到跨聊天室訊息")
            XCTAssertFalse(store.hasUnscheduledRateLimit(id, now: now))
            XCTAssertEqual(store.record(for: id)?.unscheduledStopped, false)
            XCTAssertEqual(store.record(for: id)?.exhaustedNotifiedAt, firstExhaustedAt)
            XCTAssertEqual(store.record(for: id)?.attempts, 2)
            XCTAssertTrue(FileManager.default.fileExists(atPath: store.cancelledFileURL.path))

            let reopened = QuotaWakeStore(fileURL: url, nowProvider: { now }, defaultTimeZoneProvider: { taipei })
            XCTAssertFalse(reopened.hasUnscheduledRateLimit(id, now: now))
            XCTAssertEqual(reopened.record(for: id)?.unscheduledStopped, false)
            XCTAssertEqual(reopened.record(for: id)?.exhaustedNotifiedAt, firstExhaustedAt)
            XCTAssertEqual(reopened.record(for: id)?.attempts, 2)

            XCTAssertEqual(Darwin.chmod(url.path, 0o600), 0)
            XCTAssertTrue(reopened.tick().isEmpty)
            XCTAssertFalse(reopened.unsaved)

            let synced = QuotaWakeStore(fileURL: url, nowProvider: { now }, defaultTimeZoneProvider: { taipei })
            XCTAssertFalse(synced.hasUnscheduledRateLimit(id, now: now))
            XCTAssertEqual(synced.record(for: id)?.unscheduledStopped, false)
            XCTAssertEqual(synced.record(for: id)?.exhaustedNotifiedAt, firstExhaustedAt)
            XCTAssertEqual(synced.record(for: id)?.attempts, 2)
        }

        // (B2) cancelScheduledWakeKeepingAttempts 對逾期紀錄保留 expiredNotifiedAt；後續建立新排程時一併清掉兩者
        do {
            var now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 0, tz: taipei)
            let url = dir.appendingPathComponent("cancel-keep-overdue-then-reschedule.json")
            let id = UUID()
            let store = QuotaWakeStore(fileURL: url, nowProvider: { now }, defaultTimeZoneProvider: { taipei })
            store.roleOf = { $0 == id ? .areaLead : nil }
            guard case .scheduled(let wakeAt, _) = store.handleRateLimitEvent(evt1, for: id) else {
                return XCTFail("應先排程成功")
            }

            now = wakeAt.addingTimeInterval(QuotaWakeStore.maxOverdueSeconds + 60)
            XCTAssertTrue(store.tick().isEmpty)
            let firstExpiredAt = try XCTUnwrap(store.record(for: id)?.expiredNotifiedAt)
            XCTAssertEqual(store.record(for: id)?.unscheduledStopped, true)

            now = now.addingTimeInterval(60)
            store.cancelScheduledWakeKeepingAttempts(for: id, reason: "收到跨聊天室訊息")
            XCTAssertFalse(store.hasUnscheduledRateLimit(id, now: now))
            XCTAssertEqual(store.record(for: id)?.unscheduledStopped, false)
            XCTAssertEqual(store.record(for: id)?.expiredNotifiedAt, firstExpiredAt)

            let reopened = QuotaWakeStore(fileURL: url, nowProvider: { now }, defaultTimeZoneProvider: { taipei })
            reopened.roleOf = { $0 == id ? .areaLead : nil }
            XCTAssertFalse(reopened.hasUnscheduledRateLimit(id, now: now))
            XCTAssertEqual(reopened.record(for: id)?.unscheduledStopped, false)
            XCTAssertEqual(reopened.record(for: id)?.expiredNotifiedAt, firstExpiredAt)

            now = now.addingTimeInterval(60)
            let nextEvt = makeRateLimitEvent(text: "You've hit your 5-hour limit · resets 11:00am (Asia/Taipei)")
            guard case .scheduled = reopened.handleRateLimitEvent(nextEvt, for: id) else {
                return XCTFail("後續收到可排程 5 小時上限應重新建立排程")
            }
            XCTAssertTrue(reopened.isWaitingForQuotaReset(id, now: now))
            XCTAssertFalse(reopened.hasUnscheduledRateLimit(id, now: now))
            XCTAssertNil(reopened.record(for: id)?.expiredNotifiedAt)
            XCTAssertNil(reopened.record(for: id)?.unscheduledStopped)
        }
    }

    // MARK: - #26d 舊存檔不含 unscheduledStopped 時仍正確推導，清除後保留去重時間戳且重開不復活

    func testH26d_legacySaveWithoutUnscheduledStoppedInfersAndClearsCleanly() throws {
        let dir = try makeTempDir(prefix: "h26d-legacy-unscheduled-stopped")
        let utc = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let storeURL = dir.appendingPathComponent(QuotaWakeStore.defaultFileName)
        let exhaustedID = UUID()
        let overdueID = UUID()

        let legacyJSON = """
        {
          "version": 1,
          "records": [
            {
              "conversationID": "\(exhaustedID.uuidString)",
              "role": "commander",
              "attempts": 2,
              "lastHitAt": "2026-12-02T04:10:00Z",
              "exhaustedNotifiedAt": "2026-12-02T04:10:00Z"
            },
            {
              "conversationID": "\(overdueID.uuidString)",
              "role": "areaLead",
              "attempts": 0,
              "lastHitAt": "2026-12-02T03:00:00Z",
              "expiredNotifiedAt": "2026-12-02T10:00:00Z"
            }
          ]
        }
        """
        try Data(legacyJSON.utf8).write(to: storeURL)

        let now = makeDate(year: 2026, month: 12, day: 2, hour: 11, minute: 0, tz: utc)
        let expectedExhaustedAt = makeDate(year: 2026, month: 12, day: 2, hour: 4, minute: 10, tz: utc)
        let expectedExpiredAt = makeDate(year: 2026, month: 12, day: 2, hour: 10, minute: 0, tz: utc)

        let store = QuotaWakeStore(fileURL: storeURL, nowProvider: { now }, defaultTimeZoneProvider: { utc })
        XCTAssertFalse(store.protectOriginal)
        XCTAssertNil(store.record(for: exhaustedID)?.unscheduledStopped)
        XCTAssertNil(store.record(for: overdueID)?.unscheduledStopped)
        XCTAssertTrue(store.hasUnscheduledRateLimit(exhaustedID, now: now))
        XCTAssertTrue(store.hasUnscheduledRateLimit(overdueID, now: now))

        store.clearUnscheduledRateLimit(for: exhaustedID)
        store.cancelScheduledWakeKeepingAttempts(for: overdueID, reason: "收到跨聊天室訊息")

        XCTAssertFalse(store.hasUnscheduledRateLimit(exhaustedID, now: now))
        XCTAssertEqual(store.record(for: exhaustedID)?.unscheduledStopped, false)
        XCTAssertEqual(store.record(for: exhaustedID)?.exhaustedNotifiedAt, expectedExhaustedAt)

        XCTAssertFalse(store.hasUnscheduledRateLimit(overdueID, now: now))
        XCTAssertEqual(store.record(for: overdueID)?.unscheduledStopped, false)
        XCTAssertEqual(store.record(for: overdueID)?.expiredNotifiedAt, expectedExpiredAt)

        let reopened = QuotaWakeStore(fileURL: storeURL, nowProvider: { now.addingTimeInterval(60) }, defaultTimeZoneProvider: { utc })
        XCTAssertFalse(reopened.hasUnscheduledRateLimit(exhaustedID, now: now.addingTimeInterval(60)))
        XCTAssertEqual(reopened.record(for: exhaustedID)?.unscheduledStopped, false)
        XCTAssertEqual(reopened.record(for: exhaustedID)?.exhaustedNotifiedAt, expectedExhaustedAt)

        XCTAssertFalse(reopened.hasUnscheduledRateLimit(overdueID, now: now.addingTimeInterval(60)))
        XCTAssertEqual(reopened.record(for: overdueID)?.unscheduledStopped, false)
        XCTAssertEqual(reopened.record(for: overdueID)?.expiredNotifiedAt, expectedExpiredAt)
    }

    // MARK: - #23b 再撞寫檔失敗回滾後，即使 clearUnscheduledRateLimit 或重開 App 亦不得送出舊 wakeAt

    func testH23b_rehitSaveFailureThenClearOrRestartDoesNotDeliverOldWakeAt() throws {
        let dir = try makeTempDir(prefix: "h23b-rollback-clear-restart")
        let taipei = try XCTUnwrap(TimeZone(identifier: "Asia/Taipei"))
        let firstEvt = makeRateLimitEvent(text: "You've hit your 5-hour limit · resets 3:50am (Asia/Taipei)")
        let secondEvt = makeRateLimitEvent(text: "You've hit your 5-hour limit · resets 4:30am (Asia/Taipei)")

        // (A) 再撞寫檔失敗後，外部路徑觸發正常回合（clearUnscheduledRateLimit）移除記憶體標記，到 T1 時 tick() 不得送出舊 wakeAt
        do {
            var now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 0, tz: taipei)
            let storeURL = dir.appendingPathComponent("a-rollback-clear.json")
            let chiefID = UUID()

            let store = QuotaWakeStore(fileURL: storeURL, nowProvider: { now }, defaultTimeZoneProvider: { taipei })
            store.roleOf = { $0 == chiefID ? .commander : nil }
            store.preflight = { _ in .ready }
            var deliveredCount = 0
            store.deliver = { _, _ in deliveredCount += 1; return true }
            var notices: [(UUID, String, Bool)] = []
            store.notifyPane = { cid, msg, unread in notices.append((cid, msg, unread)) }

            guard case .scheduled = store.handleRateLimitEvent(firstEvt, for: chiefID) else {
                return XCTFail("第 1 次應排程成功")
            }

            now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 10, tz: taipei)
            notices.removeAll()
            store.writeOverride = { _, _ in false }
            XCTAssertEqual(store.handleRateLimitEvent(secondEvt, for: chiefID), .saveFailed)
            XCTAssertNil(store.record(for: chiefID)?.wakeAt, "更新排程寫檔失敗回滾後必須清除記憶體中的舊 wakeAt")
            XCTAssertFalse(store.isWaitingForQuotaReset(chiefID, now: now))
            XCTAssertTrue(store.hasUnscheduledRateLimit(chiefID, now: now))
            XCTAssertEqual(notices.count, 1)

            // 模擬排程／看板／報告等路徑完成正常回合呼叫 clearUnscheduledRateLimit
            now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 20, tz: taipei)
            store.clearUnscheduledRateLimit(for: chiefID)
            XCTAssertFalse(store.hasUnscheduledRateLimit(chiefID, now: now))

            // 恢復可寫並推進超過舊 T1（03:51:30）：tick() 須同步無排程狀態且絕不送出舊 wakeAt
            store.writeOverride = nil
            now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 52, tz: taipei)
            XCTAssertTrue(store.tick().isEmpty)
            XCTAssertEqual(deliveredCount, 0)
            XCTAssertEqual(store.record(for: chiefID)?.attempts, 0)
            XCTAssertNil(store.record(for: chiefID)?.wakeAt)
            XCTAssertFalse(store.unsaved)
        }

        // (B) 主檔唯讀時再撞寫檔失敗：應寫入旁路作廢檔，重開 App 後舊 wakeAt 不得復活送出
        do {
            var now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 0, tz: taipei)
            let storeURL = dir.appendingPathComponent("b-rollback-restart.json")
            let chiefID = UUID()

            let store = QuotaWakeStore(fileURL: storeURL, nowProvider: { now }, defaultTimeZoneProvider: { taipei })
            store.roleOf = { $0 == chiefID ? .commander : nil }
            guard case .scheduled = store.handleRateLimitEvent(firstEvt, for: chiefID) else {
                return XCTFail("第 1 次應排程成功")
            }

            setMode(0o444, on: storeURL, restoreTo: 0o600)
            defer { _ = Darwin.chmod(storeURL.path, 0o600) }

            now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 10, tz: taipei)
            XCTAssertEqual(store.handleRateLimitEvent(secondEvt, for: chiefID), .saveFailed)
            XCTAssertNil(store.record(for: chiefID)?.wakeAt)
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: store.cancelledFileURL.path),
                "更新排程寫檔失敗且原紀錄有舊 wakeAt 時應寫入旁路作廢檔"
            )

            now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 52, tz: taipei)
            let reopened = QuotaWakeStore(fileURL: storeURL, nowProvider: { now }, defaultTimeZoneProvider: { taipei })
            reopened.preflight = { _ in .ready }
            var deliveredCount = 0
            reopened.deliver = { _, _ in deliveredCount += 1; return true }

            XCTAssertNil(reopened.record(for: chiefID)?.wakeAt, "重開套用旁路作廢檔後，舊 wakeAt 不得復活")
            XCTAssertFalse(reopened.isWaitingForQuotaReset(chiefID, now: now))
            XCTAssertTrue(reopened.unsaved)

            XCTAssertEqual(Darwin.chmod(storeURL.path, 0o600), 0)
            XCTAssertTrue(reopened.tick().isEmpty)
            XCTAssertEqual(deliveredCount, 0)
            XCTAssertEqual(reopened.record(for: chiefID)?.attempts, 0)
            XCTAssertFalse(reopened.unsaved)
            XCTAssertFalse(FileManager.default.fileExists(atPath: reopened.cancelledFileURL.path))
        }
    }
}
