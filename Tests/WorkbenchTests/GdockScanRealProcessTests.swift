import XCTest
import Darwin
@testable import Workbench

final class GdockScanRealProcessTests: XCTestCase {
    private var tempDir: URL!
    private var trackedProcesses: [Process] = []
    private var trackedPIDs: [Int32] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gdock-real-proc-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDir = dir
        trackedProcesses = []
        trackedPIDs = []
    }

    override func tearDownWithError() throws {
        cleanupTrackedProcessesAndVerifyGone()
        if let dir = tempDir {
            try? FileManager.default.removeItem(at: dir)
            tempDir = nil
        }
        try super.tearDownWithError()
    }

    private func createSleepScript(named name: String) throws -> URL {
        let url = tempDir.appendingPathComponent(name)
        let body = """
        #!/usr/bin/env python3
        import os
        import time

        pid_file = os.environ.get("TEST_PID_FILE")
        if pid_file:
            tmp = pid_file + ".tmp"
            with open(tmp, "w") as f:
                f.write(str(os.getpid()))
            os.replace(tmp, pid_file)

        time.sleep(60)
        """
        try body.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    private func trackPID(_ pid: Int32) {
        guard pid > 1, pid != getpid(), !trackedPIDs.contains(pid) else { return }
        trackedPIDs.append(pid)
    }

    private func procInfo(of pid: Int32) -> (ppid: Int32, comm: String)? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var k = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, 4, &k, &size, nil, 0) == 0, size > 0, k.kp_proc.p_pid == pid else { return nil }
        var comm = k.kp_proc.p_comm
        let name = withUnsafeBytes(of: &comm) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
        return (ppid: k.kp_eproc.e_ppid, comm: name)
    }

    private func findUnusedFakePID(excluding: Set<Int32> = []) -> Int32 {
        let start = max(getpid() + 1, 50_000)
        for offset in Int32(0)..<Int32(40_000) {
            let candidate = start + offset
            guard candidate > 1, !excluding.contains(candidate) else { continue }
            if kill(candidate, 0) != 0 && errno == ESRCH && ProcessScan.startTime(of: candidate) == nil {
                return candidate
            }
        }
        return 98_765
    }

    private func poll<T>(timeout: TimeInterval = 5.0, interval: TimeInterval = 0.05, _ check: () -> T?) -> T? {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if let value = check() { return value }
            if Date() >= deadline { return nil }
            Thread.sleep(forTimeInterval: interval)
        }
    }

    private func readPIDFile(_ url: URL, timeout: TimeInterval = 5.0) -> Int32? {
        poll(timeout: timeout) {
            guard let raw = try? String(contentsOf: url, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
                  let pid = Int32(raw), pid > 1 else { return nil }
            return pid
        }
    }

    private func reapChildIfPossible(_ pid: Int32) {
        var status: Int32 = 0
        _ = waitpid(pid, &status, WNOHANG)
    }

    private func cleanupTrackedProcessesAndVerifyGone() {
        let procs = trackedProcesses
        let pids = trackedPIDs
        trackedProcesses = []
        trackedPIDs = []

        for p in procs where p.isRunning {
            p.terminate()
        }
        for pid in pids {
            _ = kill(pid, SIGTERM)
        }

        let termDeadline = Date().addingTimeInterval(1.0)
        while Date() < termDeadline {
            for pid in pids { reapChildIfPossible(pid) }
            if pids.allSatisfy({ ProcessScan.startTime(of: $0) == nil }) { break }
            Thread.sleep(forTimeInterval: 0.03)
        }

        let stillAlive = pids.filter { ProcessScan.startTime(of: $0) != nil }
        for pid in stillAlive {
            _ = kill(pid, SIGKILL)
        }
        if !stillAlive.isEmpty {
            let killDeadline = Date().addingTimeInterval(1.0)
            while Date() < killDeadline {
                for pid in stillAlive { reapChildIfPossible(pid) }
                if stillAlive.allSatisfy({ ProcessScan.startTime(of: $0) == nil }) { break }
                Thread.sleep(forTimeInterval: 0.03)
            }
        }

        for p in procs {
            if p.isRunning {
                _ = kill(p.processIdentifier, SIGKILL)
            }
            p.waitUntilExit()
        }
        for pid in pids {
            reapChildIfPossible(pid)
            XCTAssertNil(ProcessScan.startTime(of: pid), "測試結束後不得殘留子程序 pid=\(pid)")
        }
    }

    func testScanDetectsRealGdockProcessUnderClaudeParent() throws {
        let script = try createSleepScript(named: "gdock")
        let pidFile = tempDir.appendingPathComponent("direct.pid")
        let selfPID = getpid()

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        proc.arguments = ["python3", script.path, "--timeout", "5", "測試題目"]
        var env = ProcessInfo.processInfo.environment
        env["CLAUDE_PID"] = String(selfPID)
        env["TEST_PID_FILE"] = pidFile.path
        proc.environment = env
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice

        addTeardownBlock { [weak self] in
            self?.cleanupTrackedProcessesAndVerifyGone()
        }

        try proc.run()
        trackedProcesses.append(proc)
        trackPID(proc.processIdentifier)

        let childPID = try XCTUnwrap(readPIDFile(pidFile, timeout: 5.0), "子程序應在 5 秒內啟動並寫入 pid")
        trackPID(childPID)

        let info = try XCTUnwrap(procInfo(of: childPID), "應可讀取子程序 kinfo_proc")
        print("[GdockScanRealProcessTests] direct pid=\(childPID) ppid=\(info.ppid) comm=\(info.comm)")
        XCTAssertEqual(childPID, proc.processIdentifier)
        XCTAssertEqual(info.ppid, selfPID)

        let hit: ScannedProcess? = poll(timeout: 5.0) {
            ProcessScan.scan(claudePIDs: [selfPID])[selfPID]?.first(where: { $0.pid == childPID })
        }
        let matched = try XCTUnwrap(hit, "ProcessScan.scan 應掃到 claude 親生子程序 gdock（comm=\(info.comm)）")
        XCTAssertEqual(matched.pid, childPID)
        XCTAssertTrue(matched.command.hasPrefix("gdock"), "實際 command=\(matched.command)")
        XCTAssertEqual(matched.command, "gdock --timeout 5 測試題目")
        XCTAssertEqual(SessionActivity.externalModel(in: matched.command), "Gemini 桌面版")

        cleanupTrackedProcessesAndVerifyGone()
        let after = ProcessScan.scan(claudePIDs: [selfPID])[selfPID] ?? []
        XCTAssertFalse(after.contains(where: { $0.pid == childPID }), "清理後掃描不應再見到該 pid")
    }

    func testScanDetectsOrphanRealGdockProcessAdoptedByLaunchd() throws {
        let script = try createSleepScript(named: "gdock")
        let pidFile = tempDir.appendingPathComponent("orphan.pid")
        let fakeClaudePID = findUnusedFakePID(excluding: [getpid()])

        let sh = Process()
        sh.executableURL = URL(fileURLWithPath: "/bin/sh")
        sh.arguments = ["-c", #"python3 "$1" --timeout 5 "孤兒測試" >/dev/null 2>&1 &"#, "_", script.path]
        var env = ProcessInfo.processInfo.environment
        env["CLAUDE_PID"] = String(fakeClaudePID)
        env["TEST_PID_FILE"] = pidFile.path
        sh.environment = env
        sh.standardInput = FileHandle.nullDevice
        sh.standardOutput = FileHandle.nullDevice
        sh.standardError = FileHandle.nullDevice

        addTeardownBlock { [weak self] in
            self?.cleanupTrackedProcessesAndVerifyGone()
        }

        try sh.run()
        sh.waitUntilExit()
        XCTAssertEqual(sh.terminationStatus, 0)

        let orphanPID = try XCTUnwrap(readPIDFile(pidFile, timeout: 5.0), "孤兒 gdock 子程序應在 5 秒內啟動並寫入 pid")
        trackPID(orphanPID)

        let adoptedInfo: (ppid: Int32, comm: String)? = poll(timeout: 5.0) {
            guard let info = self.procInfo(of: orphanPID), info.ppid == 1 else { return nil }
            return info
        }
        let info = try XCTUnwrap(adoptedInfo, "sh 結束後孤兒程序應被 launchd（ppid=1）收養")
        print("[GdockScanRealProcessTests] orphan pid=\(orphanPID) ppid=\(info.ppid) comm=\(info.comm)")
        XCTAssertEqual(info.ppid, 1)

        let hit: ScannedProcess? = poll(timeout: 5.0) {
            ProcessScan.scan(claudePIDs: [fakeClaudePID])[fakeClaudePID]?.first(where: { $0.pid == orphanPID })
        }
        let matched = try XCTUnwrap(hit, "ProcessScan.scan 應透過 CLAUDE_PID 掃到被 launchd 收養的 gdock（comm=\(info.comm)）")
        XCTAssertEqual(matched.pid, orphanPID)
        XCTAssertTrue(matched.command.hasPrefix("gdock"), "實際 command=\(matched.command)")
        XCTAssertEqual(matched.command, "gdock --timeout 5 孤兒測試")
        XCTAssertEqual(SessionActivity.externalModel(in: matched.command), "Gemini 桌面版")

        cleanupTrackedProcessesAndVerifyGone()
        let after = ProcessScan.scan(claudePIDs: [fakeClaudePID])[fakeClaudePID] ?? []
        XCTAssertFalse(after.contains(where: { $0.pid == orphanPID }), "清理後掃描不應再見到該孤兒 pid")
    }

    func testScanIgnoresNonGdockRealPythonScript() throws {
        let script = try createSleepScript(named: "not_gdock.py")
        let pidFile = tempDir.appendingPathComponent("other.pid")
        let selfPID = getpid()

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        proc.arguments = ["python3", script.path, "gdock"]
        var env = ProcessInfo.processInfo.environment
        env["CLAUDE_PID"] = String(selfPID)
        env["TEST_PID_FILE"] = pidFile.path
        proc.environment = env
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice

        addTeardownBlock { [weak self] in
            self?.cleanupTrackedProcessesAndVerifyGone()
        }

        try proc.run()
        trackedProcesses.append(proc)
        trackPID(proc.processIdentifier)

        let childPID = try XCTUnwrap(readPIDFile(pidFile, timeout: 5.0), "非 gdock 腳本應在 5 秒內啟動")
        trackPID(childPID)
        XCTAssertNotNil(procInfo(of: childPID))

        let scanned = ProcessScan.scan(claudePIDs: [selfPID])[selfPID] ?? []
        XCTAssertFalse(scanned.contains(where: { $0.pid == childPID }), "名稱不是 gdock 的 python 腳本不得命中")

        cleanupTrackedProcessesAndVerifyGone()
    }

    func testScanIgnoresRealGdockWhenClaudePIDNotIncluded() throws {
        let script = try createSleepScript(named: "gdock")
        let pidFile = tempDir.appendingPathComponent("unmatched.pid")
        let assignedFakePID = findUnusedFakePID(excluding: [getpid()])
        let otherFakePID = findUnusedFakePID(excluding: [getpid(), assignedFakePID])

        let sh = Process()
        sh.executableURL = URL(fileURLWithPath: "/bin/sh")
        sh.arguments = ["-c", #"python3 "$1" --timeout 5 "未納入清單" >/dev/null 2>&1 &"#, "_", script.path]
        var env = ProcessInfo.processInfo.environment
        env["CLAUDE_PID"] = String(assignedFakePID)
        env["TEST_PID_FILE"] = pidFile.path
        sh.environment = env
        sh.standardInput = FileHandle.nullDevice
        sh.standardOutput = FileHandle.nullDevice
        sh.standardError = FileHandle.nullDevice

        addTeardownBlock { [weak self] in
            self?.cleanupTrackedProcessesAndVerifyGone()
        }

        try sh.run()
        sh.waitUntilExit()
        XCTAssertEqual(sh.terminationStatus, 0)

        let orphanPID = try XCTUnwrap(readPIDFile(pidFile, timeout: 5.0), "子程序應在 5 秒內啟動")
        trackPID(orphanPID)

        // 先確認程序已就緒且在正確 CLAUDE_PID 下可被掃到，避免負向斷言因啟動太慢而假性通過
        let baseline: ScannedProcess? = poll(timeout: 5.0) {
            ProcessScan.scan(claudePIDs: [assignedFakePID])[assignedFakePID]?.first(where: { $0.pid == orphanPID })
        }
        XCTAssertNotNil(baseline, "基準確認：傳入對應 CLAUDE_PID 時應掃得到該程序")

        // claudePIDs 不含該 CLAUDE_PID 時不得命中
        let unmatched = ProcessScan.scan(claudePIDs: [otherFakePID])
        XCTAssertTrue(
            unmatched.values.allSatisfy { list in !list.contains(where: { $0.pid == orphanPID }) },
            "設了 CLAUDE_PID 但 claudePIDs 沒包含時不得命中"
        )

        cleanupTrackedProcessesAndVerifyGone()
    }
}
