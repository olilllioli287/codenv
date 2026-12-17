import AppKit
import Foundation
import WebKit
import XCTest
@testable import Workbench

final class Health0916ChatPaneTests: XCTestCase {
    private func makeTempDir(prefix: String) throws -> URL {
        let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        let dir = base.appendingPathComponent("\(prefix)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeSamplePNG(red: UInt8, green: UInt8, blue: UInt8) throws -> Data {
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 2,
            pixelsHigh: 2,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        let color = NSColor(
            deviceRed: CGFloat(red) / 255,
            green: CGFloat(green) / 255,
            blue: CGFloat(blue) / 255,
            alpha: 1
        )
        for x in 0..<2 {
            for y in 0..<2 {
                rep.setColor(color, atX: x, y: y)
            }
        }
        return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
    }

    // MARK: - 1. 路徑尾端附加不存在子路徑繞過防執行邊界

    @MainActor
    func testH01_finderTargetDoesNotOpenAppPackageOrFileViaNonexistentSubpath() throws {
        let dir = try makeTempDir(prefix: "health0916-h01")
        defer { try? FileManager.default.removeItem(at: dir) }

        // 建立合成 .app 套件與可執行腳本假檔（絕不呼叫 NSWorkspace.shared.open）
        let fakeApp = dir.appendingPathComponent("Fake.app", isDirectory: true)
        let contentsDir = fakeApp.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contentsDir, withIntermediateDirectories: true)
        let infoPlist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>CFBundleIdentifier</key>
            <string>com.example.health0916.fakeapp</string>
            <key>CFBundleName</key>
            <string>Fake</string>
            <key>CFBundlePackageType</key>
            <string>APPL</string>
        </dict>
        </plist>
        """
        try Data(infoPlist.utf8).write(to: contentsDir.appendingPathComponent("Info.plist"))
        XCTAssertTrue(NSWorkspace.shared.isFilePackage(atPath: fakeApp.path), "測試前提：Fake.app 必須被 macOS 辨識為套件")

        let scriptFile = dir.appendingPathComponent("script.command")
        try Data("#!/bin/sh\necho ok\n".utf8).write(to: scriptFile)

        // 既有的正常邊界行為先核對（不可破壞）
        let directApp = ChatPane.finderTarget(fakeApp)
        XCTAssertEqual(directApp.url.standardizedFileURL.resolvingSymlinksInPath(), fakeApp.standardizedFileURL.resolvingSymlinksInPath())
        XCTAssertTrue(directApp.select, "直接點擊 .app 套件必須是選取而非執行")

        let directScript = ChatPane.finderTarget(scriptFile)
        XCTAssertEqual(directScript.url.standardizedFileURL.resolvingSymlinksInPath(), scriptFile.standardizedFileURL.resolvingSymlinksInPath())
        XCTAssertTrue(directScript.select, "直接點擊一般檔案必須是選取而非執行")

        let directDir = ChatPane.finderTarget(dir)
        XCTAssertEqual(directDir.url.standardizedFileURL.resolvingSymlinksInPath(), dir.standardizedFileURL.resolvingSymlinksInPath())
        XCTAssertFalse(directDir.select, "一般資料夾應在 Finder 開啟")

        let missingInDir = ChatPane.finderTarget(dir.appendingPathComponent("missing.txt"))
        XCTAssertEqual(missingInDir.url.standardizedFileURL.resolvingSymlinksInPath(), dir.standardizedFileURL.resolvingSymlinksInPath())
        XCTAssertFalse(missingInDir.select, "一般資料夾內不存在的檔案應開啟最近一層資料夾")

        func assertSafeFallback(
            for nonexistentSubpath: URL,
            existingItem: URL,
            parentDir: URL,
            file: StaticString = #filePath,
            line: UInt = #line
        ) {
            let target = ChatPane.finderTarget(nonexistentSubpath)
            if target.select {
                // 若採「停在檔案／套件並改以 select: true 選取」，仍符合絕不執行邊界。
                XCTAssertEqual(
                    target.url.standardizedFileURL.resolvingSymlinksInPath(),
                    existingItem.standardizedFileURL.resolvingSymlinksInPath(),
                    file: file,
                    line: line
                )
            } else {
                // select == false 代表 revealInFinder 會直接呼叫 NSWorkspace.shared.open(target.url)，
                // 目標必須是存在的非套件資料夾（此處應為 parentDir），絕不可是一般檔案或 .app 套件。
                var isDir: ObjCBool = false
                XCTAssertTrue(
                    FileManager.default.fileExists(atPath: target.url.path, isDirectory: &isDir),
                    "select == false 的目標必須存在：\(target.url.path)",
                    file: file,
                    line: line
                )
                XCTAssertTrue(
                    isDir.boolValue,
                    "select == false 時不得對一般檔案呼叫 NSWorkspace.open：\(target.url.path)",
                    file: file,
                    line: line
                )
                XCTAssertFalse(
                    NSWorkspace.shared.isFilePackage(atPath: target.url.path),
                    "select == false 時不得對 .app 套件呼叫 NSWorkspace.open：\(target.url.path)",
                    file: file,
                    line: line
                )
                XCTAssertEqual(
                    target.url.standardizedFileURL.resolvingSymlinksInPath(),
                    parentDir.standardizedFileURL.resolvingSymlinksInPath(),
                    file: file,
                    line: line
                )
            }
        }

        // 重現核心案例：已存在 .app 或檔案尾端附加不存在子路徑
        assertSafeFallback(for: fakeApp.appendingPathComponent("x"), existingItem: fakeApp, parentDir: dir)
        assertSafeFallback(for: fakeApp.appendingPathComponent("a/b/c"), existingItem: fakeApp, parentDir: dir)
        assertSafeFallback(for: scriptFile.appendingPathComponent("x"), existingItem: scriptFile, parentDir: dir)
        assertSafeFallback(for: scriptFile.appendingPathComponent("a/b"), existingItem: scriptFile, parentDir: dir)
    }

    // MARK: - 2a. WKWebView 點擊連結漏做 URL scheme 白名單

    @MainActor
    func testH02a_linkActivatedEnforcesURLSchemeWhitelist() throws {
        let chatIndexURL = ChatPane.chatFolder.appendingPathComponent("index.html")

        // 白名單 scheme 與 file:// 應維持原本行為
        let httpsURL = try XCTUnwrap(URL(string: "https://example.com/path"))
        let httpURL = try XCTUnwrap(URL(string: "http://example.com"))
        let mailtoURL = try XCTUnwrap(URL(string: "mailto:user@example.com"))
        let upperHTTPSURL = try XCTUnwrap(URL(string: "HTTPS://EXAMPLE.COM/UPPER"))
        let fileURL = URL(fileURLWithPath: "/tmp/sample.txt")

        XCTAssertEqual(
            ChatPane.navigationDecision(navigationType: .linkActivated, url: httpsURL, isMainFrame: true, chatPageURL: chatIndexURL),
            .openExternal(httpsURL)
        )
        XCTAssertEqual(
            ChatPane.navigationDecision(navigationType: .linkActivated, url: httpURL, isMainFrame: true, chatPageURL: chatIndexURL),
            .openExternal(httpURL)
        )
        XCTAssertEqual(
            ChatPane.navigationDecision(navigationType: .linkActivated, url: mailtoURL, isMainFrame: true, chatPageURL: chatIndexURL),
            .openExternal(mailtoURL)
        )
        XCTAssertEqual(
            ChatPane.navigationDecision(navigationType: .linkActivated, url: upperHTTPSURL, isMainFrame: true, chatPageURL: chatIndexURL),
            .openExternal(upperHTTPSURL)
        )
        XCTAssertEqual(
            ChatPane.navigationDecision(navigationType: .linkActivated, url: fileURL, isMainFrame: true, chatPageURL: chatIndexURL),
            .revealFile(fileURL)
        )

        // 非 http / https / mailto / file 的任意自訂 scheme 必須被攔截為 .cancel，不得交給 NSWorkspace.shared.open
        let disallowedURLs = [
            "shortcuts://run-shortcut?name=demo",
            "ssh://user@host.example",
            "smb://server.local/share",
            "vscode://file/etc/hosts",
            "javascript:alert(1)",
        ]
        for raw in disallowedURLs {
            let url = try XCTUnwrap(URL(string: raw))
            let decision = ChatPane.navigationDecision(
                navigationType: .linkActivated,
                url: url,
                isMainFrame: true,
                chatPageURL: chatIndexURL
            )
            XCTAssertEqual(decision, .cancel, "點擊非白名單 scheme（\(raw)）不得開啟外部 App")
        }
    }

    // MARK: - 2b. WKWebView 非點擊導覽無條件放行（但不可擋掉聊天頁本身載入與重載）

    @MainActor
    func testH02b_nonLinkNavigationAllowsOnlyChatPageAndBlocksExternalOrSubframe() throws {
        let chatIndexURL = ChatPane.chatFolder.appendingPathComponent("index.html")

        // 聊天頁本身透過 loadFileURL(..., allowingReadAccessTo:) 與 reload() 載入，兩者都必須持續放行
        XCTAssertEqual(
            ChatPane.navigationDecision(navigationType: .other, url: chatIndexURL, isMainFrame: true, chatPageURL: chatIndexURL),
            .allow,
            "聊天頁初始 loadFileURL 必須放行"
        )
        XCTAssertEqual(
            ChatPane.navigationDecision(navigationType: .reload, url: chatIndexURL, isMainFrame: true, chatPageURL: chatIndexURL),
            .allow,
            "聊天頁手動 reload() 必須放行"
        )
        XCTAssertEqual(
            ChatPane.navigationDecision(navigationType: .backForward, url: chatIndexURL, isMainFrame: true, chatPageURL: chatIndexURL),
            .allow,
            "網頁程序崩潰後的 reload() 是以 .backForward 進來，必須放行"
        )
        XCTAssertEqual(
            ChatPane.navigationDecision(navigationType: .backForward, url: URL(fileURLWithPath: "/etc/hosts"), isMainFrame: true, chatPageURL: chatIndexURL),
            .cancel,
            "上一頁／下一頁到聊天頁以外仍須擋掉"
        )

        // 非點擊導覽至外部網站、表單送出、無關本機檔、subframe 或空 URL 一律必須取消
        let externalURL = try XCTUnwrap(URL(string: "https://evil.example/"))
        let formTargetURL = try XCTUnwrap(URL(string: "https://evil.example/submit"))
        let unrelatedLocalURL = URL(fileURLWithPath: "/etc/hosts")

        XCTAssertEqual(
            ChatPane.navigationDecision(navigationType: .other, url: externalURL, isMainFrame: true, chatPageURL: chatIndexURL),
            .cancel,
            "主框架非點擊導覽至外部網址（如 meta refresh／location 變更）必須擋掉"
        )
        XCTAssertEqual(
            ChatPane.navigationDecision(navigationType: .formSubmitted, url: formTargetURL, isMainFrame: true, chatPageURL: chatIndexURL),
            .cancel,
            "表單送出導覽至外部網址必須擋掉"
        )
        XCTAssertEqual(
            ChatPane.navigationDecision(navigationType: .other, url: unrelatedLocalURL, isMainFrame: true, chatPageURL: chatIndexURL),
            .cancel,
            "主框架非點擊導覽至聊天頁以外的本機檔必須擋掉"
        )
        XCTAssertEqual(
            ChatPane.navigationDecision(navigationType: .other, url: externalURL, isMainFrame: false, chatPageURL: chatIndexURL),
            .cancel,
            "subframe／iframe 導覽至外部網址必須擋掉"
        )
        XCTAssertEqual(
            ChatPane.navigationDecision(navigationType: .other, url: chatIndexURL, isMainFrame: false, chatPageURL: chatIndexURL),
            .cancel,
            "非主框架（subframe 或 targetFrame == nil）導覽不可放行"
        )
        XCTAssertEqual(
            ChatPane.navigationDecision(navigationType: .other, url: nil, isMainFrame: true, chatPageURL: chatIndexURL),
            .cancel,
            "無 URL 的非點擊導覽不可無條件放行"
        )
    }

    // MARK: - 2c. 橋接訊息未檢查 isMainFrame 與來源 URL

    @MainActor
    func testH02c_scriptMessageRequiresMainFrameAndTrustedChatOrigin() throws {
        let chatIndexURL = ChatPane.chatFolder.appendingPathComponent("index.html")
        let externalURL = try XCTUnwrap(URL(string: "https://evil.example/"))
        let otherLocalFileURL = URL(fileURLWithPath: "/tmp/untrusted.html")

        // 合法來源：同一 WKWebView、主框架、聊天頁 index.html
        XCTAssertTrue(
            ChatPane.shouldAcceptScriptMessage(
                isSameWebView: true,
                isMainFrame: true,
                frameURL: chatIndexURL,
                chatPageURL: chatIndexURL
            ),
            "來自聊天頁主框架的橋接訊息應正常接受"
        )
        XCTAssertFalse(
            ChatPane.shouldAcceptScriptMessage(
                isSameWebView: false,
                isMainFrame: true,
                frameURL: chatIndexURL,
                chatPageURL: chatIndexURL
            ),
            "非目前 webView 的訊息必須拒絕"
        )

        // 重現核心案例：subframe 或非聊天頁來源的訊息必須拒絕
        XCTAssertFalse(
            ChatPane.shouldAcceptScriptMessage(
                isSameWebView: true,
                isMainFrame: false,
                frameURL: chatIndexURL,
                chatPageURL: chatIndexURL
            ),
            "subframe（isMainFrame == false）送出的橋接訊息必須拒絕"
        )
        XCTAssertFalse(
            ChatPane.shouldAcceptScriptMessage(
                isSameWebView: true,
                isMainFrame: false,
                frameURL: externalURL,
                chatPageURL: chatIndexURL
            ),
            "外部 subframe 送出的橋接訊息必須拒絕"
        )
        XCTAssertFalse(
            ChatPane.shouldAcceptScriptMessage(
                isSameWebView: true,
                isMainFrame: true,
                frameURL: externalURL,
                chatPageURL: chatIndexURL
            ),
            "外部網頁主框架送出的橋接訊息必須拒絕"
        )
        XCTAssertFalse(
            ChatPane.shouldAcceptScriptMessage(
                isSameWebView: true,
                isMainFrame: true,
                frameURL: otherLocalFileURL,
                chatPageURL: chatIndexURL
            ),
            "聊天頁以外本機檔案送出的橋接訊息必須拒絕"
        )
        XCTAssertFalse(
            ChatPane.shouldAcceptScriptMessage(
                isSameWebView: true,
                isMainFrame: true,
                frameURL: nil,
                chatPageURL: chatIndexURL
            ),
            "缺少來源 URL 的橋接訊息必須拒絕"
        )
    }

    // MARK: - 3. terminate() 對尚未進入 hasPendingLargeWrite 的大草稿跳過全部存檔分支

    @MainActor
    func testH03_terminatePreservesLargeDraftWhenAsyncOnDraftChangeHasNotRunYet() throws {
        let dir = try makeTempDir(prefix: "health0916-h03")
        defer { try? FileManager.default.removeItem(at: dir) }

        let largeText = String(repeating: "a", count: 1_048_576)
        XCTAssertTrue(DraftPersistence.requiresBackground(text: largeText), "測試前提：須達大草稿門檻")

        // 1) 非回歸核對：已經安全落盤且無待處理變更的大草稿，關閉時不應多寫緊急復原快照
        let cleanID = UUID()
        let cleanPersistence = DraftPersistence(directory: dir, conversationID: cleanID)
        let cleanCoordinator = ChatPane.DraftSaveCoordinator()
        _ = cleanPersistence.write(text: largeText, quotes: [], filePaths: [], images: [])
        XCTAssertTrue(cleanPersistence.waitForWritesForTest())
        XCTAssertFalse(cleanPersistence.hasPendingLargeWrite)
        cleanCoordinator.persistOnTerminate(
            draftText: largeText,
            quotes: [],
            filePaths: [],
            images: [],
            draftPersistence: cleanPersistence,
            flushSmallDraft: { _ = cleanPersistence.write(text: largeText, quotes: [], filePaths: [], images: []) }
        )
        XCTAssertFalse(
            DraftPersistence.hasEmergencySnapshot(directory: dir, conversationID: cleanID),
            "已完整落盤且未再異動的大草稿不應寫出多餘的隔離復原快照"
        )
        XCTAssertEqual(DraftPersistence(directory: dir, conversationID: cleanID).read()?.text, largeText)

        // 2) 真實路徑重現（對應 ChatInputBar.editImage 僅觸發 onDraftChange、未觸發 onPendingInputChange）：
        // 大草稿先前已完成主檔寫入（hasPendingLargeWrite == false），接著附圖被編輯並觸發 onDraftChange，
        // 若在其 DispatchQueue.main.async 閉包執行前即呼叫 terminate()，編輯後的附圖不可遺失。
        let imgV1Data = try makeSamplePNG(red: 220, green: 40, blue: 40)
        let imgV2Data = try makeSamplePNG(red: 40, green: 140, blue: 240)
        XCTAssertNotEqual(imgV1Data, imgV2Data)

        let editedID = UUID()
        let persistence = DraftPersistence(directory: dir, conversationID: editedID)
        let coordinator = ChatPane.DraftSaveCoordinator()
        let imgV1 = DraftPersistence.Image(data: imgV1Data, mediaType: "image/png", no: 1, edited: false)
        let imgV2 = DraftPersistence.Image(data: imgV2Data, mediaType: "image/png", no: 1, edited: true)

        _ = persistence.write(text: largeText, quotes: [], filePaths: [], images: [imgV1])
        XCTAssertTrue(persistence.waitForWritesForTest())
        XCTAssertFalse(persistence.hasPendingLargeWrite, "主檔寫入成功後 hasPendingLargeWrite 應為 false")

        var paneAlive = true
        coordinator.handleDraftChange(
            isSuppressed: { !paneAlive },
            persistSoon: {
                persistence.schedule(text: largeText, quotes: [], filePaths: [], images: [imgV2])
            }
        )
        coordinator.persistOnTerminate(
            draftText: largeText,
            quotes: [],
            filePaths: [],
            images: [imgV2],
            draftPersistence: persistence,
            flushSmallDraft: { _ = persistence.write(text: largeText, quotes: [], filePaths: [], images: [imgV2]) }
        )
        paneAlive = false

        let reopened = DraftPersistence(directory: dir, conversationID: editedID)
        let restored = try XCTUnwrap(reopened.read())
        let restoredImages = reopened.readImages(restored)
        XCTAssertEqual(restored.text, largeText)
        XCTAssertEqual(restoredImages.count, 1)
        XCTAssertEqual(
            restoredImages.first?.edited,
            true,
            "大草稿經 onDraftChange 非同步排程後、閉包尚未執行即 terminate()，編輯後的附圖不可被跳過存檔"
        )
        XCTAssertEqual(
            restoredImages.first?.data,
            imgV2Data,
            "大草稿在 onDraftChange 非同步空窗內 terminate()，重開後應還原最新圖片資料"
        )

        // 3) 同樣空窗下的全新未落盤大草稿：onDraftChange 尚未執行到 schedule() 即 terminate() 時也不可完全遺失
        let freshID = UUID()
        let freshPersistence = DraftPersistence(directory: dir, conversationID: freshID)
        let freshCoordinator = ChatPane.DraftSaveCoordinator()
        var freshPaneAlive = true
        freshCoordinator.handleDraftChange(
            isSuppressed: { !freshPaneAlive },
            persistSoon: {
                freshPersistence.schedule(text: largeText, quotes: [], filePaths: [], images: [])
            }
        )
        freshCoordinator.persistOnTerminate(
            draftText: largeText,
            quotes: [],
            filePaths: [],
            images: [],
            draftPersistence: freshPersistence,
            flushSmallDraft: { _ = freshPersistence.write(text: largeText, quotes: [], filePaths: [], images: []) }
        )
        freshPaneAlive = false

        let reopenedFresh = DraftPersistence(directory: dir, conversationID: freshID)
        XCTAssertEqual(
            reopenedFresh.read()?.text,
            largeText,
            "尚未進入 hasPendingLargeWrite 的新大草稿在 terminate() 時不可兩條存檔分支皆跳過"
        )
    }
}
