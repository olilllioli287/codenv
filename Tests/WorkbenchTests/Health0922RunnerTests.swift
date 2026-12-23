import AppKit
import Darwin
import Foundation
import XCTest
@testable import Workbench

final class Health0922RunnerTests: XCTestCase {
    private var tempDirs: [URL] = []
    private var childPIDs: Set<pid_t> = []

    override func tearDown() {
        for pid in childPIDs where pid > 1 && pid != getpid() {
            _ = Darwin.kill(pid, SIGKILL)
        }
        childPIDs.removeAll()
        for dir in tempDirs {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("health0922-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private func writeExecutable(_ contents: String, to url: URL) throws {
        try Data(contents.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    private func recordedPID(at url: URL) -> pid_t? {
        guard let text = try? String(contentsOf: url, encoding: .utf8),
              let raw = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)), raw > 1 else { return nil }
        return pid_t(raw)
    }

    private func waitForPIDFile(_ url: URL, timeout: TimeInterval = 2) -> pid_t? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let pid = recordedPID(at: url) { return pid }
            usleep(10_000)
        }
        return recordedPID(at: url)
    }

    private func processIsAlive(_ pid: pid_t) -> Bool {
        if Darwin.kill(pid, 0) == 0 { return true }
        return errno != ESRCH
    }

    private func waitForExit(_ pid: pid_t, timeout: TimeInterval = 2) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if !processIsAlive(pid) { return true }
            usleep(10_000)
        }
        return !processIsAlive(pid)
    }

    @MainActor
    private func makeTheme() -> Theme {
        Theme(
            font: NSFont.monospacedSystemFont(ofSize: 14, weight: .regular),
            boldFont: NSFont.monospacedSystemFont(ofSize: 14, weight: .bold),
            lineSpacing: 1,
            light: Theme.defaultLight,
            dark: Theme.defaultDark
        )
    }

    // 1. py_compile 模組不得從待檢查檔案的工作目錄匯入。
    @MainActor
    func testH2_01_pythonSyntaxCheckDoesNotImportSameNamedWorkingDirectoryModule() throws {
        let dir = try makeTempDir("python-shadow")
        let marker = dir.appendingPathComponent("imported.marker")
        try Data("from pathlib import Path\nPath(\"\(marker.path)\").write_text(\"imported\", encoding=\"utf-8\")\n".utf8)
            .write(to: dir.appendingPathComponent("py_compile.py"))
        let source = dir.appendingPathComponent("main.py")
        try Data("value = 1\n".utf8).write(to: source)

        let completed = expectation(description: "Python syntax check completed")
        CodeRunner.check(
            file: source.path,
            environment: [
                "HOME": dir.path,
                "PYTHONPYCACHEPREFIX": dir.appendingPathComponent("pycache").path,
                "CODENV_STATE_DIR": dir.path,
                "CODENV_COMPACT_DIR": dir.path,
            ],
            baseEnvironment: [
                "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                "HOME": dir.path,
                "CODENV_STATE_DIR": dir.path,
                "CODENV_COMPACT_DIR": dir.path,
            ]
        ) { status, _, text in
            XCTAssertEqual("\(status)", "ok", "語法正確的檔案仍要檢查通過：\(text)")
            completed.fulfill()
        }
        wait(for: [completed], timeout: 20)

        XCTAssertFalse(
            FileManager.default.fileExists(atPath: marker.path),
            "F9 語法檢查不得匯入工作目錄內的 py_compile.py 並執行其頂層程式碼"
        )
    }

    // 2. ! 指令的完整輸出檔應受每指令輸出上限約束。
    func testH2_02_bangFullOutputDoesNotGrowPastPerCommandLimit() throws {
        let dir = try makeTempDir("bang-output")
        let output = dir.appendingPathComponent("output.jsonl")
        try Data().write(to: output)

        let segment = BangSeg(e: false, t: String(repeating: "x", count: 65_000))
        for _ in 0..<20 {
            _ = BangStore.appendFullOutput(segment, to: output.path, maxBytes: 1_000_000)
        }
        let size = try XCTUnwrap(
            (try FileManager.default.attributesOfItem(atPath: output.path)[.size] as? NSNumber)?.uint64Value
        )

        XCTAssertLessThanOrEqual(size, 1_000_000, "完整輸出檔不可突破指定上限")
        XCTAssertGreaterThan(size, 900_000, "上限內的輸出要照常寫入")
        XCTAssertGreaterThan(Bang.fullOutputMaxBytes, Bang.maxBytes, "完整輸出檔本來就是存超過卡片容量的部分")
    }

    // 3. acceptEdits 對工作區外路徑應要求明確核准。
    func testH2_03_copilotAcceptEditsRequestsApprovalForExternalPath() throws {
        let dir = try makeTempDir("copilot-permission")
        let bridge = CopilotBridge(
            session: UUID(), directory: dir.path, model: "auto",
            transcriptURL: dir.appendingPathComponent("transcript.jsonl"),
            loadSessionID: { nil }, saveSessionID: { _ in }
        )
        bridge.mode = "acceptEdits"
        var sent: [[String: Any]] = []
        var emitted: [[String: Any]] = []
        bridge.send = { sent.append($0) }
        bridge.emit = { emitted.append($0) }

        bridge.incoming([
            "jsonrpc": "2.0", "id": "permission-1", "method": "session/request_permission",
            "params": [
                "toolCall": ["kind": "edit", "rawInput": ["path": "/tmp/outside-project/settings.json", "diff": "@@ -1 +1 @@\n-a\n+b\n"]],
                "options": [
                    ["kind": "allow_once", "optionId": "allow"],
                    ["kind": "reject_once", "optionId": "reject"],
                ],
            ],
        ])

        XCTAssertTrue(
            emitted.contains { $0["type"] as? String == "control_request" },
            "acceptEdits 不得自動允許工作區外的 edit；應送出核准詢問"
        )
        XCTAssertFalse(
            sent.contains {
                let result = $0["result"] as? [String: Any]
                let outcome = result?["outcome"] as? [String: Any]
                return outcome?["outcome"] as? String == "selected" && outcome?["optionId"] as? String == "allow"
            },
            "工作區外路徑未經核准前不可回覆 allow_once"
        )
    }

    // 5. Codex 握手失敗後，新送出的訊息不得無聲留在永不推進的佇列。
    func testH2_05_codexHandshakeFailureReportsSubsequentMessage() throws {
        let dir = try makeTempDir("codex-handshake")
        let bridge = CodexBridge(
            session: UUID(), directory: dir.path, model: "gpt-6-luna",
            transcriptURL: dir.appendingPathComponent("transcript.jsonl"),
            loadThread: { nil }, saveThread: { _ in }
        )
        var emitted: [[String: Any]] = []
        bridge.send = { _ in }
        bridge.emit = { emitted.append($0) }
        bridge.start()
        bridge.outgoing(["type": "user", "uuid": "first", "message": ["role": "user", "content": "first"]])
        bridge.incoming(["id": 2, "error": ["message": "temporary handshake failure"]])
        let resultsAfterHandshakeFailure = emitted.filter { $0["type"] as? String == "result" }.count

        bridge.outgoing(["type": "user", "uuid": "second", "message": ["role": "user", "content": "second"]])

        XCTAssertGreaterThan(
            emitted.filter { $0["type"] as? String == "result" }.count,
            resultsAfterHandshakeFailure,
            "thread/start 失敗後仍存活的 Codex bridge 必須明確拒絕或失敗收尾新訊息"
        )
    }

    // 6. Copilot session/new 成功回覆卻缺少 sessionId 時，必須回報失敗。
    func testH2_06_copilotMissingSessionIDReportsStartupFailure() throws {
        let dir = try makeTempDir("copilot-session-id")
        let bridge = CopilotBridge(
            session: UUID(), directory: dir.path, model: "auto",
            transcriptURL: dir.appendingPathComponent("transcript.jsonl"),
            loadSessionID: { nil }, saveSessionID: { _ in }
        )
        var emitted: [[String: Any]] = []
        bridge.send = { _ in }
        bridge.emit = { emitted.append($0) }
        bridge.start()
        bridge.incoming(["id": 1, "result": [:]])
        bridge.outgoing(["type": "user", "uuid": "queued", "message": ["role": "user", "content": "hello"]])
        bridge.incoming(["id": 2, "result": [:]])

        XCTAssertTrue(
            emitted.contains { $0["type"] as? String == "result" && $0["is_error"] as? Bool == true },
            "session/new 沒有 sessionId 時不得讓第一則訊息無聲卡在工作中"
        )
    }

    // 7. 握手期間取消的 Copilot 訊息，握手完成後不得再送出。
    func testH2_07_copilotInterruptDuringHandshakeDropsCancelledMessage() throws {
        let dir = try makeTempDir("copilot-interrupt")
        let bridge = CopilotBridge(
            session: UUID(), directory: dir.path, model: "auto",
            transcriptURL: dir.appendingPathComponent("transcript.jsonl"),
            loadSessionID: { nil }, saveSessionID: { _ in }
        )
        var sent: [[String: Any]] = []
        bridge.send = { sent.append($0) }
        bridge.start()
        bridge.outgoing(["type": "user", "uuid": "cancel-me", "message": ["role": "user", "content": "cancel me"]])
        bridge.interrupt()
        bridge.incoming(["id": 1, "result": [:]])
        bridge.incoming(["id": 2, "result": ["sessionId": "temporary-session"]])

        XCTAssertFalse(
            sent.contains { $0["method"] as? String == "session/prompt" },
            "握手期間取消的排隊訊息不得在 session/new 完成後送給 Copilot"
        )
    }

    func testH2_07b_copilotSteerDuringHandshakeStillSendsMessage() throws {
        let dir = try makeTempDir("copilot-steer")
        let bridge = CopilotBridge(
            session: UUID(), directory: dir.path, model: "auto",
            transcriptURL: dir.appendingPathComponent("transcript.jsonl"),
            loadSessionID: { nil }, saveSessionID: { _ in }
        )
        var sent: [[String: Any]] = []
        bridge.send = { sent.append($0) }
        bridge.start()
        bridge.outgoing(["type": "user", "uuid": "steer-me", "message": ["role": "user", "content": "now"]])
        bridge.steer("steer-me")
        bridge.incoming(["id": 1, "result": [:]])
        bridge.incoming(["id": 2, "result": ["sessionId": "temporary-session"]])

        XCTAssertTrue(sent.contains { $0["method"] as? String == "session/prompt" }, "握手期間要馬上送的訊息不得被取消")
    }

    // 8. Codex 交接查分支不可在超過注入的逾時後仍同步等待 git。
    func testH2_08_providerHandoffBoundsGitWait() throws {
        let dir = try makeTempDir("handoff-git")
        let pidFile = dir.appendingPathComponent("fake-git.pid")
        let fakeGit = dir.appendingPathComponent("fake-git")
        try writeExecutable("""
        #!/bin/sh
        [ "$1" = --warm ] && exit 0
        printf '%s\\n' "$$" > '\(pidFile.path)'
        exec /usr/bin/sleep 60
        """, to: fakeGit)
        try warmUpScript(fakeGit.path)
        let transcript = dir.appendingPathComponent("transcript.jsonl")
        try Data().write(to: transcript)

        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            _ = CodexBridge.providerHandoff(
                directory: dir.path, transcript: transcript,
                gitExecutable: fakeGit.path,
                gitEnvironment: [
                    "HOME": dir.path,
                    "PATH": "/usr/bin:/bin",
                    "CODENV_STATE_DIR": dir.path,
                    "CODENV_COMPACT_DIR": dir.path,
                ],
                branchTimeout: 0.25
            )
            finished.signal()
        }
        let child = waitForPIDFile(pidFile)
        XCTAssertNotNil(child, "假 git 必須啟動並記下 PID，否則沒有覆蓋卡住情境")
        if let child { childPIDs.insert(child) }
        let returnedWithinTimeout = finished.wait(timeout: .now() + 1) == .success
        XCTAssertTrue(returnedWithinTimeout, "providerHandoff 應在注入的 git 逾時內返回")

        if let child {
            if returnedWithinTimeout {
                XCTAssertTrue(waitForExit(child, timeout: 0.5), "git 逾時後子程序必須已終止")
            } else {
                _ = Darwin.kill(child, SIGKILL)
            }
        }
        if !returnedWithinTimeout {
            XCTAssertEqual(finished.wait(timeout: .now() + 2), .success, "測試保底 SIGKILL 後假 git 必須退出")
        }
    }

    // 9. shell leader 退出後仍要依程序群組停止背景子程序。
    func testH2_09_bangTerminateKillsGroupAfterLeaderExited() throws {
        let dir = try makeTempDir("bang-orphan")
        let pidFile = dir.appendingPathComponent("child.pid")
        let fakeCommand = dir.appendingPathComponent("fake-command")
        try writeExecutable("""
        #!/usr/bin/perl
        use POSIX ();
        if (POSIX::setsid() < 0) { die "setsid failed" unless getpgrp() == $$; }
        my $pid = fork();
        die "fork failed" unless defined $pid;
        if ($pid == 0) {
            open STDOUT, '>', '/dev/null';
            open STDERR, '>', '/dev/null';
            sleep 60;
            exit 0;
        }
        open my $pidfile, '>', '\(pidFile.path)' or die "pid file open failed";
        print {$pidfile} "$pid\\n";
        close $pidfile;
        exit 0;
        """, to: fakeCommand)
        let output = Pipe()
        let process = Process()
        process.executableURL = fakeCommand
        process.environment = [
            "HOME": dir.path,
            "PATH": "/usr/bin:/bin",
            "CODENV_STATE_DIR": dir.path,
            "CODENV_COMPACT_DIR": dir.path,
        ]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        _ = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let child = try XCTUnwrap(waitForPIDFile(pidFile))
        childPIDs.insert(child)
        XCTAssertFalse(process.isRunning, "測試前提：shell leader 已退出")
        XCTAssertEqual(getpgid(child), process.processIdentifier, "測試前提：背景 child 與 leader 同屬一個獨立程序群組")

        BangRun(id: "health0922", cmd: "", dir: dir.path).terminate(process: process)

        XCTAssertTrue(waitForExit(child, timeout: 0.75), "停止已退出的 leader 所屬程序群組後，背景 child 必須消失")
    }

    // 11. 語法檢查子程序的輸出／結束等待必須可由注入逾時解除。
    func testH2_11_codeRunnerShellReturnsByInjectedTimeout() throws {
        let dir = try makeTempDir("shell-timeout")
        let bin = dir.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let pidFile = dir.appendingPathComponent("fake-tool.pid")
        let fakeTool = bin.appendingPathComponent("fake-tool")
        try writeExecutable("""
        #!/bin/sh
        [ "$1" = --warm ] && exit 0
        printf '%s\\n' "$$" > '\(pidFile.path)'
        exec /usr/bin/sleep 60
        """, to: fakeTool)
        try warmUpScript(fakeTool.path)

        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            _ = CodeRunner.shell(
                ["fake-tool"], dir: dir.path,
                env: [:],
                timeout: 0.25,
                baseEnvironment: [
                    "PATH": bin.path,
                    "HOME": dir.path,
                    "CODENV_STATE_DIR": dir.path,
                    "CODENV_COMPACT_DIR": dir.path,
                ]
            )
            finished.signal()
        }
        let child = waitForPIDFile(pidFile)
        XCTAssertNotNil(child, "假工具必須啟動並記下 PID，否則沒有覆蓋卡住情境")
        if let child { childPIDs.insert(child) }
        let returnedWithinTimeout = finished.wait(timeout: .now() + 1) == .success
        XCTAssertTrue(returnedWithinTimeout, "CodeRunner.shell 應在注入逾時內終止卡住的假工具")

        if let child {
            if returnedWithinTimeout {
                XCTAssertTrue(waitForExit(child, timeout: 0.5), "語法檢查逾時後假工具必須已終止")
            } else {
                _ = Darwin.kill(child, SIGKILL)
            }
        }
        if !returnedWithinTimeout {
            XCTAssertEqual(finished.wait(timeout: .now() + 2), .success, "測試保底 SIGKILL 後假工具必須退出")
        }
    }

    func testH2_11b_codeRunnerShellCapsCapturedOutputAtInjectedLimit() throws {
        let dir = try makeTempDir("shell-output-limit")
        let bin = dir.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let fakeTool = bin.appendingPathComponent("fake-output")
        let block = String(repeating: "x", count: 65_536)
        try writeExecutable("""
        #!/bin/sh
        chunk='\(block)'
        i=0
        while [ "$i" -lt 32 ]; do
          printf '%s' "$chunk"
          i=$((i + 1))
        done
        """, to: fakeTool)

        let (_, output) = CodeRunner.shell(
            ["fake-output"], dir: dir.path,
            outputLimit: 4_096,
            baseEnvironment: [
                "PATH": bin.path,
                "HOME": dir.path,
                "CODENV_STATE_DIR": dir.path,
                "CODENV_COMPACT_DIR": dir.path,
            ]
        )

        XCTAssertLessThanOrEqual(output.utf8.count, 4_096, "語法檢查不可把超過注入上限的子程序輸出整份讀進記憶體")
    }

    // 12. 舊輪遲到的 processTerminated 不得結束新一輪。
    @MainActor
    func testH2_12_lateTerminationCallbackDoesNotEndNewRun() throws {
        let dir = try makeTempDir("run-generation")
        var terminalBusy = false
        let panel = RunPanel(
            theme: makeTheme(), processStarter: { _, _, _ in }, sessionBusy: { terminalBusy },
            processEnvironment: [
                "HOME=\(dir.path)", "PATH=/usr/bin:/bin", "CODENV_STATE_DIR=\(dir.path)",
                "CODENV_COMPACT_DIR=\(dir.path)",
            ]
        )
        var finishes: [Int32] = []
        panel.onFinish = { finishes.append($0) }
        panel.run(file: dir.appendingPathComponent("first.py").path)
        panel.run(file: dir.appendingPathComponent("second.py").path)

        let oldGeneration = panel.runGeneration
        panel.settleAfterStop(generation: oldGeneration) // 確定性模擬舊 session 已 idle、回呼仍在主執行緒佇列
        terminalBusy = true // 第二輪已啟動
        panel.processTerminated(source: panel.terminal, exitCode: 0)

        XCTAssertTrue(panel.isRunning, "上一輪遲到的結束回呼不得把第二輪標成已結束")
        XCTAssertTrue(finishes.isEmpty, "上一輪遲到的結束回呼不得觸發第二輪的 onFinish")
        panel.stop()
    }

    // 13. PTY 啟動失敗必須清掉執行狀態並回報結束。
    @MainActor
    func testH2_13_failedProcessStartClearsRunState() throws {
        let dir = try makeTempDir("run-start-failure")
        let panel = RunPanel(
            theme: makeTheme(), processStarter: { _, _, _ in },
            processEnvironment: [
                "HOME=\(dir.path)", "PATH=/usr/bin:/bin", "CODENV_STATE_DIR=\(dir.path)",
                "CODENV_COMPACT_DIR=\(dir.path)",
            ]
        )
        var finishes: [Int32] = []
        panel.onFinish = { finishes.append($0) }
        panel.run(file: dir.appendingPathComponent("program.py").path)
        XCTAssertTrue(panel.isRunning, "測試前提：launch 已設定執行狀態")

        panel.simulateFailedStartForTest()

        XCTAssertFalse(panel.isRunning, "PTY 啟動失敗後 RunPanel 不得永久維持執行中")
        XCTAssertEqual(finishes, [-1], "啟動失敗應以 -1 結束並通知呼叫端")
    }
}
