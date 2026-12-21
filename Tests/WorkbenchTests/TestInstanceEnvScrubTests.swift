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
}
