import Darwin
import Foundation
import XCTest
@testable import Workbench

final class Health0922BrowserTests: XCTestCase {
    private var tempDirs: [URL] = []
    private var servers: [BrowserServer] = []

    override func tearDown() {
        for server in servers { server.stop() }
        servers.removeAll()
        for dir in tempDirs { try? FileManager.default.removeItem(at: dir) }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private func runGit(_ args: [String], cwd: URL) throws -> String {
        let result = RPShell.git(args, cwd: cwd.path, timeout: 3, maxBytes: 16_384)
        guard result.status == 0, !result.timedOut else {
            throw NSError(domain: "Health0922BrowserTests.Git", code: Int(result.status), userInfo: [
                NSLocalizedDescriptionKey: "git \(args.joined(separator: " ")) failed/timed out: \(result.out)"
            ])
        }
        return result.out
    }

    private func makeGitRepo(branch: String) throws -> URL {
        let repo = try makeTempDir("health0922-git")
        _ = try runGit(["init", "-b", branch], cwd: repo)
        _ = try runGit(["config", "user.name", "Probe"], cwd: repo)
        _ = try runGit(["config", "user.email", "probe@example.test"], cwd: repo)
        _ = try runGit(["config", "core.hooksPath", "/dev/null"], cwd: repo)
        _ = try runGit(["config", "commit.gpgSign", "false"], cwd: repo)
        try Data("temporary fixture\n".utf8).write(to: repo.appendingPathComponent("README.md"))
        _ = try runGit(["add", "README.md"], cwd: repo)
        _ = try runGit(["commit", "-m", "temporary fixture"], cwd: repo)
        return repo
    }

    // MARK: - #4 已登記在主要 checkout 的分支不可回傳為 agent worktree

    func test04EnsureDoesNotReusePrimaryCheckoutForNamedBranch() throws {
        let repo = try makeGitRepo(branch: "develop")

        do {
            let assignment = try CommanderWorktree.ensure(repoDirectory: repo.path, branch: "develop")
            XCTAssertNotEqual(
                assignment.path,
                repo.resolvingSymlinksInPath().path,
                "主要 checkout 不能被當成 agent 的隔離 worktree 重用"
            )
        } catch let failure as CommanderWorktree.Failure {
            if case .worktreeMismatch = failure { return }
            XCTFail("應安全拒絕主要 checkout 分支，實際錯誤：\(failure.localizedDescription)")
        } catch {
            XCTFail("應安全拒絕主要 checkout 分支，實際錯誤：\(error)")
        }
    }

    // MARK: - #5 PID 溢位：在獨立、有逾時的 XCTest 子程序中呼叫會 trap 的路徑

    func test05OutOfRangeWatcherPIDDoesNotCrash() throws {
        let dir = try makeTempDir("health0922-pid-child")
        let marker = dir.appendingPathComponent("probe-reached")
        let child = Process()
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        // xctest 本體用 -XCTest 指定單一測試（--filter 是 swift test 的參數，子行程會直接啟動失敗）
        child.arguments = ["-XCTest", "WorkbenchTests.Health0922BrowserTests/test05PIDOverflowProbeChild", Bundle(for: Health0922BrowserTests.self).bundlePath]
        child.currentDirectoryURL = dir
        var environment = ProcessInfo.processInfo.environment
        environment["HEALTH0922_PID_PROBE_DIR"] = dir.path
        environment["HEALTH0922_PID_PROBE_MARKER"] = marker.path
        child.environment = environment
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        try child.run()

        let deadline = Date().addingTimeInterval(5)
        while child.isRunning && Date() < deadline { usleep(10_000) }
        if child.isRunning {
            Darwin.kill(child.processIdentifier, SIGKILL)
            child.waitUntilExit()
            XCTFail("PID overflow probe 子程序超過五秒，已 SIGKILL 並回收")
            return
        }
        child.waitUntilExit()
        XCTAssertTrue(child.terminationReason == .exit, "子程序不可因 PID 轉型 trap 而被訊號終止")
        XCTAssertEqual(child.terminationStatus, 0, "子程序應正常完成 PID 檢查")
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path), "子程序須走過 hasActiveWatch 並寫入完成標記")
    }

    /// 僅由上面的獨立 XCTest 子程序 filter 呼叫；一般測試執行時沒有環境變數便直接返回。
    func test05PIDOverflowProbeChild() throws {
        guard let rawDir = ProcessInfo.processInfo.environment["HEALTH0922_PID_PROBE_DIR"],
              let rawMarker = ProcessInfo.processInfo.environment["HEALTH0922_PID_PROBE_MARKER"] else { return }
        let dir = URL(fileURLWithPath: rawDir, isDirectory: true)
        let now = AwakeTime.now
        let targetID = UUID()
        let watchID = "health0922-overflow"
        let watches = WatchTokenStore()
        let entry = try XCTUnwrap(watches.issue(
            assignerID: UUID(), targetID: targetID, targetTitle: "fixture",
            watchID: watchID, ttl: 60, grace: 1, startGrace: 1, interval: 1,
            tokenTTL: 3600, now: now.addingTimeInterval(-20)
        ))
        let pidFile = dir.appendingPathComponent("\(entry.watchID).pid.json")
        let invalidPID = Int(Int32.max) + 1
        let pidRecord: [String: Any] = ["state": "running", "pid": invalidPID]
        try JSONSerialization.data(withJSONObject: pidRecord).write(to: pidFile)
        EventLog.testSink = { _, _ in }

        let active = watches.hasActiveWatch(targetID: targetID, watchPidsDir: dir, now: now)
        XCTAssertFalse(active, "無法表示為 Int32 的 PID 應視為失效，不可使 App 閃退")
        try Data("completed".utf8).write(to: URL(fileURLWithPath: rawMarker))
    }

}
