import AppKit
import XCTest
@testable import Workbench

/// 沒選過權限模式的 Copilot 聊天室一律「每次都問」，一般預設是更嚴的「只規劃」就只規劃：實際啟動、畫面、換引擎、總指揮的權限比較要一致，存檔不改寫。
/// agy 不會詢問：行為不變，畫面照實寫會直接執行。全部用假 CLI 與暫存資料夾。
final class AskByDefaultTests: XCTestCase {
    private let agy = "agy:gemini-4-neon-high", copilot = "copilot:auto"

    override func setUp() {
        super.setUp()
        let general = Prefs.shared.permissionMode
        addTeardownBlock { Prefs.shared.permissionMode = general }
        Prefs.shared.permissionMode = "auto"      // 沒改過設定頁時就是這個
    }

    private func temporaryDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("codenv-ask-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }
    private func spin(_ timeout: TimeInterval = 8, until done: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while !done(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        return done()
    }
    private func theme() -> Theme {
        Theme(font: .monospacedSystemFont(ofSize: 14, weight: .regular), boldFont: .monospacedSystemFont(ofSize: 14, weight: .bold),
              lineSpacing: 1, light: Theme.defaultLight, dark: Theme.defaultDark)
    }

    /// 只有「Copilot 而且沒選過」變成每次都問；選過的、其他引擎（含 agy）都跟以前一樣。
    func testOnlyUnsetCopilotChanges() {
        for general in [nil, "plan", "default", "acceptEdits", "auto", "bogus"] as [String?] {
            XCTAssertEqual(PermissionMode.effectiveMode(category: "copilot", stored: nil, generalDefault: general),
                           general == "plan" ? "plan" : "default", "只收緊、不放寬：\(general ?? "沒設")")
            for category in ["claude", "codex", "agy", "local", "apple"] {
                XCTAssertEqual(PermissionMode.effectiveMode(category: category, stored: nil, generalDefault: general),
                               PermissionMode.effectiveGeneralDefault(general), category)
            }
            for category in ["claude", "codex", "copilot", "agy", "local", "apple"] {
                for stored in PermissionMode.knownModes {
                    XCTAssertEqual(PermissionMode.effectiveMode(category: category, stored: stored, generalDefault: general), stored)
                }
                XCTAssertEqual(PermissionMode.effectiveMode(category: category, stored: "bogus", generalDefault: general), "default")
            }
        }
    }

    /// agy 真正收到的啟動參數跟以前一樣，畫面用的模式也對得上。
    func testAgyLaunchArgumentsAreUnchanged() throws {
        for (stored, skips, shown) in [(nil, true, "auto"), ("default", false, "default"), ("auto", true, "auto")] as [(String?, Bool, String)] {
            let dir = try temporaryDirectory(), script = dir.appendingPathComponent("fake.sh")
            try "echo \"args $*\" > trace\ncat > /dev/null\n".write(to: script, atomically: true, encoding: .utf8)
            let s = ChatSession(claudeSession: UUID(), directory: dir.path)
            defer { s.terminate() }
            s.agyModel = "fake"
            s.fakeAgyForTest = (script, dir.appendingPathComponent("fake.jsonl"), nil)
            s.applyStoredPermissionMode(stored)
            XCTAssertTrue(s.start())
            var args = ""
            XCTAssertTrue(spin { args = (try? String(contentsOf: dir.appendingPathComponent("trace"), encoding: .utf8)) ?? ""; return args.hasSuffix("\n") })
            XCTAssertEqual(args.contains("--dangerously-skip-permissions"), skips, "\(stored ?? "沒選過")：\(args)")
            XCTAssertEqual(s.confirmedMode, shown, "畫面用的模式要跟實際一樣")
            XCTAssertEqual(s.permissionMode, stored, "不改寫存檔")
        }
    }

    /// 假 Copilot：收到訊息就要求跑一個指令，把 codenv 的回答記進 trace。
    private static let copilotScript = #"""
    import json, os, sys
    here = os.path.dirname(os.path.abspath(__file__))
    trace = open(os.path.join(here, "trace"), "a", buffering=1)
    prompt = None
    def out(o): print(json.dumps(o), flush=True)
    for line in sys.stdin:
        m = json.loads(line)
        if m.get("id") == 900 and "method" not in m:
            trace.write("answer %s\n" % json.dumps(m.get("result")))
            out({"jsonrpc": "2.0", "id": prompt, "result": {"stopReason": "end_turn"}})
            continue
        if "id" not in m or "method" not in m: continue
        if m["method"] == "session/load": trace.write("load\n")
        if m["method"] == "session/set_mode": trace.write("mode %s\n" % m["params"]["modeId"])
        if m["method"] == "session/prompt":
            prompt = m["id"]
            trace.write("asking\n")
            out({"jsonrpc": "2.0", "id": 900, "method": "session/request_permission", "params": {"sessionId": "S",
                 "toolCall": {"toolCallId": "T", "kind": "execute", "title": "touch x", "rawInput": {"command": "touch x"}},
                 "options": [{"optionId": "yes", "kind": "allow_once"}, {"optionId": "no", "kind": "reject_once"}]}})
            continue
        out({"jsonrpc": "2.0", "id": m["id"], "result": {"sessionId": "S"} if m["method"].startswith("session/") else {}})
    """#

    /// Copilot 真正的行為：沒選過要跳核准卡、不能自己回答；選過自動的照舊直接放行；執行中切換馬上生效。
    func testCopilotAsksWhenUnset() throws {
        // resumed：接回既有對話（session/load），重開 App 後的 Copilot 聊天室走這條
        for (stored, asks, resumed) in [(nil, true, false), (nil, true, true), ("default", true, false), ("auto", false, false)] as [(String?, Bool, Bool)] {
            let dir = try temporaryDirectory(), script = dir.appendingPathComponent("fake.py")
            try Self.copilotScript.write(to: script, atomically: true, encoding: .utf8)
            let s = ChatSession(claudeSession: UUID(), directory: dir.path)
            defer { s.terminate(); CopilotBridge.setSessionID("", for: s.claudeSession) }
            s.fakeCLIForTest = script
            s.copilotModel = "auto"
            if resumed { CopilotBridge.setSessionID("S", for: s.claudeSession) }
            s.applyStoredPermissionMode(stored)
            var cards: [String] = []
            s.onLine = { _, o in if o["type"] as? String == "control_request", let id = o["request_id"] as? String { cards.append(id) } }
            func trace() -> String { (try? String(contentsOf: dir.appendingPathComponent("trace"), encoding: .utf8)) ?? "" }
            func send(_ id: String) { XCTAssertTrue(s.send(text: id, images: [], uuid: id, deliveryTimeout: nil, preassembledWireText: id)) }
            let name = (stored ?? "沒選過") + (resumed ? "（接回）" : "")
            send("一")
            XCTAssertTrue(spin { trace().contains("asking") }, name)
            XCTAssertEqual(trace().contains("load"), resumed, name)
            if asks {
                XCTAssertTrue(spin { cards.count == 1 }, name)
                _ = spin(0.3) { false }
                XCTAssertFalse(trace().contains("answer"), "\(name)：不能自己放行")
                XCTAssertEqual(s.status, .waiting, "\(name)：等使用者，不是卡在工作中")
                s.answerPermission(requestID: try XCTUnwrap(cards.first), behavior: "deny", updatedInput: nil, updatedPermissions: nil, message: nil)
                XCTAssertTrue(spin { trace().contains("\"no\"") }, name)
                XCTAssertTrue(spin { s.status == .idle })
                // 使用者自己選了全都不問：下一次就直接放行
                XCTAssertTrue(s.setPermissionMode("auto"))
                send("二")
                XCTAssertTrue(spin { trace().contains("\"yes\"") }, name)
                XCTAssertEqual(cards.count, 1)
            } else {
                XCTAssertTrue(spin { trace().contains("\"yes\"") }, name)
                XCTAssertEqual(cards, [])
            }
            XCTAssertEqual(s.confirmedMode, "auto")
        }
    }

    /// 一般預設是「只規劃」：沒選過的 Copilot 真的收到規劃模式，換過來也不會變寬、不跳「已改回預設」；自己選過的不受影響。
    @MainActor
    func testUnsetCopilotKeepsPlanDefault() throws {
        Prefs.shared.permissionMode = "plan"
        for (stored, mode, sent) in [(nil, "plan", [CopilotBridge.planMode]), ("default", "default", [])] as [(String?, String, [String])] {
            let dir = try temporaryDirectory(), script = dir.appendingPathComponent("fake.py")
            try Self.copilotScript.write(to: script, atomically: true, encoding: .utf8)
            let s = ChatSession(claudeSession: UUID(), directory: dir.path)
            defer { s.terminate(); CopilotBridge.setSessionID("", for: s.claudeSession) }
            s.fakeCLIForTest = script
            s.copilotModel = "auto"
            s.applyStoredPermissionMode(stored)
            XCTAssertTrue(s.send(text: "一", images: [], uuid: "一", deliveryTimeout: nil, preassembledWireText: "一"))
            func trace() -> [Substring] { ((try? String(contentsOf: dir.appendingPathComponent("trace"), encoding: .utf8)) ?? "").split(separator: "\n") }
            XCTAssertTrue(spin { trace().contains("asking") }, "訊息要送到")
            // 模式在第一則訊息之前送；只有「只規劃」會送，其他用 Copilot 原本的
            XCTAssertEqual(trace().filter { $0.hasPrefix("mode ") }.map { String($0.dropFirst(5)) }, sent, stored ?? "沒選過")
            XCTAssertEqual(s.confirmedMode, mode)
        }
        _ = NSApplication.shared
        let dir = try temporaryDirectory(), store = Store(directory: dir)
        let id = store.createConversation(in: store.addProject(path: dir.path).id).id
        let i = try XCTUnwrap(store.conversations.firstIndex { $0.id == id })
        store.conversations[i].model = "opus"
        let workspace = Workspace(store: store, theme: theme())
        let pane = try XCTUnwrap(workspace.pane(for: store.conversations[i]) as? ChatPane)
        var scripts: [String] = []
        pane.jsEvaluatorForTest = { scripts.append($0) }
        pane.selectModelFromMenu(copilot)
        XCTAssertEqual(pane.session.confirmedMode, "plan")
        XCTAssertEqual(pane.inputBar.permissionMode, "plan")
        XCTAssertNil(store.conversation(id)?.permissionMode)
        XCTAssertFalse(scripts.contains { $0.contains("先改回預設權限") })
        XCTAssertEqual(store.permissionCreator(for: try XCTUnwrap(store.conversation(id)), generalDefault: "plan").ceilingLevel, 0)
        workspace.close(id)
    }

    /// codenv-todo new／send：派到會停下來等核准的 Copilot 時提醒一句；其他引擎、全都不問、舊版 App（沒回模式）、已有回答時不提。
    func testCodenvTodoRemindsAboutApproval() throws {
        let dir = try temporaryDirectory(), run = dir.appendingPathComponent("run.py")
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("scripts/codenv-todo")
        try #"""
        import contextlib, importlib.machinery, importlib.util, io, json, sys
        sys.dont_write_bytecode = True
        loader = importlib.machinery.SourceFileLoader("todo", sys.argv[1])
        todo = importlib.util.module_from_spec(importlib.util.spec_from_loader("todo", loader))
        loader.exec_module(todo)
        base = {"ok": True, "id": "abc", "name": "x", "model": "m"}
        def said(cmd, args, **reply):
            todo.app_call = lambda *a, **k: dict(base, **reply)
            out = io.StringIO()
            with contextlib.redirect_stdout(out): cmd(args)
            return "等使用者按了才繼續" in out.getvalue()
        send = lambda **r: said(todo.cmd_send, ["x", "hi", "--no-watch"], **r)
        new = lambda e, m: said(todo.cmd_new, ["x", "--engine", e], engine=e, permissionMode=m)
        print(json.dumps([send(engine="copilot", permissionMode="default"), send(engine="copilot", permissionMode="acceptEdits"), new("copilot", "default"),
                          send(engine="copilot", permissionMode="auto"), send(engine="copilot", permissionMode="plan"), send(engine="copilot"),
                          send(engine="copilot", permissionMode="default", reply="好"), send(engine="codex", permissionMode="default"),
                          send(engine="agy", permissionMode="default"), new("copilot", "auto"), new("codex", "default")]))
        """#.write(to: run, atomically: true, encoding: .utf8)
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        p.arguments = [run.path, script.path]
        p.currentDirectoryURL = dir
        p.environment = ["PATH": "/usr/bin:/bin", "HOME": dir.path, "CODENV_COLLAB_FILE": dir.appendingPathComponent("collab.json").path]
        p.standardOutput = out
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        XCTAssertEqual(try JSONDecoder().decode([Bool].self, from: data), [true, true, true] + Array(repeating: false, count: 8))
    }

    /// 打開既有的聊天室：輸入框、資訊卡、實際模式一致，存檔維持沒選過（舊版讀得回來）。
    @MainActor
    func testExistingChatDisplayMatchesAndStoreIsNotRewritten() throws {
        _ = NSApplication.shared
        for (model, stored, mode) in [(agy, nil, "auto"), (agy, "default", "default"), (copilot, nil, "default"), (agy, "auto", "auto"), (copilot, "acceptEdits", "acceptEdits"),
                                      ("opus", nil, "auto"), ("codex:gpt-6.3-astra", nil, "auto")] as [(String, String?, String)] {
            let dir = try temporaryDirectory(), store = Store(directory: dir)
            let id = store.createConversation(in: store.addProject(path: dir.path).id).id
            let i = try XCTUnwrap(store.conversations.firstIndex { $0.id == id })
            store.conversations[i].model = model
            store.conversations[i].permissionMode = stored
            let workspace = Workspace(store: store, theme: theme())
            let pane = try XCTUnwrap(workspace.pane(for: store.conversations[i]) as? ChatPane)
            let name = "\(model) \(stored ?? "沒選過")"
            XCTAssertEqual(pane.session.confirmedMode, mode, name)
            XCTAssertEqual(pane.inputBar.permissionMode, mode, name)
            let c = try XCTUnwrap(store.conversation(id)), engine = try XCTUnwrap(PermissionMode.engine(category: c.modelCategory))
            XCTAssertEqual(ChatInfoCard.rows(for: c, store: store, workspace: workspace).first { $0.0 == L("權限") }?.1,
                           PermissionMode.displayName(engine: engine, mode: mode), name)
            workspace.close(id)
            XCTAssertTrue(store.saveNow())
            XCTAssertEqual(Store(directory: dir).conversation(id)?.permissionMode, stored, "\(name)：存檔不改寫")
        }
    }

    /// 換引擎來回：沒選過的在 Copilot 是每次都問，換回 Claude 又照一般預設；開著的和沒載入的都一樣。
    @MainActor
    func testSwitchingEnginesBackAndForth() throws {
        _ = NSApplication.shared
        for target in [copilot] {
            let dir = try temporaryDirectory(), store = Store(directory: dir)
            let id = store.createConversation(in: store.addProject(path: dir.path).id).id
            let i = try XCTUnwrap(store.conversations.firstIndex { $0.id == id })
            store.conversations[i].model = "opus"
            let workspace = Workspace(store: store, theme: theme())
            let pane = try XCTUnwrap(workspace.pane(for: store.conversations[i]) as? ChatPane)
            pane.jsEvaluatorForTest = { _ in }
            for (model, mode) in [(target, "default"), ("sonnet", "auto"), (target, "default"), ("codex:gpt-6.3-astra", "auto")] {
                pane.selectModelFromMenu(model)
                XCTAssertEqual(pane.session.confirmedMode, mode, model)
                XCTAssertEqual(pane.inputBar.permissionMode, mode, model)
                XCTAssertNil(store.conversation(id)?.permissionMode, model)
            }
            workspace.close(id)
            // 沒載入：只改存檔（codenv-todo model、手機）
            for (model, mode) in [(target, "default"), ("sonnet", "auto")] {
                store.storeModel(id, model: model, effort: nil)
                let c = try XCTUnwrap(store.conversation(id))
                XCTAssertNil(c.permissionMode, model)
                XCTAssertEqual(PermissionMode.effectiveMode(category: c.modelCategory, stored: c.permissionMode, generalDefault: "auto"), mode, model)
            }
        }
    }

    /// 總指揮這邊：新開的聊天室照它自己的權限設定，不受影響；沒選過的 Copilot 自己去開別人時，上限跟著變成每次都問。
    func testCommanderCreatedChatsKeepTheirOwnSetting() throws {
        for engine in [PermissionMode.Engine.agy, .copilot] {
            func new(_ creator: String, setting: String?) -> String {
                resolveNewChatPermission(engine: engine, predecessor: nil, engineDefault: setting, generalDefault: "auto",
                                         creator: PermissionCreator(modelCategory: "claude", confirmedMode: creator)).mode
            }
            XCTAssertEqual(new("bypassPermissions", setting: nil), "auto")
            XCTAssertEqual(new("auto", setting: nil), "acceptEdits")
            XCTAssertEqual(new("bypassPermissions", setting: "bypassPermissions"), "bypassPermissions")
            XCTAssertEqual(new("bypassPermissions", setting: "default"), "default")
        }
        let dir = try temporaryDirectory(), store = Store(directory: dir)
        let id = store.createConversation(in: store.addProject(path: dir.path).id).id
        let i = try XCTUnwrap(store.conversations.firstIndex { $0.id == id })
        for (model, stored, level) in [(agy, nil, 4), (copilot, nil, 1), (agy, "auto", 4), ("opus", nil, 3)] as [(String, String?, Int)] {
            store.conversations[i].model = model
            store.conversations[i].permissionMode = stored
            XCTAssertEqual(store.permissionCreator(for: store.conversations[i], generalDefault: "auto").ceilingLevel, level, "\(model) \(stored ?? "沒選過")")
        }
    }

    /// 已確認過「全都不問」的 agy，沒選過模式又換回來時還是照原本的，不能說「已改回每次都問」。
    @MainActor
    func testSwitchingBackToConfirmedAgyDoesNotClaimDowngrade() throws {
        _ = NSApplication.shared
        let dir = try temporaryDirectory(), store = Store(directory: dir)
        let id = store.createConversation(in: store.addProject(path: dir.path).id).id
        let i = try XCTUnwrap(store.conversations.firstIndex { $0.id == id })
        store.conversations[i].model = "opus"
        let workspace = Workspace(store: store, theme: theme())
        let pane = try XCTUnwrap(workspace.pane(for: store.conversations[i]) as? ChatPane)
        func downgrades() -> Int { pane.lastNotices.filter { $0.contains("權限改回") || $0.contains("先改回預設權限") }.count }      // 網頁沒載入時提示先記在這裡
        pane.skipPermissionConfirmationForTest()
        pane.selectModelFromMenu(agy)
        XCTAssertEqual(pane.session.confirmedMode, "auto")
        XCTAssertEqual(downgrades(), 0, "行為沒變就不要說改了：\(pane.lastNotices)")
        // 對照：換到 Copilot 真的變成每次都問，要說
        pane.selectModelFromMenu("copilot:auto")
        XCTAssertEqual(pane.session.confirmedMode, "default")
        XCTAssertEqual(downgrades(), 1, "\(pane.lastNotices)")
        workspace.close(id)
    }

    /// 按鈕上「agy 會直接執行」不能被切掉，也不能擠到模型名稱和送出鍵：中英文 × 待生效 × 放大字級 × 寬窄都量。
    /// 設 CODENV_SHOT_DIR 會把每一張存成 PNG。
    @MainActor
    func testAgyModeButtonIsNeverClipped() throws {
        _ = NSApplication.shared
        let scale = UIScale.shared.factor
        defer { UIScale.shared.factor = scale }
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let en = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("Resources/i18n/en.json"))) as? [String: String])
        let shots = ProcessInfo.processInfo.environment["CODENV_SHOT_DIR"].map { URL(fileURLWithPath: $0) }
        func bar(_ width: CGFloat) -> ChatInputBar {
            let b = ChatInputBar()
            b.appearance = NSAppearance(named: .darkAqua)
            b.setFontScale(UIScale.shared.f)
            b.modelTitle = "Gemini 4 Neon · 高"
            b.permissionEngineForHint = .claude
            b.permissionMode = "default"
            b.frame = NSRect(x: 0, y: 0, width: width, height: b.fittingHeight(width: width))
            b.layoutSubtreeIfNeeded()
            return b
        }
        /// 看得到的圖示（上傳、終端機、關聯圖、工具…都是 22 寬）最左邊的位置；寬的輸入列量出來的左界是狀態列的起點
        func leftIcon(_ b: ChatInputBar) -> CGFloat {
            (b.modelButton.superview?.subviews ?? []).filter { $0 is NSButton && !$0.isHidden && $0.frame.width == 22 }.map(\.frame.minX).min() ?? .infinity
        }
        let leftEdge: CGFloat = 10
        var shrunkNames: Set<String> = []
        func sendFrame(_ b: ChatInputBar) throws -> NSRect {
            try XCTUnwrap(b.modelButton.superview?.subviews.first { ($0 as? NSButton)?.action == NSSelectorFromString("buttonPressed") }, "找不到送出鍵").frame
        }
        var seen: Set<String> = []
        for factor in [1.0, UIScale.defaultFactor, 1.6, 2.0] {
            UIScale.shared.factor = factor
            for width in [270, 330, 420, 560, 900] as [CGFloat] {
                let plain = bar(width)      // 一般引擎的「每次都問」：模型、送出鍵的位置照它
                for english in [false, true] {
                    let same = bar(width)      // 同語言的「每次都問」：左邊圖示的位置照它
                    if english { same.showModeTitles([en["每次都問"]!], color: .systemPurple); same.layoutSubtreeIfNeeded() }
                    for mode in ["default", "acceptEdits"] {
                        for pending in [false, true] {
                            let b = bar(width), name = "\(factor)-\(Int(width))-\(english ? "en" : "zh")-\(mode)\(pending ? "-待生效" : "")"
                            b.modeAppliesAfterTurn = pending
                            b.permissionEngineForHint = .agy
                            b.permissionMode = mode
                            if english {
                                func t(_ s: String) -> String { en[s] ?? s }
                                let full = t(mode == "default" ? "每次都問" : "⏵⏵ 改檔不問") + t("（agy 會直接執行）"), tail = pending ? t("（待生效）") : ""
                                b.showModeTitles([full + tail, t("直接執行") + tail, t("直接執行")], color: .systemPurple)
                            }
                            b.layoutSubtreeIfNeeded()
                            let button = b.modeButton, text = button.attributedTitle.string
                            let shrunk = b.modelButton.frame.width < plain.modelButton.frame.width      // 放不下時跟著縮小
                            XCTAssertEqual(b.modelButton.frame.maxX, plain.modelButton.frame.maxX, name)
                            if !shrunk { XCTAssertEqual(b.modelButton.frame, plain.modelButton.frame, name) }
                            XCTAssertTrue(b.modelButton.attributedTitle.string.contains("Gemini 4 Neon · 高"), name)
                            XCTAssertEqual(try sendFrame(b), try sendFrame(plain), name)
                            XCTAssertTrue(b.permissionButtonTip.contains(L("（agy 會直接執行）")), "\(name)：提示要有完整的字")
                            if button.isHidden { XCTAssertTrue(plain.modeButton.isHidden, name); continue }
                            XCTAssertTrue(["直接執行", en["直接執行"]!, "without asking"].contains { text.contains($0) }, "\(name)：\(text)")
                            if shrunk { XCTAssertGreaterThanOrEqual(b.modelButton.frame.width, b.modelButton.intrinsicContentSize.width, "\(name)：模型名稱被切掉") }
                            XCTAssertGreaterThanOrEqual(button.frame.width, button.intrinsicContentSize.width, "\(name)：\(text) 被切掉")
                            XCTAssertLessThanOrEqual(button.frame.maxX, b.modelButton.frame.minX, name)
                            XCTAssertGreaterThanOrEqual(button.frame.minX, leftEdge - 0.5, "\(name)：\(text) 超出輸入框左邊")
                            let size = try XCTUnwrap(button.attributedTitle.attribute(.font, at: 0, effectiveRange: nil) as? NSFont).pointSize
                            if shrunk {
                                shrunkNames.insert(name)
                                XCTAssertGreaterThanOrEqual(size, 12, "\(name)：縮到比 1 倍的字還小")
                            } else {
                                XCTAssertEqual(size, 12 * UIScale.shared.f, accuracy: 0.01, name)
                            }
                            XCTAssertGreaterThanOrEqual(leftIcon(b), min(leftEdge, leftIcon(same)) - 2, "\(name)：左邊圖示不能比一般引擎更擠")
                            seen.insert(text)
                            if let shots, let rep = b.bitmapImageRepForCachingDisplay(in: b.bounds) {
                                b.cacheDisplay(in: b.bounds, to: rep)
                                // 字是照深色主題的白字，底圖補上深色才看得到
                                let image = NSImage(size: b.bounds.size, flipped: false) { r in NSColor(white: 0.16, alpha: 1).setFill(); r.fill(); return rep.draw(in: r, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil) }
                                let png = image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:))?.representation(using: .png, properties: [:])
                                try XCTUnwrap(png).write(to: shots.appendingPathComponent(name + ".png"))
                            }
                        }
                    }
                }
            }
        }
        XCTAssertTrue(shrunkNames.contains("2.0-330-en-default"), "\(shrunkNames)")
        XCTAssertFalse(shrunkNames.contains { $0.contains("-560-") || $0.contains("-900-") }, "放得下時不能縮：\(shrunkNames)")

        // 拉寬、換回別的引擎：字要回到原本大小
        UIScale.shared.factor = 2
        let b = bar(330), wide = bar(900)
        let full = b.modelButton.frame.width
        b.permissionEngineForHint = .agy
        b.layoutSubtreeIfNeeded()
        XCTAssertLessThan(b.modelButton.frame.width, full)
        b.permissionEngineForHint = .claude
        b.layoutSubtreeIfNeeded()
        XCTAssertEqual(b.modelButton.frame.width, full, "換回別的引擎")
        b.permissionEngineForHint = .agy
        b.layoutSubtreeIfNeeded()
        b.frame.size.width = 900
        b.layoutSubtreeIfNeeded()
        XCTAssertEqual(b.modelButton.frame, wide.modelButton.frame, "拉寬")
        XCTAssertEqual(b.modeButton.attributedTitle.string, "每次都問（agy 會直接執行）")
        for want in ["每次都問（agy 會直接執行）", "每次都問（agy 會直接執行）（待生效）", "直接執行", "直接執行（待生效）", en["直接執行"]!] { XCTAssertTrue(seen.contains(want), "\(want) 沒出現過：\(seen)") }
    }

    /// agy 選「每次都問」「改檔不問」時不會停下來問：按鈕、選單、提示、資訊卡都要照實寫；其他引擎不受影響。
    @MainActor
    func testAgyLabelsSayItRunsWithoutAsking() {
        for mode in PermissionMode.cycle {
            for engine in PermissionMode.Engine.allCases {
                let honest = engine == .agy && (mode == "default" || mode == "acceptEdits")
                XCTAssertEqual(PermissionMode.label(mode, engine: engine).contains(L("（agy 會直接執行）")), honest, "\(engine) \(mode)")
                XCTAssertEqual(PermissionMode.displayName(engine: engine, mode: mode).contains(L("（agy 會直接執行）")), honest, "\(engine) \(mode)")
            }
        }
        _ = NSApplication.shared
        let bar = ChatPane(session: ChatSession(claudeSession: UUID(), directory: NSTemporaryDirectory()), theme: theme()).inputBar
        bar.permissionEngineForHint = .agy
        bar.permissionMode = "default"
        XCTAssertTrue(bar.permissionButtonText.contains(L("（agy 會直接執行）")))
        XCTAssertTrue(bar.permissionButtonTip.contains(L("agy 在 codenv 裡目前不會詢問，指令和改檔都會直接執行。要它先別動手，用「只規劃」。")))
        bar.permissionEngineForHint = .claude
        XCTAssertFalse(bar.permissionButtonText.contains("agy"))
    }
}
