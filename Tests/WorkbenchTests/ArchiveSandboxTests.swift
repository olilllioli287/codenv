import Foundation
import XCTest
@testable import Workbench

/// 封存摘要：沙盒聊天室的對話不能在沙盒外交給模型。
/// 「種類 × 動作 → 該留下的資料」（對話紀錄、封存項、README）每一格都在這裡測：
///   一般／沙盒 × 有摘要／沒有可摘要的內容／摘要失敗／寫到一半 App 結束
final class ArchiveSandboxTests: XCTestCase {
    private enum Outcome: String, CaseIterable { case summary = "有摘要", nothing = "沒有可摘要的內容", failure = "摘要失敗", quit = "寫到一半結束" }

    private struct Fixture { let store: Store; let chat: Conversation; let transcript: URL; let bytes: Data; let dir: URL; let output: URL; let gate: URL; let nonoArgs: URL; let claudeArgs: URL }

    private var logs: [String] = []
    private var oldPrepare = Handoff.prepareSandbox

    override func setUp() {
        super.setUp()
        logs = []
        oldPrepare = Handoff.prepareSandbox
        EventLog.testSink = { [weak self] _, message in DispatchQueue.main.async { self?.logs.append(message) } }
        ArchiveReadme.resetStateForTest()
        Store.closed = []
    }

    override func tearDown() {
        ArchiveReadme.resetStateForTest()
        Handoff.prepareSandbox = oldPrepare
        Handoff.unitTestCLI = nil
        Handoff.claudeTimeout = 300
        Handoff.resetQuitForTest()
        EventLog.testSink = nil
        Store.closed = []
        super.tearDown()
    }

    private func script(_ url: URL, _ body: String) throws {
        try Data(("#!/bin/sh\n" + body + "\n").utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    private func makeFixture(sandbox: Bool, _ outcome: Outcome) throws -> Fixture {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("archive-sandbox-\(UUID().uuidString)", isDirectory: true)
        let output = dir.appendingPathComponent("chat-archive", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        ArchiveReadme.testOutputDirectory = output

        let store = Store(directory: dir)
        let project = store.addProject(path: dir.appendingPathComponent("專案").path)
        let chat = store.createConversation(in: project.id)
        store.rename(chat.id, to: "機密討論", byUser: true)
        store.setSandbox(chat.id, sandbox)
        let saved = try XCTUnwrap(store.conversation(chat.id))
        let transcript = ContextMonitor.transcript(saved, path: store.workingDirectory(for: saved))
        try FileManager.default.createDirectory(at: transcript.deletingLastPathComponent(), withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: transcript.deletingLastPathComponent()) }
        var rows: [[String: Any]] = [["type": "system", "subtype": "init"]]
        if outcome != .nothing {
            rows += [["type": "user", "message": ["role": "user", "content": "沙盒裡的機密內容"]],
                     ["type": "assistant", "message": ["role": "assistant", "content": [["type": "text", "text": "決定採用方案 A。"]]]]]
        }
        let bytes = Data(try rows.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }.joined(separator: "\n").utf8) + Data("\n".utf8)
        try bytes.write(to: transcript)

        // 假 nono 記下參數再執行後面的東西；假 claude 照情境成功、失敗、或等到 gate 出現才回
        let nono = dir.appendingPathComponent("nono"), claude = dir.appendingPathComponent("claude")
        let nonoArgs = dir.appendingPathComponent("nono-args"), claudeArgs = dir.appendingPathComponent("claude-args"), gate = dir.appendingPathComponent("gate")
        try script(nono, "printf '%s\\n' \"$@\" > '\(nonoArgs.path)'\nwhile [ \"$1\" != \"--\" ]; do shift; done\nshift\nINSIDE_FAKE_NONO=1 exec \"$@\"")
        let reply = outcome == .failure ? "{\"result\":\"額度用完了\",\"is_error\":true}" : "{\"result\":\"## 目標與結果\\n沙盒內寫的摘要\",\"is_error\":false}"
        try script(claude, "printf '%s\\n' \"inside=$INSIDE_FAKE_NONO token=$CLAUDE_CODE_OAUTH_TOKEN cwd=$(pwd)\" \"$@\" > '\(claudeArgs.path)'\n"
            + (outcome == .quit ? "n=0; while [ ! -e '\(gate.path)' ] && [ $n -lt 200 ]; do sleep 0.05; n=$((n+1)); done\n" : "") + "echo '\(reply.replacingOccurrences(of: "\\n", with: "\\\\n"))'")
        Handoff.unitTestCLI = claude.path
        Handoff.prepareSandbox = { _ in
            .success(.init(prefix: [nono.path, "run", "-s", "--profile", "/p.json", "--allow-cwd", "--"], env: ["CLAUDE_CODE_OAUTH_TOKEN": "sandbox-token"], longLived: true))
        }
        return Fixture(store: store, chat: saved, transcript: transcript, bytes: bytes, dir: dir, output: output, gate: gate, nonoArgs: nonoArgs, claudeArgs: claudeArgs)
    }

    /// 一般聊天室走的（沙盒外的）模型；回傳它收到幾次
    private func outsideModel(_ outcome: Outcome) -> () -> [Conversation] {
        final class Box { var calls: [Conversation] = [] }
        let box = Box()
        ArchiveReadme.testSummarizeHandler = { _, conversation, completion in
            box.calls.append(conversation)
            switch outcome {
            case .summary, .nothing: completion("## 目標與結果\n沙盒外寫的摘要", nil)
            case .failure: completion(nil, "本機模型摘要失敗")
            case .quit: break       // 一直沒回，就像 App 在這時結束
            }
        }
        return { box.calls }
    }

    private func wait(_ what: String, _ timeout: TimeInterval = 20, until done: () -> Bool) {
        let limit = Date().addingTimeInterval(timeout)
        while !done(), Date() < limit { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        XCTAssertTrue(done(), what)
    }

    private func readmes(_ fx: Fixture) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(at: fx.output, includingPropertiesForKeys: nil)) ?? []).compactMap { try? String(contentsOf: $0, encoding: .utf8) }
    }

    // MARK: - 整張表

    func testEveryKindAndOutcomeKeepsChatAndArchiveEntry() throws {
        for sandbox in [false, true] {
            for outcome in Outcome.allCases {
                let name = (sandbox ? "沙盒" : "一般") + "／" + outcome.rawValue
                ArchiveReadme.resetStateForTest()
                let fx = try makeFixture(sandbox: sandbox, outcome)
                let outside = outsideModel(outcome)
                fx.store.setArchived(fx.chat.id, true)
                if outcome == .quit {
                    if sandbox { wait("\(name)：沙盒裡的 claude 要開始跑") { FileManager.default.fileExists(atPath: fx.claudeArgs.path) } }
                    else { wait("\(name)：模型要開始跑") { !outside().isEmpty } }
                } else {
                    wait("\(name)：要收尾") { !ArchiveReadme.hasInFlightForTest(fx.chat.id) }
                }
                XCTAssertTrue(fx.store.saveNow(), name)      // 正常結束 App 時會做的那一次存檔

                // 對話紀錄：任何情況都不能動
                XCTAssertEqual(try Data(contentsOf: fx.transcript), fx.bytes, "\(name)：對話紀錄")
                // 封存項：重開後都還在、都是封存狀態
                let reopened = try XCTUnwrap(Store(directory: fx.dir).conversation(fx.chat.id), "\(name)：聊天室")
                XCTAssertEqual(reopened.manualArchive, true, "\(name)：封存狀態")
                XCTAssertEqual(reopened.title, "機密討論", name)
                XCTAssertEqual(reopened.sandbox, sandbox ? true : nil, name)
                XCTAssertEqual(reopened.archiveReadmeAt != nil, outcome == .summary, "\(name)：只有真的寫好摘要才算有")
                // 模型：沙盒的一次都不能在外面跑
                XCTAssertEqual(outside().count, sandbox || outcome == .nothing ? 0 : 1, "\(name)：沙盒外的模型")
                XCTAssertEqual(FileManager.default.fileExists(atPath: fx.nonoArgs.path), sandbox && outcome != .nothing, "\(name)：沙盒內的模型")

                // README
                let files = readmes(fx)
                switch (sandbox, outcome) {
                case (_, .summary):
                    XCTAssertEqual(files.count, 1, name)
                    XCTAssertTrue(files.first?.contains(sandbox ? "沙盒內寫的摘要" : "沙盒外寫的摘要") == true, "\(name)：\(files)")
                case (_, .nothing), (false, .failure), (false, .quit):
                    XCTAssertEqual(files, [], name)
                case (true, .failure):
                    XCTAssertEqual(files.count, 1, name)
                    XCTAssertTrue(files.first?.contains("沒有摘要") == true && files.first?.contains("額度用完了") == true, "\(name)：\(files)")
                case (true, .quit):
                    XCTAssertEqual(files.count, 1, name)
                    XCTAssertTrue(files.first?.contains("沒有摘要") == true && files.first?.contains("還沒寫完") == true, "\(name)：\(files)")
                }
                XCTAssertFalse(files.contains { $0.contains("沙盒裡的機密內容") }, "\(name)：README 不放對話原文")
                FileManager.default.createFile(atPath: fx.gate.path, contents: nil)
                if sandbox { wait("\(name)：背景程序收掉") { !ArchiveReadme.hasInFlightForTest(fx.chat.id) } }
            }
        }
    }

    // MARK: - 沙盒的細節

    func testSandboxedSummaryRunsClaudeInsideSandboxWithoutTools() throws {
        let fx = try makeFixture(sandbox: true, .summary)
        _ = outsideModel(.summary)      // 萬一又走到沙盒外，也不會真的叫模型
        var preparedFor: [String] = []
        let prepare = Handoff.prepareSandbox
        Handoff.prepareSandbox = { preparedFor.append($0); return prepare($0) }
        fx.store.setArchived(fx.chat.id, true)
        wait("摘要寫好") { !ArchiveReadme.hasInFlightForTest(fx.chat.id) }
        let nono = try String(contentsOf: fx.nonoArgs, encoding: .utf8).split(separator: "\n").map(String.init)
        XCTAssertEqual(Array(nono.prefix(6)), ["run", "-s", "--profile", "/p.json", "--allow-cwd", "--"])
        let args = try String(contentsOf: fx.claudeArgs, encoding: .utf8)
        XCTAssertTrue(args.hasPrefix("inside=1 token=sandbox-token "), args)
        for flag in ["-p", "--no-session-persistence", "--tools", "--strict-mcp-config"] { XCTAssertTrue(args.contains("\n\(flag)\n"), "\(flag)：\(args)") }
        XCTAssertFalse(args.contains("--resume"), "只給遮過的摘錄，不必讓它讀整段紀錄")
        XCTAssertEqual(preparedFor.count, 1)
        XCTAssertFalse(preparedFor.contains(fx.store.workingDirectory(for: fx.chat)), "寫摘要不需要專案資料夾：不開放")
    }

    /// 沙盒開不起來：不跑任何模型，封存照樣成功，留下原因；修好之後再封存一次就補上，同一份換掉、不多一份
    func testSandboxThatCannotStartLeavesReasonAndCanBeFilledInLater() throws {
        let fx = try makeFixture(sandbox: true, .summary)
        let outside = outsideModel(.summary), prepare = Handoff.prepareSandbox
        Handoff.prepareSandbox = { _ in .failure(.text("找不到 nono")) }
        fx.store.setArchived(fx.chat.id, true)
        wait("失敗也要收尾") { !ArchiveReadme.hasInFlightForTest(fx.chat.id) }
        XCTAssertEqual(outside().count, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fx.claudeArgs.path), "claude 不可以在沙盒外執行")
        XCTAssertTrue(readmes(fx).first?.contains("找不到 nono") == true, "\(readmes(fx))")
        XCTAssertTrue(logs.contains { $0.contains("找不到 nono") }, "\(logs)")
        XCTAssertNil(ArchiveReadme.existingReadme(for: fx.chat.id), "沒有摘要的那份不能當成已經有 README")

        // 重開 codenv：不會自己又去跑；取消封存再封存一次才補
        XCTAssertTrue(fx.store.saveNow())
        ArchiveReadme.clearRetryState(for: fx.chat.id)
        Handoff.prepareSandbox = prepare
        let reopened = Store(directory: fx.dir)
        reopened.refreshActivity(); reopened.refreshActivity()
        XCTAssertFalse(ArchiveReadme.hasInFlightForTest(fx.chat.id))
        XCTAssertTrue(try XCTUnwrap(reopened.conversation(fx.chat.id)).manualArchive == true)
        reopened.setArchived(fx.chat.id, false)
        reopened.setArchived(fx.chat.id, true)
        wait("補上摘要") { !ArchiveReadme.hasInFlightForTest(fx.chat.id) }
        XCTAssertEqual(readmes(fx).count, 1, "原因那份換成摘要，不留兩份")
        XCTAssertTrue(readmes(fx).first?.contains("沙盒內寫的摘要") == true && readmes(fx).first?.contains("沒有摘要") == false, "\(readmes(fx))")
        XCTAssertNotNil(reopened.conversation(fx.chat.id)?.archiveReadmeAt)
        XCTAssertEqual(try Data(contentsOf: fx.transcript), fx.bytes)
    }

    /// 連原因都寫不進去（磁碟滿、位置被占住）：封存還是成功，紀錄裡有原因
    func testArchiveSucceedsEvenWhenReasonCannotBeWritten() throws {
        for prepared in [true, false] {
            ArchiveReadme.resetStateForTest()
            let fx = try makeFixture(sandbox: true, .summary)
            _ = outsideModel(.summary)
            let blocked = fx.dir.appendingPathComponent("blocked")
            try Data("不是資料夾".utf8).write(to: blocked)
            ArchiveReadme.testOutputDirectory = blocked
            if !prepared { Handoff.prepareSandbox = { _ in .failure(.text("找不到 nono")) } }
            logs = []
            fx.store.setArchived(fx.chat.id, true)
            wait("要收尾") { !ArchiveReadme.hasInFlightForTest(fx.chat.id) }
            XCTAssertTrue(fx.store.saveNow())
            XCTAssertEqual(Store(directory: fx.dir).conversation(fx.chat.id)?.manualArchive, true)
            XCTAssertNil(fx.store.conversation(fx.chat.id)?.archiveReadmeAt)
            XCTAssertEqual(try Data(contentsOf: blocked), Data("不是資料夾".utf8))
            XCTAssertTrue(logs.contains { $0.contains(prepared ? "寫入失敗" : "找不到 nono") }, "\(logs)")
        }
    }

    /// 沙盒旗標開著、模型卻是別家的（例如之後換過模型）：一樣不能送出去
    func testSandboxFlagWinsOverChatModel() throws {
        for model in ["codex:gpt-6", "agy:gemini-4-neon-high", "local:qwen"] {
            ArchiveReadme.resetStateForTest()
            let fx = try makeFixture(sandbox: true, .summary)
            let outside = outsideModel(.summary)
            var chat = fx.chat
            chat.model = model
            ArchiveReadme.generate(chat, transcript: fx.transcript) { _, _, _ in }
            wait("\(model)：要收尾") { !ArchiveReadme.hasInFlightForTest(chat.id) }
            XCTAssertEqual(outside().count, 0, model)
            XCTAssertTrue(FileManager.default.fileExists(atPath: fx.nonoArgs.path), model)
        }
    }

    // MARK: - App 結束、逾時

    /// 假 claude 換成不理 SIGTERM、還帶一個子程序的；回傳兩個 pid
    private func startStubbornSummary(_ fx: Fixture) throws -> [pid_t] {
        let pids = fx.dir.appendingPathComponent("pids")
        try script(URL(fileURLWithPath: try XCTUnwrap(Handoff.unitTestCLI)),
                   "trap '' TERM\n/bin/sleep 60 &\necho \"$$ $!\" > '\(pids.path).tmp'\nmv '\(pids.path).tmp' '\(pids.path)'\nwait")
        fx.store.setArchived(fx.chat.id, true)
        wait("沙盒裡的 claude 要開始跑") { FileManager.default.fileExists(atPath: pids.path) }
        let found = try String(contentsOf: pids, encoding: .utf8).split(whereSeparator: \.isWhitespace).compactMap { pid_t($0) }
        XCTAssertEqual(found.count, 2)
        addTeardownBlock { for pid in found where pid > 1 { kill(pid, SIGKILL) } }
        return found
    }

    private func gone(_ pid: pid_t) -> Bool { kill(pid, 0) != 0 && errno == ESRCH }

    /// App 結束：自己開的整組（nono、claude 和它的子程序）都要收掉，別人的不動；說明檔留著
    func testQuittingStopsOwnSummaryProcessGroupOnly() throws {
        let fx = try makeFixture(sandbox: true, .quit)
        _ = outsideModel(.quit)
        let other = Process()
        other.executableURL = URL(fileURLWithPath: "/bin/sleep")
        other.arguments = ["60"]
        try other.run()
        defer { other.terminate() }
        let pids = try startStubbornSummary(fx)

        let start = ProcessInfo.processInfo.systemUptime
        Handoff.stopAllForQuit(grace: 0.3)
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 3, "不能讓結束 App 卡住")
        let limit = Date().addingTimeInterval(3)
        while !pids.allSatisfy(gone), Date() < limit { usleep(20_000) }
        XCTAssertTrue(pids.allSatisfy(gone), "App 結束後還有孤兒程序：\(pids)")
        XCTAssertTrue(other.isRunning, "不是自己開的不能動")
        XCTAssertTrue(readmes(fx).first?.contains("還沒寫完") == true, "\(readmes(fx))")
        XCTAssertEqual(try Data(contentsOf: fx.transcript), fx.bytes)
        wait("背景程序收掉") { !ArchiveReadme.hasInFlightForTest(fx.chat.id) }
    }

    /// 已經在結束了：不能再開新的（開了也沒有人收）
    func testNothingNewStartsWhileQuitting() throws {
        let dir = FileManager.default.temporaryDirectory
        XCTAssertNoThrow(try Handoff.runGrouped(script: "exit 0", directory: dir.path, timeout: 5, grace: 0.2))
        Handoff.stopAllForQuit(grace: 0.1)
        XCTAssertThrowsError(try Handoff.runGrouped(script: "exit 0", directory: dir.path, timeout: 5, grace: 0.2))
    }

    /// App 結束的流程真的有叫到
    func testAppTerminationCallsStopAll() throws {
        let main = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/Workbench/main.swift")
        let text = try String(contentsOf: main, encoding: .utf8)
        let body = try XCTUnwrap(text.components(separatedBy: "func applicationWillTerminate(").last?.components(separatedBy: "\n    }").first)
        XCTAssertTrue(body.contains("Handoff.stopAllForQuit()"))
    }

    /// 卡住不回：時間到就收掉整組、留下原因
    func testTimeoutLeavesReasonAndNoProcess() throws {
        Handoff.claudeTimeout = 1
        let fx = try makeFixture(sandbox: true, .quit)
        let outside = outsideModel(.quit)
        let pids = try startStubbornSummary(fx)
        wait("時間到要收尾", 30) { !ArchiveReadme.hasInFlightForTest(fx.chat.id) }
        XCTAssertTrue(pids.allSatisfy(gone), "\(pids)")
        XCTAssertTrue(readmes(fx).first?.contains("超過 5 分鐘") == true, "\(readmes(fx))")
        XCTAssertEqual(outside().count, 0)
    }

    // MARK: - 審查補的

    /// 測試環境：沿用產品的準備方式（沒換成假的）也不會碰真的鑰匙圈，更不會改用沙盒外的模型
    func testTestEnvironmentNeverRunsRealSecurityOrOutsideModel() throws {
        let fx = try makeFixture(sandbox: true, .summary)
        let outside = outsideModel(.summary), oldPath = NonoSandbox.securityPath
        defer { NonoSandbox.securityPath = oldPath; NonoSandbox.resetCacheForTest() }
        NonoSandbox.configureSecurityBinary(arguments: ["Workbench", "--security-bin", "/usr/bin/security"])
        XCTAssertEqual(NonoSandbox.securityPath, "/usr/bin/false", "指名要真的 security 也不行")
        // /usr/bin/true 一執行就是成功：回 false 代表暫存資料夾以外的程式根本沒有被執行
        NonoSandbox.securityPath = "/usr/bin/true"
        XCTAssertFalse(NonoSandbox.keychainExists(service: "codenv-unit-probe"))
        NonoSandbox.resetCacheForTest()
        XCTAssertNil(NonoSandbox.token(allowBlocking: true))

        Handoff.prepareSandbox = oldPrepare
        fx.store.setArchived(fx.chat.id, true)
        wait("要收尾") { !ArchiveReadme.hasInFlightForTest(fx.chat.id) }
        XCTAssertEqual(outside().count, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fx.claudeArgs.path))
        XCTAssertTrue(readmes(fx).first?.contains("沙盒沒有啟動") == true, "\(readmes(fx))")
    }

    /// 沙盒的權杖是預設帳號的：另外登入的帳號不跑，留下原因
    func testOtherAccountIsRefused() throws {
        let fx = try makeFixture(sandbox: true, .summary)
        let outside = outsideModel(.summary)
        var chat = fx.chat
        chat.claudeAccountID = UUID()
        ArchiveReadme.generate(chat, transcript: fx.transcript) { _, _, _ in }
        wait("要收尾") { !ArchiveReadme.hasInFlightForTest(chat.id) }
        XCTAssertEqual(outside().count, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fx.nonoArgs.path))
        XCTAssertTrue(readmes(fx).first?.contains("非預設帳號") == true, "\(readmes(fx))")
    }

    /// 說明檔不能蓋掉已經在那裡的檔（使用者自己放的、或舊的摘要）
    func testPlaceholderNeverOverwritesExistingFile() throws {
        let fx = try makeFixture(sandbox: true, .failure)
        _ = outsideModel(.failure)
        let day = DateFormatter(); day.locale = Locale(identifier: "en_US_POSIX"); day.dateFormat = "yyyy-MM-dd"
        ArchiveReadme.testNow = { Date(timeIntervalSince1970: 1_798_000_000) }
        let name = "\(day.string(from: Date(timeIntervalSince1970: 1_798_000_000)))-機密討論-\(fx.chat.id.uuidString.prefix(6).lowercased()).md"
        try FileManager.default.createDirectory(at: fx.output, withIntermediateDirectories: true)
        let mine = fx.output.appendingPathComponent(name)
        try Data("我自己寫的".utf8).write(to: mine)
        ArchiveReadme.generate(fx.chat, transcript: fx.transcript) { _, _, _ in }
        wait("要收尾") { !ArchiveReadme.hasInFlightForTest(fx.chat.id) }
        XCTAssertEqual(try String(contentsOf: mine, encoding: .utf8), "我自己寫的")
        XCTAssertEqual(readmes(fx).count, 2)
        XCTAssertEqual(readmes(fx).filter { $0.contains("沒有摘要") }.count, 1)
    }

    /// 一次封存三間：同時最多兩間，第三間之後的掃描補上，都在沙盒裡
    func testThirdSandboxChatWaitsAndIsFilledInLater() throws {
        let fx = try makeFixture(sandbox: true, .summary)
        let outside = outsideModel(.summary)
        fx.store.refreshActivity()
        var chats = [fx.chat]
        for i in 0..<2 {
            let c = fx.store.createConversation(in: fx.chat.projectID)
            fx.store.rename(c.id, to: "機密 \(i)", byUser: true)
            fx.store.setSandbox(c.id, true)
            let saved = try XCTUnwrap(fx.store.conversation(c.id))
            try fx.bytes.write(to: ContextMonitor.transcript(saved, path: fx.store.workingDirectory(for: saved)))
            chats.append(saved)
        }
        for c in chats { fx.store.setArchived(c.id, true) }
        XCTAssertFalse(ArchiveReadme.hasInFlightForTest(chats[2].id), "第三間先等")
        wait("前兩間寫好") { chats.prefix(2).allSatisfy { !ArchiveReadme.hasInFlightForTest($0.id) } }
        fx.store.refreshActivity()
        wait("第三間補上") { chats.allSatisfy { fx.store.conversation($0.id)?.archiveReadmeAt != nil } }
        XCTAssertEqual(readmes(fx).filter { $0.contains("沙盒內寫的摘要") }.count, 3)
        XCTAssertEqual(outside().count, 0)
    }

    /// README 第一行跟檔名用同一個清理過的標題：換行不能把標題切斷，空的要有名字
    func testReadmeHeadingUsesCleanTitle() throws {
        for sandbox in [false, true] {
            for (title, heading) in [("第一行\n第二行/路徑", "# 第一行_第二行_路徑"), ("  ", "# 聊天室")] {
                ArchiveReadme.resetStateForTest()
                let fx = try makeFixture(sandbox: sandbox, .summary)
                _ = outsideModel(.summary)
                var chat = fx.chat
                chat.title = title
                ArchiveReadme.generate(chat, transcript: fx.transcript) { _, _, _ in }
                wait("要收尾") { !ArchiveReadme.hasInFlightForTest(chat.id) }
                XCTAssertEqual(readmes(fx).first?.components(separatedBy: "\n").first, heading)
            }
        }
    }
}
