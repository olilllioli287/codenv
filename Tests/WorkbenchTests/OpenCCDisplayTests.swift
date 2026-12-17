import XCTest
@testable import Workbench

final class OpenCCDisplayTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("codenv-opencc-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        S2T.testOpenCCExecutableOverride = nil
        S2T.clearOpenCCCache()
    }

    override func tearDownWithError() throws {
        S2T.testOpenCCExecutableOverride = nil
        S2T.clearOpenCCCache()
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        try super.tearDownWithError()
    }

    private func makeScript(name: String, content: String) throws -> URL {
        let url = tempDir.appendingPathComponent(name)
        try content.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    private func makeFakeOpenCCScript(name: String = "fake-opencc", countFile: URL? = nil) throws -> URL {
        let countLine: String
        if let countFile {
            let escaped = countFile.path.replacingOccurrences(of: "'", with: "'\\''")
            countLine = """
            if (open(my $fh, ">>", '\(escaped)')) {
                print $fh "1\\n";
                close($fh);
            }
            """
        } else {
            countLine = ""
        }
        let script = """
        #!/usr/bin/perl
        use strict;
        use warnings;
        use utf8;
        binmode(STDIN, ":encoding(UTF-8)");
        binmode(STDOUT, ":encoding(UTF-8)");
        \(countLine)
        while (my $line = <STDIN>) {
            $line =~ s/复盘/復盤/g;
            $line =~ s/后来/後來/g;
            $line =~ s/台湾/臺灣/g;
            $line =~ s/这个问题/這個問題/g;
            print $line;
        }
        """
        return try makeScript(name: name, content: script)
    }

    private func invocationCount(at countFile: URL) -> Int {
        guard let text = try? String(contentsOf: countFile, encoding: .utf8) else { return 0 }
        return text.split(separator: "\n").count
    }

    func testOpenCCConvertsFullSentenceAndNormalizesTaiCharacter() throws {
        let script = try makeFakeOpenCCScript()
        let converter = S2T.OpenCCConverter(executableProvider: { script.path })

        let out = converter.convert("后来复盘台湾皇后")
        XCTAssertEqual(out, "後來復盤台灣皇后", "應套用 OpenCC 整句轉換，並將「臺」換成「台」，「皇后」維持不變")
    }

    func testFallbackToTableWhenOpenCCMissing() {
        let missingPath = tempDir.appendingPathComponent("nonexistent-opencc").path
        XCTAssertNil(S2T.findOpenCCExecutable(override: missingPath))

        let converter = S2T.OpenCCConverter(executableProvider: {
            S2T.findOpenCCExecutable(override: missingPath)
        })
        let sample = "这个问题后来复盘"
        XCTAssertEqual(converter.convert(sample), S2T.convert(sample))
        XCTAssertEqual(converter.convert(sample), "這個問題后來复盘")
    }

    func testFallbackToTableWhenOpenCCExitsNonZero() throws {
        let script = try makeScript(name: "fail-opencc", content: "#!/bin/sh\nexit 1\n")
        let converter = S2T.OpenCCConverter(executableProvider: { script.path })

        let sample = "这个问题后来复盘"
        XCTAssertEqual(converter.convert(sample), S2T.convert(sample))
    }

    func testFallbackToTableWhenOpenCCOutputsEmpty() throws {
        let script = try makeScript(name: "empty-opencc", content: "#!/bin/sh\ncat >/dev/null\nexit 0\n")
        let converter = S2T.OpenCCConverter(executableProvider: { script.path })

        let sample = "这个问题后来复盘"
        XCTAssertEqual(converter.convert(sample), S2T.convert(sample))
    }

    func testFallbackToTableWhenOpenCCTimesOut() throws {
        let script = try makeScript(name: "slow-opencc", content: "#!/bin/sh\nsleep 5\n")
        let converter = S2T.OpenCCConverter(executableProvider: { script.path }, timeoutSeconds: 0.25)

        let started = Date()
        let sample = "这个问题后来复盘"
        let out = converter.convert(sample)
        let elapsed = Date().timeIntervalSince(started)

        XCTAssertEqual(out, S2T.convert(sample))
        XCTAssertLessThan(elapsed, 2.0, "逾時後應立即終止程序並退回字表")
    }

    func testBreakerSkipsOpenCCAfterFailureThenRecoversAfterClear() throws {
        let countFile = tempDir.appendingPathComponent("breaker-count.log")
        let path = countFile.path.replacingOccurrences(of: "'", with: "'\\''")
        let script = try makeScript(name: "fail-count-opencc", content: "#!/bin/sh\necho 1 >> '\(path)'\nexit 1\n")
        let converter = S2T.OpenCCConverter(executableProvider: { script.path })

        _ = converter.convert("这个问题")
        _ = converter.convert("另外一段复盘")
        _ = converter.convert("第三段内容")
        XCTAssertEqual(invocationCount(at: countFile), 1, "opencc 失敗後冷卻期內不應再開程序")
        XCTAssertEqual(converter.convert("这个问题"), S2T.convert("这个问题"))

        converter.clearCache()
        _ = converter.convert("第四段")
        XCTAssertEqual(invocationCount(at: countFile), 2, "清除後斷路器重置，會再嘗試一次")
    }

    func testParagraphCacheAvoidsSecondInvocation() throws {
        let countFile = tempDir.appendingPathComponent("cache-count.log")
        let script = try makeFakeOpenCCScript(countFile: countFile)
        let converter = S2T.OpenCCConverter(executableProvider: { script.path })

        let first = converter.convert("后来复盘台湾")
        let second = converter.convert("后来复盘台湾")

        XCTAssertEqual(first, "後來復盤台灣")
        XCTAssertEqual(second, "後來復盤台灣")
        XCTAssertEqual(invocationCount(at: countFile), 1, "同一段落第二次轉換應命中快取，不重複開程序")
    }

    func testBatchConvertsMultipleParagraphsInSingleProcessCall() throws {
        let countFile = tempDir.appendingPathComponent("batch-count.log")
        let script = try makeFakeOpenCCScript(countFile: countFile)
        let converter = S2T.OpenCCConverter(executableProvider: { script.path })

        let multi = "后来复盘\n\n台湾\n后来复盘\n后来"
        let out = converter.convert(multi)
        XCTAssertEqual(out, "後來復盤\n\n台灣\n後來復盤\n後來")
        XCTAssertEqual(invocationCount(at: countFile), 1, "多段未命中應合併在單一 opencc 程序批次處理")

        // 之後單獨再轉已快取的段落，不應再開程序
        XCTAssertEqual(converter.convert("后来复盘\n台湾"), "後來復盤\n台灣")
        XCTAssertEqual(invocationCount(at: countFile), 1)
    }

    func testFallbackToTableWhenLineCountMismatches() throws {
        let script = try makeScript(
            name: "mismatch-opencc",
            content: "#!/bin/sh\ncat >/dev/null\nprintf '第一行\\n多出來的一行\\n第三行\\n'\n"
        )
        let converter = S2T.OpenCCConverter(executableProvider: { script.path })

        let sample = "这个问题后来\n软件复盘"
        XCTAssertEqual(converter.convert(sample), S2T.convert(sample))
        XCTAssertEqual(converter.convert(sample), "這個問題后來\n軟件复盘")
    }

    func testCacheEvictionRespectsLimit() throws {
        let countFile = tempDir.appendingPathComponent("evict-count.log")
        let script = try makeFakeOpenCCScript(countFile: countFile)
        let converter = S2T.OpenCCConverter(executableProvider: { script.path }, maxCacheEntries: 2)

        XCTAssertEqual(converter.convert("后来"), "後來")
        XCTAssertEqual(converter.convert("复盘"), "復盤")
        XCTAssertEqual(converter.convert("台湾"), "台灣")
        XCTAssertEqual(invocationCount(at: countFile), 3)

        // 「台湾」仍在快取中
        XCTAssertEqual(converter.convert("台湾"), "台灣")
        XCTAssertEqual(invocationCount(at: countFile), 3)

        // 最早的「后来」已被淘汰，會重新呼叫一次
        XCTAssertEqual(converter.convert("后来"), "後來")
        XCTAssertEqual(invocationCount(at: countFile), 4)
    }

    func testMainThreadProtectionAndBackgroundPrewarmInChatPane() throws {
        let countFile = tempDir.appendingPathComponent("chatpane-count.log")
        let script = try makeFakeOpenCCScript(countFile: countFile)
        S2T.testOpenCCExecutableOverride = script.path
        S2T.clearOpenCCCache()

        let rawObj: [String: Any] = [
            "type": "assistant",
            "message": [
                "role": "assistant",
                "content": [
                    ["type": "thinking", "thinking": "这个问题后来复盘"],
                    ["type": "text", "text": "后来去台湾复盘"]
                ]
            ]
        ]
        let rawData = try JSONSerialization.data(withJSONObject: rawObj)
        let rawLine = try XCTUnwrap(String(data: rawData, encoding: .utf8))

        // disabled 時不轉換
        XCTAssertEqual(ChatPane.applyDisplayS2TIfNeeded(rawLine, enabled: false, allowSyncOpenCC: true), rawLine)

        // 主執行緒路徑（allowSyncOpenCC: false）：不可同步呼叫 opencc，先回字表結果並排程背景預熱
        let mainThreadOut = ChatPane.applyDisplayS2TIfNeeded(rawLine, enabled: true, allowSyncOpenCC: false)
        let mainObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(mainThreadOut.utf8)) as? [String: Any])
        let mainBlocks = try XCTUnwrap((mainObj["message"] as? [String: Any])?["content"] as? [[String: Any]])
        XCTAssertEqual(mainBlocks[0]["thinking"] as? String, "這個問題后來复盘")
        XCTAssertEqual(mainBlocks[1]["text"] as? String, "后來去台湾复盘")

        // 等背景預熱完成後，再走主執行緒路徑應直接命中快取、拿到 OpenCC 結果且不再多開程序
        S2T.openCC.drainPrewarmForTest()
        let countAfterPrewarm = invocationCount(at: countFile)
        XCTAssertGreaterThanOrEqual(countAfterPrewarm, 1)

        let cachedOut = ChatPane.applyDisplayS2TIfNeeded(rawLine, enabled: true, allowSyncOpenCC: false)
        let cachedObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(cachedOut.utf8)) as? [String: Any])
        let cachedBlocks = try XCTUnwrap((cachedObj["message"] as? [String: Any])?["content"] as? [[String: Any]])
        XCTAssertEqual(cachedBlocks[0]["thinking"] as? String, "這個問題後來復盤")
        XCTAssertEqual(cachedBlocks[1]["text"] as? String, "後來去台灣復盤")
        XCTAssertEqual(invocationCount(at: countFile), countAfterPrewarm, "快取命中後不應再開程序")
    }

    func testFindOpenCCExecutablePriorityOrder() {
        let homebrew = "/opt/homebrew/bin/opencc"
        let usrLocal = "/usr/local/bin/opencc"
        let customPath = "/custom/bin/opencc"

        XCTAssertEqual(
            S2T.findOpenCCExecutable(
                override: nil,
                environmentProvider: { ["PATH": "/custom/bin"] },
                isExecutable: { $0 == homebrew || $0 == usrLocal || $0 == customPath }
            ),
            homebrew
        )
        XCTAssertEqual(
            S2T.findOpenCCExecutable(
                override: nil,
                environmentProvider: { ["PATH": "/custom/bin"] },
                isExecutable: { $0 == usrLocal || $0 == customPath }
            ),
            usrLocal
        )
        XCTAssertEqual(
            S2T.findOpenCCExecutable(
                override: nil,
                environmentProvider: { ["PATH": "/empty:/custom/bin"] },
                isExecutable: { $0 == customPath }
            ),
            customPath
        )
        // override 指向不存在路徑時不得退回系統路徑
        XCTAssertNil(
            S2T.findOpenCCExecutable(
                override: "/does/not/exist",
                environmentProvider: { ["PATH": "/custom/bin"] },
                isExecutable: { $0 == homebrew }
            )
        )
    }
}
