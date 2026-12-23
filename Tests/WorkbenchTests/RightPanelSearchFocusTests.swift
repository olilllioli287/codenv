import AppKit
import XCTest
@testable import Workbench

/// 右欄搜尋框有焦點時，背景重繪（Store 變動 → WindowHost.render）不能把焦點搶回聊天輸入框。
/// 視窗建在畫面外、從不顯示，不搶使用者的焦點。
final class RightPanelSearchFocusTests: XCTestCase {
    @MainActor
    func testRenderKeepsFocusInRightPanelSearchField() throws {
        _ = NSApplication.shared
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("codenv-rpfocus-\(UUID().uuidString)", isDirectory: true)
        let stateDir = base.appendingPathComponent("state", isDirectory: true)
        let projectDir = base.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)
        let savedMode = Prefs.shared.sidebarMode
        let savedSlot = PetSlot.enabled
        let savedTab = RightPanelModel.shared.tab
        Prefs.shared.sidebarMode = "commander"
        PetSlot.enabled = true
        RightPanelModel.shared.tab = .files
        defer {
            RightPanelModel.shared.tab = savedTab
            PetSlot.enabled = savedSlot
            Prefs.shared.sidebarMode = savedMode
            try? FileManager.default.removeItem(at: base)
        }

        let store = Store(directory: stateDir)
        let project = store.addProject(path: projectDir.path)
        let conv = store.createConversation(in: project.id)
        let layout = WindowLayout(name: "1", root: .leaf(conv.id), focused: conv.id)
        let session = SessionLayout(name: "main", windows: [layout], current: layout.id)
        store.sessions = [session]
        store.currentSession = session.id
        store.selected = conv.id

        let theme = Theme(font: NSFont.monospacedSystemFont(ofSize: 14, weight: .regular),
                          boldFont: NSFont.monospacedSystemFont(ofSize: 14, weight: .bold),
                          lineSpacing: 1, light: Theme.defaultLight, dark: Theme.defaultDark)
        let workspace = Workspace(store: store, theme: theme)
        defer { workspace.close(conv.id) }
        let host = WindowHost(store: store, workspace: workspace)
        let window = NSWindow(contentRect: NSRect(x: -6000, y: -6000, width: 1200, height: 800),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = host
        window.setContentSize(NSSize(width: 1200, height: 800))
        defer { window.contentViewController = nil }
        host.render()

        func fields(_ v: NSView) -> [NSTextField] {
            ((v as? NSTextField).map { $0.isEditable ? [$0] : [] } ?? []) + v.subviews.flatMap(fields)
        }
        var search: NSTextField?
        let deadline = Date().addingTimeInterval(5)
        while search == nil, Date() < deadline {
            window.contentView?.layoutSubtreeIfNeeded()
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
            search = fields(host.view).first { $0.placeholderString == L("搜尋檔名") || $0.placeholderAttributedString?.string == L("搜尋檔名") }
        }
        let field = try XCTUnwrap(search, "測試前提：右欄檔案分頁的搜尋框應已建出（找到的欄位：\(fields(host.view).map { $0.placeholderString ?? "-" })）")

        XCTAssertTrue(window.makeFirstResponder(field))
        let before = try XCTUnwrap(window.firstResponder as? NSView)
        XCTAssertTrue(before === field || before.isDescendant(of: field), "測試前提：焦點應在搜尋框（\(type(of: before))）")

        host.render()   // 背景更新觸發的重繪（沒有換 Window、沒有換格）

        let after = window.firstResponder as? NSView
        XCTAssertTrue(after === before, "重繪後焦點被搶走：\(after.map { String(describing: type(of: $0)) } ?? "nil")")
    }
}
