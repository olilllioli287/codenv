import AppKit
import SwiftUI
import XCTest
@testable import Workbench

/// 側欄標題列（codenv ＋「人在」＋「收工」膠囊）在窄側欄下不直排、不被裁成「…」。
/// 離屏渲染；設定 SIDEBAR_BAR_SHOTS=<資料夾> 時順便把 PNG 存到該資料夾當畫面證據。
@MainActor
final class SidebarTitleBarTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sidebar-title-bar-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    /// 隔離的「人在」控制器：狀態檔在暫存資料夾、睡眠守衛用假的，不碰正式資料
    private func makePresent(_ label: String) -> UnattendedModeController {
        UnattendedModeController(stateFile: tempDir.appendingPathComponent("unattended-\(label).json"),
                                 isTestIsolated: true, backend: MockIdleSleepBackend())
    }

    private func render(width: CGFloat, scale: CGFloat, controller: ShutdownCapsuleController,
                        unattended: UnattendedModeController, name: String) -> NSSize {
        _ = NSApplication.shared
        let root = SidebarTitleBar(title: "codenv", showsPills: true, unattended: unattended)
                .padding(.horizontal, 16)
                .frame(width: width)
                .background(Color(white: 0.13))
                .environment(\.colorScheme, .dark)
                .environmentObject(controller)
                .environment(\.uiScale, scale)
        let controllerHost = NSHostingController(rootView: root)
        let host = NSHostingView(rootView: root)
        let window = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: width, height: 120),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil }
        host.frame = NSRect(x: 0, y: 0, width: width, height: 120)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        // 在指定寬度下問 SwiftUI 需要多高（被壓成直排時會變高）
        let size = controllerHost.sizeThatFits(in: NSSize(width: width, height: 1000))
        if let dir = ProcessInfo.processInfo.environment["SIDEBAR_BAR_SHOTS"],
           let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
            host.cacheDisplay(in: host.bounds, to: rep)
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try? rep.representation(using: .png, properties: [:])?
                .write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).png"))
        }
        return size
    }

    /// 單行高度＝標題高（20pt×scale 的字約 1.15×）；被擠成直排的膠囊會讓整列高於單行、又遠不到兩行
    private func isCleanLayout(_ height: CGFloat, scale: CGFloat) -> Bool {
        let oneRow = 23 * scale + 2
        let twoRowsMin = 23 * scale + 6 + 14 * scale   // 標題一行＋間距＋膠囊一行
        return height <= oneRow || height >= twoRowsMin
    }

    func testTitleBarStaysSingleLineAtNarrowSidebarWidths() {
        let controller = ShutdownCapsuleController(directory: tempDir)
        let present = makePresent("idle")
        XCTAssertEqual(present.mode, .present)
        // 側欄 250（最窄）／260／320，扣掉左側圖示列 52 與分隔線 1；uiScale 取 1.0、預設 1.15、1.35
        for scale in [CGFloat(1.0), 1.15, 1.35] {
            for sidebar in [CGFloat(250), 260, 320] {
                let size = render(width: sidebar - 53, scale: scale, controller: controller, unattended: present,
                                  name: "idle-w\(Int(sidebar))-s\(Int(scale * 100))")
                XCTAssertTrue(isCleanLayout(size.height, scale: scale), "idle 側欄 \(sidebar) scale \(scale) 列高 \(size.height)：膠囊被擠成直排")
                // 預設字級與較小字級（≤1.15）在 250 以上一定單行
                if scale <= 1.15 {
                    XCTAssertLessThanOrEqual(size.height, 23 * scale + 2, "idle 側欄 \(sidebar) scale \(scale) 沒有單行：\(size.height)")
                }
            }
        }
    }

    func testTitleBarStaysCleanWhileCountingDown() {
        let room = ShutdownRoom(id: UUID(), engine: "claude", state: .working)
        let controller = ShutdownCapsuleController(directory: tempDir, rooms: { [room] }, deliver: { _, _ in .queued })
        controller.start(minutes: 15)
        guard case .counting = controller.phase else { return XCTFail("沒進入倒數：\(controller.phase)") }
        let present = makePresent("counting")
        for scale in [CGFloat(1.0), 1.15, 1.35] {
            for sidebar in [CGFloat(250), 260] {
                let size = render(width: sidebar - 53, scale: scale, controller: controller, unattended: present,
                                  name: "counting-w\(Int(sidebar))-s\(Int(scale * 100))")
                XCTAssertTrue(isCleanLayout(size.height, scale: scale), "倒數中側欄 \(sidebar) scale \(scale) 列高 \(size.height)：膠囊被擠成直排")
            }
        }
        controller.cancel()
    }

    /// 「無人看管」更長（還有經過時間），配倒數也不能破版（全部用隔離的狀態檔，不碰正式資料）
    func testTitleBarStaysCleanInUnattendedMode() {
        let unattended = makePresent("unattended")
        unattended.toggleFromUI()
        XCTAssertEqual(unattended.mode, .unattended)
        let idle = ShutdownCapsuleController(directory: tempDir)
        let room = ShutdownRoom(id: UUID(), engine: "claude", state: .working)
        let counting = ShutdownCapsuleController(directory: tempDir, rooms: { [room] }, deliver: { _, _ in .queued })
        counting.start(minutes: 15)
        guard case .counting = counting.phase else { return XCTFail("沒進入倒數：\(counting.phase)") }
        for scale in [CGFloat(1.0), 1.15, 1.35] {
            for sidebar in [CGFloat(250), 260, 320] {
                for (label, ctrl) in [("idle", idle), ("counting", counting)] {
                    let size = render(width: sidebar - 53, scale: scale, controller: ctrl, unattended: unattended,
                                      name: "unattended-\(label)-w\(Int(sidebar))-s\(Int(scale * 100))")
                    XCTAssertTrue(isCleanLayout(size.height, scale: scale),
                                  "無人看管＋\(label) 側欄 \(sidebar) scale \(scale) 列高 \(size.height)：膠囊被擠成直排")
                }
            }
        }
        counting.cancel()
    }
}
