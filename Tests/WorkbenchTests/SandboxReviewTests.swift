import Foundation
import XCTest
@testable import Workbench

/// 沙盒聊天室的內容不能在沙盒外交給模型：每日檢討（本機 E4B）與衝刺檢查（本機模型或 agy）。
final class SandboxReviewTests: XCTestCase {
    private var logs: [String] = []
    private var sent: [String] = []
    private var oldPref = true

    override func setUp() {
        super.setUp()
        logs = []; sent = []
        oldPref = Prefs.shared.e4bDailyReviewEnabled
        Prefs.shared.e4bDailyReviewEnabled = true
        EventLog.testSink = { [weak self] category, message in DispatchQueue.main.async { self?.logs.append("\(category)|\(message)") } }
        E4BReview.testSend = { [weak self] in self?.sent.append($0) }
        Store.closed = []
    }

    override func tearDown() {
        E4BReview.testSend = nil
        EventLog.testSink = nil
        Prefs.shared.e4bDailyReviewEnabled = oldPref
        Store.closed = []
        super.tearDown()
    }

    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sandbox-review-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func drainMain() {
        let done = expectation(description: "main")
        DispatchQueue.main.async { done.fulfill() }
        wait(for: [done], timeout: 5)
    }

    // MARK: 每日檢討

    func testDailyReviewSkipsSandboxChatAndSaysSo() throws {
        let file = try tempDir().appendingPathComponent("交接.md")
        try Data("沙盒裡的機密內容".utf8).write(to: file)
        E4BReview.review(handoffFile: file, conversationTitle: "機密討論", sandbox: true)
        drainMain()
        XCTAssertEqual(sent, [], "沙盒聊天室的交接文字不能交給沙盒外的模型")
        XCTAssertEqual(logs, ["E4B 檢討|「機密討論」：沙盒聊天室不做檢討"])
        XCTAssertEqual(try Data(contentsOf: file), Data("沙盒裡的機密內容".utf8), "交接檔不動")
    }

    func testDailyReviewStillReviewsNormalChat() throws {
        let file = try tempDir().appendingPathComponent("交接.md")
        try Data("一般內容".utf8).write(to: file)
        E4BReview.review(handoffFile: file, conversationTitle: "一般討論", sandbox: false)
        drainMain()
        XCTAssertEqual(sent.count, 1)
        XCTAssertTrue(sent.first?.contains("一般內容") == true)
        XCTAssertFalse(logs.contains { $0.contains("不做檢討") })
    }

    // MARK: 衝刺檢查

    private func running(_ id: String?) -> SprintState {
        var st = SprintState()
        st.phase = "running"; st.convID = id
        return st
    }

    func testSprintCheckNeverSendsSandboxChatToModel() {
        var st = running("chat"), sandboxed = true, calls: [String] = [], events: [String] = []
        let judge = SprintJudge(read: { st }, update: { $0(&st) }, sandboxed: { sandboxed },
                                call: { last, _, done in calls.append(last); done(nil, "") }, log: { events.append($0) })
        for round in 0..<3 { judge.judge(roundID: "r\(round)", last: "沙盒裡的機密內容", tools: []) { _ in XCTFail("沒有檢查就沒有結果") } }
        XCTAssertEqual(calls, [], "沙盒聊天室的回覆不能交給模型")
        XCTAssertEqual(events, ["沙盒聊天室不做模型檢查；衝刺照常進行"], "只說一次")
        XCTAssertNil(st.checkFailures, "沒有叫模型，不算失敗")
        sandboxed = false
        judge.judge(roundID: "r9", last: "一般內容", tools: []) { _ in }
        XCTAssertEqual(calls, ["一般內容"], "一般聊天室照常檢查")
    }

    func testSandboxSprintStillGetsIdleNudge() {
        let st = running("chat")
        XCTAssertTrue(SprintCheck.mayNudge(st, counts: .init(), sandboxed: true, now: Date()), "不等不會有的檢查結果")
        XCTAssertFalse(SprintCheck.mayNudge(st, counts: .init(background: 1), sandboxed: true, now: Date()), "背景還有工作就不提醒")
        XCTAssertFalse(SprintCheck.mayNudge(st, counts: .init(), sandboxed: false, now: Date()), "一般聊天室照舊等檢查結果")
    }

    func testSprintReadsSandboxFlagFromStore() throws {
        let dir = try tempDir()
        let store = Store(directory: dir)
        let project = store.addProject(path: dir.appendingPathComponent("專案").path)
        let chat = store.createConversation(in: project.id)
        XCTAssertFalse(SprintCheck.isSandboxed(running(chat.id.uuidString), in: store))
        store.setSandbox(chat.id, true)
        XCTAssertTrue(SprintCheck.isSandboxed(running(chat.id.uuidString), in: store))
        XCTAssertTrue(SprintCheck.isSandboxed(running(UUID().uuidString), in: store), "找不到聊天室就當成沙盒，不送")
        XCTAssertTrue(SprintCheck.isSandboxed(running(nil), in: store))
    }
}
