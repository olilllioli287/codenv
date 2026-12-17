import AppKit
import Foundation
import XCTest
@testable import Workbench

final class ShowThinkingPrefsTests: XCTestCase {
    private final class JSCapture {
        var scripts: [String] = []
    }

    override func setUp() {
        super.setUp()
        EventLog.testSink = { _, _ in }
    }

    override func tearDown() {
        EventLog.testSink = nil
        super.tearDown()
    }

    private func makeTempDir(prefix: String) throws -> URL {
        let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        let dir = base.appendingPathComponent("\(prefix)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeTestTheme() -> Theme {
        Theme(
            font: NSFont.monospacedSystemFont(ofSize: 14, weight: .regular),
            boldFont: NSFont.monospacedSystemFont(ofSize: 14, weight: .bold),
            lineSpacing: 1,
            light: Theme.defaultLight,
            dark: Theme.defaultDark
        )
    }

    private func themePayloads(from scripts: [String]) throws -> [[String: Any]] {
        let prefix = "wb.setTheme("
        var result: [[String: Any]] = []
        for script in scripts where script.hasPrefix(prefix) && script.hasSuffix(")") {
            let json = String(script.dropFirst(prefix.count).dropLast())
            let parsed = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
            result.append(parsed)
        }
        return result
    }

    // MARK: - Prefs 預設值與持久化

    func testPrefsDefaultAndPersistence() {
        let suite = temporaryTestSuiteName("show-thinking")
        guard let defaults = UserDefaults(suiteName: suite) else {
            XCTFail("無法建立暫存 UserDefaults suite")
            return
        }
        defer { removeTestSuiteFile(suite) }

        // 全新無存值：預設關閉（false）
        XCTAssertNil(defaults.object(forKey: Prefs.showThinkingKey))
        XCTAssertFalse(Prefs.initialShowThinking(defaults: defaults))

        // 開啟並重新開啟同一個 UserDefaults suite（模擬重開 App）
        defaults.set(true, forKey: Prefs.showThinkingKey)
        defaults.synchronize()
        guard let reopenedOn = UserDefaults(suiteName: suite) else {
            XCTFail("無法重新開啟暫存 UserDefaults suite")
            return
        }
        XCTAssertTrue(Prefs.initialShowThinking(defaults: reopenedOn))

        // 切回關閉並重新開啟
        reopenedOn.set(false, forKey: Prefs.showThinkingKey)
        reopenedOn.synchronize()
        guard let reopenedOff = UserDefaults(suiteName: suite) else {
            XCTFail("無法重新開啟暫存 UserDefaults suite")
            return
        }
        XCTAssertFalse(Prefs.initialShowThinking(defaults: reopenedOff))

        // 命令列覆蓋字串型別也能正確解析；不合法字串退回預設關閉
        for truthy in ["YES", "true", "1"] {
            reopenedOff.set(truthy, forKey: Prefs.showThinkingKey)
            XCTAssertTrue(Prefs.initialShowThinking(defaults: reopenedOff), "應將 \(truthy) 解析為 true")
        }
        for falsy in ["NO", "false", "0", "invalid"] {
            reopenedOff.set(falsy, forKey: Prefs.showThinkingKey)
            XCTAssertFalse(Prefs.initialShowThinking(defaults: reopenedOff), "應將 \(falsy) 解析為 false")
        }
    }

    // MARK: - 設定切換即時推給已開著的聊天頁並寫入 UserDefaults

    @MainActor
    func testChatPanePushesShowThinkingImmediatelyOnPrefsChange() throws {
        let dir = try makeTempDir(prefix: "show-thinking-pane")
        defer { try? FileManager.default.removeItem(at: dir) }

        let savedValue = Prefs.shared.showThinking
        let savedRaw = appDefaults.object(forKey: Prefs.showThinkingKey)
        defer {
            Prefs.shared.showThinking = savedValue
            if let savedRaw {
                appDefaults.set(savedRaw, forKey: Prefs.showThinkingKey)
            } else {
                appDefaults.removeObject(forKey: Prefs.showThinkingKey)
            }
        }

        _ = NSApplication.shared
        Prefs.shared.showThinking = false

        let session = ChatSession(claudeSession: UUID(), directory: dir.path)
        let pane = ChatPane(session: session, theme: makeTestTheme())
        let capture = JSCapture()
        pane.loadWebPageForTest = { _, _, _ in }
        pane.reloadWebViewForTest = { _ in }
        pane.jsEvaluatorForTest = { code in capture.scripts.append(code) }
        pane.bangLoadHandler = { _ in [] }
        pane.bangSaveHandler = { _, _ in }
        pane.persistOwnActivityHandler = { _, _ in }

        pane.ensureWeb()
        pane.handleWebReady(docId: "doc-show-thinking-1")
        XCTAssertTrue(pane.webReadyForTest)

        let initialThemes = try themePayloads(from: capture.scripts)
        let initialFlag = try XCTUnwrap(initialThemes.last?["showThinking"] as? Bool)
        XCTAssertFalse(initialFlag, "初始載入聊天頁時應推送目前的 showThinking=false")

        // 模擬設定頁切開：已開著的聊天頁應即時收到 showThinking=true，且持久化到 appDefaults
        capture.scripts.removeAll()
        Prefs.shared.showThinking = true
        XCTAssertEqual(appDefaults.object(forKey: Prefs.showThinkingKey) as? Bool, true)

        let expOn = expectation(description: "等待 prefsSink 推送 showThinking=true")
        DispatchQueue.main.async {
            DispatchQueue.main.async { expOn.fulfill() }
        }
        wait(for: [expOn], timeout: 2)

        let onThemes = try themePayloads(from: capture.scripts)
        XCTAssertEqual(onThemes.last?["showThinking"] as? Bool, true, "切開後已開著的聊天頁應即時收到 showThinking=true")

        // 模擬設定頁關回：已開著的聊天頁應即時收到 showThinking=false，且持久化到 appDefaults
        capture.scripts.removeAll()
        Prefs.shared.showThinking = false
        XCTAssertEqual(appDefaults.object(forKey: Prefs.showThinkingKey) as? Bool, false)

        let expOff = expectation(description: "等待 prefsSink 推送 showThinking=false")
        DispatchQueue.main.async {
            DispatchQueue.main.async { expOff.fulfill() }
        }
        wait(for: [expOff], timeout: 2)

        let offThemes = try themePayloads(from: capture.scripts)
        XCTAssertEqual(offThemes.last?["showThinking"] as? Bool, false, "關回後已開著的聊天頁應即時收到 showThinking=false")
    }

    // MARK: - i18n en.json 涵蓋新增字串

    func testI18nEnJsonContainsThinkingVisibilityKeys() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let url = root.appendingPathComponent("Resources/i18n/en.json")
        let data = try Data(contentsOf: url)
        let table = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: String])

        let requiredKeys = [
            "思考中的說明",
            "顯示思考中的說明",
            "關閉時隱藏聊天室裡的灰色思考區塊，只保留正式回覆與工具步驟；已開著的聊天室會立即更新，不會刪除對話紀錄。",
        ]
        for key in requiredKeys {
            let value = table[key]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            XCTAssertFalse(value.isEmpty, "Resources/i18n/en.json 缺少翻譯：\(key)")
        }
    }
}
