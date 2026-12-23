import Darwin
import Foundation
import PDFKit
import XCTest
@testable import Workbench

final class Health0922AgyTests: XCTestCase {
    private var tempDirs: [URL] = []

    override func tearDown() {
        for dir in tempDirs { try? FileManager.default.removeItem(at: dir) }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("health0922-" + label + "-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private func writeExecutable(_ contents: String, in dir: URL, name: String) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try Data(contents.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url
    }

    private func minimalTextPDF() -> Data {
        var data = Data("%PDF-1.4\n".utf8)
        var offsets = [Int](repeating: 0, count: 6)

        func addObject(_ number: Int, _ body: String) {
            offsets[number] = data.count
            data.append(Data("\(number) 0 obj\n\(body)\nendobj\n".utf8))
        }

        let stream = "BT /F1 12 Tf 24 250 Td (PDF_TEXT_SENTINEL) Tj ET"
        addObject(1, "<< /Type /Catalog /Pages 2 0 R >>")
        addObject(2, "<< /Type /Pages /Kids [3 0 R] /Count 1 >>")
        addObject(3, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 300] /Resources << /Font << /F1 4 0 R >> >> /Contents 5 0 R >>")
        addObject(4, "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>")
        addObject(5, "<< /Length \(stream.utf8.count) >>\nstream\n\(stream)\nendstream")

        let xrefOffset = data.count
        data.append(Data("xref\n0 6\n0000000000 65535 f \n".utf8))
        for number in 1...5 {
            data.append(Data(String(format: "%010d 00000 n \n", offsets[number]).utf8))
        }
        data.append(Data("trailer\n<< /Size 6 /Root 1 0 R >>\nstartxref\n\(xrefOffset)\n%%EOF\n".utf8))
        return data
    }

    private final class PeekResult: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: String?
        private var finished = false

        func set(_ value: String?) {
            lock.lock(); stored = value; finished = true; lock.unlock()
        }

        var value: String? {
            lock.lock(); defer { lock.unlock() }
            return stored
        }

        var isFinished: Bool {
            lock.lock(); defer { lock.unlock() }
            return finished
        }
    }

    private func unblockFIFOReader(at url: URL, result: PeekResult) {
        // 先以非阻塞寫端配對被測讀端；即使產品讀取阻塞，也能用 EOF 解除。
        for _ in 0..<200 {
            if result.isFinished { return }
            let fd = Darwin.open(url.path, O_WRONLY | O_NONBLOCK)
            if fd >= 0 {
                Darwin.close(fd)
            }
            _ = usleep(10_000)
        }
        // 最後保底：Darwin 的 FIFO O_RDWR 開啟不等待另一端。
        let fd = Darwin.open(url.path, O_RDWR | O_NONBLOCK)
        if fd >= 0 { Darwin.close(fd) }
    }

    private func processExists(_ pid: Int32) -> Bool {
        if Darwin.kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }

    private func forceStop(_ pid: Int32) {
        _ = Darwin.kill(pid, SIGKILL)
        let deadline = Date().addingTimeInterval(2)
        while processExists(pid), Date() < deadline { _ = usleep(10_000) }
    }

    private func jsonText(_ events: [[String: Any]]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: events, options: [.sortedKeys]) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - #1 peek 與 PDF 讀取必須拒絕超限目標；FIFO 不可阻塞

    func test01A_peekAndPDFTextRejectOversizedTargets() throws {
        let dir = try makeTempDir("read-bounds")

        let largeText = dir.appendingPathComponent("large.txt")
        try Data(repeating: 0x41, count: 1_000_000).write(to: largeText)
        let largeLink = dir.appendingPathComponent("large-link.txt")
        try FileManager.default.createSymbolicLink(at: largeLink, withDestinationURL: largeText)
        XCTAssertNil(
            AgyBridge.peek(largeLink.path),
            "peek 必須依目標檔案大小套用 400 KB 上限，不可讓符號連結繞過上限"
        )

        let pdfURL = dir.appendingPathComponent("large.pdf")
        let smallPDF = minimalTextPDF()
        try smallPDF.write(to: pdfURL)
        let validDocument = PDFDocument(url: pdfURL)
        XCTAssertTrue(validDocument?.page(at: 0)?.string?.contains("PDF_TEXT_SENTINEL") == true, "測試 PDF 必須可讀且含文字")
        var paddedPDF = smallPDF
        paddedPDF.append(Data(repeating: 0x20, count: 1_000_000))
        try paddedPDF.write(to: pdfURL)
        XCTAssertNotNil(PDFDocument(url: pdfURL), "加上尾端空白後仍須是可讀 PDF，確保斷言測到輸入上限")
        XCTAssertNil(
            AgyBridge.pdfText(pdfURL.path, maxInputBytesForTesting: 64 * 1024),
            "pdfText 必須在 PDFKit 載入前套用注入的輸入上限"
        )
    }

    func test01B_peekRejectsFIFOWithoutBlocking() throws {
        let dir = try makeTempDir("fifo")
        let fifo = dir.appendingPathComponent("blocked.txt")
        XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)

        let result = PeekResult()
        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            result.set(AgyBridge.peek(fifo.path))
            finished.signal()
        }

        let returnedWithinDeadline = finished.wait(timeout: .now() + 0.5) == .success
        if !returnedWithinDeadline {
            unblockFIFOReader(at: fifo, result: result)
            _ = finished.wait(timeout: .now() + 2)
        }
        XCTAssertTrue(returnedWithinDeadline && result.value == nil, "peek 遇到 FIFO 必須立即拒絕，不得在檔案讀取上阻塞")
    }

    // MARK: - #2 權限拒絕後主程序不得代讀路徑內容

    func test02A_deniedWriteDoesNotReadOutsideFileIntoEventsOrTranscript() throws {
        let dir = try makeTempDir("denied-write")
        let secret = "DENIED_WRITE_CONTENT_SENTINEL_0922A"
        let outsideFile = dir.appendingPathComponent("outside.txt")
        try Data(secret.utf8).write(to: outsideFile)
        let transcript = dir.appendingPathComponent("transcript.jsonl")
        let bridge = AgyBridge(session: UUID(), model: "unit-test-model", transcriptURL: transcript)

        let events = bridge.incoming([
            "event": "step_update",
            "step_update": [
                "step_type": "tool",
                "state": "ERROR",
                "step_index": 201,
                "tool_info": [
                    "name": "write_file",
                    "parameters": ["Path": outsideFile.path],
                    "error": ["message": "permission denied"],
                ],
            ],
        ])

        XCTAssertFalse(jsonText(events).contains(secret), "權限拒絕的 write_file 不得由主程序補讀原檔內容")
        let transcriptText = try String(contentsOf: transcript, encoding: .utf8)
        XCTAssertFalse(transcriptText.contains(secret), "權限拒絕的 write_file 不得把主程序代讀內容寫進對話紀錄")
    }

    // MARK: - #3 逾時時同一行程群組的孫程序必須一併終止

    func test03_boundedProcessTimeoutStopsGrandchild() throws {
        let dir = try makeTempDir("child-process")
        let pidFile = dir.appendingPathComponent("child.pid")
        let python = "/usr/bin/python3"
        guard FileManager.default.isExecutableFile(atPath: python) else {
            throw XCTSkip("此系統沒有 /usr/bin/python3，無法建立隔離行程群組的假執行檔")
        }

        let script = """
        #!/usr/bin/python3
        import os, subprocess, sys, time
        if len(sys.argv) > 1 and sys.argv[1] == "--warm":
            sys.exit(0)
        if len(sys.argv) > 1 and sys.argv[1] == "child":
            while True:
                time.sleep(1)
        if os.getpgrp() != os.getpid():
            os.setsid()
        child = subprocess.Popen([sys.executable, __file__, "child"])
        with open(os.environ["HEALTH_CHILD_PID"], "w") as marker:
            marker.write(str(child.pid))
            marker.flush()
        print(child.pid, flush=True)
        child.wait()
        """
        let fake = try writeExecutable(script, in: dir, name: "fake-parent.py")
        try warmUpScript(fake.path)
        let process = Process()
        process.executableURL = fake
        process.environment = ["HEALTH_CHILD_PID": pidFile.path]

        let result = BoundedProcess.run(
            process,
            input: nil,
            timeout: 1,
            drainGrace: 0.1,
            killGrace: 0.1,
            maxWait: 2
        )
        let childPID = Int32((try? String(contentsOf: pidFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
        defer {
            if process.isRunning { forceStop(process.processIdentifier) }
            if let childPID { forceStop(childPID) }
        }

        XCTAssertNotNil(result, "逾時的假程序應在 maxWait 內返回")
        guard let childPID else {
            XCTFail("假程序必須在暫存目錄留下子程序 PID，確保測試能清理它")
            return
        }
        XCTAssertFalse(processExists(childPID), "逾時清理必須終止同一行程群組內的孫程序")
    }

    // MARK: - #4 BoundedProcess 必須限制 stdout 與 stderr 的捕獲量並繼續排空

    func test04_boundedProcessCapsCapturedOutputPerStream() throws {
        let dir = try makeTempDir("output-cap")
        let payload = String(repeating: "A", count: 1024)
        let script = """
        #!/bin/sh
        i=0
        while [ "$i" -lt 1024 ]; do
          printf '%s' '\(payload)'
          printf '%s' '\(payload)' >&2
          i=$((i + 1))
        done
        """
        let fake = try writeExecutable(script, in: dir, name: "fake-output.sh")
        let process = Process()
        process.executableURL = fake

        let result = BoundedProcess.run(
            process,
            input: nil,
            timeout: 10,
            maxCapturedBytesPerStreamForTesting: 256
        )

        XCTAssertEqual(result?.stdout.count, 256, "stdout 超過注入上限時應只保留前 256 bytes，並繼續排空管線")
        XCTAssertEqual(result?.stderr.count, 256, "stderr 超過注入上限時應只保留前 256 bytes，並繼續排空管線")
    }

    // MARK: - #5 非法 UTF-8 不得讓 OAuth 斷路器漏掉登入失敗訊號

    func test05_authFailureMarkerWithInvalidUTF8StillBlocksAgy() throws {
        AgyNet.resetBlockForTesting()
        defer { AgyNet.resetBlockForTesting() }

        let dir = try makeTempDir("agy-log")
        let log = dir.appendingPathComponent("agy.log")
        var bytes = Data([0xff, 0xfe])
        bytes.append(Data("triggering interactive OAuth".utf8))
        try bytes.write(to: log)

        AgyNet.check(log: log)

        XCTAssertTrue(AgyNet.isBlockedForTesting, "含登入失敗標記的非法 UTF-8 log 仍須觸發 30 分鐘斷路器")
        XCTAssertFalse(FileManager.default.fileExists(atPath: log.path), "check(log:) 應依既有行為清理暫存 log")
    }

    func test05B_agyLogReadHonorsSmallInjectedByteLimit() throws {
        let dir = try makeTempDir("agy-log-limit")
        let log = dir.appendingPathComponent("large.log")
        try Data(repeating: 0x41, count: 2_000_000).write(to: log)

        let text = AgyNet.logText(log, maxBytesForTesting: 256)

        XCTAssertLessThanOrEqual(text?.utf8.count ?? Int.max, 256, "agy log 讀取必須遵守注入的 256-byte 上限")
    }
}
