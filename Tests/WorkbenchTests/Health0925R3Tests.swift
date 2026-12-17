import Darwin
import Foundation
import XCTest
@testable import Workbench

final class Health0925R3Tests: XCTestCase {
    private var tempDirs: [URL] = []
    private var savedEventLogSink: ((String, String) -> Void)?

    override func setUp() {
        super.setUp()
        savedEventLogSink = EventLog.testSink
        EventLog.testSink = { _, _ in }
    }

    override func tearDown() {
        EventLog.testSink = savedEventLogSink
        savedEventLogSink = nil
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    // MARK: - Helpers

    private func makeTempDir(_ prefix: String) throws -> URL {
        let base: URL
        if let stateDir = UnattendedPathGuard.stateDirFromArguments(),
           !UnattendedPathGuard.isSymlinkPath(stateDir),
           !UsageSnapshotWriter.isInsideFormalSupportDir(
               stateDir.appendingPathComponent("probe"),
               formalSupportDir: Edition.supportDir
           ) {
            base = stateDir
        } else {
            base = URL(fileURLWithPath: "/private/tmp/claude-\(getuid())", isDirectory: true)
        }
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let dir = base.appendingPathComponent("\(prefix)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private func writeJSONL(_ rows: [[String: Any]], to url: URL) throws {
        var data = Data()
        for row in rows {
            data.append(try JSONSerialization.data(withJSONObject: row))
            data.append(0x0a)
        }
        try data.write(to: url)
    }

    private func posixMode(of url: URL) throws -> Int {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let perms = try XCTUnwrap(attrs[.posixPermissions] as? NSNumber)
        return perms.intValue & 0o777
    }

    private static func fakeOpenAIKey(_ fill: Character = "a", count: Int = 36) -> String {
        "sk" + "-" + String(repeating: String(fill), count: count)
    }

    private static func fakeGitHubKey(_ fill: Character = "a", count: Int = 32) -> String {
        "ghp" + "_" + String(repeating: String(fill), count: count)
    }

    private static func fakeHuggingFaceKey(_ fill: Character = "c", count: Int = 32) -> String {
        "hf" + "_" + String(repeating: String(fill), count: count)
    }

    private static func fakeAWSKey(_ fill: Character = "Q", count: Int = 16) -> String {
        "AK" + "IA" + String(repeating: String(fill), count: count)
    }

    private static func fakeJWT() -> (token: String, payload: String) {
        let header = "ey" + "J" + String(repeating: "a", count: 16)
        let payload = "ey" + "J" + String(repeating: "b", count: 16)
        let signature = String(repeating: "c", count: 16)
        return (header + "." + payload + "." + signature, payload)
    }

    // MARK: - K2 #3：匯入外部 Claude 對話時遮罩標題中的金鑰與私人段落

    func testImporterRedactsSecretsAndPrivateSegmentsInImportedTitles() throws {
        let dir = try makeTempDir("health-r3-importer")
        let projectDir = dir.appendingPathComponent("sample-project", isDirectory: true)
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)

        let firstKey = Self.fakeGitHubKey("a", count: 32)
        let customKey = Self.fakeOpenAIKey("b", count: 36)
        let stamp = Date(timeIntervalSince1970: 1_760_000_000)

        let firstKeySessionID = UUID()
        let firstKeyFile = dir.appendingPathComponent("\(firstKeySessionID.uuidString.lowercased()).jsonl")
        try writeJSONL([
            ["type": "user", "cwd": projectDir.path, "message": ["role": "user", "content": "請查 \(firstKey)"]],
        ], to: firstKeyFile)

        let customKeySessionID = UUID()
        let customKeyFile = dir.appendingPathComponent("\(customKeySessionID.uuidString.lowercased()).jsonl")
        try writeJSONL([
            ["type": "user", "cwd": projectDir.path, "message": ["role": "user", "content": "一般首句"]],
            ["type": "custom-title", "customTitle": "設定 \(customKey)"],
        ], to: customKeyFile)

        let privateTitleSessionID = UUID()
        let privateTitleFile = dir.appendingPathComponent("\(privateTitleSessionID.uuidString.lowercased()).jsonl")
        try writeJSONL([
            ["type": "user", "cwd": projectDir.path, "message": ["role": "user", "content": "一般首句"]],
            ["type": "custom-title", "customTitle": "整理 <private>機密備忘</private> 清單"],
        ], to: privateTitleFile)

        let normalFirstSessionID = UUID()
        let normalFirstFile = dir.appendingPathComponent("\(normalFirstSessionID.uuidString.lowercased()).jsonl")
        try writeJSONL([
            ["type": "user", "cwd": projectDir.path, "message": ["role": "user", "content": "討論資料結構與演算法作業"]],
        ], to: normalFirstFile)

        let normalCustomSessionID = UUID()
        let normalCustomFile = dir.appendingPathComponent("\(normalCustomSessionID.uuidString.lowercased()).jsonl")
        try writeJSONL([
            ["type": "user", "cwd": projectDir.path, "message": ["role": "user", "content": "首句內容"]],
            ["type": "custom-title", "customTitle": "重構日誌模組"],
        ], to: normalCustomFile)

        func makeExternal(id: UUID, file: URL) throws -> ExternalSession {
            let info = try XCTUnwrap(ClaudeSessions.peek(file), "peek 應能解析暫存 jsonl：\(file.lastPathComponent)")
            return ExternalSession(
                id: id,
                cwd: info.cwd,
                title: info.title,
                titleIsCustom: info.custom,
                modified: stamp,
                size: 128,
                live: nil
            )
        }

        let sessions = try [
            makeExternal(id: firstKeySessionID, file: firstKeyFile),
            makeExternal(id: customKeySessionID, file: customKeyFile),
            makeExternal(id: privateTitleSessionID, file: privateTitleFile),
            makeExternal(id: normalFirstSessionID, file: normalFirstFile),
            makeExternal(id: normalCustomSessionID, file: normalCustomFile),
        ]

        let store = Store(directory: dir)
        let added = store.importSessions(sessions)
        XCTAssertEqual(added.count, 5, "五段外部對話應全數匯入")
        XCTAssertTrue(store.saveNow(), "匯入後應可正常寫入隔離 state.json")

        // 正常功能：一般標題完整保留、renamed 旗標與專案歸屬正確、重複匯入略過
        let normalFirst = try XCTUnwrap(store.conversations.first { $0.claudeSession == normalFirstSessionID })
        XCTAssertEqual(normalFirst.title, "討論資料結構與演算法作業")
        XCTAssertFalse(normalFirst.renamed)
        XCTAssertEqual(store.project(normalFirst.projectID)?.path, projectDir.path)

        let normalCustom = try XCTUnwrap(store.conversations.first { $0.claudeSession == normalCustomSessionID })
        XCTAssertEqual(normalCustom.title, "重構日誌模組")
        XCTAssertTrue(normalCustom.renamed)

        let duplicateAdded = store.importSessions([sessions[3]])
        XCTAssertTrue(duplicateAdded.isEmpty, "已匯入的相同 claudeSession 不應重複加入")

        // 缺陷驗證：首句金鑰、customTitle 金鑰與 <private> 區段不得以明文進 Conversation.title 或 state.json
        let firstKeyConv = try XCTUnwrap(store.conversations.first { $0.claudeSession == firstKeySessionID })
        XCTAssertFalse(firstKeyConv.title.contains(firstKey), "匯入首句標題不得殘留明文金鑰：\(firstKeyConv.title)")
        XCTAssertFalse(firstKeyConv.title.contains(String(repeating: "a", count: 16)), "匯入首句標題不得殘留金鑰本體：\(firstKeyConv.title)")
        XCTAssertTrue(firstKeyConv.title.contains("請查"), "非敏感前文應保留：\(firstKeyConv.title)")
        XCTAssertFalse(firstKeyConv.renamed)

        let customKeyConv = try XCTUnwrap(store.conversations.first { $0.claudeSession == customKeySessionID })
        XCTAssertFalse(customKeyConv.title.contains(customKey), "匯入自訂標題不得殘留明文金鑰：\(customKeyConv.title)")
        XCTAssertFalse(customKeyConv.title.contains(String(repeating: "b", count: 16)), "匯入自訂標題不得殘留金鑰本體：\(customKeyConv.title)")
        XCTAssertTrue(customKeyConv.title.contains("設定"), "非敏感前文應保留：\(customKeyConv.title)")
        XCTAssertTrue(customKeyConv.renamed)

        let privateConv = try XCTUnwrap(store.conversations.first { $0.claudeSession == privateTitleSessionID })
        XCTAssertFalse(privateConv.title.contains("機密備忘"), "匯入標題不得殘留 <private> 內容：\(privateConv.title)")
        XCTAssertTrue(privateConv.title.contains("整理"), "私人段落外前文應保留：\(privateConv.title)")
        XCTAssertTrue(privateConv.title.contains("清單"), "私人段落外後文應保留：\(privateConv.title)")

        let stateText = String(decoding: try Data(contentsOf: dir.appendingPathComponent("state.json")), as: UTF8.self)
        XCTAssertFalse(stateText.contains(firstKey), "state.json 不得持久化首句明文金鑰")
        XCTAssertFalse(stateText.contains(customKey), "state.json 不得持久化自訂標題明文金鑰")
        XCTAssertFalse(stateText.contains("機密備忘"), "state.json 不得持久化 <private> 內容")
        XCTAssertTrue(stateText.contains("討論資料結構與演算法作業"))
        XCTAssertTrue(stateText.contains("重構日誌模組"))
    }

    // MARK: - K2 #4（子情況 1）：寄件匣過期遮罩必須一併遮蔽 JWT

    func testOutboxScrubExpiredRedactsJWTAndPreservesNormalText() throws {
        let dir = try makeTempDir("health-r3-outbox-jwt")
        let outbox = OutboxPersistence(directory: dir, conversationID: UUID())
        let t0 = Date(timeIntervalSince1970: 1_760_000_000)
        let ttl = OutboxPersistence.plaintextTTL
        let beforeTTL = t0.addingTimeInterval(ttl - 60)
        let afterTTL = t0.addingTimeInterval(ttl + 60)

        let (jwt, jwtPayload) = Self.fakeJWT()
        let strongKey = Self.fakeOpenAIKey("k", count: 36)

        // 前提確認：KeyScan 確實將合成 JWT 辨識為強制警告憑證
        let hits = KeyScan.scan("請驗證權杖 \(jwt) 後回報")
        XCTAssertTrue(hits.contains { $0.kind == "JWT" && $0.isForceWarn }, "合成 JWT 應命中 KeyScan JWT 規則")

        let jwtText = "請驗證權杖 \(jwt) 後回報"
        let jwtQuote = MessageQuote(qid: "q-jwt", role: "assistant", text: "引用權杖 \(jwt)")
        let plainText = "明天早上九點開會整理筆記"
        let plainQuote = MessageQuote(qid: "q-plain", role: "user", text: "沒有任何憑證的引用")
        let strongText = "使用金鑰 \(strongKey) 測試"

        try outbox.append(
            id: "jwt-rec",
            text: jwtText,
            wireText: jwtText,
            quotes: [jwtQuote],
            filePaths: [],
            images: [],
            transcriptURLs: [],
            createdAt: t0
        )
        try outbox.append(
            id: "plain-rec",
            text: plainText,
            wireText: plainText,
            quotes: [plainQuote],
            filePaths: [],
            images: [],
            transcriptURLs: [],
            createdAt: t0
        )
        try outbox.append(
            id: "strong-rec",
            text: strongText,
            wireText: strongText,
            quotes: [],
            filePaths: [],
            images: [],
            transcriptURLs: [],
            createdAt: t0
        )

        // 正常功能：TTL 到期前明文仍應保留，不得提早遮罩
        try outbox.scrubExpired(now: beforeTTL, ttl: ttl)
        let beforeRecords = try outbox.read()
        let jwtBefore = try XCTUnwrap(beforeRecords.first { $0.id == "jwt-rec" })
        let strongBefore = try XCTUnwrap(beforeRecords.first { $0.id == "strong-rec" })
        XCTAssertEqual(jwtBefore.text, jwtText, "到期前不得提早遮罩 JWT")
        XCTAssertNil(jwtBefore.scrubbedAt)
        XCTAssertEqual(strongBefore.text, strongText, "到期前不得提早遮罩明確前綴金鑰")
        XCTAssertNil(strongBefore.scrubbedAt)

        // 到期後執行 scrubExpired
        try outbox.scrubExpired(now: afterTTL, ttl: ttl)
        let afterRecords = try outbox.read()
        let rawDisk = String(decoding: try Data(contentsOf: outbox.fileURL), as: UTF8.self)

        // 正常功能：無敏感內容的紀錄保持原樣；明確前綴金鑰照常遮罩
        let plainAfter = try XCTUnwrap(afterRecords.first { $0.id == "plain-rec" })
        XCTAssertEqual(plainAfter.text, plainText)
        XCTAssertEqual(plainAfter.wireText, plainText)
        XCTAssertEqual(plainAfter.quotes, [plainQuote])
        XCTAssertNil(plainAfter.scrubbedAt)

        let strongAfter = try XCTUnwrap(afterRecords.first { $0.id == "strong-rec" })
        XCTAssertFalse(strongAfter.text.contains(strongKey))
        XCTAssertTrue(strongAfter.text.contains("〔金鑰…"))
        XCTAssertNotNil(strongAfter.scrubbedAt)

        // 缺陷驗證：JWT 在 text／wireText／quotes 與磁碟檔案中都必須被遮罩並寫入 scrubbedAt
        let jwtAfter = try XCTUnwrap(afterRecords.first { $0.id == "jwt-rec" })
        XCTAssertFalse(jwtAfter.text.contains(jwt), "過期寄件匣 text 不得殘留明文 JWT")
        XCTAssertFalse(jwtAfter.text.contains(jwtPayload), "過期寄件匣 text 不得殘留 JWT payload")
        XCTAssertFalse(jwtAfter.wireText.contains(jwt), "過期寄件匣 wireText 不得殘留明文 JWT")
        XCTAssertFalse(jwtAfter.quotes[0].text.contains(jwt), "過期寄件匣 quotes 不得殘留明文 JWT")
        XCTAssertTrue(jwtAfter.text.contains("請驗證權杖"), "JWT 遮罩後應保留非敏感前文")
        XCTAssertTrue(jwtAfter.text.contains("後回報"), "JWT 遮罩後應保留非敏感後文")
        XCTAssertNotNil(jwtAfter.scrubbedAt, "遮罩 JWT 後應寫入 scrubbedAt")
        XCTAssertTrue(OutboxPersistence.isExpired(jwtAfter, now: afterTTL, ttl: ttl))
        XCTAssertFalse(rawDisk.contains(jwt), "磁碟上的寄件匣 JSON 不得殘留明文 JWT")
        XCTAssertFalse(rawDisk.contains(jwtPayload), "磁碟上的寄件匣 JSON 不得殘留 JWT payload")
    }

    // MARK: - K2 #4（子情況 2）：沒重開的一般聊天室寄件匣於啟動對帳時仍應過期清遮

    func testOutboxLaunchSweepScrubsExpiredPlaintextForUnopenedConversation() throws {
        let dir = try makeTempDir("health-r3-outbox-unopened")
        let store = Store(directory: dir)
        let project = store.addProject(path: dir.path)

        let expiredConv = store.createConversation(in: project.id)
        let freshConv = store.createConversation(in: project.id)
        let normalConv = store.createConversation(in: project.id)
        XCTAssertTrue(store.saveNow())

        let t0 = Date(timeIntervalSince1970: 1_760_000_000)
        let ttl = OutboxPersistence.plaintextTTL
        let afterTTL = t0.addingTimeInterval(ttl + 60)

        let expiredKey = Self.fakeOpenAIKey("e", count: 36)
        let freshKey = Self.fakeGitHubKey("f", count: 32)
        let expiredText = "請確認 \(expiredKey) 是否生效"
        let expiredQuote = MessageQuote(qid: "q-exp", role: "user", text: "舊引用 \(expiredKey)")
        let freshText = "剛送出 \(freshKey) 待確認"
        let normalText = "普通待送訊息：明天確認發布清單"

        let expiredOutbox = OutboxPersistence(directory: dir, conversationID: expiredConv.id)
        try expiredOutbox.append(
            id: "unopened-expired",
            text: expiredText,
            wireText: expiredText,
            quotes: [expiredQuote],
            filePaths: [],
            images: [],
            transcriptURLs: [],
            isCommanderDispatch: nil,
            createdAt: t0
        )

        let freshOutbox = OutboxPersistence(directory: dir, conversationID: freshConv.id)
        try freshOutbox.append(
            id: "unopened-fresh",
            text: freshText,
            wireText: freshText,
            quotes: [],
            filePaths: [],
            images: [],
            transcriptURLs: [],
            isCommanderDispatch: nil,
            createdAt: t0.addingTimeInterval(ttl - 60)
        )

        let normalOutbox = OutboxPersistence(directory: dir, conversationID: normalConv.id)
        try normalOutbox.append(
            id: "unopened-normal",
            text: normalText,
            wireText: normalText,
            quotes: [],
            filePaths: [],
            images: [],
            transcriptURLs: [],
            isCommanderDispatch: nil,
            createdAt: t0
        )

        // 模擬重開 App 執行啟動對帳，但使用者始終沒有點開任何一個聊天室格（不建立 ChatPane）
        let report = DispatchReconciler.reconcile(
            store: store,
            now: afterTTL,
            ttl: ttl,
            transcriptURLsProvider: { _ in [] }
        )

        // 正常功能：一般聊天室不得被誤判成派工帳本或產生派工通知
        XCTAssertTrue(report.transitions.isEmpty, "一般聊天室寄件匣清理不得誤建派工狀態轉換")
        XCTAssertTrue(report.rehydratedIDs.isEmpty, "一般聊天室寄件匣不得被誤補建為派工紀錄")
        XCTAssertTrue(report.notices.isEmpty, "一般聊天室寄件匣清理不得發出派工通知")

        // 正常功能：未過期寄件匣仍保留明文；無金鑰的過期一般訊息不被破壞或刪除
        let freshRecords = try freshOutbox.read()
        XCTAssertEqual(freshRecords.count, 1)
        XCTAssertEqual(freshRecords[0].text, freshText, "未逾 TTL 的一般聊天室寄件匣不得提早遮罩")
        XCTAssertNil(freshRecords[0].scrubbedAt)

        let normalRecords = try normalOutbox.read()
        XCTAssertEqual(normalRecords.count, 1)
        XCTAssertEqual(normalRecords[0].text, normalText, "無敏感資料的一般待送訊息應原樣保留")
        XCTAssertNil(normalRecords[0].scrubbedAt)

        // 缺陷驗證：未重開聊天室的過期明文金鑰必須於啟動對帳就被遮罩落盤
        let expiredRecords = try expiredOutbox.read()
        XCTAssertEqual(expiredRecords.count, 1)
        let expiredDisk = String(decoding: try Data(contentsOf: expiredOutbox.fileURL), as: UTF8.self)
        XCTAssertFalse(expiredDisk.contains(expiredKey), "未重開聊天室的過期寄件匣檔案不得殘留明文金鑰")
        XCTAssertFalse(expiredRecords[0].text.contains(expiredKey), "未重開聊天室的過期寄件匣 text 應已遮罩")
        XCTAssertFalse(expiredRecords[0].wireText.contains(expiredKey), "未重開聊天室的過期寄件匣 wireText 應已遮罩")
        XCTAssertFalse(expiredRecords[0].quotes[0].text.contains(expiredKey), "未重開聊天室的過期寄件匣 quotes 應已遮罩")
        XCTAssertTrue(expiredRecords[0].text.contains("〔金鑰…"))
        XCTAssertTrue(expiredRecords[0].text.contains("請確認"))
        XCTAssertTrue(expiredRecords[0].text.contains("是否生效"))
        XCTAssertNotNil(expiredRecords[0].scrubbedAt, "過期清遮後應記錄 scrubbedAt")
    }

    // MARK: - K2 #7：寄件匣落盤必須設定 0o700 目錄與 0o600 檔案 POSIX 權限

    func testOutboxPersistenceUsesRestrictivePOSIXPermissions() throws {
        let dir = try makeTempDir("health-r3-outbox-perm")
        let convID = UUID()
        let outbox = OutboxPersistence(directory: dir, conversationID: convID)

        let secret = Self.fakeOpenAIKey("p", count: 36)
        let msg = "附圖送出 \(secret)"
        let quote = MessageQuote(qid: "q-perm", role: "user", text: "正常引用內容")
        let pngBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x01, 0x02])
        let t0 = Date(timeIntervalSince1970: 1_760_000_000)

        try outbox.append(
            id: "perm-1",
            text: msg,
            wireText: msg,
            quotes: [quote],
            filePaths: [],
            images: [(data: pngBytes, mediaType: "image/png")],
            transcriptURLs: [],
            createdAt: t0
        )

        // 正常功能：JSON 與圖片附件可照常讀回且內容一致
        let records = try outbox.read()
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records[0].text, msg)
        XCTAssertEqual(records[0].quotes, [quote])
        XCTAssertEqual(records[0].images.count, 1)

        let restoredImages = try outbox.draftImages(records[0])
        XCTAssertEqual(restoredImages.count, 1)
        XCTAssertEqual(restoredImages[0].data, pngBytes)
        XCTAssertEqual(restoredImages[0].mediaType, "image/png")

        // 缺陷驗證：outbox 目錄、圖片子目錄應為 0o700；寄件匣 JSON 與圖片檔應為 0o600
        let outboxDir = dir.appendingPathComponent("outbox", isDirectory: true)
        let imageDir = outboxDir.appendingPathComponent(convID.uuidString.lowercased(), isDirectory: true)
        let imageFile = URL(fileURLWithPath: records[0].images[0].path)

        XCTAssertEqual(try posixMode(of: outboxDir), 0o700, "outbox 目錄權限應為 0o700")
        XCTAssertEqual(try posixMode(of: imageDir), 0o700, "outbox 圖片子目錄權限應為 0o700")
        XCTAssertEqual(try posixMode(of: outbox.fileURL), 0o600, "寄件匣 JSON 權限應為 0o600")
        XCTAssertEqual(try posixMode(of: imageFile), 0o600, "寄件匣圖片檔權限應為 0o600")

        // 正常功能：送達確認後移除紀錄與圖片仍能正常運作
        try outbox.remove(ids: ["perm-1"])
        XCTAssertTrue(try outbox.read().isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: outbox.fileURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: imageFile.path))
    }

    // MARK: - K2 #8：MemoryAdvice.submit 與 submitReview 寫入 collab.json 前必須遮罩敏感資料

    func testMemoryAdviceSubmitRedactsSensitiveData() throws {
        let dir = try makeTempDir("health-r3-memory-submit")
        let collabFile = dir.appendingPathComponent("collab.json")
        let board = CollabBoardModel()
        board.collabFileOverride = collabFile
        board.refreshAfterEdit = false

        let doneExp = expectation(description: "MemoryAdvice.submit writes two proposals")
        doneExp.expectedFulfillmentCount = 2
        board.onEditComplete = { ok in
            XCTAssertTrue(ok, "隔離 collab.json 寫入應成功")
            doneExp.fulfill()
        }

        let keyTitle = Self.fakeAWSKey("Q", count: 16)
        let keyContent = Self.fakeOpenAIKey("a", count: 36)
        let keySource = Self.fakeGitHubKey("b", count: 32)
        let keyRoom = Self.fakeHuggingFaceKey("c", count: 32)

        let sensitive = Handoff.MemoryProposal(
            title: "金鑰規則 \(keyTitle)",
            content: "保存流程含 \(keyContent) 與 <private>私人醫療備忘</private>",
            source: "原話含 \(keySource) 與 <private>私密出處</private>"
        )
        let normal = Handoff.MemoryProposal(
            title: "偏好繁體中文回覆",
            content: "所有說明文件皆使用繁體中文與自然段落",
            source: "使用者於交接前明確指示"
        )

        MemoryAdvice.submit([sensitive], from: "交接室 \(keyRoom)", board: board)
        MemoryAdvice.submit([normal], from: "正常施工室", board: board)
        wait(for: [doneExp], timeout: 5.0)
        board.onEditComplete = nil

        let rawData = try Data(contentsOf: collabFile)
        let rawText = String(decoding: rawData, as: UTF8.self)
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: rawData) as? [String: Any])
        let goals = try XCTUnwrap(root["goals"] as? [[String: Any]])
        XCTAssertEqual(goals.count, 2, "兩筆記憶提議都應成功寫入看板")

        // 正常功能：一般記憶提議保留完整內容且維持 proposed／使用者步驟
        let normalGoal = try XCTUnwrap(goals.first { ($0["title"] as? String) == "記憶：偏好繁體中文回覆" })
        XCTAssertEqual(normalGoal["status"] as? String, "proposed")
        XCTAssertEqual(normalGoal["by"] as? String, MemoryAdvice.boardBy)
        let normalDone = try XCTUnwrap(normalGoal["done"] as? String)
        XCTAssertTrue(normalDone.contains("所有說明文件皆使用繁體中文與自然段落"))
        XCTAssertTrue(normalDone.contains("使用者於交接前明確指示"))
        XCTAssertTrue(normalDone.contains("正常施工室"))
        let normalSteps = try XCTUnwrap(normalGoal["steps"] as? [[String: Any]])
        XCTAssertEqual(normalSteps.count, 1)
        XCTAssertEqual(normalSteps[0]["owner"] as? String, CollabBoardModel.user)

        let sensitiveGoal = try XCTUnwrap(goals.first { ($0["title"] as? String) != "記憶：偏好繁體中文回覆" })
        XCTAssertEqual(sensitiveGoal["status"] as? String, "proposed")
        let sensitiveDone = try XCTUnwrap(sensitiveGoal["done"] as? String)
        XCTAssertTrue(sensitiveDone.contains("保存流程含"), "遮罩後應保留非敏感說明文字")
        XCTAssertTrue(sensitiveDone.contains("原話含"), "遮罩後應保留非敏感出處前文")

        // 缺陷驗證：collab.json（及備份 .bak）不得殘留任何明文金鑰或 <private> 內容
        let forbidden = [keyTitle, keyContent, keySource, keyRoom, "私人醫療備忘", "私密出處"]
        for secret in forbidden {
            XCTAssertFalse(rawText.contains(secret), "MemoryAdvice.submit 寫入 collab.json 不得殘留敏感內容：\(secret)")
        }
        let bakFile = collabFile.appendingPathExtension("bak")
        if FileManager.default.fileExists(atPath: bakFile.path) {
            let bakText = String(decoding: try Data(contentsOf: bakFile), as: UTF8.self)
            for secret in forbidden {
                XCTAssertFalse(bakText.contains(secret), "collab.json.bak 亦不得殘留敏感內容：\(secret)")
            }
        }
    }

    func testMemoryAdviceSubmitReviewRedactsSensitiveData() throws {
        let dir = try makeTempDir("health-r3-memory-review")
        let collabFile = dir.appendingPathComponent("collab.json")
        let board = CollabBoardModel()
        board.collabFileOverride = collabFile
        board.refreshAfterEdit = false

        let doneExp = expectation(description: "MemoryAdvice.submitReview writes two proposals")
        doneExp.expectedFulfillmentCount = 2
        board.onEditComplete = { ok in
            XCTAssertTrue(ok, "隔離 collab.json 寫入應成功")
            doneExp.fulfill()
        }

        let keyTitle = Self.fakeAWSKey("R", count: 16)
        let keyContent = Self.fakeOpenAIKey("d", count: 36)
        let keySource = Self.fakeGitHubKey("e", count: 32)
        let keyRoom = Self.fakeHuggingFaceKey("f", count: 32)

        let sensitiveSkill = Handoff.MemoryProposal(
            title: "技能 \(keyTitle)",
            content: "腳本流程含 \(keyContent) 與 <private>私密腳本細節</private>",
            source: "檢討出處含 \(keySource)"
        )
        let normalMemory = Handoff.MemoryProposal(
            title: "測試須用暫存目錄",
            content: "單元測試一律隔離於暫存資料夾執行",
            source: "每日檢討摘要"
        )

        MemoryAdvice.submitReview([sensitiveSkill], from: "檢討室 \(keyRoom)", category: "skill", board: board)
        MemoryAdvice.submitReview([normalMemory], from: "正常檢討室", category: "memory", board: board)
        wait(for: [doneExp], timeout: 5.0)
        board.onEditComplete = nil

        let rawData = try Data(contentsOf: collabFile)
        let rawText = String(decoding: rawData, as: UTF8.self)
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: rawData) as? [String: Any])
        let goals = try XCTUnwrap(root["goals"] as? [[String: Any]])
        XCTAssertEqual(goals.count, 2, "兩筆檢討提議都應成功寫入看板")

        // 正常功能：一般檢討提議保留原文與正確分類前綴
        let normalGoal = try XCTUnwrap(goals.first { ($0["title"] as? String) == "記憶：測試須用暫存目錄" })
        XCTAssertEqual(normalGoal["status"] as? String, "proposed")
        let normalDone = try XCTUnwrap(normalGoal["done"] as? String)
        XCTAssertTrue(normalDone.contains("單元測試一律隔離於暫存資料夾執行"))
        XCTAssertTrue(normalDone.contains("每日檢討摘要"))
        XCTAssertTrue(normalDone.contains("正常檢討室"))
        let normalSteps = try XCTUnwrap(normalGoal["steps"] as? [[String: Any]])
        XCTAssertEqual(normalSteps.first?["text"] as? String, "審閱記憶提議，決定是否採納")

        let skillGoal = try XCTUnwrap(goals.first { ($0["title"] as? String)?.hasPrefix("技能提議：") == true })
        let skillDone = try XCTUnwrap(skillGoal["done"] as? String)
        XCTAssertTrue(skillDone.contains("腳本流程含"), "遮罩後應保留非敏感技能說明")
        let skillSteps = try XCTUnwrap(skillGoal["steps"] as? [[String: Any]])
        XCTAssertEqual(skillSteps.first?["text"] as? String, "審閱技能提議，決定是否採納")

        // 缺陷驗證：collab.json（及備份 .bak）不得殘留任何明文金鑰或 <private> 內容
        let forbidden = [keyTitle, keyContent, keySource, keyRoom, "私密腳本細節"]
        for secret in forbidden {
            XCTAssertFalse(rawText.contains(secret), "MemoryAdvice.submitReview 寫入 collab.json 不得殘留敏感內容：\(secret)")
        }
        let bakFile = collabFile.appendingPathExtension("bak")
        if FileManager.default.fileExists(atPath: bakFile.path) {
            let bakText = String(decoding: try Data(contentsOf: bakFile), as: UTF8.self)
            for secret in forbidden {
                XCTAssertFalse(bakText.contains(secret), "collab.json.bak 亦不得殘留敏感內容：\(secret)")
            }
        }
    }

    // MARK: - K2 #9：<private> 標籤過濾必須不區分大小寫

    func testPrivateSegmentsRedactsCaseInsensitively() {
        let marker = PrivateSegments.marker

        // 正常功能：既有小寫、巢狀小寫與不含標籤的一般文字／程式碼照常運作
        XCTAssertEqual(
            PrivateSegments.redact("前文 <private>機密內容</private> 後文"),
            "前文 \(marker) 後文"
        )
        XCTAssertEqual(
            PrivateSegments.redact("甲 <private>外 <private>內</private> 尾</private> 乙"),
            "甲 \(marker) 乙"
        )
        let plainCode = "struct Foo { private let x = 1 }; <div class=\"private\">正常內容</div>"
        XCTAssertEqual(PrivateSegments.redact(plainCode), plainCode, "非 <private> 標籤的一般程式碼與 HTML 不得被誤遮")

        // 缺陷驗證：首字大寫、全大寫、混用大小寫、巢狀與未閉合大寫標籤皆須遮蔽
        XCTAssertEqual(
            PrivateSegments.redact("前文 <Private>機密內容</Private> 後文"),
            "前文 \(marker) 後文",
            "首字大寫 <Private>…</Private> 必須被遮蔽"
        )
        XCTAssertEqual(
            PrivateSegments.redact("前文 <PRIVATE>機密二</PRIVATE> 後文"),
            "前文 \(marker) 後文",
            "全大寫 <PRIVATE>…</PRIVATE> 必須被遮蔽"
        )
        XCTAssertEqual(
            PrivateSegments.redact("前文 <Private>機密三</private> 後文"),
            "前文 \(marker) 後文",
            "大小寫混用 <Private>…</private> 必須被遮蔽"
        )
        XCTAssertEqual(
            PrivateSegments.redact("前文 <private>機密四</PRIVATE> 後文"),
            "前文 \(marker) 後文",
            "大小寫混用 <private>…</PRIVATE> 必須正確閉合且保留後文"
        )
        XCTAssertEqual(
            PrivateSegments.redact("甲 <Private>外層 <PRIVATE>內層</PRIVATE> 剩餘</Private> 乙"),
            "甲 \(marker) 乙",
            "大小寫混用巢狀標籤必須完整遮蔽並保留前後文"
        )
        XCTAssertEqual(
            PrivateSegments.redact("可見 <PRIVATE>未閉合機密"),
            "可見 \(marker)",
            "未閉合大寫 <PRIVATE> 應 fail-closed 遮蔽至結尾"
        )
    }

    // MARK: - 文末補充 LocalCompact：送往外部摘要模型前必須同時過濾 <private> 區段

    func testLocalCompactOutgoingInputRedactsPrivateSegmentsAndKeys() {
        let fakeKey = Self.fakeOpenAIKey("m", count: 36)
        let messages: [[String: Any]] = [
            [
                "role": "user",
                "content": "公開需求：重構排程模組 <private>私人健康檢查紀錄</private> 請整理進度",
            ],
            [
                "role": "assistant",
                "content": "已了解排程模組結構 <private>助手複述的私人細節</private> 下一步補測試",
            ],
            [
                "role": "assistant",
                "content": LocalCompact.ack,
            ],
            [
                "role": "tool",
                "content": "build ok <private>工具讀出的私密備註</private> key=\(fakeKey)",
            ],
        ]

        let output = LocalCompact.outgoingInput(messages, model: "TestLocalModel")

        // 正常功能：既有金鑰遮罩、對話外框、一般文字保留與 ack 略過仍成立
        XCTAssertFalse(output.contains(fakeKey), "既有金鑰遮罩功能不得受影響")
        XCTAssertTrue(output.contains("〔金鑰…"))
        XCTAssertTrue(output.contains("<對話紀錄>"))
        XCTAssertTrue(output.contains("</對話紀錄>"))
        XCTAssertTrue(output.contains("公開需求：重構排程模組"))
        XCTAssertTrue(output.contains("請整理進度"))
        XCTAssertTrue(output.contains("已了解排程模組結構"))
        XCTAssertTrue(output.contains("下一步補測試"))
        XCTAssertTrue(output.contains("build ok"))
        XCTAssertFalse(output.contains(LocalCompact.ack), "壓縮後系統補上的 ack 應維持略過")

        // 缺陷驗證：使用者、助手與工具結果中的 <private> 區段不得外洩給外部摘要模型
        XCTAssertFalse(output.contains("私人健康檢查紀錄"), "使用者訊息的 <private> 內容不得外傳")
        XCTAssertFalse(output.contains("助手複述的私人細節"), "助手訊息的 <private> 內容不得外傳")
        XCTAssertFalse(output.contains("工具讀出的私密備註"), "工具結果的 <private> 內容不得外傳")
        XCTAssertTrue(output.contains(PrivateSegments.marker), "應以 PrivateSegments.marker 取代私人段落")
    }
}
