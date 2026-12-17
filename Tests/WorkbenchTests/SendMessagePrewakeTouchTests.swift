import XCTest
@testable import Workbench

final class SendMessagePrewakeTouchTests: XCTestCase {
    private var tempDirs: [URL] = []

    override func tearDown() {
        for url in tempDirs {
            try? FileManager.default.removeItem(at: url)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempStore() -> Store {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("codenv-touch-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        let st = Store(directory: dir)
        st.projects = []
        st.conversations = []
        st.sessions = []
        st.groups = []
        st.status = [:]
        return st
    }

    /// 1. touch 重置閒置計時：在線格不重開程序，idleSince 歸零（從 t1 重算），延後 15 分鐘才回收。
    func testTouchResetsIdleTimerAndDelaysRelease() {
        let st = makeTempStore()
        let g = ConvGroup(name: "G1")
        st.groups = [g]
        let p = Project(name: "P1", path: "/tmp", groupID: g.id)
        st.projects = [p]
        var target = Conversation(projectID: p.id, title: "施工甲")
        target.groupID = g.id
        st.conversations = [target]
        st.sessions = [SessionLayout(name: "S1", windows: [], groups: [g.id], chief: nil)]

        let t0 = Date(timeIntervalSince1970: 1_000)
        let t1 = t0.addingTimeInterval(14 * 60) // 原本再過 1 分鐘就滿 15 分鐘被回收
        var idleSince: [UUID: Date] = [target.id: t0]
        var startCalls = 0
        var resetCalls = 0
        let runtime = TouchRuntime(
            isPlaced: { _ in false },
            markWoken: { _ in },
            unmarkWoken: { _ in },
            resetIdleTimer: { id in
                resetCalls += 1
                Workspace.resetIdleTimer(in: &idleSince, for: id, now: t1)
            },
            isRunning: { _ in true },
            currentPID: { _ in 4321 },
            registration: { _ in TouchRegistration(pid: 4321, name: "施工甲") },
            tryStart: { _ in
                startCalls += 1
                return .started
            },
            scheduleAfter: { _, block in block() },
            now: { t1 }
        )

        var reply: [String: Any] = [:]
        st.executeTouch(name: "施工甲", caller: nil, runtime: runtime) { reply = $0 }

        XCTAssertEqual(reply["ok"] as? Bool, true)
        XCTAssertEqual(reply["alreadyRunning"] as? Bool, true)
        XCTAssertEqual(reply["pid"] as? Int, 4321)
        XCTAssertEqual(startCalls, 0, "已在線的聊天室不可重開程序")
        XCTAssertEqual(resetCalls, 1)
        XCTAssertEqual(idleSince[target.id], t1)

        // 原定 t0 + 15m 時，因為在 t1 (= t0 + 14m) 被 touch 重置，此時才過 1 分鐘不該收
        let atOriginalDeadline = Workspace.evaluateBackgroundIdle(
            candidates: [target.id],
            activePaneIDs: [target.id],
            releasable: { _ in true },
            idleSince: &idleSince,
            now: t0.addingTimeInterval(15 * 60),
            threshold: 15 * 60
        )
        XCTAssertTrue(atOriginalDeadline.isEmpty, "touch 重置計時後，原本滿 15 分鐘的時間點不應回收")

        // 到了 t1 + 15m 才滿新的 15 分鐘，應正常回收
        let atResetDeadline = Workspace.evaluateBackgroundIdle(
            candidates: [target.id],
            activePaneIDs: [target.id],
            releasable: { _ in true },
            idleSince: &idleSince,
            now: t1.addingTimeInterval(15 * 60),
            threshold: 15 * 60
        )
        XCTAssertEqual(atResetDeadline, [target.id])
    }

    /// 2. touch 不新掛監看、也不撤銷既有監看。
    func testTouchDoesNotIssueOrRevokeExistingWatch() {
        let st = makeTempStore()
        let g = ConvGroup(name: "G1")
        st.groups = [g]
        let p = Project(name: "P1", path: "/tmp", groupID: g.id)
        st.projects = [p]
        var chief = Conversation(projectID: p.id, title: "總指揮"); chief.groupID = g.id
        var worker = Conversation(projectID: p.id, title: "目標格"); worker.groupID = g.id
        st.conversations = [chief, worker]
        st.sessions = [SessionLayout(name: "S1", windows: [], groups: [g.id], chief: chief.id)]

        let watches = WatchTokenStore()
        let existing = watches.issue(
            assignerID: chief.id,
            targetID: worker.id,
            targetTitle: worker.title,
            ttl: 600,
            grace: 90,
            startGrace: 180,
            interval: 15
        )
        XCTAssertNotNil(existing)

        let runtime = TouchRuntime(
            isPlaced: { _ in false },
            markWoken: { _ in },
            unmarkWoken: { _ in },
            resetIdleTimer: { _ in },
            isRunning: { _ in true },
            currentPID: { _ in 9001 },
            registration: { _ in TouchRegistration(pid: 9001, name: "目標格") },
            tryStart: { _ in .alreadyRunning },
            scheduleAfter: { _, block in block() },
            now: { Date() }
        )

        var reply: [String: Any] = [:]
        st.executeTouch(name: "目標格", caller: chief.id.uuidString, runtime: runtime) { reply = $0 }

        XCTAssertEqual(reply["ok"] as? Bool, true)
        XCTAssertNil(reply["watchToken"])
        XCTAssertNil(reply["watchID"])
        XCTAssertNil(reply["revokedWatchIDs"])
        XCTAssertNotNil(existing.flatMap { watches.entry(watchID: $0.watchID) }, "既有監看權杖必須保留")
        XCTAssertEqual(watches.activeEntries().count, 1)
    }

    /// 3. 同名超過一格（含跨總指揮）時 touch 回失敗且什麼都不做；其中一格封存後才恢復唯一可叫。
    func testTouchDuplicateUnarchivedNamesFailsWithoutAction() {
        let st = makeTempStore()
        let g1 = ConvGroup(name: "G1")
        let g2 = ConvGroup(name: "G2")
        st.groups = [g1, g2]
        let p1 = Project(name: "P1", path: "/tmp/p1", groupID: g1.id)
        let p2 = Project(name: "P2", path: "/tmp/p2", groupID: g2.id)
        st.projects = [p1, p2]
        var c1 = Conversation(projectID: p1.id, title: "重名格"); c1.groupID = g1.id
        var c2 = Conversation(projectID: p2.id, title: "重名格"); c2.groupID = g2.id
        var caller = Conversation(projectID: p1.id, title: "發訊格"); caller.groupID = g1.id
        st.conversations = [c1, c2, caller]
        st.sessions = [
            SessionLayout(name: "S1", windows: [], groups: [g1.id], chief: caller.id),
            SessionLayout(name: "S2", windows: [], groups: [g2.id], chief: c2.id),
        ]

        var startCalls = 0
        var resetCalls = 0
        var wokenCalls = 0
        let runtime = TouchRuntime(
            isPlaced: { _ in false },
            markWoken: { _ in wokenCalls += 1 },
            unmarkWoken: { _ in },
            resetIdleTimer: { _ in resetCalls += 1 },
            isRunning: { _ in false },
            currentPID: { _ in 5555 },
            registration: { _ in TouchRegistration(pid: 5555, name: "重名格") },
            tryStart: { _ in
                startCalls += 1
                return .started
            },
            scheduleAfter: { _, block in block() },
            now: { Date() }
        )

        var dupReply: [String: Any] = [:]
        st.executeTouch(name: "重名格", caller: caller.id.uuidString, runtime: runtime) { dupReply = $0 }

        XCTAssertEqual(dupReply["ok"] as? Bool, false)
        XCTAssertEqual(startCalls, 0)
        XCTAssertEqual(resetCalls, 0)
        XCTAssertEqual(wokenCalls, 0)

        // 封存 c2 後只剩 c1 一個未封存同名格，此時應可成功叫醒 c1
        st.setArchived(c2.id, true)
        var uniqueReply: [String: Any] = [:]
        st.executeTouch(name: "重名格", caller: caller.id.uuidString, runtime: runtime) { uniqueReply = $0 }
        XCTAssertEqual(uniqueReply["ok"] as? Bool, true)
        XCTAssertEqual(startCalls, 1)
        XCTAssertGreaterThanOrEqual(resetCalls, 1)
    }

    /// 4. 區長可叫醒自己所屬的總指揮與本區成員，但不能叫別的總指揮或本組區外成員。
    func testTouchAreaLeadCanWakeOwnCommanderButNotOtherCommanderOrOutside() {
        let st = makeTempStore()
        let root1 = ConvGroup(name: "總指揮一組")
        let area1 = ConvGroup(name: "施工區", parentID: root1.id)
        let root2 = ConvGroup(name: "總指揮二組")
        st.groups = [root1, area1, root2]
        let p1 = Project(name: "P1", path: "/tmp/p1", groupID: root1.id)
        let p2 = Project(name: "P2", path: "/tmp/p2", groupID: root2.id)
        st.projects = [p1, p2]

        var chief1 = Conversation(projectID: p1.id, title: "總指揮甲"); chief1.groupID = root1.id
        var lead = Conversation(projectID: p1.id, title: "副把手"); lead.groupID = area1.id
        var member = Conversation(projectID: p1.id, title: "本區成員"); member.groupID = area1.id
        var outside = Conversation(projectID: p1.id, title: "區外成員"); outside.groupID = root1.id
        var chief2 = Conversation(projectID: p2.id, title: "總指揮乙"); chief2.groupID = root2.id
        st.conversations = [chief1, lead, member, outside, chief2]
        st.sessions = [
            SessionLayout(name: "S1", windows: [], groups: [root1.id], chief: chief1.id),
            SessionLayout(name: "S2", windows: [], groups: [root2.id], chief: chief2.id),
        ]
        let assign = st.commanderAreaSetLead(caller: chief1.id.uuidString, name: area1.name, target: lead.title, clear: false)
        XCTAssertEqual(assign["ok"] as? Bool, true)

        XCTAssertEqual(st.resolveTouchTarget(name: "總指揮甲", caller: lead.id.uuidString), .target(chief1))
        XCTAssertEqual(st.resolveTouchTarget(name: "本區成員", caller: lead.id.uuidString), .target(member))

        if case .failure = st.resolveTouchTarget(name: "總指揮乙", caller: lead.id.uuidString) {
        } else {
            XCTFail("區長不能叫醒其他 team 的總指揮")
        }
        if case .failure = st.resolveTouchTarget(name: "區外成員", caller: lead.id.uuidString) {
        } else {
            XCTFail("區長不能叫醒本區外的成員")
        }
    }

    /// 5. 剛被回收、舊程序還在收尾（.liveElsewhere）時會重試，等舊程序退出再開成功。
    func testTouchRetriesWhileDrainingProcessExits() {
        let st = makeTempStore()
        let g = ConvGroup(name: "G1")
        st.groups = [g]
        let p = Project(name: "P1", path: "/tmp", groupID: g.id)
        st.projects = [p]
        var target = Conversation(projectID: p.id, title: "收尾中"); target.groupID = g.id
        st.conversations = [target]
        st.sessions = [SessionLayout(name: "S1", windows: [], groups: [g.id], chief: nil)]

        var clock = Date(timeIntervalSince1970: 5_000)
        var attempts = 0
        var running = false
        var currentPID: Int32? = nil
        var registered: TouchRegistration? = nil
        var resets = 0
        let runtime = TouchRuntime(
            isPlaced: { _ in false },
            markWoken: { _ in },
            unmarkWoken: { _ in },
            resetIdleTimer: { _ in resets += 1 },
            isRunning: { _ in running },
            currentPID: { _ in currentPID },
            registration: { _ in registered },
            tryStart: { _ in
                attempts += 1
                if attempts < 3 {
                    return .liveElsewhere(pid: 8000)
                }
                running = true
                currentPID = 8001
                registered = TouchRegistration(pid: 8001, name: "收尾中")
                return .started
            },
            scheduleAfter: { delay, block in
                clock = clock.addingTimeInterval(delay)
                block()
            },
            now: { clock },
            totalTimeout: 20,
            liveElsewhereTimeout: 10,
            pollInterval: 0.5
        )

        var reply: [String: Any] = [:]
        st.executeTouch(name: "收尾中", caller: nil, runtime: runtime) { reply = $0 }

        XCTAssertEqual(attempts, 3)
        XCTAssertEqual(reply["ok"] as? Bool, true)
        XCTAssertEqual(reply["alreadyRunning"] as? Bool, false)
        XCTAssertEqual(reply["pid"] as? Int, 8001)
        XCTAssertGreaterThanOrEqual(resets, 2)
    }

    /// 6. 非 Claude 聊天室回成功但不啟動程序。
    func testTouchNonClaudeReturnsSuccessWithoutStarting() {
        let st = makeTempStore()
        let g = ConvGroup(name: "G1")
        st.groups = [g]
        let p = Project(name: "P1", path: "/tmp", groupID: g.id)
        st.projects = [p]
        var codexChat = Conversation(projectID: p.id, title: "Codex助手")
        codexChat.groupID = g.id
        codexChat.model = "codex:gpt-6-luna"
        st.conversations = [codexChat]
        st.sessions = [SessionLayout(name: "S1", windows: [], groups: [g.id], chief: nil)]

        var startCalls = 0
        let runtime = TouchRuntime(
            isPlaced: { _ in false },
            markWoken: { _ in },
            unmarkWoken: { _ in },
            resetIdleTimer: { _ in },
            isRunning: { _ in false },
            currentPID: { _ in nil },
            registration: { _ in nil },
            tryStart: { _ in startCalls += 1; return .started },
            scheduleAfter: { _, block in block() },
            now: { Date() }
        )

        var reply: [String: Any] = [:]
        st.executeTouch(name: "Codex助手", caller: nil, runtime: runtime) { reply = $0 }

        XCTAssertEqual(reply["ok"] as? Bool, true)
        XCTAssertEqual(reply["engine"] as? String, "codex")
        XCTAssertEqual(startCalls, 0)
    }

    /// 7. BrowserServer 的 touch 白名單、網頁停用放行與沙盒 scopedGate。
    func testBrowserServerTouchWhitelistAndScopedGate() {
        XCTAssertTrue(BrowserServer.isAllowedWhenWebDisabled("touch"))
        XCTAssertNil(BrowserServer.requestKeyWhitelistError(for: [
            "token": "t", "cmd": "touch", "conv": "c", "name": "副把手"
        ]))
        XCTAssertNotNil(BrowserServer.requestKeyWhitelistError(for: [
            "token": "t", "cmd": "touch", "conv": "c", "name": "副把手", "watchMode": "default"
        ]))
        XCTAssertNotNil(BrowserServer.requestKeyWhitelistError(for: [
            "token": "t", "cmd": "touch", "conv": "c", "name": "副把手", "commander": true
        ]))

        var scopedReq: [String: Any] = ["cmd": "touch", "conv": UUID().uuidString.lowercased(), "name": "副把手"]
        XCTAssertNil(BrowserServer.shared.scopedGate(&scopedReq))

        var reply: [String: Any] = [:]
        let oldTouch = BrowserServer.shared.touch
        defer { BrowserServer.shared.touch = oldTouch }
        BrowserServer.shared.touch = { name, conv, done in
            done(["ok": true, "name": name, "conv": conv ?? ""])
        }
        BrowserServer.shared.handleRequestForTest(["cmd": "touch", "name": "副把手", "conv": "abc"], scoped: true) {
            reply = $0
        }
        XCTAssertEqual(reply["ok"] as? Bool, true)
        XCTAssertEqual(reply["name"] as? String, "副把手")
    }

    /// 8. claudeSettingsPath 同時保留 compact-guard 與 sendmessage-prewake 兩組 hooks，且系統提示常數正確。
    func testClaudeSettingsPathMergesCompactGuardAndPrewakeHooks() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("codenv-settings-test-\(UUID().uuidString)", isDirectory: true)
        tempDirs.append(dir)
        let fakeTools: (String) -> String? = { name in
            "/tmp/fake-tools/\(name)"
        }

        let mergedPath = try XCTUnwrap(ChatSession.claudeSettingsPath(
            conversationID: UUID().uuidString,
            compactGuard: true,
            protectSharedMemory: true,
            sendMessagePrewake: true,
            toolPath: fakeTools,
            directory: dir
        ))
        let data = try Data(contentsOf: URL(fileURLWithPath: mergedPath))
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let hooks = try XCTUnwrap(json["hooks"] as? [String: Any])

        // 確認原有 compact-guard 的兩組 hook 仍在
        XCTAssertNotNil(hooks["PreCompact"])
        XCTAssertNotNil(hooks["SessionStart"])
        // 確認新增的 SendMessage PreToolUse hook 並存且不覆蓋
        let preToolUse = try XCTUnwrap(hooks["PreToolUse"] as? [[String: Any]])
        XCTAssertEqual(preToolUse.count, 1)
        XCTAssertEqual(preToolUse[0]["matcher"] as? String, "SendMessage")
        let inner = try XCTUnwrap(preToolUse[0]["hooks"] as? [[String: Any]])
        XCTAssertEqual(inner.first?["type"] as? String, "command")
        XCTAssertEqual(inner.first?["timeout"] as? Int, 30)
        XCTAssertEqual(inner.first?["command"] as? String, "/usr/bin/python3 '/tmp/fake-tools/sendmessage-prewake.py'")

        // 確認權限 deny 也一併保留
        let perms = try XCTUnwrap(json["permissions"] as? [String: Any])
        XCTAssertEqual(perms["deny"] as? [String], ChatSession.sharedMemoryWriteDenyRules)

        // 關掉 compactGuard 時仍會寫入 sendmessage-prewake
        let prewakeOnlyPath = try XCTUnwrap(ChatSession.claudeSettingsPath(
            conversationID: UUID().uuidString,
            compactGuard: false,
            protectSharedMemory: false,
            sendMessagePrewake: true,
            toolPath: fakeTools,
            directory: dir
        ))
        let prewakeData = try Data(contentsOf: URL(fileURLWithPath: prewakeOnlyPath))
        let prewakeJson = try XCTUnwrap(try JSONSerialization.jsonObject(with: prewakeData) as? [String: Any])
        let prewakeHooks = try XCTUnwrap(prewakeJson["hooks"] as? [String: Any])
        XCTAssertNil(prewakeHooks["PreCompact"])
        XCTAssertNil(prewakeHooks["SessionStart"])
        XCTAssertNotNil(prewakeHooks["PreToolUse"])

        XCTAssertEqual(
            ChatSession.replyFallbackPromptNote,
            "用回信地址傳訊失敗時，改用對方名字（訊息的 from-name）重送。"
        )
    }
}
