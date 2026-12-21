import AppKit
import XCTest
@testable import Workbench

/// 進度列高度：WindowHost.layoutPetSlot 設的 frame 高度，要等於 PetTimersHost.resizeForTasks 想要的高度，
/// 否則在「桌寵空位關著」時兩邊互相呼叫（resizeForTasks → onHeightChange → layoutPetSlot → setMinimumHeight → resizeForTasks）無限遞迴。
/// 00.08.10／00.08.11 在「桌寵空位關著、沒有任務」時啟動就當機。
/// （空位開著時 onHeightChange 直接 return，不會遞迴；WindowHost.swift 的 guard。）
final class PetTimersHeightTests: XCTestCase {
    private func makeIsolatedDefaults() throws -> UserDefaults {
        let suiteName = "codenv-test-pettimers-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }
        return defaults
    }

    /// 以現有內部 API 清空全域單例 PetTimers.shared，避免其他測試殘留任務影響斷言
    private func clearSharedPetTimers() {
        for id in Array(PetTimers.shared.model.tasks.keys) {
            PetTimers.shared.handle(["cmd": "cancel", "id": id])
        }
    }

    /// 跟 WindowHost.layoutPetSlot 的 timerBase 同一條
    private func timerBase(slotH: CGFloat) -> CGFloat {
        max(0, slotH - 6 - (slotH >= PetSlotView.termSize * 2 + 6 + 14 ? PetSlotView.termSize * 2 + 16 : slotH >= PetSlotView.termSize + 14 ? PetSlotView.termSize + 10 : 0))
    }

    /// 模擬 layoutPetSlot ↔ resizeForTasks：resize 想要的高度跟目前不同就改高度，並（只有空位關著時）再觸發 layout。回傳來回幾次，到 limit 視為無限遞迴。
    private func bounces(layout: (_ n: Int, _ base: CGFloat, _ slotH: CGFloat, _ h: CGFloat) -> CGFloat,
                         wanted: (_ n: Int, _ base: CGFloat, _ h: CGFloat) -> CGFloat,
                         n: Int, slotH: CGFloat, h: CGFloat, limit: Int = 50) -> Int {
        let base = timerBase(slotH: slotH)
        var count = 0
        var frameH = layout(n, base, slotH, h)
        while count < limit {
            let w = wanted(n, base, h)
            if abs(frameH - w) <= 0.5 { return count }
            frameH = w                                   // resizeForTasks 改高度
            count += 1
            if slotH != 0 { return count }              // 空位開著：onHeightChange 直接 return，不會再 layout
            frameH = layout(n, base, slotH, h)          // 空位關著：onHeightChange → layoutPetSlot 又設回去
        }
        return limit
    }

    private let slots: [CGFloat] = [0, 8, 12, 16, 20, 60, 100, 160, 300]   // 8、12 讓 timerBase 落在 0～10 之間

    private func layoutFormula(showsInSlot: Bool) -> (Int, CGFloat, CGFloat, CGFloat) -> CGFloat {
        { n, base, slotH, h in
            PetTimersHost.layoutHeight(taskCount: n, timerBase: base, slotH: slotH, parentHeight: h, showsInSlot: showsInSlot)
        }
    }

    private func wantedFormula(showsInSlot: Bool) -> (Int, CGFloat, CGFloat) -> CGFloat {
        { n, base, h in
            PetTimersHost.wantedHeight(taskCount: n, minimumHeight: base, parentHeight: h, showsInSlot: showsInSlot)
        }
    }

    func testFlagDefaultsToFalseWithoutWritingPreferences() throws {
        let defaults = try makeIsolatedDefaults()
        XCTAssertNil(defaults.object(forKey: PetTimersHost.inSlotDefaultsKey))
        XCTAssertFalse(PetTimersHost.showsInSlot(defaults: defaults), "未設定 petTimersInSlot 時預設必須為 false（隱藏）")
        XCTAssertNil(defaults.object(forKey: PetTimersHost.inSlotDefaultsKey), "讀取旗標不應寫入 UserDefaults")

        defaults.set(true, forKey: PetTimersHost.inSlotDefaultsKey)
        XCTAssertTrue(PetTimersHost.showsInSlot(defaults: defaults))

        defaults.set(false, forKey: PetTimersHost.inSlotDefaultsKey)
        XCTAssertFalse(PetTimersHost.showsInSlot(defaults: defaults))
    }

    func testCurrentFormulasNeverBounceWhenEnabledOrHidden() {
        // 旗標 true：與 main 行為完全相同（空位關著 0 次來回；空位開著最多長高 1 次）
        for slotH in slots {
            for n in 0...8 {
                let c = bounces(layout: layoutFormula(showsInSlot: true), wanted: wantedFormula(showsInSlot: true), n: n, slotH: slotH, h: 600)
                XCTAssertLessThanOrEqual(c, slotH == 0 ? 0 : 1, "showsInSlot=true slotH=\(slotH) n=\(n)：進度列高度來回改了 \(c) 次")
            }
        }
        // 旗標 false：無論有無任務、空位開關，layout 與 wanted 永遠一致，0 次來回
        for slotH in slots {
            for n in 0...8 {
                let c = bounces(layout: layoutFormula(showsInSlot: false), wanted: wantedFormula(showsInSlot: false), n: n, slotH: slotH, h: 600)
                XCTAssertEqual(c, 0, "showsInSlot=false slotH=\(slotH) n=\(n)：隱藏時不應有任何高度來回（實測 \(c) 次）")
            }
        }
    }

    /// 修之前的 resizeForTasks 算式（沒任務時至少 10）：空位關著、沒任務時永遠對不上 layout 的 0 → 當機。證明這個測試抓得到那個 bug
    func testOldResizeFormulaBouncesForeverWhenPetSlotClosedAndNoTasks() {
        let oldWanted: (Int, CGFloat, CGFloat) -> CGFloat = { n, base, h in min(h, max(base, CGFloat(n) * PetTimersView.rowH + 10)) }
        XCTAssertEqual(bounces(layout: layoutFormula(showsInSlot: true), wanted: oldWanted, n: 0, slotH: 0, h: 600), 50)
        // 有任務時兩邊本來就一致：舊算式不會當
        XCTAssertEqual(bounces(layout: layoutFormula(showsInSlot: true), wanted: oldWanted, n: 2, slotH: 0, h: 600), 0)
    }

    func testHiddenFlagReportsZeroTaskHeightForZeroOneAndManyTasks() {
        let parentH: CGFloat = 600
        for n in [0, 1, 2, 5, 100] {
            // neededHeight 一律等於 0 任務
            XCTAssertEqual(
                PetTimersHost.neededHeight(taskCount: n, parentHeight: parentH, showsInSlot: false),
                PetTimersHost.neededHeight(taskCount: 0, parentHeight: parentH, showsInSlot: true),
                "showsInSlot=false n=\(n) 的 neededHeight 必須等於 0 任務"
            )
            XCTAssertEqual(PetTimersHost.neededHeight(taskCount: n, parentHeight: parentH, showsInSlot: false), 0)

            // layoutHeight 與 wantedHeight 對所有 slotH 都等於 0 任務
            for slotH in slots {
                let base = timerBase(slotH: slotH)
                XCTAssertEqual(
                    PetTimersHost.layoutHeight(taskCount: n, timerBase: base, slotH: slotH, parentHeight: parentH, showsInSlot: false),
                    PetTimersHost.layoutHeight(taskCount: 0, timerBase: base, slotH: slotH, parentHeight: parentH, showsInSlot: true),
                    "showsInSlot=false slotH=\(slotH) n=\(n) 的 layoutHeight 必須等於 0 任務"
                )
                XCTAssertEqual(
                    PetTimersHost.wantedHeight(taskCount: n, minimumHeight: base, parentHeight: parentH, showsInSlot: false),
                    PetTimersHost.wantedHeight(taskCount: 0, minimumHeight: base, parentHeight: parentH, showsInSlot: true),
                    "showsInSlot=false slotH=\(slotH) n=\(n) 的 wantedHeight 必須等於 0 任務"
                )
            }
        }
    }

    func testEnabledFlagMatchesMainBehaviorExactly() {
        // 與 main 原本測試使用同一組輸入對照原本期望值
        XCTAssertEqual(PetTimersHost.wantedHeight(taskCount: 0, minimumHeight: 0, parentHeight: 600, showsInSlot: true), 0)
        XCTAssertEqual(PetTimersHost.neededHeight(taskCount: 0, parentHeight: 600, showsInSlot: true), 0)
        XCTAssertEqual(PetTimersHost.neededHeight(taskCount: 1, parentHeight: 600, showsInSlot: true), PetTimersView.rowH + 10)
        XCTAssertEqual(PetTimersHost.neededHeight(taskCount: 3, parentHeight: 600, showsInSlot: true), 3 * PetTimersView.rowH + 10)
        XCTAssertEqual(PetTimersHost.neededHeight(taskCount: 100, parentHeight: 120, showsInSlot: true), 120)

        // 空位關著（slotH == 0）時 layoutHeight == neededHeight；空位開著時 layoutHeight == timerBase
        XCTAssertEqual(PetTimersHost.layoutHeight(taskCount: 2, timerBase: 0, slotH: 0, parentHeight: 600, showsInSlot: true), 2 * PetTimersView.rowH + 10)
        let base160 = timerBase(slotH: 160)
        XCTAssertEqual(PetTimersHost.layoutHeight(taskCount: 2, timerBase: base160, slotH: 160, parentHeight: 600, showsInSlot: true), base160)
    }

    /// 沿用 C580 的計次方式：以真實 PetTimersHost + 父視圖 + onHeightChange 回呼驗證
    /// 「旗標 false＋有任務＋空位關著」不會造成重排無限遞迴，且畫面隱藏、不吃滑鼠、高度維持 0。
    func testHiddenHostWithTasksAndClosedPetSlotDoesNotTriggerRecursiveRelayout() throws {
        clearSharedPetTimers()
        addTeardownBlock { self.clearSharedPetTimers() }
        XCTAssertTrue(PetTimers.shared.isEmpty)

        let defaults = try makeIsolatedDefaults()
        let taskIDs = ["c580-hidden-1", "c580-hidden-2"]

        let parent = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 600))
        let host = PetTimersHost(rootView: PetTimersView(defaults: defaults))
        parent.addSubview(host)

        var layoutCalls = 0
        func simulateClosedSlotLayout() {
            layoutCalls += 1
            guard layoutCalls <= 20 else { return } // 保護上限，對齊 C580 <= 20
            let h = parent.bounds.height
            let shows = PetTimersHost.showsInSlot(defaults: defaults)
            host.isHidden = !shows
            host.frame = NSRect(
                x: 0, y: 0, width: 150,
                height: PetTimersHost.layoutHeight(taskCount: PetTimers.shared.model.tasks.count, timerBase: 0, slotH: 0, parentHeight: h, showsInSlot: shows)
            )
            host.setMinimumHeight(0)
        }
        host.onHeightChange = { simulateClosedSlotLayout() }

        // 初始排版（空位關著、無任務）
        simulateClosedSlotLayout()
        XCTAssertEqual(layoutCalls, 1)
        XCTAssertTrue(host.isHidden)
        XCTAssertEqual(host.frame.height, 0)

        // 塞入 1 個與第 2 個任務，並讓 RunLoop 派送 Combine $tick
        let beforeAdd = layoutCalls
        PetTimers.shared.inject(id: taskIDs[0], label: "長任務一", eta: 600)
        PetTimers.shared.inject(id: taskIDs[1], label: "長任務二", eta: 600, done: 3, total: 10)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        let addCalls = layoutCalls - beforeAdd

        XCTAssertEqual(addCalls, 0, "旗標 false 時新增任務不得觸發 layoutPetSlot 重排")
        XCTAssertTrue(host.isHidden)
        XCTAssertEqual(host.frame.height, 0)
        XCTAssertEqual(PetTimersHost.neededHeight(parentHeight: 600, defaults: defaults), 0)
        XCTAssertNil(host.hitTest(NSPoint(x: 10, y: 10)), "旗標 false 時進度列不應攔截滑鼠事件")

        // 取消任務
        let beforeRemove = layoutCalls
        for id in taskIDs { PetTimers.shared.handle(["cmd": "cancel", "id": id]) }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        let removeCalls = layoutCalls - beforeRemove

        XCTAssertEqual(removeCalls, 0, "旗標 false 時取消任務不得觸發 layoutPetSlot 重排")
        XCTAssertEqual(host.frame.height, 0)
    }

    /// 對照組：旗標 true＋空位關著時，新增與取消任務皆正常觸發一次重排且不無限遞迴（<= 20）。
    func testEnabledHostWithTasksAndClosedPetSlotRelayoutsOncePerChange() throws {
        clearSharedPetTimers()
        addTeardownBlock { self.clearSharedPetTimers() }
        XCTAssertTrue(PetTimers.shared.isEmpty)

        let defaults = try makeIsolatedDefaults()
        defaults.set(true, forKey: PetTimersHost.inSlotDefaultsKey)
        let taskID = "c580-enabled-1"

        let parent = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 600))
        let host = PetTimersHost(rootView: PetTimersView(defaults: defaults))
        parent.addSubview(host)

        var layoutCalls = 0
        func simulateClosedSlotLayout() {
            layoutCalls += 1
            guard layoutCalls <= 20 else { return }
            let h = parent.bounds.height
            let shows = PetTimersHost.showsInSlot(defaults: defaults)
            host.isHidden = !shows
            host.frame = NSRect(
                x: 0, y: 0, width: 150,
                height: PetTimersHost.layoutHeight(taskCount: PetTimers.shared.model.tasks.count, timerBase: 0, slotH: 0, parentHeight: h, showsInSlot: shows)
            )
            host.setMinimumHeight(0)
        }
        host.onHeightChange = { simulateClosedSlotLayout() }

        simulateClosedSlotLayout()
        XCTAssertFalse(host.isHidden)
        XCTAssertEqual(host.frame.height, 0)

        let beforeAdd = layoutCalls
        PetTimers.shared.inject(id: taskID, label: "開啟顯示對照", eta: 600)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        let addCalls = layoutCalls - beforeAdd

        XCTAssertGreaterThanOrEqual(addCalls, 1)
        XCTAssertLessThanOrEqual(addCalls, 20)
        XCTAssertEqual(host.frame.height, PetTimersView.rowH + 10)
        XCTAssertEqual(PetTimersHost.neededHeight(parentHeight: 600, defaults: defaults), PetTimersView.rowH + 10)

        let beforeRemove = layoutCalls
        PetTimers.shared.handle(["cmd": "cancel", "id": taskID])
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        let removeCalls = layoutCalls - beforeRemove

        XCTAssertGreaterThanOrEqual(removeCalls, 1)
        XCTAssertLessThanOrEqual(removeCalls, 20)
        XCTAssertEqual(host.frame.height, 0)
    }

    /// 驗證 PetTimersHost.hitTest 本身的旗標判斷（不依賴 isHidden == true）：
    /// 旗標 false 且有任務時，即使手動把 host.isHidden 設為 false、frame 非零，hitTest 仍回 nil；
    /// 旗標 true、有任務、isHidden == false 且點在內容範圍內時，hitTest 回非 nil。
    /// NSHostingView 必須掛進 NSWindow 並完成排版才會建立 SwiftUI hit-test 層級，因此使用離屏且不顯示的最小 NSWindow。
    @MainActor
    func testHitTestRespectsInSlotFlagEvenWhenNotHidden() throws {
        clearSharedPetTimers()
        addTeardownBlock { self.clearSharedPetTimers() }
        XCTAssertTrue(PetTimers.shared.isEmpty)

        // 避免測試程序建立離屏 NSWindow 時搶焦點或出現在 Dock
        NSApplication.shared.setActivationPolicy(.prohibited)

        PetTimers.shared.inject(id: "c580-hittest-1", label: "HitTest 任務", eta: 600)
        XCTAssertFalse(PetTimers.shared.isEmpty)

        let testFrame = NSRect(x: 0, y: 0, width: 150, height: PetTimersView.rowH + 10)
        let contentPoint = NSPoint(x: 20, y: 14)

        func makeOffscreenWindow() -> (NSWindow, NSView) {
            let win = NSWindow(
                contentRect: NSRect(x: -20000, y: -20000, width: 300, height: 600),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            win.isReleasedWhenClosed = false
            let container = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 600))
            win.contentView = container
            return (win, container)
        }

        // 旗標 false、有任務、手動 isHidden = false：仍應由 PetTimersHost.hitTest 旗標守門回 nil
        let (hiddenWin, hiddenParent) = makeOffscreenWindow()
        defer { hiddenWin.contentView = nil; hiddenWin.close() }
        let hiddenDefaults = try makeIsolatedDefaults()
        let hiddenHost = PetTimersHost(rootView: PetTimersView(defaults: hiddenDefaults))
        hiddenParent.addSubview(hiddenHost)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        hiddenHost.isHidden = false
        hiddenHost.frame = testFrame
        hiddenWin.layoutIfNeeded()

        XCTAssertFalse(PetTimersHost.showsInSlot(defaults: hiddenDefaults))
        XCTAssertFalse(hiddenHost.isHidden)
        XCTAssertTrue(hiddenHost.frame.contains(contentPoint))
        XCTAssertNil(hiddenHost.hitTest(contentPoint), "旗標 false 時即使 isHidden=false 且有任務，hitTest 仍應回 nil")

        // 對照組：旗標 true、有任務、isHidden = false、點在內容範圍內應回非 nil
        let (enabledWin, enabledParent) = makeOffscreenWindow()
        defer { enabledWin.contentView = nil; enabledWin.close() }
        let enabledDefaults = try makeIsolatedDefaults()
        enabledDefaults.set(true, forKey: PetTimersHost.inSlotDefaultsKey)
        let enabledHost = PetTimersHost(rootView: PetTimersView(defaults: enabledDefaults))
        enabledParent.addSubview(enabledHost)
        enabledHost.frame = testFrame
        enabledWin.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        enabledWin.layoutIfNeeded()

        XCTAssertTrue(PetTimersHost.showsInSlot(defaults: enabledDefaults))
        XCTAssertFalse(enabledHost.isHidden)
        XCTAssertTrue(enabledHost.frame.contains(contentPoint))
        XCTAssertNotNil(enabledHost.hitTest(contentPoint), "旗標 true、有任務且 isHidden=false 時，點在內容範圍內 hitTest 應回非 nil")
    }

    func testTimerBaseCoversSubTenRange() {
        XCTAssertTrue(timerBase(slotH: 8) > 0 && timerBase(slotH: 8) < 10)
        XCTAssertTrue(timerBase(slotH: 12) > 0 && timerBase(slotH: 12) < 10)
    }
}
