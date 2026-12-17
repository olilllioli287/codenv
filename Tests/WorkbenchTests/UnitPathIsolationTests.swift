import XCTest
@testable import Workbench

final class UnitPathIsolationTests: XCTestCase {
    @MainActor
    func testDefaultDestinationsStayInTemporaryRoot() throws {
        let root = try XCTUnwrap(ClaudeTestRoots.unitRoot)
        let tmp = try XCTUnwrap(ClaudeEnvironment.physical(FileManager.default.temporaryDirectory.path))
        XCTAssertEqual(ClaudeEnvironment.physical(root.path), root.path)
        XCTAssertTrue(root.path.hasPrefix(tmp + "/workbench-tests-"))
        XCTAssertEqual(NonoSandbox.securityPath, "/usr/bin/false")
        XCTAssertNil(NonoSandbox.fetchToken())
        XCTAssertEqual(ClaudeTestRoots.state, root)
        XCTAssertEqual(Edition.home, root)
        XCTAssertEqual(Edition.supportDir, root)
        XCTAssertEqual(ClaudeSessions.home.path, root.appendingPathComponent(".claude").path)
        XCTAssertEqual(ClaudeEnvironment.parent, root.appendingPathComponent("claude-accounts").path)
        XCTAssertEqual(CollabBoardModel.todoFile, root.appendingPathComponent("collab.json"))
        XCTAssertEqual(UnattendedPathGuard.resolvedUnattendedFile(), root.appendingPathComponent("unattended.json"))
        XCTAssertTrue(EventLog.dir.path.hasPrefix(root.path + "/"))
        let cache = ImageCache.directory("probe")
        XCTAssertTrue(cache.path.hasPrefix(root.path + "/"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: cache.path))
        let env = Workspace.environment()
        XCTAssertTrue(env.contains("CODENV_COMPACT_DIR=" + root.appendingPathComponent("compact-state").path))
        XCTAssertTrue(env.contains("CODENV_STATE_DIR=" + root.path))
        XCTAssertTrue(KeyVault.prefix.hasPrefix("codenv-test-"))
        XCTAssertNil(UsageSnapshotWriter.defaultFileURL())
    }

    func testAppBundleIsNeverTreatedAsUnitTestHost() {
        XCTAssertFalse(ClaudeTestRoots.isUnitTestHost(hasXCTest: false, bundleExtension: "app"))
        XCTAssertFalse(ClaudeTestRoots.isUnitTestHost(hasXCTest: true, bundleExtension: "app"))
        XCTAssertFalse(ClaudeTestRoots.isUnitTestHost(hasXCTest: false, bundleExtension: ""))
        XCTAssertTrue(ClaudeTestRoots.isUnitTestHost(hasXCTest: true, bundleExtension: ""))
    }

    @MainActor
    func testHeldMessageLoggingIsSuppressed() throws {
        let root = try XCTUnwrap(ClaudeTestRoots.unitRoot)
        let file = root.appendingPathComponent("drop.log")
        XCTAssertEqual(Edition.support("drop.log"), file)
        XCTAssertFalse(appDefaults === UserDefaults.standard)
        let before = try? Data(contentsOf: file)
        ChatTextView.dropLog("hold-isolation-probe", nil)
        XCTAssertEqual(try? Data(contentsOf: file), before)
    }

    func testUnitProcessCannotRunRealSecurity() throws {
        _ = try XCTUnwrap(ClaudeTestRoots.unitRoot)
        let old = NonoSandbox.securityPath
        defer { NonoSandbox.securityPath = old }
        // 正式參數分支也不能把路徑改回真的 security（這裡只看路徑，不查鑰匙圈）
        NonoSandbox.configureSecurityBinary(arguments: ["Workbench"])
        XCTAssertEqual(NonoSandbox.securityPath, "/usr/bin/false")
        // 就算被直接指定成暫存目錄外的程式也不執行；用無害的 echo 代替真的 security
        NonoSandbox.securityPath = "/bin/echo"
        XCTAssertNil(NonoSandbox.keychain(service: "codenv-unit-probe"))
        XCTAssertFalse(NonoSandbox.keychainExists(service: "codenv-unit-probe"))
    }

    /// 正式資料夾的字面位置；以下只做字串與路徑判斷，不寫入。
    private var realSupportDir: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/AI 工作台", isDirectory: true)
    }

    func testDefaultGuardsStillRejectRealSupportDirectory() throws {
        let root = try XCTUnwrap(ClaudeTestRoots.unitRoot)
        let real = realSupportDir
        let args = ["Workbench", "--state-dir", real.path]
        if case .success = BugReportStore.validateIsolatedTarget(real.appendingPathComponent("collab.json"), arguments: args) {
            XCTFail("BugReportStore 放行了正式資料夾")
        }
        if case .success = UnattendedPathGuard.validateIsolatedTarget(real.appendingPathComponent("unattended.json"),
                                                                     arguments: args, environment: [:]) {
            XCTFail("UnattendedPathGuard 放行了正式資料夾")
        }
        XCTAssertNil(UsageSnapshotWriter.defaultFileURL(arguments: args, environment: [:], isXCTest: false))
        XCTAssertFalse(AutoWatchPolicy.isIsolatedTestState(arguments: args))

        // state-dir 是正式資料夾的上層時，指向正式檔案的環境變數仍要忽略
        let parent = real.deletingLastPathComponent()
        let parentArgs = ["Workbench", "--state-dir", parent.path]
        let formalCollab = real.appendingPathComponent("collab.json")
        let env = ["CODENV_COLLAB_FILE": formalCollab.path,
                   "CODENV_UNATTENDED_FILE": real.appendingPathComponent("unattended.json").path]
        XCTAssertEqual(BugReportStore.resolvedCollabFile(arguments: parentArgs, environment: env).path,
                       parent.appendingPathComponent("collab.json").path)
        XCTAssertEqual(UnattendedPathGuard.resolvedCollabFile(arguments: parentArgs, environment: env).path,
                       parent.appendingPathComponent("collab.json").path)
        XCTAssertEqual(UnattendedPathGuard.resolvedUnattendedFile(arguments: parentArgs, environment: env).path,
                       parent.appendingPathComponent("unattended.json").path)

        // 沒有 --state-dir 時的落點仍在暫存根，不能跟著比對用的正式目錄走
        let plain = ["Workbench"]
        XCTAssertEqual(BugReportStore.resolvedCollabFile(arguments: plain, environment: [:]), root.appendingPathComponent("collab.json"))
        XCTAssertEqual(UnattendedPathGuard.resolvedCollabFile(arguments: plain, environment: [:]), root.appendingPathComponent("collab.json"))
        XCTAssertEqual(UnattendedPathGuard.resolvedUnattendedFile(arguments: plain, environment: [:]), root.appendingPathComponent("unattended.json"))
        XCTAssertEqual(UsageSnapshotWriter.defaultFileURL(arguments: plain, environment: [:], isXCTest: false)?.path,
                       root.standardizedFileURL.appendingPathComponent(UsageSnapshotWriter.fileName).path)
    }
}
