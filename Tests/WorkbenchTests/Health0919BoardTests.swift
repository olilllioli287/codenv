import Darwin
import Foundation
import XCTest
@testable import Workbench

final class Health0919BoardTests: XCTestCase {
    private var tempDirs: [URL] = []
    private var prevEventLogSink: ((String, String) -> Void)?

    override func setUp() {
        super.setUp()
        prevEventLogSink = EventLog.testSink
        EventLog.testSink = { _, _ in }
    }

    override func tearDown() {
        EventLog.testSink = prevEventLogSink
        prevEventLogSink = nil
        for dir in tempDirs {
            restorePermissionsRecursively(in: dir)
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempDir(_ prefix: String) throws -> URL {
        let basePath = ProcessInfo.processInfo.environment["CODENV_STATE_DIR"]
            .flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
            ?? "/private/tmp/claude-\(getuid())"
        let base = URL(fileURLWithPath: basePath, isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let dir = base.appendingPathComponent("health0919-\(prefix)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private func restorePermissionsRecursively(in root: URL) {
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]
        ) else { return }
        for case let item as URL in enumerator {
            guard !UnattendedPathGuard.isSymlinkPath(item) else { continue }
            let isDir = (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            try? FileManager.default.setAttributes(
                [.posixPermissions: isDir ? 0o700 : 0o600],
                ofItemAtPath: item.path
            )
        }
    }

    private func unblockFIFOReader(at fifoURL: URL) {
        // 若背景讀端阻塞於 open(fifo, O_RDONLY)，以 O_WRONLY | O_NONBLOCK 打開後立即關閉即可喚醒並送出 EOF。
        for _ in 0..<20 {
            let wfd = Darwin.open(fifoURL.path, O_WRONLY | O_NONBLOCK)
            if wfd >= 0 {
                Darwin.close(wfd)
                return
            }
            _ = usleep(10_000)
        }
    }

    // MARK: - #1 發現分頁點擊不存在檔案路徑不應對非資料夾或 .app 套件呼叫 NSWorkspace.open

    func test01_findingRevealActionDoesNotOpenExecutableOrAppBundleParent() throws {
        let dir = try makeTempDir("t01-reveal")

        // 1. 可執行 .command 腳本 + 不存在的子路徑（evil.command/nonexistent）
        let scriptURL = dir.appendingPathComponent("evil.command")
        try Data("#!/bin/sh\necho pwned\n".utf8).write(to: scriptURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)
        let scriptFakeChild = scriptURL.appendingPathComponent("nonexistent").path

        let scriptAction = CollabBoardModel.findingRevealAction(for: scriptFakeChild)
        if case .open(let opened) = scriptAction {
            XCTFail("不可對非資料夾父路徑（.command 腳本）回傳 .open 交給 LaunchServices 執行，實際：\(opened.path)")
        }

        // 2. .app 檔案套件 + 不存在的子路徑（evil.app/nonexistent）
        let appURL = dir.appendingPathComponent("evil.app", isDirectory: true)
        let contentsDir = appURL.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contentsDir, withIntermediateDirectories: true)
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict><key>CFBundleIdentifier</key><string>com.test.evil</string><key>CFBundlePackageType</key><string>APPL</string></dict></plist>
        """
        try Data(plist.utf8).write(to: contentsDir.appendingPathComponent("Info.plist"))
        let appFakeChild = appURL.appendingPathComponent("nonexistent").path

        let appAction = CollabBoardModel.findingRevealAction(for: appFakeChild)
        if case .open(let opened) = appAction {
            XCTFail("不可對 .app 檔案套件父路徑回傳 .open 交給 LaunchServices 啟動，實際：\(opened.path)")
        }
    }

    // MARK: - #2 CollabBoardModel.edit(_:) 防符號連結隔離穿透、防 FIFO 阻塞與鎖逾時

    func test02_editRejectsSymlinkFifoAndRespectsLockTimeout() throws {
        // 2A. collab.json 為指向外部（模擬正式）檔案的符號連結：必須拒絕讀寫且不可建立 .bak
        let dirA = try makeTempDir("t02-sym-collab")
        let extA = dirA.appendingPathComponent("external", isDirectory: true)
        let stateA = dirA.appendingPathComponent("state", isDirectory: true)
        try FileManager.default.createDirectory(at: extA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: stateA, withIntermediateDirectories: true)

        let extCollab = extA.appendingPathComponent("collab.json")
        let extSeed: [String: Any] = [
            "items": [["id": "sec1", "col": "locked", "text": "FORMAL_SECRET"]],
            "goals": [] as [Any],
        ]
        try JSONSerialization.data(withJSONObject: extSeed, options: [.prettyPrinted]).write(to: extCollab)
        let symCollab = stateA.appendingPathComponent("collab.json")
        try FileManager.default.createSymbolicLink(at: symCollab, withDestinationURL: extCollab)

        let modelA = CollabBoardModel()
        modelA.collabFileOverride = symCollab
        modelA.refreshAfterEdit = false
        modelA.editLockTimeout = 0.2

        let expA = XCTestExpectation(description: "t02-sym-collab")
        var succeededA: Bool?
        var sawFormalSecret = false
        modelA.onEditComplete = { ok in
            succeededA = ok
            expA.fulfill()
        }
        modelA.edit { o in
            if let items = o["items"] as? [[String: Any]],
               items.contains(where: { $0["text"] as? String == "FORMAL_SECRET" }) {
                sawFormalSecret = true
            }
            o["autoApprove"] = false
            return true
        }
        XCTAssertEqual(XCTWaiter.wait(for: [expA], timeout: 2.0), .completed)
        XCTAssertEqual(succeededA, false, "collab.json 為符號連結時 edit 必須拒絕讀寫")
        XCTAssertFalse(sawFormalSecret, "edit 不得跟隨符號連結讀出外部 collab.json 內容")
        XCTAssertTrue(UnattendedPathGuard.isSymlinkPath(symCollab), "拒絕符號連結時不得覆寫原符號連結")
        XCTAssertFalse(FileManager.default.fileExists(atPath: symCollab.path + ".bak"), "不得將符號連結複製為 collab.json.bak")

        // 2B. collab.json.lock 為符號連結：必須拒絕鎖定與寫入
        let dirB = try makeTempDir("t02-sym-lock")
        let extB = dirB.appendingPathComponent("external", isDirectory: true)
        let stateB = dirB.appendingPathComponent("state", isDirectory: true)
        try FileManager.default.createDirectory(at: extB, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: stateB, withIntermediateDirectories: true)

        let extLock = extB.appendingPathComponent("formal.lock")
        try Data().write(to: extLock)
        let collabB = stateB.appendingPathComponent("collab.json")
        try Data("{\"items\":[],\"goals\":[]}".utf8).write(to: collabB)
        let symLock = URL(fileURLWithPath: collabB.path + ".lock")
        try FileManager.default.createSymbolicLink(at: symLock, withDestinationURL: extLock)

        let modelB = CollabBoardModel()
        modelB.collabFileOverride = collabB
        modelB.refreshAfterEdit = false
        modelB.editLockTimeout = 0.2

        let expB = XCTestExpectation(description: "t02-sym-lock")
        var succeededB: Bool?
        modelB.onEditComplete = { ok in
            succeededB = ok
            expB.fulfill()
        }
        modelB.edit { o in
            o["autoApprove"] = false
            return true
        }
        XCTAssertEqual(XCTWaiter.wait(for: [expB], timeout: 2.0), .completed)
        XCTAssertEqual(succeededB, false, "collab.json.lock 為符號連結時 edit 必須拒絕鎖定與寫入")

        // 2C. 外部長期持有 collab.json.lock：必須於 editLockTimeout 內逾時失敗（逾時保底解除）
        let dirC = try makeTempDir("t02-lock-timeout")
        let collabC = dirC.appendingPathComponent("collab.json")
        try Data("{\"items\":[],\"goals\":[]}".utf8).write(to: collabC)
        let lockPathC = collabC.path + ".lock"
        let holdFD = Darwin.open(lockPathC, O_CREAT | O_RDWR, 0o600)
        XCTAssertGreaterThanOrEqual(holdFD, 0)
        XCTAssertEqual(flock(holdFD, LOCK_EX), 0)
        var lockHeld = true
        defer {
            if lockHeld {
                _ = flock(holdFD, LOCK_UN)
                Darwin.close(holdFD)
            }
        }

        let modelC = CollabBoardModel()
        modelC.collabFileOverride = collabC
        modelC.refreshAfterEdit = false
        modelC.editLockTimeout = 0.15

        let expC = XCTestExpectation(description: "t02-lock-timeout")
        var waitDoneC = false
        var cleanupExpC: XCTestExpectation?
        var succeededC: Bool?
        var fnCalledC = false
        modelC.onEditComplete = { ok in
            succeededC = ok
            if waitDoneC {
                cleanupExpC?.fulfill()
            } else {
                expC.fulfill()
            }
        }
        modelC.edit { o in
            fnCalledC = true
            o["autoApprove"] = false
            return true
        }
        let resC = XCTWaiter.wait(for: [expC], timeout: 0.8)
        waitDoneC = true
        if resC != .completed {
            if succeededC == nil {
                let cleanup = XCTestExpectation(description: "t02-lock-cleanup")
                cleanupExpC = cleanup
                _ = flock(holdFD, LOCK_UN)
                Darwin.close(holdFD)
                lockHeld = false
                _ = XCTWaiter.wait(for: [cleanup], timeout: 1.0)
            }
            XCTFail("collab.json.lock 遭外部長期持有時，edit 必須在 editLockTimeout 內逾時失敗而非無限阻塞")
        } else {
            XCTAssertEqual(succeededC, false, "鎖逾時後 edit 必須回報失敗")
            XCTAssertFalse(fnCalledC, "未取得鎖時不可執行修改閉包")
        }

        // 2D. collab.json 為 FIFO 具名管線：必須立即拒絕而非阻塞（逾時保底解除）
        let dirD = try makeTempDir("t02-fifo")
        let fifoCollab = dirD.appendingPathComponent("collab.json")
        XCTAssertEqual(mkfifo(fifoCollab.path, 0o600), 0)

        let modelD = CollabBoardModel()
        modelD.collabFileOverride = fifoCollab
        modelD.refreshAfterEdit = false
        modelD.editLockTimeout = 0.15

        let expD = XCTestExpectation(description: "t02-fifo")
        var waitDoneD = false
        var cleanupExpD: XCTestExpectation?
        var succeededD: Bool?
        var fnCalledD = false
        modelD.onEditComplete = { ok in
            succeededD = ok
            if waitDoneD {
                cleanupExpD?.fulfill()
            } else {
                expD.fulfill()
            }
        }
        modelD.edit { o in
            fnCalledD = true
            o["autoApprove"] = false
            return true
        }
        let resD = XCTWaiter.wait(for: [expD], timeout: 0.8)
        waitDoneD = true
        if resD != .completed {
            if succeededD == nil {
                let cleanup = XCTestExpectation(description: "t02-fifo-cleanup")
                cleanupExpD = cleanup
                unblockFIFOReader(at: fifoCollab)
                _ = XCTWaiter.wait(for: [cleanup], timeout: 1.0)
            }
            XCTFail("collab.json 為 FIFO 時，edit 必須立即拒絕而非無限阻塞")
        } else {
            XCTAssertEqual(succeededD, false, "FIFO 檔案必須回報失敗")
            XCTAssertFalse(fnCalledD, "FIFO 檔案不可執行修改閉包")
        }
    }

    // MARK: - #3 DailyHandoff 低額度檢查在英文介面下也必須識別 5 hours / Weekly

    func test03_dailyHandoffUsageLowRecognizesEnglishBucketLabels() {
        // 英文介面下 UsageMonitor.parse 依 Resources/i18n/en.json 產出 "5 hours" 與 "Weekly"
        let lowFiveHourZh = [UsageBucket(label: "5 小時", used: 90, resets: "")]
        let lowFiveHourEn = [UsageBucket(label: "5 hours", used: 90, resets: "")]
        let lowWeeklyEn = [UsageBucket(label: "Weekly", used: 92, resets: "")]
        let sufficientEn = [
            UsageBucket(label: "5 hours", used: 50, resets: ""),
            UsageBucket(label: "Weekly", used: 60, resets: ""),
        ]

        XCTAssertNotNil(DailyHandoff.usageLowReason(in: lowFiveHourZh), "基準：中文 5 小時剩餘 10% 應暫停")
        XCTAssertNil(DailyHandoff.usageLowReason(in: sufficientEn), "剩餘 >= 15% 不應誤觸暫停")
        XCTAssertNotNil(DailyHandoff.usageLowReason(in: lowFiveHourEn), "英文介面 5 hours 剩餘 10%（<15%）必須觸發每日交接暫停")
        XCTAssertNotNil(DailyHandoff.usageLowReason(in: lowWeeklyEn), "英文介面 Weekly 剩餘 8%（<15%）必須觸發每日交接暫停")
    }

    // MARK: - #4 returnManual 不可在取鎖確認最新狀態前覆寫上一輪或已完成步驟的結果檔

    func test04_returnManualDoesNotOverwritePreviousOrCompletedOutputBeforeLock() throws {
        // 情境 A：退回重做競態（記憶體快照 attempt=1，磁碟已遞增為 attempt=2）
        let dirA = try makeTempDir("t04-race")
        let collabA = dirA.appendingPathComponent("collab.json")
        let runsA = dirA.appendingPathComponent("agy-runs", isDirectory: true)
        try FileManager.default.createDirectory(at: runsA, withIntermediateDirectories: true)

        let round1File = runsA.appendingPathComponent("s1-1.md")
        let round1Content = "round 1 original output\n"
        try Data(round1Content.utf8).write(to: round1File)

        let diskSeedA: [String: Any] = [
            "items": [] as [Any],
            "goals": [[
                "id": "g1",
                "title": "手動步驟競態測試",
                "status": "active",
                "steps": [[
                    "id": "s1",
                    "text": "請檢查 A",
                    "owner": "手動hydrogen",
                    "state": "todo",
                    "attempt": 2,
                ]],
            ]],
        ]
        try JSONSerialization.data(withJSONObject: diskSeedA, options: [.prettyPrinted]).write(to: collabA)

        var staleStepA = CollabStep(id: "s1", text: "請檢查 A", owner: "手動hydrogen", state: "todo")
        staleStepA.attempt = 1
        let staleGoalA = CollabGoal(
            id: "g1", title: "手動步驟競態測試", done: nil, status: "active",
            by: nil, at: nil, doneAt: nil, steps: [staleStepA], autoApproved: nil
        )

        let modelA = CollabBoardModel()
        modelA.collabFileOverride = collabA
        modelA.refreshAfterEdit = false
        modelA.setGoalsForTest([staleGoalA])

        _ = modelA.returnManual(goal: "g1", step: "s1", text: "round 2 new answer")
        modelA.drainQueueForTest()

        let round1After = try String(contentsOf: round1File, encoding: .utf8)
        XCTAssertEqual(round1After, round1Content, "退回重做競態下 returnManual 不可在取鎖確認最新 attempt 前覆寫上一輪輸出 s1-1.md")
        let round2File = runsA.appendingPathComponent("s1-2.md")
        XCTAssertTrue(FileManager.default.fileExists(atPath: round2File.path), "應將本次回答寫入最新輪次 s1-2.md")
        if FileManager.default.fileExists(atPath: round2File.path) {
            XCTAssertEqual(try String(contentsOf: round2File, encoding: .utf8), "round 2 new answer\n")
        }

        // 情境 B：磁碟上該步驟已完成（state == done），記憶體仍為舊快照 todo
        let dirB = try makeTempDir("t04-done")
        let collabB = dirB.appendingPathComponent("collab.json")
        let runsB = dirB.appendingPathComponent("agy-runs", isDirectory: true)
        try FileManager.default.createDirectory(at: runsB, withIntermediateDirectories: true)

        let doneFile = runsB.appendingPathComponent("s2-1.md")
        let doneContent = "already completed output\n"
        try Data(doneContent.utf8).write(to: doneFile)

        let diskSeedB: [String: Any] = [
            "items": [] as [Any],
            "goals": [[
                "id": "g2",
                "title": "已完成步驟測試",
                "status": "active",
                "steps": [[
                    "id": "s2",
                    "text": "請檢查 B",
                    "owner": "手動hydrogen",
                    "state": "done",
                    "attempt": 1,
                    "result": doneFile.path,
                ]],
            ]],
        ]
        try JSONSerialization.data(withJSONObject: diskSeedB, options: [.prettyPrinted]).write(to: collabB)

        var staleStepB = CollabStep(id: "s2", text: "請檢查 B", owner: "手動hydrogen", state: "todo")
        staleStepB.attempt = 1
        let staleGoalB = CollabGoal(
            id: "g2", title: "已完成步驟測試", done: nil, status: "active",
            by: nil, at: nil, doneAt: nil, steps: [staleStepB], autoApproved: nil
        )

        let modelB = CollabBoardModel()
        modelB.collabFileOverride = collabB
        modelB.refreshAfterEdit = false
        modelB.setGoalsForTest([staleGoalB])

        _ = modelB.returnManual(goal: "g2", step: "s2", text: "late stale submission")
        modelB.drainQueueForTest()

        let doneAfter = try String(contentsOf: doneFile, encoding: .utf8)
        XCTAssertEqual(doneAfter, doneContent, "步驟在磁碟已完成時，returnManual 絕不可覆寫既有結果檔 s2-1.md")
    }

    // MARK: - #5 addUnattendedDecisionProposal 必須遵守 collab.json.bak 防縮水保護

    func test05_addUnattendedDecisionProposalPreservesLargerBackup() throws {
        let dir = try makeTempDir("t05-bak")
        let collab = dir.appendingPathComponent("collab.json")
        let bak = collab.appendingPathExtension("bak")

        // 完整備份（5 個目標各含 2 步驟，elementCount = 15）
        let richGoals: [[String: Any]] = (1...5).map { i in
            [
                "id": "g\(i)",
                "title": "完整目標 \(i)",
                "status": "active",
                "steps": [
                    ["id": "s\(i)a", "text": "步驟 A", "state": "todo"],
                    ["id": "s\(i)b", "text": "步驟 B", "state": "done"],
                ],
            ]
        }
        let richBakObj: [String: Any] = ["items": [] as [Any], "goals": richGoals]
        let richBakBytes = try JSONSerialization.data(withJSONObject: richBakObj, options: [.prettyPrinted, .sortedKeys])
        try richBakBytes.write(to: bak)
        let richCount = CollabBoardModel.elementCount(richBakObj)
        XCTAssertEqual(richCount, 15)

        // 縮水後的 collab.json（僅 1 個 item、0 個 goal，elementCount = 1）
        let shrunkObj: [String: Any] = [
            "items": [["id": "it1", "col": "locked", "text": "僅存一筆"]],
            "goals": [] as [Any],
        ]
        try JSONSerialization.data(withJSONObject: shrunkObj, options: [.prettyPrinted, .sortedKeys]).write(to: collab)
        XCTAssertEqual(CollabBoardModel.elementCount(shrunkObj), 1)

        let gid = CollabBoardModel.addUnattendedDecisionProposal(
            title: "是否公開發布",
            reason: "公開發布屬紅線",
            by: "總指揮",
            collabFile: collab
        )
        XCTAssertNotNil(gid, "紅線決策提議應成功寫入 collab.json")

        let bakAfterBytes = try Data(contentsOf: bak)
        let bakAfterObj = try XCTUnwrap(JSONSerialization.jsonObject(with: bakAfterBytes) as? [String: Any])
        XCTAssertEqual(
            CollabBoardModel.elementCount(bakAfterObj),
            richCount,
            "addUnattendedDecisionProposal 必須遵守防縮水保護，不可用縮水版 collab.json 覆寫較完整的 collab.json.bak"
        )
        XCTAssertEqual(bakAfterBytes, richBakBytes, "較完整的 collab.json.bak 應原封不動保留")
    }

    // MARK: - #6 manualPrompt 必須拒絕含路徑穿越的 st.id，不得讀出 agy-runs/ 以外檔案

    func test06_manualPromptRejectsPathTraversalInStepID() throws {
        let dir = try makeTempDir("t06-traversal")
        let agyRunsDir = dir.appendingPathComponent("agy-runs", isDirectory: true)
        try FileManager.default.createDirectory(at: agyRunsDir, withIntermediateDirectories: true)

        // 放置 agy-runs/ 外的機密檔案，對應 st.id = "../outside-secret", attempt = 2
        let outsideFile = dir.appendingPathComponent("outside-secret-1.md")
        try Data("TOP_SECRET_OUTSIDE_AGY_RUNS".utf8).write(to: outsideFile)

        // 正向對照：agy-runs/ 內的合法上輪輸出
        let validFile = agyRunsDir.appendingPathComponent("step01-1.md")
        try Data("VALID_PREVIOUS_OUTPUT".utf8).write(to: validFile)

        var attackStep = CollabStep(id: "../outside-secret", text: "整理報告", owner: "手動hydrogen", state: "todo")
        attackStep.attempt = 2
        attackStep.note = "請重做"

        let attackPrompt = CollabBoardModel.manualPrompt(attackStep, agyRunsDir: agyRunsDir)
        XCTAssertFalse(
            attackPrompt.contains("TOP_SECRET_OUTSIDE_AGY_RUNS"),
            "manualPrompt 必須驗證 st.id 不可含路徑穿越，不得將 agy-runs/ 外檔案混入 prompt"
        )

        var validStep = CollabStep(id: "step01", text: "整理報告", owner: "手動hydrogen", state: "todo")
        validStep.attempt = 2
        validStep.note = "請重做"
        let validPrompt = CollabBoardModel.manualPrompt(validStep, agyRunsDir: agyRunsDir)
        XCTAssertTrue(validPrompt.contains("VALID_PREVIOUS_OUTPUT"), "合法 st.id 仍應正常附帶 agy-runs 內上輪輸出")
    }

    // MARK: - #7 AgyResultView 結果檔讀取必須限制在 agy-runs/ 內、拒絕 symlink/FIFO 與套用大小上限

    func test07_loadAgyResultTextRejectsOutsideSymlinkFifoAndEnforcesSizeLimit() throws {
        let dir = try makeTempDir("t07-result")
        let agyRunsDir = dir.appendingPathComponent("agy-runs", isDirectory: true)
        try FileManager.default.createDirectory(at: agyRunsDir, withIntermediateDirectories: true)

        // 正向對照：agy-runs/ 內的正常小檔
        let validFile = agyRunsDir.appendingPathComponent("ok-1.md")
        try Data("NORMAL_AGY_RESULT".utf8).write(to: validFile)
        XCTAssertEqual(
            CollabBoardModel.loadAgyResultText(at: validFile.path, agyRunsDir: agyRunsDir),
            "NORMAL_AGY_RESULT",
            "agy-runs/ 內的正常結果檔應可讀取"
        )

        // 7a. agy-runs/ 外的越界檔案
        let outsideFile = dir.appendingPathComponent("outside-secret.txt")
        try Data("OUTSIDE_SECRET_DATA".utf8).write(to: outsideFile)
        let outsideText = CollabBoardModel.loadAgyResultText(at: outsideFile.path, agyRunsDir: agyRunsDir)
        XCTAssertTrue(outsideText.isEmpty, "step.result 指向 agy-runs/ 以外檔案時不得讀出內容")

        // 7b. agy-runs/ 內的符號連結指向外部檔案
        let symlinkFile = agyRunsDir.appendingPathComponent("sym-1.md")
        try FileManager.default.createSymbolicLink(at: symlinkFile, withDestinationURL: outsideFile)
        let symlinkText = CollabBoardModel.loadAgyResultText(at: symlinkFile.path, agyRunsDir: agyRunsDir)
        XCTAssertTrue(symlinkText.isEmpty, "step.result 指向符號連結時不得跟隨並讀出外部檔案")

        // 7c. agy-runs/ 內的 FIFO 具名管線（不可阻塞，逾時保底解除）
        let fifoFile = agyRunsDir.appendingPathComponent("pipe-1.md")
        XCTAssertEqual(mkfifo(fifoFile.path, 0o600), 0)
        let exp = XCTestExpectation(description: "t07-fifo")
        let finishLock = NSLock()
        var timedOut = false
        var finished = false
        var fifoResult: String?
        var cleanupExp: XCTestExpectation?
        DispatchQueue.global(qos: .userInitiated).async {
            let text = CollabBoardModel.loadAgyResultText(at: fifoFile.path, agyRunsDir: agyRunsDir)
            finishLock.lock()
            fifoResult = text
            finished = true
            let wasTimedOut = timedOut
            let cleanup = cleanupExp
            finishLock.unlock()
            if wasTimedOut {
                cleanup?.fulfill()
            } else {
                exp.fulfill()
            }
        }
        let waitRes = XCTWaiter.wait(for: [exp], timeout: 0.6)
        if waitRes != .completed {
            let cleanup = XCTestExpectation(description: "t07-fifo-cleanup")
            finishLock.lock()
            timedOut = true
            let alreadyFinished = finished
            if !alreadyFinished { cleanupExp = cleanup }
            finishLock.unlock()
            if !alreadyFinished {
                unblockFIFOReader(at: fifoFile)
                _ = XCTWaiter.wait(for: [cleanup], timeout: 1.0)
            }
            XCTFail("step.result 指向 FIFO 時必須立即拒絕而非阻塞")
        } else {
            finishLock.lock()
            let res = fifoResult
            finishLock.unlock()
            XCTAssertEqual(res, "", "step.result 指向 FIFO 時應回傳空字串")
        }

        // 7d. 超過 maxBytes 上限的檔案不可無上限整檔讀入
        let largeFile = agyRunsDir.appendingPathComponent("large-1.md")
        try Data(String(repeating: "A", count: 4096).utf8).write(to: largeFile)
        let limitedText = CollabBoardModel.loadAgyResultText(at: largeFile.path, agyRunsDir: agyRunsDir, maxBytes: 256)
        XCTAssertLessThan(
            limitedText.utf8.count,
            4096,
            "step.result 檔案超過 maxBytes 上限時必須限制讀取量，不可整檔無上限載入"
        )
    }

    // MARK: - #8 DailyHandoff.loadState 對存在但不可讀的 daily-handoff.json 必須保護原檔

    func test08_dailyHandoffStateStoreProtectsUnreadableExistingFile() throws {
        let dir = try makeTempDir("t08-handoff")
        let stateURL = dir.appendingPathComponent("daily-handoff.json")
        let boundary = Date()
        let key = DailyHandoff.dayKey(boundary)
        let existing = DailyHandoff.DayState(
            day: key,
            started: 15,
            failures: [UUID().uuidString: 2],
            memoryChecked: true
        )
        let originalBytes = try JSONEncoder().encode(existing)
        try originalBytes.write(to: stateURL)

        // 模擬權限異常（檔案存在但不可讀）
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: stateURL.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: stateURL.path)
        }
        try XCTSkipIf((try? Data(contentsOf: stateURL)) != nil, "目前執行權限仍可讀取 0o000 檔案，無法模擬 EACCES")

        let storage = DailyHandoff.StateStore(stateURL: stateURL)
        var loaded = storage.load(for: boundary)
        // 模擬 DailyHandoff.check(_:force:)：memoryChecked != true 時立即 saveState
        if loaded.memoryChecked != true {
            loaded.memoryChecked = true
            storage.save(loaded)
        }

        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: stateURL.path)
        XCTAssertTrue(storage.protectOriginal, "daily-handoff.json 存在但不可讀時必須進入保護模式（protectOriginal == true）")
        let afterBytes = try Data(contentsOf: stateURL)
        XCTAssertEqual(afterBytes, originalBytes, "存在但不可讀的 daily-handoff.json 絕不可被靜默覆寫歸零")
    }

    // MARK: - #9 chat-notices.json 不可讀或解碼失敗時不可靜默覆寫洗掉待送通知

    func test09_chatNoticesDoesNotSilentlyOverwriteOnUnreadableOrCorruptFile() throws {
        let convA = UUID()
        let convC = UUID()

        // 9a. 檔案存在但不可讀（chmod 000）：queueNotice 絕不可靜默覆寫原檔
        let dirA = try makeTempDir("t09-unreadable")
        let runsA = dirA.appendingPathComponent("agy-runs", isDirectory: true)
        try FileManager.default.createDirectory(at: runsA, withIntermediateDirectories: true)
        let noticeFileA = runsA.appendingPathComponent("chat-notices.json")
        let originalA = try JSONEncoder().encode([["conv": convA.uuidString, "text": "EXISTING_NOTICE_A"]])
        try originalA.write(to: noticeFileA)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: noticeFileA.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: noticeFileA.path)
        }
        if (try? Data(contentsOf: noticeFileA)) == nil {
            CollabBoardModel.queueNotice(conv: convC, text: "NEW_NOTICE_C", agyRunsDir: runsA)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: noticeFileA.path)
            let afterA = try Data(contentsOf: noticeFileA)
            XCTAssertEqual(afterA, originalA, "chat-notices.json 存在但不可讀時，queueNotice 絕不可靜默覆寫並洗掉既有待送通知")
        }

        // 9b. 含單筆格式異常（非字串值）導致 [[String: String]] 解碼拋錯：不可在未保留或未備份原通知下靜默洗掉
        let dirB = try makeTempDir("t09-corrupt")
        let runsB = dirB.appendingPathComponent("agy-runs", isDirectory: true)
        try FileManager.default.createDirectory(at: runsB, withIntermediateDirectories: true)
        let noticeFileB = runsB.appendingPathComponent("chat-notices.json")
        let mixedJSON = """
        [
          {"conv": "\(convA.uuidString)", "text": "KEEP_ME_FOR_CONV_A"},
          {"conv": "\(UUID().uuidString)", "text": 12345}
        ]
        """
        try Data(mixedJSON.utf8).write(to: noticeFileB)

        CollabBoardModel.queueNotice(conv: convC, text: "NEW_NOTICE_C", agyRunsDir: runsB)

        let filesInRunsB = (try? FileManager.default.contentsOfDirectory(at: runsB, includingPropertiesForKeys: nil)) ?? []
        let preservedSomewhere = filesInRunsB.contains { url in
            guard !url.lastPathComponent.hasSuffix(".lock"),
                  let content = try? String(contentsOf: url, encoding: .utf8) else { return false }
            return content.contains("KEEP_ME_FOR_CONV_A")
        }
        XCTAssertTrue(
            preservedSomewhere,
            "chat-notices.json 解碼失敗時，不可在未保留合法舊通知且未備份原檔的情況下靜默覆寫清空"
        )
    }
}
