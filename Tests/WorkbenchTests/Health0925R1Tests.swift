import Foundation
import XCTest
@testable import Workbench

final class Health0925R1Tests: XCTestCase {
    private var tempDir: URL!
    private var previousEventLogSink: ((String, String) -> Void)?

    override func setUpWithError() throws {
        try super.setUpWithError()
        previousEventLogSink = EventLog.testSink
        EventLog.testSink = { _, _ in }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("health0925r1-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDir = dir.resolvingSymlinksInPath()
    }

    override func tearDownWithError() throws {
        EventLog.testSink = previousEventLogSink
        previousEventLogSink = nil
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        tempDir = nil
        try super.tearDownWithError()
    }

    // MARK: - Helpers

    private func makeDirectory(_ relativePath: String, under root: URL) throws -> URL {
        let dir = root.appendingPathComponent(relativePath, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.resolvingSymlinksInPath()
    }

    private func makeReleaseJSON(tag: String = "v99.0.0", body: String = "Release notes", htmlURL: String?) throws -> Data {
        var obj: [String: Any] = ["tag_name": tag, "body": body]
        if let htmlURL {
            obj["html_url"] = htmlURL
        }
        return try JSONSerialization.data(withJSONObject: obj)
    }

    private func encodeSchedules(_ schedules: [WakeSchedule]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(schedules)
    }

    private func decodeSchedules(_ data: Data) throws -> [WakeSchedule] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode([WakeSchedule].self, from: data)
    }

    // MARK: - K1-1: 沙盒路徑檢查漏擋敏感目錄的上層資料夾

    func testK1_1_nonoSandboxRejectsAncestorsOfSensitiveRootsAndAllowsNormalProject() throws {
        let fakeHome = try makeDirectory("home", under: tempDir)
        let libraryDir = try makeDirectory("Library", under: fakeHome)
        let appSupportDir = try makeDirectory("Library/Application Support", under: fakeHome)
        let privateBrowserDir = try makeDirectory("Library/Application Support/AI 工作台/browser", under: fakeHome)
        let sshDir = try makeDirectory(".ssh", under: fakeHome)
        let normalProjectDir = try makeDirectory("projects/demo", under: fakeHome)
        let siblingLibraryDir = try makeDirectory("LibraryNotes", under: fakeHome)
        let siblingSSHDir = try makeDirectory(".ssh-public", under: fakeHome)

        // 正常功能仍成立：一般專案目錄與僅前綴相似的同層目錄不被誤擋，原有敏感目錄持續被擋
        XCTAssertNil(
            NonoSandbox.validateDirectory(normalProjectDir.path, home: fakeHome.path),
            "一般專案工作資料夾應允許啟用沙盒"
        )
        XCTAssertNil(
            NonoSandbox.validateDirectory(siblingLibraryDir.path, home: fakeHome.path),
            "名稱開頭相似但不包含敏感目錄的資料夾不應被誤擋"
        )
        XCTAssertNil(
            NonoSandbox.validateDirectory(siblingSSHDir.path, home: fakeHome.path),
            "名稱開頭相似的非敏感資料夾不應被誤擋"
        )
        XCTAssertNotNil(
            NonoSandbox.validateDirectory(fakeHome.path, home: fakeHome.path),
            "家目錄本身應維持拒絕"
        )
        XCTAssertNotNil(
            NonoSandbox.validateDirectory("/", home: fakeHome.path),
            "根目錄應維持拒絕"
        )
        XCTAssertNotNil(
            NonoSandbox.validateDirectory(sshDir.path, home: fakeHome.path),
            "敏感目錄 .ssh 應維持拒絕"
        )
        XCTAssertNotNil(
            NonoSandbox.validateDirectory(privateBrowserDir.path, home: fakeHome.path),
            "敏感目錄 AI 工作台 的子目錄應維持拒絕"
        )

        // 紅燈重現：敏感目錄的上層資料夾（含大小寫變體）會把整個敏感目錄暴露為可讀寫，應被拒絕
        XCTAssertNotNil(
            NonoSandbox.validateDirectory(libraryDir.path, home: fakeHome.path),
            "~/Library 包含 Keychains 與 App 資料目錄，應拒絕作為沙盒工作資料夾"
        )
        XCTAssertNotNil(
            NonoSandbox.validateDirectory(appSupportDir.path, home: fakeHome.path),
            "~/Library/Application Support 包含 App 資料目錄，應拒絕作為沙盒工作資料夾"
        )
        let upperCaseAppSupport = fakeHome.path + "/LIBRARY/APPLICATION SUPPORT"
        XCTAssertNotNil(
            NonoSandbox.validateDirectory(upperCaseAppSupport, home: fakeHome.path),
            "不同大小寫的敏感目錄上層資料夾同樣應被拒絕"
        )
    }

    // MARK: - K1-2: 沙盒敏感清單未納入公版資料夾（~/Library/Application Support/codenv）

    func testK1_2_nonoSandboxIncludesPublicCodenvDataFolderInSensitiveRoots() throws {
        let fakeHome = try makeDirectory("home-public", under: tempDir)
        let privateAppDir = try makeDirectory("Library/Application Support/AI 工作台", under: fakeHome)
        let publicAppDir = try makeDirectory("Library/Application Support/codenv", under: fakeHome)
        let publicBrowserDir = try makeDirectory("Library/Application Support/codenv/browser", under: fakeHome)
        let unrelatedSiblingDir = try makeDirectory("Library/Application Support/codenv-unrelated", under: fakeHome)
        let userCodenvRepoDir = try makeDirectory("projects/codenv", under: fakeHome)

        let homeLower = fakeHome.path.lowercased()
        let roots = NonoSandbox.sensitiveRoots(home: homeLower)

        // 正常功能仍成立：私人版資料夾仍在敏感清單、專案名為 codenv 與同層無關目錄不被誤擋
        XCTAssertTrue(
            roots.contains(homeLower + "/library/application support/ai 工作台"),
            "私人版資料夾 AI 工作台應持續列於敏感清單"
        )
        XCTAssertNotNil(
            NonoSandbox.validateDirectory(privateAppDir.path, home: fakeHome.path),
            "私人版資料夾 AI 工作台應維持拒絕"
        )
        XCTAssertNil(
            NonoSandbox.validateDirectory(userCodenvRepoDir.path, home: fakeHome.path),
            "一般專案路徑 ~/projects/codenv 不應被誤判為公版資料夾"
        )
        XCTAssertNil(
            NonoSandbox.validateDirectory(unrelatedSiblingDir.path, home: fakeHome.path),
            "Application Support 下名稱僅前綴相似的其他資料夾不應被誤擋"
        )

        // 紅燈重現：公版資料夾 ~/Library/Application Support/codenv 及其子目錄應納入敏感清單並拒絕
        XCTAssertTrue(
            roots.contains(homeLower + "/library/application support/codenv"),
            "sensitiveRoots 應納入公版資料夾 library/application support/codenv"
        )
        XCTAssertNotNil(
            NonoSandbox.validateDirectory(publicAppDir.path, home: fakeHome.path),
            "公版資料夾 ~/Library/Application Support/codenv 應拒絕作為沙盒工作資料夾"
        )
        XCTAssertNotNil(
            NonoSandbox.validateDirectory(publicBrowserDir.path, home: fakeHome.path),
            "公版資料夾子目錄 ~/Library/Application Support/codenv/browser 應拒絕作為沙盒工作資料夾"
        )
    }

    // MARK: - K1-3: 設定「金鑰」頁逐字輸入滿 16 字元即靜默截斷存檔，並無確認覆蓋既有金鑰

    func testK1_3_keyVaultPageDoesNotAutoSaveOnTypingAndConfirmsOverwrite() {
        let fakeKey = "sk-" + String(repeating: "x", count: 40)
        let typed15 = String(fakeKey.prefix(15))
        let typed16 = String(fakeKey.prefix(16))
        let typed19 = String(fakeKey.prefix(19))
        let typed20 = String(fakeKey.prefix(20))
        let typed30 = String(fakeKey.prefix(30))
        let typed31 = String(fakeKey.prefix(31))

        // 正常功能仍成立：空欄位一次貼上完整長金鑰照常自動觸發、短字元不觸發、新服務存檔去空白、空白輸入忽略
        XCTAssertTrue(
            KeyVaultPageInput.shouldAutoSave(previous: "", current: fakeKey),
            "一次貼入完整長金鑰應維持自動存檔"
        )
        XCTAssertFalse(
            KeyVaultPageInput.shouldAutoSave(previous: "", current: "a"),
            "輸入單一字元不應自動存檔"
        )
        XCTAssertEqual(
            KeyVaultPageInput.saveAction(rawInput: "  " + fakeKey + "\n", hasExistingKey: false),
            .save(fakeKey),
            "尚未設定金鑰的服務應直接去除前後空白並存檔"
        )
        XCTAssertEqual(
            KeyVaultPageInput.saveAction(rawInput: "   \n\t ", hasExistingKey: false),
            .ignore,
            "全空白輸入不應存檔"
        )
        XCTAssertEqual(
            KeyVaultPageInput.saveAction(rawInput: "   \n\t ", hasExistingKey: true),
            .ignore,
            "已有金鑰時輸入全空白不應觸發存檔或覆蓋"
        )

        // 紅燈重現：逐字輸入跨越 16 字元或退格刪字不得觸發自動存檔
        XCTAssertFalse(
            KeyVaultPageInput.shouldAutoSave(previous: typed15, current: typed16),
            "逐字打到第 16 個字元時不得靜默截斷存檔"
        )
        XCTAssertFalse(
            KeyVaultPageInput.shouldAutoSave(previous: typed30, current: typed31),
            "逐字打到第 31 個字元時不得自動存檔"
        )
        XCTAssertFalse(
            KeyVaultPageInput.shouldAutoSave(previous: typed20, current: typed19),
            "按退格刪除字元時不得自動存檔"
        )

        // 紅燈重現：該服務已存在金鑰時必須進入覆蓋確認，不可直接覆蓋
        XCTAssertEqual(
            KeyVaultPageInput.saveAction(rawInput: fakeKey, hasExistingKey: true),
            .confirmOverwrite(fakeKey),
            "目標服務已有金鑰時，存檔前應要求覆蓋確認"
        )
    }

    // MARK: - K1-4: 安全貼上「金鑰」面板直接覆寫鑰匙圈，且未識別金鑰共用單一 codenv-other 槽位

    func testK1_4_keyVaultPasteRequiresOverwriteConfirmationAndPreservesNormalSave() {
        let firstOpenAIKey = "sk-" + String(repeating: "a", count: 40)
        let secondSkKey = "sk-" + String(repeating: "b", count: 40)
        let foldedPrefix = "nvapi-" + String(repeating: "c", count: 12)
        let foldedSuffix = String(repeating: "d", count: 12)
        let foldedKey = foldedPrefix + "\n  " + foldedSuffix
        let cleanedFoldedKey = foldedPrefix + foldedSuffix

        var fakeVault: [String: String] = [:]
        var confirmCalls: [String] = []
        var writeCount = 0

        // 正常功能仍成立：空白輸入回錯且不寫入
        let emptyResult = KeyVaultPaste.save(
            "  \n\t ",
            service: KeyVault.service("openai"),
            exists: { fakeVault[$0] != nil },
            confirmOverwrite: { svc in confirmCalls.append(svc); return false },
            writer: { svc, key in writeCount += 1; fakeVault[svc] = key; return nil }
        )
        XCTAssertNil(emptyResult.placeholder)
        XCTAssertNotNil(emptyResult.error)
        XCTAssertEqual(writeCount, 0)
        XCTAssertTrue(confirmCalls.isEmpty)

        // 正常功能仍成立：折行金鑰存入空槽位時會清除換行空白、正常寫入且佔位字不含明文金鑰
        let nvidiaService = KeyVault.service("nvidia")
        let foldedResult = KeyVaultPaste.save(
            foldedKey,
            service: nvidiaService,
            exists: { fakeVault[$0] != nil },
            confirmOverwrite: { svc in confirmCalls.append(svc); return false },
            writer: { svc, key in writeCount += 1; fakeVault[svc] = key; return nil }
        )
        XCTAssertNil(foldedResult.error)
        XCTAssertNotNil(foldedResult.placeholder)
        XCTAssertFalse(foldedResult.placeholder?.contains(cleanedFoldedKey) ?? false)
        XCTAssertEqual(fakeVault[nvidiaService], cleanedFoldedKey)
        XCTAssertTrue(confirmCalls.isEmpty, "空槽位初次存入不應彈出覆蓋確認")

        // 正常功能仍成立：第一次存入 sk- 金鑰（前綴自動歸類為 openai）
        let guessedFirst = KeyService.guess(firstOpenAIKey)
        XCTAssertEqual(guessedFirst.id, "openai")
        let openaiService = KeyVault.service(guessedFirst.id)
        let firstResult = KeyVaultPaste.save(
            firstOpenAIKey,
            service: openaiService,
            exists: { fakeVault[$0] != nil },
            confirmOverwrite: { svc in confirmCalls.append(svc); return false },
            writer: { svc, key in writeCount += 1; fakeVault[svc] = key; return nil }
        )
        XCTAssertNil(firstResult.error)
        XCTAssertNotNil(firstResult.placeholder)
        XCTAssertEqual(fakeVault[openaiService], firstOpenAIKey)
        XCTAssertTrue(confirmCalls.isEmpty)

        // 紅燈重現：另一把同為 sk- 前綴的金鑰撞上既有 openai 槽位，未經確認不得覆蓋既有金鑰
        XCTAssertEqual(KeyService.guess(secondSkKey).id, "openai")
        let writesBeforeCollision = writeCount
        let deniedResult = KeyVaultPaste.save(
            secondSkKey,
            service: openaiService,
            exists: { fakeVault[$0] != nil },
            confirmOverwrite: { svc in confirmCalls.append(svc); return false },
            writer: { svc, key in writeCount += 1; fakeVault[svc] = key; return nil }
        )
        XCTAssertEqual(confirmCalls, [openaiService], "槽位已有金鑰時應先呼叫覆蓋確認")
        XCTAssertNil(deniedResult.placeholder, "未確認覆蓋時不得回傳已存佔位字")
        XCTAssertEqual(fakeVault[openaiService], firstOpenAIKey, "未確認覆蓋時原有金鑰必須保持不變")
        XCTAssertEqual(writeCount, writesBeforeCollision, "未確認覆蓋時不得呼叫 writer")

        // 紅燈重現 + 正常覆蓋路徑：明確確認覆蓋後才應寫入新金鑰
        let writesBeforeConfirm = writeCount
        let confirmsBeforeApprove = confirmCalls.count
        let approvedResult = KeyVaultPaste.save(
            secondSkKey,
            service: openaiService,
            exists: { fakeVault[$0] != nil },
            confirmOverwrite: { svc in confirmCalls.append(svc); return true },
            writer: { svc, key in writeCount += 1; fakeVault[svc] = key; return nil }
        )
        XCTAssertEqual(confirmCalls.count, confirmsBeforeApprove + 1, "覆蓋前仍應經過覆蓋確認")
        XCTAssertNil(approvedResult.error)
        XCTAssertNotNil(approvedResult.placeholder)
        XCTAssertEqual(fakeVault[openaiService], secondSkKey, "確認覆蓋後應更新為新金鑰")
        XCTAssertEqual(writeCount, writesBeforeConfirm + 1)
    }

    // MARK: - K3-1: 更新檢查未驗證外部回傳的 html_url 協定與來源

    func testK3_1_updateCheckRejectsUntrustedReleaseURLsAndAllowsOfficialReleases() throws {
        let repo = "example-org/codenv"
        let officialTagURL = "https://github.com/example-org/codenv/releases/tag/v1.2.3"
        let officialLatestURL = URL(string: "https://github.com/example-org/codenv/releases/latest")!

        // 正常功能仍成立：官方 GitHub Releases 網址與一般版號解析照常通過
        let validData = try makeReleaseJSON(tag: "v1.2.3", body: "Bug fixes", htmlURL: officialTagURL)
        let validRelease = UpdateCheck.parse(validData, expectedRepo: repo)
        XCTAssertEqual(validRelease?.tag, "v1.2.3")
        XCTAssertEqual(validRelease?.version, "1.2.3")
        XCTAssertEqual(validRelease?.notes, "Bug fixes")
        XCTAssertEqual(validRelease?.url?.absoluteString, officialTagURL)
        XCTAssertEqual(UpdateCheck.validatedReleaseURL(officialLatestURL, expectedRepo: repo), officialLatestURL)

        let noURLData = try makeReleaseJSON(tag: "v1.2.4", body: "", htmlURL: nil)
        let noURLRelease = UpdateCheck.parse(noURLData, expectedRepo: repo)
        XCTAssertEqual(noURLRelease?.tag, "v1.2.4")
        XCTAssertNil(noURLRelease?.url)

        let invalidTagData = try makeReleaseJSON(tag: "not-a-version", body: "", htmlURL: officialTagURL)
        XCTAssertNil(UpdateCheck.parse(invalidTagData, expectedRepo: repo))

        // 紅燈重現：非 https、本機 file://、自訂 scheme、非 github.com 或非官方 repo 路徑一律不得通過
        let untrustedURLs = [
            "file:///System/Applications/Calculator.app",
            "file:///tmp/payload.command",
            "shortcuts://run-shortcut?name=demo",
            "smb://evil.example/share",
            "http://github.com/example-org/codenv/releases/tag/v1.2.3",
            "https://evil.example/codenv.dmg",
            "https://github.com.evil.example/example-org/codenv/releases/tag/v1.2.3",
            "https://github.com/other-owner/codenv/releases/tag/v1.2.3",
            "https://github.com/example-org/codenv-other/releases/tag/v1.2.3",
            "https://github.com/example-org/codenv/../../other-owner/evil/releases/tag/v1.2.3",
        ]

        for raw in untrustedURLs {
            let candidate = try XCTUnwrap(URL(string: raw))
            XCTAssertNil(
                UpdateCheck.validatedReleaseURL(candidate, expectedRepo: repo),
                "不受信任的下載網址不得通過驗證：\(raw)"
            )
            let payload = try makeReleaseJSON(tag: "v99.0.0", body: "Update", htmlURL: raw)
            XCTAssertNil(
                UpdateCheck.parse(payload, expectedRepo: repo)?.url,
                "UpdateCheck.parse 不得保留不受信任的 html_url：\(raw)"
            )
        }
    }

    func testK3_1_updateCheckRejectsCrossHostOrInsecureHTTPResponses() throws {
        let repo = "example-org/codenv"
        let validData = try makeReleaseJSON(
            tag: "v1.2.3",
            body: "Release notes",
            htmlURL: "https://github.com/example-org/codenv/releases/tag/v1.2.3"
        )

        // 正常功能仍成立：官方 API 200 回應正常解析、非 200 回 nil、測試模式 allowCustomHost 照常放行
        let officialResponse = try XCTUnwrap(HTTPURLResponse(
            url: URL(string: "https://api.github.com/repos/example-org/codenv/releases/latest")!,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: nil
        ))
        let okRelease = UpdateCheck.parseHTTPResponse(
            data: validData,
            response: officialResponse,
            expectedRepo: repo,
            allowCustomHost: false
        )
        XCTAssertEqual(okRelease?.tag, "v1.2.3")
        XCTAssertEqual(okRelease?.url?.absoluteString, "https://github.com/example-org/codenv/releases/tag/v1.2.3")

        let serverErrorResponse = try XCTUnwrap(HTTPURLResponse(
            url: URL(string: "https://api.github.com/repos/example-org/codenv/releases/latest")!,
            statusCode: 500,
            httpVersion: "HTTP/1.1",
            headerFields: nil
        ))
        XCTAssertNil(
            UpdateCheck.parseHTTPResponse(data: validData, response: serverErrorResponse, expectedRepo: repo, allowCustomHost: false)
        )

        let localTestResponse = try XCTUnwrap(HTTPURLResponse(
            url: URL(string: "http://127.0.0.1:18080/releases/latest")!,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: nil
        ))
        XCTAssertEqual(
            UpdateCheck.parseHTTPResponse(data: validData, response: localTestResponse, expectedRepo: repo, allowCustomHost: true)?.tag,
            "v1.2.3",
            "測試用 --update-url（allowCustomHost: true）應維持可用"
        )

        // 紅燈重現：跨主機重導向、指向其他 repo 或降級為 http 的最終回應必須拒絕
        let untrustedResponseURLs = [
            "https://evil.example/repos/example-org/codenv/releases/latest",
            "https://api.github.com/repos/other-owner/evil/releases/latest",
            "http://api.github.com/repos/example-org/codenv/releases/latest",
        ]
        for raw in untrustedResponseURLs {
            let resp = try XCTUnwrap(HTTPURLResponse(
                url: URL(string: raw)!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: nil
            ))
            XCTAssertNil(
                UpdateCheck.parseHTTPResponse(data: validData, response: resp, expectedRepo: repo, allowCustomHost: false),
                "最終回應來源不符官方 API 端點時應拒絕解析：\(raw)"
            )
        }
    }

    // MARK: - K3-2: schedules.json 無法解析時未啟用 protectOriginal，導致主排程檔與 .備份接連被覆蓋

    func testK3_2_corruptSchedulesFileProtectsOriginalAndBackupFromOverwrite() throws {
        let stateDir = try makeDirectory("schedules-corrupt", under: tempDir)
        let schedulesFile = stateDir.appendingPathComponent("schedules.json")
        let backupFile = schedulesFile.appendingPathExtension("備份")
        let fixedNow = Date(timeIntervalSince1970: 1_760_000_000)

        let existingSchedule = WakeSchedule(conversation: UUID(), text: "existing backup schedule", createdAt: fixedNow)
        let originalBackupData = try encodeSchedules([existingSchedule])
        let corruptData = Data("{not valid json".utf8)
        try corruptData.write(to: schedulesFile)
        try originalBackupData.write(to: backupFile)

        // 第一次啟動：schedules.json 損壞且另存「讀不到」副本成功，仍必須啟用 protectOriginal
        let store1 = ScheduleStore(file: schedulesFile)
        let newSchedule = WakeSchedule(conversation: UUID(), text: "newly added schedule", createdAt: fixedNow)
        let putResult = store1.put(newSchedule, now: fixedNow)

        // 紅燈重現：put 應回傳 .refused 且不得改寫原 schedules.json
        XCTAssertEqual(putResult, .refused, "schedules.json 無法解析時，即使另存副本成功也應保護原檔並拒絕 put")
        XCTAssertTrue(store1.items.isEmpty, "保護原檔狀態下不應把新排程寫入記憶體清單")
        XCTAssertEqual(try Data(contentsOf: schedulesFile), corruptData, "原 schedules.json 不得被覆蓋")

        // 下一次重啟並執行啟動備份：.備份不得被覆蓋
        let store2 = ScheduleStore(file: schedulesFile)
        store2.backupOncePerLaunch()
        XCTAssertEqual(try Data(contentsOf: backupFile), originalBackupData, "原 schedules.json.備份不得在下次啟動時被覆蓋")
    }

    func testK3_2_emptySchedulesFileDoesNotWipeExistingBackup() throws {
        let stateDir = try makeDirectory("schedules-empty", under: tempDir)
        let schedulesFile = stateDir.appendingPathComponent("schedules.json")
        let backupFile = schedulesFile.appendingPathExtension("備份")
        let fixedNow = Date(timeIntervalSince1970: 1_760_000_000)

        let existingSchedule = WakeSchedule(conversation: UUID(), text: "backup schedule to preserve", createdAt: fixedNow)
        let originalBackupData = try encodeSchedules([existingSchedule])
        try Data().write(to: schedulesFile)
        try originalBackupData.write(to: backupFile)

        let store1 = ScheduleStore(file: schedulesFile)
        let newSchedule = WakeSchedule(conversation: UUID(), text: "one new schedule", createdAt: fixedNow)
        _ = store1.put(newSchedule, now: fixedNow)

        let store2 = ScheduleStore(file: schedulesFile)
        store2.backupOncePerLaunch()

        // 紅燈重現：0 byte 空檔搭配非空 .備份時，重啟備份流程不得把原有排程從 .備份洗掉
        let backupAfter = try decodeSchedules(try Data(contentsOf: backupFile))
        XCTAssertTrue(
            backupAfter.contains(where: { $0.id == existingSchedule.id }),
            "schedules.json 為 0 byte 空檔時，既有 .備份裡的排程不得被單一新排程覆蓋流失"
        )
    }

    func testK3_2_normalScheduleReadWriteAndBackupStillWork() throws {
        let fixedNow = Date(timeIntervalSince1970: 1_760_000_000)

        // 正常功能 1：全新資料夾（尚無 schedules.json）可正常新增、重讀、建立 .備份、修改與刪除
        let freshDir = try makeDirectory("schedules-fresh", under: tempDir)
        let freshFile = freshDir.appendingPathComponent("schedules.json")
        let freshBackup = freshFile.appendingPathExtension("備份")

        let s1 = WakeSchedule(conversation: UUID(), text: "morning check", createdAt: fixedNow)
        let s2 = WakeSchedule(conversation: UUID(), text: "evening check", createdAt: fixedNow)

        let store1 = ScheduleStore(file: freshFile)
        XCTAssertEqual(store1.put(s1, now: fixedNow), .saved)
        XCTAssertEqual(store1.items.map(\.id), [s1.id])

        let store2 = ScheduleStore(file: freshFile)
        XCTAssertEqual(store2.items.map(\.id), [s1.id])
        store2.backupOncePerLaunch()
        XCTAssertEqual(try decodeSchedules(try Data(contentsOf: freshBackup)).map(\.id), [s1.id])

        XCTAssertEqual(store2.put(s2, now: fixedNow), .saved)
        store2.remove(s1.id)

        let store3 = ScheduleStore(file: freshFile)
        XCTAssertEqual(store3.items.map(\.id), [s2.id])
        store3.backupOncePerLaunch()
        XCTAssertEqual(try decodeSchedules(try Data(contentsOf: freshBackup)).map(\.id), [s2.id])

        // 正常功能 2：合法空陣列 []（使用者主動刪光全部排程）仍應可正常再新增排程
        let emptyArrayDir = try makeDirectory("schedules-empty-array", under: tempDir)
        let emptyArrayFile = emptyArrayDir.appendingPathComponent("schedules.json")
        try Data("[]".utf8).write(to: emptyArrayFile)

        let emptyArrayStore = ScheduleStore(file: emptyArrayFile)
        XCTAssertTrue(emptyArrayStore.items.isEmpty)
        XCTAssertEqual(emptyArrayStore.put(s1, now: fixedNow), .saved)
        XCTAssertEqual(try decodeSchedules(try Data(contentsOf: emptyArrayFile)).map(\.id), [s1.id])
    }
}
