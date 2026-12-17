import AppKit
import Darwin
import Foundation
import XCTest
@testable import Workbench

final class StallQuietWatchTests: XCTestCase {
    private var tempDirs: [URL] = []

    override func tearDown() {
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func normalizedPath(_ path: String) -> String {
        let resolved = URL(fileURLWithPath: (path as NSString).standardizingPath)
            .resolvingSymlinksInPath()
            .standardized
            .path
        if resolved == "/private/tmp" || resolved.hasPrefix("/private/tmp/")
            || resolved == "/private/var" || resolved.hasPrefix("/private/var/") {
            return String(resolved.dropFirst("/private".count))
        }
        return resolved
    }

    private func makeTempDir(prefix: String = "stall-quiet-watch") throws -> URL {
        let base = URL(fileURLWithPath: "/private/tmp/claude-\(getuid())", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let dir = base.appendingPathComponent("\(prefix)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private struct Fixture {
        let dir: URL
        let store: Store
        let chief: Conversation
        let areaLead: Conversation
        let claudeWorker: Conversation
        let codexWorker: Conversation
    }

    private func makeFixture() throws -> Fixture {
        let dir = try makeTempDir()
        let store = Store(directory: dir)
        store.projects = []
        store.conversations = []
        store.sessions = []
        store.groups = []
        store.status = [:]

        let root = ConvGroup(name: "總指揮組")
        var area = ConvGroup(name: "施工班", parentID: root.id)
        let proj = Project(name: "p", path: dir.path, groupID: root.id)

        var chief = Conversation(projectID: proj.id, title: "總指揮")
        chief.groupID = root.id

        var areaLead = Conversation(projectID: proj.id, title: "副把手")
        areaLead.groupID = area.id
        area.areaLeadID = areaLead.id

        var claudeWorker = Conversation(projectID: proj.id, title: "施工-claude")
        claudeWorker.groupID = area.id

        var codexWorker = Conversation(projectID: proj.id, title: "施工-codex")
        codexWorker.groupID = area.id
        codexWorker.model = "codex:gpt-6-luna"

        store.groups = [root, area]
        store.projects = [proj]
        store.conversations = [chief, areaLead, claudeWorker, codexWorker]
        store.sessions = [
            SessionLayout(name: "主組", windows: [], groups: [root.id], chief: chief.id),
        ]

        return Fixture(
            dir: dir,
            store: store,
            chief: chief,
            areaLead: areaLead,
            claudeWorker: claudeWorker,
            codexWorker: codexWorker
        )
    }

    // MARK: - 1. 純 wake 不新掛監看也不撤銷既有監看；明確 --no-watch 才撤銷

    func testPureWakeDoesNotAttachOrRevokeExistingWatch() throws {
        let fx = try makeFixture()
        let tokens = WatchTokenStore()

        let existing = try XCTUnwrap(tokens.issue(
            assignerID: fx.chief.id,
            targetID: fx.claudeWorker.id,
            targetTitle: fx.claudeWorker.title,
            ttl: 600,
            grace: 90,
            startGrace: 0,
            interval: 15
        ))

        // (a) parseRequest 對未傳 watchMode 的 wake 應解為 .keep；對 wake 的 "keep" 不接受 --watch-* 參數
        let omittedReq = try AutoWatchPolicy.parseRequest(["cmd": "wake", "name": fx.claudeWorker.title], isWake: true, isWait: false).get()
        XCTAssertEqual(omittedReq.mode, .keep)
        XCTAssertEqual(AutoWatchPolicy.wakeWatchDecision(mode: .keep), .init(shouldAttachWatch: false, shouldRevokeExistingWatches: false))
        XCTAssertEqual(AutoWatchPolicy.wakeWatchDecision(mode: .default), .init(shouldAttachWatch: false, shouldRevokeExistingWatches: false))
        XCTAssertEqual(AutoWatchPolicy.wakeWatchDecision(mode: .explicit), .init(shouldAttachWatch: true, shouldRevokeExistingWatches: false))
        XCTAssertEqual(AutoWatchPolicy.wakeWatchDecision(mode: .off), .init(shouldAttachWatch: false, shouldRevokeExistingWatches: true))

        // BrowserServer 白名單／沙盒閘門應放行 watchMode="keep"
        let keepWakeReq: [String: Any] = ["cmd": "wake", "name": fx.claudeWorker.title, "watchMode": "keep", "conv": fx.chief.id.uuidString]
        XCTAssertFalse(BrowserServer.hasExplicitWatchRequest(keepWakeReq))
        XCTAssertNil(BrowserServer.requestKeyWhitelistError(for: keepWakeReq))
        var scopedReq = keepWakeReq
        XCTAssertNil(BrowserServer().scopedGate(&scopedReq))

        // keep + --watch-ttl 應拒絕；不合法 watchMode 應回傳新版錯誤字串（含 keep）
        if case .failure = AutoWatchPolicy.parseRequest(["cmd": "wake", "watchMode": "keep", "watchTTL": 60], isWake: true, isWait: false) {
            // ok
        } else {
            XCTFail("watchMode=keep 與 --watch-* 同時使用必須被拒")
        }
        if case .failure(let err) = AutoWatchPolicy.parseRequest(["cmd": "wake", "watchMode": "bogus"], isWake: true, isWait: false) {
            XCTAssertEqual(err.message, "watchMode 只接受 explicit、default、keep 或 off")
        } else {
            XCTFail("無效 watchMode 必須被拒")
        }

        // (b) 純 wake（keep／default）不可新發權杖，也不可撤銷既有權杖
        for mode in [AutoWatchMode.keep, AutoWatchMode.default] {
            let prep = try fx.store.prepareWakeWatch(
                caller: fx.chief,
                target: fx.claudeWorker,
                watchRequest: AutoWatchRequest(mode: mode),
                scoped: false,
                isolatedTestState: true
            ).get()
            XCTAssertNil(prep.plan)
            XCTAssertFalse(prep.canRevokeOldWatch)

            let out = fx.store.applyWakeWatchOutcome(
                to: ["ok": true, "name": fx.claudeWorker.title, "pid": 1234, "placed": false],
                target: fx.claudeWorker,
                preparation: prep,
                tokens: tokens,
                appInstanceID: "inst-1"
            )
            XCTAssertNil(out["watchID"])
            XCTAssertNil(out["watchToken"])
            XCTAssertNil(out["revokedWatchIDs"])
            XCTAssertNotNil(tokens.entry(watchID: existing.watchID), "純 wake 後既有監看必須仍活著（mode=\(mode.rawValue)）")
        }

        // (c) 明確 --no-watch（off）必須撤銷既有監看
        let offPrep = try fx.store.prepareWakeWatch(
            caller: fx.chief,
            target: fx.claudeWorker,
            watchRequest: AutoWatchRequest(mode: .off),
            scoped: false,
            isolatedTestState: true
        ).get()
        XCTAssertNil(offPrep.plan)
        XCTAssertTrue(offPrep.canRevokeOldWatch)

        let offOut = fx.store.applyWakeWatchOutcome(
            to: ["ok": true, "name": fx.claudeWorker.title, "pid": 1234, "placed": false],
            target: fx.claudeWorker,
            preparation: offPrep,
            tokens: tokens,
            appInstanceID: "inst-1"
        )
        XCTAssertEqual(offOut["revokedWatchIDs"] as? [String], [existing.watchID])
        XCTAssertNil(tokens.entry(watchID: existing.watchID), "明確 --no-watch 應撤銷既有監看")
    }

    // MARK: - 2. Claude 且無 --watch-file 才開啟安靜結束旗標

    func testQuietExitWhenIdleEligibilityAndWakeWatchFlag() throws {
        XCTAssertTrue(AutoWatchPolicy.shouldQuietExitWhenIdle(targetModelCategory: "claude", watchFile: nil))
        XCTAssertTrue(AutoWatchPolicy.shouldQuietExitWhenIdle(targetModelCategory: "claude", watchFile: "   "))
        XCTAssertFalse(AutoWatchPolicy.shouldQuietExitWhenIdle(targetModelCategory: "claude", watchFile: "/tmp/out.md"))
        XCTAssertFalse(AutoWatchPolicy.shouldQuietExitWhenIdle(targetModelCategory: "codex", watchFile: nil))
        XCTAssertFalse(AutoWatchPolicy.shouldQuietExitWhenIdle(targetModelCategory: "copilot", watchFile: nil))
        XCTAssertFalse(AutoWatchPolicy.shouldQuietExitWhenIdle(targetModelCategory: "agy", watchFile: nil))
        XCTAssertFalse(AutoWatchPolicy.shouldQuietExitWhenIdle(targetModelCategory: "local", watchFile: nil))

        let fx = try makeFixture()
        let tokens = WatchTokenStore()

        // 明確 --watch 且無 --watch-file → watchQuietOnIdle = true
        let noFilePrep = try fx.store.prepareWakeWatch(
            caller: fx.chief,
            target: fx.claudeWorker,
            watchRequest: AutoWatchRequest(mode: .explicit),
            scoped: false,
            isolatedTestState: true
        ).get()
        let noFileOut = fx.store.applyWakeWatchOutcome(
            to: ["ok": true, "name": fx.claudeWorker.title, "pid": 2222, "placed": false],
            target: fx.claudeWorker,
            preparation: noFilePrep,
            tokens: tokens,
            appInstanceID: "inst-1"
        )
        XCTAssertEqual(noFileOut["watchQuietOnIdle"] as? Bool, true)
        XCTAssertNotNil(noFileOut["watchID"])

        // 明確 --watch 且有 --watch-file → 不設 watchQuietOnIdle
        let resultFile = fx.dir.appendingPathComponent("result.md").path
        let withFilePrep = try fx.store.prepareWakeWatch(
            caller: fx.chief,
            target: fx.claudeWorker,
            watchRequest: AutoWatchRequest(mode: .explicit, watchFile: resultFile),
            scoped: false,
            isolatedTestState: true
        ).get()
        let withFileOut = fx.store.applyWakeWatchOutcome(
            to: ["ok": true, "name": fx.claudeWorker.title, "pid": 2222, "placed": false],
            target: fx.claudeWorker,
            preparation: withFilePrep,
            tokens: tokens,
            appInstanceID: "inst-1"
        )
        XCTAssertNil(withFileOut["watchQuietOnIdle"])
        let watchFile = try XCTUnwrap(withFileOut["watchFile"] as? String)
        XCTAssertEqual(normalizedPath(watchFile), normalizedPath(resultFile))
    }

    // MARK: - 3. 等待額度重置狀態揭露與停滯／逾時通知抑制

    func testQuotaWaitingFlagExposedInTeamInfoAndSuppressesStallAndTimeout() throws {
        let fx = try makeFixture()
        let taipei = try XCTUnwrap(TimeZone(identifier: "Asia/Taipei"))
        var now = Calendar(identifier: .gregorian).date(
            from: DateComponents(timeZone: taipei, year: 2026, month: 12, day: 2, hour: 3, minute: 0, second: 0)
        )!
        let storeURL = fx.dir.appendingPathComponent(QuotaWakeStore.defaultFileName)
        let wakeStore = QuotaWakeStore(fileURL: storeURL, nowProvider: { now }, defaultTimeZoneProvider: { taipei })
        wakeStore.roleOf = { fx.store.quotaWakeRole(for: $0) }

        XCTAssertFalse(wakeStore.isWaitingForQuotaReset(fx.areaLead.id))

        let event: [String: Any] = [
            "type": "assistant",
            "isApiErrorMessage": true,
            "error": "rate_limit",
            "apiErrorStatus": 429,
            "message": [
                "role": "assistant",
                "model": "<synthetic>",
                "content": [["type": "text", "text": "You've hit your 5-hour limit · resets 3:50am (Asia/Taipei)"]],
            ],
        ]
        _ = wakeStore.handleRateLimitEvent(event, for: fx.areaLead.id)
        XCTAssertTrue(wakeStore.isWaitingForQuotaReset(fx.areaLead.id))
        XCTAssertFalse(wakeStore.isWaitingForQuotaReset(fx.claudeWorker.id))

        // teamInfo 與 areaLeadTeamInfo 僅對等額度重置中的成員輸出 quotaWaiting: true
        let chiefTeam = fx.store.teamInfo(
            conversation: fx.chief.id.uuidString,
            name: nil,
            quotaWaiting: { wakeStore.isWaitingForQuotaReset($0) },
            running: { _ in false }
        )
        let chiefMembers = try XCTUnwrap(chiefTeam["members"] as? [[String: Any]])
        let leadRow = try XCTUnwrap(chiefMembers.first(where: { $0["name"] as? String == fx.areaLead.title }))
        let workerRow = try XCTUnwrap(chiefMembers.first(where: { $0["name"] as? String == fx.claudeWorker.title }))
        XCTAssertEqual(leadRow["quotaWaiting"] as? Bool, true)
        XCTAssertNil(workerRow["quotaWaiting"])

        let leadCtx = try XCTUnwrap(fx.store.areaLeadContext(caller: fx.areaLead.id.uuidString))
        let areaTeam = fx.store.areaLeadTeamInfo(
            leadCtx,
            quotaWaiting: { wakeStore.isWaitingForQuotaReset($0) },
            running: { _ in false }
        )
        let areaMembers = try XCTUnwrap(areaTeam["members"] as? [[String: Any]])
        let areaLeadSelfRow = try XCTUnwrap(areaMembers.first(where: { $0["name"] as? String == fx.areaLead.title }))
        XCTAssertEqual(areaLeadSelfRow["quotaWaiting"] as? Bool, true)

        // 僅在「Claude 目標 + 無結果檔 + quiet 監看 + 等待額度重置」時抑制 stalled / timeout；waiting / missing / done 照舊
        XCTAssertTrue(AutoWatchPolicy.shouldSuppressWatchNoticeForQuotaReset(
            event: "stalled", targetModelCategory: "claude", watchFile: nil, isQuietWatch: true, isTargetWaitingForQuotaReset: true
        ))
        XCTAssertTrue(AutoWatchPolicy.shouldSuppressWatchNoticeForQuotaReset(
            event: "timeout", targetModelCategory: "claude", watchFile: "   ", isQuietWatch: true, isTargetWaitingForQuotaReset: true
        ))
        XCTAssertFalse(AutoWatchPolicy.shouldSuppressWatchNoticeForQuotaReset(
            event: "waiting", targetModelCategory: "claude", watchFile: nil, isQuietWatch: true, isTargetWaitingForQuotaReset: true
        ))
        XCTAssertFalse(AutoWatchPolicy.shouldSuppressWatchNoticeForQuotaReset(
            event: "missing", targetModelCategory: "claude", watchFile: nil, isQuietWatch: true, isTargetWaitingForQuotaReset: true
        ))
        XCTAssertFalse(AutoWatchPolicy.shouldSuppressWatchNoticeForQuotaReset(
            event: "done", targetModelCategory: "claude", watchFile: nil, isQuietWatch: true, isTargetWaitingForQuotaReset: true
        ))
        XCTAssertFalse(AutoWatchPolicy.shouldSuppressWatchNoticeForQuotaReset(
            event: "stalled", targetModelCategory: "claude", watchFile: nil, isQuietWatch: true, isTargetWaitingForQuotaReset: false
        ))

        // 有結果檔＋等額度 → 不抑制；非 Claude → 不抑制；非 quiet 監看 → 不抑制
        XCTAssertFalse(AutoWatchPolicy.shouldSuppressWatchNoticeForQuotaReset(
            event: "stalled", targetModelCategory: "claude", watchFile: "/tmp/out.md", isQuietWatch: true, isTargetWaitingForQuotaReset: true
        ))
        XCTAssertFalse(AutoWatchPolicy.shouldSuppressWatchNoticeForQuotaReset(
            event: "timeout", targetModelCategory: "claude", watchFile: "/tmp/out.md", isQuietWatch: true, isTargetWaitingForQuotaReset: true
        ))
        XCTAssertFalse(AutoWatchPolicy.shouldSuppressWatchNoticeForQuotaReset(
            event: "stalled", targetModelCategory: "codex", watchFile: nil, isQuietWatch: true, isTargetWaitingForQuotaReset: true
        ))
        XCTAssertFalse(AutoWatchPolicy.shouldSuppressWatchNoticeForQuotaReset(
            event: "stalled", targetModelCategory: "claude", watchFile: nil, isQuietWatch: false, isTargetWaitingForQuotaReset: true
        ))
        XCTAssertFalse(AutoWatchPolicy.shouldSuppressWatchNoticeForQuotaReset(
            event: "timeout", targetModelCategory: "claude", watchFile: nil, isQuietWatch: false, isTargetWaitingForQuotaReset: true
        ))

        // 超過 6 小時過期窗口後不再視為等待中
        now = now.addingTimeInterval(8 * 3600)
        XCTAssertFalse(wakeStore.isWaitingForQuotaReset(fx.areaLead.id))

        // 取消後不再視為等待中
        now = Calendar(identifier: .gregorian).date(
            from: DateComponents(timeZone: taipei, year: 2026, month: 12, day: 2, hour: 3, minute: 0, second: 0)
        )!
        _ = wakeStore.handleRateLimitEvent(event, for: fx.areaLead.id)
        XCTAssertTrue(wakeStore.isWaitingForQuotaReset(fx.areaLead.id))
        wakeStore.cancelScheduledWakeKeepingAttempts(for: fx.areaLead.id, reason: "收到新訊息")
        XCTAssertFalse(wakeStore.isWaitingForQuotaReset(fx.areaLead.id))
    }

    // MARK: - 4. 休眠與撞限額無續做／錯誤結束時在 team 揭露異常旗標（不得安靜結束）

    func testTeamInfoSleepingAndAbnormalLastTurnFlags() throws {
        let fx = try makeFixture()
        let taipei = try XCTUnwrap(TimeZone(identifier: "Asia/Taipei"))
        var now = Calendar(identifier: .gregorian).date(
            from: DateComponents(timeZone: taipei, year: 2026, month: 12, day: 2, hour: 3, minute: 0, second: 0)
        )!

        func makeRateLimitEvent(_ text: String) -> [String: Any] {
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

        // (a) running=false → 休眠；running=true → 待命（程序開著）
        let idleStateTeam = fx.store.teamInfo(
            conversation: fx.chief.id.uuidString,
            name: nil,
            quotaWaiting: { _ in false },
            lastTurnAbnormal: { _ in false },
            running: { $0 == fx.claudeWorker.id }
        )
        let idleMembers = try XCTUnwrap(idleStateTeam["members"] as? [[String: Any]])
        let onlineWorkerRow = try XCTUnwrap(idleMembers.first(where: { $0["name"] as? String == fx.claudeWorker.title }))
        let sleepingLeadRow = try XCTUnwrap(idleMembers.first(where: { $0["name"] as? String == fx.areaLead.title }))
        XCTAssertEqual(onlineWorkerRow["state"] as? String, "待命（程序開著）")
        XCTAssertEqual(sleepingLeadRow["state"] as? String, "休眠")

        // (b) 一般 Claude 聊天室（非總指揮／非區長）撞限額無續做 → hasUnscheduledRateLimit=true，teamInfo 與 areaLeadTeamInfo 皆揭露 lastTurnAbnormal=true
        let wakeStore = QuotaWakeStore(
            fileURL: fx.dir.appendingPathComponent(QuotaWakeStore.defaultFileName),
            nowProvider: { now },
            defaultTimeZoneProvider: { taipei }
        )
        wakeStore.roleOf = { fx.store.quotaWakeRole(for: $0) }

        let workerOutcome = wakeStore.handleRateLimitEvent(
            makeRateLimitEvent("You've hit your 5-hour limit · resets 3:50am (Asia/Taipei)"),
            for: fx.claudeWorker.id
        )
        XCTAssertEqual(workerOutcome, .ignoredIneligible)
        XCTAssertFalse(wakeStore.isWaitingForQuotaReset(fx.claudeWorker.id))
        XCTAssertTrue(wakeStore.hasUnscheduledRateLimit(fx.claudeWorker.id))

        let teamAfterWorkerHit = fx.store.teamInfo(
            conversation: fx.chief.id.uuidString,
            name: nil,
            quotaWaiting: { wakeStore.isWaitingForQuotaReset($0) },
            lastTurnAbnormal: { wakeStore.hasUnscheduledRateLimit($0) },
            running: { $0 == fx.claudeWorker.id }
        )
        let workerAfterHit = try XCTUnwrap((teamAfterWorkerHit["members"] as? [[String: Any]])?.first(where: { $0["name"] as? String == fx.claudeWorker.title }))
        XCTAssertNil(workerAfterHit["quotaWaiting"])
        XCTAssertEqual(workerAfterHit["lastTurnAbnormal"] as? Bool, true)

        let leadCtx = try XCTUnwrap(fx.store.areaLeadContext(caller: fx.areaLead.id.uuidString))
        let areaAfterWorkerHit = fx.store.areaLeadTeamInfo(
            leadCtx,
            quotaWaiting: { wakeStore.isWaitingForQuotaReset($0) },
            lastTurnAbnormal: { wakeStore.hasUnscheduledRateLimit($0) },
            running: { $0 == fx.claudeWorker.id }
        )
        let areaWorkerAfterHit = try XCTUnwrap((areaAfterWorkerHit["members"] as? [[String: Any]])?.first(where: { $0["name"] as? String == fx.claudeWorker.title }))
        XCTAssertEqual(areaWorkerAfterHit["lastTurnAbnormal"] as? Bool, true)

        // (c) 週上限（weekly limit）無續做 → lastTurnAbnormal=true
        let weeklyOutcome = wakeStore.handleRateLimitEvent(
            makeRateLimitEvent("You've hit your weekly limit · resets Monday"),
            for: fx.areaLead.id
        )
        XCTAssertEqual(weeklyOutcome, .weeklyLimitNotified)
        XCTAssertFalse(wakeStore.isWaitingForQuotaReset(fx.areaLead.id))
        XCTAssertTrue(wakeStore.hasUnscheduledRateLimit(fx.areaLead.id))

        let teamAfterWeekly = fx.store.teamInfo(
            conversation: fx.chief.id.uuidString,
            name: nil,
            quotaWaiting: { wakeStore.isWaitingForQuotaReset($0) },
            lastTurnAbnormal: { wakeStore.hasUnscheduledRateLimit($0) },
            running: { _ in true }
        )
        let leadWeeklyRow = try XCTUnwrap((teamAfterWeekly["members"] as? [[String: Any]])?.first(where: { $0["name"] as? String == fx.areaLead.title }))
        XCTAssertNil(leadWeeklyRow["quotaWaiting"])
        XCTAssertEqual(leadWeeklyRow["lastTurnAbnormal"] as? Bool, true)

        // (d) 續做用完 2 次（exhausted）→ lastTurnAbnormal=true
        var exhaustedNow = Calendar(identifier: .gregorian).date(
            from: DateComponents(timeZone: taipei, year: 2026, month: 12, day: 2, hour: 3, minute: 0, second: 0)
        )!
        let exhaustedStore = QuotaWakeStore(
            fileURL: fx.dir.appendingPathComponent("quota-wakes-exhausted.json"),
            nowProvider: { exhaustedNow },
            defaultTimeZoneProvider: { taipei }
        )
        exhaustedStore.roleOf = { fx.store.quotaWakeRole(for: $0) }
        exhaustedStore.preflight = { _ in .ready }
        exhaustedStore.deliver = { _, _ in true }

        _ = exhaustedStore.handleRateLimitEvent(makeRateLimitEvent("You've hit your 5-hour limit · resets 3:50am (Asia/Taipei)"), for: fx.areaLead.id)
        exhaustedNow = exhaustedNow.addingTimeInterval(60 * 60) // 4:00am > 3:51:30am
        XCTAssertEqual(exhaustedStore.tick(now: exhaustedNow), [fx.areaLead.id])

        _ = exhaustedStore.handleRateLimitEvent(makeRateLimitEvent("You've hit your 5-hour limit · resets 4:50am (Asia/Taipei)"), for: fx.areaLead.id)
        exhaustedNow = exhaustedNow.addingTimeInterval(60 * 60) // 5:00am > 4:51:30am
        XCTAssertEqual(exhaustedStore.tick(now: exhaustedNow), [fx.areaLead.id])

        let thirdHit = exhaustedStore.handleRateLimitEvent(makeRateLimitEvent("You've hit your 5-hour limit · resets 5:50am (Asia/Taipei)"), for: fx.areaLead.id)
        XCTAssertEqual(thirdHit, .exhausted)
        XCTAssertFalse(exhaustedStore.isWaitingForQuotaReset(fx.areaLead.id, now: exhaustedNow))
        XCTAssertTrue(exhaustedStore.hasUnscheduledRateLimit(fx.areaLead.id, now: exhaustedNow))

        // (e) 逾期超過 6 小時（tick 前與 tick 後皆不可視為 waiting，並揭露異常）
        var overdueNow = Calendar(identifier: .gregorian).date(
            from: DateComponents(timeZone: taipei, year: 2026, month: 12, day: 2, hour: 3, minute: 0, second: 0)
        )!
        let overdueStore = QuotaWakeStore(
            fileURL: fx.dir.appendingPathComponent("quota-wakes-overdue.json"),
            nowProvider: { overdueNow },
            defaultTimeZoneProvider: { taipei }
        )
        overdueStore.roleOf = { fx.store.quotaWakeRole(for: $0) }
        _ = overdueStore.handleRateLimitEvent(makeRateLimitEvent("You've hit your 5-hour limit · resets 3:50am (Asia/Taipei)"), for: fx.areaLead.id)
        overdueNow = overdueNow.addingTimeInterval(8 * 3600)
        XCTAssertFalse(overdueStore.isWaitingForQuotaReset(fx.areaLead.id, now: overdueNow))
        XCTAssertTrue(overdueStore.hasUnscheduledRateLimit(fx.areaLead.id, now: overdueNow))
        _ = overdueStore.tick(now: overdueNow)
        XCTAssertFalse(overdueStore.isWaitingForQuotaReset(fx.areaLead.id, now: overdueNow))
        XCTAssertTrue(overdueStore.hasUnscheduledRateLimit(fx.areaLead.id, now: overdueNow))

        // (f) ChatSession 最後一輪狀態追蹤：rate_limit / error → 異常；後續正常成功回合 → 清除並通知 onNormalTurnCompleted
        let session = ChatSession(claudeSession: UUID(), directory: fx.dir.path)
        var normalCompletions = 0
        session.onNormalTurnCompleted = {
            normalCompletions += 1
            wakeStore.clearUnscheduledRateLimit(for: fx.claudeWorker.id)
        }

        let rateLimitEvent = makeRateLimitEvent("You've hit your 5-hour limit · resets 3:50am (Asia/Taipei)")
        session.processClaudeEvent(line: "{}", event: rateLimitEvent)
        session.processClaudeEvent(line: "{}", event: ["type": "result", "subtype": "success", "is_error": false])
        XCTAssertTrue(session.lastTurnEndedWithRateLimit)
        XCTAssertTrue(session.lastTurnEndedAbnormally)

        session.processClaudeEvent(line: "{}", event: ["type": "assistant", "message": ["role": "assistant", "content": [["type": "text", "text": "開始處理"]]]])
        session.processClaudeEvent(line: "{}", event: ["type": "result", "subtype": "error_during_execution", "is_error": true, "result": "failed"])
        XCTAssertFalse(session.lastTurnEndedWithRateLimit)
        XCTAssertTrue(session.lastTurnEndedWithError)
        XCTAssertTrue(session.lastTurnEndedAbnormally)

        session.processClaudeEvent(line: "{}", event: ["type": "assistant", "message": ["role": "assistant", "content": [["type": "text", "text": "正常完成"]]]])
        session.processClaudeEvent(line: "{}", event: ["type": "result", "subtype": "success", "is_error": false])
        XCTAssertFalse(session.lastTurnEndedWithRateLimit)
        XCTAssertFalse(session.lastTurnEndedWithError)
        XCTAssertFalse(session.lastTurnEndedAbnormally)
        XCTAssertEqual(normalCompletions, 1)
        XCTAssertFalse(wakeStore.hasUnscheduledRateLimit(fx.claudeWorker.id))
    }

    func testMidTurnTerminationMarksAbnormalAcrossPaneRemovalAndIdleReleaseAfterNormalTurnDoesNot() throws {
        let fx = try makeFixture()
        let fallbackFont = NSFont.monospacedSystemFont(ofSize: 14, weight: .regular)
        let theme = Theme(
            font: fallbackFont,
            boldFont: NSFont.monospacedSystemFont(ofSize: 14, weight: .bold),
            lineSpacing: 1,
            light: Theme.defaultLight,
            dark: Theme.defaultDark
        )
        let workspace = Workspace(store: fx.store, theme: theme)
        var quotaClearCalls = 0
        workspace.onNormalTurnCompleted = { id in
            if id == fx.claudeWorker.id { quotaClearCalls += 1 }
        }

        // 1. 回合進行中（status = .working）遇到非閒置回收的 close／terminate（例如關閉分頁）
        let firstPane = try XCTUnwrap(workspace.pane(for: fx.claudeWorker) as? ChatPane)
        firstPane.session.processClaudeEvent(line: "{}", event: [
            "type": "assistant",
            "message": ["role": "assistant", "content": [["type": "text", "text": "執行中尚未完成"]]],
        ])
        XCTAssertEqual(firstPane.session.status, .working)
        XCTAssertFalse(workspace.hasAbnormalLastTurn(fx.claudeWorker.id))

        workspace.close(fx.claudeWorker.id, reason: .tabClosed)

        // pane 已被移除、沒有程序，仍可查到最後一輪異常
        XCTAssertNil(workspace.panes[fx.claudeWorker.id])
        XCTAssertTrue(firstPane.session.lastTurnEndedWithError)
        XCTAssertTrue(firstPane.session.lastTurnEndedAbnormally)
        XCTAssertTrue(workspace.hasAbnormalLastTurn(fx.claudeWorker.id))

        // teamInfo（模擬 MainWindow.isLastTurnAbnormalForTeam 查詢）揭露 lastTurnAbnormal == true
        let interruptedTeam = fx.store.teamInfo(
            conversation: fx.chief.id.uuidString,
            name: nil,
            quotaWaiting: { _ in false },
            lastTurnAbnormal: { workspace.hasAbnormalLastTurn($0) },
            running: { _ in false }
        )
        let interruptedWorker = try XCTUnwrap(
            (interruptedTeam["members"] as? [[String: Any]])?.first(where: { $0["name"] as? String == fx.claudeWorker.title })
        )
        XCTAssertEqual(interruptedWorker["lastTurnAbnormal"] as? Bool, true)

        // 2. 重開該格與開啟新回合但尚未正常完成前，不可提前清掉異常狀態
        let reopenedPane = try XCTUnwrap(workspace.pane(for: fx.claudeWorker) as? ChatPane)
        XCTAssertTrue(workspace.hasAbnormalLastTurn(fx.claudeWorker.id))
        reopenedPane.session.processClaudeEvent(line: "{}", event: [
            "type": "assistant",
            "message": ["role": "assistant", "content": [["type": "text", "text": "重新繼續處理"]]],
        ])
        XCTAssertTrue(workspace.hasAbnormalLastTurn(fx.claudeWorker.id))

        // 下一個正常完成的回合才清掉
        reopenedPane.session.processClaudeEvent(line: "{}", event: [
            "type": "result",
            "subtype": "success",
            "is_error": false,
        ])
        XCTAssertFalse(reopenedPane.session.lastTurnEndedAbnormally)
        XCTAssertFalse(workspace.hasAbnormalLastTurn(fx.claudeWorker.id))
        XCTAssertEqual(quotaClearCalls, 1)

        // 3. 回合已正常完成後再進行閒置回收（.idleRelease）不得標為異常
        workspace.close(fx.claudeWorker.id, reason: .idleRelease)
        XCTAssertNil(workspace.panes[fx.claudeWorker.id])
        XCTAssertFalse(reopenedPane.session.lastTurnEndedAbnormally)
        XCTAssertFalse(workspace.hasAbnormalLastTurn(fx.claudeWorker.id))

        // 4. 其他非閒置回收終止原因（使用者停止／關閉分頁／App 結束）於回合進行中亦須標為異常
        for reason in [ChatTerminationReason.userStop, .tabClosed, .appQuit] {
            let s = ChatSession(claudeSession: UUID(), directory: fx.dir.path)
            s.processClaudeEvent(line: "{}", event: [
                "type": "assistant",
                "message": ["role": "assistant", "content": [["type": "text", "text": "工作中"]]],
            ])
            XCTAssertEqual(s.status, .working)
            s.terminate(reason: reason)
            XCTAssertTrue(s.lastTurnEndedWithError, "原因 \(reason.rawValue) 中斷進行中回合應標為異常")
            XCTAssertTrue(s.lastTurnEndedAbnormally)
        }
    }
}
