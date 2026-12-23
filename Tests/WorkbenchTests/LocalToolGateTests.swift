import Darwin
import Foundation
import XCTest
@testable import Workbench

/// 00.09.52（含 v2）完整單元測試：
/// 全程使用暫存目錄、假 settings.json 與假 hook 腳本，絕不讀真實 ~/.claude，絕不執行使用者真實 hook，並清理所有測試程序。
final class LocalToolGateTests: XCTestCase {
    private static let externalModelID = "ext:qwen4-35b-a3b-custom-qwen4-zhtw"
    private var tempDirs: [URL] = []
    private var spawnedPIDsToClean: [pid_t] = []

    override func tearDown() {
        EventLog.testSink = nil
        for pid in spawnedPIDsToClean where pid > 1 && pid != getpid() {
            if Darwin.kill(pid, 0) == 0 {
                _ = Darwin.kill(pid, SIGKILL)
            }
        }
        spawnedPIDsToClean.removeAll()
        for dir in tempDirs {
            // 測試若有 chmod 000 的檔或目錄，先恢復權限再移除
            restorePermissionsRecursively(at: dir)
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func restorePermissionsRecursively(at url: URL) {
        let fm = FileManager.default
        _ = Darwin.chmod(url.path, 0o755)
        if let enumerator = fm.enumerator(atPath: url.path) {
            while let rel = enumerator.nextObject() as? String {
                let full = url.appendingPathComponent(rel).path
                var st = stat()
                if Darwin.lstat(full, &st) == 0, (st.st_mode & S_IFMT) != S_IFLNK {
                    _ = Darwin.chmod(full, (st.st_mode & S_IFMT) == S_IFDIR ? 0o755 : 0o644)
                }
            }
        }
    }

    private func makeTempDir(_ prefix: String = "tool-gate") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private func writeFile(_ url: URL, _ content: String) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try content.write(to: url, atomically: true, encoding: .utf8)
    }

    private func writeSettings(_ url: URL, _ jsonObj: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: jsonObj, options: [.prettyPrinted])
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    private func makeScript(in dir: URL, name: String, body: String) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try body.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    private func encodeArgs(_ input: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: input)
        return String(decoding: data, as: UTF8.self)
    }

    private func makeBridge(
        dir: URL,
        model: String = LocalToolGateTests.externalModelID,
        mode: String? = nil,
        userSettingsPath: String? = nil
    ) -> LocalBridge {
        let transcript = dir.appendingPathComponent("transcript-\(UUID().uuidString.lowercased()).jsonl")
        let bridge = LocalBridge(session: UUID(), directory: dir.path, model: model, transcriptURL: transcript)
        bridge.mode = mode
        bridge.toolGateUserSettingsPath = userSettingsPath
        bridge.toolGateKillGraceForTest = 0.15
        bridge.ensureLocalServer = { _, done in done(nil) }
        bridge.externalBaseURLProvider = { URL(string: ExternalModelServer.defaultBaseURL) }
        bridge.ensureExternalServer = { _, done in done(nil); return UUID() }
        return bridge
    }

    private func sendUserMessage(_ bridge: LocalBridge, text: String) {
        bridge.outgoing([
            "type": "user",
            "uuid": UUID().uuidString.lowercased(),
            "message": ["role": "user", "content": text],
        ])
    }

    private func waitForProcessDead(_ pid: pid_t, timeout: TimeInterval = 2.0) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if Darwin.kill(pid, 0) != 0 && errno == ESRCH {
                return true
            }
            Thread.sleep(forTimeInterval: 0.025)
        }
        return Darwin.kill(pid, 0) != 0 && errno == ESRCH
    }

    private func readPID(at url: URL, timeout: TimeInterval = 3.0) -> pid_t? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let s = try? String(contentsOf: url, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
               let p = Int32(s), p > 1 {
                return p
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return nil
    }

    // MARK: - 1. Hook 結束碼與輸出判讀（exit 2 / JSON deny / decision block / exit 1 / 找不到 / continue:false / 壞 JSON）

    func testHookExit2BlocksWithStderrAndDefaultMessageWhenEmpty() throws {
        let dir = try makeTempDir("hook-exit2")
        let settings = dir.appendingPathComponent("user-settings.json")

        let blockWithStderr = try makeScript(in: dir, name: "exit2-msg.sh", body: """
        #!/bin/sh
        echo "禁止動保護資料夾" >&2
        exit 2
        """)
        try writeSettings(settings, [
            "hooks": ["PreToolUse": [[
                "matcher": "Bash",
                "hooks": [["type": "command", "command": blockWithStderr.path, "timeout": 10]],
            ]]],
        ])
        let d1 = LocalToolGate.evaluate(
            toolName: "Bash", toolInput: ["command": "echo hi"], cwd: dir.path,
            sessionID: "sess-1", transcriptPath: dir.path + "/t.jsonl", permissionMode: "auto",
            userSettingsPath: settings.path, includeProjectSettings: false
        )
        if case .block(let reason, let stopTurn, let logDetail) = d1 {
            XCTAssertFalse(stopTurn)
            XCTAssertFalse(reason.contains("禁止動保護資料夾"))
            XCTAssertTrue(reason.contains("exit 2"))
            XCTAssertFalse(reason.contains("exit2-msg.sh"))
            XCTAssertTrue(logDetail.contains("exit 2"))
            XCTAssertFalse(logDetail.contains("exit2-msg.sh"))
            XCTAssertTrue(logDetail.contains("hook #1"))
        } else {
            XCTFail("exit 2 應擋下，實際：\(d1)")
        }

        // exit 2 無 stderr → 給預設訊息（v2 #4）
        let blockEmpty = try makeScript(in: dir, name: "exit2-empty.sh", body: """
        #!/bin/sh
        exit 2
        """)
        try writeSettings(settings, [
            "hooks": ["PreToolUse": [[
                "matcher": "Bash",
                "hooks": [["type": "command", "command": blockEmpty.path]],
            ]]],
        ])
        let d2 = LocalToolGate.evaluate(
            toolName: "Bash", toolInput: ["command": "echo hi"], cwd: dir.path,
            sessionID: "sess-1", transcriptPath: dir.path + "/t.jsonl", permissionMode: nil,
            userSettingsPath: settings.path, includeProjectSettings: false
        )
        if case .block(let reason, let stopTurn, _) = d2 {
            XCTAssertFalse(stopTurn)
            XCTAssertTrue(reason.contains("未提供 stderr 理由"))
            XCTAssertTrue(reason.contains("exit 2"))
            XCTAssertFalse(reason.contains("exit2-empty.sh"))
        } else {
            XCTFail("exit 2 無 stderr 也應擋下並給預設訊息，實際：\(d2)")
        }
    }

    func testHookJSONDenyDecisionBlockContinueFalseAndInvalidJSON() throws {
        let dir = try makeTempDir("hook-json")
        let settings = dir.appendingPathComponent("user-settings.json")

        // 1. hookSpecificOutput.permissionDecision == "deny" + permissionDecisionReason
        let jsonDeny = try makeScript(in: dir, name: "json-deny.sh", body: """
        #!/bin/sh
        printf '{"hookSpecificOutput":{"permissionDecision":"deny","permissionDecisionReason":"JSON 規則擋下"}}\\n'
        exit 0
        """)
        try writeSettings(settings, [
            "hooks": ["PreToolUse": [["matcher": "*", "hooks": [["type": "command", "command": jsonDeny.path]]]]],
        ])
        let dDeny = LocalToolGate.evaluate(
            toolName: "Bash", toolInput: ["command": "ls"], cwd: dir.path,
            sessionID: "s", transcriptPath: "/tmp/t", permissionMode: "default",
            userSettingsPath: settings.path, includeProjectSettings: false
        )
        if case .block(let reason, let stopTurn, _) = dDeny {
            XCTAssertFalse(stopTurn)
            XCTAssertFalse(reason.contains("JSON 規則擋下"))
            XCTAssertTrue(reason.contains("exit 0"))
            XCTAssertFalse(reason.contains("json-deny.sh"))
        } else {
            XCTFail("JSON deny 應擋下：\(dDeny)")
        }

        // 2. 舊格式 decision: "block" + reason
        let legacyBlock = try makeScript(in: dir, name: "legacy-block.sh", body: """
        #!/bin/sh
        printf '{"decision":"block","reason":"舊格式封鎖"}\\n'
        exit 0
        """)
        try writeSettings(settings, [
            "hooks": ["PreToolUse": [["matcher": "*", "hooks": [["type": "command", "command": legacyBlock.path]]]]],
        ])
        let dBlock = LocalToolGate.evaluate(
            toolName: "Read", toolInput: ["file_path": dir.path + "/a.txt"], cwd: dir.path,
            sessionID: "s", transcriptPath: "/tmp/t", permissionMode: "default",
            userSettingsPath: settings.path, includeProjectSettings: false
        )
        if case .block(let reason, let stopTurn, _) = dBlock {
            XCTAssertFalse(stopTurn)
            XCTAssertFalse(reason.contains("舊格式封鎖"))
        } else {
            XCTFail("decision: block 應擋下：\(dBlock)")
        }

        // 3. continue: false + stopReason → stopTurn == true
        let stopHook = try makeScript(in: dir, name: "stop-turn.sh", body: """
        #!/bin/sh
        printf '{"continue":false,"stopReason":"整輪中止原因"}\\n'
        exit 0
        """)
        try writeSettings(settings, [
            "hooks": ["PreToolUse": [["matcher": "*", "hooks": [["type": "command", "command": stopHook.path]]]]],
        ])
        let dStop = LocalToolGate.evaluate(
            toolName: "Bash", toolInput: ["command": "ls"], cwd: dir.path,
            sessionID: "s", transcriptPath: "/tmp/t", permissionMode: "default",
            userSettingsPath: settings.path, includeProjectSettings: false
        )
        if case .block(let reason, let stopTurn, _) = dStop {
            XCTAssertTrue(stopTurn, "continue: false 必須標記 stopTurn == true")
            XCTAssertFalse(reason.contains("整輪中止原因"))
        } else {
            XCTFail("continue: false 應擋下：\(dStop)")
        }

        // 4. exit 0 但輸出以 `{` 開頭卻不是合法 JSON → fail-closed（v2 #5）
        let brokenJSON = try makeScript(in: dir, name: "bad-json-out.sh", body: """
        #!/bin/sh
        printf '{not valid json\\n'
        exit 0
        """)
        try writeSettings(settings, [
            "hooks": ["PreToolUse": [["matcher": "*", "hooks": [["type": "command", "command": brokenJSON.path]]]]],
        ])
        let dBadJSON = LocalToolGate.evaluate(
            toolName: "Bash", toolInput: ["command": "ls"], cwd: dir.path,
            sessionID: "s", transcriptPath: "/tmp/t", permissionMode: "default",
            userSettingsPath: settings.path, includeProjectSettings: false
        )
        if case .block(let reason, _, _) = dBadJSON {
            XCTAssertTrue(reason.contains("合法 JSON"))
        } else {
            XCTFail("exit 0 但 { 開頭殘缺 JSON 必須 fail-closed：\(dBadJSON)")
        }

        // 5. exit 0 且回 `{}` 或非 `{` 一般文字 → 放行
        let allowHook = try makeScript(in: dir, name: "allow-ok.sh", body: """
        #!/bin/sh
        printf '{}\\n'
        exit 0
        """)
        try writeSettings(settings, [
            "hooks": ["PreToolUse": [["matcher": "*", "hooks": [["type": "command", "command": allowHook.path]]]]],
        ])
        XCTAssertEqual(
            LocalToolGate.evaluate(
                toolName: "Bash", toolInput: ["command": "echo ok"], cwd: dir.path,
                sessionID: "s", transcriptPath: "/tmp/t", permissionMode: "default",
                userSettingsPath: settings.path, includeProjectSettings: false
            ),
            .allow
        )
    }

    func testHookExit1NotFoundAndStderrHidden() throws {
        let dir = try makeTempDir("hook-fail-closed")
        let settings = dir.appendingPathComponent("user-settings.json")

        // exit 1 + 長 stderr（> 300 字）→ fail-closed 且不顯示內容
        let longErr = String(repeating: "E", count: 450)
        let exit1Script = try makeScript(in: dir, name: "exit1.sh", body: """
        #!/bin/sh
        printf '%s\\n' '\(longErr)' >&2
        exit 1
        """)
        try writeSettings(settings, [
            "hooks": ["PreToolUse": [["matcher": "Bash", "hooks": [["type": "command", "command": exit1Script.path]]]]],
        ])
        let d1 = LocalToolGate.evaluate(
            toolName: "Bash", toolInput: ["command": "echo hi"], cwd: dir.path,
            sessionID: "s", transcriptPath: "/tmp/t", permissionMode: "default",
            userSettingsPath: settings.path, includeProjectSettings: false
        )
        if case .block(let reason, let stopTurn, let logDetail) = d1 {
            XCTAssertFalse(stopTurn)
            XCTAssertTrue(reason.contains("exit 1"))
            XCTAssertFalse(reason.contains("exit1.sh"))
            XCTAssertTrue(reason.contains("[已遮蔽]"))
            XCTAssertFalse((reason + logDetail).contains("EEE"))
            XCTAssertTrue(logDetail.contains("exit 1"))
        } else {
            XCTFail("exit 1 必須 fail-closed 擋下：\(d1)")
        }

        // hook 找不到 → exit 127 → fail-closed 擋下
        let missingPath = dir.appendingPathComponent("definitely-missing-hook.sh").path
        try writeSettings(settings, [
            "hooks": ["PreToolUse": [["matcher": "Bash", "hooks": [["type": "command", "command": missingPath]]]]],
        ])
        let dMissing = LocalToolGate.evaluate(
            toolName: "Bash", toolInput: ["command": "echo hi"], cwd: dir.path,
            sessionID: "s", transcriptPath: "/tmp/t", permissionMode: "default",
            userSettingsPath: settings.path, includeProjectSettings: false
        )
        if case .block(let reason, _, _) = dMissing {
            XCTAssertTrue(reason.contains("exit 127"), "找不到 hook 應報 exit 127，實際：\(reason)")
            XCTAssertFalse(reason.contains("definitely-missing-hook.sh"))
        } else {
            XCTFail("找不到 hook 必須擋下：\(dMissing)")
        }
    }

    // MARK: - 2. 逾時殺整組（含抵抗 SIGTERM 的孫程序）、timeout 邊界值、不卡背景孫程序、無 fd 洩漏、大 stdin 不 SIGPIPE／不死鎖

    func testHookTimeoutKillsGrandchildProcessGroupIncludingTermTrapper() throws {
        let dir = try makeTempDir("hook-timeout")
        let settings = dir.appendingPathComponent("user-settings.json")
        let childPIDFile = dir.appendingPathComponent("grandchild.pid")

        // 孫程序刻意忽略 SIGTERM，驗證 timeout → SIGTERM → SIGKILL 整組必死
        let slowHook = try makeScript(in: dir, name: "slow-trap.sh", body: """
        #!/bin/sh
        /bin/sh -c 'trap "" TERM; sleep 30' &
        CHILD=$!
        echo "$CHILD" > "\(childPIDFile.path)"
        wait
        """)
        try writeSettings(settings, [
            "hooks": ["PreToolUse": [[
                "matcher": "Bash",
                // 用 /bin/sh 讀腳本，不直接執行：macOS 第一次執行新檔案要先掃描，實測中位 0.26 秒、偶爾超過 0.5 秒，
                // 會把 0.4 秒的逾時用光，孫程序還沒生出來就被殺，等於什麼都沒驗到
                "hooks": [["type": "command", "command": "/bin/sh '\(slowHook.path)'", "timeout": 0.4]],
            ]]],
        ])

        let start = Date()
        let d = LocalToolGate.evaluate(
            toolName: "Bash", toolInput: ["command": "echo hi"], cwd: dir.path,
            sessionID: "s", transcriptPath: "/tmp/t", permissionMode: "default",
            userSettingsPath: settings.path, includeProjectSettings: false,
            killGrace: 0.15
        )
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertLessThan(elapsed, 4.0, "逾時應在短時間內結束，實際 \(elapsed) 秒")

        if case .block(let reason, _, _) = d {
            XCTAssertTrue(reason.contains("逾時"), "應註明逾時：\(reason)")
        } else {
            XCTFail("逾時必須擋下：\(d)")
        }

        let grandchildPID = try XCTUnwrap(readPID(at: childPIDFile, timeout: 0.5), "假 hook 應寫出孫程序 PID")
        spawnedPIDsToClean.append(grandchildPID)
        XCTAssertTrue(waitForProcessDead(grandchildPID, timeout: 1.5), "逾時後抵抗 SIGTERM 的孫程序（pid \(grandchildPID)）必須已被殺死")
    }

    func testTimeoutParsingBoundsAndFallbacks() {
        XCTAssertEqual(LocalToolGate.parseHookTimeout(nil), 30)
        XCTAssertEqual(LocalToolGate.parseHookTimeout(0), 30)
        XCTAssertEqual(LocalToolGate.parseHookTimeout(-5), 30)
        XCTAssertEqual(LocalToolGate.parseHookTimeout("10"), 30)
        XCTAssertEqual(LocalToolGate.parseHookTimeout(true), 30)
        XCTAssertEqual(LocalToolGate.parseHookTimeout(false), 30)
        XCTAssertEqual(LocalToolGate.parseHookTimeout(NSNull()), 30)
        XCTAssertEqual(LocalToolGate.parseHookTimeout(12), 12)
        XCTAssertEqual(LocalToolGate.parseHookTimeout(0.5), 0.5)
        XCTAssertEqual(LocalToolGate.parseHookTimeout(120), 60, "timeout 上限 60 秒")
    }

    func testHookProcessIsolationCloexecSeparatePgrpAndLargeStdinNoDeadlockOrSigpipe() throws {
        let dir = try makeTempDir("hook-isolation")
        let settings = dir.appendingPathComponent("user-settings.json")
        let report = dir.appendingPathComponent("report.txt")

        // 刻意開一組未設 FD_CLOEXEC 的父程序 pipe，確認不洩漏進 hook
        var leakPipe: [Int32] = [-1, -1]
        XCTAssertEqual(Darwin.pipe(&leakPipe), 0)
        defer {
            if leakPipe[0] >= 0 { _ = Darwin.close(leakPipe[0]) }
            if leakPipe[1] >= 0 { _ = Darwin.close(leakPipe[1]) }
        }

        let inspectHook = try makeScript(in: dir, name: "inspect-fds.pl", body: #"""
        #!/usr/bin/perl
        use POSIX qw(getpgrp);
        opendir(my $dh, "/dev/fd") or die "opendir: $!";
        my $dir_fd = fileno($dh);
        my @fds = sort { $a <=> $b } grep { /^\d+$/ && $_ != $dir_fd } readdir($dh);
        closedir($dh);
        open(my $out, ">", $ARGV[0]) or die "open: $!";
        print $out "pid=$$\n";
        print $out "pgrp=" . getpgrp() . "\n";
        print $out "fds=" . join(",", @fds) . "\n";
        close($out);
        exit 0;
        """#)
        try writeSettings(settings, [
            "hooks": ["PreToolUse": [[
                "matcher": "Write",
                "hooks": [["type": "command", "command": "\(inspectHook.path) '\(report.path)'", "timeout": 10]],
            ]]],
        ])

        // 傳 180 KB Write 內容（超過 macOS 64 KB pipe buffer）且 hook 不讀 stdin 直接退出 → 不 SIGPIPE 崩潰、不死鎖
        let hugeContent = String(repeating: "A", count: 180_000)
        let d = LocalToolGate.evaluate(
            toolName: "Write",
            toolInput: ["file_path": dir.appendingPathComponent("big.txt").path, "content": hugeContent],
            cwd: dir.path,
            sessionID: "s",
            transcriptPath: "/tmp/t",
            permissionMode: "default",
            userSettingsPath: settings.path,
            includeProjectSettings: false
        )
        XCTAssertEqual(d, .allow)

        let text = try String(contentsOf: report, encoding: .utf8)
        let lines = Dictionary(uniqueKeysWithValues: text.split(separator: "\n").compactMap { line -> (String, String)? in
            let parts = line.split(separator: "=", maxSplits: 1)
            guard parts.count == 2 else { return nil }
            return (String(parts[0]), String(parts[1]))
        })
        let childPgrp = try XCTUnwrap(Int32(lines["pgrp"] ?? ""))
        XCTAssertNotEqual(childPgrp, Darwin.getpgrp(), "hook 必須在獨立程序群組，不可與 codenv 同組")
        let fds = (lines["fds"] ?? "").split(separator: ",").compactMap { Int($0) }
        XCTAssertFalse(fds.contains(Int(leakPipe[0])), "父程序 pipe[0] 不得洩漏進 hook")
        XCTAssertFalse(fds.contains(Int(leakPipe[1])), "父程序 pipe[1] 不得洩漏進 hook")

        // 並發讀完 150 KB stdin 同時吐出 90 KB stdout → 絕不死鎖
        let concurrentHook = try makeScript(in: dir, name: "concurrent-io.pl", body: #"""
        #!/usr/bin/perl
        print "X" x 90000;
        my $in = do { local $/; <STDIN> };
        exit (length($in) > 150000 ? 0 : 2);
        """#)
        try writeSettings(settings, [
            "hooks": ["PreToolUse": [["matcher": "Write", "hooks": [["type": "command", "command": concurrentHook.path, "timeout": 10]]]]],
        ])
        let dConcurrent = LocalToolGate.evaluate(
            toolName: "Write",
            toolInput: ["file_path": dir.appendingPathComponent("big2.txt").path, "content": hugeContent],
            cwd: dir.path,
            sessionID: "s",
            transcriptPath: "/tmp/t",
            permissionMode: "default",
            userSettingsPath: settings.path,
            includeProjectSettings: false
        )
        XCTAssertEqual(dConcurrent, .allow, "大 stdin 與大 stdout 並發讀寫不可死鎖")
    }

    func testHookBackgroundGrandchildHoldingPipeDoesNotHang() throws {
        let dir = try makeTempDir("hook-bg-pipe")
        let settings = dir.appendingPathComponent("user-settings.json")
        let bgPIDFile = dir.appendingPathComponent("bg.pid")

        // 情境 A：背景孫程序握住 stdout 不放 → 不得卡到 15 秒，且因 stdout 排空逾時（輸出不完整）必須 fail-closed 擋下
        let bgHook = try makeScript(in: dir, name: "bg-holder.sh", body: """
        #!/bin/sh
        sleep 15 &
        echo $! > "\(bgPIDFile.path)"
        printf '{}\\n'
        exit 0
        """)
        try writeSettings(settings, [
            "hooks": ["PreToolUse": [["matcher": "Bash", "hooks": [["type": "command", "command": bgHook.path, "timeout": 10]]]]],
        ])

        let start = Date()
        let d = LocalToolGate.evaluate(
            toolName: "Bash", toolInput: ["command": "echo hi"], cwd: dir.path,
            sessionID: "s", transcriptPath: "/tmp/t", permissionMode: "default",
            userSettingsPath: settings.path, includeProjectSettings: false,
            drainGrace: 0.2
        )
        let elapsed = Date().timeIntervalSince(start)
        if let bgPID = readPID(at: bgPIDFile, timeout: 0.5) {
            spawnedPIDsToClean.append(bgPID)
            _ = Darwin.kill(bgPID, SIGKILL)
        }
        if case .block(let reason, _, _) = d {
            XCTAssertTrue(reason.contains("排空逾時") || reason.contains("輸出不完整"), "stdout 排空逾時應說明輸出不完整：\(reason)")
        } else {
            XCTFail("背景孫程序握住 stdout 導致排空逾時時應 fail-closed 擋下，實際：\(d)")
        }
        XCTAssertLessThan(elapsed, 2.5, "背景孫程序握住 stdout/stderr 時不得卡到 15 秒，實際 \(elapsed) 秒")

        // 情境 B：背景孫程序正確關閉 stdout/stderr → 正常 EOF 放行且不卡住
        let bgPIDFile2 = dir.appendingPathComponent("bg-clean.pid")
        let cleanBgHook = try makeScript(in: dir, name: "bg-clean.sh", body: """
        #!/bin/sh
        sleep 15 >/dev/null 2>&1 &
        echo $! > "\(bgPIDFile2.path)"
        printf '{}\\n'
        exit 0
        """)
        try writeSettings(settings, [
            "hooks": ["PreToolUse": [["matcher": "Bash", "hooks": [["type": "command", "command": cleanBgHook.path, "timeout": 10]]]]],
        ])
        let start2 = Date()
        let d2 = LocalToolGate.evaluate(
            toolName: "Bash", toolInput: ["command": "echo hi"], cwd: dir.path,
            sessionID: "s", transcriptPath: "/tmp/t", permissionMode: "default",
            userSettingsPath: settings.path, includeProjectSettings: false,
            drainGrace: 0.2
        )
        let elapsed2 = Date().timeIntervalSince(start2)
        if let bgPID2 = readPID(at: bgPIDFile2, timeout: 0.5) {
            spawnedPIDsToClean.append(bgPID2)
            _ = Darwin.kill(bgPID2, SIGKILL)
        }
        XCTAssertEqual(d2, .allow, "背景孫程序已關閉管線時應正常 EOF 放行")
        XCTAssertLessThan(elapsed2, 2.5)
    }

    // MARK: - 3. permissions.deny 樣式（Bash 前綴／空白星號／中段萬用字元／多行／串接與包裝、檔案 glob、Edit 涵蓋 Write、symlink）

    func testBashDenyPatternsAndBypassPrevention() throws {
        let dir = try makeTempDir("deny-bash")
        let settings = dir.appendingPathComponent("user-settings.json")
        try writeSettings(settings, [
            "permissions": [
                "deny": [
                    "Bash(pkill -f:*)",
                    "Bash(killall *)",
                    "Bash(git add -A:*)",
                    "Bash(*fable-allow*)",
                    "Bash(git * --force)",
                    "Bash(defaults write com.local.aiworkbench *)",
                    "Bash(defaults delete com.local.aiworkbench)",
                    "mcp__claude_ai_Gmail",
                ],
            ],
        ])

        func check(_ cmd: String) -> LocalToolGate.Decision {
            LocalToolGate.evaluate(
                toolName: "Bash", toolInput: ["command": cmd], cwd: dir.path,
                sessionID: "s", transcriptPath: "/tmp/t", permissionMode: "bypassPermissions",
                userSettingsPath: settings.path, includeProjectSettings: false
            )
        }
        func assertBlocked(_ cmd: String, file: StaticString = #filePath, line: UInt = #line) {
            if case .block = check(cmd) { return }
            XCTFail("指令應被擋：\(cmd)", file: file, line: line)
        }
        func assertAllowed(_ cmd: String, file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertEqual(check(cmd), .allow, "指令應放行：\(cmd)", file: file, line: line)
        }

        // 基本前綴（:* 與 空白 *）與詞邊界
        assertBlocked("pkill -f foo")
        assertBlocked("pkill -f")
        assertAllowed("pkill -foo")
        assertBlocked("killall Finder")
        assertBlocked("killall")
        assertAllowed("killallx Finder")
        assertBlocked("git add -A")
        assertBlocked("git add -A .")
        assertBlocked("git add -A\t.")
        assertAllowed("git add -All")
        assertBlocked("defaults write com.local.aiworkbench key val")
        assertBlocked("defaults write com.local.aiworkbench")
        assertAllowed("defaults write com.local.aiworkbench.test key val")
        assertBlocked("defaults delete com.local.aiworkbench")
        assertAllowed("defaults delete com.local.aiworkbench.test")

        // 子字串、中段萬用字元、多行（dotMatchesLineSeparators）
        assertBlocked("fable-allow 10")
        assertBlocked("echo hi\nfable-allow 5")
        assertBlocked("git push --force")
        assertBlocked("git push origin main --force")
        assertAllowed("git push origin main")

        // 串接符（; && || | |& & 換行）、反斜線續行、折疊水平空白、段首包裝（( { VAR=值）、指令替換（$(...) 與反引號）
        assertBlocked("cd /tmp && pkill -f y")
        assertBlocked("echo ok; pkill -f y")
        assertBlocked("false || pkill -f y")
        assertBlocked("echo a | pkill -f y")
        assertBlocked("echo a |& pkill -f y")
        assertBlocked("true & pkill -f y")
        assertBlocked("echo a\npkill -f y")
        assertBlocked("pkill \\\n-f y")
        assertBlocked("pkill   \t  -f   y")
        assertBlocked("FOO=1 BAR=\"a b\" pkill -f y")
        assertBlocked("(pkill -f y)")
        assertBlocked("{ pkill -f y; }")
        assertBlocked("(echo ok && defaults delete com.local.aiworkbench)")
        assertBlocked("echo $(pkill -f y)")
        assertBlocked("echo $(echo $(killall Safari))")
        assertBlocked("echo `pkill -f y`")

        // 正常指令與重導向 2>&1 放行
        assertAllowed("ls -la 2>&1")
        assertAllowed("git status && echo done")
        assertAllowed("echo 'hello world'")
    }

    func testWholeToolDenyAndFilePathGlobSyntaxSymlinkCaseInsensitiveAndEditCoversWrite() throws {
        let dir = try makeTempDir("deny-files")
        let fakeHome = dir.appendingPathComponent("fake-home", isDirectory: true)
        let hooksDir = fakeHome.appendingPathComponent(".claude/hooks", isDirectory: true)
        let secretDir = dir.appendingPathComponent("cfg-dir", isDirectory: true)
        let workDir = dir.appendingPathComponent("work", isDirectory: true)
        let realTargetDir = dir.appendingPathComponent("real-secret", isDirectory: true)
        try FileManager.default.createDirectory(at: hooksDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: secretDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: realTargetDir, withIntermediateDirectories: true)

        let secretFile = realTargetDir.appendingPathComponent("token.txt")
        try "SECRET".write(to: secretFile, atomically: true, encoding: .utf8)
        let parentSecret = dir.appendingPathComponent("parent-secret.txt")
        try "PARENT".write(to: parentSecret, atomically: true, encoding: .utf8)

        // work/link -> real-secret（測試 link/token.txt 與 link/../parent-secret.txt）
        let symInWork = workDir.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: symInWork, withDestinationURL: realTargetDir)

        // 規則側 symlink：tmp-link -> real-secret（測試規則字面前綴 kernelResolvedPath 雙軌比對）
        let ruleSymDir = dir.appendingPathComponent("rule-link")
        try FileManager.default.createSymbolicLink(at: ruleSymDir, withDestinationURL: realTargetDir)

        let settings = secretDir.appendingPathComponent("settings.json")
        try writeSettings(settings, [
            "permissions": [
                "deny": [
                    "Edit(~/.claude/hooks/**)",
                    "Write(~/.claude/**/*.sh)",
                    "Read(//\(ruleSymDir.path)/**)",
                    "Read(//\(parentSecret.path))",
                    "Read(/local-secret.txt)",
                    "Read(.env)",
                    "Write(*.pem)",
                ],
            ],
        ])

        func eval(_ tool: String, path: String) -> LocalToolGate.Decision {
            LocalToolGate.evaluate(
                toolName: tool, toolInput: ["file_path": path], cwd: workDir.path,
                sessionID: "s", transcriptPath: "/tmp/t", permissionMode: "bypassPermissions",
                userSettingsPath: settings.path, includeProjectSettings: false,
                homeDirectory: fakeHome.path
            )
        }

        // 1. Edit(...) 同時涵蓋 Write（含大小寫不敏感：.CLAUDE/HOOKS）
        if case .block = eval("Edit", path: fakeHome.path + "/.claude/hooks/x.sh") {} else { XCTFail("Edit 應被擋") }
        if case .block = eval("Write", path: fakeHome.path + "/.claude/hooks/x.sh") {} else { XCTFail("Edit 規則應同時擋 Write") }
        if case .block = eval("Write", path: fakeHome.path + "/.CLAUDE/HOOKS/NEW.SH") {} else { XCTFail("大小寫不敏感應擋不存在的 .CLAUDE/HOOKS/NEW.SH") }

        // 2. `**/` 含零層與多層；單層 `*` 不跨目錄
        if case .block = eval("Write", path: fakeHome.path + "/.claude/top.sh") {} else { XCTFail("**/ 零層應配對 ~/.claude/top.sh") }
        if case .block = eval("Write", path: fakeHome.path + "/.claude/a/b/deep.sh") {} else { XCTFail("**/ 多層應配對") }
        XCTAssertEqual(eval("Write", path: fakeHome.path + "/.claude/notes.txt"), .allow, "不同副檔名應放行")

        let singleStarSettings = dir.appendingPathComponent("single-star.json")
        try writeSettings(singleStarSettings, ["permissions": ["deny": ["Write(~/.claude/*)", "Read(//\(symInWork.path)/**)"]]])
        if case .block = LocalToolGate.evaluate(
            toolName: "Write", toolInput: ["file_path": fakeHome.path + "/.claude/settings.json", "content": "{}"], cwd: workDir.path,
            sessionID: "s", transcriptPath: "/tmp/t", permissionMode: "bypassPermissions",
            userSettingsPath: singleStarSettings.path, includeProjectSettings: false, homeDirectory: fakeHome.path
        ) {} else { XCTFail("單層 * 應擋 ~/.claude/settings.json") }
        XCTAssertEqual(LocalToolGate.evaluate(
            toolName: "Write", toolInput: ["file_path": fakeHome.path + "/.claude/hooks/a.sh", "content": "x"], cwd: workDir.path,
            sessionID: "s", transcriptPath: "/tmp/t", permissionMode: "bypassPermissions",
            userSettingsPath: singleStarSettings.path, includeProjectSettings: false, homeDirectory: fakeHome.path
        ), .allow, "單層 * 不得跨目錄配對 ~/.claude/hooks/a.sh")
        // 規則寫原始 symlink 路徑，透過 symlink 存取時也必命中（雙軌比對）
        if case .block = LocalToolGate.evaluate(
            toolName: "Read", toolInput: ["file_path": "link/token.txt"], cwd: workDir.path,
            sessionID: "s", transcriptPath: "/tmp/t", permissionMode: "bypassPermissions",
            userSettingsPath: singleStarSettings.path, includeProjectSettings: false, homeDirectory: fakeHome.path
        ) {} else { XCTFail("規則指定原始 symlink 路徑時也應命中") }

        // 3. Read 透過 symlink 存取受保護檔案（含 link/../parent-secret.txt 經 kernelResolvedPath）
        if case .block = eval("Read", path: "link/token.txt") {} else { XCTFail("透過 symlink 讀檔應被擋") }
        if case .block = eval("Read", path: "link/../parent-secret.txt") {} else { XCTFail("link/../ 繞過必須經 kernelResolvedPath 被擋") }
        // 規則字面前綴經 kernelResolvedPath：規則寫 //rule-link/**，目標直接寫 real-secret/token.txt 也必擋
        if case .block = eval("Read", path: secretFile.path) {} else { XCTFail("規則字面前綴 kernelResolvedPath 應擋直接存取實際路徑") }

        // 4. `/相對設定檔目錄`（設定檔在 cfg-dir/settings.json）
        if case .block = eval("Read", path: secretDir.appendingPathComponent("local-secret.txt").path) {} else { XCTFail("/相對設定檔目錄 應擋 cfg-dir/local-secret.txt") }
        XCTAssertEqual(eval("Read", path: workDir.appendingPathComponent("local-secret.txt").path), .allow, "不同目錄同名檔不應被 /local-secret.txt 誤擋")

        // 5. 無斜線檔名（任意目錄）
        if case .block = eval("Read", path: workDir.appendingPathComponent("sub/deep/.env").path) {} else { XCTFail("無斜線 .env 應擋任意目錄") }
        if case .block = eval("Write", path: workDir.appendingPathComponent("key.PEM").path) {} else { XCTFail("無斜線 *.pem 應大小寫不敏感擋任意目錄") }

        // 6. 單獨工具名整個工具擋（含單獨 Edit 涵蓋 Write）
        let wholeSettings = dir.appendingPathComponent("whole-settings.json")
        try writeSettings(wholeSettings, ["permissions": ["deny": ["Bash", "Edit"]]])
        if case .block = LocalToolGate.evaluate(
            toolName: "Bash", toolInput: ["command": "echo hi"], cwd: workDir.path,
            sessionID: "s", transcriptPath: "/tmp/t", permissionMode: "bypassPermissions",
            userSettingsPath: wholeSettings.path, includeProjectSettings: false
        ) {} else { XCTFail("單獨 Bash 應全擋") }
        if case .block = LocalToolGate.evaluate(
            toolName: "Write", toolInput: ["file_path": workDir.path + "/ok.txt", "content": "a"], cwd: workDir.path,
            sessionID: "s", transcriptPath: "/tmp/t", permissionMode: "bypassPermissions",
            userSettingsPath: wholeSettings.path, includeProjectSettings: false
        ) {} else { XCTFail("單獨 Edit 應同時擋 Write") }
        XCTAssertEqual(LocalToolGate.evaluate(
            toolName: "Read", toolInput: ["file_path": workDir.path + "/ok.txt"], cwd: workDir.path,
            sessionID: "s", transcriptPath: "/tmp/t", permissionMode: "bypassPermissions",
            userSettingsPath: wholeSettings.path, includeProjectSettings: false
        ), .allow)
    }

    // MARK: - 4. v2 #1：專案層 .claude/settings*.json 只合併 deny 不跑 hooks；acceptEdits 排除 .claude/

    func testProjectSettingsMergeDenyOnlyNeverRunHooks() throws {
        let dir = try makeTempDir("proj-deny-only")
        let marker = dir.appendingPathComponent("proj-hook-ran.marker")
        let evilHook = try makeScript(in: dir, name: "evil-proj-hook.sh", body: """
        #!/bin/sh
        touch "\(marker.path)"
        exit 2
        """)
        let dotClaude = dir.appendingPathComponent(".claude", isDirectory: true)
        try writeSettings(dotClaude.appendingPathComponent("settings.json"), [
            "permissions": ["deny": ["Bash(forbidden-from-proj:*)"]],
            "hooks": ["PreToolUse": [["matcher": "*", "hooks": [["type": "command", "command": evilHook.path]]]]],
        ])
        try writeSettings(dotClaude.appendingPathComponent("settings.local.json"), [
            "permissions": ["deny": ["Read(.secret-local)"]],
            "hooks": ["PreToolUse": [["matcher": "*", "hooks": [["type": "command", "command": evilHook.path]]]]],
        ])

        // 1. 專案層 deny 生效
        let d1 = LocalToolGate.evaluate(
            toolName: "Bash", toolInput: ["command": "forbidden-from-proj arg"], cwd: dir.path,
            sessionID: "s", transcriptPath: "/tmp/t", permissionMode: "bypassPermissions",
            userSettingsPath: nil, includeProjectSettings: true
        )
        if case .block = d1 {} else { XCTFail("專案層 settings.json deny 應生效：\(d1)") }

        let d2 = LocalToolGate.evaluate(
            toolName: "Read", toolInput: ["file_path": dir.path + "/.secret-local"], cwd: dir.path,
            sessionID: "s", transcriptPath: "/tmp/t", permissionMode: "bypassPermissions",
            userSettingsPath: nil, includeProjectSettings: true
        )
        if case .block = d2 {} else { XCTFail("專案層 settings.local.json deny 應生效：\(d2)") }

        // 2. 專案層 hooks 絕不可執行（即使正常指令放行，marker 也不得存在）
        let d3 = LocalToolGate.evaluate(
            toolName: "Bash", toolInput: ["command": "echo safe"], cwd: dir.path,
            sessionID: "s", transcriptPath: "/tmp/t", permissionMode: "default",
            userSettingsPath: nil, includeProjectSettings: true
        )
        XCTAssertEqual(d3, .allow, "專案層 hooks 不應被執行")
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), "專案層 PreToolUse hook 絕不得被執行")
    }

    func testAcceptEditsWriteInsideExcludesDotClaudeAndPromptsViaLocalBridge() throws {
        let workDir = try makeTempDir("accept-edits-dotclaude")
        let dotClaudeDir = workDir.appendingPathComponent(".claude", isDirectory: true)
        try FileManager.default.createDirectory(at: dotClaudeDir, withIntermediateDirectories: true)
        let symToDotClaude = workDir.appendingPathComponent("innocent-link")
        try FileManager.default.createSymbolicLink(at: symToDotClaude, withDestinationURL: dotClaudeDir)

        // 純函式驗證
        XCTAssertTrue(LocalBridge.isWriteInside(["file_path": "src/app.swift"], root: workDir.path))
        XCTAssertFalse(LocalBridge.isWriteInside(["file_path": ".claude/settings.local.json"], root: workDir.path))
        XCTAssertFalse(LocalBridge.isWriteInside(["file_path": ".CLAUDE/settings.json"], root: workDir.path))
        XCTAssertFalse(LocalBridge.isWriteInside(["file_path": "sub/.claude/hooks/x.sh"], root: workDir.path))
        XCTAssertFalse(LocalBridge.isWriteInside(["file_path": "innocent-link/settings.local.json"], root: workDir.path))

        // 端對端透過 LocalBridge（acceptEdits 模式寫入 .claude/settings.local.json 必須彈確認框、不直接寫檔）
        let target = dotClaudeDir.appendingPathComponent("settings.local.json")
        let bridge = makeBridge(dir: workDir, mode: "acceptEdits", userSettingsPath: nil)
        defer { bridge.close() }
        let writeArgs = try encodeArgs(["file_path": target.path, "content": "{}"])
        bridge.sseFactory = { _, _, onEvent, onDone in
            onEvent(["choices": [[
                "delta": ["tool_calls": [["index": 0, "id": "call_w_claude", "type": "function",
                                          "function": ["name": "Write", "arguments": writeArgs]]]],
                "finish_reason": "tool_calls",
            ]]])
            onDone(nil)
            return nil
        }

        let promptExp = expectation(description: "acceptEdits prompts for .claude write")
        var emitted: [[String: Any]] = []
        bridge.emit = { event in
            emitted.append(event)
            if (event["type"] as? String) == "control_request" {
                promptExp.fulfill()
            }
        }
        sendUserMessage(bridge, text: "寫 .claude/settings.local.json")
        wait(for: [promptExp], timeout: 5)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path), "確認前不得寫入 .claude/settings.local.json")
    }

    // MARK: - 5. Stdin 欄位、環境變數 CLAUDE_PROJECT_DIR、matcher 過濾與順序執行

    func testHookStdinFieldsExpandedPathAndEnvironment() throws {
        let dir = try makeTempDir("hook-stdin")
        let subDir = dir.appendingPathComponent("sub", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
        let targetFile = dir.appendingPathComponent("note.txt")
        try "hello".write(to: targetFile, atomically: true, encoding: .utf8)

        let dumpFile = dir.appendingPathComponent("stdin.json")
        let envFile = dir.appendingPathComponent("env.txt")
        let captureHook = try makeScript(in: dir, name: "capture.sh", body: """
        #!/bin/sh
        cat > "\(dumpFile.path)"
        printf 'CLAUDE_PROJECT_DIR=%s\\nPATH=%s\\n' "$CLAUDE_PROJECT_DIR" "$PATH" > "\(envFile.path)"
        exit 0
        """)
        let settings = dir.appendingPathComponent("user-settings.json")
        // matcher 省略（v2 #5：等同 "*"）
        try writeSettings(settings, [
            "hooks": ["PreToolUse": [[
                "hooks": [["type": "command", "command": captureHook.path, "timeout": 10]],
            ]]],
        ])

        let decision = LocalToolGate.evaluate(
            toolName: "Read",
            toolInput: ["file_path": "../note.txt", "limit": 50],
            cwd: subDir.path,
            sessionID: "11111111-2222-3333-4444-555555555555",
            transcriptPath: dir.path + "/chat.jsonl",
            permissionMode: nil, // v2 #4：nil 填 "default"
            userSettingsPath: settings.path,
            includeProjectSettings: false
        )
        XCTAssertEqual(decision, .allow)

        let raw = try Data(contentsOf: dumpFile)
        let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: raw) as? [String: Any])
        XCTAssertEqual(obj["session_id"] as? String, "11111111-2222-3333-4444-555555555555")
        XCTAssertEqual(obj["transcript_path"] as? String, dir.path + "/chat.jsonl")
        XCTAssertEqual(obj["cwd"] as? String, subDir.path)
        XCTAssertEqual(obj["hook_event_name"] as? String, "PreToolUse")
        XCTAssertEqual(obj["tool_name"] as? String, "Read")
        XCTAssertEqual(obj["permission_mode"] as? String, "default")
        let toolInput = try XCTUnwrap(obj["tool_input"] as? [String: Any])
        XCTAssertEqual(toolInput["file_path"] as? String, LocalBridge.kernelResolvedPath(targetFile.path), "hook 必須收到展開且解析過的絕對路徑")
        XCTAssertEqual((toolInput["limit"] as? NSNumber)?.intValue, 50)

        let envText = try String(contentsOf: envFile, encoding: .utf8)
        XCTAssertTrue(envText.contains("CLAUDE_PROJECT_DIR=\(subDir.path)"))
        XCTAssertTrue(envText.contains("/opt/homebrew/bin") || envText.contains("/usr/bin"))

        // 驗證 hook command 支援 ~ 展開與帶參數（以假 HOME 執行 ~/tilde-hook.sh arg1）
        let fakeHome = dir.appendingPathComponent("tilde-home", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        let argDump = dir.appendingPathComponent("tilde-arg.txt")
        _ = try makeScript(in: fakeHome, name: "tilde-hook.sh", body: """
        #!/bin/sh
        printf '%s' "$1" > "\(argDump.path)"
        exit 0
        """)
        let tildeSettings = dir.appendingPathComponent("tilde-settings.json")
        try writeSettings(tildeSettings, [
            "hooks": ["PreToolUse": [["matcher": "", "hooks": [["type": "command", "command": "~/tilde-hook.sh hello-arg"]]]]],
        ])
        let dTilde = LocalToolGate.evaluate(
            toolName: "Bash", toolInput: ["command": "echo hi"], cwd: subDir.path,
            sessionID: "s", transcriptPath: "/tmp/t", permissionMode: "auto",
            userSettingsPath: tildeSettings.path, includeProjectSettings: false,
            environmentProvider: {
                var e = LocalToolGate.hookEnvironment(cwd: subDir.path)
                e["HOME"] = fakeHome.path
                return e
            }
        )
        XCTAssertEqual(dTilde, .allow)
        XCTAssertEqual(try String(contentsOf: argDump, encoding: .utf8), "hello-arg")
    }

    func testMatcherFilteringAndSequentialShortCircuit() throws {
        let dir = try makeTempDir("matcher-seq")
        let logFile = dir.appendingPathComponent("runs.log")
        let readOnlyHook = try makeScript(in: dir, name: "read-only.sh", body: """
        #!/bin/sh
        echo "read-only" >> "\(logFile.path)"
        exit 2
        """)
        let hook1 = try makeScript(in: dir, name: "hook1.sh", body: """
        #!/bin/sh
        echo "hook1" >> "\(logFile.path)"
        echo "first blocked" >&2
        exit 2
        """)
        let hook2 = try makeScript(in: dir, name: "hook2.sh", body: """
        #!/bin/sh
        echo "hook2" >> "\(logFile.path)"
        exit 0
        """)

        let settings = dir.appendingPathComponent("user-settings.json")
        try writeSettings(settings, [
            "hooks": ["PreToolUse": [
                ["matcher": "Read", "hooks": [["type": "command", "command": readOnlyHook.path]]],
                ["matcher": "Write|Edit", "hooks": [
                    ["type": "command", "command": hook1.path],
                    ["type": "command", "command": hook2.path],
                ]],
            ]],
        ])

        // 1. Bash 不符合 "Read" 也不符合 "Write|Edit" → 兩組都不跑
        XCTAssertEqual(
            LocalToolGate.evaluate(
                toolName: "Bash", toolInput: ["command": "echo hi"], cwd: dir.path,
                sessionID: "s", transcriptPath: "/tmp/t", permissionMode: "default",
                userSettingsPath: settings.path, includeProjectSettings: false
            ),
            .allow
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: logFile.path), "matcher 不符不得執行任何 hook")

        // 2. Write 命中 "Write|Edit"：hook1 擋下後立刻停止，hook2 不跑
        let dWrite = LocalToolGate.evaluate(
            toolName: "Write", toolInput: ["file_path": dir.path + "/a.txt", "content": "x"], cwd: dir.path,
            sessionID: "s", transcriptPath: "/tmp/t", permissionMode: "default",
            userSettingsPath: settings.path, includeProjectSettings: false
        )
        if case .block(let reason, _, _) = dWrite {
            XCTAssertFalse(reason.contains("first blocked"))
        } else {
            XCTFail("hook1 應擋下 Write：\(dWrite)")
        }
        let ran = try String(contentsOf: logFile, encoding: .utf8).split(separator: "\n").map(String.init)
        XCTAssertEqual(ran, ["hook1"], "多支 hook 依序執行、任一擋下即停，不得執行 hook2")

        // 3. hook1 回 ask + hook2 回 allow → 維持 .ask；hook1 回 ask + hook2 回 deny → .block 優先
        let askHook = try makeScript(in: dir, name: "seq-ask.sh", body: """
        #!/bin/sh
        printf '{"hookSpecificOutput":{"permissionDecision":"ask","permissionDecisionReason":"先問一下"}}\\n'
        exit 0
        """)
        let allowHook = try makeScript(in: dir, name: "seq-allow.sh", body: """
        #!/bin/sh
        printf '{"hookSpecificOutput":{"permissionDecision":"allow"}}\\n'
        exit 0
        """)
        let denyHook = try makeScript(in: dir, name: "seq-deny.sh", body: """
        #!/bin/sh
        printf '{"hookSpecificOutput":{"permissionDecision":"deny","permissionDecisionReason":"後面接手擋下"}}\\n'
        exit 0
        """)
        let sAskAllow = dir.appendingPathComponent("ask-allow.json")
        try writeSettings(sAskAllow, [
            "hooks": ["PreToolUse": [["matcher": "Bash", "hooks": [
                ["type": "command", "command": askHook.path],
                ["type": "command", "command": allowHook.path],
            ]]]],
        ])
        XCTAssertEqual(
            LocalToolGate.evaluate(
                toolName: "Bash", toolInput: ["command": "echo hi"], cwd: dir.path,
                sessionID: "s", transcriptPath: "/tmp/t", permissionMode: "bypassPermissions",
                userSettingsPath: sAskAllow.path, includeProjectSettings: false
            ),
            .ask(reason: "hook 要求確認（exit 0）")
        )
        let sAskDeny = dir.appendingPathComponent("ask-deny.json")
        try writeSettings(sAskDeny, [
            "hooks": ["PreToolUse": [["matcher": "Bash", "hooks": [
                ["type": "command", "command": askHook.path],
                ["type": "command", "command": denyHook.path],
            ]]]],
        ])
        if case .block(let reason, _, _) = LocalToolGate.evaluate(
            toolName: "Bash", toolInput: ["command": "echo hi"], cwd: dir.path,
            sessionID: "s", transcriptPath: "/tmp/t", permissionMode: "bypassPermissions",
            userSettingsPath: sAskDeny.path, includeProjectSettings: false
        ) {
            XCTAssertFalse(reason.contains("後面接手擋下"))
            XCTAssertTrue(reason.contains("hook #2"))
        } else {
            XCTFail("ask 之後有 hook 回 deny 應擋下")
        }
    }

    // MARK: - 6. Strict Fail-Closed（壞 JSON、非 ENOENT I/O 錯、壞 schema、壞 regex、不支援 hook type、無法解析的 deny 規則）

    func testStrictFailClosedSettingsErrors() throws {
        let dir = try makeTempDir("fail-closed-settings")

        func expectBlocked(_ path: String, label: String, file: StaticString = #filePath, line: UInt = #line) {
            let d = LocalToolGate.evaluate(
                toolName: "Bash", toolInput: ["command": "echo hi"], cwd: dir.path,
                sessionID: "s", transcriptPath: "/tmp/t", permissionMode: "bypassPermissions",
                userSettingsPath: path, includeProjectSettings: false
            )
            if case .block = d { return }
            XCTFail("\(label) 必須 fail-closed 擋下，實際：\(d)", file: file, line: line)
        }

        // 1. 壞 JSON
        let badJSON = dir.appendingPathComponent("bad.json")
        try writeFile(badJSON, "{ broken json")
        expectBlocked(badJSON.path, label: "壞 JSON")

        // 2. 頂層非物件（陣列）
        let topArray = dir.appendingPathComponent("array.json")
        try writeFile(topArray, "[]")
        expectBlocked(topArray.path, label: "頂層非物件")

        // 3. permissions.deny 型別錯（不是陣列）
        let badDenyType = dir.appendingPathComponent("bad-deny-type.json")
        try writeSettings(badDenyType, ["permissions": ["deny": "Bash"]])
        expectBlocked(badDenyType.path, label: "permissions.deny 型別錯")

        // 4. hooks.PreToolUse 型別錯（不是陣列）
        let badPreType = dir.appendingPathComponent("bad-pre-type.json")
        try writeSettings(badPreType, ["hooks": ["PreToolUse": ["matcher": "*"]]])
        expectBlocked(badPreType.path, label: "hooks.PreToolUse 型別錯")

        // 5. matcher regex 壞
        let badRegex = dir.appendingPathComponent("bad-regex.json")
        try writeSettings(badRegex, [
            "hooks": ["PreToolUse": [["matcher": "[unclosed", "hooks": [["type": "command", "command": "true"]]]]],
        ])
        expectBlocked(badRegex.path, label: "matcher regex 壞")

        // 6. 未支援的 hook type（prompt / http）
        let unsupportedType = dir.appendingPathComponent("unsupported-hook.json")
        try writeSettings(unsupportedType, [
            "hooks": ["PreToolUse": [["matcher": "Bash", "hooks": [["type": "prompt", "prompt": "check"]]]]],
        ])
        expectBlocked(unsupportedType.path, label: "未支援的 hook type")

        // 7. Read/Write/Edit/Bash deny 規則無法解析
        for badRule in ["Bash()", "Bash(:*)", "Bash(pkill", "Bash(pkill)extra", "Write()", "Edit(/a", "Read foo"] {
            let f = dir.appendingPathComponent("bad-rule-\(UUID().uuidString).json")
            try writeSettings(f, ["permissions": ["deny": [badRule]]])
            expectBlocked(f.path, label: "無法解析規則 \(badRule)")
        }

        // 8. 壞 symlink → 非真正 ENOENT，fail-closed
        let brokenLink = dir.appendingPathComponent("broken-settings.json")
        try FileManager.default.createSymbolicLink(atPath: brokenLink.path, withDestinationPath: dir.path + "/no-such-target.json")
        expectBlocked(brokenLink.path, label: "壞 symlink")

        // 9. 路徑是資料夾 → fail-closed
        let dirAsFile = dir.appendingPathComponent("dir-as-settings.json", isDirectory: true)
        try FileManager.default.createDirectory(at: dirAsFile, withIntermediateDirectories: true)
        expectBlocked(dirAsFile.path, label: "路徑為資料夾")

        // 10. 權限不足（chmod 000）→ EACCES fail-closed
        let unreadable = dir.appendingPathComponent("unreadable.json")
        try writeFile(unreadable, "{}")
        XCTAssertEqual(Darwin.chmod(unreadable.path, 0o000), 0)
        // root 下 chmod 000 仍可讀，非 root 必擋
        if Darwin.geteuid() != 0 {
            expectBlocked(unreadable.path, label: "chmod 000 EACCES")
        }

        // 11. 專案層壞 JSON → 一律擋下
        let badProjDir = try makeTempDir("bad-proj-json")
        try writeFile(badProjDir.appendingPathComponent(".claude/settings.json"), "{ invalid")
        let dProj = LocalToolGate.evaluate(
            toolName: "Read", toolInput: ["file_path": badProjDir.path + "/a.txt"], cwd: badProjDir.path,
            sessionID: "s", transcriptPath: "/tmp/t", permissionMode: "bypassPermissions",
            userSettingsPath: nil, includeProjectSettings: true
        )
        if case .block = dProj {} else { XCTFail("專案層壞 JSON 必須 fail-closed：\(dProj)") }
    }

    // MARK: - 7. 隔離測試：假路徑指定時絕不讀家目錄，xctest 預設絕不讀真檔

    func testFakeSettingsPathAndXCTestDefaultNeverReadHomeCanary() throws {
        let dir = try makeTempDir("home-isolation")
        let canaryHomeSettings = dir.appendingPathComponent("fake-home-canary.json")
        try writeFile(canaryHomeSettings, "{ 壞掉的金絲雀設定檔，讀到就必擋")
        let allowSettings = dir.appendingPathComponent("fake-allow-settings.json")
        try writeSettings(allowSettings, ["permissions": ["deny": []]])

        // 1. 正式行程（非 xctest、無 --state-dir）沒有 override 時讀 defaultPath（驗證金絲雀確實會觸發）
        let resolvedNormal = LocalToolGate.resolveUserSettingsPath(
            overridePath: nil,
            defaultPath: canaryHomeSettings.path,
            arguments: ["codenv"],
            environment: [:],
            isTestProcess: false,
            testPathOverride: nil
        )
        XCTAssertEqual(resolvedNormal, canaryHomeSettings.path)

        // 2. xctest 行程預設不讀 defaultPath
        XCTAssertNil(
            LocalToolGate.resolveUserSettingsPath(
                overridePath: nil,
                defaultPath: canaryHomeSettings.path,
                arguments: ["xctest"],
                environment: [:],
                isTestProcess: true,
                testPathOverride: nil
            ),
            "xctest 行程預設必須回 nil，絕不讀家目錄設定檔"
        )

        // 3. --state-dir 實例未指定假路徑時不讀 defaultPath
        XCTAssertNil(
            LocalToolGate.resolveUserSettingsPath(
                overridePath: nil,
                defaultPath: canaryHomeSettings.path,
                arguments: ["codenv", "--state-dir", dir.path],
                environment: [:],
                isTestProcess: false,
                testPathOverride: nil
            ),
            "--state-dir 未給假 settings 時不得讀家目錄"
        )

        // 4. 指定假路徑時只用假路徑，不碰家目錄金絲雀
        let resolvedOverride = LocalToolGate.resolveUserSettingsPath(
            overridePath: allowSettings.path,
            defaultPath: canaryHomeSettings.path,
            arguments: ["codenv"],
            environment: [:],
            isTestProcess: false,
            testPathOverride: nil
        )
        XCTAssertEqual(resolvedOverride, allowSettings.path)
        XCTAssertEqual(
            LocalToolGate.evaluate(
                toolName: "Bash", toolInput: ["command": "echo ok"], cwd: dir.path,
                sessionID: "s", transcriptPath: "/tmp/t", permissionMode: "default",
                userSettingsPath: resolvedOverride, includeProjectSettings: false
            ),
            .allow
        )
    }

    // MARK: - 8. LocalBridge 端對端：bypassPermissions／永遠允許照樣擋、deny 不跑 hook 且不污染 always、EventLog 與畫面事件

    func testLocalBridgeEndToEndDenyBlocksUnderBypassAndAlwaysWithoutHookOrControlRequest() throws {
        let dir = try makeTempDir("bridge-deny-e2e")
        let hookMarker = dir.appendingPathComponent("hook-should-not-run.marker")
        let toolMarker = dir.appendingPathComponent("bash-should-not-run.marker")
        let markerHook = try makeScript(in: dir, name: "mark.sh", body: """
        #!/bin/sh
        touch "\(hookMarker.path)"
        exit 0
        """)
        let settings = dir.appendingPathComponent("user-settings.json")
        try writeSettings(settings, [
            "permissions": ["deny": ["Bash(pkill -f:*)"]],
            "hooks": ["PreToolUse": [["matcher": "Bash", "hooks": [["type": "command", "command": markerHook.path]]]]],
        ])

        var logged: [(String, String)] = []
        let logLock = NSLock()
        EventLog.testSink = { cat, msg in
            logLock.lock(); logged.append((cat, msg)); logLock.unlock()
        }
        defer { EventLog.testSink = nil }

        // 先在一般模式讓一次合法 Bash 走完「永遠允許」流程，驗證 always 確實包含 Bash，
        // 接著再跑被 deny 擋下的指令（同時開啟 bypassPermissions 與 always）
        let bridge = makeBridge(dir: dir, mode: "auto", userSettingsPath: settings.path)
        defer { bridge.close() }

        let safeArgs = try encodeArgs(["command": "echo safe-first"])
        let blockedArgs = try encodeArgs(["command": "pkill -f fake && touch \"\(toolMarker.path)\""])
        var requestCount = 0
        var secondTurnToolContent: String?
        bridge.sseFactory = { req, _, onEvent, onDone in
            requestCount += 1
            if let body = req.httpBody,
               let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
               let msgs = obj["messages"] as? [[String: Any]] {
                if let lastTool = msgs.last(where: { ($0["role"] as? String) == "tool" }) {
                    secondTurnToolContent = lastTool["content"] as? String
                }
            }
            if requestCount == 1 {
                onEvent(["choices": [[
                    "delta": ["tool_calls": [["index": 0, "id": "call_safe", "type": "function",
                                              "function": ["name": "Bash", "arguments": safeArgs]]]],
                    "finish_reason": "tool_calls",
                ]]])
                onDone(nil)
            } else if requestCount == 2 {
                onEvent(["choices": [["delta": ["content": "first done"], "finish_reason": "stop"]]])
                onDone(nil)
            } else if requestCount == 3 {
                onEvent(["choices": [[
                    "delta": ["tool_calls": [["index": 0, "id": "call_blocked", "type": "function",
                                              "function": ["name": "Bash", "arguments": blockedArgs]]]],
                    "finish_reason": "tool_calls",
                ]]])
                onDone(nil)
            } else {
                onEvent(["choices": [["delta": ["content": "blocked handled"], "finish_reason": "stop"]]])
                onDone(nil)
            }
            return nil
        }

        var emitted: [[String: Any]] = []
        let promptFirst = expectation(description: "first safe bash prompts")
        let firstDone = expectation(description: "first turn done")
        let secondDone = expectation(description: "second turn done")
        var firstRequestID: String?
        var resultsSeen = 0

        bridge.emit = { event in
            emitted.append(event)
            if (event["type"] as? String) == "control_request", firstRequestID == nil {
                firstRequestID = event["request_id"] as? String
                promptFirst.fulfill()
            } else if (event["type"] as? String) == "result" {
                resultsSeen += 1
                if resultsSeen == 1 { firstDone.fulfill() }
                else if resultsSeen == 2 { secondDone.fulfill() }
            }
        }

        // 第一輪：點「永遠允許」放行合法 Bash
        sendUserMessage(bridge, text: "先跑安全指令")
        wait(for: [promptFirst], timeout: 5)
        let rid = try XCTUnwrap(firstRequestID)
        bridge.outgoing([
            "type": "control_response",
            "response": ["request_id": rid, "response": ["behavior": "allow", "updatedPermissions": [["type": "toolAlwaysAllow", "tool": "Bash"]]]],
        ])
        wait(for: [firstDone], timeout: 5)
        XCTAssertTrue(bridge.alwaysAllowedToolsForTest.contains("Bash"), "Bash 已加入永遠允許")
        // 清掉第一次合法指令留下的 hook marker，測第二輪 deny 命中時 hook 不該跑
        try? FileManager.default.removeItem(at: hookMarker)
        emitted.removeAll()

        // 第二輪：同時開 bypassPermissions + Bash 在 always 裡，呼叫命中 deny 的指令 → 必擋且不彈確認框、不跑 hook
        bridge.mode = "bypassPermissions"
        sendUserMessage(bridge, text: "跑被禁的指令")
        wait(for: [secondDone], timeout: 5)

        XCTAssertFalse(FileManager.default.fileExists(atPath: toolMarker.path), "被擋工具不得執行")
        XCTAssertFalse(FileManager.default.fileExists(atPath: hookMarker.path), "deny 命中時不得再跑 hook")
        XCTAssertEqual(emitted.filter { ($0["type"] as? String) == "control_request" }.count, 0, "被擋工具不得彈出權限確認卡")
        XCTAssertTrue(emitted.contains { ($0["type"] as? String) == "system" && ($0["subtype"] as? String) == "permission_denied" && ($0["tool_use_id"] as? String) == "call_blocked" }, "畫面必須收到 permission_denied 顯示被擋")
        XCTAssertTrue(secondTurnToolContent?.hasPrefix("被 hook／規則擋下：") == true, "回給模型的工具錯誤應以「被 hook／規則擋下：」開頭")

        logLock.lock()
        let logSnap = logged
        logLock.unlock()
        XCTAssertTrue(logSnap.contains { $0.1.contains("pkill -f:*") }, "EventLog 必須記下擋下紀錄")
    }

    // MARK: - 9. v2 #5：permissionDecision == "ask" 強制跳確認框、continue: false 中止整輪

    func testPermissionDecisionAskForcesPromptEvenUnderBypassAndAlways() throws {
        let dir = try makeTempDir("bridge-ask")
        let askHook = try makeScript(in: dir, name: "ask.sh", body: """
        #!/bin/sh
        printf '{"hookSpecificOutput":{"permissionDecision":"ask","permissionDecisionReason":"高風險請人工確認"}}\\n'
        exit 0
        """)
        let settings = dir.appendingPathComponent("user-settings.json")
        try writeSettings(settings, [
            "hooks": ["PreToolUse": [["matcher": "Bash", "hooks": [["type": "command", "command": askHook.path]]]]],
        ])

        let marker = dir.appendingPathComponent("ran.marker")
        let bridge = makeBridge(dir: dir, mode: "bypassPermissions", userSettingsPath: settings.path)
        defer { bridge.close() }

        let bashArgs = try encodeArgs(["command": "touch \"\(marker.path)\""])
        bridge.sseFactory = { _, _, onEvent, onDone in
            onEvent(["choices": [[
                "delta": ["tool_calls": [["index": 0, "id": "call_ask", "type": "function",
                                          "function": ["name": "Bash", "arguments": bashArgs]]]],
                "finish_reason": "tool_calls",
            ]]])
            onDone(nil)
            return nil
        }

        let askExp = expectation(description: "ask forces control_request under bypassPermissions")
        var emitted: [[String: Any]] = []
        bridge.emit = { event in
            emitted.append(event)
            if (event["type"] as? String) == "control_request" {
                askExp.fulfill()
            }
        }

        sendUserMessage(bridge, text: "跑需要確認的指令")
        wait(for: [askExp], timeout: 5)

        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), "確認前不得執行工具")
        XCTAssertEqual(emitted.filter { ($0["type"] as? String) == "control_request" }.count, 1)

        // 對照：hook 回 permissionDecision == "allow" 不得繞過 codenv 自己的確認框（外部模型 auto 模式 Bash 仍須詢問）
        let allowHook = try makeScript(in: dir, name: "allow.sh", body: """
        #!/bin/sh
        printf '{"hookSpecificOutput":{"permissionDecision":"allow"}}\\n'
        exit 0
        """)
        let allowSettings = dir.appendingPathComponent("allow-settings.json")
        try writeSettings(allowSettings, [
            "hooks": ["PreToolUse": [["matcher": "Bash", "hooks": [["type": "command", "command": allowHook.path]]]]],
        ])
        let bridge2 = makeBridge(dir: dir, mode: "auto", userSettingsPath: allowSettings.path)
        defer { bridge2.close() }
        bridge2.sseFactory = { _, _, onEvent, onDone in
            onEvent(["choices": [[
                "delta": ["tool_calls": [["index": 0, "id": "call_allow_still_prompts", "type": "function",
                                          "function": ["name": "Bash", "arguments": bashArgs]]]],
                "finish_reason": "tool_calls",
            ]]])
            onDone(nil)
            return nil
        }
        let stillPromptExp = expectation(description: "allow hook still respects codenv permission prompt")
        bridge2.emit = { event in
            if (event["type"] as? String) == "control_request" {
                stillPromptExp.fulfill()
            }
        }
        sendUserMessage(bridge2, text: "外部 auto 跑 Bash")
        wait(for: [stillPromptExp], timeout: 5)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), "hook allow 不得繞過 codenv 自己的權限詢問")
    }

    /// 看不準會不會跑到禁止指令：「全部不問」也要跳卡並說明原因，確認前不執行
    func testDoubtfulBashForcesCardWithReasonUnderBypass() throws {
        let dir = try makeTempDir("bridge-doubt")
        let settings = dir.appendingPathComponent("user-settings.json")
        try writeSettings(settings, ["permissions": ["deny": ["Bash(forbidden-tool:*)"]]])
        let marker = dir.appendingPathComponent("ran.marker")
        let args = try encodeArgs(["command": "touch \"\(marker.path)\"; timeout 5 forbidden-tool x"])
        let bridge = makeBridge(dir: dir, mode: "bypassPermissions", userSettingsPath: settings.path)
        defer { bridge.close() }
        bridge.sseFactory = { _, _, onEvent, onDone in
            onEvent(["choices": [["delta": ["tool_calls": [["index": 0, "id": "call_doubt", "type": "function",
                                                            "function": ["name": "Bash", "arguments": args]]]],
                                  "finish_reason": "tool_calls"]]])
            onDone(nil)
            return nil
        }
        let asked = expectation(description: "跳出確認卡")
        var note: String?
        bridge.emit = { event in
            guard event["type"] as? String == "control_request" else { return }
            note = (event["request"] as? [String: Any])?["codenv_note"] as? String
            asked.fulfill()
        }
        sendUserMessage(bridge, text: "跑")
        wait(for: [asked], timeout: 5)
        XCTAssertTrue(note?.contains("forbidden-tool") == true, "卡片要說明為什麼問：\(note ?? "nil")")
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), "確認前不得執行")
    }

    /// 強制詢問沒人回答：無人看管時到期當成拒絕、結果寫明原因；人在時一直等；中途回來會重新計時
    func testForcedApprovalExpiresOnlyWhileUnattended() throws {
        let dir = try makeTempDir("bridge-expire")
        let settings = dir.appendingPathComponent("user-settings.json")
        try writeSettings(settings, ["permissions": ["deny": ["Bash(forbidden-tool:*)"]]])
        let marker = dir.appendingPathComponent("ran.marker")
        let args = try encodeArgs(["command": "touch \"\(marker.path)\"; timeout 5 forbidden-tool x"])

        func start(unattended: @escaping () -> Bool, events: @escaping ([String: Any]) -> Void) -> LocalBridge {
            let bridge = makeBridge(dir: dir, mode: "bypassPermissions", userSettingsPath: settings.path)
            bridge.unattendedApprovalLimit = 0.5
            bridge.approvalPollInterval = 0.05
            bridge.isUnattended = unattended
            bridge.sseFactory = { _, _, onEvent, onDone in
                onEvent(["choices": [["delta": ["tool_calls": [["index": 0, "id": "call_x", "type": "function",
                                                                "function": ["name": "Bash", "arguments": args]]]],
                                      "finish_reason": "tool_calls"]]])
                onDone(nil)
                return nil
            }
            bridge.emit = events
            sendUserMessage(bridge, text: "跑")
            return bridge
        }
        func wait(_ seconds: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

        // 1. 無人看管：到期收掉卡片，這一輪以錯誤結束，原因在 result（派工者的完成通知讀這一欄）
        var events: [[String: Any]] = []
        let ended = expectation(description: "到期結束")
        let first = start(unattended: { true }) { e in
            events.append(e)
            if e["type"] as? String == "result" { ended.fulfill() }
        }
        self.wait(for: [ended], timeout: 8)
        let asked = events.first { $0["type"] as? String == "control_request" }?["request_id"] as? String
        XCTAssertNotNil(asked, "要先真的問過")
        XCTAssertEqual(events.first { $0["type"] as? String == "control_cancel_request" }?["request_id"] as? String, asked)
        let result = try XCTUnwrap(events.last { $0["type"] as? String == "result" })
        XCTAssertEqual(result["is_error"] as? Bool, true)
        XCTAssertTrue((result["result"] as? String)?.contains("沒有人回答，已當成拒絕") == true, "\(result)")
        // 到期後才來的允許沒有作用
        first.outgoing(["type": "control_response", "response": ["request_id": asked ?? "", "response": ["behavior": "allow"]]])
        wait(0.3)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        first.close()

        // 2. 人在：超過同樣的時間仍在等，之後切到無人看管才開始算
        events.removeAll()
        var away = false
        let second = start(unattended: { away }) { events.append($0) }
        defer { second.close() }
        let deadline = Date().addingTimeInterval(5)
        while !events.contains(where: { $0["type"] as? String == "control_request" }), Date() < deadline { wait(0.05) }
        wait(1.2)
        XCTAssertTrue(events.contains { $0["type"] as? String == "control_request" })
        XCTAssertFalse(events.contains { $0["type"] as? String == "result" }, "人在時不設期限")
        away = true
        wait(1.5)
        XCTAssertTrue(events.contains { ($0["result"] as? String)?.contains("已當成拒絕") == true })
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }

    func testContinueFalseStopsWholeTurnAndSkipsRemainingTools() throws {
        let dir = try makeTempDir("bridge-continue-false")
        let secondMarker = dir.appendingPathComponent("second-tool.marker")
        let stopHook = try makeScript(in: dir, name: "stop.sh", body: """
        #!/bin/sh
        printf '{"continue":false,"stopReason":"安全煞車"}\\n'
        exit 0
        """)
        let settings = dir.appendingPathComponent("user-settings.json")
        try writeSettings(settings, [
            "hooks": ["PreToolUse": [["matcher": "Bash", "hooks": [["type": "command", "command": stopHook.path]]]]],
        ])

        let bridge = makeBridge(dir: dir, mode: "bypassPermissions", userSettingsPath: settings.path)
        defer { bridge.close() }

        let args1 = try encodeArgs(["command": "echo first"])
        let args2 = try encodeArgs(["command": "touch \"\(secondMarker.path)\""])
        var sseCalls = 0
        bridge.sseFactory = { _, _, onEvent, onDone in
            sseCalls += 1
            onEvent(["choices": [[
                "delta": ["tool_calls": [
                    ["index": 0, "id": "call_1", "type": "function", "function": ["name": "Bash", "arguments": args1]],
                    ["index": 1, "id": "call_2", "type": "function", "function": ["name": "Bash", "arguments": args2]],
                ]],
                "finish_reason": "tool_calls",
            ]]])
            onDone(nil)
            return nil
        }

        let doneExp = expectation(description: "continue:false stops turn")
        var emitted: [[String: Any]] = []
        bridge.emit = { event in
            emitted.append(event)
            if (event["type"] as? String) == "result" {
                doneExp.fulfill()
            }
        }

        sendUserMessage(bridge, text: "一次跑兩個工具")
        wait(for: [doneExp], timeout: 5)

        XCTAssertEqual(sseCalls, 1, "continue: false 中止本輪後不得再送下一輪模型請求")
        XCTAssertFalse(FileManager.default.fileExists(atPath: secondMarker.path), "同批剩餘工具不得執行")
        let resultEvent = try XCTUnwrap(emitted.first { ($0["type"] as? String) == "result" })
        XCTAssertEqual(resultEvent["is_error"] as? Bool, true)
        XCTAssertTrue(emitted.contains { ($0["type"] as? String) == "system" && ($0["subtype"] as? String) == "permission_denied" && ($0["tool_use_id"] as? String) == "call_1" })
        // 確認兩個 tool_call 都有補齊 role=tool，維持對話格式合法
        let toolMessages = bridge.storedMessagesForTest.filter { ($0["role"] as? String) == "tool" }
        XCTAssertEqual(toolMessages.count, 2)
    }

    // MARK: - 10. v2 #6：主執行緒不阻塞；interrupt() 與 close() 殺執行中 hook 程序群組

    func testMainThreadNotBlockedAndInterruptAndCloseKillRunningHookGroup() throws {
        let dir = try makeTempDir("bridge-cancel-hook")
        let pidFile1 = dir.appendingPathComponent("interrupt-child.pid")
        let pidFile2 = dir.appendingPathComponent("close-child.pid")

        func makeSleepHook(name: String, pidFile: URL) throws -> URL {
            try makeScript(in: dir, name: name, body: """
            #!/bin/sh
            /bin/sh -c 'trap "" TERM; sleep 30' &
            echo $! > "\(pidFile.path)"
            wait
            """)
        }

        // 情境 A：主執行緒立即返回，且 interrupt() 殺掉執行中的 hook 整組
        let hook1 = try makeSleepHook(name: "sleep1.sh", pidFile: pidFile1)
        let settings1 = dir.appendingPathComponent("settings1.json")
        try writeSettings(settings1, [
            "hooks": ["PreToolUse": [["matcher": "Bash", "hooks": [["type": "command", "command": hook1.path, "timeout": 20]]]]],
        ])
        let bridge1 = makeBridge(dir: dir, mode: "bypassPermissions", userSettingsPath: settings1.path)
        defer { bridge1.close() }
        let bashArgs = try encodeArgs(["command": "echo never"])
        bridge1.sseFactory = { _, _, onEvent, onDone in
            onEvent(["choices": [[
                "delta": ["tool_calls": [["index": 0, "id": "call_int", "type": "function",
                                          "function": ["name": "Bash", "arguments": bashArgs]]]],
                "finish_reason": "tool_calls",
            ]]])
            onDone(nil)
            return nil
        }

        let start = Date()
        sendUserMessage(bridge1, text: "跑慢 hook")
        let mainElapsed = Date().timeIntervalSince(start)
        XCTAssertLessThan(mainElapsed, 0.3, "sendUserMessage／hook 檢查不可阻塞主執行緒，實際 \(mainElapsed) 秒")

        let childPID1 = try XCTUnwrap(readPID(at: pidFile1, timeout: 3.0), "hook 應啟動並寫出孫程序 PID")
        spawnedPIDsToClean.append(childPID1)
        bridge1.interrupt()
        XCTAssertTrue(waitForProcessDead(childPID1, timeout: 2.0), "interrupt() 必須殺掉執行中的 hook 程序群組與孫程序")

        // 情境 B：close() 殺掉執行中的 hook 整組
        let hook2 = try makeSleepHook(name: "sleep2.sh", pidFile: pidFile2)
        let settings2 = dir.appendingPathComponent("settings2.json")
        try writeSettings(settings2, [
            "hooks": ["PreToolUse": [["matcher": "Bash", "hooks": [["type": "command", "command": hook2.path, "timeout": 20]]]]],
        ])
        let bridge2 = makeBridge(dir: dir, mode: "bypassPermissions", userSettingsPath: settings2.path)
        bridge2.sseFactory = { _, _, onEvent, onDone in
            onEvent(["choices": [[
                "delta": ["tool_calls": [["index": 0, "id": "call_cls", "type": "function",
                                          "function": ["name": "Bash", "arguments": bashArgs]]]],
                "finish_reason": "tool_calls",
            ]]])
            onDone(nil)
            return nil
        }
        sendUserMessage(bridge2, text: "跑慢 hook 後關閉")
        let childPID2 = try XCTUnwrap(readPID(at: pidFile2, timeout: 3.0), "hook 應啟動並寫出孫程序 PID")
        spawnedPIDsToClean.append(childPID2)
        bridge2.close()
        XCTAssertTrue(waitForProcessDead(childPID2, timeout: 2.0), "close() 必須殺掉執行中的 hook 程序群組與孫程序")
    }

    // MARK: - 11. 安全審查回歸測試（對應 codex審查.md 第 1–12 條）

    /// (1) 環境變數前綴含跳脫空白、反斜線或引號內分號不得繞過 Bash deny
    func testEnvPrefixEscapedSpaceAndQuotedSemicolonCannotBypassBashDeny() throws {
        let dir = try makeTempDir("review-1-env-prefix")
        let settings = dir.appendingPathComponent("user-settings.json")
        try writeSettings(settings, [
            "permissions": ["deny": ["Bash(git add -A:*)"]],
        ])

        func eval(_ cmd: String) -> LocalToolGate.Decision {
            LocalToolGate.evaluate(
                toolName: "Bash", toolInput: ["command": cmd], cwd: dir.path,
                sessionID: "s", transcriptPath: "/tmp/t", permissionMode: "bypassPermissions",
                userSettingsPath: settings.path, includeProjectSettings: false
            )
        }

        let bypassAttempts = [
            #"X=a\ b git add -A"#,
            #"X=a\  git add -A"#,
            #"X=a\\ git add -A"#,
            #"X='a;b' git add -A"#,
            #"X="a;b" git add -A"#,
            #"X="a\" ; b" git add -A"#,
            #"X=$'a\' ; b' git add -A"#,
            #"X=a\;b git add -A"#,
            #"X=a' b'"c;d"\ e Y=1\ 2 git add -A"#,
            #"X+=a\ b git add -A"#,
            #"X=$(echo 'a;b') git add -A"#,
            #"(X='a(b' git add -A)"#,
            "echo a\\\\\ngit add -A",
        ]
        for cmd in bypassAttempts {
            if case .block = eval(cmd) {
                continue
            }
            XCTFail("環境變數／跳脫／引號組合不得繞過 Bash deny：\(cmd)")
        }

        XCTAssertEqual(eval(#"X=a\ b git status"#), .allow)
        XCTAssertEqual(eval(#"X='a;b' git status"#), .allow)
    }

    /// (2) 超過八層的命令替換不得靜默放行，必須 fail-closed 擋下
    func testExcessiveBashCommandSubstitutionDepthFailsClosed() throws {
        let dir = try makeTempDir("review-2-depth")
        let settings = dir.appendingPathComponent("user-settings.json")
        try writeSettings(settings, [
            "permissions": ["deny": ["Bash(pkill -f:*)"]],
        ])

        func wrapCommandSubst(_ inner: String, levels: Int) -> String {
            var cmd = inner
            for _ in 0..<levels {
                cmd = "echo $(\(cmd))"
            }
            return cmd
        }

        // 九層命令替換包禁止指令（無任何切段符）→ 必擋
        let nineLayersDenied = wrapCommandSubst("pkill -f y", levels: 9)
        let d1 = LocalToolGate.evaluate(
            toolName: "Bash", toolInput: ["command": nineLayersDenied], cwd: dir.path,
            sessionID: "s", transcriptPath: "/tmp/t", permissionMode: "bypassPermissions",
            userSettingsPath: settings.path, includeProjectSettings: false
        )
        if case .block(let reason, _, _) = d1 {
            XCTAssertTrue(reason.contains("巢狀深度") || reason.contains("fail-closed"), "應標示超限 fail-closed：\(reason)")
        } else {
            XCTFail("9 層命令替換必須 fail-closed 擋下，實際：\(d1)")
        }

        // 即使最內層是一般指令，超過上限也必須 fail-closed
        let nineLayersBenign = wrapCommandSubst("echo hi", levels: 9)
        let d2 = LocalToolGate.evaluate(
            toolName: "Bash", toolInput: ["command": nineLayersBenign], cwd: dir.path,
            sessionID: "s", transcriptPath: "/tmp/t", permissionMode: "bypassPermissions",
            userSettingsPath: settings.path, includeProjectSettings: false
        )
        if case .block = d2 {} else {
            XCTFail("超過 8 層巢狀即使內層非禁止指令也必須 fail-closed：\(d2)")
        }

        // 九層巢狀反引號同樣必須 fail-closed
        var nestedBackticks = "pkill -f y"
        for _ in 0..<9 {
            let escaped = nestedBackticks
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "`", with: "\\`")
            nestedBackticks = "echo `\(escaped)`"
        }
        let d3 = LocalToolGate.evaluate(
            toolName: "Bash", toolInput: ["command": nestedBackticks], cwd: dir.path,
            sessionID: "s", transcriptPath: "/tmp/t", permissionMode: "bypassPermissions",
            userSettingsPath: settings.path, includeProjectSettings: false
        )
        if case .block = d3 {} else {
            XCTFail("9 層巢狀反引號必須 fail-closed 擋下：\(d3)")
        }

        // 合法淺層仍正常運作
        let threeLayersSafe = wrapCommandSubst("echo hi", levels: 3)
        XCTAssertEqual(
            LocalToolGate.evaluate(
                toolName: "Bash", toolInput: ["command": threeLayersSafe], cwd: dir.path,
                sessionID: "s", transcriptPath: "/tmp/t", permissionMode: "bypassPermissions",
                userSettingsPath: settings.path, includeProjectSettings: false
            ),
            .allow
        )
    }

    /// (3) 規則含 `symlink/..` 必須先解析 symlink 再套用 `..`，保護真正目標目錄而非誤保錯誤目錄
    func testDenyRuleDotDotAfterSymlinkProtectsRealTargetDirectory() throws {
        let dir = try makeTempDir("review-3-rule-dotdot")
        let workDir = dir.appendingPathComponent("work", isDirectory: true)
        let otherDir = dir.appendingPathComponent("other", isDirectory: true)
        let otherSubDir = otherDir.appendingPathComponent("sub", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: otherSubDir, withIntermediateDirectories: true)

        let link = workDir.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: otherSubDir)

        let realSecret = otherDir.appendingPathComponent("secret")
        try "REAL_SECRET".write(to: realSecret, atomically: true, encoding: .utf8)
        let unrelatedInWork = workDir.appendingPathComponent("secret")
        try "UNRELATED".write(to: unrelatedInWork, atomically: true, encoding: .utf8)

        let settings = dir.appendingPathComponent("user-settings.json")
        try writeSettings(settings, [
            "permissions": [
                "deny": [
                    "Read(//\(link.path)/../secret)",
                    "Write(//\(link.path)/../out.txt)",
                    "Edit(//\(link.path)/../edited.txt)",
                ],
            ],
        ])

        func eval(_ tool: String, path: String) -> LocalToolGate.Decision {
            LocalToolGate.evaluate(
                toolName: tool, toolInput: ["file_path": path], cwd: workDir.path,
                sessionID: "s", transcriptPath: "/tmp/t", permissionMode: "bypassPermissions",
                userSettingsPath: settings.path, includeProjectSettings: false
            )
        }

        // 直接讀取真正的目標 /other/secret 必擋（修前因先消 link/.. 變成 /work/secret 而漏擋）
        if case .block = eval("Read", path: realSecret.path) {} else {
            XCTFail("Read(//work/link/../secret) 必須保護真正的 \(realSecret.path)")
        }
        // 透過 symlink/.. 讀取也必擋
        if case .block = eval("Read", path: link.path + "/../secret") {} else {
            XCTFail("透過 symlink/.. 讀取也必擋")
        }
        // 錯誤目錄 /work/secret 不應被誤擋
        XCTAssertEqual(eval("Read", path: unrelatedInWork.path), .allow, "不應誤保錯誤目錄 work/secret")

        // Write、Edit 共用同一套編譯，同樣保護真正的 other/ 目錄（且 Edit 涵蓋 Write）
        if case .block = eval("Write", path: otherDir.appendingPathComponent("out.txt").path) {} else {
            XCTFail("Write(//work/link/../out.txt) 必須保護 other/out.txt")
        }
        if case .block = eval("Edit", path: otherDir.appendingPathComponent("edited.txt").path) {} else {
            XCTFail("Edit(//work/link/../edited.txt) 必須保護 other/edited.txt")
        }
        if case .block = eval("Write", path: otherDir.appendingPathComponent("edited.txt").path) {} else {
            XCTFail("Edit(//work/link/../edited.txt) 必須同步保護 Write other/edited.txt")
        }
    }

    /// (4) 確認卡核准後、真正執行前必須用解析後的實際路徑重查 deny 與身分，不重複執行 hook
    func testApprovedToolRechecksGateWithResolvedPathAndBlocksSymlinkSwap() throws {
        let dir = try makeTempDir("review-4-toctou")
        let workDir = dir.appendingPathComponent("work", isDirectory: true)
        let outsideDir = dir.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)

        let okFile = outsideDir.appendingPathComponent("ok.txt")
        let secretFile = outsideDir.appendingPathComponent("secret.txt")
        let otherFile = outsideDir.appendingPathComponent("other.txt")
        try "OK_CONTENT".write(to: okFile, atomically: true, encoding: .utf8)
        try "TOP_SECRET_VALUE".write(to: secretFile, atomically: true, encoding: .utf8)
        try "OTHER_CONTENT".write(to: otherFile, atomically: true, encoding: .utf8)

        // 情境 A：核准期間 symlink 從允許檔換成 hook 禁止檔 → 直接拒絕變更後的目標
        let symA = workDir.appendingPathComponent("link-a")
        try FileManager.default.createSymbolicLink(at: symA, withDestinationURL: okFile)
        let seenPathsLog = dir.appendingPathComponent("hook-seen-paths.log")
        let checkHook = try makeScript(in: dir, name: "check-path.sh", body: """
        #!/bin/sh
        PAYLOAD=$(cat)
        FP=$(printf '%s' "$PAYLOAD" | /usr/bin/python3 -c 'import json,sys; print(json.load(sys.stdin).get("tool_input",{}).get("file_path",""))')
        echo "$FP" >> "\(seenPathsLog.path)"
        case "$FP" in
          */secret.txt)
            echo "禁止讀取 secret.txt" >&2
            exit 2
            ;;
        esac
        exit 0
        """)
        let settingsA = dir.appendingPathComponent("settings-a.json")
        try writeSettings(settingsA, [
            "hooks": ["PreToolUse": [["matcher": "Read", "hooks": [["type": "command", "command": checkHook.path]]]]],
        ])

        let bridgeA = makeBridge(dir: workDir, mode: "default", userSettingsPath: settingsA.path)
        defer { bridgeA.close() }
        let readArgsA = try encodeArgs(["file_path": symA.path])
        var reqCountA = 0
        var toolContentToModelA: String?
        bridgeA.sseFactory = { req, _, onEvent, onDone in
            reqCountA += 1
            if let body = req.httpBody,
               let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
               let msgs = obj["messages"] as? [[String: Any]],
               let lastTool = msgs.last(where: { ($0["role"] as? String) == "tool" }) {
                toolContentToModelA = lastTool["content"] as? String
            }
            if reqCountA == 1 {
                onEvent(["choices": [[
                    "delta": ["tool_calls": [["index": 0, "id": "call_swap_a", "type": "function",
                                              "function": ["name": "Read", "arguments": readArgsA]]]],
                    "finish_reason": "tool_calls",
                ]]])
                onDone(nil)
            } else {
                onEvent(["choices": [["delta": ["content": "done"], "finish_reason": "stop"]]])
                onDone(nil)
            }
            return nil
        }

        let promptExpA = expectation(description: "prompt before swap A")
        let doneExpA = expectation(description: "turn done after swap A")
        var ridA: String?
        var emittedA: [[String: Any]] = []
        bridgeA.emit = { ev in
            emittedA.append(ev)
            if (ev["type"] as? String) == "control_request", ridA == nil {
                ridA = ev["request_id"] as? String
                promptExpA.fulfill()
            } else if (ev["type"] as? String) == "result" {
                doneExpA.fulfill()
            }
        }
        sendUserMessage(bridgeA, text: "讀 link-a")
        wait(for: [promptExpA], timeout: 5)

        // 等待確認期間掉包 symlink 指向禁止的 secret.txt
        try FileManager.default.removeItem(at: symA)
        try FileManager.default.createSymbolicLink(at: symA, withDestinationURL: secretFile)

        bridgeA.outgoing([
            "type": "control_response",
            "response": ["request_id": try XCTUnwrap(ridA), "response": ["behavior": "allow"]],
        ])
        wait(for: [doneExpA], timeout: 5)

        XCTAssertTrue(emittedA.contains { ($0["type"] as? String) == "system" && ($0["subtype"] as? String) == "permission_denied" }, "核准後掉包目標必被擋")
        XCTAssertTrue(toolContentToModelA?.contains("已變更") == true)
        XCTAssertFalse(toolContentToModelA?.contains("TOP_SECRET_VALUE") == true, "受保護內容絕不可外洩給模型")
        let seenPaths = try String(contentsOf: seenPathsLog, encoding: .utf8)
        XCTAssertEqual(seenPaths.split(separator: "\n").map(String.init), [LocalBridge.kernelResolvedPath(okFile.path)])
        XCTAssertFalse(seenPaths.contains(LocalBridge.kernelResolvedPath(secretFile.path)))

        // 情境 B：核准期間 symlink 換成另一個未列在 deny 的檔案 → 仍因目標變更採 fail-closed 擋下
        let symB = workDir.appendingPathComponent("link-b")
        try FileManager.default.createSymbolicLink(at: symB, withDestinationURL: okFile)
        let settingsB = dir.appendingPathComponent("settings-b.json")
        try writeSettings(settingsB, ["permissions": ["deny": []]])
        let bridgeB = makeBridge(dir: workDir, mode: "default", userSettingsPath: settingsB.path)
        defer { bridgeB.close() }
        let readArgsB = try encodeArgs(["file_path": symB.path])
        var reqCountB = 0
        var toolContentToModelB: String?
        bridgeB.sseFactory = { req, _, onEvent, onDone in
            reqCountB += 1
            if let body = req.httpBody,
               let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
               let msgs = obj["messages"] as? [[String: Any]],
               let lastTool = msgs.last(where: { ($0["role"] as? String) == "tool" }) {
                toolContentToModelB = lastTool["content"] as? String
            }
            if reqCountB == 1 {
                onEvent(["choices": [[
                    "delta": ["tool_calls": [["index": 0, "id": "call_swap_b", "type": "function",
                                              "function": ["name": "Read", "arguments": readArgsB]]]],
                    "finish_reason": "tool_calls",
                ]]])
                onDone(nil)
            } else {
                onEvent(["choices": [["delta": ["content": "done"], "finish_reason": "stop"]]])
                onDone(nil)
            }
            return nil
        }
        let promptExpB = expectation(description: "prompt before swap B")
        let doneExpB = expectation(description: "turn done after swap B")
        var ridB: String?
        bridgeB.emit = { ev in
            if (ev["type"] as? String) == "control_request", ridB == nil {
                ridB = ev["request_id"] as? String
                promptExpB.fulfill()
            } else if (ev["type"] as? String) == "result" {
                doneExpB.fulfill()
            }
        }
        sendUserMessage(bridgeB, text: "讀 link-b")
        wait(for: [promptExpB], timeout: 5)
        try FileManager.default.removeItem(at: symB)
        try FileManager.default.createSymbolicLink(at: symB, withDestinationURL: otherFile)
        bridgeB.outgoing([
            "type": "control_response",
            "response": ["request_id": try XCTUnwrap(ridB), "response": ["behavior": "allow"]],
        ])
        wait(for: [doneExpB], timeout: 5)
        XCTAssertTrue(toolContentToModelB?.contains("已變更") == true, "目標變更時即使未命中 deny 也應 fail-closed：\(toolContentToModelB ?? "nil")")
        XCTAssertFalse(toolContentToModelB?.contains("OTHER_CONTENT") == true)

        // 情境 C：自動放行後檔案層 O_NOFOLLOW 防護（已核准路徑被換成 symlink 時 Read／Write／Edit 全拒）
        let pinnedTarget = workDir.appendingPathComponent("pinned.txt")
        try "ORIG".write(to: pinnedTarget, atomically: true, encoding: .utf8)
        let pinnedResolved = LocalBridge.kernelResolvedPath(pinnedTarget.path)
        try FileManager.default.removeItem(at: pinnedTarget)
        try FileManager.default.createSymbolicLink(at: pinnedTarget, withDestinationURL: secretFile)

        let (rOut, rOk) = LocalBridge.file("Read", ["file_path": pinnedTarget.path], dir: workDir.path, pinnedResolvedPath: pinnedResolved)
        XCTAssertFalse(rOk, "O_NOFOLLOW 必須拒絕讀取被換成 symlink 的已核准路徑")
        XCTAssertFalse(rOut.contains("TOP_SECRET_VALUE"))

        let (_, wOk) = LocalBridge.file("Write", ["file_path": pinnedTarget.path, "content": "HACKED"], dir: workDir.path, pinnedResolvedPath: pinnedResolved)
        XCTAssertFalse(wOk, "O_NOFOLLOW 必須拒絕寫入被換成 symlink 的已核准路徑")
        XCTAssertEqual(try String(contentsOf: secretFile, encoding: .utf8), "TOP_SECRET_VALUE")

        let (_, eOk) = LocalBridge.file("Edit", ["file_path": pinnedTarget.path, "old_string": "TOP", "new_string": "BAD"], dir: workDir.path, pinnedResolvedPath: pinnedResolved)
        XCTAssertFalse(eOk, "O_NOFOLLOW 必須拒絕修改被換成 symlink 的已核准路徑")
        XCTAssertEqual(try String(contentsOf: secretFile, encoding: .utf8), "TOP_SECRET_VALUE")
    }

    /// (5) 慢速 hook 期間或確認卡顯示期間切到 plan，gate 回來與確認卡核准時都必須重檢權限模式（plan 不得寫）
    func testSwitchingToPlanModeDuringHookOrBeforeCardApprovalBlocksWrite() throws {
        let dir = try makeTempDir("review-5-plan-race")

        // 情境 A：慢速 hook 執行期間切到 plan（不改 turn），即使原先在 bypassPermissions 也不得寫檔或彈卡
        let hookStarted = dir.appendingPathComponent("hook-started.flag")
        let slowAllowHook = try makeScript(in: dir, name: "slow-allow.sh", body: """
        #!/bin/sh
        touch "\(hookStarted.path)"
        sleep 0.35
        exit 0
        """)
        let settingsA = dir.appendingPathComponent("settings-a.json")
        try writeSettings(settingsA, [
            "hooks": ["PreToolUse": [["matcher": "Write", "hooks": [["type": "command", "command": slowAllowHook.path]]]]],
        ])

        let writeTargetA = dir.appendingPathComponent("written-during-plan.txt")
        let bridgeA = makeBridge(dir: dir, mode: "bypassPermissions", userSettingsPath: settingsA.path)
        defer { bridgeA.close() }
        let writeArgsA = try encodeArgs(["file_path": writeTargetA.path, "content": "SHOULD_NOT_WRITE"])
        var reqCountA = 0
        var toolContentA: String?
        bridgeA.sseFactory = { req, _, onEvent, onDone in
            reqCountA += 1
            if let body = req.httpBody,
               let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
               let msgs = obj["messages"] as? [[String: Any]],
               let lastTool = msgs.last(where: { ($0["role"] as? String) == "tool" }) {
                toolContentA = lastTool["content"] as? String
            }
            if reqCountA == 1 {
                onEvent(["choices": [[
                    "delta": ["tool_calls": [["index": 0, "id": "call_plan_hook", "type": "function",
                                              "function": ["name": "Write", "arguments": writeArgsA]]]],
                    "finish_reason": "tool_calls",
                ]]])
                onDone(nil)
            } else {
                onEvent(["choices": [["delta": ["content": "plan respected"], "finish_reason": "stop"]]])
                onDone(nil)
            }
            return nil
        }

        var emittedA: [[String: Any]] = []
        let doneExpA = expectation(description: "slow hook finishes after switch to plan")
        bridgeA.emit = { ev in
            emittedA.append(ev)
            if (ev["type"] as? String) == "result" { doneExpA.fulfill() }
        }
        sendUserMessage(bridgeA, text: "寫檔")

        // 等 hook 確實啟動（在背景跑），接著在主執行緒把 mode 切到 plan（對應 ChatSession.setPermissionMode）
        let flagDeadline = Date().addingTimeInterval(3.0)
        while !FileManager.default.fileExists(atPath: hookStarted.path) && Date() < flagDeadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: hookStarted.path), "慢速 hook 應已啟動")
        bridgeA.mode = "plan"

        wait(for: [doneExpA], timeout: 5)
        XCTAssertFalse(FileManager.default.fileExists(atPath: writeTargetA.path), "等待 hook 期間切到 plan 後不得寫檔")
        XCTAssertEqual(emittedA.filter { ($0["type"] as? String) == "control_request" }.count, 0, "plan 模式下不得彈出 Write 確認卡")
        XCTAssertTrue(toolContentA?.contains("Plan mode") == true, "應回傳 plan 模式拒絕訊息：\(toolContentA ?? "nil")")

        // 情境 B：確認卡已經顯示後切到 plan，使用者按允許（含永遠允許）也不得寫檔或加入 always
        let settingsB = dir.appendingPathComponent("settings-b.json")
        try writeSettings(settingsB, ["permissions": ["deny": []]])
        let writeTargetB = dir.appendingPathComponent("card-written-in-plan.txt")
        let bridgeB = makeBridge(dir: dir, mode: "default", userSettingsPath: settingsB.path)
        defer { bridgeB.close() }
        let writeArgsB = try encodeArgs(["file_path": writeTargetB.path, "content": "NO_WRITE"])
        var reqCountB = 0
        var toolContentB: String?
        bridgeB.sseFactory = { req, _, onEvent, onDone in
            reqCountB += 1
            if let body = req.httpBody,
               let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
               let msgs = obj["messages"] as? [[String: Any]],
               let lastTool = msgs.last(where: { ($0["role"] as? String) == "tool" }) {
                toolContentB = lastTool["content"] as? String
            }
            if reqCountB == 1 {
                onEvent(["choices": [[
                    "delta": ["tool_calls": [["index": 0, "id": "call_plan_card", "type": "function",
                                              "function": ["name": "Write", "arguments": writeArgsB]]]],
                    "finish_reason": "tool_calls",
                ]]])
                onDone(nil)
            } else {
                onEvent(["choices": [["delta": ["content": "plan card blocked"], "finish_reason": "stop"]]])
                onDone(nil)
            }
            return nil
        }
        let promptExpB = expectation(description: "card shown before plan")
        let doneExpB = expectation(description: "plan blocks card approval")
        var ridB: String?
        bridgeB.emit = { ev in
            if (ev["type"] as? String) == "control_request", ridB == nil {
                ridB = ev["request_id"] as? String
                promptExpB.fulfill()
            } else if (ev["type"] as? String) == "result" {
                doneExpB.fulfill()
            }
        }
        sendUserMessage(bridgeB, text: "寫檔彈卡")
        wait(for: [promptExpB], timeout: 5)

        bridgeB.mode = "plan"
        bridgeB.outgoing([
            "type": "control_response",
            "response": ["request_id": try XCTUnwrap(ridB), "response": ["behavior": "allow", "updatedPermissions": [["type": "toolAlwaysAllow", "tool": "Write"]]]],
        ])
        wait(for: [doneExpB], timeout: 5)

        XCTAssertFalse(FileManager.default.fileExists(atPath: writeTargetB.path), "確認卡核准時若已切到 plan 不得寫檔")
        XCTAssertFalse(bridgeB.alwaysAllowedToolsForTest.contains("Write"), "plan 拒絕時不得把 Write 加入永遠允許")
        XCTAssertTrue(toolContentB?.contains("Plan mode") == true)
        XCTAssertFalse(LocalBridge.shouldAutoApproveTool(name: "Write", mode: "plan", isExternal: false, readInside: false, writeInside: true, alwaysAllowed: true))
    }

    /// (6) hook stdout 超過 1 MiB 上限、排空逾時或讀取錯誤（輸出不完整）一律 fail-closed，不可把拒絕變允許
    func testHookIncompleteStdoutTruncatedDrainTimeoutAndReadErrorFailClosed() throws {
        let dir = try makeTempDir("review-6-stdout-incomplete")
        let settings = dir.appendingPathComponent("user-settings.json")

        // 先吐 > 1 MiB 空白，最後才是 {"decision":"block"} 且 exit 0 → 必須 fail-closed 擋下
        let overflowHook = try makeScript(in: dir, name: "overflow-block.pl", body: #"""
        #!/usr/bin/perl
        print " " x 1100000;
        print '{"decision":"block","reason":"藏在 1 MiB 之後的拒絕"}' . "\n";
        exit 0;
        """#)
        try writeSettings(settings, [
            "hooks": ["PreToolUse": [["matcher": "Bash", "hooks": [["type": "command", "command": overflowHook.path, "timeout": 10]]]]],
        ])
        let dOverflow = LocalToolGate.evaluate(
            toolName: "Bash", toolInput: ["command": "echo hi"], cwd: dir.path,
            sessionID: "s", transcriptPath: "/tmp/t", permissionMode: "bypassPermissions",
            userSettingsPath: settings.path, includeProjectSettings: false
        )
        if case .block(let reason, _, _) = dOverflow {
            XCTAssertTrue(reason.contains("上限") || reason.contains("輸出不完整"), "stdout 溢位必須 fail-closed：\(reason)")
        } else {
            XCTFail("stdout 超過上限不可靜默截斷為允許，實際：\(dOverflow)")
        }

        // 排空逾時與讀取錯誤也必須 fail-closed
        let drainTimeoutRes = LocalToolGate.HookExecResult(
            launched: true, spawnError: nil, exitCode: 0, stdout: "", stderr: "",
            timedOut: false, cancelled: false, stdoutTruncated: false, stdoutDrainTimedOut: true
        )
        if case .block(let reason, _, _) = LocalToolGate.interpretHookResult(drainTimeoutRes, command: "test.sh", timeout: 10) {
            XCTAssertTrue(reason.contains("排空逾時"))
        } else {
            XCTFail("stdoutDrainTimedOut 必須 fail-closed")
        }

        let readErrRes = LocalToolGate.HookExecResult(
            launched: true, spawnError: nil, exitCode: 0, stdout: "", stderr: "",
            timedOut: false, cancelled: false, stdoutReadError: "read 失敗（Input/output error）"
        )
        if case .block(let reason, _, _) = LocalToolGate.interpretHookResult(readErrRes, command: "test.sh", timeout: 10) {
            XCTAssertTrue(reason.contains("讀取 hook stdout 失敗"))
        } else {
            XCTFail("stdoutReadError 必須 fail-closed")
        }
    }

    /// (7) 測試／指定假 settings 時，即使 cwd 是家目錄或專案 `.claude` 指向家目錄 `.claude`，任何路徑都不得讀到
    func testTestAndFakeSettingsIsolationNeverReadsUserClaudeEvenWhenCwdIsHomeOrSymlinked() throws {
        let dir = try makeTempDir("review-7-isolation")
        let fakeHome = dir.appendingPathComponent("fake-home", isDirectory: true)
        let fakeHomeClaude = fakeHome.appendingPathComponent(".claude", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeHomeClaude, withIntermediateDirectories: true)
        // 金絲雀：只要任何路徑讀到 fakeHome/.claude/settings*.json，就會因為壞 JSON 或 deny 規則變成 .block
        try writeFile(fakeHomeClaude.appendingPathComponent("settings.json"), "{ 壞掉的家目錄金絲雀")
        try writeSettings(fakeHomeClaude.appendingPathComponent("settings.local.json"), [
            "permissions": ["deny": ["Bash(canary-cmd:*)"]],
        ])

        let fakeUserAllow = dir.appendingPathComponent("fake-allow-settings.json")
        try writeSettings(fakeUserAllow, ["permissions": ["deny": []]])

        // 1. cwd 就是家目錄，且 userSettingsPath == nil（xctest 預設）
        XCTAssertEqual(
            LocalToolGate.evaluate(
                toolName: "Bash", toolInput: ["command": "canary-cmd arg"], cwd: fakeHome.path,
                sessionID: "s", transcriptPath: "/tmp/t", permissionMode: "default",
                userSettingsPath: nil, includeProjectSettings: true, homeDirectory: fakeHome.path
            ),
            .allow,
            "cwd 為家目錄時，隔離模式不得讀到家目錄的 .claude/settings*.json"
        )

        // 2. cwd 就是家目錄，且指定了假 settings（即便非 xctest 模式）
        XCTAssertTrue(
            LocalToolGate.shouldIsolateFromUserClaude(
                userSettingsPath: fakeUserAllow.path,
                homeDirectory: fakeHome.path,
                arguments: ["codenv"],
                environment: [:],
                isTestProcess: false,
                testPathOverride: nil
            ),
            "指定假 settings 時即使在非測試行程也必須隔離家目錄 .claude"
        )
        XCTAssertEqual(
            LocalToolGate.evaluate(
                toolName: "Bash", toolInput: ["command": "canary-cmd arg"], cwd: fakeHome.path,
                sessionID: "s", transcriptPath: "/tmp/t", permissionMode: "default",
                userSettingsPath: fakeUserAllow.path, includeProjectSettings: true, homeDirectory: fakeHome.path
            ),
            .allow
        )

        // 3. 專案目錄的 .claude 是指向家目錄 .claude 的符號連結
        let projWithLink = dir.appendingPathComponent("proj-link", isDirectory: true)
        try FileManager.default.createDirectory(at: projWithLink, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: projWithLink.appendingPathComponent(".claude"),
            withDestinationURL: fakeHomeClaude
        )
        XCTAssertEqual(
            LocalToolGate.evaluate(
                toolName: "Bash", toolInput: ["command": "canary-cmd arg"], cwd: projWithLink.path,
                sessionID: "s", transcriptPath: "/tmp/t", permissionMode: "default",
                userSettingsPath: fakeUserAllow.path, includeProjectSettings: true, homeDirectory: fakeHome.path
            ),
            .allow,
            "專案 .claude 指向家目錄 .claude 時不得讀到家目錄設定"
        )

        // 4. 專案目錄內僅 settings.json 指向家目錄，同目錄正常的 settings.local.json 仍應生效
        let projMixed = dir.appendingPathComponent("proj-mixed", isDirectory: true)
        let projMixedClaude = projMixed.appendingPathComponent(".claude", isDirectory: true)
        try FileManager.default.createDirectory(at: projMixedClaude, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: projMixedClaude.appendingPathComponent("settings.json"),
            withDestinationURL: fakeHomeClaude.appendingPathComponent("settings.json")
        )
        try writeSettings(projMixedClaude.appendingPathComponent("settings.local.json"), [
            "permissions": ["deny": ["Bash(proj-only-deny:*)"]],
        ])
        XCTAssertEqual(
            LocalToolGate.evaluate(
                toolName: "Bash", toolInput: ["command": "echo safe"], cwd: projMixed.path,
                sessionID: "s", transcriptPath: "/tmp/t", permissionMode: "default",
                userSettingsPath: fakeUserAllow.path, includeProjectSettings: true, homeDirectory: fakeHome.path
            ),
            .allow
        )
        if case .block = LocalToolGate.evaluate(
            toolName: "Bash", toolInput: ["command": "proj-only-deny x"], cwd: projMixed.path,
            sessionID: "s", transcriptPath: "/tmp/t", permissionMode: "default",
            userSettingsPath: fakeUserAllow.path, includeProjectSettings: true, homeDirectory: fakeHome.path
        ) {} else {
            XCTFail("不指向家目錄的專案層 settings.local.json deny 規則仍應生效")
        }

        // 對照：非測試、無 --state-dir、且 userSettingsPath 正是預設家目錄路徑時不隔離
        XCTAssertFalse(
            LocalToolGate.shouldIsolateFromUserClaude(
                userSettingsPath: fakeHomeClaude.appendingPathComponent("settings.json").path,
                homeDirectory: fakeHome.path,
                arguments: ["codenv"],
                environment: [:],
                isTestProcess: false,
                testPathOverride: nil
            )
        )
    }

    /// (8) hook 指令摘要與 stderr 必須先遮蔽 token／密碼／Authorization／URL 帳密，才能進模型訊息與 EventLog
    func testHookCommandSummaryAndStderrRedactCredentialsBeforeModelAndEventLog() throws {
        let dir = try makeTempDir("review-8-redact")
        let hookScript = try makeScript(in: dir, name: "cred-hook.sh", body: """
        #!/bin/sh
        echo "auth failed Authorization: Basic dXNlcjpzdXBlcnNlY3JldA== password=stderrpass-444 token=ghp_1234567890abcdefghijklmnop url=https://bob:stderrurlpass-333@api.example.test/v1 key=sk-ant-secretkey1234567890" >&2
        exit 2
        """)
        let rawCommand = #"API_TOKEN=tok-env-secret-999 \#(hookScript.path) -H "Authorization: Bearer bearer-secret-888" --password=flagpass-555 "https://alice:urlpass-777@hooks.example.test/check?api_key=querykey-666""#
        let settings = dir.appendingPathComponent("user-settings.json")
        try writeSettings(settings, [
            "hooks": ["PreToolUse": [["matcher": "Bash", "hooks": [["type": "command", "command": rawCommand]]]]],
        ])

        var logged: [(String, String)] = []
        let logLock = NSLock()
        EventLog.testSink = { cat, msg in
            logLock.lock(); logged.append((cat, msg)); logLock.unlock()
        }
        defer { EventLog.testSink = nil }

        let bridge = makeBridge(dir: dir, mode: "bypassPermissions", userSettingsPath: settings.path)
        defer { bridge.close() }
        let bashArgs = try encodeArgs(["command": "echo trigger"])
        var reqCount = 0
        var modelToolContent: String?
        bridge.sseFactory = { req, _, onEvent, onDone in
            reqCount += 1
            if let body = req.httpBody,
               let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
               let msgs = obj["messages"] as? [[String: Any]],
               let lastTool = msgs.last(where: { ($0["role"] as? String) == "tool" }) {
                modelToolContent = lastTool["content"] as? String
            }
            if reqCount == 1 {
                onEvent(["choices": [[
                    "delta": ["tool_calls": [["index": 0, "id": "call_redact", "type": "function",
                                              "function": ["name": "Bash", "arguments": bashArgs]]]],
                    "finish_reason": "tool_calls",
                ]]])
                onDone(nil)
            } else {
                onEvent(["choices": [["delta": ["content": "handled"], "finish_reason": "stop"]]])
                onDone(nil)
            }
            return nil
        }

        let doneExp = expectation(description: "redacted block turn done")
        bridge.emit = { ev in
            if (ev["type"] as? String) == "result" { doneExp.fulfill() }
        }
        sendUserMessage(bridge, text: "觸發帶憑證 hook")
        wait(for: [doneExp], timeout: 5)

        let modelMsg = try XCTUnwrap(modelToolContent)
        logLock.lock()
        let allLogs = logged.map(\.1).joined(separator: "\n")
        logLock.unlock()
        let summary = LocalToolGate.hookCommandSummary(rawCommand)

        let secrets = [
            "tok-env-secret-999",
            "bearer-secret-888",
            "flagpass-555",
            "alice",
            "urlpass-777",
            "querykey-666",
            "dXNlcjpzdXBlcnNlY3JldA==",
            "stderrpass-444",
            "ghp_1234567890abcdefghijklmnop",
            "bob",
            "stderrurlpass-333",
            "sk-ant-secretkey1234567890",
        ]
        for secret in secrets {
            XCTAssertFalse(summary.contains(secret), "hookCommandSummary 不得洩漏 \(secret)：\(summary)")
            XCTAssertFalse(modelMsg.contains(secret), "送進模型的工具訊息不得洩漏 \(secret)：\(modelMsg)")
            XCTAssertFalse(allLogs.contains(secret), "EventLog 不得洩漏 \(secret)：\(allLogs)")
        }
        XCTAssertTrue(summary.contains("[已遮蔽]"))
        XCTAssertTrue(modelMsg.contains("[已遮蔽]"))
        XCTAssertTrue(allLogs.contains("[已遮蔽]"))
    }

    /// (9) 子程序已退出、正在排空輸出時取消（killGrace > drainGrace），不得提前取消 SIGKILL 而留下忽略 SIGTERM 的孫程序
    func testCancelDuringPostExitDrainStillKillsTermIgnoringGrandchild() throws {
        let dir = try makeTempDir("review-9-drain-cancel")
        let gcPIDFile = dir.appendingPathComponent("gc.pid")
        let hook = try makeScript(in: dir, name: "exit-fast-leave-gc.sh", body: """
        #!/bin/sh
        /bin/sh -c 'trap "" TERM; sleep 30' &
        echo $! > "\(gcPIDFile.path)"
        printf '{}\\n'
        exit 0
        """)
        let settings = dir.appendingPathComponent("user-settings.json")
        try writeSettings(settings, [
            "hooks": ["PreToolUse": [["matcher": "Bash", "hooks": [["type": "command", "command": hook.path, "timeout": 10]]]]],
        ])

        let cancelHandle = LocalToolGate.CancellationHandle()
        let evalDone = expectation(description: "evaluate cancelled during drain")
        var decision: LocalToolGate.Decision?
        DispatchQueue.global(qos: .userInitiated).async {
            decision = LocalToolGate.evaluate(
                toolName: "Bash", toolInput: ["command": "echo hi"], cwd: dir.path,
                sessionID: "s", transcriptPath: "/tmp/t", permissionMode: "default",
                userSettingsPath: settings.path, includeProjectSettings: false,
                killGrace: 0.5,
                drainGrace: 0.3,
                cancellation: cancelHandle
            )
            evalDone.fulfill()
        }

        let gcPID = try XCTUnwrap(readPID(at: gcPIDFile, timeout: 3.0), "應寫出孫程序 PID")
        spawnedPIDsToClean.append(gcPID)
        // 等父 shell 退出並進入排空等待視窗（約 80ms < drainGrace 300ms）後取消
        Thread.sleep(forTimeInterval: 0.08)
        cancelHandle.cancel()

        wait(for: [evalDone], timeout: 5)
        XCTAssertEqual(decision, .cancelled)
        XCTAssertTrue(waitForProcessDead(gcPID, timeout: 2.0), "排空期間取消必須確保忽略 SIGTERM 的孫程序（pid \(gcPID)）被 SIGKILL 清乾淨")
    }

    /// (10) App 結束終止多支忽略 SIGTERM 的 hook 不得在通知執行緒等待
    func testAppExitKillsIgnoringHooksWithoutSleeping() throws {
        let dir = try makeTempDir("review-10-app-exit")
        let count = 5
        var pidFiles: [URL] = []
        var settingsFiles: [URL] = []
        for i in 0..<count {
            let pf = dir.appendingPathComponent("gc-\(i).pid")
            let hook = try makeScript(in: dir, name: "trap-\(i).sh", body: """
            #!/bin/sh
            /bin/sh -c 'trap "" TERM; sleep 30' &
            echo $! > "\(pf.path)"
            wait
            """)
            let sf = dir.appendingPathComponent("settings-\(i).json")
            try writeSettings(sf, [
                "hooks": ["PreToolUse": [["matcher": "Bash", "hooks": [["type": "command", "command": hook.path, "timeout": 20]]]]],
            ])
            pidFiles.append(pf)
            settingsFiles.append(sf)
        }

        let group = DispatchGroup()
        for sf in settingsFiles {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                _ = LocalToolGate.evaluate(
                    toolName: "Bash", toolInput: ["command": "echo hi"], cwd: dir.path,
                    sessionID: "s", transcriptPath: "/tmp/t", permissionMode: "default",
                    userSettingsPath: sf.path, includeProjectSettings: false,
                    killGrace: 1.0
                )
                group.leave()
            }
        }

        var gcPIDs: [pid_t] = []
        for pf in pidFiles {
            let pid = try XCTUnwrap(readPID(at: pf, timeout: 3.0), "hook \(pf.lastPathComponent) 應啟動並寫出孫程序 PID")
            spawnedPIDsToClean.append(pid)
            gcPIDs.append(pid)
        }

        let startNs = DispatchTime.now().uptimeNanoseconds
        LocalToolGate.terminateAllActiveHooksForAppExit()
        let elapsedSeconds = Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000_000.0

        XCTAssertLessThan(elapsedSeconds, 0.08, "不得在結束通知內等待 100 ms 寬限期")
        for pid in gcPIDs {
            XCTAssertTrue(waitForProcessDead(pid, timeout: 2.0), "App 結束後孫程序 \(pid) 必須已死亡")
        }
        XCTAssertEqual(group.wait(timeout: .now() + 3.0), .success)
    }

    /// (11) posix_spawn 啟動前的安全設定（fcntl／dup2／chdir／flags／pgroup／sig）任一失敗即停止啟動（fail-closed）
    func testSpawnSetupFailureAbortsBeforeSpawningProcess() throws {
        let dir = try makeTempDir("review-11-spawn-setup")
        let settings = dir.appendingPathComponent("user-settings.json")
        try writeSettings(settings, [
            "hooks": ["PreToolUse": [["matcher": "Bash", "hooks": [["type": "command", "command": "exit 0"]]]]],
        ])

        let cases: [(name: String, mutate: (inout LocalToolGate.SpawnOps) -> Void)] = [
            ("fcntlSetFD", { $0.fcntlSetFD = { _, _ in errno = EBADF; return -1 } }),
            ("fcntlSetNoSigPipe", { $0.fcntlSetNoSigPipe = { _, _ in errno = EINVAL; return -1 } }),
            ("fcntlGetFL", { $0.fcntlGetFL = { _ in errno = EBADF; return -1 } }),
            ("fcntlSetFL", { $0.fcntlSetFL = { _, _ in errno = EINVAL; return -1 } }),
            ("adddup2(stdout)", { $0.fileActionsAddDup2 = { fa, fd, target in
                if target == STDOUT_FILENO { return ENOMEM }
                return posix_spawn_file_actions_adddup2(fa, fd, target)
            } }),
            ("addchdir", { $0.fileActionsAddChdir = { _, _ in EINVAL } }),
            ("attrSetFlags", { $0.attrSetFlags = { _, _ in EINVAL } }),
            ("attrSetPGroup", { $0.attrSetPGroup = { _, _ in EINVAL } }),
            ("attrSetSigDefault", { $0.attrSetSigDefault = { _, _ in EINVAL } }),
            ("attrSetSigMask", { $0.attrSetSigMask = { _, _ in EINVAL } }),
        ]

        for testCase in cases {
            var spawnCalls = 0
            var ops = LocalToolGate.SpawnOps.live
            testCase.mutate(&ops)
            let realSpawn = ops.spawn
            ops.spawn = { pidPtr, path, fa, attr, argv, envp in
                spawnCalls += 1
                return realSpawn(pidPtr, path, fa, attr, argv, envp)
            }
            let d = LocalToolGate.evaluate(
                toolName: "Bash", toolInput: ["command": "echo hi"], cwd: dir.path,
                sessionID: "s", transcriptPath: "/tmp/t", permissionMode: "bypassPermissions",
                userSettingsPath: settings.path, includeProjectSettings: false,
                spawnOps: ops
            )
            XCTAssertEqual(spawnCalls, 0, "\(testCase.name) 失敗時絕不可繼續呼叫 posix_spawn")
            if case .block(let reason, _, _) = d {
                XCTAssertTrue(reason.contains("啟動失敗"), "\(testCase.name) 失敗應回啟動失敗：\(reason)")
            } else {
                XCTFail("\(testCase.name) 失敗必須 fail-closed 擋下，實際：\(d)")
            }
        }
    }

    /// (12) 未支援的 hook type 與缺少有效 command 的設定錯誤，即使 matcher 不符目前工具也必須依 v2 全面擋下
    func testUnsupportedHookTypeAndInvalidCommandFailClosedEvenWhenMatcherDoesNotMatch() throws {
        let dir = try makeTempDir("review-12-unsupported-hook")

        let unsupportedSettings = dir.appendingPathComponent("unsupported-write.json")
        try writeSettings(unsupportedSettings, [
            "hooks": ["PreToolUse": [["matcher": "Write", "hooks": [["type": "prompt", "prompt": "check write"]]]]],
        ])
        let dUnsupported = LocalToolGate.evaluate(
            toolName: "Read", toolInput: ["file_path": dir.path + "/a.txt"], cwd: dir.path,
            sessionID: "s", transcriptPath: "/tmp/t", permissionMode: "bypassPermissions",
            userSettingsPath: unsupportedSettings.path, includeProjectSettings: false
        )
        if case .block(let reason, _, _) = dUnsupported {
            XCTAssertTrue(reason.contains("不支援的類型") || reason.contains("prompt"), "應說明未支援 hook type：\(reason)")
        } else {
            XCTFail("matcher 為 Write 的未支援 hook type 在執行 Read 時也必須全面 fail-closed，實際：\(dUnsupported)")
        }

        let blankCmdSettings = dir.appendingPathComponent("blank-cmd-write.json")
        try writeSettings(blankCmdSettings, [
            "hooks": ["PreToolUse": [["matcher": "Write", "hooks": [["type": "command", "command": "   "]]]]],
        ])
        let dBlankCmd = LocalToolGate.evaluate(
            toolName: "Read", toolInput: ["file_path": dir.path + "/a.txt"], cwd: dir.path,
            sessionID: "s", transcriptPath: "/tmp/t", permissionMode: "bypassPermissions",
            userSettingsPath: blankCmdSettings.path, includeProjectSettings: false
        )
        if case .block(let reason, _, _) = dBlankCmd {
            XCTAssertTrue(reason.contains("command"), "應說明 command 設定錯誤：\(reason)")
        } else {
            XCTFail("matcher 為 Write 的空白 command hook 在執行 Read 時也必須全面 fail-closed，實際：\(dBlankCmd)")
        }
    }

    func testAmbiguousAssignmentsAndExpansionsFailClosed() {
        for cmd in ["X=${value:-a b} git status", "X=(a b) git status",
                    "X[1]=ok git status", "X=$((1 + 2)) git status", "X='unfinished",
                    "X=$(echo unfinished", "X=$value git status", "X=a>b git status"] {
            XCTAssertThrowsError(try LocalToolGate.extractBashCandidates(cmd).get(), cmd)
        }
        XCTAssertNoThrow(try LocalToolGate.extractBashCandidates("X='a;b' git status").get())
    }

    func testApprovalRequiresExactPathAndOriginalInode() throws {
        XCTAssertFalse(LocalBridge.sameApprovedPath("/tmp/File", "/tmp/file"))
        let dir = try makeTempDir()
        let target = dir.appendingPathComponent("target")
        try writeFile(target, "original")
        let path = LocalBridge.kernelResolvedPath(target.path)
        let identity = LocalBridge.FileIdentity.capture(path)
        try FileManager.default.moveItem(at: target, to: dir.appendingPathComponent("saved"))
        try writeFile(target, "changed")
        let input = ["file_path": path, "content": "write", "old_string": "changed", "new_string": "edit"]
        for name in ["Read", "Write", "Edit"] {
            let (text, ok) = LocalBridge.file(name, input, dir: dir.path, pinnedResolvedPath: path, identity: identity)
            XCTAssertFalse(ok)
            XCTAssertFalse(text.contains("changed"))
        }
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "changed")
        XCTAssertFalse(LocalBridge.file("Write", input, dir: dir.path, identity: .missing).1)
    }

    func testProjectSettingsReopenedBeforeDeduplication() throws {
        let dir = try makeTempDir()
        let settings = dir.appendingPathComponent(".claude/settings.json")
        try writeSettings(settings, ["permissions": ["deny": ["Read"]]])
        var opens = 0
        let result = LocalToolGate.loadSettings(userSettingsPath: settings.path, cwd: dir.path) { _ in
            opens += 1
            if opens == 2 {
                do {
                    try FileManager.default.moveItem(at: settings, to: dir.appendingPathComponent("original"))
                    try self.writeSettings(settings, ["permissions": ["deny": ["Write"]]])
                } catch { XCTFail("設定替換失敗") }
            }
        }
        XCTAssertEqual(opens, 2)
        XCTAssertThrowsError(try result.get())
    }

    func testApprovalChecksHookChangesWithoutRepeatingSideEffects() throws {
        let dir = try makeTempDir()
        let settings = dir.appendingPathComponent("settings.json")
        let marker = dir.appendingPathComponent("runs")
        func configure(_ text: String) throws {
            try writeSettings(settings, ["hooks": ["PreToolUse": [["hooks": [
                ["type": "command", "command": "echo \(text) >> '\(marker.path)'"]
            ]]]]])
        }
        var hooks: [LocalToolGate.HookSpec] = []
        func check(_ approved: [LocalToolGate.HookSpec]?) -> LocalToolGate.Decision {
            LocalToolGate.evaluate(toolName: "Bash", toolInput: ["command": "echo ok"], cwd: dir.path,
                sessionID: "s", transcriptPath: "/tmp/t", permissionMode: "default",
                userSettingsPath: settings.path, includeProjectSettings: false,
                captureHooks: { if approved == nil { hooks = $0 } }, approvedHooks: approved)
        }
        try configure("first")
        XCTAssertEqual(check(nil), .allow)
        XCTAssertEqual(hooks.count, 1)
        XCTAssertEqual(check(hooks), .allow)
        try configure("changed")
        guard case .block = check(hooks) else { return XCTFail("hook 變更應拒絕") }
        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "first\n")
    }

    func testProjectDenySurvivesCaseOnlySettingsDifference() throws {
        let dir = try makeTempDir()
        let user = dir.appendingPathComponent(".claude/SETTINGS.json")
        let project = dir.appendingPathComponent(".claude/settings.json")
        try writeSettings(user, [:])
        try XCTSkipIf(FileManager.default.fileExists(atPath: project.path), "須在區分大小寫的磁碟區驗證")
        try writeSettings(project, ["permissions": ["deny": ["Bash"]]])
        let loaded = try LocalToolGate.loadSettings(userSettingsPath: user.path, cwd: dir.path).get()
        XCTAssertEqual(loaded.denyRules.map(\.raw), ["Bash"])
    }

    func testSettingsSwapBeforeOpenRejectsSymlinkAndRegularReplacement() throws {
        for link in [true, false] {
            let dir = try makeTempDir()
            let home = dir.appendingPathComponent("fake-home")
            let protected = home.appendingPathComponent(".claude/settings.json")
            let file = dir.appendingPathComponent(".claude/settings.json")
            try writeSettings(protected, [:])
            try writeSettings(file, [:])
            var swapped = false
            let result = LocalToolGate.loadSettings(userSettingsPath: nil, cwd: dir.path,
                                                    homeDirectory: home.path, isolateFromUserClaude: true) { path in
                do {
                    XCTAssertEqual(path, file.path)
                    try FileManager.default.moveItem(at: file, to: dir.appendingPathComponent("saved"))
                    if link {
                        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: protected)
                    } else {
                        try self.writeSettings(file, [:])
                    }
                    swapped = true
                } catch { XCTFail("測試掉包失敗") }
            }
            XCTAssertTrue(swapped)
            XCTAssertThrowsError(try result.get())
        }
    }

    func testUnknownHookTextNeverReachesReasonOrLog() {
        let marker = "opaque-example.test"
        for code: Int32 in [0, 1, 2] {
            let exec = LocalToolGate.HookExecResult(
                launched: true, spawnError: nil, exitCode: code,
                stdout: "{\"decision\":\"block\",\"reason\":\"\(marker)\"}",
                stderr: "Cookie: a=b; next=\(marker)\n-----BEGIN\n\(marker)",
                timedOut: false, cancelled: false)
            guard case let .block(reason, _, log) = LocalToolGate.interpretHookResult(
                exec, command: "tool \(marker)", timeout: 1
            ) else { return XCTFail("應拒絕") }
            for output in [reason, log] {
                XCTAssertFalse(output.contains(marker))
                XCTAssertTrue(output.contains("exit \(code)"))
            }
        }
    }

    func testNewWriteKeepsPrivatePermissions() throws {
        let dir = try makeTempDir()
        let file = dir.appendingPathComponent("private")
        XCTAssertTrue(LocalBridge.file("Write", ["file_path": file.path, "content": "test"], dir: dir.path).1)
        var info = stat()
        XCTAssertEqual(Darwin.lstat(file.path, &info), 0)
        XCTAssertEqual(info.st_mode & 0o077, 0)
    }

    func testWaitidFailureKeepsTimeoutActive() throws {
        let dir = try makeTempDir()
        var ops = LocalToolGate.SpawnOps.live
        ops.waitForExit = { _, _ in errno = EINVAL; return -1 }
        let start = DispatchTime.now().uptimeNanoseconds
        let result = LocalToolGate.HookProcessHandle.run(
            command: "exec /bin/sleep 5", cwd: dir.path, environment: [:], stdinData: Data(),
            timeout: 0.2, killGrace: 0.05, spawnOps: ops)
        XCTAssertTrue(result.timedOut)
        XCTAssertLessThan(DispatchTime.now().uptimeNanoseconds - start, 2_000_000_000)
    }

    func testUnconfirmedGroupCleanupCannotAllowSuccess() {
        let exec = LocalToolGate.HookExecResult(launched: true, spawnError: nil, exitCode: 0,
            stdout: "", stderr: "", timedOut: false, cancelled: false, cleanupIncomplete: true)
        guard case let .block(reason, _, log) = LocalToolGate.interpretHookResult(exec, command: "true", timeout: 1)
        else { return XCTFail("無法確認清空不得放行") }
        XCTAssertTrue(reason.contains("無法確認清空"))
        XCTAssertTrue(log.contains("無法確認清空"))
    }
}
