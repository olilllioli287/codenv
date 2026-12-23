import AppKit
import SwiftUI
import XCTest
@testable import Workbench

/// 右欄「正在跑」用真的 ActivityBlock 量高度：每個子代理最多兩行、窄欄不會換行撐高。
/// 給人看的圖用 audit/2026-12-22/burn/右欄-正在跑/離屏算圖.py 拍。
final class RunningPanelRenderTests: XCTestCase {
    @MainActor func testRowsStayWithinTwoLinesAtAnyWidth() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("running-panel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = Store(directory: dir), activity = SessionActivity(), progress = RunningActivityProgressModel()
        let chat = store.createConversation(in: store.addProject(path: dir.path).id).id
        store.show(chat)
        activity.setModel(chat, "Opus 5.6")
        func height(_ count: Int, _ width: CGFloat) throws -> CGFloat {
            let tasks = (0..<count).map { ["task_id": "a\($0)", "task_type": "local_agent", "description": "很長的子代理名稱會不會換行把整列撐高 第 \($0) 個"] }
            activity.observe(["type": "system", "subtype": "background_tasks_changed", "tasks": tasks], conversation: chat, directory: nil)
            let entries = try (0..<count).map { i in
                let log = dir.appendingPathComponent("agent-a\(i).jsonl")
                let line: [String: Any] = ["type": "assistant", "message": ["content": [["type": "tool_use", "id": "t\(i)", "name": "Bash", "input": ["command": "cd /Users/you/x && swift test --filter " + String(repeating: "很長", count: 40)]]]]]
                try (JSONSerialization.data(withJSONObject: line) + Data([0x0a])).write(to: log)
                return RunningActivityEntry(id: "\(chat)-a\(i)", conversationID: chat, chat: "", kind: "agent", label: "", progressSource: .outputs([log], allowedRoots: [dir]))
            }
            progress.refresh(entries)
            let end = Date().addingTimeInterval(5)
            while progress.snapshots.count != count, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
            XCTAssertEqual(progress.snapshots.count, count)
            let host = NSHostingView(rootView: ActivityBlock(store: store, activity: activity, progress: progress, partition: .empty, showsLongTasks: true).frame(width: width).environment(\.uiScale, 1))
            return host.fittingSize.height
        }
        let one = try height(1, 280), fourteen = try height(14, 280)
        XCTAssertEqual(try height(14, 440), fourteen, accuracy: 0.5, "寬窄高度要一樣")
        let row = (fourteen - one) / 13
        XCTAssertGreaterThan(row, 20, "名稱和「正在做什麼」兩行都要在")
        XCTAssertLessThan(row, 30, "每個子代理最多兩行")
    }
}
