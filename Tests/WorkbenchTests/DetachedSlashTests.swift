import AppKit
import WebKit
import XCTest
@testable import Workbench

/// 拉出來的獨立視窗打 /。真的 DetachedWindowController＋ChatPane
/// 視窗在畫面外、不搶焦點；按鍵是直接交給視窗的合成事件，不是真的鍵盤。
@MainActor
final class DetachedSlashTests: XCTestCase {
    private var tmp: URL!
    private var store: Store!
    private var workspace: Workspace!
    private var windows: [NSWindow] = []

    override func setUp() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("codenv-dslash-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        store = Store(directory: tmp)
        workspace = Workspace(store: store, theme: Theme(font: .monospacedSystemFont(ofSize: 14, weight: .regular), boldFont: .monospacedSystemFont(ofSize: 14, weight: .bold),
                                                         lineSpacing: 1, light: Theme.defaultLight, dark: Theme.defaultDark))
    }
    override func tearDown() async throws {
        DetachedWindowController.terminating = true
        for w in windows { w.delegate = nil; w.contentViewController = nil; w.close() }
        DetachedWindowController.terminating = false
        windows = []
        for id in workspace.panes.keys { workspace.close(id) }
        workspace = nil; store = nil
        try? FileManager.default.removeItem(at: tmp)
    }

    private func spin(_ seconds: TimeInterval = 5, until done: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !done(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        return done()
    }
    private func key(_ code: UInt16, _ chars: String, in w: NSWindow, _ mods: NSEvent.ModifierFlags = []) throws {
        w.sendEvent(try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.windowNumber,
                                                   context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code)))
    }
    private func web(_ v: NSView) -> WKWebView? {
        if let x = v as? WKWebView { return x }
        for c in v.subviews { if let x = web(c) { return x } }
        return nil
    }
    private func slash(_ w: NSWindow) throws { try key(44, "/", in: w) }

    /// 一段聊天拉成獨立視窗（restored＝重開 App 還原的那種）
    private func detached(restored: Bool = false) throws -> (DetachedWindowController, ChatPane) {
        let conv = store.createConversation(in: store.addProject(path: tmp.path).id)
        store.show(conv.id)
        let id = try XCTUnwrap(store.currentWindow?.id)
        XCTAssertTrue(store.detachWindow(id))
        let far = NSRect(x: -20000, y: -20000, width: 900, height: 640)
        let c = DetachedWindowController(store: store, workspace: workspace, windowID: id, at: .zero, restoreFrame: restored ? far : nil)
        let w = try XCTUnwrap(c.window)
        windows.append(w)
        w.setFrame(far, display: false)
        w.orderBack(nil)
        let pane = try XCTUnwrap(workspace.pane(for: conv) as? ChatPane)
        XCTAssertTrue(spin { pane.window === w && pane.bounds.height > 100 })
        pane.inputBar.commands = ["alpha", "beta", "gamma"].compactMap { SlashCommand(["name": $0, "description": $0]) }
        return (c, pane)
    }
    /// 選單真的看得到、點得到：同一個視窗、在視窗範圍內、上面沒有別的東西蓋著
    private func assertMenuUsable(_ pane: ChatPane, _ w: NSWindow, _ what: String, line: UInt = #line) throws {
        let menu = pane.inputBar.slash, root = try XCTUnwrap(w.contentView)
        XCTAssertFalse(menu.isHidden, what, line: line)
        XCTAssertTrue(menu.window === w, what, line: line)
        w.layoutIfNeeded()
        let r = menu.convert(menu.bounds, to: root)
        XCTAssertTrue(root.bounds.contains(r), "\(what)：\(r) 不在 \(root.bounds)", line: line)
        let hit = root.hitTest(root.superview?.convert(NSPoint(x: r.midX, y: r.midY), from: root) ?? .zero)
        XCTAssertTrue(hit === menu, "\(what)：被 \(String(describing: hit)) 蓋住", line: line)
    }

    /// 焦點已經在輸入框：打得進去、清單有東西、畫在看得到的地方；↑ ↓、Enter、Esc、滑鼠都能用。
    func testMenuWorksWhenInputIsFocused() throws {
        for restored in [false, true] {
            let (c, pane) = try detached(restored: restored), w = try XCTUnwrap(c.window), tv = pane.inputBar.textView
            XCTAssertTrue(w.makeFirstResponder(tv))
            try slash(w)
            XCTAssertEqual(tv.string, "/")
            try assertMenuUsable(pane, w, "還原 \(restored)")
            try key(125, "\u{F701}", in: w); try key(125, "\u{F701}", in: w); try key(126, "\u{F700}", in: w)
            XCTAssertEqual(pane.inputBar.slash.current?.name, "beta")
            try key(36, "\r", in: w)
            XCTAssertEqual(tv.string, "/beta ")
            XCTAssertTrue(pane.inputBar.slash.isHidden)
            tv.string = ""; tv.didChangeText()
            try slash(w)
            XCTAssertFalse(pane.inputBar.slash.isHidden)
            try key(53, "\u{1b}", in: w)
            XCTAssertTrue(pane.inputBar.slash.isHidden)
            XCTAssertEqual(tv.string, "/")
            tv.string = ""; tv.didChangeText()
            try slash(w)
            let menu = pane.inputBar.slash, p = menu.convert(NSPoint(x: 20, y: 4 + SlashMenu.rowH * 2.5), to: nil)
            menu.mouseDown(with: try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: p, modifierFlags: [], timestamp: 0, windowNumber: w.windowNumber, context: nil,
                                                                  eventNumber: 0, clickCount: 1, pressure: 1)))
            XCTAssertEqual(tv.string, "/gamma ")
        }
    }

    /// 剛拉出來、還沒點過任何地方：直接打 / 就要有反應。
    func testSlashRightAfterDetaching() throws {
        for restored in [false, true] {
            let (c, pane) = try detached(restored: restored), w = try XCTUnwrap(c.window)
            _ = spin(0.3) { false }
            print("DSLASH 剛開好的焦點 還原=\(restored)：\(String(describing: w.firstResponder.map { type(of: $0) }))")
            try slash(w)
            if pane.inputBar.slash.isHidden { try slash(w) }      // 跟主視窗一樣：不在輸入框時，第一下只跳進去
            XCTAssertTrue(w.firstResponder === pane.inputBar.textView)
            XCTAssertEqual(pane.inputBar.textView.string, "/")
            try assertMenuUsable(pane, w, "還原 \(restored)")
        }
    }

    /// 主視窗那種（分頁列、同一個 store），另一段聊天放在裡面
    private func mainWindow() throws -> (NSWindow, ChatPane) {
        let conv = store.createConversation(in: store.addProject(path: tmp.path).id)
        store.scope = nil
        store.show(conv.id)
        let w = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 900, height: 640), styleMask: [.titled], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.contentViewController = WindowHost(store: store, workspace: workspace)
        w.setFrame(NSRect(x: -20000, y: -20000, width: 900, height: 640), display: false)
        w.orderBack(nil)
        windows.append(w)
        let pane = try XCTUnwrap(workspace.pane(for: conv) as? ChatPane)
        XCTAssertTrue(spin { pane.window === w && pane.bounds.height > 100 })
        return (w, pane)
    }

    /// 跳的是按鍵所在那個視窗的輸入框，主視窗的焦點和內容不動。
    func testSlashOnlyAffectsItsOwnWindow() throws {
        let (c, pane) = try detached(), w = try XCTUnwrap(c.window), (main, mainPane) = try mainWindow()
        XCTAssertTrue(main.makeFirstResponder(try XCTUnwrap(web(mainPane))))
        XCTAssertTrue(w.makeFirstResponder(try XCTUnwrap(web(pane))))
        for scope in [nil, c.windowID] as [UUID?] {      // 不管目前「操作中的視窗」指向哪一個
            store.scope = scope
            XCTAssertTrue(w.makeFirstResponder(try XCTUnwrap(web(pane))))
            try slash(w)
            XCTAssertTrue(w.firstResponder === pane.inputBar.textView)
            XCTAssertFalse(main.firstResponder === mainPane.inputBar.textView)
            XCTAssertEqual(mainPane.inputBar.textView.string, "")
        }
    }

    /// 不搶：focus 放好之後問它要不要接，焦點與輸入框都不能動。不真的把 / 送進網頁或終端機（沒人收的按鍵會發出提示音）。
    private func assertLeftAlone(_ c: DetachedWindowController, _ pane: ChatPane, _ what: String, line: UInt = #line) throws {
        let w = try XCTUnwrap(c.window), before = w.firstResponder, text = pane.inputBar.textView.string
        XCTAssertFalse(before === pane.inputBar.textView, "\(what)：焦點沒放好", line: line)
        XCTAssertFalse(c.slashFocus(), "\(what)：/ 被搶走", line: line)
        XCTAssertTrue(w.firstResponder === before, "\(what)：焦點被搶走", line: line)
        XCTAssertEqual(pane.inputBar.textView.string, text, what, line: line)
        XCTAssertTrue(pane.inputBar.slash.isHidden, "\(what)：選單跑出來了", line: line)
    }
    private func focusables(in v: NSView) -> [NSView] { (v.acceptsFirstResponder ? [v] : []) + v.subviews.flatMap(focusables) }

    /// 正在別的地方打字：瀏覽器格、終端機格、別的文字欄位、對話網頁裡的欄位、有 sheet，/ 都不搶。
    func testSlashIsLeftAloneElsewhere() throws {
        let (c, pane) = try detached(), w = try XCTUnwrap(c.window), root = try XCTUnwrap(w.contentView), tv = pane.inputBar.textView
        let browser = BrowserPane(conversation: UUID(), url: "", theme: workspace.theme), terminal = TerminalPane(theme: workspace.theme)
        let field = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 40))
        for v in [browser, terminal, field] as [NSView] { v.frame = NSRect(x: 0, y: 0, width: 300, height: 200); root.addSubview(v) }
        defer { for v in [browser, terminal, field] as [NSView] { v.removeFromSuperview() } }
        for (name, r) in [("瀏覽器格", browser.webView), ("終端機格", terminal.terminal), ("別的文字欄位", field)] as [(String, NSView)] {
            XCTAssertTrue(w.makeFirstResponder(r), name)
            try assertLeftAlone(c, pane, name)
        }
        try slash(w)
        XCTAssertEqual(field.string, "/", "字要打進原本的欄位")
        XCTAssertEqual(tv.string, "")

        // 對話網頁裡的欄位（選擇題的「其他」）。畫面外的視窗 document.hasFocus() 是 false，照既有探針的做法模擬
        XCTAssertTrue(spin(15) { pane.webReadyForTest }, "對話網頁沒載入")
        let webView = try XCTUnwrap(web(pane))
        XCTAssertTrue(w.makeFirstResponder(webView))
        pane.evaluate("""
        (() => { Object.defineProperty(document, 'hasFocus', {configurable: true, value: () => true});
          Object.defineProperty(document, 'visibilityState', {configurable: true, value: 'visible'});
          const e = document.createElement('input'); document.body.appendChild(e); e.focus(); window.__codenvRefreshEditing && window.__codenvRefreshEditing(); return 'ok' })()
        """) { _ in }
        XCTAssertTrue(spin { pane.webEditing }, "網頁沒有回報正在編輯")
        try assertLeftAlone(c, pane, "網頁欄位")
        pane.clearWebEditing()

        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        sheet.isReleasedWhenClosed = false
        w.beginSheet(sheet)
        XCTAssertTrue(spin { w.attachedSheet != nil })
        XCTAssertTrue(w.makeFirstResponder(webView))
        try assertLeftAlone(c, pane, "有 sheet")
        w.endSheet(sheet)
    }

    /// 同一個獨立視窗切成兩格，紫框在 pane，other 是另一格
    private func detachedPair() throws -> (DetachedWindowController, pane: ChatPane, other: ChatPane) {
        let (c, other) = try detached()
        let conv = store.createConversation(in: store.addProject(path: tmp.path).id)
        store.scoped(c.windowID) { store.split(vertical: false, with: conv.id) }
        let pane = try XCTUnwrap(workspace.pane(for: conv) as? ChatPane)
        XCTAssertTrue(spin { pane.window === c.window && other.window === c.window && pane.bounds.height > 100 }, "沒有切成兩格")
        XCTAssertEqual(store.sessions.flatMap(\.windows).first { $0.id == c.windowID }?.focused, conv.id, "紫框要在新的那格")
        pane.inputBar.commands = other.inputBar.commands
        return (c, pane, other)
    }

    /// 兩格都是聊天：焦點在另一格的對話內容不搶；在另一格的輸入框就打進那一格；在紫框這格的對話內容照樣跳。
    func testTwoChatsSlashStaysWhereTheFocusIs() throws {
        let (c, pane, other) = try detachedPair(), w = try XCTUnwrap(c.window)
        XCTAssertTrue(w.makeFirstResponder(try XCTUnwrap(web(other))))
        try assertLeftAlone(c, pane, "另一格的對話內容")

        XCTAssertTrue(w.makeFirstResponder(other.inputBar.textView))
        try slash(w)
        XCTAssertEqual(other.inputBar.textView.string, "/")
        XCTAssertFalse(other.inputBar.slash.isHidden)
        XCTAssertTrue(w.firstResponder === other.inputBar.textView)
        XCTAssertEqual(pane.inputBar.textView.string, "")
        XCTAssertTrue(pane.inputBar.slash.isHidden)

        for (name, r) in [("這格的對話內容", try XCTUnwrap(web(pane))), ("視窗本身", nil)] as [(String, NSView?)] {
            XCTAssertTrue(w.makeFirstResponder(r), name)
            try slash(w)
            XCTAssertTrue(w.firstResponder === pane.inputBar.textView, name)
            XCTAssertEqual(pane.inputBar.textView.string, "", name)
        }
    }

    private final class SilentPlayer: VocabAudioPlaying {
        func playFile(_ url: URL) {}
        func speak(_ text: String, language: String) {}
        func stop() {}
    }

    /// 聊天＋程式碼區、聊天＋單字區：焦點在另一格的編輯器、執行區、單字卡，都不搶；程式碼區在紫框這格也一樣。
    func testTwoPanesSlashIsLeftToCodeLabAndVocab() throws {
        do {
            let (c, pane, other) = try detachedPair(), w = try XCTUnwrap(c.window)
            for (name, p) in [("另一格", other), ("紫框這格", pane)] {
                p.attachCodeLab(directory: tmp.path, key: "dslash-" + UUID().uuidString)
                let lab = try XCTUnwrap(p.codeLab)
                p.layoutSubtreeIfNeeded()
                var kinds: Set<String> = []
                for v in focusables(in: lab) where w.makeFirstResponder(v) {
                    kinds.insert(v is WKWebView ? "編輯器" : v.isDescendant(of: lab.runPanel) ? "執行區" : "其他")
                    try assertLeftAlone(c, pane, "\(name)的程式碼區 \(type(of: v))")
                }
                XCTAssertTrue(kinds.isSuperset(of: ["編輯器", "執行區"]), "\(name)：只測到 \(kinds)")
            }
        }
        let (c, pane, other) = try detachedPair(), w = try XCTUnwrap(c.window)
        other.attachVocab(store: try VocabStore(root: tmp.appendingPathComponent("vocab")), audio: SilentPlayer())
        other.layoutSubtreeIfNeeded()
        let cards = focusables(in: try XCTUnwrap(other.vocabPanel)).filter { w.makeFirstResponder($0) }
        XCTAssertFalse(cards.isEmpty)
        for v in cards {
            XCTAssertTrue(w.makeFirstResponder(v))
            try assertLeftAlone(c, pane, "另一格的單字區 \(type(of: v))")
        }
    }

    /// 輸入框鎖住（在別處進行等）：放行，焦點不動。
    func testSlashIsLeftAloneWhenInputIsLocked() throws {
        let (c, pane) = try detached(), w = try XCTUnwrap(c.window)
        XCTAssertTrue(w.makeFirstResponder(try XCTUnwrap(web(pane))))
        pane.inputBar.setLocked("鎖住")
        try assertLeftAlone(c, pane, "鎖住")
        pane.inputBar.setLocked(nil)
        XCTAssertTrue(c.slashFocus(), "解鎖後照樣跳")
    }

    /// 組字中的輸入框：按鍵由輸入法收走（真的輸入法不在單元測試裡），只記有沒有收到
    private final class ComposingField: NSTextView {
        var got = 0
        override func keyDown(with e: NSEvent) { got += 1 }
    }

    /// 還在組字：/ 交給輸入法，不搶、不出選單、文字與焦點不變。
    func testSlashWhileComposingIsLeftToInputMethod() throws {
        func compose(_ tv: NSTextView) {
            tv.setMarkedText("ㄅ", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
            XCTAssertTrue(tv.hasMarkedText())
        }
        let (c, pane, other) = try detachedPair(), w = try XCTUnwrap(c.window)
        for (name, bar) in [("這格", pane.inputBar), ("另一格", other.inputBar)] {
            let field = ComposingField(frame: NSRect(x: 0, y: 0, width: 200, height: 30))
            bar.addSubview(field)
            defer { field.removeFromSuperview() }
            XCTAssertTrue(w.makeFirstResponder(field), name)
            compose(field)
            try slash(w)
            XCTAssertEqual(field.got, 1, "\(name)：按鍵要送到組字的地方")
            XCTAssertEqual(field.string, "ㄅ", name)
            XCTAssertTrue(field.hasMarkedText(), name)
            XCTAssertTrue(w.firstResponder === field, "\(name)：焦點被搶走")
            XCTAssertTrue(pane.inputBar.slash.isHidden && other.inputBar.slash.isHidden, "\(name)：選單跑出來了")
            XCTAssertEqual(pane.inputBar.textView.string + other.inputBar.textView.string, "", name)
        }
        // 真的輸入框：沒有接走，也不出選單
        let tv = pane.inputBar.textView
        XCTAssertTrue(w.makeFirstResponder(tv))
        compose(tv)
        XCTAssertFalse(c.slashFocus())
        XCTAssertTrue(w.firstResponder === tv)
        XCTAssertEqual(tv.string, "ㄅ")
        XCTAssertTrue(tv.hasMarkedText())
        XCTAssertTrue(pane.inputBar.slash.isHidden)
    }

    /// 點過對話內容（焦點在網頁）：跟主視窗一樣，/ 跳回輸入框，再打一次就是指令選單。
    func testSlashFromConversationJumpsToInput() throws {
        let (c, pane) = try detached(), w = try XCTUnwrap(c.window)
        XCTAssertTrue(w.makeFirstResponder(try XCTUnwrap(web(pane))))
        try slash(w)
        XCTAssertTrue(w.firstResponder === pane.inputBar.textView, "焦點還在 \(String(describing: w.firstResponder))")
        XCTAssertEqual(pane.inputBar.textView.string, "", "第一下只跳進輸入框，跟主視窗一樣")
        try slash(w)
        XCTAssertEqual(pane.inputBar.textView.string, "/")
        try assertMenuUsable(pane, w, "從對話內容跳回來")
    }
}
