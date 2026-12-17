import AppKit
import SwiftUI
import XCTest
@testable import Workbench

private final class AlwaysFailIdleSleepBackend: IdleSleepBackend {
    func acquire(reason: String) -> UInt32? { nil }
    func release(id: UInt32) {}
}

final class ShutdownCapsuleViewTests: XCTestCase {
    private var tempDirs: [URL] = []

    override func tearDown() {
        for dir in tempDirs {
            if FileManager.default.fileExists(atPath: dir.path) {
                do {
                    try FileManager.default.removeItem(at: dir)
                } catch {
                    XCTFail("清理測試暫存目錄失敗（\(dir.path)）：\(error)")
                }
            }
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeIsolatedDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("shutdown-view-\(label)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    func testFormatRemainingShowsMMSSAndSecondsUnderOneMinute() {
        XCTAssertEqual(ShutdownCapsulePresentation.formatRemaining(nil), L("\(0)秒"))
        XCTAssertEqual(ShutdownCapsulePresentation.formatRemaining(-10), L("\(0)秒"))
        XCTAssertEqual(ShutdownCapsulePresentation.formatRemaining(0), L("\(0)秒"))
        XCTAssertEqual(ShutdownCapsulePresentation.formatRemaining(0.2), L("\(1)秒"))
        XCTAssertEqual(ShutdownCapsulePresentation.formatRemaining(45), L("\(45)秒"))
        XCTAssertEqual(ShutdownCapsulePresentation.formatRemaining(59), L("\(59)秒"))
        XCTAssertEqual(ShutdownCapsulePresentation.formatRemaining(59.2), "01:00")
        XCTAssertEqual(ShutdownCapsulePresentation.formatRemaining(60), "01:00")
        XCTAssertEqual(ShutdownCapsulePresentation.formatRemaining(65), "01:05")
        XCTAssertEqual(ShutdownCapsulePresentation.formatRemaining(600), "10:00")
        XCTAssertEqual(ShutdownCapsulePresentation.formatRemaining(3600), "60:00")
        XCTAssertEqual(ShutdownCapsulePresentation.formatRemaining(14400), "240:00")
    }

    func testCustomMinutesParsingBounds() {
        XCTAssertEqual(ShutdownCapsulePresentation.presetMinutes, [5, 10, 15, 30, 60])
        for mins in ShutdownCapsulePresentation.presetMinutes {
            XCTAssertEqual(ShutdownCapsulePresentation.parseCustomMinutes("\(mins)"), mins)
        }
        XCTAssertEqual(ShutdownCapsulePresentation.parseCustomMinutes("1"), 1)
        XCTAssertEqual(ShutdownCapsulePresentation.parseCustomMinutes("240"), 240)
        XCTAssertEqual(ShutdownCapsulePresentation.parseCustomMinutes("  15 \n"), 15)

        for invalid in ["", "   ", "0", "-1", "+10", "241", "1000", "15.5", "abc", "12分"] {
            XCTAssertNil(ShutdownCapsulePresentation.parseCustomMinutes(invalid), "Expected nil for \(invalid)")
        }
    }

    func testStatusLabelsAndEngineBackgroundTracking() {
        XCTAssertEqual(ShutdownCapsulePresentation.statusLabel(.queued), L("已排隊未確認"))
        XCTAssertEqual(ShutdownCapsulePresentation.statusLabel(.working), L("仍在工作"))
        XCTAssertEqual(ShutdownCapsulePresentation.statusLabel(.backgroundPending), L("背景任務未結束"))
        XCTAssertEqual(ShutdownCapsulePresentation.statusLabel(.awaitingApproval), L("等待核准"))
        XCTAssertEqual(ShutdownCapsulePresentation.statusLabel(.held), L("被保留"))
        XCTAssertEqual(ShutdownCapsulePresentation.statusLabel(.notStopped), L("期限到未收好"))
        XCTAssertEqual(ShutdownCapsulePresentation.statusLabel(.addedDuringShutdown), L("收工期間新增"))
        XCTAssertEqual(ShutdownCapsulePresentation.statusLabel(.idleBeforeSend), L("送前已閒置"))
        XCTAssertEqual(ShutdownCapsulePresentation.statusLabel(.interrupted), L("中斷待查"))
        XCTAssertEqual(ShutdownCapsulePresentation.statusLabel(.skipped), L("已略過"))
        XCTAssertEqual(ShutdownCapsulePresentation.statusLabel(.archived), L("已封存"))
        XCTAssertEqual(ShutdownCapsulePresentation.statusLabel(.offline), L("離線"))

        // Claude 具備背景任務追蹤能力；其餘引擎停下時標註未確認背景程序
        XCTAssertEqual(ShutdownCapsulePresentation.statusLabel(.stopped, backgroundUnverified: false), L("已停"))
        XCTAssertEqual(ShutdownCapsulePresentation.statusLabel(.stopped, backgroundUnverified: true), L("已轉閒置（未確認背景程序）"))
        let claudeStopped = ShutdownEntry(id: UUID(), engine: "claude", status: .stopped, notifiedAt: Date(), backgroundTasks: 0, acknowledged: false)
        XCTAssertEqual(ShutdownCapsulePresentation.statusLabel(for: claudeStopped), L("已停"))
        for engine in ["codex", "agy", "local", "copilot", "apple"] {
            let entry = ShutdownEntry(id: UUID(), engine: engine, status: .stopped, notifiedAt: Date(), backgroundTasks: 0, acknowledged: false)
            XCTAssertEqual(ShutdownCapsulePresentation.statusLabel(for: entry), L("已轉閒置（未確認背景程序）"), "engine=\(engine)")
        }

        XCTAssertEqual(ShutdownCapsulePresentation.engineDisplayName("claude"), "Claude")
        XCTAssertEqual(ShutdownCapsulePresentation.engineDisplayName("codex"), "Codex")
        XCTAssertEqual(ShutdownCapsulePresentation.engineDisplayName("agy"), "agy")
        XCTAssertEqual(ShutdownCapsulePresentation.engineDisplayName("copilot"), "Copilot")
        XCTAssertEqual(ShutdownCapsulePresentation.engineDisplayName("local"), L("本機模型"))
        XCTAssertEqual(ShutdownCapsulePresentation.engineDisplayName("apple"), "Apple")
        XCTAssertEqual(ShutdownCapsulePresentation.engineDisplayName(""), L("未知"))
    }

    func testStatusCountsAggregationAndOrder() {
        let entries = [
            ShutdownEntry(id: UUID(), engine: "claude", status: .stopped, notifiedAt: nil, backgroundTasks: 0, acknowledged: false),
            ShutdownEntry(id: UUID(), engine: "codex", status: .stopped, notifiedAt: nil, backgroundTasks: 0, acknowledged: false),
            ShutdownEntry(id: UUID(), engine: "agy", status: .stopped, notifiedAt: nil, backgroundTasks: 0, acknowledged: false),
            ShutdownEntry(id: UUID(), engine: "codex", status: .working, notifiedAt: nil, backgroundTasks: 0, acknowledged: false),
            ShutdownEntry(id: UUID(), engine: "agy", status: .working, notifiedAt: nil, backgroundTasks: 0, acknowledged: false),
            ShutdownEntry(id: UUID(), engine: "local", status: .queued, notifiedAt: nil, backgroundTasks: 0, acknowledged: false),
            ShutdownEntry(id: UUID(), engine: "claude", status: .held, notifiedAt: nil, backgroundTasks: 0, acknowledged: false),
        ]
        let counts = ShutdownCapsulePresentation.statusCounts(from: entries)
        XCTAssertEqual(counts, [
            ShutdownCapsulePresentation.StatusCount(status: .working, backgroundUnverified: false, count: 2),
            ShutdownCapsulePresentation.StatusCount(status: .queued, backgroundUnverified: false, count: 1),
            ShutdownCapsulePresentation.StatusCount(status: .held, backgroundUnverified: false, count: 1),
            ShutdownCapsulePresentation.StatusCount(status: .stopped, backgroundUnverified: false, count: 1),
            ShutdownCapsulePresentation.StatusCount(status: .stopped, backgroundUnverified: true, count: 2),
        ])
        XCTAssertEqual(counts.map(\.label), [
            L("仍在工作"),
            L("已排隊未確認"),
            L("被保留"),
            L("已停"),
            L("已轉閒置（未確認背景程序）"),
        ])

        // 只有不支援背景追蹤的引擎停下時，摘要不得顯示成「已停」
        let codexOnly = [
            ShutdownEntry(id: UUID(), engine: "codex", status: .stopped, notifiedAt: nil, backgroundTasks: 0, acknowledged: false),
        ]
        let codexCounts = ShutdownCapsulePresentation.statusCounts(from: codexOnly)
        XCTAssertEqual(codexCounts, [
            ShutdownCapsulePresentation.StatusCount(status: .stopped, backgroundUnverified: true, count: 1),
        ])
        XCTAssertEqual(codexCounts.first?.label, L("已轉閒置（未確認背景程序）"))
    }

    @MainActor
    func testPillLabelAndClockProgressionWithController() throws {
        let dir = try makeIsolatedDir("clock")
        var now = Date(timeIntervalSince1970: 1_700_000_000)
        let room = ShutdownRoom(id: UUID(), engine: "codex", state: .working)
        let controller = ShutdownCapsuleController(
            directory: dir,
            clock: { now },
            rooms: { [room] },
            deliver: { _, _ in .queued }
        )

        XCTAssertEqual(ShutdownCapsulePresentation.pillLabel(phase: controller.phase, remaining: controller.remaining(at: now)), L("收工"))

        controller.start(minutes: 5)
        XCTAssertEqual(ShutdownCapsulePresentation.pillLabel(phase: controller.phase, remaining: controller.remaining(at: now)), "05:00")

        now.addTimeInterval(255)
        XCTAssertEqual(ShutdownCapsulePresentation.pillLabel(phase: controller.phase, remaining: controller.remaining(at: now)), L("\(45)秒"))

        now.addTimeInterval(60)
        controller.reloadIfChanged()
        XCTAssertEqual(controller.phase, .finished)
        XCTAssertEqual(ShutdownCapsulePresentation.pillLabel(phase: controller.phase, remaining: controller.remaining(at: now)), L("已收工"))
    }

    @MainActor
    func testWarningReadOnlyAndFinishedRestartProtection() throws {
        let dir = try makeIsolatedDir("readonly")
        var now = Date(timeIntervalSince1970: 1_700_000_000)
        let room = ShutdownRoom(id: UUID(), engine: "claude", state: .working)
        let owner = ShutdownCapsuleController(
            directory: dir,
            clock: { now },
            rooms: { [room] },
            deliver: { _, _ in .queued }
        )
        owner.start(minutes: 10)

        // 雙實例：第二個實例應為唯讀並觸發警示、停用 Popover 按鈕
        let reader = ShutdownCapsuleController(directory: dir, clock: { now })
        XCTAssertTrue(reader.isReadOnly)
        XCTAssertNotNil(reader.warning)
        XCTAssertTrue(ShutdownCapsulePresentation.isWarningState(isReadOnly: reader.isReadOnly, warning: reader.warning))
        XCTAssertTrue(ShutdownCapsulePresentation.arePopoverActionsDisabled(isReadOnly: reader.isReadOnly, warning: reader.warning))
        XCTAssertNotNil(ShutdownCapsulePresentation.warningMessage(
            phase: reader.phase,
            isReadOnly: reader.isReadOnly,
            warning: reader.warning
        ))

        // 壞檔：唯讀＋警告時，其餘操作鈕停用，但「確認已閱並返回待機」維持可按，且不誤報「沒有未收好」
        let corruptDir = try makeIsolatedDir("corrupt")
        try Data("{broken".utf8).write(to: corruptDir.appendingPathComponent("shutdown-capsule.json"))
        let corrupt = ShutdownCapsuleController(directory: corruptDir)
        XCTAssertEqual(corrupt.phase, .finished)
        XCTAssertTrue(corrupt.isReadOnly)
        XCTAssertNotNil(corrupt.warning)
        XCTAssertTrue(corrupt.pendingReview.isEmpty)
        XCTAssertTrue(ShutdownCapsulePresentation.arePopoverActionsDisabled(isReadOnly: corrupt.isReadOnly, warning: corrupt.warning))
        XCTAssertTrue(ShutdownCapsulePresentation.canAcknowledge(
            phase: corrupt.phase,
            isReadOnly: corrupt.isReadOnly,
            warning: corrupt.warning
        ))
        XCTAssertFalse(ShutdownCapsulePresentation.canOfferRestartFromFinished(
            pendingReview: corrupt.pendingReview,
            isReadOnly: corrupt.isReadOnly,
            warning: corrupt.warning
        ))
        XCTAssertEqual(
            ShutdownCapsulePresentation.finishedSummarySubtitle(
                pendingReviewCount: corrupt.pendingReview.count,
                isReadOnly: corrupt.isReadOnly,
                warning: corrupt.warning
            ),
            L("無法讀取上次收工紀錄，不能確認哪些聊天室未收好。")
        )
        XCTAssertEqual(
            ShutdownCapsulePresentation.emptyPendingReviewMessage(
                isReadOnly: corrupt.isReadOnly,
                warning: corrupt.warning
            ),
            L("無法讀取上次收工紀錄，不能確認哪些聊天室未收好。")
        )

        // 確認已閱在非 finished 階段停用，但在 finished 且有 warning／isReadOnly 時仍可按
        XCTAssertFalse(ShutdownCapsulePresentation.canAcknowledge(phase: .idle, isReadOnly: false, warning: nil))
        XCTAssertFalse(ShutdownCapsulePresentation.canAcknowledge(phase: .counting(deadline: now.addingTimeInterval(60)), isReadOnly: true, warning: "read-only"))
        XCTAssertTrue(ShutdownCapsulePresentation.canAcknowledge(phase: .finished, isReadOnly: false, warning: nil))
        XCTAssertTrue(ShutdownCapsulePresentation.canAcknowledge(phase: .finished, isReadOnly: false, warning: "sleep warning"))
        XCTAssertTrue(ShutdownCapsulePresentation.canAcknowledge(phase: .finished, isReadOnly: true, warning: nil))

        // 無 warning 且無待續項目時，才顯示「沒有未收好」文案
        XCTAssertEqual(
            ShutdownCapsulePresentation.finishedSummarySubtitle(pendingReviewCount: 0, isReadOnly: false, warning: nil),
            L("本次收工沒有未收好的聊天室。")
        )
        XCTAssertEqual(
            ShutdownCapsulePresentation.emptyPendingReviewMessage(isReadOnly: false, warning: nil),
            L("上次收工沒有尚未收好的聊天室。")
        )
        XCTAssertEqual(
            ShutdownCapsulePresentation.finishedSummarySubtitle(pendingReviewCount: 2, isReadOnly: false, warning: "sleep warning"),
            L("尚有 \(2) 個聊天室還沒收好或待查。")
        )

        // 壞檔確認已閱會恢復待機與監督（paused = false）
        corrupt.acknowledgeAll()
        XCTAssertEqual(corrupt.phase, .idle)
        XCTAssertFalse(corrupt.paused)

        // 有未閱待續項目時，禁止從 finished 直接提供「重新開始新收工」
        now.addTimeInterval(700)
        owner.reloadIfChanged()
        XCTAssertEqual(owner.phase, .finished)
        XCTAssertFalse(owner.pendingReview.isEmpty)
        XCTAssertFalse(ShutdownCapsulePresentation.canOfferRestartFromFinished(
            pendingReview: owner.pendingReview,
            isReadOnly: owner.isReadOnly,
            warning: owner.warning
        ))

        // 無未閱待續且無警示時，才允許走明確二次確認重新開始
        XCTAssertTrue(ShutdownCapsulePresentation.canOfferRestartFromFinished(
            pendingReview: [],
            isReadOnly: false,
            warning: nil
        ))
    }

    @MainActor
    func testPillAndPendingSheetOffscreenRenderAndAckZeroAutoSend() throws {
        let dir = try makeIsolatedDir("sheet-render")
        var now = Date(timeIntervalSince1970: 1_700_000_000)
        let namedRoomID = UUID()
        let missingRoomID = UUID()
        let rooms = [
            ShutdownRoom(id: namedRoomID, engine: "claude", state: .working, background: 2),
            ShutdownRoom(id: missingRoomID, engine: "apple", state: .working),
        ]
        var deliverCount = 0
        let controller = ShutdownCapsuleController(
            directory: dir,
            clock: { now },
            rooms: { rooms },
            deliver: { _, _ in
                deliverCount += 1
                return .queued
            },
            name: { id in id == namedRoomID ? "主要工作區" : nil }
        )

        controller.start(minutes: 5)
        XCTAssertEqual(deliverCount, 2)
        now.addTimeInterval(400)
        controller.reloadIfChanged()
        XCTAssertEqual(controller.phase, .finished)
        XCTAssertEqual(controller.pendingReview.count, 2)
        XCTAssertEqual(controller.displayName(for: namedRoomID), "主要工作區")
        XCTAssertEqual(controller.displayName(for: missingRoomID), L("已移除的聊天室（\(missingRoomID.uuidString.prefix(8))）"))

        // 重設送訊計數，確認顯示膠囊／待續視窗與點確認已閱期間絕不送訊息或喚醒
        deliverCount = 0

        // 不更動 NSApplication.shared.activationPolicy，直接離屏渲染驗證
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: -5000, y: -5000, width: 600, height: 480),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil }

        let pillHost = NSHostingView(
            rootView: ShutdownCapsulePill()
                .environmentObject(controller)
                .environment(\.uiScale, 1.0)
        )
        pillHost.frame = NSRect(x: 0, y: 0, width: 160, height: 40)
        window.contentView = pillHost
        pillHost.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(pillHost.fittingSize.width, 0)
        XCTAssertGreaterThan(pillHost.fittingSize.height, 0)

        let sheetHost = NSHostingView(
            rootView: ShutdownPendingSheet(controller: controller)
                .environment(\.uiScale, 1.0)
        )
        sheetHost.frame = NSRect(x: 0, y: 0, width: 520, height: 400)
        window.contentView = sheetHost
        sheetHost.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(sheetHost.fittingSize.width, 0)
        XCTAssertGreaterThan(sheetHost.fittingSize.height, 0)
        XCTAssertEqual(deliverCount, 0)

        controller.acknowledgeAll()
        XCTAssertEqual(controller.phase, .idle)
        XCTAssertTrue(controller.pendingReview.isEmpty)
        XCTAssertEqual(deliverCount, 0)
    }

    @MainActor
    func testCanCancelMatchesBackendGuardWithSleepWarningAndReadOnly() throws {
        // 防休眠失敗＋counting：有警告但不唯讀，後端允許取消，畫面也應允許取消
        let sleepDir = try makeIsolatedDir("sleep-warn")
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let room = ShutdownRoom(id: UUID(), engine: "claude", state: .working)
        let sleepBackend = AlwaysFailIdleSleepBackend()
        let sleepController = ShutdownCapsuleController(
            directory: sleepDir,
            clock: { now },
            rooms: { [room] },
            deliver: { _, _ in .queued },
            backend: sleepBackend
        )
        sleepController.start(minutes: 5)
        if case .counting = sleepController.phase {} else {
            XCTFail("Expected counting phase after start")
        }
        XCTAssertFalse(sleepController.isReadOnly)
        XCTAssertEqual(sleepController.warning, L("收工期間無法防止系統休眠。"))
        XCTAssertTrue(ShutdownCapsulePresentation.canCancel(
            phase: sleepController.phase,
            isReadOnly: sleepController.isReadOnly,
            warning: sleepController.warning
        ))

        // 實際呼叫後端 cancel() 確認確實可取消回 idle
        sleepController.cancel()
        XCTAssertEqual(sleepController.phase, .idle)
        XCTAssertFalse(ShutdownCapsulePresentation.canCancel(
            phase: sleepController.phase,
            isReadOnly: sleepController.isReadOnly,
            warning: sleepController.warning
        ))

        // 另一實例倒數中（唯讀）：後端不允許取消，畫面應停用
        let dualDir = try makeIsolatedDir("dual-readonly")
        let owner = ShutdownCapsuleController(
            directory: dualDir,
            clock: { now },
            rooms: { [room] },
            deliver: { _, _ in .queued }
        )
        owner.start(minutes: 10)
        let reader = ShutdownCapsuleController(directory: dualDir, clock: { now })
        XCTAssertTrue(reader.isReadOnly)
        if case .counting = reader.phase {} else {
            XCTFail("Expected reader in counting phase")
        }
        XCTAssertFalse(ShutdownCapsulePresentation.canCancel(
            phase: reader.phase,
            isReadOnly: reader.isReadOnly,
            warning: reader.warning
        ))
        reader.cancel()
        if case .counting = reader.phase {} else {
            XCTFail("Read-only reader must not cancel owner countdown")
        }

        // 壞檔唯讀（finished、確認後 idle、及假設 counting+isReadOnly）：皆不可取消
        let corruptDir = try makeIsolatedDir("corrupt-cancel")
        try Data("{broken".utf8).write(to: corruptDir.appendingPathComponent("shutdown-capsule.json"))
        let corrupt = ShutdownCapsuleController(directory: corruptDir)
        XCTAssertTrue(corrupt.isReadOnly)
        XCTAssertEqual(corrupt.phase, .finished)
        XCTAssertFalse(ShutdownCapsulePresentation.canCancel(
            phase: corrupt.phase,
            isReadOnly: corrupt.isReadOnly,
            warning: corrupt.warning
        ))
        XCTAssertFalse(ShutdownCapsulePresentation.canCancel(
            phase: .counting(deadline: now.addingTimeInterval(60)),
            isReadOnly: corrupt.isReadOnly,
            warning: corrupt.warning
        ))
        corrupt.acknowledgeAll()
        XCTAssertEqual(corrupt.phase, .idle)
        XCTAssertFalse(ShutdownCapsulePresentation.canCancel(
            phase: corrupt.phase,
            isReadOnly: corrupt.isReadOnly,
            warning: corrupt.warning
        ))

        // 非倒數階段即使沒有警告也不可取消
        XCTAssertFalse(ShutdownCapsulePresentation.canCancel(phase: .idle, isReadOnly: false, warning: nil))
        XCTAssertFalse(ShutdownCapsulePresentation.canCancel(phase: .finished, isReadOnly: false, warning: nil))
    }

    @MainActor
    func testCorruptRecordWarningDiffersBetweenFinishedAndIdleAfterAck() throws {
        let corruptDir = try makeIsolatedDir("corrupt-warning-phases")
        try Data("{broken".utf8).write(to: corruptDir.appendingPathComponent("shutdown-capsule.json"))
        let corrupt = ShutdownCapsuleController(directory: corruptDir)

        // 尚未確認（phase == .finished）：顯示後端原本的「確認後才恢復自動作業」提示
        XCTAssertEqual(corrupt.phase, .finished)
        XCTAssertTrue(corrupt.isReadOnly)
        XCTAssertEqual(corrupt.failureKind, .corrupt)
        let beforeAck = ShutdownCapsulePresentation.warningMessage(
            phase: corrupt.phase,
            isReadOnly: corrupt.isReadOnly,
            warning: corrupt.warning,
            failureKind: corrupt.failureKind
        )
        XCTAssertEqual(beforeAck, L("收工紀錄無法安全讀寫，已保留原檔。確認後才恢復自動作業。"))

        // 確認已閱後（phase == .idle 且維持唯讀）：.corrupt 才顯示已恢復自動作業及移走／刪除檔案再重開的明確指引
        corrupt.acknowledgeAll()
        XCTAssertEqual(corrupt.phase, .idle)
        XCTAssertTrue(corrupt.isReadOnly)
        XCTAssertEqual(corrupt.failureKind, .corrupt)
        XCTAssertFalse(corrupt.paused)

        let folderDisplay = ShutdownCapsulePresentation.shutdownRecordFolderDisplay
        let afterAck = ShutdownCapsulePresentation.warningMessage(
            phase: corrupt.phase,
            isReadOnly: corrupt.isReadOnly,
            warning: corrupt.warning,
            failureKind: corrupt.failureKind
        )
        XCTAssertNotEqual(afterAck, beforeAck)
        XCTAssertEqual(
            afterAck,
            L("收工紀錄檔無法讀取（可能損毀，或是由較新版本寫的），已保留原檔未覆寫；自動作業已恢復，但無法開始新的收工。要再使用收工，請先把 \(folderDisplay) 底下的 shutdown-capsule.json 移到別的資料夾保存（請不要刪除），再重開 codenv。")
        )
        XCTAssertTrue(afterAck?.contains("shutdown-capsule.json") == true)
        XCTAssertTrue(afterAck?.contains(folderDisplay) == true)
        // 較新版本寫的有效紀錄也會被當成讀不了：指引只能叫人「移到別處保存」，不能叫人刪除或移走了事
        XCTAssertTrue(afterAck?.contains("請不要刪除") == true)
        XCTAssertFalse(afterAck?.contains("移走或刪除") == true)
    }

    func testEnglishTranslationsCoverUpdatedShutdownCapsuleKeys() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("Resources/i18n/en.json"))
        let table = try JSONDecoder().decode([String: String].self, from: data)

        // 規格 H2：非支援背景追蹤引擎應使用新鍵，且舊鍵不該留存
        XCTAssertNil(table["已停（未確認背景程序）"])
        let unverifiedIdle = try XCTUnwrap(table["已轉閒置（未確認背景程序）"])
        XCTAssertFalse(unverifiedIdle.isEmpty)
        XCTAssertTrue(unverifiedIdle.allSatisfy(\.isASCII))

        // 壞檔確認後的新說明鍵應存在、為非空英文且保留 1 個 %@ 插值
        let corruptIdleKey = "收工紀錄檔無法讀取（可能損毀，或是由較新版本寫的），已保留原檔未覆寫；自動作業已恢復，但無法開始新的收工。要再使用收工，請先把 %@ 底下的 shutdown-capsule.json 移到別的資料夾保存（請不要刪除），再重開 codenv。"
        let corruptIdleEn = try XCTUnwrap(table[corruptIdleKey])
        XCTAssertFalse(corruptIdleEn.isEmpty)
        XCTAssertTrue(corruptIdleEn.allSatisfy(\.isASCII))
        XCTAssertTrue(corruptIdleEn.contains("%@"))
        XCTAssertTrue(corruptIdleEn.contains("shutdown-capsule.json"))

        // I/O 失敗與待寫啟動的英文翻譯應存在、為非空 ASCII，且 I/O 翻譯不得引導刪除或移走
        let ioIdleKey = "暫時無法讀寫收工紀錄，原檔未動；自動作業已恢復，但無法開始新的收工。請保留紀錄檔，稍後重開 codenv 再試。"
        let ioIdleEn = try XCTUnwrap(table[ioIdleKey])
        XCTAssertFalse(ioIdleEn.isEmpty)
        XCTAssertTrue(ioIdleEn.allSatisfy(\.isASCII))
        XCTAssertFalse(ioIdleEn.lowercased().contains("delete"))
        XCTAssertFalse(ioIdleEn.lowercased().contains("move"))
        XCTAssertFalse(ioIdleEn.lowercased().contains("corrupt"))

        for key in ["正在啟動收工…", "正在啟動收工。點一下可取消收工。", "正在等待寫入收工紀錄，完成後會送出通知並開始倒數。"] {
            let value = try XCTUnwrap(table[key], "Missing en.json key: \(key)")
            XCTAssertFalse(value.isEmpty)
            XCTAssertTrue(value.allSatisfy(\.isASCII), key)
        }

        // 驗證關鍵插值鍵在英文表存在
        for key in ["%@秒", "尚有 %@ 個聊天室還沒收好或待查。", "已移除的聊天室（%@）"] {
            let value = try XCTUnwrap(table[key], "Missing en.json key: \(key)")
            XCTAssertFalse(value.isEmpty)
            XCTAssertTrue(value.contains("%@"))
        }
    }

    @MainActor
    func testIOFailureAfterFiveBusyTimeoutsDoesNotSuggestDeleteOrMove() throws {
        let dir = try makeIsolatedDir("io-busy-5x")
        let owner = ShutdownCapsuleController(directory: dir)
        owner.start(minutes: 1)
        XCTAssertEqual(owner.phase, .finished)

        let reader = ShutdownCapsuleController(directory: dir)
        let lockPath = dir.appendingPathComponent("shutdown-capsule.json.lock").path
        let fd = open(lockPath, O_CREAT | O_RDWR, 0o600)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        defer { _ = flock(fd, LOCK_UN) }

        for _ in 1...5 {
            reader.reloadIfChanged()
        }
        XCTAssertTrue(reader.isReadOnly)
        XCTAssertEqual(reader.phase, .finished)
        XCTAssertEqual(reader.failureKind, .io)

        let beforeAck = try XCTUnwrap(ShutdownCapsulePresentation.warningMessage(
            phase: reader.phase,
            isReadOnly: reader.isReadOnly,
            warning: reader.warning,
            failureKind: reader.failureKind
        ))
        XCTAssertFalse(beforeAck.contains("刪除"))
        XCTAssertFalse(beforeAck.contains("移走"))
        XCTAssertFalse(beforeAck.lowercased().contains("delete"))
        XCTAssertFalse(beforeAck.lowercased().contains("move"))

        reader.acknowledgeAll()
        XCTAssertEqual(reader.phase, .idle)
        XCTAssertTrue(reader.isReadOnly)
        XCTAssertEqual(reader.failureKind, .io)

        let afterAck = try XCTUnwrap(ShutdownCapsulePresentation.warningMessage(
            phase: reader.phase,
            isReadOnly: reader.isReadOnly,
            warning: reader.warning,
            failureKind: reader.failureKind
        ))
        XCTAssertEqual(
            afterAck,
            L("暫時無法讀寫收工紀錄，原檔未動；自動作業已恢復，但無法開始新的收工。請保留紀錄檔，稍後重開 codenv 再試。")
        )
        XCTAssertFalse(afterAck.contains("刪除"), "I/O failure message must not contain 刪除: \(afterAck)")
        XCTAssertFalse(afterAck.contains("移走"), "I/O failure message must not contain 移走: \(afterAck)")
        XCTAssertFalse(afterAck.contains("損毀"), "I/O failure message must not contain 損毀: \(afterAck)")
        XCTAssertFalse(afterAck.lowercased().contains("delete"), "I/O failure message must not contain delete: \(afterAck)")
        XCTAssertFalse(afterAck.lowercased().contains("move"), "I/O failure message must not contain move: \(afterAck)")
        XCTAssertFalse(afterAck.lowercased().contains("corrupt"), "I/O failure message must not contain corrupt: \(afterAck)")

        // failureKind 為 nil 時也不得誤判成損毀刪檔
        let unknownIdle = try XCTUnwrap(ShutdownCapsulePresentation.warningMessage(
            phase: .idle,
            isReadOnly: true,
            warning: nil,
            failureKind: nil
        ))
        XCTAssertFalse(unknownIdle.contains("刪除"))
        XCTAssertFalse(unknownIdle.contains("移走"))
        XCTAssertFalse(unknownIdle.lowercased().contains("delete"))
    }

    @MainActor
    func testBusyStartShowsStartingAndAllowsCancelWithoutDelivery() throws {
        let dir = try makeIsolatedDir("busy-start-cancel")
        let recordURL = dir.appendingPathComponent("shutdown-capsule.json")
        let room = ShutdownRoom(id: UUID(), engine: "agy", state: .working)
        var sent = 0
        let controller = ShutdownCapsuleController(
            directory: dir,
            rooms: { [room] },
            deliver: { _, _ in
                sent += 1
                return .queued
            }
        )

        let lockPath = dir.appendingPathComponent("shutdown-capsule.json.lock").path
        let fd = open(lockPath, O_CREAT | O_RDWR, 0o600)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)

        controller.start(minutes: 5)
        XCTAssertEqual(controller.phase, .idle)
        XCTAssertTrue(controller.startPending)
        XCTAssertEqual(sent, 0)

        XCTAssertTrue(ShutdownCapsulePresentation.canCancel(
            phase: controller.phase,
            isReadOnly: controller.isReadOnly,
            warning: controller.warning,
            startPending: controller.startPending
        ))
        XCTAssertEqual(
            ShutdownCapsulePresentation.pillLabel(
                phase: controller.phase,
                remaining: controller.remaining(at: Date()),
                startPending: controller.startPending
            ),
            L("正在啟動收工…")
        )

        controller.cancel()
        XCTAssertFalse(controller.startPending)
        XCTAssertFalse(ShutdownCapsulePresentation.canCancel(
            phase: controller.phase,
            isReadOnly: controller.isReadOnly,
            warning: controller.warning,
            startPending: controller.startPending
        ))
        XCTAssertEqual(
            ShutdownCapsulePresentation.pillLabel(
                phase: controller.phase,
                remaining: controller.remaining(at: Date()),
                startPending: controller.startPending
            ),
            L("收工")
        )

        XCTAssertEqual(flock(fd, LOCK_UN), 0)
        controller.reloadIfChanged()
        controller.reloadIfChanged()

        XCTAssertEqual(sent, 0)
        XCTAssertEqual(controller.phase, .idle)
        XCTAssertFalse(controller.startPending)
        XCTAssertFalse(FileManager.default.fileExists(atPath: recordURL.path))
    }
}
