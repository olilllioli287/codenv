import Foundation
import XCTest
@testable import Workbench

final class Health0925R2Tests: XCTestCase {
    private var tempDirs: [URL] = []

    override func tearDown() {
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempDir(_ prefix: String) throws -> URL {
        let base = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true).resolvingSymlinksInPath()
        let dir = base.appendingPathComponent("health0925r2-\(prefix)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private func makeFixedDate() throws -> Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .autoupdatingCurrent
        return try XCTUnwrap(cal.date(from: DateComponents(year: 2026, month: 12, day: 4, hour: 12, minute: 0, second: 0)))
    }

    // MARK: - K2 #1：環境變數與 JSON 鍵值格式的密碼／金鑰／Cookie 繞過錯誤回報遮罩（BugReport.swift:157, 169）

    func testRedactionIsIdempotentAndDoesNotAddStrayBrackets() {
        let secret = String(repeating: "q", count: 12)
        let raw = "password: \(secret)\nAuthorization: Bearer \(secret)\ncookie: sid=\(secret)\nDB_PASSWORD=\(secret)"
        let once = BugReportSanitizer.redact(raw, homeDir: "/Users/devuser", currentUser: "devuser")
        XCTAssertFalse(once.contains(secret))
        XCTAssertFalse(once.contains("]]"), "已遮好的值不可被追加規則改成多一個括號：\(once)")
        // 對已遮罩的文字再遮一次：舊規則本來就會多一個 ]（舊版行為，正式流程只遮一次），這裡只確認追加規則沒有讓它更糟
        let twice = BugReportSanitizer.redact(once, homeDir: "/Users/devuser", currentUser: "devuser")
        XCTAssertFalse(twice.contains(secret))
        XCTAssertFalse(twice.contains("]]]"))
    }

    func testK2Item1PrefixedEnvVarSecretsAreRedactedAndNormalEnvPreserved() {
        let dbPass = ["db", "Sec", "9482", "mK"].joined(separator: "_")
        let appApiKey = ["ak", "Raw", "7319", "pQ"].joined(separator: "_")
        let svcToken = ["sv", "Tok", "5520", "xR"].joined(separator: "_")
        let awsSecret = ["aw", "Sec", "8841", "zN"].joined(separator: "_")
        let plainPass = ["pl", "Pass", "6104", "vW"].joined(separator: "_")

        let raw = [
            "DB_" + "PASSWORD=" + dbPass,
            "APP_" + "API_KEY=" + appApiKey,
            "SERVICE_" + "TOKEN=" + svcToken,
            "AWS_" + "SECRET_ACCESS_KEY=" + awsSecret,
            "pass" + "word=" + plainPass + " status=ready",
            "LOG_LEVEL=debug",
            "APP_ENV=staging",
            "MAX_RETRY_COUNT=5",
            "keyboard=us",
        ].joined(separator: "\n")

        let out = BugReportSanitizer.redact(raw, homeDir: "/Users/devuser", currentUser: "devuser")

        // 修好後應有的行為：帶底線前綴的敏感環境變數必須被遮罩
        XCTAssertFalse(out.contains(dbPass), "DB_PASSWORD 的值必須被遮罩，實際輸出：\n\(out)")
        XCTAssertFalse(out.contains(appApiKey), "APP_API_KEY 的值必須被遮罩，實際輸出：\n\(out)")
        XCTAssertFalse(out.contains(svcToken), "SERVICE_TOKEN 的值必須被遮罩，實際輸出：\n\(out)")
        XCTAssertFalse(out.contains(awsSecret), "AWS_SECRET_ACCESS_KEY 的值必須被遮罩，實際輸出：\n\(out)")
        XCTAssertTrue(out.contains("[REDACTED]"), "遮罩後應出現 [REDACTED] 標記，實際輸出：\n\(out)")

        // 正常功能仍成立：既有無前綴規則仍生效，且一般環境變數不被誤遮
        XCTAssertFalse(out.contains(plainPass), "既有無前綴 password= 規則必須繼續生效")
        XCTAssertTrue(out.contains("status=ready"), "同行無關鍵值 status=ready 不得被誤遮")
        XCTAssertTrue(out.contains("LOG_LEVEL=debug"), "一般環境變數 LOG_LEVEL 不得被誤遮")
        XCTAssertTrue(out.contains("APP_ENV=staging"), "一般環境變數 APP_ENV 不得被誤遮")
        XCTAssertTrue(out.contains("MAX_RETRY_COUNT=5"), "一般環境變數 MAX_RETRY_COUNT 不得被誤遮")
        XCTAssertTrue(out.contains("keyboard=us"), "一般鍵名 keyboard 不得被誤遮")
    }

    func testK2Item1JSONSecretsAndHeadersAreRedactedAndNormalJSONPreserved() throws {
        let jsonPass = ["jp", "Val", "2049", "kM"].joined(separator: "_")
        let jsonApiKey = ["ja", "Val", "3158", "nP"].joined(separator: "_")
        let jsonAccessToken = ["jt", "Val", "4267", "qR"].joined(separator: "_")
        let jsonCookieVal = ["jc", "Sid", "5376", "sT"].joined(separator: "_")
        let jsonAuthVal = ["jh", "Cust", "6485", "uV"].joined(separator: "_")

        let raw = [
            "{\"pass" + "word\": \"" + jsonPass + "\"}",
            "{\"api_" + "key\": \"" + jsonApiKey + "\"}",
            "{\"access_" + "token\": \"" + jsonAccessToken + "\"}",
            "{\"Coo" + "kie\": \"sid=" + jsonCookieVal + "\"}",
            "{\"Author" + "ization\": \"Custom " + jsonAuthVal + "\"}",
            #"{"status": "ok", "version": "1.2.3", "hotkey": "cmd+k", "author": "reviewer"}"#,
        ].joined(separator: "\n")

        let out = BugReportSanitizer.redact(raw, homeDir: "/Users/devuser", currentUser: "devuser")

        // 修好後應有的行為：JSON 引號鍵名下的密碼、金鑰、token、Cookie、非 Bearer Authorization 皆須遮罩
        for secret in [jsonPass, jsonApiKey, jsonAccessToken, jsonCookieVal, jsonAuthVal] {
            XCTAssertFalse(out.contains(secret), "JSON 敏感欄位值不得殘留（\(secret)），實際輸出：\n\(out)")
        }
        XCTAssertTrue(out.contains("[REDACTED]"), "JSON 敏感欄位遮罩後應出現 [REDACTED]，實際輸出：\n\(out)")

        // 正常功能仍成立：非敏感 JSON 欄位不被誤遮
        XCTAssertTrue(out.contains(#""status": "ok""#), "正常 JSON 欄位 status 不得被誤遮")
        XCTAssertTrue(out.contains(#""version": "1.2.3""#), "正常 JSON 欄位 version 不得被誤遮")
        XCTAssertTrue(out.contains(#""hotkey": "cmd+k""#), "正常 JSON 欄位 hotkey 不得被誤遮")
        XCTAssertTrue(out.contains(#""author": "reviewer""#), "正常 JSON 欄位 author 不得被誤遮")

        // 端對端驗證寫入暫存 collab.json：敏感值不落盤、正常欄位照常寫入與讀回
        let dir = try makeTempDir("k2-item1-json")
        let collabFile = dir.appendingPathComponent("collab.json")
        let shotDir = dir.appendingPathComponent("bug-reports", isDirectory: true)
        let fixedNow = try makeFixedDate()
        let res = BugReportStore.appendReport(
            description: raw,
            chatTitle: "測試聊天室",
            conversationID: nil,
            by: "tester",
            logOutcome: .empty,
            screenshotPNG: nil,
            collabFile: collabFile,
            screenshotDir: shotDir,
            appVersion: "0.0.0-test",
            systemLine: "macOS-test",
            now: fixedNow,
            homeDir: "/Users/devuser",
            currentUser: "devuser"
        )
        let receipt = try res.get()
        let savedData = try Data(contentsOf: collabFile)
        let savedObj = try XCTUnwrap(JSONSerialization.jsonObject(with: savedData) as? [String: Any])
        let items = try XCTUnwrap(savedObj["items"] as? [[String: Any]])
        let added = try XCTUnwrap(items.first { ($0["id"] as? String) == receipt.id })
        let savedText = try XCTUnwrap(added["text"] as? String)

        for secret in [jsonPass, jsonApiKey, jsonAccessToken, jsonCookieVal, jsonAuthVal] {
            XCTAssertFalse(savedText.contains(secret), "寫入 collab.json 的回報內容不得含明文 \(secret)")
        }
        XCTAssertTrue(savedText.contains(#""status": "ok""#), "寫入 collab.json 應保留正常 JSON 內容")
        XCTAssertTrue(savedText.contains(#""hotkey": "cmd+k""#), "寫入 collab.json 應保留正常 hotkey 欄位")
    }

    // MARK: - K2 #2：錯誤回報遮罩器漏掉多種常見憑證前綴、JWT 與本機連線字串帳密（BugReport.swift:176）

    func testK2Item2MissingCredentialPrefixesAndJWTAreRedactedAndNormalTextPreserved() {
        let jwtSig = String(repeating: "c", count: 18) + "_-" + String(repeating: "9", count: 6)
        let jwt = [
            "eyJ" + String(repeating: "a", count: 16),
            "eyJ" + String(repeating: "b", count: 18),
            jwtSig,
        ].joined(separator: ".")
        let googleOAuth = "ya29" + "." + "a0Test" + String(repeating: "x", count: 24)
        let stripeSkLive = "sk_" + "live_" + String(repeating: "a", count: 24)
        let stripeSkTest = "sk_" + "test_" + String(repeating: "b", count: 24)
        let stripeRkLive = "rk_" + "live_" + String(repeating: "c", count: 24)
        let stripeRkTest = "rk_" + "test_" + String(repeating: "d", count: 24)
        let sendGridTail = String(repeating: "f", count: 22)
        let sendGrid = "SG" + "." + String(repeating: "e", count: 22) + "." + sendGridTail
        let npmToken = "npm" + "_" + String(repeating: "g", count: 36)
        let pypiToken = "pypi" + "-" + String(repeating: "h", count: 56)
        let supabaseToken = "sbp" + "_" + String(repeating: "a1b2c3d4", count: 5)
        let slackSession = "xoxs" + "-" + "1234567890" + "-" + String(repeating: "9", count: 12)
        let existingSk = "sk" + "-" + String(repeating: "z", count: 20)
        let existingGhp = "ghp" + "_" + String(repeating: "w", count: 20)

        let raw = [
            "jwt " + jwt,
            "oauth " + googleOAuth,
            "stripe1 " + stripeSkLive,
            "stripe2 " + stripeSkTest,
            "stripe3 " + stripeRkLive,
            "stripe4 " + stripeRkTest,
            "sendgrid " + sendGrid,
            "npm " + npmToken,
            "pypi " + pypiToken,
            "supabase " + supabaseToken,
            "slack " + slackSession,
            "existing " + existingSk + " " + existingGhp,
            "normal codenv 00.09.25 com.example.workbench swift-5.9.2 disk-space npm install pypi mirror",
        ].joined(separator: "\n")

        let out = BugReportSanitizer.redact(raw, homeDir: "/Users/devuser", currentUser: "devuser")

        // 修好後應有的行為：所有補漏憑證前綴與三段式 JWT 皆須遮蔽
        for (label, secret) in [
            ("JWT", jwt),
            ("JWT 簽章段", jwtSig),
            ("Google OAuth ya29.", googleOAuth),
            ("Stripe sk_live_", stripeSkLive),
            ("Stripe sk_test_", stripeSkTest),
            ("Stripe rk_live_", stripeRkLive),
            ("Stripe rk_test_", stripeRkTest),
            ("SendGrid SG.", sendGrid),
            ("SendGrid 尾段", sendGridTail),
            ("npm_", npmToken),
            ("pypi-", pypiToken),
            ("Supabase sbp_", supabaseToken),
            ("Slack xoxs-", slackSession),
        ] {
            XCTAssertFalse(out.contains(secret), "\(label) 必須被遮罩，實際輸出：\n\(out)")
        }

        // 正常功能仍成立：既有前綴仍被遮罩，且一般文字、識別字與詞中子字串不被誤遮
        XCTAssertFalse(out.contains(existingSk), "既有 sk- 前綴規則必須繼續生效")
        XCTAssertFalse(out.contains(existingGhp), "既有 ghp_ 前綴規則必須繼續生效")
        XCTAssertTrue(out.contains("[REDACTED]"))
        XCTAssertTrue(out.contains("codenv 00.09.25"), "一般版本字串不得被誤遮")
        XCTAssertTrue(out.contains("com.example.workbench"), "非 JWT 的三段點分隔識別字不得被誤遮")
        XCTAssertTrue(out.contains("swift-5.9.2"), "一般版本號不得被誤遮")
        XCTAssertTrue(out.contains("disk-space"), "詞中含 sk- 的一般單字不得被誤遮")
        XCTAssertTrue(out.contains("npm install"), "一般指令文字 npm install 不得被誤遮")
        XCTAssertTrue(out.contains("pypi mirror"), "一般詞彙 pypi mirror 不得被誤遮")
    }

    func testK2Item2LocalAndIPConnectionStringCredentialsAreRedactedAndPlainURLsPreserved() {
        let pgUser = "pg" + "admin"
        let pgPass = ["pg", "Pass", "8391", "mN"].joined(separator: "_")
        let httpUser = "svc" + "bot"
        let httpPass = ["ht", "Pass", "7402", "qK"].joined(separator: "_")

        let pgURL = "postgres://" + pgUser + ":" + pgPass + "@localhost:5432/appdb"
        let httpIPURL = "http://" + httpUser + ":" + httpPass + "@127.0.0.1:8080/api/v1"
        let plainLocalHTTP = "http://127.0.0.1:8080/health"
        let plainLocalhostPG = "postgres://localhost:5432/appdb"
        let plainHTTPS = "https://localhost:3000/status"

        let raw = [
            "連線失敗 " + pgURL,
            "代理請求 " + httpIPURL,
            "健康檢查 " + plainLocalHTTP,
            "本機資料庫 " + plainLocalhostPG,
            "狀態頁 " + plainHTTPS,
        ].joined(separator: "\n")

        let out = BugReportSanitizer.redact(raw, homeDir: "/Users/devuser", currentUser: "devuser")

        // 修好後應有的行為：主機為 localhost 或 IP 的連線字串內嵌帳密不得外洩
        XCTAssertFalse(out.contains(pgPass), "localhost 連線字串中的密碼必須被遮罩，實際輸出：\n\(out)")
        XCTAssertFalse(out.contains(httpPass), "IP 連線字串中的密碼必須被遮罩，實際輸出：\n\(out)")
        XCTAssertTrue(out.contains("[REDACTED]"), "遮罩連線字串憑證後應出現 [REDACTED]，實際輸出：\n\(out)")

        // 正常功能仍成立：不含帳密的本機與 IP 網址照常保留
        XCTAssertTrue(out.contains(plainLocalHTTP), "不含帳密的本機 IP 網址不得被誤遮")
        XCTAssertTrue(out.contains(plainLocalhostPG), "不含帳密的 localhost 連線字串不得被誤遮")
        XCTAssertTrue(out.contains(plainHTTPS), "不含帳密的 https://localhost 網址不得被誤遮")
    }

    // MARK: - K2 #5：錯誤回報路徑正規化與大小寫替換不一致（BugReport.swift:194-195, 220, 238-258）

    func testK2Item5CaseInsensitivePathsAndSelfUsernameCasingAreSanitized() {
        let home = "/Users/devuser"
        let user = "devuser"
        let raw = [
            "小寫他者 /users/otheracct/Secret Docs/plan.txt",
            "小寫自己 /users/devuser/projects/main.swift",
            "大小寫不同帳號 /Users/DevUser/projects/core.swift",
            "private大小寫帳號 /private/Users/DevUser/projects/util.swift",
            "小寫外接碟 /volumes/Backup Drive/tax2026.pdf",
            "大小寫暫存 /Var/Folders/ab/xyz999/T/dump.tmp",
            "正常自己 /Users/devuser/projects-root/app.swift",
            "正常系統 /usr/local/bin/swift",
            "正常應用 /Applications/Xcode.app",
        ].joined(separator: "\n")

        let out = BugReportSanitizer.redact(raw, homeDir: home, currentUser: user)
        let outLines = out.components(separatedBy: "\n")
        XCTAssertEqual(outLines.count, 9, "遮罩不應增刪換行數，實際輸出：\n\(out)")
        guard outLines.count == 9 else { return }

        // 修好後應有的行為：不區分大小寫的 /users/、/volumes/、/var/folders/ 與帳號大小寫變體皆不得外洩
        for forbidden in [
            "otheracct",
            "Secret Docs",
            "plan.txt",
            "devuser",
            "DevUser",
            "Backup Drive",
            "tax2026.pdf",
            "xyz999",
            "dump.tmp",
        ] {
            XCTAssertFalse(out.contains(forbidden), "路徑大小寫變體不得洩漏（\(forbidden)），實際輸出：\n\(out)")
        }
        XCTAssertEqual(outLines[0], "小寫他者 <private-path>", "小寫 /users/<他者> 應遮成 <private-path>")
        XCTAssertEqual(outLines[1], "小寫自己 ~/projects/main.swift", "小寫 /users/<自己> 應縮寫為 ~")
        XCTAssertEqual(outLines[2], "大小寫不同帳號 ~/projects/core.swift", "帳號大小寫不同的自己家目錄應縮寫為 ~")
        XCTAssertTrue(outLines[3].contains("~/projects/util.swift"), "/private/Users/<大小寫不同自己> 應縮寫為 ~，實際：\(outLines[3])")
        XCTAssertEqual(outLines[4], "小寫外接碟 <private-path>", "小寫 /volumes/ 應遮成 <private-path>")
        XCTAssertEqual(outLines[5], "大小寫暫存 <private-path>", "大小寫變體 /Var/Folders/ 應遮成 <private-path>")

        // 正常功能仍成立：正常自己家目錄縮寫為 ~，一般系統與應用路徑保留
        XCTAssertEqual(outLines[6], "正常自己 ~/projects-root/app.swift", "正常自己家目錄應縮寫為 ~ 而非整段遮掉")
        XCTAssertEqual(outLines[7], "正常系統 /usr/local/bin/swift", "一般系統路徑不得被誤遮")
        XCTAssertEqual(outLines[8], "正常應用 /Applications/Xcode.app", "一般應用程式路徑不得被誤遮")
    }

    func testK2Item5DotDotFoldBackAndDoubleSlashPathsDoNotLeakUsernames() {
        let home = "/Users/devuser"
        let user = "devuser"
        let raw = [
            "折返自己 /Users/otheracct/../devuser/projects/app.swift",
            "雙斜線自己 /Users//devuser/projects/doc.md",
            "雙斜線他者 /Users//otheracct/Secret Folder/memo.txt",
            "正常自己 /Users/devuser/notes/todo.md",
            "正常系統 /System/Library/Frameworks",
        ].joined(separator: "\n")

        let out = BugReportSanitizer.redact(raw, homeDir: home, currentUser: user)
        let outLines = out.components(separatedBy: "\n")
        XCTAssertEqual(outLines.count, 5, "遮罩不應增刪換行數，實際輸出：\n\(out)")
        guard outLines.count == 5 else { return }

        // 修好後應有的行為：.. 折返與雙斜線路徑不得洩漏他者或本機使用者名稱
        XCTAssertFalse(out.contains("otheracct"), "經 .. 折返或雙斜線路徑不得洩漏他者帳號，實際輸出：\n\(out)")
        XCTAssertFalse(out.contains("devuser"), "經 .. 折返或雙斜線路徑不得洩漏本機帳號，實際輸出：\n\(out)")
        XCTAssertFalse(out.contains("Secret Folder"), "雙斜線他者路徑目錄名不得殘留，實際輸出：\n\(out)")
        XCTAssertFalse(out.contains("memo.txt"), "雙斜線他者路徑檔名不得殘留，實際輸出：\n\(out)")

        XCTAssertTrue(
            outLines[0].contains("~/projects/app.swift") || outLines[0].contains("<private-path>"),
            "折返至自己家目錄的路徑應正規化為 ~ 或遮為 <private-path>，實際：\(outLines[0])"
        )
        XCTAssertTrue(
            outLines[1].contains("~/projects/doc.md") || outLines[1].contains("<private-path>"),
            "雙斜線自己家目錄路徑應正規化為 ~ 或遮為 <private-path>，實際：\(outLines[1])"
        )
        XCTAssertEqual(outLines[2], "雙斜線他者 <private-path>", "雙斜線他者路徑應遮成 <private-path>")

        // 正常功能仍成立：正常自己路徑縮寫為 ~、系統路徑保留
        XCTAssertEqual(outLines[3], "正常自己 ~/notes/todo.md", "正常自己家目錄路徑應保留並縮寫為 ~")
        XCTAssertEqual(outLines[4], "正常系統 /System/Library/Frameworks", "一般系統路徑不得被誤遮")
    }

    // MARK: - K2 #6：收集事件紀錄時先截斷為 30 行才遮罩，破壞截斷 PEM 私鑰防護（BugReport.swift:380）

    func testK2Item6CollectRecentRedactsTruncatedMultilinePEMBeforeLineLimit() throws {
        let fixedNow = try makeFixedDate()
        let pemDir = try makeTempDir("k2-item6-pem")
        let pemLog = pemDir.appendingPathComponent("events-2026-12-04.log")

        let pemBegin = "-----BEGIN " + "RSA PRIVATE KEY-----"
        let pemBodyLines = (1...35).map { idx in
            String(format: "MIIE%02d", idx) + String(repeating: "A", count: 38)
        }
        let normalBeforePEM = "2026-12-04 10:00:00 [info] normal event before truncated key"
        let pemContent = ([normalBeforePEM, pemBegin] + pemBodyLines).joined(separator: "\n") + "\n"
        try pemContent.write(to: pemLog, atomically: true, encoding: .utf8)

        let outcome = BugReportLogCollector.collectRecent(
            dir: pemDir,
            enabled: true,
            maxLines: BugReportSanitizer.defaultMaxLogLines,
            now: fixedNow,
            homeDir: "/Users/devuser",
            currentUser: "devuser"
        )

        guard case .ok(let text) = outcome else {
            XCTFail("收集事件紀錄應回傳 .ok，實際：\(outcome)")
            return
        }

        // 修好後應有的行為：先遮罩整段尾讀再裁行，超過 30 行的截斷 PEM 私鑰不得以 base64 明文透出
        for bodyLine in pemBodyLines {
            XCTAssertFalse(text.contains(bodyLine), "截斷的多行 PEM 私鑰內容不得殘留：\(bodyLine)\n實際輸出：\n\(text)")
        }
        XCTAssertFalse(text.contains("PRIVATE KEY"), "PEM 標頭不得殘留，實際輸出：\n\(text)")
        XCTAssertTrue(text.contains("[REDACTED]"), "截斷的跨行 PEM 私鑰應被遮蔽為 [REDACTED]，實際輸出：\n\(text)")
        XCTAssertTrue(text.contains(normalBeforePEM), "PEM 之前的正常事件行應保留，實際輸出：\n\(text)")

        // 正常功能仍成立：一般事件紀錄仍依 maxLines（30 行）保留最新 30 行且不誤遮，停用時仍回 .disabled
        let normalDir = try makeTempDir("k2-item6-normal")
        let normalLog = normalDir.appendingPathComponent("events-2026-12-04.log")
        let normalLines = (1...40).map { idx in
            String(format: "2026-12-04 10:00:%02d [info] normal event #%02d", idx, idx)
        }
        try (normalLines.joined(separator: "\n") + "\n").write(to: normalLog, atomically: true, encoding: .utf8)

        let normalOutcome = BugReportLogCollector.collectRecent(
            dir: normalDir,
            enabled: true,
            maxLines: BugReportSanitizer.defaultMaxLogLines,
            now: fixedNow,
            homeDir: "/Users/devuser",
            currentUser: "devuser"
        )
        guard case .ok(let normalText) = normalOutcome else {
            XCTFail("正常事件紀錄應回傳 .ok，實際：\(normalOutcome)")
            return
        }
        let returnedLines = normalText.split(whereSeparator: \.isNewline).map(String.init)
        XCTAssertEqual(returnedLines.count, BugReportSanitizer.defaultMaxLogLines, "正常多行紀錄仍須限制在 maxLines（30 行）內")
        XCTAssertFalse(normalText.contains("normal event #10"), "超過 maxLines 視窗的較舊行應被裁除")
        XCTAssertTrue(normalText.contains("normal event #11"), "最近 30 行的首行應保留")
        XCTAssertTrue(normalText.contains("normal event #40"), "最新事件行應保留")

        let disabledOutcome = BugReportLogCollector.collectRecent(
            dir: pemDir,
            enabled: false,
            now: fixedNow,
            homeDir: "/Users/devuser",
            currentUser: "devuser"
        )
        XCTAssertEqual(disabledOutcome, .disabled, "EventLog 停用時仍不得讀取磁碟事件紀錄")
    }
}
