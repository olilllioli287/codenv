import XCTest
@testable import Workbench

/// 隔離實例清繼承環境變數：只放行純假資料掛鉤，其餘 CODENV_* 照清。
final class TestInstanceEnvScrubTests: XCTestCase {
    func testFakeDataHooksAreKept() {
        for key in ["CODENV_EXTRA_KEY_FAKE", "CODENV_USAGE_FAKE", "CODENV_USAGE_FAKE_DELAY", "CODENV_USAGE_FAKE_CODEX_HIGH"] {
            XCTAssertFalse(ClaudeEnvironment.shouldScrubInheritedEnvironmentKey(key), key)
        }
    }

    func testRealStateAndCredentialsStillScrubbed() {
        for key in ["CODENV_SOCKET", "CODENV_SCOPED_TOKEN", "CODENV_COLLAB_FILE", "CODENV_UNATTENDED_FILE", "CODENV_STATE_DIR",
                    "CODENV_CLAUDE_HOME", "CODENV_CONVERSATION", "CODENV_TEST_AGY_BIN", "CODENV_CODEX_RESET_AUTO", "CODENV_USAGE_REFRESH_AT",
                    "CODENV_POOL_USAGE_FILE", "CODENV_USAGE_FAKE_FUTURE_PATH"] {
            XCTAssertTrue(ClaudeEnvironment.shouldScrubInheritedEnvironmentKey(key), key)
        }
    }

    func testNonCodenvKeysAreNeverTouched() {
        for key in ["PATH", "HOME", "TMPDIR", "CLAUDE_CONFIG_DIR"] {
            XCTAssertFalse(ClaudeEnvironment.shouldScrubInheritedEnvironmentKey(key), key)
        }
    }

    /// 直接繼承行程環境的子程序，實際跑 codenv-todo／codenv-browser 的路徑判定：都要落在測試資料夾。
    func testInheritedEnvironmentKeepsToolsInsideStateDir() throws {
        let state = "/private/tmp/codenv-test/env-probe"
        let env = ClaudeTestRoots.isolationVariables(state: state, home: state + "/.claude")
        let scripts = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("scripts")
        // 只執行腳本裡決定路徑的那一行，不碰任何檔案。
        for (tool, prefix, expected) in [("codenv-todo", "FILE = ", state + "/collab.json"),
                                         ("codenv-browser", "DIR = ", state + "/browser")] {
            let source = try String(contentsOf: scripts.appendingPathComponent(tool), encoding: .utf8)
            let line = try XCTUnwrap(source.split(separator: "\n").first { $0.hasPrefix(prefix) })
            let p = Process(), out = Pipe()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            p.arguments = ["-c", "import os\n\(line)\nprint(\(prefix.prefix { $0 != " " }))"]
            p.environment = env.merging(["PATH": "/usr/bin:/bin", "HOME": "/fake-formal-home", "PYTHONIOENCODING": "utf-8"]) { a, _ in a }
            p.standardOutput = out
            try p.run()
            let got = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            p.waitUntilExit()
            XCTAssertEqual(got.trimmingCharacters(in: .whitespacesAndNewlines), expected, tool)
        }
    }
}
