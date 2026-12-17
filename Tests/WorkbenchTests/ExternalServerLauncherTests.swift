import Darwin
import XCTest
@testable import Workbench

final class ExternalServerLauncherTests: XCTestCase {
    private var tempDirs: [URL] = []
    private var testSuites: [String] = []

    override func tearDown() {
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        for suite in testSuites {
            removeTestSuiteFile(suite)
        }
        testSuites.removeAll()
        super.tearDown()
    }

    private func makeTempDir(_ prefix: String = "ext-launcher-test") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    // MARK: - LocalBridge 整合：離線→啟動成功→才送出

    func testLocalBridgeWaitsForExternalLaunchBeforeSendingRequest() throws {
        let dir = try makeTempDir("bridge-launch-ok")
        let bridge = LocalBridge(session: UUID(), directory: dir.path, model: "ext:qwen4-35b-a3b-custom-qwen4-zhtw")
        defer { try? FileManager.default.removeItem(at: bridge.transcriptURL) }

        bridge.externalBaseURLProvider = { URL(string: "http://127.0.0.1:8080/v1") }

        var pendingDone: ((String?) -> Void)?
        var sseCalled = false
        bridge.ensureExternalServer = { onStarting, done in
            onStarting()
            pendingDone = done
            return UUID()
        }
        bridge.sseFactory = { _, _, onEvent, onDone in
            sseCalled = true
            onEvent(["choices": [["delta": ["content": "啟動後回覆"], "finish_reason": "stop"]]])
            onDone(nil)
            return nil
        }

        var emitted: [[String: Any]] = []
        bridge.emit = { emitted.append($0) }

        bridge.outgoing([
            "type": "user",
            "uuid": UUID().uuidString.lowercased(),
            "message": ["role": "user", "content": "你好"]
        ])

        XCTAssertFalse(sseCalled, "外部伺服器尚未啟動完成前不應送出 SSE 請求")
        XCTAssertTrue(
            emitted.contains {
                $0["type"] as? String == "system"
                    && $0["subtype"] as? String == "status"
                    && $0["status"] as? String == "external_starting"
                    && ($0["message"] as? String)?.contains("Qwen 啟動中") == true
            },
            "等待啟動期間應發出「Qwen 啟動中…」狀態事件"
        )

        // 啟動完成 → 才送出 SSE
        pendingDone?(nil)
        XCTAssertTrue(sseCalled, "外部伺服器啟動成功後應立刻送出原訊息")
    }

    // MARK: - LocalBridge 整合：啟動失敗→fail 顯示錯誤、紀錄只有一則使用者訊息

    func testLocalBridgeShowsErrorOnExternalLaunchFailureWithoutDuplicatingUserRecord() throws {
        let dir = try makeTempDir("bridge-launch-fail")
        let bridge = LocalBridge(session: UUID(), directory: dir.path, model: "ext:qwen4-35b-a3b-custom-qwen4-zhtw")
        defer { try? FileManager.default.removeItem(at: bridge.transcriptURL) }

        bridge.externalBaseURLProvider = { URL(string: "http://127.0.0.1:8080/v1") }

        var sseCalled = false
        bridge.ensureExternalServer = { onStarting, done in
            onStarting()
            done("啟動逾時（超過 180 秒）")
            return UUID()
        }
        bridge.sseFactory = { _, _, _, _ in
            sseCalled = true
            return nil
        }

        var emitted: [[String: Any]] = []
        bridge.emit = { emitted.append($0) }

        bridge.outgoing([
            "type": "user",
            "uuid": UUID().uuidString.lowercased(),
            "message": ["role": "user", "content": "這則不要遺失也不要重複"]
        ])

        XCTAssertFalse(sseCalled, "啟動失敗後不得送出 SSE 請求")
        let errorResult = emitted.first { $0["type"] as? String == "result" && $0["is_error"] as? Bool == true }
        let errorText = try XCTUnwrap(errorResult?["result"] as? String)
        XCTAssertTrue(errorText.contains("Qwen 啟動失敗：啟動逾時（超過 180 秒）"), "錯誤訊息不符：\(errorText)")
        XCTAssertTrue(errorText.contains("訊息已在紀錄裡，請稍後再送一次"), "錯誤訊息應提醒訊息已在紀錄裡：\(errorText)")

        let rawTranscript = try String(contentsOf: bridge.transcriptURL, encoding: .utf8)
        let userLines = rawTranscript.split(separator: "\n").filter { $0.contains("\"type\":\"user\"") }
        XCTAssertEqual(userLines.count, 1, "紀錄檔應剛好只有一則使用者訊息，不可重複寫入")
    }

    // MARK: - LocalBridge 整合：等待啟動中按停止 → 取消 waiter、不送出

    func testLocalBridgeInterruptCancelsExternalWaiterAndSkipsSend() throws {
        let dir = try makeTempDir("bridge-launch-cancel")
        let bridge = LocalBridge(session: UUID(), directory: dir.path, model: "ext:qwen4-35b-a3b-custom-qwen4-zhtw")
        defer { try? FileManager.default.removeItem(at: bridge.transcriptURL) }

        bridge.externalBaseURLProvider = { URL(string: "http://127.0.0.1:8080/v1") }

        let expectedToken = UUID()
        var cancelledToken: ExternalServerLauncher.WaiterToken?
        var pendingDone: ((String?) -> Void)?
        var sseCalled = false

        bridge.ensureExternalServer = { onStarting, done in
            onStarting()
            pendingDone = done
            return expectedToken
        }
        bridge.cancelExternalServerWaiter = { token in
            cancelledToken = token
        }
        bridge.sseFactory = { _, _, _, _ in
            sseCalled = true
            return nil
        }

        bridge.outgoing([
            "type": "user",
            "uuid": UUID().uuidString.lowercased(),
            "message": ["role": "user", "content": "等一半按停止"]
        ])

        bridge.interrupt()
        XCTAssertEqual(cancelledToken, expectedToken, "按停止時應取消該聊天室的 external waiter")

        // 即使背景啟動隨後完成並晚到回呼，也不應送出 SSE
        pendingDone?(nil)
        XCTAssertFalse(sseCalled)
    }

    // MARK: - Prefs 逾時範圍夾住（30…900，預設 180）

    func testExternalServerStartTimeoutClamping() {
        XCTAssertEqual(Prefs.defaultExternalServerStartTimeoutSeconds, 180)
        XCTAssertEqual(Prefs.clampExternalServerStartTimeout(10), 30)
        XCTAssertEqual(Prefs.clampExternalServerStartTimeout(30), 30)
        XCTAssertEqual(Prefs.clampExternalServerStartTimeout(180), 180)
        XCTAssertEqual(Prefs.clampExternalServerStartTimeout(900), 900)
        XCTAssertEqual(Prefs.clampExternalServerStartTimeout(9999), 900)
    }
}
