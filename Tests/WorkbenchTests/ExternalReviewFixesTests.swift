import Darwin
import XCTest
@testable import Workbench

final class ExternalReviewFixesTests: XCTestCase {
    private static let qwen4ModelID = "ext:qwen4-35b-a3b-custom-qwen4-zhtw"
    private var tempDirs: [URL] = []

    override func tearDown() {
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempDir(_ prefix: String = "ext-review-fixes") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private func makeScript(in dir: URL, name: String, content: String) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try content.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    private func makeExternalBridge(
        dir: URL,
        model: String = ExternalReviewFixesTests.qwen4ModelID,
        mode: String? = nil,
        effort: String? = nil
    ) -> LocalBridge {
        let transcript = dir.appendingPathComponent("transcript-\(UUID().uuidString.lowercased()).jsonl")
        let bridge = LocalBridge(session: UUID(), directory: dir.path, model: model, transcriptURL: transcript)
        bridge.mode = mode
        bridge.effort = effort
        bridge.ensureLocalServer = { _, done in
            XCTFail("外部模型不得呼叫 mlx 的 LocalServer.ensure")
            done("should not be called")
        }
        bridge.externalBaseURLProvider = { URL(string: ExternalModelServer.defaultBaseURL) }
        bridge.ensureExternalServer = { _, done in done(nil); return UUID() }
        return bridge
    }

    private func makeMlxBridge(
        dir: URL,
        model: String = LocalBridge.defaultModelID,
        mode: String? = nil
    ) -> LocalBridge {
        let transcript = dir.appendingPathComponent("mlx-transcript-\(UUID().uuidString.lowercased()).jsonl")
        let bridge = LocalBridge(session: UUID(), directory: dir.path, model: model, transcriptURL: transcript)
        bridge.mode = mode
        bridge.ensureLocalServer = { _, done in done(nil) }
        return bridge
    }

    private func encodeArgs(_ input: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: input)
        return String(decoding: data, as: UTF8.self)
    }

    private func decodeBody(_ request: URLRequest) throws -> [String: Any] {
        let data = try XCTUnwrap(request.httpBody)
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func sendUserMessage(_ bridge: LocalBridge, text: String) {
        bridge.outgoing([
            "type": "user",
            "uuid": UUID().uuidString.lowercased(),
            "message": ["role": "user", "content": text]
        ])
    }

    private func invocationCount(at countFile: URL) -> Int {
        guard let text = try? String(contentsOf: countFile, encoding: .utf8) else { return 0 }
        return text.split(separator: "\n").count
    }

    // MARK: - A1: 外部模型 acceptEdits 下資料夾外 Read 必須跳確認；資料夾內／bypass／內建模型不變

    func testA1ShouldAutoApproveToolReadPermissionsMatrix() {
        // 外部模型：Read 僅 readInside、alwaysAllowed、bypassPermissions 自動放行（acceptEdits 與 auto 都不算）
        XCTAssertFalse(
            LocalBridge.shouldAutoApproveTool(
                name: "Read", mode: "acceptEdits", isExternal: true,
                readInside: false, writeInside: false, alwaysAllowed: false
            ),
            "外部模型在 acceptEdits 模式下不得自動放行工作資料夾外 Read"
        )
        XCTAssertFalse(
            LocalBridge.shouldAutoApproveTool(
                name: "Read", mode: "auto", isExternal: true,
                readInside: false, writeInside: false, alwaysAllowed: false
            ),
            "外部模型在 auto 模式下不得自動放行工作資料夾外 Read"
        )
        XCTAssertTrue(
            LocalBridge.shouldAutoApproveTool(
                name: "Read", mode: "acceptEdits", isExternal: true,
                readInside: true, writeInside: false, alwaysAllowed: false
            ),
            "外部模型在 acceptEdits 模式下應直接放行工作資料夾內 Read"
        )
        XCTAssertTrue(
            LocalBridge.shouldAutoApproveTool(
                name: "Read", mode: "acceptEdits", isExternal: true,
                readInside: false, writeInside: false, alwaysAllowed: true
            ),
            "外部模型選過永遠允許的 Read 應自動放行"
        )
        XCTAssertTrue(
            LocalBridge.shouldAutoApproveTool(
                name: "Read", mode: "bypassPermissions", isExternal: true,
                readInside: false, writeInside: false, alwaysAllowed: false
            ),
            "外部模型在 bypassPermissions 模式下應放行資料夾外 Read"
        )

        // 內建模型（00.09.51 起與外部同規則）：acceptEdits 下資料夾外 Read 要問；資料夾內／永遠允許／bypass 才不問
        XCTAssertFalse(
            LocalBridge.shouldAutoApproveTool(
                name: "Read", mode: "acceptEdits", isExternal: false,
                readInside: false, writeInside: false, alwaysAllowed: false
            ),
            "內建模型在 acceptEdits 模式下資料夾外 Read 也要問"
        )
        XCTAssertTrue(LocalBridge.shouldAutoApproveTool(
            name: "Read", mode: "acceptEdits", isExternal: false,
            readInside: true, writeInside: false, alwaysAllowed: false
        ))
        XCTAssertTrue(LocalBridge.shouldAutoApproveTool(
            name: "Read", mode: "acceptEdits", isExternal: false,
            readInside: false, writeInside: false, alwaysAllowed: true
        ))
        XCTAssertTrue(LocalBridge.shouldAutoApproveTool(
            name: "Read", mode: "bypassPermissions", isExternal: false,
            readInside: false, writeInside: false, alwaysAllowed: false
        ))
        // 內建模型 auto 模式（使用者刻意的「不要問」模式）與 acceptEdits 下的 Write／Edit 規則不變
        XCTAssertTrue(LocalBridge.shouldAutoApproveTool(
            name: "Read", mode: "auto", isExternal: false,
            readInside: false, writeInside: false, alwaysAllowed: false
        ))
        XCTAssertTrue(LocalBridge.shouldAutoApproveTool(
            name: "Write", mode: "acceptEdits", isExternal: false,
            readInside: false, writeInside: true, alwaysAllowed: false
        ))
        XCTAssertFalse(LocalBridge.shouldAutoApproveTool(
            name: "Write", mode: "acceptEdits", isExternal: false,
            readInside: false, writeInside: false, alwaysAllowed: false
        ))
    }

    func testA1ExternalAcceptEditsPromptsForOutsideReadAndDoesNotExecute() throws {
        let workDir = try makeTempDir("a1-work")
        let outsideDir = try makeTempDir("a1-outside")
        let outsideSecret = outsideDir.appendingPathComponent("secret.txt")
        try "OUTSIDE-SECRET-A1".write(to: outsideSecret, atomically: true, encoding: .utf8)

        let savedOverride = S2T.testOpenCCExecutableOverride
        S2T.testOpenCCExecutableOverride = "/nonexistent/opencc"
        S2T.clearOpenCCCache()
        defer {
            S2T.openCC.drainPrewarmForTest()
            S2T.testOpenCCExecutableOverride = savedOverride
            S2T.clearOpenCCCache()
        }

        let readOutsideArgs = try encodeArgs(["file_path": outsideSecret.path])
        let bridge = makeExternalBridge(dir: workDir, mode: "acceptEdits")
        defer { bridge.close() }

        var sseCalls = 0
        bridge.sseFactory = { _, _, onEvent, onDone in
            sseCalls += 1
            onEvent([
                "choices": [[
                    "delta": [
                        "tool_calls": [[
                            "index": 0,
                            "id": "call_read_outside",
                            "type": "function",
                            "function": ["name": "Read", "arguments": readOutsideArgs]
                        ]]
                    ],
                    "finish_reason": "tool_calls"
                ]]
            ])
            onDone(nil)
            return nil
        }

        var emitted: [[String: Any]] = []
        bridge.emit = { emitted.append($0) }

        sendUserMessage(bridge, text: "讀資料夾外的 secret.txt")

        XCTAssertEqual(sseCalls, 1, "等待權限確認時不得執行 Read 並送出下一輪請求")
        let controlRequests = emitted.filter { ($0["type"] as? String) == "control_request" }
        XCTAssertEqual(controlRequests.count, 1, "外部模型 acceptEdits 讀資料夾外檔案必須送 control_request")
        let req = try XCTUnwrap(controlRequests.first?["request"] as? [String: Any])
        XCTAssertEqual(req["subtype"] as? String, "can_use_tool")
        XCTAssertEqual(req["tool_name"] as? String, "Read")
        XCTAssertEqual(req["tool_use_id"] as? String, "call_read_outside")
        XCTAssertFalse(emitted.contains { ($0["type"] as? String) == "result" }, "未確認前不應結束這輪")

        let storedJSON = String(decoding: try JSONSerialization.data(withJSONObject: bridge.storedMessagesForTest), as: UTF8.self)
        XCTAssertFalse(storedJSON.contains("OUTSIDE-SECRET-A1"), "未確認前不得把資料夾外檔案內容讀進對話")
    }

    func testA1BuiltinAcceptEditsPromptsForOutsideReadAndDoesNotExecute() throws {
        let workDir = try makeTempDir("a1-work")
        let outsideDir = try makeTempDir("a1-outside")
        let outsideSecret = outsideDir.appendingPathComponent("secret.txt")
        try "OUTSIDE-SECRET-A1".write(to: outsideSecret, atomically: true, encoding: .utf8)

        let savedOverride = S2T.testOpenCCExecutableOverride
        S2T.testOpenCCExecutableOverride = "/nonexistent/opencc"
        S2T.clearOpenCCCache()
        defer {
            S2T.openCC.drainPrewarmForTest()
            S2T.testOpenCCExecutableOverride = savedOverride
            S2T.clearOpenCCCache()
        }

        let readOutsideArgs = try encodeArgs(["file_path": outsideSecret.path])
        let bridge = makeMlxBridge(dir: workDir, mode: "acceptEdits")
        defer { bridge.close() }

        var sseCalls = 0
        bridge.sseFactory = { _, _, onEvent, onDone in
            sseCalls += 1
            onEvent([
                "choices": [[
                    "delta": [
                        "tool_calls": [[
                            "index": 0,
                            "id": "call_read_outside",
                            "type": "function",
                            "function": ["name": "Read", "arguments": readOutsideArgs]
                        ]]
                    ],
                    "finish_reason": "tool_calls"
                ]]
            ])
            onDone(nil)
            return nil
        }

        var emitted: [[String: Any]] = []
        bridge.emit = { emitted.append($0) }

        sendUserMessage(bridge, text: "讀資料夾外的 secret.txt")

        XCTAssertEqual(sseCalls, 1, "等待權限確認時不得執行 Read 並送出下一輪請求")
        let controlRequests = emitted.filter { ($0["type"] as? String) == "control_request" }
        XCTAssertEqual(controlRequests.count, 1, "內建模型 acceptEdits 讀資料夾外檔案必須送 control_request")
        let req = try XCTUnwrap(controlRequests.first?["request"] as? [String: Any])
        XCTAssertEqual(req["subtype"] as? String, "can_use_tool")
        XCTAssertEqual(req["tool_name"] as? String, "Read")
        XCTAssertEqual(req["tool_use_id"] as? String, "call_read_outside")
        XCTAssertFalse(emitted.contains { ($0["type"] as? String) == "result" }, "未確認前不應結束這輪")

        let storedJSON = String(decoding: try JSONSerialization.data(withJSONObject: bridge.storedMessagesForTest), as: UTF8.self)
        XCTAssertFalse(storedJSON.contains("OUTSIDE-SECRET-A1"), "未確認前不得把資料夾外檔案內容讀進對話")
    }

    func testA1ReadAutoApprovalForInsideBypassAndBuiltinAcceptEdits() throws {
        let workDir = try makeTempDir("a1-allow-work")
        let outsideDir = try makeTempDir("a1-allow-outside")
        let insideFile = workDir.appendingPathComponent("inside.txt")
        let outsideFile = outsideDir.appendingPathComponent("outside.txt")
        try "INSIDE-CONTENT-A1".write(to: insideFile, atomically: true, encoding: .utf8)
        try "OUTSIDE-CONTENT-A1".write(to: outsideFile, atomically: true, encoding: .utf8)

        let savedOverride = S2T.testOpenCCExecutableOverride
        S2T.testOpenCCExecutableOverride = "/nonexistent/opencc"
        S2T.clearOpenCCCache()
        defer {
            S2T.openCC.drainPrewarmForTest()
            S2T.testOpenCCExecutableOverride = savedOverride
            S2T.clearOpenCCCache()
        }

        func runDirectReadCase(
            label: String,
            bridge: LocalBridge,
            targetFile: URL,
            expectedContent: String
        ) throws {
            defer { bridge.close() }
            let readArgs = try encodeArgs(["file_path": targetFile.path])
            var capturedBodies: [[String: Any]] = []
            bridge.sseFactory = { request, _, onEvent, onDone in
                if let body = try? self.decodeBody(request) {
                    capturedBodies.append(body)
                }
                if capturedBodies.count == 1 {
                    onEvent([
                        "choices": [[
                            "delta": [
                                "tool_calls": [[
                                    "index": 0,
                                    "id": "call_read_\(label)",
                                    "type": "function",
                                    "function": ["name": "Read", "arguments": readArgs]
                                ]]
                            ],
                            "finish_reason": "tool_calls"
                        ]]
                    ])
                    onDone(nil)
                } else {
                    onEvent(["choices": [["delta": ["content": "完成"], "finish_reason": "stop"]]])
                    onDone(nil)
                }
                return nil
            }

            var emitted: [[String: Any]] = []
            let doneExp = expectation(description: "direct read \(label)")
            var fulfilled = false
            bridge.emit = { event in
                emitted.append(event)
                if !fulfilled, (event["type"] as? String) == "result" {
                    fulfilled = true
                    doneExp.fulfill()
                }
            }

            sendUserMessage(bridge, text: "讀取 \(targetFile.lastPathComponent)")
            wait(for: [doneExp], timeout: 5)

            XCTAssertEqual(emitted.filter { ($0["type"] as? String) == "control_request" }.count, 0, "\(label) 不應跳權限")
            XCTAssertEqual(capturedBodies.count, 2, "\(label) 應直接讀檔並進下一輪")
            let secondMsgs = try XCTUnwrap(capturedBodies[1]["messages"] as? [[String: Any]])
            let toolMsg = try XCTUnwrap(secondMsgs.first { ($0["role"] as? String) == "tool" })
            XCTAssertTrue((toolMsg["content"] as? String)?.contains(expectedContent) == true, "\(label) 應讀回目標檔案內容")
        }

        // 1. 外部＋acceptEdits＋資料夾內 Read → 直接做
        try runDirectReadCase(
            label: "ext-acceptEdits-inside",
            bridge: makeExternalBridge(dir: workDir, mode: "acceptEdits"),
            targetFile: insideFile,
            expectedContent: "INSIDE-CONTENT-A1"
        )

        // 2. 外部＋bypassPermissions＋資料夾外 Read → 直接做
        try runDirectReadCase(
            label: "ext-bypass-outside",
            bridge: makeExternalBridge(dir: workDir, mode: "bypassPermissions"),
            targetFile: outsideFile,
            expectedContent: "OUTSIDE-CONTENT-A1"
        )

        // （內建模型 acceptEdits 讀資料夾外 Read 在 00.09.51 起也要問，見 testA1BuiltinAcceptEditsPromptsForOutsideRead…）
    }

    // MARK: - A2: closeOpen 不得同步開 opencc，改走快取／字表並於背景預熱最後一段

    func testA2CloseOpenDoesNotInvokeOpenCCSynchronouslyAndPrewarmsInBackground() throws {
        let dir = try makeTempDir("a2-opencc-nonblocking")
        let countFile = dir.appendingPathComponent("opencc-count.log")
        let escapedCount = countFile.path.replacingOccurrences(of: "'", with: "'\\''")
        // 假 opencc 故意先等 0.2 秒再記次數：若 closeOpen 同步呼叫會立刻卡住且計數變 1；非阻塞則送出當下計數必為 0
        let fakeOpenCC = try makeScript(
            in: dir,
            name: "fake-opencc",
            content: """
            #!/usr/bin/perl
            use strict;
            use warnings;
            use utf8;
            binmode(STDIN, ":encoding(UTF-8)");
            binmode(STDOUT, ":encoding(UTF-8)");
            select(undef, undef, undef, 0.2);
            if (open(my $fh, ">>", '\(escapedCount)')) {
                print $fh "1\\n";
                close($fh);
            }
            while (my $line = <STDIN>) {
                $line =~ s/复盘/復盤/g;
                $line =~ s/后来/後來/g;
                $line =~ s/台湾/臺灣/g;
                print $line;
            }
            """
        )

        // 先等前面其他測試排進共用預熱佇列的工作跑完，再清快取與斷路器；否則殘留工作可能在清除後才跑、影響這裡的計數
        S2T.openCC.drainPrewarmForTest()
        let savedOverride = S2T.testOpenCCExecutableOverride
        S2T.testOpenCCExecutableOverride = fakeOpenCC.path
        S2T.clearOpenCCCache()
        defer {
            S2T.openCC.drainPrewarmForTest()
            S2T.testOpenCCExecutableOverride = savedOverride
            S2T.clearOpenCCCache()
        }

        let bridge = makeExternalBridge(dir: dir)
        defer { bridge.close() }

        let sample = "后来复盘台湾"
        bridge.sseFactory = { _, _, onEvent, onDone in
            // 單行沒有換行：chunk() 不會先預熱，只能由 closeOpen() 處理
            onEvent([
                "choices": [[
                    "delta": ["content": sample],
                    "finish_reason": "stop"
                ]]
            ])
            onDone(nil)
            return nil
        }

        var countAtAssistantEmit: Int?
        var emittedAssistantText: String?
        bridge.emit = { event in
            guard (event["type"] as? String) == "assistant",
                  let msg = event["message"] as? [String: Any],
                  let blocks = msg["content"] as? [[String: Any]],
                  let text = blocks.first?["text"] as? String else { return }
            emittedAssistantText = text
            countAtAssistantEmit = self.invocationCount(at: countFile)
        }

        sendUserMessage(bridge, text: "測試非阻塞 OpenCC")

        XCTAssertEqual(countAtAssistantEmit, 0, "closeOpen 送出 assistant 當下不可同步開 opencc")
        XCTAssertEqual(invocationCount(at: countFile), 0, "送出完成當下背景預熱尚未完成，計數應為 0")
        XCTAssertEqual(emittedAssistantText, S2T.convert(sample), "未命中快取時先以字表顯示")

        // 等背景預熱排空後，opencc 應被背景呼叫剛好 1 次並寫入快取
        S2T.openCC.drainPrewarmForTest()
        XCTAssertEqual(invocationCount(at: countFile), 1, "drainPrewarmForTest 後最後一段應已完成背景預熱（共 1 次）")

        // 下一次查詢與歷史重載直接命中快取（完整 OpenCC 版），且不再重開程序
        XCTAssertEqual(S2T.convertCachedOrTable(sample), "後來復盤台灣")
        XCTAssertEqual(invocationCount(at: countFile), 1, "命中快取後不得再次呼叫 opencc")

        let rawTranscript = try String(contentsOf: bridge.transcriptURL, encoding: .utf8)
        let assistantLine = try XCTUnwrap(
            rawTranscript.split(separator: "\n").map(String.init).first { $0.contains("\"type\":\"assistant\"") }
        )
        let reloaded = ChatPane.applyDisplayS2TIfNeeded(assistantLine, enabled: true)
        XCTAssertTrue(reloaded.contains("後來復盤台灣"), "歷史重載應拿到完整 OpenCC 版")
        XCTAssertEqual(invocationCount(at: countFile), 1, "歷史重載命中預熱快取，不應多開 opencc")
    }

    // MARK: - A3: posix_spawn 加 POSIX_SPAWN_CLOEXEC_DEFAULT 與 pipe FD_CLOEXEC，子程序僅見 0/1/2

    func testA3ExternalServerLauncherClosesInheritedFDsWithFakeQwenlocalScript() throws {
        let dir = try makeTempDir("a3-cloexec")
        let reportFile = dir.appendingPathComponent("child-fds.txt")

        // 父程序刻意開一組未設 FD_CLOEXEC 的 pipe，確認不會洩漏進子程序
        var leakPipe: [Int32] = [-1, -1]
        XCTAssertEqual(pipe(&leakPipe), 0, "建立父程序測試 pipe 失敗")
        XCTAssertGreaterThanOrEqual(leakPipe[0], 3)
        XCTAssertGreaterThanOrEqual(leakPipe[1], 3)
        defer {
            if leakPipe[0] >= 0 { close(leakPipe[0]) }
            if leakPipe[1] >= 0 { close(leakPipe[1]) }
        }

        let fakeScript = try makeScript(
            in: dir,
            name: "fake-qwenlocal",
            content: #"""
            #!/usr/bin/perl
            opendir(my $dh, "/dev/fd") or die "opendir: $!";
            my $dir_fd = fileno($dh);
            die "no dirfd" unless defined $dir_fd;
            my @fds = sort { $a <=> $b } grep { /^\d+$/ && $_ != $dir_fd } readdir($dh);
            closedir($dh);
            my $target = $ENV{"FD_REPORT_PATH"} // "";
            die "missing FD_REPORT_PATH" if $target eq "";
            my $tmp = "$target.tmp";
            open(my $out, ">", $tmp) or die "open: $!";
            print $out join(" ", @fds), "\n";
            close($out) or die "close: $!";
            rename($tmp, $target) or die "rename: $!";
            exit 0;
            """#
        )

        let savedOverride = ExternalServerLauncher.testExecutableOverride
        ExternalServerLauncher.testExecutableOverride = fakeScript.path
        defer { ExternalServerLauncher.testExecutableOverride = savedOverride }

        let stateLock = NSLock()
        var startedCount = 0

        let launcher = ExternalServerLauncher(
            baseURLProvider: { ExternalModelServer.defaultBaseURL },
            executableProvider: nil,
            environmentProvider: { ["PATH": "/usr/bin:/bin", "FD_REPORT_PATH": reportFile.path] },
            probe: { _ in FileManager.default.fileExists(atPath: reportFile.path) },
            sleep: { Thread.sleep(forTimeInterval: min($0, 0.02)) },
            pollInterval: 0.02,
            timeoutSecondsProvider: { 5 },
            isTestInstance: { true },
            onStarted: {
                stateLock.lock()
                startedCount += 1
                stateLock.unlock()
            },
            log: { _, _ in },
            callbackQueue: .main
        )

        var launchError: String?
        let exp = expectation(description: "fake qwenlocal launch completed")
        launcher.ensureRunning(done: { err in
            launchError = err
            exp.fulfill()
        })
        wait(for: [exp], timeout: 5)

        XCTAssertNil(launchError, "帶 POSIX_SPAWN_CLOEXEC_DEFAULT 的假 qwenlocal 應啟動成功")
        stateLock.lock()
        let finalStartedCount = startedCount
        stateLock.unlock()
        XCTAssertEqual(finalStartedCount, 1)

        let reportText = try String(contentsOf: reportFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let childFDs = reportText.split(separator: " ").compactMap { Int($0) }
        XCTAssertEqual(childFDs, [0, 1, 2], "子程序只應看到 0、1、2，實際：\(childFDs)")
        XCTAssertFalse(childFDs.contains(Int(leakPipe[0])), "父程序 leakPipe[0] 不得洩漏給子程序")
        XCTAssertFalse(childFDs.contains(Int(leakPipe[1])), "父程序 leakPipe[1] 不得洩漏給子程序")
    }

    // MARK: - A4: logit_bias 只附在 rawModelID 轉小寫以 qwen4 開頭的外部模型

    func testA4LogitBiasAttachedOnlyForQwen4ExternalModels() throws {
        let dir = try makeTempDir("a4-logit-bias-filter")
        let biasFile = dir.appendingPathComponent("zhtw-bias.json")
        try #"{"11": 2.0, "22": -3.5}"#.write(to: biasFile, atomically: true, encoding: .utf8)

        let savedBiasPath = LocalBridge.testLogitBiasPath
        LocalBridge.testLogitBiasPath = biasFile.path
        defer { LocalBridge.testLogitBiasPath = savedBiasPath }

        let savedOpenCCOverride = S2T.testOpenCCExecutableOverride
        S2T.testOpenCCExecutableOverride = "/nonexistent/opencc"
        S2T.clearOpenCCCache()
        defer {
            S2T.openCC.drainPrewarmForTest()
            S2T.testOpenCCExecutableOverride = savedOpenCCOverride
            S2T.clearOpenCCCache()
        }

        func captureBody(for model: String) throws -> [String: Any] {
            let bridge = makeExternalBridge(dir: dir, model: model)
            defer { bridge.close() }
            var captured: [String: Any]?
            bridge.sseFactory = { request, _, onEvent, onDone in
                captured = try? self.decodeBody(request)
                onEvent(["choices": [["delta": ["content": "ok"], "finish_reason": "stop"]]])
                onDone(nil)
                return nil
            }
            sendUserMessage(bridge, text: "hi")
            return try XCTUnwrap(captured)
        }

        let qwenBody = try captureBody(for: "ext:qwen4-35b-a3b-custom-qwen4-zhtw")
        let qwenBias = try XCTUnwrap(qwenBody["logit_bias"] as? [String: Double], "qwen4 模型應附 logit_bias")
        XCTAssertEqual(qwenBias["11"], 2.0)
        XCTAssertEqual(qwenBias["22"], -3.5)

        let qwenUpperBody = try captureBody(for: "ext:Qwen4-7B-Instruct")
        XCTAssertNotNil(qwenUpperBody["logit_bias"], "大寫開頭 Qwen4 轉小寫後仍以 qwen4 開頭，應附 logit_bias")

        let llamaBody = try captureBody(for: "ext:llama-3-8b")
        XCTAssertNil(llamaBody["logit_bias"], "非 qwen4 外部模型（llama-3-8b）不應附 logit_bias")
        XCTAssertEqual((llamaBody["top_k"] as? NSNumber)?.intValue, 20, "取樣參數應維持現狀不動")
    }

    // MARK: - A5: --state-dir 與 XCTest 下 path == nil 不讀家目錄預設 logit_bias

    func testA5ExternalLogitBiasDoesNotReadDefaultPathUnderStateDirOrXCTest() throws {
        let dir = try makeTempDir("a5-logit-bias-isolation")
        let fakeDefaultFile = dir.appendingPathComponent("fake-home-bias.json")
        try #"{"77": 1.5}"#.write(to: fakeDefaultFile, atomically: true, encoding: .utf8)

        let savedBiasPath = LocalBridge.testLogitBiasPath
        LocalBridge.testLogitBiasPath = nil
        defer { LocalBridge.testLogitBiasPath = savedBiasPath }

        // 對照：正式非測試行程（無 --state-dir、無 XCTest 環境）會讀預設路徑
        let normalResult = LocalBridge.externalLogitBias(
            path: nil,
            defaultPath: fakeDefaultFile.path,
            arguments: ["Workbench"],
            environment: [:],
            isTestProcess: false
        )
        XCTAssertEqual(normalResult?["77"], 1.5)

        // 1. 帶 --state-dir 且無測試掛鉤路徑 → 回 nil，不讀預設檔
        XCTAssertNil(
            LocalBridge.externalLogitBias(
                path: nil,
                defaultPath: fakeDefaultFile.path,
                arguments: ["Workbench", "--state-dir", dir.path],
                environment: [:],
                isTestProcess: false
            ),
            "--state-dir 實例在 path == nil 時不得讀預設路徑"
        )

        // 2. 帶 XCTestConfigurationFilePath 且 path == nil、testLogitBiasPath == nil → 回 nil
        XCTAssertNil(
            LocalBridge.externalLogitBias(
                path: nil,
                defaultPath: fakeDefaultFile.path,
                arguments: ["Workbench"],
                environment: ["XCTestConfigurationFilePath": "/tmp/mock.xctestconfiguration"],
                isTestProcess: false
            ),
            "XCTestConfigurationFilePath 存在且未設測試路徑時不得讀預設路徑"
        )

        // 3. 實際 xctest 行程預設呼叫（不依賴是否有設 XCTestConfigurationFilePath）→ 回 nil
        XCTAssertNil(
            LocalBridge.externalLogitBias(path: nil, defaultPath: fakeDefaultFile.path),
            "單元測試行程未設測試路徑時不得讀預設路徑"
        )

        // 4. 明確傳入 path 測試掛鉤仍正常讀取
        let explicit = LocalBridge.externalLogitBias(
            path: fakeDefaultFile.path,
            arguments: ["Workbench", "--state-dir", dir.path],
            environment: ["XCTestConfigurationFilePath": "/tmp/mock.xctestconfiguration"]
        )
        XCTAssertEqual(explicit?["77"], 1.5)

        // 5. 端對端：單元測試中 testLogitBiasPath == nil 時，外部 Qwen4 請求不附家目錄 logit_bias
        let savedOpenCCOverride = S2T.testOpenCCExecutableOverride
        S2T.testOpenCCExecutableOverride = "/nonexistent/opencc"
        S2T.clearOpenCCCache()
        defer {
            S2T.openCC.drainPrewarmForTest()
            S2T.testOpenCCExecutableOverride = savedOpenCCOverride
            S2T.clearOpenCCCache()
        }

        let bridge = makeExternalBridge(dir: dir)
        defer { bridge.close() }
        var capturedBody: [String: Any]?
        bridge.sseFactory = { request, _, onEvent, onDone in
            capturedBody = try? self.decodeBody(request)
            onEvent(["choices": [["delta": ["content": "ok"], "finish_reason": "stop"]]])
            onDone(nil)
            return nil
        }
        sendUserMessage(bridge, text: "hi")
        XCTAssertNil(try XCTUnwrap(capturedBody)["logit_bias"], "單元測試未設 testLogitBiasPath 時不得讀家目錄 logit_bias")
    }

    // MARK: - A6: 外部 SSE 串流改用 300 秒閒置＋24 小時總時限；探測與內建設定不變

    func testA6StreamingSessionConfigurationAndRequestTimeouts() throws {
        // 1. 新增的外部串流設定
        let streaming = ExternalModelServer.makeStreamingURLSessionConfiguration()
        XCTAssertEqual(streaming.timeoutIntervalForRequest, 300, accuracy: 1e-9)
        XCTAssertGreaterThanOrEqual(streaming.timeoutIntervalForResource, 3600)
        XCTAssertEqual(streaming.timeoutIntervalForResource, 24 * 3600, accuracy: 1e-9)
        XCTAssertNotNil(streaming.connectionProxyDictionary)
        XCTAssertTrue(streaming.connectionProxyDictionary?.isEmpty == true)
        XCTAssertFalse(streaming.httpShouldSetCookies)
        XCTAssertNil(streaming.urlCache)

        // 2. SSE.makeSessionConfiguration（外部 noProxyAndNoRedirect = true）使用串流設定，不再把 timeout 壓成總時限
        let extSSEConfig = SSE.makeSessionConfiguration(timeout: 600, noProxyAndNoRedirect: true)
        XCTAssertEqual(extSSEConfig.timeoutIntervalForRequest, 300, accuracy: 1e-9)
        XCTAssertGreaterThanOrEqual(extSSEConfig.timeoutIntervalForResource, 3600)
        XCTAssertTrue(extSSEConfig.connectionProxyDictionary?.isEmpty == true)

        // 3. 探測用的 makeURLSessionConfiguration 不變
        let probe = ExternalModelServer.makeURLSessionConfiguration(timeout: 2)
        XCTAssertEqual(probe.timeoutIntervalForRequest, 2, accuracy: 1e-9)
        XCTAssertEqual(probe.timeoutIntervalForResource, 2, accuracy: 1e-9)
        XCTAssertTrue(probe.connectionProxyDictionary?.isEmpty == true)

        // 4. 內建模型 SSE 設定維持 URLSessionConfiguration.ephemeral
        let builtinSSEConfig = SSE.makeSessionConfiguration(timeout: 600, noProxyAndNoRedirect: false)
        let ephemeral = URLSessionConfiguration.ephemeral
        XCTAssertEqual(builtinSSEConfig.timeoutIntervalForRequest, ephemeral.timeoutIntervalForRequest, accuracy: 1e-9)
        XCTAssertEqual(builtinSSEConfig.timeoutIntervalForResource, ephemeral.timeoutIntervalForResource, accuracy: 1e-9)
        XCTAssertNil(builtinSSEConfig.connectionProxyDictionary)

        // 5. 請求 timeoutInterval：外部為 300 秒，內建維持 600 秒
        let dir = try makeTempDir("a6-request-timeout")
        let savedOpenCCOverride = S2T.testOpenCCExecutableOverride
        S2T.testOpenCCExecutableOverride = "/nonexistent/opencc"
        S2T.clearOpenCCCache()
        defer {
            S2T.openCC.drainPrewarmForTest()
            S2T.testOpenCCExecutableOverride = savedOpenCCOverride
            S2T.clearOpenCCCache()
        }

        let extBridge = makeExternalBridge(dir: dir)
        defer { extBridge.close() }
        var extRequest: URLRequest?
        extBridge.sseFactory = { request, _, onEvent, onDone in
            extRequest = request
            onEvent(["choices": [["delta": ["content": "ok"], "finish_reason": "stop"]]])
            onDone(nil)
            return nil
        }
        sendUserMessage(extBridge, text: "hi")
        XCTAssertEqual(try XCTUnwrap(extRequest).timeoutInterval, 300, accuracy: 1e-9, "外部模型 URLRequest timeoutInterval 應為 300 秒")

        let mlxBridge = makeMlxBridge(dir: dir)
        defer { mlxBridge.close() }
        var mlxRequest: URLRequest?
        mlxBridge.sseFactory = { request, _, onEvent, onDone in
            mlxRequest = request
            onEvent(["choices": [["delta": ["content": "ok"], "finish_reason": "stop"]]])
            onDone(nil)
            return nil
        }
        sendUserMessage(mlxBridge, text: "hi")
        XCTAssertEqual(try XCTUnwrap(mlxRequest).timeoutInterval, 600, accuracy: 1e-9, "內建模型 URLRequest timeoutInterval 應維持 600 秒")
    }

    // MARK: - A9: 手動啟動伺服器探測成功放行時也呼叫 onStarted()

    func testA9ProbeSuccessOnAlreadyRunningServerCallsOnStarted() {
        // 情境 1：首次探測即成功
        let lock1 = NSLock()
        var onStartedCount1 = 0
        var onStartingCount1 = 0
        var execQueried1 = false

        let launcher1 = ExternalServerLauncher(
            baseURLProvider: { ExternalModelServer.defaultBaseURL },
            executableProvider: {
                lock1.lock(); execQueried1 = true; lock1.unlock()
                return nil
            },
            environmentProvider: { [:] },
            probe: { _ in true },
            sleep: { _ in },
            pollInterval: 0.01,
            isTestInstance: { true },
            onStarted: {
                lock1.lock(); onStartedCount1 += 1; lock1.unlock()
            },
            log: { _, _ in },
            callbackQueue: .main
        )

        var error1: String?
        let exp1 = expectation(description: "immediate probe success")
        launcher1.ensureRunning(
            onStarting: {
                lock1.lock(); onStartingCount1 += 1; lock1.unlock()
            },
            done: { err in
                error1 = err
                exp1.fulfill()
            }
        )
        wait(for: [exp1], timeout: 5)

        lock1.lock()
        let finalStarted1 = onStartedCount1
        let finalStarting1 = onStartingCount1
        let finalExecQueried1 = execQueried1
        lock1.unlock()

        XCTAssertNil(error1)
        XCTAssertEqual(finalStarted1, 1, "手動已啟動伺服器的探測成功路徑應呼叫 onStarted() 一次")
        XCTAssertEqual(finalStarting1, 0, "已在跑不應觸發 onStarting")
        XCTAssertFalse(finalExecQueried1, "已在跑不應啟動 qwenlocal")

        // 情境 2：第一次探測超時／忙碌，間隔重探第二次成功，同樣呼叫 onStarted() 一次
        let lock2 = NSLock()
        var probeCalls2 = 0
        var onStartedCount2 = 0
        var onStartingCount2 = 0

        let launcher2 = ExternalServerLauncher(
            baseURLProvider: { ExternalModelServer.defaultBaseURL },
            executableProvider: { nil },
            environmentProvider: { [:] },
            probe: { _ in
                lock2.lock()
                probeCalls2 += 1
                let count = probeCalls2
                lock2.unlock()
                return count >= 2
            },
            sleep: { _ in },
            pollInterval: 0.01,
            isTestInstance: { true },
            onStarted: {
                lock2.lock(); onStartedCount2 += 1; lock2.unlock()
            },
            log: { _, _ in },
            callbackQueue: .main
        )

        var error2: String?
        let exp2 = expectation(description: "retry probe success")
        launcher2.ensureRunning(
            onStarting: {
                lock2.lock(); onStartingCount2 += 1; lock2.unlock()
            },
            done: { err in
                error2 = err
                exp2.fulfill()
            }
        )
        wait(for: [exp2], timeout: 5)

        lock2.lock()
        let finalStarted2 = onStartedCount2
        let finalStarting2 = onStartingCount2
        let finalProbeCalls2 = probeCalls2
        lock2.unlock()

        XCTAssertNil(error2)
        XCTAssertEqual(finalProbeCalls2, 2)
        XCTAssertEqual(finalStarted2, 1, "重探成功放行路徑也應呼叫 onStarted() 一次")
        XCTAssertEqual(finalStarting2, 0)
    }
}
