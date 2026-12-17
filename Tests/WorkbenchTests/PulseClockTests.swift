import AppKit
import QuartzCore
import SwiftUI
import XCTest
@testable import Workbench

final class PulseClockTests: XCTestCase {
    private func ensureBackgroundAppState() {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: app)
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
    }

    // ① users 0→1 且允許動畫時 isRunning 為 true、1→0 回 false，且翻轉時有發 runningDidChange 通知、沒翻轉時不發
    @MainActor
    func testUsersTransitionAndRunningDidChangeNotification() throws {
        try XCTSkipIf(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, "系統開啟減少動態效果時 PulseClock 不應啟動")

        let clock = PulseClock.shared
        let prevForce = PulseClock.forceAnimateForTest
        let baselineUsers = clock.users
        XCTAssertEqual(baselineUsers, 0, "測試開始前 PulseClock.users 應為 0")

        PulseClock.forceAnimateForTest = true
        var retainedCount = 0
        defer {
            while retainedCount > 0 {
                clock.release()
                retainedCount -= 1
            }
            PulseClock.forceAnimateForTest = prevForce
        }

        var transitions: [Bool] = []
        let obs = NotificationCenter.default.addObserver(
            forName: PulseClock.runningDidChange,
            object: clock,
            queue: nil
        ) { _ in
            transitions.append(clock.isRunning)
        }
        defer { NotificationCenter.default.removeObserver(obs) }

        // 0 → 1：翻轉為 true，發 1 次通知
        clock.retain()
        retainedCount += 1
        XCTAssertEqual(clock.users, 1)
        XCTAssertTrue(clock.isRunning)
        XCTAssertEqual(transitions, [true])

        // 1 → 2：未翻轉，不發通知
        clock.retain()
        retainedCount += 1
        XCTAssertEqual(clock.users, 2)
        XCTAssertTrue(clock.isRunning)
        XCTAssertEqual(transitions, [true])

        // 2 → 1：未翻轉，不發通知
        clock.release()
        retainedCount -= 1
        XCTAssertEqual(clock.users, 1)
        XCTAssertTrue(clock.isRunning)
        XCTAssertEqual(transitions, [true])

        // 1 → 0：翻轉為 false，發第 2 次通知
        clock.release()
        retainedCount -= 1
        XCTAssertEqual(clock.users, 0)
        XCTAssertFalse(clock.isRunning)
        XCTAssertEqual(transitions, [true, false])

        // 0 → 0：未翻轉，不發通知
        clock.release()
        XCTAssertEqual(clock.users, 0)
        XCTAssertFalse(clock.isRunning)
        XCTAssertEqual(transitions, [true, false])
    }

    // ② forceAnimateForTest 開關
    @MainActor
    func testForceAnimateForTestToggle() throws {
        try XCTSkipIf(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, "系統開啟減少動態效果時 PulseClock 不應啟動")

        ensureBackgroundAppState()

        let clock = PulseClock.shared
        let prevForce = PulseClock.forceAnimateForTest
        PulseClock.forceAnimateForTest = false
        clock.retain()
        defer {
            clock.release()
            PulseClock.forceAnimateForTest = prevForce
        }

        XCTAssertFalse(clock.isRunning, "背景狀態且 forceAnimateForTest=false 時不應啟動")

        var transitions: [Bool] = []
        let obs = NotificationCenter.default.addObserver(
            forName: PulseClock.runningDidChange,
            object: clock,
            queue: nil
        ) { _ in
            transitions.append(clock.isRunning)
        }
        defer { NotificationCenter.default.removeObserver(obs) }

        PulseClock.forceAnimateForTest = true
        XCTAssertTrue(clock.isRunning)
        XCTAssertEqual(transitions, [true])

        // 重複設為 true 不應重複發通知
        PulseClock.forceAnimateForTest = true
        XCTAssertTrue(clock.isRunning)
        XCTAssertEqual(transitions, [true])

        PulseClock.forceAnimateForTest = false
        XCTAssertFalse(clock.isRunning)
        XCTAssertEqual(transitions, [true, false])
    }

    // ③ alpha 範圍在 0.35…1、phase 在 0..<1
    @MainActor
    func testAlphaAndPhaseRanges() {
        let clock = PulseClock.shared
        let prevForce = PulseClock.forceAnimateForTest
        PulseClock.forceAnimateForTest = false
        defer { PulseClock.forceAnimateForTest = prevForce }

        // 停止時維持靜態基準值
        if !clock.isRunning {
            XCTAssertEqual(clock.alpha, 1.0, accuracy: 1e-9)
            XCTAssertEqual(clock.phase, 0.0, accuracy: 1e-9)
        }

        // 純函數邊界值驗證
        for sample in [0.0, 0.35, 0.7, 1.3999, 1.4, 2.8, 1234.567, -0.25] {
            let p = PulseClock.currentPhase(at: sample)
            XCTAssertGreaterThanOrEqual(p, 0.0)
            XCTAssertLessThan(p, 1.0)
        }

        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }

        PulseClock.forceAnimateForTest = true
        clock.retain()
        defer { clock.release() }

        XCTAssertTrue(clock.isRunning)
        let firstPhase = clock.phase
        for _ in 0..<5 {
            let p = clock.phase
            let a = clock.alpha
            XCTAssertGreaterThanOrEqual(p, 0.0)
            XCTAssertLessThan(p, 1.0)
            XCTAssertGreaterThanOrEqual(a, 0.35 - 1e-9)
            XCTAssertLessThanOrEqual(a, 1.0 + 1e-9)
            RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        }
        XCTAssertNotEqual(clock.phase, firstPhase, "執行期間 phase 應隨 systemUptime 推進")
    }

    // ④ 結構性斷言：PulseClock 不再有任何 @Published 屬性、不再持有 Timer、也不再遵從 ObservableObject
    func testPulseClockHasNoPublishedPropertiesOrTimer() {
        let clock = PulseClock.shared
        let anyClock: Any = clock
        XCTAssertFalse(anyClock is any ObservableObject, "PulseClock 不得再遵從 ObservableObject，避免觸發 SwiftUI 重繪")

        let mirror = Mirror(reflecting: clock)
        for child in mirror.children {
            let typeName = String(reflecting: type(of: child.value))
            XCTAssertFalse(typeName.contains("Published"), "PulseClock 不得包含 @Published 屬性（發現 \(child.label ?? "?"): \(typeName)）")
            XCTAssertFalse(typeName.contains("Timer"), "PulseClock 不得再持有 15Hz Timer（發現 \(child.label ?? "?"): \(typeName)）")
        }
    }

    // ⑤ PulseHalo／PulseDot 對應的 NSView：掛進離屏 NSWindow 後 isRunning 時圖層上有 CABasicAnimation，停止後為空，且 hitTest 為 nil
    @MainActor
    func testPulseDotAndPulseHaloNSViewCoreAnimationAndHitTest() throws {
        try XCTSkipIf(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, "系統開啟減少動態效果時不掛載動畫")

        ensureBackgroundAppState()

        let clock = PulseClock.shared
        let prevForce = PulseClock.forceAnimateForTest
        let usersBefore = clock.users
        defer { PulseClock.forceAnimateForTest = prevForce }

        let win = NSWindow(
            contentRect: NSRect(x: -20000, y: -20000, width: 100, height: 100),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        win.isReleasedWhenClosed = false
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        win.contentView = container
        defer {
            win.contentView = nil
            win.close()
        }

        // --- PulseDotNSView ---
        PulseClock.forceAnimateForTest = true
        let dotView = PulseDotNSView(color: .systemGreen, size: 8)
        dotView.frame = NSRect(x: 10, y: 10, width: 8, height: 8)
        XCTAssertNil(dotView.hitTest(NSPoint(x: 4, y: 4)), "PulseDotNSView 的 hitTest 必須回 nil")
        XCTAssertTrue(dotView.trackingAreas.isEmpty, "PulseDotNSView 不得新增 tracking area")

        container.addSubview(dotView)
        XCTAssertEqual(clock.users, usersBefore + 1)
        XCTAssertTrue(clock.isRunning)
        XCTAssertFalse((dotView.dotLayer.animationKeys() ?? []).isEmpty, "isRunning 時 PulseDot 圖層應有動畫")
        XCTAssertTrue(dotView.dotLayer.animation(forKey: PulseDotNSView.opacityAnimKey) is CABasicAnimation)

        // 停止後動畫清空且回到實心不透明度 1
        PulseClock.forceAnimateForTest = false
        XCTAssertFalse(clock.isRunning)
        XCTAssertTrue((dotView.dotLayer.animationKeys() ?? []).isEmpty, "停止後 PulseDot 圖層動畫應清空")
        XCTAssertEqual(dotView.dotLayer.opacity, 1.0, accuracy: 0.001)

        dotView.removeFromSuperview()
        XCTAssertEqual(clock.users, usersBefore)

        // --- PulseHaloNSView ---
        PulseClock.forceAnimateForTest = true
        let haloView = PulseHaloNSView(color: .systemGreen, size: 12)
        haloView.frame = NSRect(x: 30, y: 10, width: 12, height: 12)
        XCTAssertNil(haloView.hitTest(NSPoint(x: 6, y: 6)), "PulseHaloNSView 的 hitTest 必須回 nil")
        XCTAssertTrue(haloView.trackingAreas.isEmpty, "PulseHaloNSView 不得新增 tracking area")

        container.addSubview(haloView)
        XCTAssertEqual(clock.users, usersBefore + 1)
        XCTAssertTrue(clock.isRunning)
        XCTAssertFalse((haloView.glowLayer.animationKeys() ?? []).isEmpty)
        XCTAssertFalse((haloView.ringLayer.animationKeys() ?? []).isEmpty)
        XCTAssertFalse((haloView.coreLayer.animationKeys() ?? []).isEmpty)
        XCTAssertTrue(haloView.glowLayer.animation(forKey: PulseHaloNSView.glowScaleAnimKey) is CABasicAnimation)
        XCTAssertTrue(haloView.glowLayer.animation(forKey: PulseHaloNSView.glowOpacityAnimKey) is CABasicAnimation)
        XCTAssertTrue(haloView.ringLayer.animation(forKey: PulseHaloNSView.ringScaleAnimKey) is CABasicAnimation)
        XCTAssertTrue(haloView.ringLayer.animation(forKey: PulseHaloNSView.ringOpacityAnimKey) is CABasicAnimation)
        XCTAssertTrue(haloView.ringLayer.animation(forKey: PulseHaloNSView.ringWidthAnimKey) is CABasicAnimation, "外圈線寬要隨 scale 補償")
        XCTAssertTrue(haloView.coreLayer.animation(forKey: PulseHaloNSView.coreOpacityAnimKey) is CABasicAnimation)

        // 停止後動畫清空且回到靜態外觀
        PulseClock.forceAnimateForTest = false
        XCTAssertFalse(clock.isRunning)
        XCTAssertTrue((haloView.glowLayer.animationKeys() ?? []).isEmpty)
        XCTAssertTrue((haloView.ringLayer.animationKeys() ?? []).isEmpty)
        XCTAssertTrue((haloView.coreLayer.animationKeys() ?? []).isEmpty)
        XCTAssertEqual(haloView.glowLayer.opacity, 0.22, accuracy: 0.001)
        XCTAssertEqual(haloView.ringLayer.opacity, 0.32, accuracy: 0.001)
        XCTAssertEqual(haloView.coreLayer.opacity, 1.0, accuracy: 0.001)
        // 靜態外觀的尺寸也要與舊版一致（審查指出原測試只驗 opacity）：底暈 0.78、外圈 0.84、核心 0.42×size，外圈實際線寬維持 max(1.2, size×0.12)
        XCTAssertEqual(haloView.glowLayer.transform.m11, 0.78, accuracy: 0.001)
        XCTAssertEqual(haloView.ringLayer.transform.m11, 0.84, accuracy: 0.001)
        let size = haloView.dotSize
        XCTAssertEqual(haloView.coreLayer.bounds.width, size * 0.42, accuracy: 0.01)
        XCTAssertEqual(haloView.ringLayer.lineWidth * haloView.ringLayer.transform.m11, max(1.2, size * 0.12), accuracy: 0.001, "layer 縮放會連 stroke 一起縮，lineWidth 要補償")

        haloView.removeFromSuperview()
        XCTAssertEqual(clock.users, usersBefore)
    }
}
