import AppKit
import Foundation
import WebKit
import XCTest
@testable import Workbench

final class ChatContentWidthTests: XCTestCase {
    private final class JSCapture {
        var scripts: [String] = []
    }

    private final class NavigationWaiter: NSObject, WKNavigationDelegate {
        var onFinish: (() -> Void)?
        var onFail: ((Error) -> Void)?

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            onFinish?()
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            onFail?(error)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            onFail?(error)
        }
    }

    override func setUp() {
        super.setUp()
        EventLog.testSink = { _, _ in }
    }

    override func tearDown() {
        EventLog.testSink = nil
        super.tearDown()
    }

    private func makeTempDir(prefix: String) throws -> URL {
        let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        let dir = base.appendingPathComponent("\(prefix)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeTestTheme() -> Theme {
        Theme(
            font: NSFont.monospacedSystemFont(ofSize: 14, weight: .regular),
            boldFont: NSFont.monospacedSystemFont(ofSize: 14, weight: .bold),
            lineSpacing: 1,
            light: Theme.defaultLight,
            dark: Theme.defaultDark
        )
    }

    private func themePayloads(from scripts: [String]) throws -> [[String: Any]] {
        let prefix = "wb.setTheme("
        var result: [[String: Any]] = []
        for script in scripts where script.hasPrefix(prefix) && script.hasSuffix(")") {
            let json = String(script.dropFirst(prefix.count).dropLast())
            let parsed = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
            result.append(parsed)
        }
        return result
    }

    @MainActor
    private func waitUntil(
        timeout: TimeInterval = 5.0,
        pollInterval: TimeInterval = 0.02,
        description: String,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: () throws -> Bool
    ) throws {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if try condition() {
                return
            }
            if Date() >= deadline {
                XCTFail("輪詢逾時（\(timeout)s）：\(description)", file: file, line: line)
                return
            }
            RunLoop.main.run(until: Date().addingTimeInterval(pollInterval))
        }
    }

    @MainActor
    private func makeOffscreenChatWebView(
        width: CGFloat,
        height: CGFloat = 800,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> WKWebView {
        _ = NSApplication.shared

        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: width, height: height), configuration: WKWebViewConfiguration())
        let waiter = NavigationWaiter()
        webView.navigationDelegate = waiter

        let loaded = expectation(description: "載入 Resources/chat/index.html")
        var loadError: Error?
        waiter.onFinish = { loaded.fulfill() }
        waiter.onFail = { err in
            loadError = err
            loaded.fulfill()
        }

        let chatDir = ChatPane.chatFolder
        let indexURL = chatDir.appendingPathComponent("index.html")
        XCTAssertTrue(FileManager.default.fileExists(atPath: indexURL.path), "找不到聊天頁：\(indexURL.path)", file: file, line: line)
        webView.loadFileURL(indexURL, allowingReadAccessTo: chatDir)
        wait(for: [loaded], timeout: 10)
        if let loadError {
            XCTFail("離屏 WKWebView 載入 index.html 失敗：\(loadError)", file: file, line: line)
        }
        webView.navigationDelegate = nil

        try waitUntil(timeout: 5.0, description: "等待 WKWebView 初始視窗寬度達 \(Int(width))px", file: file, line: line) {
            let innerWidth = (try self.evalJS(webView, "window.innerWidth", file: file, line: line) as? NSNumber)?.doubleValue ?? 0
            return abs(innerWidth - Double(width)) <= 2
        }
        return webView
    }

    @MainActor
    private func evalJS(
        _ webView: WKWebView,
        _ js: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> Any? {
        let exp = expectation(description: "evalJS")
        var out: Any?
        var evalErr: Error?
        webView.evaluateJavaScript(js) { res, err in
            out = res
            evalErr = err
            exp.fulfill()
        }
        wait(for: [exp], timeout: 5)
        if let evalErr {
            XCTFail("evaluateJavaScript 失敗：\(evalErr)", file: file, line: line)
        }
        return out
    }

    // MARK: - 1. Prefs 預設值、往返持久化與壞值清洗

    func testPrefsDefaultAndRoundTripPersistence() throws {
        let suite = temporaryTestSuiteName("chat-content-width-roundtrip")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { removeTestSuiteFile(suite) }

        // 鍵不存在時預設為 800（向後相容）
        XCTAssertNil(defaults.object(forKey: Prefs.chatContentWidthKey))
        XCTAssertEqual(Prefs.initialChatContentWidth(defaults: defaults), 800)

        // 寫入一般數值並重開同一 suite 讀回
        for width in [640, 800, 1000, 1400, 1600] {
            defaults.set(width, forKey: Prefs.chatContentWidthKey)
            defaults.synchronize()
            let reopened = try XCTUnwrap(UserDefaults(suiteName: suite))
            XCTAssertEqual(Prefs.initialChatContentWidth(defaults: reopened), width, "寬度 \(width) 應正確往返")
        }

        // 「滿版」（0）的寫入與重開讀回往返
        defaults.set(Prefs.chatContentWidthFullWidth, forKey: Prefs.chatContentWidthKey)
        defaults.synchronize()
        let reopenedFull = try XCTUnwrap(UserDefaults(suiteName: suite))
        XCTAssertEqual(Prefs.initialChatContentWidth(defaults: reopenedFull), 0, "滿版值 0 應正確往返")
    }

    func testPrefsSanitizesInvalidValuesWithoutConfusingSmallNumbersForFullWidth() throws {
        let suite = temporaryTestSuiteName("chat-content-width-sanitize")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { removeTestSuiteFile(suite) }

        // 非數字字串與不合法型別 → 退回 800
        for badString in ["", "   ", "abc", "NaN", "Infinity", "800px", "800.5", "-0", "-100", "-1"] {
            defaults.set(badString, forKey: Prefs.chatContentWidthKey)
            XCTAssertEqual(
                Prefs.initialChatContentWidth(defaults: defaults),
                800,
                "壞字串 \(badString.debugDescription) 應退回 800"
            )
        }

        // 布林值 → 退回 800（不可把 false 誤判成滿版 0）
        defaults.set(false, forKey: Prefs.chatContentWidthKey)
        XCTAssertEqual(Prefs.initialChatContentWidth(defaults: defaults), 800, "false 不可誤判成滿版 0")
        defaults.set(true, forKey: Prefs.chatContentWidthKey)
        XCTAssertEqual(Prefs.initialChatContentWidth(defaults: defaults), 800, "true 應退回 800")
        XCTAssertEqual(Prefs.normalizedChatContentWidth(from: NSNumber(value: false)), 800)
        XCTAssertEqual(Prefs.normalizedChatContentWidth(from: NSNumber(value: true)), 800)

        // 負數 → 退回 800
        for negative in [-1, -640, -9999, Int.min] {
            defaults.set(negative, forKey: Prefs.chatContentWidthKey)
            XCTAssertEqual(Prefs.initialChatContentWidth(defaults: defaults), 800, "負數 \(negative) 應退回 800")
        }
        XCTAssertEqual(Prefs.normalizedChatContentWidth(from: -0.0), 800, "-0.0 不應誤判成滿版 0")
        XCTAssertEqual(Prefs.normalizedChatContentWidth(from: -0.5), 800)

        // 0 以外小於 640 的正值 → 夾到 640，絕不可誤判成滿版 0
        for smallInt in [1, 10, 100, 639] {
            defaults.set(smallInt, forKey: Prefs.chatContentWidthKey)
            let normalized = Prefs.initialChatContentWidth(defaults: defaults)
            XCTAssertEqual(normalized, 640, "正小值 \(smallInt) 應夾到 640")
            XCTAssertNotEqual(normalized, Prefs.chatContentWidthFullWidth)
        }
        for smallFloat in [0.0001, 0.1, 0.4, 0.9, 100.5, 639.9] {
            let normalized = Prefs.normalizedChatContentWidth(from: smallFloat)
            XCTAssertEqual(normalized, 640, "正小浮點數 \(smallFloat) 不可被截斷成滿版 0，應夾到 640")
            XCTAssertNotEqual(normalized, Prefs.chatContentWidthFullWidth)
        }

        // 極大值 → 夾到 1600
        for huge in [1601, 2000, 99_999, Int.max] {
            defaults.set(huge, forKey: Prefs.chatContentWidthKey)
            XCTAssertEqual(Prefs.initialChatContentWidth(defaults: defaults), 1600, "超大值 \(huge) 應夾到 1600")
        }
        XCTAssertEqual(Prefs.normalizedChatContentWidth(from: 1e300), 1600, "超大浮點數應安全夾到 1600")

        // NaN 與 Infinity → 退回 800
        XCTAssertEqual(Prefs.normalizedChatContentWidth(from: Double.nan), 800)
        XCTAssertEqual(Prefs.normalizedChatContentWidth(from: Double.infinity), 800)
        XCTAssertEqual(Prefs.normalizedChatContentWidth(from: -Double.infinity), 800)
        defaults.set(Double.nan, forKey: Prefs.chatContentWidthKey)
        XCTAssertEqual(Prefs.initialChatContentWidth(defaults: defaults), 800)

        // 命令列字串型別的合法數字與滿版 0
        defaults.set("1000", forKey: Prefs.chatContentWidthKey)
        XCTAssertEqual(Prefs.initialChatContentWidth(defaults: defaults), 1000)
        defaults.set("0", forKey: Prefs.chatContentWidthKey)
        XCTAssertEqual(Prefs.initialChatContentWidth(defaults: defaults), 0)
        defaults.set("300", forKey: Prefs.chatContentWidthKey)
        XCTAssertEqual(Prefs.initialChatContentWidth(defaults: defaults), 640)
        defaults.set("5000", forKey: Prefs.chatContentWidthKey)
        XCTAssertEqual(Prefs.initialChatContentWidth(defaults: defaults), 1600)
    }

    // MARK: - 2. ChatPane 主題字典純函式與即時推送

    func testBaseThemePayloadIncludesSanitizedContentWidth() throws {
        let font = NSFont.monospacedSystemFont(ofSize: 14, weight: .regular)

        let cases: [(input: Int, expected: Int)] = [
            (800, 800),
            (1000, 1000),
            (0, 0),
            (-50, 800),
            (120, 640),
            (9999, 1600),
        ]

        for item in cases {
            let payload = ChatPane.baseThemePayload(
                palette: Theme.defaultDark,
                monoFont: font,
                dark: true,
                showThinking: false,
                contentWidth: item.input
            )
            let data = try JSONSerialization.data(withJSONObject: payload)
            let decoded = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(
                decoded["contentWidth"] as? Int,
                item.expected,
                "baseThemePayload 應把 \(item.input) 序列化為 contentWidth=\(item.expected)"
            )
        }
    }

    @MainActor
    func testChatPanePushesContentWidthImmediatelyOnPrefsChange() throws {
        let dir = try makeTempDir(prefix: "chat-width-pane")
        defer { try? FileManager.default.removeItem(at: dir) }

        let savedValue = Prefs.shared.chatContentWidth
        let savedRaw = appDefaults.object(forKey: Prefs.chatContentWidthKey)
        defer {
            Prefs.shared.chatContentWidth = savedValue
            if let savedRaw {
                appDefaults.set(savedRaw, forKey: Prefs.chatContentWidthKey)
            } else {
                appDefaults.removeObject(forKey: Prefs.chatContentWidthKey)
            }
        }

        _ = NSApplication.shared
        Prefs.shared.chatContentWidth = 800

        let session = ChatSession(claudeSession: UUID(), directory: dir.path)
        let pane = ChatPane(session: session, theme: makeTestTheme())
        let capture = JSCapture()
        pane.loadWebPageForTest = { _, _, _ in }
        pane.reloadWebViewForTest = { _ in }
        pane.jsEvaluatorForTest = { code in capture.scripts.append(code) }
        pane.bangLoadHandler = { _ in [] }
        pane.bangSaveHandler = { _, _ in }
        pane.persistOwnActivityHandler = { _, _ in }

        pane.ensureWeb()
        pane.handleWebReady(docId: "doc-chat-width-1")
        XCTAssertTrue(pane.webReadyForTest)

        let initialThemes = try themePayloads(from: capture.scripts)
        XCTAssertEqual(initialThemes.last?["contentWidth"] as? Int, 800)

        // 調成 1000：已開著的聊天頁應透過既有的 prefsSink 立即收到更新
        capture.scripts.removeAll()
        Prefs.shared.chatContentWidth = 1000
        XCTAssertEqual(appDefaults.object(forKey: Prefs.chatContentWidthKey) as? Int, 1000)

        try waitUntil(timeout: 2.0, description: "等待 prefsSink 推送 contentWidth=1000") {
            try self.themePayloads(from: capture.scripts).last?["contentWidth"] as? Int == 1000
        }

        let wideThemes = try themePayloads(from: capture.scripts)
        XCTAssertEqual(wideThemes.last?["contentWidth"] as? Int, 1000)

        // 切到滿版（0）：已開著的聊天頁應立即收到 contentWidth=0
        capture.scripts.removeAll()
        Prefs.shared.chatContentWidth = 0
        XCTAssertEqual(appDefaults.object(forKey: Prefs.chatContentWidthKey) as? Int, 0)

        try waitUntil(timeout: 2.0, description: "等待 prefsSink 推送 contentWidth=0") {
            try self.themePayloads(from: capture.scripts).last?["contentWidth"] as? Int == 0
        }

        let fullThemes = try themePayloads(from: capture.scripts)
        XCTAssertEqual(fullThemes.last?["contentWidth"] as? Int, 0)
    }

    // MARK: - 3. 離屏 WKWebView 真網頁量測

    @MainActor
    func testOffscreenWebViewMeasuresContentWidthBubbleAndNarrowViewport() throws {
        let webView = try makeOffscreenChatWebView(width: 1400, height: 800)

        func eval(_ js: String, file: StaticString = #filePath, line: UInt = #line) throws -> Any? {
            try evalJS(webView, js, file: file, line: line)
        }

        // 先放一則長使用者泡泡，以及仿 chat.js:434、445 正式結構（.md > .tbl > table + th.nw/td.nw）的寬表格供量測
        _ = try eval("""
        (function() {
          const root = document.getElementById('wb-root');
          const log = root.querySelector('.log') || root;
          const turn = document.createElement('div');
          turn.className = 'turn user';
          const bubble = document.createElement('div');
          bubble.className = 'bubble';
          bubble.id = 'test-bubble';
          bubble.textContent = '這是一段很長的使用者訊息用來驗證泡泡寬度上限不會因為聊天內容變寬或切滿版而被放寬。'.repeat(6);
          turn.appendChild(bubble);
          log.appendChild(turn);

          const assistantTurn = document.createElement('div');
          assistantTurn.className = 'turn assistant';
          const md = document.createElement('div');
          md.className = 'md';
          const cols = 12;
          let headCells = '';
          let bodyCells = '';
          for (let i = 1; i <= cols; i++) {
            const idx = String(i).padStart(2, '0');
            headCells += `<th class="nw">欄位標題_${idx}_寬表測試</th>`;
            bodyCells += `<td class="nw">2025/12/${idx}（星期三上）</td>`;
          }
          md.innerHTML = `<div class="tbl" id="test-tbl"><table><thead><tr>${headCells}</tr></thead><tbody><tr>${bodyCells}</tr></tbody></table></div>`;
          assistantTurn.appendChild(md);
          log.appendChild(assistantTurn);
          return typeof window.wb === 'object' && typeof window.wb.setTheme === 'function';
        })()
        """)

        func measure(themeJS: String) throws -> [String: Any] {
            let raw = try eval("""
            (function() {
              wb.setTheme(\(themeJS));
              const root = document.getElementById('wb-root');
              const bubble = document.getElementById('test-bubble');
              const tbl = document.getElementById('test-tbl');
              const rootRect = root.getBoundingClientRect();
              const bubbleRect = bubble.getBoundingClientRect();
              const rootCS = getComputedStyle(root);
              const bubbleCS = getComputedStyle(bubble);
              const tblCS = getComputedStyle(tbl);
              return {
                innerWidth: window.innerWidth,
                rootWidth: rootRect.width,
                rootPaddingLeft: rootCS.paddingLeft,
                rootPaddingTop: rootCS.paddingTop,
                maxWVar: document.documentElement.style.getPropertyValue('--wb-max-w').trim(),
                bubbleMaxWidth: bubbleCS.maxWidth,
                bubbleWidth: bubbleRect.width,
                tblOverflowX: tblCS.overflowX,
                tblScrollWidth: tbl.scrollWidth,
                tblClientWidth: tbl.clientWidth,
                tblBgImage: tblCS.backgroundImage,
                tblBgAttachment: tblCS.backgroundAttachment,
                narrowMatch: window.matchMedia('(max-width: 560px)').matches
              };
            })()
            """)
            return try XCTUnwrap(raw as? [String: Any])
        }

        // 預設（不給 contentWidth → removeProperty 回 CSS 預設 800px）
        let defaultMetrics = try measure(themeJS: "{ dark: true }")
        XCTAssertEqual(defaultMetrics["innerWidth"] as? Double ?? 0, 1400, accuracy: 2)
        XCTAssertEqual(defaultMetrics["rootWidth"] as? Double ?? 0, 800, accuracy: 1, "預設寬度應為 800px")
        XCTAssertEqual(defaultMetrics["maxWVar"] as? String, "")
        XCTAssertLessThanOrEqual(defaultMetrics["bubbleWidth"] as? Double ?? 9999, 640.5)

        // 寬表格橫向捲動與漸層陰影驗證（.md > .tbl + td.nw 造成實際橫向溢位）
        let tblOverflowX = try XCTUnwrap(defaultMetrics["tblOverflowX"] as? String)
        XCTAssertTrue(
            tblOverflowX == "auto" || tblOverflowX == "scroll",
            ".tbl 的 overflow-x 應為 auto 或 scroll，實際為：\(tblOverflowX)"
        )
        let tblScrollWidth = (defaultMetrics["tblScrollWidth"] as? NSNumber)?.doubleValue ?? 0
        let tblClientWidth = (defaultMetrics["tblClientWidth"] as? NSNumber)?.doubleValue ?? 0
        XCTAssertGreaterThan(tblClientWidth, 0, ".tbl clientWidth 應大於 0")
        XCTAssertGreaterThan(
            tblScrollWidth,
            tblClientWidth,
            "寬表格應實際產生橫向溢位（scrollWidth=\(tblScrollWidth) > clientWidth=\(tblClientWidth)）"
        )
        let tblBgImage = try XCTUnwrap(defaultMetrics["tblBgImage"] as? String)
        XCTAssertTrue(
            tblBgImage.contains("linear-gradient") && tblBgImage.contains("radial-gradient"),
            ".tbl 的 background-image 應包含遮罩與陰影漸層：\(tblBgImage)"
        )
        let bgAttach = try XCTUnwrap(defaultMetrics["tblBgAttachment"] as? String)
        XCTAssertTrue(bgAttach.contains("local") && bgAttach.contains("scroll"), "表格捲動陰影應啟用 local/scroll：\(bgAttach)")

        // 指定 800px
        let width800 = try measure(themeJS: "{ dark: true, contentWidth: 800 }")
        XCTAssertEqual(width800["rootWidth"] as? Double ?? 0, 800, accuracy: 1)
        XCTAssertEqual(width800["maxWVar"] as? String, "800px")

        // 指定 1000px
        let width1000 = try measure(themeJS: "{ dark: false, contentWidth: 1000 }")
        XCTAssertEqual(width1000["rootWidth"] as? Double ?? 0, 1000, accuracy: 1, "設為 1000 時 #wb-root 寬度應為 1000px")
        XCTAssertEqual(width1000["maxWVar"] as? String, "1000px")
        XCTAssertLessThanOrEqual(width1000["bubbleWidth"] as? Double ?? 9999, 640.5, "寬版時使用者泡泡仍應受限於 640px")

        // 滿版（contentWidth: 0 → --wb-max-w: none，寬度接近視窗寬 1400）
        let fullMetrics = try measure(themeJS: "{ dark: true, contentWidth: 0 }")
        XCTAssertEqual(fullMetrics["maxWVar"] as? String, "none")
        XCTAssertEqual(fullMetrics["rootWidth"] as? Double ?? 0, 1400, accuracy: 24, "滿版時 #wb-root 寬度應接近視窗寬 1400px")
        XCTAssertLessThanOrEqual(fullMetrics["bubbleWidth"] as? Double ?? 9999, 640.5, "滿版時使用者泡泡仍應受限於 640px（min(82%, 640px)）")
        XCTAssertEqual(fullMetrics["bubbleMaxWidth"] as? String, defaultMetrics["bubbleMaxWidth"] as? String, "泡泡的 max-width 計算值不應因聊天寬度改變而改變")

        // 不給 contentWidth 再呼叫一次 → 回到預設 800px
        let resetMetrics = try measure(themeJS: "{ dark: true }")
        XCTAssertEqual(resetMetrics["maxWVar"] as? String, "")
        XCTAssertEqual(resetMetrics["rootWidth"] as? Double ?? 0, 800, accuracy: 1)

        // 窄視窗 500px（< 560px）：輪詢等待 WebKit viewport 與 #wb-root 寬度反映 resize，不用固定延遲
        webView.setFrameSize(NSSize(width: 500, height: 800))
        webView.layoutSubtreeIfNeeded()
        try waitUntil(timeout: 5.0, description: "等待 WKWebView 窄視窗 resize 至 500px") {
            let state = try eval("""
            (function() {
              const root = document.getElementById('wb-root');
              return {
                innerWidth: window.innerWidth,
                rootWidth: root.getBoundingClientRect().width,
                narrowMatch: window.matchMedia('(max-width: 560px)').matches
              };
            })()
            """) as? [String: Any]
            let innerWidth = (state?["innerWidth"] as? NSNumber)?.doubleValue ?? 0
            let rootWidth = (state?["rootWidth"] as? NSNumber)?.doubleValue ?? 0
            let narrowMatch = state?["narrowMatch"] as? Bool ?? false
            return abs(innerWidth - 500) <= 2 && abs(rootWidth - 500) <= 24 && narrowMatch
        }

        let narrowMetrics = try measure(themeJS: "{ dark: true, contentWidth: 1200 }")
        XCTAssertEqual(narrowMetrics["narrowMatch"] as? Bool, true, "500px 視窗應命中 @media (max-width: 560px)")
        XCTAssertEqual(narrowMetrics["rootPaddingLeft"] as? String, "14px", "窄視窗 #wb-root 左內距應維持 14px")
        XCTAssertEqual(narrowMetrics["rootPaddingTop"] as? String, "14px", "窄視窗 #wb-root 上內距應維持 14px")
        XCTAssertEqual(narrowMetrics["rootWidth"] as? Double ?? 0, 500, accuracy: 24, "窄視窗下 #wb-root 不應撐爆視窗")
        XCTAssertEqual(narrowMetrics["bubbleMaxWidth"] as? String, "90%", "窄視窗下 .bubble max-width 應維持 90%")
    }

    @MainActor
    func testOffscreenWebViewJSContentWidthClampingAndInvalidValues() throws {
        // 視窗寬設為 2000px（> 1600px），才能實際量到上限 1600px 與變異後的 2000px
        let webView = try makeOffscreenChatWebView(width: 2000, height: 800)

        func applyAndMeasure(_ contentWidthExpr: String, file: StaticString = #filePath, line: UInt = #line) throws -> (maxWVar: String, rootWidth: Double) {
            let raw = try evalJS(webView, """
            (function() {
              wb.setTheme({ dark: true, contentWidth: \(contentWidthExpr) });
              const root = document.getElementById('wb-root');
              return {
                maxWVar: document.documentElement.style.getPropertyValue('--wb-max-w').trim(),
                rootWidth: root.getBoundingClientRect().width
              };
            })()
            """, file: file, line: line)
            let dict = try XCTUnwrap(raw as? [String: Any], file: file, line: line)
            let maxWVar = try XCTUnwrap(dict["maxWVar"] as? String, file: file, line: line)
            let rootWidth = try XCTUnwrap((dict["rootWidth"] as? NSNumber)?.doubleValue, file: file, line: line)
            return (maxWVar, rootWidth)
        }

        // 下限夾制：500 → 640px（對應 chat.js:2684 Math.max(640, ...)）
        let belowMin = try applyAndMeasure("500")
        XCTAssertEqual(belowMin.maxWVar, "640px", "contentWidth: 500 應被 JS 下限夾到 640px")
        XCTAssertEqual(belowMin.rootWidth, 640, accuracy: 1, "contentWidth: 500 時 #wb-root 寬度應為 640px")

        // 上限夾制：2000 → 1600px（對應 chat.js:2684 Math.min(1600, ...)）
        let aboveMax = try applyAndMeasure("2000")
        XCTAssertEqual(aboveMax.maxWVar, "1600px", "contentWidth: 2000 應被 JS 上限夾到 1600px")
        XCTAssertEqual(aboveMax.rootWidth, 1600, accuracy: 1, "contentWidth: 2000 時 #wb-root 寬度應為 1600px")

        // 非法值與非 number 型別（含負數、非數字字串、NaN、數字字串 "1000"）：
        // 依 chat.js:2681-2689，不符合 `=== 0` 且不符合 `typeof === 'number' && Number.isFinite(...) && > 0`
        // 一律執行 st.removeProperty('--wb-max-w')，退回 CSS 預設 800px
        let invalidCases: [(label: String, expr: String)] = [
            ("負數 -5", "-5"),
            ("非數字字串 \"abc\"", "\"abc\""),
            ("NaN", "NaN"),
            ("數字字串 \"1000\"", "\"1000\""),
        ]
        for item in invalidCases {
            // 先設成非預設的 1000px，確認非法值真的會清掉 --wb-max-w 而非殘留前值
            let baseline = try applyAndMeasure("1000")
            XCTAssertEqual(baseline.maxWVar, "1000px")
            XCTAssertEqual(baseline.rootWidth, 1000, accuracy: 1)

            let result = try applyAndMeasure(item.expr)
            XCTAssertEqual(result.maxWVar, "", "\(item.label) 應移除 --wb-max-w（退回 CSS 預設）")
            XCTAssertEqual(result.rootWidth, 800, accuracy: 1, "\(item.label) 應使 #wb-root 退回預設寬度 800px")
        }
    }

    // MARK: - 4. i18n en.json 涵蓋新增字串

    func testI18nEnJsonContainsChatContentWidthKeys() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let url = root.appendingPathComponent("Resources/i18n/en.json")
        let data = try Data(contentsOf: url)
        let table = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: String])

        let requiredKeys = [
            "聊天內容寬度",
            "滿版",
            "寬表格可以調寬；勾選「滿版」會讓內容貼滿聊天格（預設 800 px，已開著的聊天室會立即更新）。",
        ]
        for key in requiredKeys {
            let value = table[key]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            XCTAssertFalse(value.isEmpty, "Resources/i18n/en.json 缺少翻譯：\(key)")
        }
    }
}
