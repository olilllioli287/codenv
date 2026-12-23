import Combine
import XCTest
@testable import Workbench

final class PetProgressOwnerTests: XCTestCase {

    // MARK: - Helpers

    private func makeIsolatedStore() throws -> (Store, Project, ConvGroup) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("petprog-owner-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }

        let store = Store(directory: dir)
        let group = ConvGroup(name: "測試分組")
        store.groups = [group]
        let project = Project(name: "sample-project", path: dir.path, groupID: group.id)
        store.projects = [project]
        return (store, project, group)
    }

    private func makeTask(
        id: String,
        label: String,
        claudePID: Int32? = nil,
        total: Int? = 100,
        done: Int? = 25,
        eta: TimeInterval? = nil,
        startedAtMono: TimeInterval? = 100,
        lastSeenAtMono: TimeInterval = 110,
        finishedAtMono: TimeInterval? = nil
    ) -> PetProgressTask {
        PetProgressTask(
            id: id,
            label: label,
            startedAtMono: startedAtMono,
            lastSeenAtMono: lastSeenAtMono,
            eta: eta,
            total: total,
            done: done,
            finishedAtMono: finishedAtMono,
            claudePID: claudePID
        )
    }

    /// 來源：`main`（commit `2add31db`）的 `PetProgressStateMachine.cleanText(_:)` 原樣複製，用於非 ZWJ 輸入逐字元對照測試。
    private static func main2add31dbCleanText(_ text: String) -> String {
        var out = String()
        out.reserveCapacity(text.count)
        for scalar in text.unicodeScalars {
            if CharacterSet.controlCharacters.contains(scalar) || CharacterSet.newlines.contains(scalar) {
                out.append(" ")
            } else {
                out.unicodeScalars.append(scalar)
            }
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - 1. SessionActivity.unregister 保留 lastClaudePIDs 迴歸測試與純查詢

    func testUnregisterPreservesLastClaudePIDForScanNowReRegisterRegression() {
        let activity = SessionActivity()
        let chatA = UUID()
        let chatB = UUID()
        addTeardownBlock {
            activity.unregister(chatA)
            activity.unregister(chatB)
        }

        var pidA: Int32? = 61_001
        activity.register(chatA, pid: { pidA })

        // scanNow 掃描迴圈記下 lastClaudePIDs[chatA]
        let ownersBeforeExit = activity.collectScanOwners()
        XCTAssertEqual(activity.lastClaudePIDs[chatA], 61_001)
        XCTAssertEqual(ownersBeforeExit[61_001], chatA)

        // 聊天室 A 的 Claude 主程序結束（provider 變 nil），但背景 agy／codex 仍活著
        pidA = nil

        // 使用者點去聊天室 B → A 的窗格 unregister（不應清除 lastClaudePIDs[chatA]）
        activity.unregister(chatA)
        activity.register(chatB, pid: { 62_002 })
        XCTAssertEqual(
            activity.lastClaudePIDs[chatA],
            61_001,
            "unregister 不可清除 lastClaudePIDs，否則點回聊天室 A 後背景子程序會從面板消失"
        )

        // 使用者點回聊天室 A → 重新 register（provider 仍為 nil）
        activity.unregister(chatB)
        activity.register(chatA, pid: { pidA })

        let ownersAfterReRegister = activity.collectScanOwners()
        XCTAssertEqual(activity.lastClaudePIDs[chatA], 61_001)
        XCTAssertEqual(ownersAfterReRegister[61_001], chatA, "重新 register 後 scanNow 組出的 owners 仍須包含舊 PID")
        XCTAssertEqual(activity.conversationID(forClaudePID: 61_001), chatA)
    }

    func testConversationIDForRegisteredAndUnregisteredPIDIsPureQuery() {
        let activity = SessionActivity()
        let chatA = UUID()
        let chatB = UUID()
        addTeardownBlock {
            activity.unregister(chatA)
            activity.unregister(chatB)
        }

        var willChangeCount = 0
        let cancellable = activity.objectWillChange.sink { _ in willChangeCount += 1 }
        defer { withExtendedLifetime(cancellable) {} }

        activity.register(chatA, pid: { 10_101 })
        activity.register(chatB, pid: { 20_202 })

        // register 本身不為歸屬多寫初始現值
        XCTAssertTrue(activity.lastClaudePIDs.isEmpty)

        XCTAssertEqual(activity.conversationID(forClaudePID: 10_101), chatA)
        XCTAssertEqual(activity.conversationID(forClaudePID: 20_202), chatB)
        XCTAssertNil(activity.conversationID(forClaudePID: 99_999), "未登記的 PID 應回 nil")
        XCTAssertNil(activity.conversationID(forClaudePID: 0), "非法 PID 0 應回 nil")
        XCTAssertNil(activity.conversationID(forClaudePID: -5), "負數 PID 應回 nil")

        // 純查詢：不寫入 lastClaudePIDs，也不觸發任何 @Published 通知
        XCTAssertTrue(activity.lastClaudePIDs.isEmpty, "conversationID(forClaudePID:) 必須為純查詢，不可寫入 lastClaudePIDs")
        XCTAssertEqual(willChangeCount, 0, "conversationID(forClaudePID:) 不可改動任何 @Published 狀態")
    }

    func testSamePIDLiveProviderBeatsHistoricalLastClaudePIDWithoutMutating() {
        let activity = SessionActivity()
        let chatA = UUID()
        let chatB = UUID()
        addTeardownBlock {
            activity.unregister(chatA)
            activity.unregister(chatB)
        }

        var pidA: Int32? = 42_001
        var pidB: Int32? = nil

        activity.register(chatA, pid: { pidA })
        activity.register(chatB, pid: { pidB })

        // 1. scanNow 記下 chatA 的歷史 PID
        _ = activity.collectScanOwners()
        XCTAssertEqual(activity.lastClaudePIDs, [chatA: 42_001])
        XCTAssertEqual(activity.conversationID(forClaudePID: 42_001), chatA)

        // 2. chatA 的 Claude 主程序結束（provider 變 nil），唯讀回退查 lastClaudePIDs 仍對到 chatA
        pidA = nil
        activity.clear(chatA)
        XCTAssertEqual(activity.conversationID(forClaudePID: 42_001), chatA)

        var willChangeCount = 0
        let cancellable = activity.objectWillChange.sink { _ in willChangeCount += 1 }
        defer { withExtendedLifetime(cancellable) {} }

        // 3. 同一 PID 之後出現在 chatB 的即時現值 → 現值優先對到 chatB，且查詢本身不寫入 lastClaudePIDs
        pidB = 42_001
        XCTAssertEqual(activity.conversationID(forClaudePID: 42_001), chatB)
        XCTAssertEqual(activity.lastClaudePIDs, [chatA: 42_001], "純查詢不可寫入 chatB 或清除 chatA 的 lastClaudePIDs")
        XCTAssertEqual(willChangeCount, 0)
    }

    func testProcessExitFallsBackToLastClaudePIDAndRestartPrefersLivePIDWithoutMutating() {
        let activity = SessionActivity()
        let chat = UUID()
        addTeardownBlock { activity.unregister(chat) }

        var currentPID: Int32? = 55_123
        activity.register(chat, pid: { currentPID })
        XCTAssertNil(activity.lastClaudePIDs[chat], "register 不應偷寫 lastClaudePIDs")

        // scanNow 記下 lastClaudePIDs
        _ = activity.collectScanOwners()
        XCTAssertEqual(activity.lastClaudePIDs[chat], 55_123)

        // 主程序結束後 provider 回 nil，仍可透過唯讀 lastClaudePIDs 認出該聊天室
        currentPID = nil
        activity.clear(chat)
        XCTAssertEqual(activity.conversationID(forClaudePID: 55_123), chat)

        // 聊天室重啟新的 Claude PID（尚未跑下一輪 scanNow）：即時現值生效，舊 PID 不再匹配，且不寫入 lastClaudePIDs
        currentPID = 55_456
        XCTAssertNil(activity.conversationID(forClaudePID: 55_123))
        XCTAssertEqual(activity.conversationID(forClaudePID: 55_456), chat)
        XCTAssertEqual(activity.lastClaudePIDs[chat], 55_123, "查詢不可寫入新 PID 到 lastClaudePIDs")

        // 跑一次 scanNow 後更新 lastClaudePIDs，切走 unregister 後仍保有最後 PID 供不可見聊天室長任務加前綴
        _ = activity.collectScanOwners()
        XCTAssertEqual(activity.lastClaudePIDs[chat], 55_456)
        activity.unregister(chat)
        XCTAssertEqual(activity.lastClaudePIDs[chat], 55_456)
        XCTAssertEqual(activity.conversationID(forClaudePID: 55_456), chat)
    }

    // MARK: - 2. 顯示分流、封存與草稿排除（由 Store 判斷，不靠清除對照表）、前綴組字與 12 字截斷

    func testPartitionRoutesVisibleHiddenUnmatchedArchivedAndDraftChats() throws {
        let (store, project, group) = try makeIsolatedStore()
        let activity = SessionActivity()

        var visibleChat = Conversation(projectID: project.id, title: "目前視窗格")
        visibleChat.groupID = group.id
        var hiddenChat = Conversation(projectID: project.id, title: "背景總指揮")
        hiddenChat.groupID = group.id
        var archivedChat = Conversation(projectID: project.id, title: "已封存格")
        archivedChat.groupID = group.id
        archivedChat.manualArchive = true
        var draftChat = Conversation(projectID: project.id, title: "草稿格")
        draftChat.groupID = group.id
        draftChat.draft = true

        store.conversations = [visibleChat, hiddenChat, archivedChat, draftChat]
        let window = WindowLayout(name: "主視窗", root: .leaf(visibleChat.id), focused: visibleChat.id)
        let session = SessionLayout(name: "測試分頁", windows: [window], current: window.id, groups: [group.id], chief: visibleChat.id)
        store.sessions = [session]
        store.currentSession = session.id
        store.selected = visibleChat.id

        addTeardownBlock {
            activity.unregister(visibleChat.id)
            activity.unregister(hiddenChat.id)
            activity.unregister(archivedChat.id)
            activity.unregister(draftChat.id)
        }
        activity.register(visibleChat.id, pid: { 30_001 })
        activity.register(hiddenChat.id, pid: { 30_002 })
        activity.register(archivedChat.id, pid: { 30_003 })
        activity.register(draftChat.id, pid: { 30_004 })
        _ = activity.collectScanOwners()

        let tVisible = makeTask(id: "t-vis", label: "索引建置", claudePID: 30_001)
        let tHidden = makeTask(id: "t-hid", label: "長文整理", claudePID: 30_002)
        let tArchived = makeTask(id: "t-arc", label: "舊任務", claudePID: 30_003)
        let tDraft = makeTask(id: "t-drf", label: "草稿任務", claudePID: 30_004)
        let tNoPID = makeTask(id: "t-nopid", label: "手動任務", claudePID: nil)
        let tUnknownPID = makeTask(id: "t-unk", label: "未知來源", claudePID: 99_888)

        let partition = PetProgressStateMachine.partition(
            tasks: [tVisible, tHidden, tArchived, tDraft, tNoPID, tUnknownPID],
            store: store,
            activity: activity
        )

        // 可見聊天室掛在該格底下，不出現在長任務區
        XCTAssertEqual(partition.attachedTasks(for: visibleChat.id).map(\.id), ["t-vis"])
        XCTAssertTrue(partition.attachedTasks(for: archivedChat.id).isEmpty)
        XCTAssertTrue(partition.attachedTasks(for: draftChat.id).isEmpty)

        // 其餘 5 筆依原順序留在長任務區；只有不可見有效聊天室有前綴，封存／草稿／無 pid／對不到皆無前綴
        XCTAssertEqual(partition.sectionItems.map(\.id), ["t-hid", "t-arc", "t-drf", "t-nopid", "t-unk"])
        XCTAssertEqual(partition.sectionItems[0].ownerConversationID, hiddenChat.id)
        XCTAssertEqual(partition.sectionItems[0].ownerChatTitle, "背景總指揮")
        for item in partition.sectionItems.dropFirst() {
            XCTAssertNil(item.ownerConversationID, "封存／草稿／無歸屬不可有 ownerConversationID：\(item.id)")
            XCTAssertNil(item.ownerChatTitle, "封存／草稿／無歸屬不可有前綴：\(item.id)")
        }

        // 驗證快照標籤
        let hiddenSnap = PetProgressStateMachine.displaySnapshot(
            for: partition.sectionItems[0].task,
            nowMono: 120,
            ownerChatTitle: partition.sectionItems[0].ownerChatTitle
        )
        XCTAssertEqual(hiddenSnap.label, "背景總指揮 · 長文整理")

        let archivedSnap = PetProgressStateMachine.displaySnapshot(
            for: partition.sectionItems[1].task,
            nowMono: 120,
            ownerChatTitle: partition.sectionItems[1].ownerChatTitle
        )
        XCTAssertEqual(archivedSnap.label, "舊任務")

        // 封存與草稿即使已 unregister（但 lastClaudePIDs 仍在），仍由 resolveEligibleOwner 查 Store 排除，不加前綴
        activity.unregister(archivedChat.id)
        activity.unregister(draftChat.id)
        XCTAssertEqual(activity.lastClaudePIDs[archivedChat.id], 30_003)
        XCTAssertEqual(activity.lastClaudePIDs[draftChat.id], 30_004)
        XCTAssertNil(PetProgressStateMachine.resolveEligibleOwner(forClaudePID: 30_003, activity: activity, store: store))
        XCTAssertNil(PetProgressStateMachine.resolveEligibleOwner(forClaudePID: 30_004, activity: activity, store: store))

        // 即使封存與草稿 ID 刻意傳入 visibleChatIDs，也必須當對不到（不掛到底下、不加前綴）
        let forcedVisiblePartition = PetProgressStateMachine.partition(
            tasks: [tArchived, tDraft],
            store: store,
            activity: activity,
            visibleChatIDs: [archivedChat.id, draftChat.id]
        )
        XCTAssertTrue(forcedVisiblePartition.attachedByChat.isEmpty)
        XCTAssertEqual(forcedVisiblePartition.sectionItems.map(\.id), ["t-arc", "t-drf"])
        XCTAssertTrue(forcedVisiblePartition.sectionItems.allSatisfy { $0.ownerChatTitle == nil })

        // 若目前沒有選中聊天室（selected == nil），不應把任務藏到未渲染的樹裡，而是落入長任務區並帶前綴
        store.selected = nil
        let noSelectionPartition = PetProgressStateMachine.partition(
            tasks: [tVisible],
            store: store,
            activity: activity
        )
        XCTAssertTrue(noSelectionPartition.attachedByChat.isEmpty)
        XCTAssertEqual(noSelectionPartition.sectionItems.map(\.id), ["t-vis"])
        XCTAssertEqual(noSelectionPartition.sectionItems[0].ownerChatTitle, "目前視窗格")
    }

    // MARK: - 右欄只列目前總指揮的長任務（截圖回報）

    /// 兩個總指揮：工具（底下還有子區）、codenv。目前選「工具」的總指揮格。
    private struct TwoCommanders {
        let store: Store
        let activity: SessionActivity
        let toolChief: Conversation
        let codeChief: Conversation
        let tasks: [PetProgressTask]
    }

    private func makeTwoCommanders() throws -> TwoCommanders {
        let (store, project, tools) = try makeIsolatedStore()
        let activity = SessionActivity()
        let code = ConvGroup(name: "codenv")
        var area = ConvGroup(name: "工具子區")
        area.parentID = tools.id
        store.groups = [tools, code, area]
        func chat(_ title: String, _ group: UUID) -> Conversation {
            var c = Conversation(projectID: project.id, title: title)
            c.groupID = group
            return c
        }
        let toolChief = chat("工具", tools.id), toolHidden = chat("電池", tools.id)
        let toolArea = chat("子區格", area.id), toolDetached = chat("分離格", tools.id)
        let codeChief = chat("codenv", code.id)
        var codeArchived = chat("舊施工", code.id)
        codeArchived.manualArchive = true
        var codeDraft = chat("新對話", code.id)
        codeDraft.draft = true
        let chats = [toolChief, toolHidden, toolArea, toolDetached, codeChief, codeArchived, codeDraft]
        store.conversations = chats
        let toolWin = WindowLayout(name: "主", root: .leaf(toolChief.id), focused: toolChief.id)
        let otherWin = WindowLayout(name: "分離", root: .leaf(toolDetached.id), focused: toolDetached.id)
        let codeWin = WindowLayout(name: "主", root: .leaf(codeChief.id), focused: codeChief.id)
        store.sessions = [
            SessionLayout(name: "工具", windows: [toolWin, otherWin], current: toolWin.id, groups: [tools.id], chief: toolChief.id),
            SessionLayout(name: "codenv", windows: [codeWin], current: codeWin.id, groups: [code.id], chief: codeChief.id),
        ]
        store.currentSession = store.sessions[0].id
        store.selected = toolChief.id
        for (i, c) in chats.enumerated() { activity.register(c.id, pid: { Int32(40_001 + i) }) }
        _ = activity.collectScanOwners()
        addTeardownBlock { chats.forEach { activity.unregister($0.id) } }
        let names = ["tool-chief", "tool-hidden", "tool-area", "tool-detached", "code-chief", "code-archived", "code-draft"]
        var tasks = names.enumerated().map { makeTask(id: $1, label: $1, claudePID: Int32(40_001 + $0)) }
        tasks += [makeTask(id: "no-pid", label: "手動"), makeTask(id: "unknown-pid", label: "未知", claudePID: 99_777)]
        return TwoCommanders(store: store, activity: activity, toolChief: toolChief, codeChief: codeChief, tasks: tasks)
    }

    /// 跟 RPWindowsTab.running 同一套算法的「正在跑 (n)」
    private func headerCount(_ p: PetProgressPartition, _ t: TwoCommanders) -> Int {
        let ids = t.store.selected == nil ? [] : RunningActivitySummary.visibleChatIDs(t.store)
        let attachedOnly = RunningPanelHeaderLogic.attachedOnlyIdleChatCount(
            visibleChatIDs: ids, isIdle: { (t.store.status[$0] ?? .idle) == .idle }, runningItems: { t.activity.running($0) },
            hasAttachedLongTask: { !p.attachedTasks(for: $0).isEmpty })
        return RunningPanelHeaderLogic.totalCount(activeChats: 0, attachedOnlyIdleChats: attachedOnly, aggregatedCount: 0, longTaskCount: p.sectionCount)
    }

    func testOtherCommanderTasksAreNeitherListedNorCounted() throws {
        let t = try makeTwoCommanders()
        let foreign = t.tasks.filter { $0.id.hasPrefix("code-") }      // 含封存與草稿
        XCTAssertEqual(foreign.count, 3)
        let p = PetProgressStateMachine.partition(tasks: foreign, store: t.store, activity: t.activity)
        XCTAssertEqual(p.sectionItems.map(\.id), [], "別的總指揮（含它封存、草稿的聊天室）不列")
        XCTAssertTrue(p.attachedByChat.isEmpty)
        XCTAssertEqual(headerCount(p, t), 0, "也不能算進「正在跑 (n)」")
    }

    func testSameCommanderHiddenChatsStayListedWithPrefix() throws {
        let t = try makeTwoCommanders()
        let p = PetProgressStateMachine.partition(tasks: t.tasks, store: t.store, activity: t.activity)
        XCTAssertEqual(p.attachedTasks(for: t.toolChief.id).map(\.id), ["tool-chief"])
        // 同總指揮但不在視窗：一般格、子區的格、開在另一個視窗的格，都留著加前綴
        XCTAssertEqual(p.sectionItems.filter { $0.ownerChatTitle != nil }.map { "\($0.id)=\($0.ownerChatTitle!)" },
                       ["tool-hidden=電池", "tool-area=子區格", "tool-detached=分離格"])
        XCTAssertEqual(headerCount(p, t), 6)       // 掛著的 1 格＋同總指揮 3＋對不到 2
    }

    func testUnmatchedTasksStayListedWithoutPrefix() throws {
        let t = try makeTwoCommanders()
        let p = PetProgressStateMachine.partition(tasks: t.tasks, store: t.store, activity: t.activity)
        let unmatched = p.sectionItems.filter { $0.ownerChatTitle == nil }
        XCTAssertEqual(unmatched.map(\.id), ["no-pid", "unknown-pid"], "對不到聊天室的要留著，不然使用者找不到")
    }

    func testSwitchingCommanderUpdatesListAndCount() throws {
        let t = try makeTwoCommanders()
        func ids() -> [String] {
            let p = PetProgressStateMachine.partition(tasks: t.tasks, store: t.store, activity: t.activity)
            return (p.attachedByChat.values.flatMap { $0 }.map(\.id) + p.sectionItems.map(\.id)).sorted()
        }
        XCTAssertEqual(ids(), ["no-pid", "tool-area", "tool-chief", "tool-detached", "tool-hidden", "unknown-pid"])
        // 右欄觀察 store：換選取一定會發布，畫面才會重算
        var published = 0
        let sink = t.store.objectWillChange.sink { published += 1 }
        defer { sink.cancel() }
        t.store.currentSession = t.store.sessions[1].id
        t.store.selected = t.codeChief.id
        XCTAssertGreaterThan(published, 0)
        // 封存與草稿現在是同一個總指揮：照舊留著、不加前綴
        XCTAssertEqual(ids(), ["code-archived", "code-chief", "code-draft", "no-pid", "unknown-pid"])
        let p = PetProgressStateMachine.partition(tasks: t.tasks, store: t.store, activity: t.activity)
        XCTAssertEqual(p.attachedTasks(for: t.codeChief.id).map(\.id), ["code-chief"])
        XCTAssertTrue(p.sectionItems.allSatisfy { $0.ownerChatTitle == nil })
        XCTAssertEqual(headerCount(p, t), 5)
    }

    func testNoSelectionStillListsEverything() throws {
        let t = try makeTwoCommanders()
        t.store.selected = nil
        let p = PetProgressStateMachine.partition(tasks: t.tasks, store: t.store, activity: t.activity)
        XCTAssertEqual(p.sectionItems.map(\.id), t.tasks.map(\.id))
        XCTAssertEqual(headerCount(p, t), t.tasks.count)
    }

    func testOwnerPrefixFormattingTruncationMultibyteEmojiAnd80CharCap() {
        // 1. 剛好 12 字（中文）：不截斷
        let exact12 = "一二三四五六七八九十甲乙"
        XCTAssertEqual(exact12.count, 12)
        XCTAssertEqual(PetProgressStateMachine.formatOwnerPrefix(exact12), exact12)
        XCTAssertEqual(
            PetProgressStateMachine.formatDisplayLabel(taskLabel: "模型評測", fallbackID: "j1", ownerChatTitle: exact12),
            "一二三四五六七八九十甲乙 · 模型評測"
        )

        // 2. 超過 12 字（13 字中文）：截成 11 字 + "…"（總長 12 字）
        let over13 = "一二三四五六七八九十甲乙丙"
        XCTAssertEqual(over13.count, 13)
        let truncChinese = PetProgressStateMachine.formatOwnerPrefix(over13)
        XCTAssertEqual(truncChinese, "一二三四五六七八九十甲…")
        XCTAssertEqual(truncChinese?.count, 12)

        // 3. 多位元組中文 + 單碼 emoji + ZWJ 複合 emoji + 膚色修飾符：截斷後字元邊界完整、UTF-8 合法
        let emojiTitle = "研究🚀👨‍👩‍👧‍👦👍🏽進度追蹤工作站超長名稱"
        let truncEmoji = PetProgressStateMachine.formatOwnerPrefix(emojiTitle)
        XCTAssertEqual(truncEmoji, "研究🚀👨‍👩‍👧‍👦👍🏽進度追蹤工作…")
        XCTAssertEqual(truncEmoji?.count, 12)
        XCTAssertNotNil(truncEmoji?.data(using: .utf8))

        // 4. 含換行與控制字元的前綴先清理再截斷；純空白前綴不加 " · "
        XCTAssertEqual(
            PetProgressStateMachine.formatDisplayLabel(taskLabel: "讀文", fallbackID: "j2", ownerChatTitle: "  範例\n總指揮\t "),
            "範例 總指揮 · 讀文"
        )
        XCTAssertEqual(
            PetProgressStateMachine.formatDisplayLabel(taskLabel: "讀文", fallbackID: "j2", ownerChatTitle: " \n\t "),
            "讀文"
        )

        // 5. 整條標籤含前綴仍受第 1 期的 80 字限制
        let longLabel = String(repeating: "測", count: 78) + "🚀👨‍👩‍👧‍👦"
        let combined = PetProgressStateMachine.formatDisplayLabel(
            taskLabel: longLabel,
            fallbackID: "j3",
            ownerChatTitle: "超長聊天室名稱超過十二個字的範例"
        )
        XCTAssertEqual(combined.count, PetProgressStateMachine.maxLabelLength)
        XCTAssertTrue(combined.hasPrefix("超長聊天室名稱超過十二… · "))
        XCTAssertNotNil(combined.data(using: .utf8))
    }

    // MARK: - 3. cleanText 對照 main（2add31db）逐字元一致性測試

    func testCleanTextMatchesMain2add31dbExactlyForNonZWJAndPreservesZWJEmoji() {
        let nonZWJSamples: [(name: String, input: String)] = [
            ("ascii-controls", "  \u{0000}模型\u{0007}評測\u{0008}\u{001B}[31m紅字\u{001F}\u{007F}  "),
            ("c1-controls", "前\u{0085}中\u{009F}後"),
            ("newlines-and-tabs", "\t第一行\n第二行\r第三行\r\n第四行\u{000B}\u{000C}\u{2028}段落\u{2029}結尾\t"),
            ("fullwidth-space", "\u{3000}範例\u{3000}總指揮\u{3000}"),
            ("unicode-spaces", "甲\u{00A0}乙\u{2000}丙\u{2002}丁\u{2003}戊\u{2009}己\u{200A}庚\u{202F}辛\u{205F}壬"),
            ("zero-width-non-zwj-zwsp", "文\u{200B}庫\u{200B}讀文"),
            ("zero-width-non-zwj-zwnj", "測\u{200C}試\u{200C}標籤"),
            ("zero-width-non-zwj-bom", "\u{FEFF}開頭BOM\u{FEFF}中間BOM\u{FEFF}"),
            ("zero-width-non-zwj-bidi-and-shy", "左\u{200E}右\u{200F}反轉\u{202E}軟連字\u{00AD}尾"),
            ("multibyte-chinese-and-non-zwj-emoji", "  繁體中文🚀👍🏽❤️1️⃣模型評測  "),
            ("all-zero-width-non-zwj", "\u{200B}\u{200C}\u{FEFF}\u{200E}\u{200F}"),
            ("empty-and-whitespace", "   \n\t\r\u{3000}  "),
        ]

        for (name, input) in nonZWJSamples {
            let actual = PetProgressStateMachine.cleanText(input)
            let expected = Self.main2add31dbCleanText(input)
            XCTAssertEqual(actual, expected, "非 ZWJ 樣本 [\(name)] 與 main 2add31db 結果不一致")
            XCTAssertEqual(
                Array(actual.unicodeScalars),
                Array(expected.unicodeScalars),
                "非 ZWJ 樣本 [\(name)] Unicode scalar 序列與 main 2add31db 不一致"
            )
        }

        // ZWJ（U+200D）序列保留完整 emoji，且同字串內的非 ZWJ 零寬字元與控制字元仍照舊清掉
        let zwjInput = "  \u{200B}家👨‍👩‍👧‍👦\u{202E}工程👩‍💻\n彩虹🏳️‍🌈\t "
        let mainResult = Self.main2add31dbCleanText(zwjInput)
        let newResult = PetProgressStateMachine.cleanText(zwjInput)
        XCTAssertNotEqual(mainResult, newResult, "含 ZWJ emoji 時新實作應保留 ZWJ，與 main 舊版不同")
        XCTAssertEqual(newResult, "家👨‍👩‍👧‍👦 工程👩‍💻 彩虹🏳️‍🌈")
        XCTAssertFalse(newResult.unicodeScalars.contains(UnicodeScalar(0x200B)!))
        XCTAssertFalse(newResult.unicodeScalars.contains(UnicodeScalar(0x202E)!))
        XCTAssertTrue(newResult.unicodeScalars.contains(UnicodeScalar(0x200D)!))
    }

    // MARK: - 4. 標題 n 與畫面列數一致（RunningPanelHeaderLogic + ActivityBlock.liveChatIDs）

    func testHeaderCountDoesNotDoubleCountAttachedLongTasksAndMatchesVisibleRows() {
        let now = Date()
        let chatBusy = UUID()
        let chatWatchOnly = UUID()
        let chatPureIdle = UUID()
        let chatOtherHidden = UUID()

        let watchItem = RunningItem(
            id: "w-1",
            text: "監看進度",
            since: now,
            background: true,
            kind: "bash",
            command: "pet-progress watch m1 --total 100"
        )
        let normalItem = RunningItem(
            id: "b-1",
            text: "python3 eval.py",
            since: now,
            background: true,
            kind: "bash",
            command: "python3 eval.py"
        )

        // 情境 A：聊天室正在忙 + 1 筆長任務掛在它底下（長任務區 0 筆）→ n 必須是 1，不可重算為 2
        do {
            let task = makeTask(id: "t-busy", label: "建索引", claudePID: 1001)
            let partition = PetProgressStateMachine.partition(
                tasks: [task],
                visibleChatIDs: [chatBusy],
                resolveOwner: { $0 == 1001 ? PetProgressOwnerInfo(conversationID: chatBusy, chatTitle: "主格") : nil }
            )
            XCTAssertEqual(partition.attachedTasks(for: chatBusy).count, 1)
            XCTAssertEqual(partition.sectionCount, 0)

            let live = ActivityBlock.liveChatIDs(
                visibleChatIDs: [chatBusy],
                showsLongTasks: true,
                isIdle: { _ in false },
                runningItems: { _ in [] },
                attachedLongTasks: { partition.attachedTasks(for: $0) }
            )
            let n = RunningPanelHeaderLogic.totalCount(
                activeChats: 1,
                hiddenWatchOnlyChats: RunningPanelHeaderLogic.hiddenWatchOnlyChatCount(
                    visibleChatIDs: [chatBusy],
                    isIdle: { _ in false },
                    runningItems: { _ in [] },
                    hasAttachedLongTask: { !partition.attachedTasks(for: $0).isEmpty }
                ),
                attachedOnlyIdleChats: RunningPanelHeaderLogic.attachedOnlyIdleChatCount(
                    visibleChatIDs: [chatBusy],
                    isIdle: { _ in false },
                    runningItems: { _ in [] },
                    hasAttachedLongTask: { !partition.attachedTasks(for: $0).isEmpty }
                ),
                aggregatedCount: 0,
                longTaskCount: partition.sectionCount
            )
            XCTAssertEqual(live, [chatBusy])
            XCTAssertEqual(n, 1)
            XCTAssertEqual(n, live.count + partition.sectionCount)
        }

        // 情境 B：聊天室已閒置、原本只有被隱藏的 watch，但有長任務掛在它底下 → 格仍可見、n = 1 且自動展開
        do {
            let task = makeTask(id: "t-watch", label: "讀文進度", claudePID: 1002)
            let partition = PetProgressStateMachine.partition(
                tasks: [task],
                visibleChatIDs: [chatWatchOnly],
                resolveOwner: { $0 == 1002 ? PetProgressOwnerInfo(conversationID: chatWatchOnly, chatTitle: "讀文格") : nil }
            )
            let live = ActivityBlock.liveChatIDs(
                visibleChatIDs: [chatWatchOnly],
                showsLongTasks: true,
                isIdle: { _ in true },
                runningItems: { _ in [watchItem] },
                attachedLongTasks: { partition.attachedTasks(for: $0) }
            )
            let hiddenWatch = RunningPanelHeaderLogic.hiddenWatchOnlyChatCount(
                visibleChatIDs: [chatWatchOnly],
                isIdle: { _ in true },
                runningItems: { _ in [watchItem] },
                hasAttachedLongTask: { !partition.attachedTasks(for: $0).isEmpty }
            )
            let attachedOnlyIdle = RunningPanelHeaderLogic.attachedOnlyIdleChatCount(
                visibleChatIDs: [chatWatchOnly],
                isIdle: { _ in true },
                runningItems: { _ in [watchItem] },
                hasAttachedLongTask: { !partition.attachedTasks(for: $0).isEmpty }
            )
            let n = RunningPanelHeaderLogic.totalCount(
                activeChats: 1,
                hiddenWatchOnlyChats: hiddenWatch,
                attachedOnlyIdleChats: attachedOnlyIdle,
                aggregatedCount: 0,
                longTaskCount: partition.sectionCount
            )
            XCTAssertEqual(live, [chatWatchOnly])
            XCTAssertEqual(hiddenWatch, 0)
            XCTAssertEqual(attachedOnlyIdle, 0)
            XCTAssertEqual(n, 1)
            XCTAssertTrue(RunningPanelHeaderLogic.isExpanded(userOverride: nil, totalCount: n))
        }

        // 情境 C：聊天室已閒置且無任何 RunningItem（純 pet-progress start），掛到它底下 → 格可見、n = 1 且自動展開
        do {
            let task = makeTask(id: "t-idle", label: "純開始任務", claudePID: 1003, total: nil, done: nil, eta: 300)
            let partition = PetProgressStateMachine.partition(
                tasks: [task],
                visibleChatIDs: [chatPureIdle],
                resolveOwner: { $0 == 1003 ? PetProgressOwnerInfo(conversationID: chatPureIdle, chatTitle: "空閒格") : nil }
            )
            let live = ActivityBlock.liveChatIDs(
                visibleChatIDs: [chatPureIdle],
                showsLongTasks: true,
                isIdle: { _ in true },
                runningItems: { _ in [] },
                attachedLongTasks: { partition.attachedTasks(for: $0) }
            )
            let attachedOnlyIdle = RunningPanelHeaderLogic.attachedOnlyIdleChatCount(
                visibleChatIDs: [chatPureIdle],
                isIdle: { _ in true },
                runningItems: { _ in [] },
                hasAttachedLongTask: { !partition.attachedTasks(for: $0).isEmpty }
            )
            let n = RunningPanelHeaderLogic.totalCount(
                activeChats: 0,
                hiddenWatchOnlyChats: 0,
                attachedOnlyIdleChats: attachedOnlyIdle,
                aggregatedCount: 0,
                longTaskCount: partition.sectionCount
            )
            XCTAssertEqual(live, [chatPureIdle])
            XCTAssertEqual(attachedOnlyIdle, 1)
            XCTAssertEqual(n, 1)
            XCTAssertTrue(RunningPanelHeaderLogic.isExpanded(userOverride: nil, totalCount: n))

            // 用量欄模式（showsLongTasks == false）：不掛長任務、不計 attachedOnlyIdle
            XCTAssertTrue(
                ActivityBlock.liveChatIDs(
                    visibleChatIDs: [chatPureIdle],
                    showsLongTasks: false,
                    isIdle: { _ in true },
                    runningItems: { _ in [] },
                    attachedLongTasks: { partition.attachedTasks(for: $0) }
                ).isEmpty
            )
            XCTAssertEqual(
                RunningPanelHeaderLogic.attachedOnlyIdleChatCount(
                    visibleChatIDs: [chatPureIdle],
                    showsLongTasks: false,
                    isIdle: { _ in true },
                    runningItems: { _ in [] },
                    hasAttachedLongTask: { !partition.attachedTasks(for: $0).isEmpty }
                ),
                0
            )
        }

        // 情境 D：窮舉 12 種合法 (busy, hasRaw, hasVis, hasAtt) 狀態組合，驗證標題計數與 liveChatIDs 恆等
        for busy in [false, true] {
            for hasRaw in [false, true] {
                for hasVis in [false, true] {
                    if hasVis && !hasRaw { continue }
                    for hasAtt in [false, true] {
                        let id = UUID()
                        let items: [RunningItem]
                        if !hasRaw {
                            items = []
                        } else if hasVis {
                            items = [watchItem, normalItem]
                        } else {
                            items = [watchItem]
                        }
                        let attached = hasAtt ? [makeTask(id: "t", label: "任務", claudePID: 7)] : []
                        let activeChats = (busy || !items.isEmpty) ? 1 : 0
                        let hiddenWatch = RunningPanelHeaderLogic.hiddenWatchOnlyChatCount(
                            visibleChatIDs: [id],
                            isIdle: { _ in !busy },
                            runningItems: { _ in items },
                            hasAttachedLongTask: { _ in hasAtt }
                        )
                        let attachedIdle = RunningPanelHeaderLogic.attachedOnlyIdleChatCount(
                            visibleChatIDs: [id],
                            isIdle: { _ in !busy },
                            runningItems: { _ in items },
                            hasAttachedLongTask: { _ in hasAtt }
                        )
                        let n = RunningPanelHeaderLogic.totalCount(
                            activeChats: activeChats,
                            hiddenWatchOnlyChats: hiddenWatch,
                            attachedOnlyIdleChats: attachedIdle,
                            aggregatedCount: 0,
                            longTaskCount: 0
                        )
                        let live = ActivityBlock.liveChatIDs(
                            visibleChatIDs: [id],
                            showsLongTasks: true,
                            isIdle: { _ in !busy },
                            runningItems: { _ in items },
                            attachedLongTasks: { _ in attached }
                        )
                        XCTAssertEqual(
                            n,
                            live.count,
                            "狀態 (busy=\(busy), hasRaw=\(hasRaw), hasVis=\(hasVis), hasAtt=\(hasAtt)) 計數不一致"
                        )
                    }
                }
            }
        }

        // 情境 E：混合可見掛載（2 筆掛同格）+ 不可見（1 筆帶前綴）+ 無歸屬（1 筆）+ aggregated（1 筆）→ n = 1 + 1 + 2 = 4
        do {
            let tasks = [
                makeTask(id: "a1", label: "任務一", claudePID: 2001),
                makeTask(id: "a2", label: "任務二", claudePID: 2001),
                makeTask(id: "s1", label: "他格任務", claudePID: 2002),
                makeTask(id: "s2", label: "手動任務", claudePID: nil),
            ]
            let partition = PetProgressStateMachine.partition(
                tasks: tasks,
                visibleChatIDs: [chatBusy],
                resolveOwner: { pid in
                    if pid == 2001 { return PetProgressOwnerInfo(conversationID: chatBusy, chatTitle: "主格") }
                    if pid == 2002 { return PetProgressOwnerInfo(conversationID: chatOtherHidden, chatTitle: "另一格") }
                    return nil
                }
            )
            XCTAssertEqual(partition.attachedTasks(for: chatBusy).count, 2)
            XCTAssertEqual(partition.sectionCount, 2)
            let n = RunningPanelHeaderLogic.totalCount(
                activeChats: 1,
                hiddenWatchOnlyChats: 0,
                attachedOnlyIdleChats: 0,
                aggregatedCount: 1,
                longTaskCount: partition.sectionCount
            )
            XCTAssertEqual(n, 4)
        }
    }

    func testHeaderCountIdentityWithHiddenWatchNormalBashAndAttachedLongTask() {
        let now = Date()
        let chatID = UUID()
        let watchItem = RunningItem(
            id: "w-mix",
            text: "監看進度",
            since: now,
            background: true,
            kind: "bash",
            command: "pet-progress watch job1 --total 100"
        )
        let normalBash = RunningItem(
            id: "b-mix",
            text: "python3 train.py",
            since: now,
            background: true,
            kind: "bash",
            command: "python3 train.py"
        )
        let task = makeTask(id: "pet-mix", label: "訓練進度", claudePID: 7001)
        let partition = PetProgressStateMachine.partition(
            tasks: [task],
            visibleChatIDs: [chatID],
            resolveOwner: { $0 == 7001 ? PetProgressOwnerInfo(conversationID: chatID, chatTitle: "訓練格") : nil }
        )

        // 驗證 watch 被隱藏、非 watch 背景 Bash 與對應 pet 列並存
        let visibleItems = ActivityBlock.displayRunningItems([watchItem, normalBash], showsLongTasks: true)
        XCTAssertEqual(visibleItems.map(\.id), ["b-mix"])
        XCTAssertEqual(partition.attachedTasks(for: chatID).map(\.id), ["pet-mix"])
        XCTAssertEqual(partition.sectionCount, 0)

        for isIdle in [true, false] {
            let live = ActivityBlock.liveChatIDs(
                visibleChatIDs: [chatID],
                showsLongTasks: true,
                isIdle: { _ in isIdle },
                runningItems: { _ in [watchItem, normalBash] },
                attachedLongTasks: { partition.attachedTasks(for: $0) }
            )
            let hiddenWatch = RunningPanelHeaderLogic.hiddenWatchOnlyChatCount(
                visibleChatIDs: [chatID],
                isIdle: { _ in isIdle },
                runningItems: { _ in [watchItem, normalBash] },
                hasAttachedLongTask: { !partition.attachedTasks(for: $0).isEmpty }
            )
            let attachedIdle = RunningPanelHeaderLogic.attachedOnlyIdleChatCount(
                visibleChatIDs: [chatID],
                isIdle: { _ in isIdle },
                runningItems: { _ in [watchItem, normalBash] },
                hasAttachedLongTask: { !partition.attachedTasks(for: $0).isEmpty }
            )
            let n = RunningPanelHeaderLogic.totalCount(
                activeChats: 1,
                hiddenWatchOnlyChats: hiddenWatch,
                attachedOnlyIdleChats: attachedIdle,
                aggregatedCount: 0,
                longTaskCount: partition.sectionCount
            )
            XCTAssertEqual(live, [chatID])
            XCTAssertEqual(hiddenWatch, 0)
            XCTAssertEqual(attachedIdle, 0)
            XCTAssertEqual(n, live.count + partition.sectionCount, "isIdle=\(isIdle) 時標題 n 須與實際可見列數一致")
            XCTAssertEqual(n, 1)
        }
    }

    func testHeaderCountIdentityWithTwoLongTasksOwnedBySameChat() {
        let chatID = UUID()
        let t1 = makeTask(id: "same-1", label: "第一批", claudePID: 8001)
        let t2 = makeTask(id: "same-2", label: "第二批", claudePID: 8001)

        // 1. 該格可見且閒置、無 RunningItem：兩筆長任務掛在同一格底下，格算 1，長任務區 0 → n = 1
        let visiblePartition = PetProgressStateMachine.partition(
            tasks: [t1, t2],
            visibleChatIDs: [chatID],
            resolveOwner: { $0 == 8001 ? PetProgressOwnerInfo(conversationID: chatID, chatTitle: "範例總指揮") : nil }
        )
        XCTAssertEqual(visiblePartition.attachedTasks(for: chatID).map(\.id), ["same-1", "same-2"])
        XCTAssertEqual(visiblePartition.sectionCount, 0)

        for isIdle in [true, false] {
            let live = ActivityBlock.liveChatIDs(
                visibleChatIDs: [chatID],
                showsLongTasks: true,
                isIdle: { _ in isIdle },
                runningItems: { _ in [] },
                attachedLongTasks: { visiblePartition.attachedTasks(for: $0) }
            )
            let attachedIdle = RunningPanelHeaderLogic.attachedOnlyIdleChatCount(
                visibleChatIDs: [chatID],
                isIdle: { _ in isIdle },
                runningItems: { _ in [] },
                hasAttachedLongTask: { !visiblePartition.attachedTasks(for: $0).isEmpty }
            )
            let activeChats = isIdle ? 0 : 1
            let n = RunningPanelHeaderLogic.totalCount(
                activeChats: activeChats,
                hiddenWatchOnlyChats: 0,
                attachedOnlyIdleChats: attachedIdle,
                aggregatedCount: 0,
                longTaskCount: visiblePartition.sectionCount
            )
            XCTAssertEqual(live, [chatID])
            XCTAssertEqual(attachedIdle, isIdle ? 1 : 0)
            XCTAssertEqual(n, 1)
            XCTAssertEqual(n, live.count + visiblePartition.sectionCount)
        }

        // 2. 該格不可見：兩筆長任務都留在長任務區（各自帶前綴），n = 2
        let hiddenPartition = PetProgressStateMachine.partition(
            tasks: [t1, t2],
            visibleChatIDs: [],
            resolveOwner: { $0 == 8001 ? PetProgressOwnerInfo(conversationID: chatID, chatTitle: "範例總指揮") : nil }
        )
        XCTAssertTrue(hiddenPartition.attachedByChat.isEmpty)
        XCTAssertEqual(hiddenPartition.sectionItems.map(\.id), ["same-1", "same-2"])
        XCTAssertEqual(hiddenPartition.sectionItems.compactMap(\.ownerChatTitle), ["範例總指揮", "範例總指揮"])
        let nHidden = RunningPanelHeaderLogic.totalCount(
            activeChats: 0,
            hiddenWatchOnlyChats: 0,
            attachedOnlyIdleChats: 0,
            aggregatedCount: 0,
            longTaskCount: hiddenPartition.sectionCount
        )
        XCTAssertEqual(nHidden, 2)
    }

    func testHeaderCountIdentityAcrossRedrawTransitionFromVisibleToInvisible() throws {
        let (store, project, group) = try makeIsolatedStore()
        let activity = SessionActivity()

        var chatA = Conversation(projectID: project.id, title: "範例總指揮")
        chatA.groupID = group.id
        var chatB = Conversation(projectID: project.id, title: "另一聊天室")
        chatB.groupID = group.id
        store.conversations = [chatA, chatB]

        let winA = WindowLayout(name: "視窗A", root: .leaf(chatA.id), focused: chatA.id)
        let session = SessionLayout(name: "主分頁", windows: [winA], current: winA.id, groups: [group.id], chief: chatA.id)
        store.sessions = [session]
        store.currentSession = session.id
        store.selected = chatA.id

        addTeardownBlock {
            activity.unregister(chatA.id)
            activity.unregister(chatB.id)
        }

        var pidA: Int32? = 91_001
        activity.register(chatA.id, pid: { pidA })
        _ = activity.collectScanOwners()

        let tasks = [
            makeTask(id: "tr-1", label: "Muse 讀文", claudePID: 91_001),
            makeTask(id: "tr-2", label: "索引重建", claudePID: 91_001),
        ]

        // 第一次重繪：chatA 在可見視窗、閒置無 RunningItem → 兩筆掛在 chatA 底下、長任務區 0 筆、n = 1
        let ids1 = RunningActivitySummary.visibleChatIDs(store)
        XCTAssertEqual(ids1, [chatA.id])
        let p1 = PetProgressStateMachine.partition(tasks: tasks, store: store, activity: activity, visibleChatIDs: ids1)
        let live1 = ActivityBlock.liveChatIDs(
            visibleChatIDs: ids1,
            showsLongTasks: true,
            isIdle: { (store.status[$0] ?? .idle) == .idle },
            runningItems: { activity.running($0) },
            attachedLongTasks: { p1.attachedTasks(for: $0) }
        )
        let n1 = RunningPanelHeaderLogic.totalCount(
            activeChats: RunningActivitySummary.activeChatCount(ids1, store: store),
            hiddenWatchOnlyChats: RunningPanelHeaderLogic.hiddenWatchOnlyChatCount(
                visibleChatIDs: ids1,
                isIdle: { (store.status[$0] ?? .idle) == .idle },
                runningItems: { activity.running($0) },
                hasAttachedLongTask: { !p1.attachedTasks(for: $0).isEmpty }
            ),
            attachedOnlyIdleChats: RunningPanelHeaderLogic.attachedOnlyIdleChatCount(
                visibleChatIDs: ids1,
                isIdle: { (store.status[$0] ?? .idle) == .idle },
                runningItems: { activity.running($0) },
                hasAttachedLongTask: { !p1.attachedTasks(for: $0).isEmpty }
            ),
            aggregatedCount: 0,
            longTaskCount: p1.sectionCount
        )
        XCTAssertEqual(p1.attachedTasks(for: chatA.id).map(\.id), ["tr-1", "tr-2"])
        XCTAssertEqual(p1.sectionCount, 0)
        XCTAssertEqual(live1, [chatA.id])
        XCTAssertEqual(n1, 1)
        XCTAssertEqual(n1, live1.count + p1.sectionCount)

        // 同一格忙碌中（真實 RunningActivitySummary.activeChatCount == 1）：attachedOnlyIdle 變 0，n 仍為 1
        store.status[chatA.id] = .working
        let activeWorking = RunningActivitySummary.activeChatCount(ids1, store: store)
        let attachedIdleWorking = RunningPanelHeaderLogic.attachedOnlyIdleChatCount(
            visibleChatIDs: ids1, isIdle: { (store.status[$0] ?? .idle) == .idle },
            runningItems: { activity.running($0) }, hasAttachedLongTask: { !p1.attachedTasks(for: $0).isEmpty }
        )
        XCTAssertEqual(activeWorking, 1)
        XCTAssertEqual(RunningPanelHeaderLogic.totalCount(activeChats: activeWorking, hiddenWatchOnlyChats: 0, attachedOnlyIdleChats: attachedIdleWorking, aggregatedCount: 0, longTaskCount: p1.sectionCount), live1.count + p1.sectionCount)
        store.status[chatA.id] = .idle

        // 兩次重繪之間：使用者切到 chatB（chatA 窗格 unregister 且離開 visibleChatIDs，lastClaudePIDs 保留）
        pidA = nil
        activity.unregister(chatA.id)
        activity.register(chatB.id, pid: { 92_002 })
        let winB = WindowLayout(name: "視窗B", root: .leaf(chatB.id), focused: chatB.id)
        store.sessions[0].windows = [winB]
        store.sessions[0].current = winB.id
        store.selected = chatB.id

        // 第二次重繪：chatA 不在可見清單，兩筆任務平滑轉入長任務區並帶「範例總指揮 · 」前綴，live = 0，n = 2
        let ids2 = RunningActivitySummary.visibleChatIDs(store)
        XCTAssertEqual(ids2, [chatB.id])
        let p2 = PetProgressStateMachine.partition(tasks: tasks, store: store, activity: activity, visibleChatIDs: ids2)
        let live2 = ActivityBlock.liveChatIDs(
            visibleChatIDs: ids2,
            showsLongTasks: true,
            isIdle: { (store.status[$0] ?? .idle) == .idle },
            runningItems: { activity.running($0) },
            attachedLongTasks: { p2.attachedTasks(for: $0) }
        )
        let n2 = RunningPanelHeaderLogic.totalCount(
            activeChats: RunningActivitySummary.activeChatCount(ids2, store: store),
            hiddenWatchOnlyChats: RunningPanelHeaderLogic.hiddenWatchOnlyChatCount(
                visibleChatIDs: ids2,
                isIdle: { (store.status[$0] ?? .idle) == .idle },
                runningItems: { activity.running($0) },
                hasAttachedLongTask: { !p2.attachedTasks(for: $0).isEmpty }
            ),
            attachedOnlyIdleChats: RunningPanelHeaderLogic.attachedOnlyIdleChatCount(
                visibleChatIDs: ids2,
                isIdle: { (store.status[$0] ?? .idle) == .idle },
                runningItems: { activity.running($0) },
                hasAttachedLongTask: { !p2.attachedTasks(for: $0).isEmpty }
            ),
            aggregatedCount: 0,
            longTaskCount: p2.sectionCount
        )
        XCTAssertTrue(p2.attachedByChat.isEmpty)
        XCTAssertEqual(p2.sectionItems.map(\.id), ["tr-1", "tr-2"])
        XCTAssertEqual(p2.sectionItems.compactMap(\.ownerChatTitle), ["範例總指揮", "範例總指揮"])
        XCTAssertTrue(live2.isEmpty)
        XCTAssertEqual(n2, 2)
        XCTAssertEqual(n2, live2.count + p2.sectionCount)
        XCTAssertEqual(
            PetProgressStateMachine.displaySnapshot(for: p2.sectionItems[0].task, nowMono: 120, ownerChatTitle: p2.sectionItems[0].ownerChatTitle).label,
            "範例總指揮 · Muse 讀文"
        )
    }

    // MARK: - 5. 歧義標記修正與 .watchOnlyAmbiguous 下游安全性驗證

    func testRepeatedRestartOfSameDescriptionWatchRemainsHidden() {
        let activity = SessionActivity()
        let convID = UUID()

        // 模擬 muse-resume 反覆重啟同描述的 pet-progress watch（指令參數每次略有不同）
        let watchCmds = [
            "pet-progress watch muse-resume --file /tmp/run1.log --total 6300 --pid 11111 &",
            "pet-progress watch muse-resume --file /tmp/run2.log --total 6300 --pid 22222 &",
            "/usr/local/bin/pet-progress watch muse-resume --file /tmp/run3.log --total 6300 --pid 33333 &",
        ]
        for (idx, cmd) in watchCmds.enumerated() {
            activity.observe([
                "type": "assistant",
                "message": [
                    "content": [[
                        "type": "tool_use",
                        "id": "tu-restart-\(idx)",
                        "name": "Bash",
                        "input": [
                            "command": cmd,
                            "description": "監看 Muse 讀文",
                            "run_in_background": true
                        ]
                    ]]
                ]
            ], conversation: convID, directory: nil)
        }

        activity.observe([
            "type": "system",
            "subtype": "background_tasks_changed",
            "tasks": [[
                "task_id": "task-watch-restarted",
                "task_type": "local_bash",
                "description": "監看 Muse 讀文"
            ]]
        ], conversation: convID, directory: nil)

        let items = activity.running(convID)
        XCTAssertEqual(items.count, 1)
        XCTAssertTrue(PetProgressStateMachine.isHiddenWatchItem(items[0]), "全部候選都是 pet-progress watch 時仍應隱藏")
        XCTAssertTrue(PetProgressStateMachine.visibleRunningItems(items).isEmpty)

        // 無描述（以截斷指令前綴比對）反覆重啟不同參數的 watch，同樣應維持隱藏
        var prefixMap: [String: SessionActivity.BackgroundCommandEntry] = [:]
        let p1 = "pet-progress watch muse-resume --pid 11111 --total 6300"
        let p2 = "pet-progress watch muse-resume --pid 22222 --total 6300"
        SessionActivity.recordBackgroundCommand(p1, forKey: p1, in: &prefixMap)
        SessionActivity.recordBackgroundCommand(p2, forKey: p2, in: &prefixMap)
        let lookedUp = SessionActivity.lookupCommand("pet-progress watch muse-resume…", in: prefixMap)
        XCTAssertNotNil(lookedUp)
        XCTAssertTrue(lookedUp.map(PetProgressStateMachine.isPetProgressWatchCommand) == true)
    }

    func testWatchOnlyAmbiguousCanonicalCommandDoesNotAlterDownstreamBehavior() throws {
        // 1. 隱藏判斷只看 pet-progress watch 前綴
        XCTAssertTrue(PetProgressStateMachine.isPetProgressWatchCommand("pet-progress watch"))
        XCTAssertTrue(PetProgressStateMachine.isPetProgressWatchCommand("/usr/local/bin/pet-progress watch j1 --total 10"))
        XCTAssertFalse(PetProgressStateMachine.isPetProgressWatchCommand("pet-progress start j1 --eta 60"))
        XCTAssertFalse(PetProgressStateMachine.isPetProgressWatchCommand("echo pet-progress watch"))

        // 2. 下游 externalModel 與 server 判斷對規範字串結果與真 watch 指令一致
        XCTAssertNil(SessionActivity.externalModel(in: "pet-progress watch"))
        XCTAssertNil(SessionActivity.externalModel(in: "pet-progress watch j1 --file /tmp/a.log --total 100"))
        XCTAssertFalse(BackgroundShellProgress.isServerCommand("pet-progress watch"))

        // 3. 實際走過 observe：反覆重啟 watch 帶自訂 timeout，且描述故意含外部模型關鍵字「agy」
        let (store, project, _) = try makeIsolatedStore()
        let conv = Conversation(projectID: project.id, title: "測試格")
        store.conversations = [conv]

        let activity = SessionActivity()
        let desc = "agy 監看進度"
        for (idx, pid) in [11_111, 22_222].enumerated() {
            activity.observe([
                "type": "assistant",
                "message": [
                    "content": [[
                        "type": "tool_use",
                        "id": "tu-canon-\(idx)",
                        "name": "Bash",
                        "input": [
                            "command": "pet-progress watch job-canon --pid \(pid) --total 100 &",
                            "description": desc,
                            "timeout": 600_000,
                            "run_in_background": true
                        ]
                    ]]
                ]
            ], conversation: conv.id, directory: nil)
        }

        activity.observe([
            "type": "system",
            "subtype": "background_tasks_changed",
            "tasks": [[
                "task_id": "task-canon-1",
                "task_type": "local_bash",
                "description": desc
            ]]
        ], conversation: conv.id, directory: nil)

        let items = activity.running(conv.id)
        XCTAssertEqual(items.count, 1)
        let item = items[0]
        XCTAssertEqual(item.command, "pet-progress watch")
        XCTAssertTrue(PetProgressStateMachine.isHiddenWatchItem(item))
        // externalModel：拿到規範字串回 nil，不會被描述開頭的 "agy" 誤標外部模型
        XCTAssertNil(item.tag)
        // 事件列顯示：仍顯示原本的描述 text，不會被換成規範字串
        XCTAssertEqual(item.text, desc)
        XCTAssertEqual(RunningActivitySummary.entry(for: item, conversation: conv, store: store).label, desc)
        // consumeTimeout：仍正確消費 tool_use 記下的 600 秒自訂 timeout（不變回預設 30 分）
        XCTAssertEqual(item.timeoutSeconds, 600)
        XCTAssertFalse(item.timeoutIsDefault)
        XCTAssertTrue(BackgroundShellProgress.showsBar(for: item))

        // 4. 無描述時不同完整指令各為 .unique，截斷前綴仍可找回 watch 與 timeout
        let noDescConv = UUID()
        for (idx, pid) in [33_333, 44_444].enumerated() {
            activity.observe([
                "type": "assistant",
                "message": [
                    "content": [[
                        "type": "tool_use",
                        "id": "tu-prefix-\(idx)",
                        "name": "Bash",
                        "input": [
                            "command": "pet-progress watch shared-prefix-job --pid \(pid) --total 50",
                            "timeout": 900_000,
                            "run_in_background": true
                        ]
                    ]]
                ]
            ], conversation: noDescConv, directory: nil)
        }
        activity.observe([
            "type": "system",
            "subtype": "background_tasks_changed",
            "tasks": [[
                "task_id": "task-prefix-1",
                "task_type": "local_bash",
                "description": "pet-progress watch shared-prefix-job…"
            ]]
        ], conversation: noDescConv, directory: nil)

        let prefixItems = activity.running(noDescConv)
        XCTAssertEqual(prefixItems.count, 1)
        XCTAssertEqual(prefixItems[0].command, "pet-progress watch")
        XCTAssertTrue(PetProgressStateMachine.isHiddenWatchItem(prefixItems[0]))
        XCTAssertNil(prefixItems[0].tag)
        XCTAssertEqual(prefixItems[0].text, "pet-progress watch shared-prefix-job…")
        XCTAssertEqual(prefixItems[0].timeoutSeconds, 900)
        XCTAssertFalse(prefixItems[0].timeoutIsDefault)
    }

    func testSameDescriptionWatchMixedWithPythonHidesNeitherRegardlessOfOrder() {
        // 案例 1：先兩次 watch（進入 watchOnlyAmbiguous），再混入一次 python → 必須降級為 ambiguous，兩列都不隱藏
        let activity = SessionActivity()
        let convID = UUID()

        let commands = [
            "pet-progress watch job-a --pid 101 --total 50 &",
            "pet-progress watch job-a --pid 102 --total 50 &",
            "python3 work_pipeline.py --batch 3",
        ]
        for (idx, cmd) in commands.enumerated() {
            activity.observe([
                "type": "assistant",
                "message": [
                    "content": [[
                        "type": "tool_use",
                        "id": "tu-mix-\(idx)",
                        "name": "Bash",
                        "input": [
                            "command": cmd,
                            "description": "背景工作",
                            "run_in_background": true
                        ]
                    ]]
                ]
            ], conversation: convID, directory: nil)
        }

        activity.observe([
            "type": "system",
            "subtype": "background_tasks_changed",
            "tasks": [
                ["task_id": "t-watch", "task_type": "local_bash", "description": "背景工作"],
                ["task_id": "t-py", "task_type": "local_bash", "description": "背景工作"],
            ]
        ], conversation: convID, directory: nil)

        let items = activity.running(convID)
        XCTAssertEqual(items.count, 2)
        for item in items {
            XCTAssertNil(item.command, "混入一般 python 後不可回傳指令：\(item.id)")
            XCTAssertFalse(PetProgressStateMachine.isHiddenWatchItem(item), "混入一般 python 後不可隱藏：\(item.id)")
        }
        XCTAssertEqual(PetProgressStateMachine.visibleRunningItems(items).map(\.id), ["t-watch", "t-py"])

        // 案例 2：python -> watch -> watch（曾混過非 watch 之後再來 watch 也不可恢復隱藏）
        var map: [String: SessionActivity.BackgroundCommandEntry] = [:]
        SessionActivity.recordBackgroundCommand("python3 train.py", forKey: "共名任務", in: &map)
        SessionActivity.recordBackgroundCommand("pet-progress watch j1 --total 10", forKey: "共名任務", in: &map)
        SessionActivity.recordBackgroundCommand("pet-progress watch j2 --total 10", forKey: "共名任務", in: &map)
        XCTAssertEqual(map["共名任務"], .ambiguous)
        XCTAssertNil(SessionActivity.lookupCommand("共名任務", in: map))

        // 案例 3：前綴比對若同時涵蓋 watch 與非 watch（例如 pet-progress watch vs pet-progress start），必須回 nil
        var mixedPrefixMap: [String: SessionActivity.BackgroundCommandEntry] = [:]
        let wCmd = "pet-progress watch shared-job --total 10"
        let sCmd = "pet-progress start shared-job --eta 60"
        SessionActivity.recordBackgroundCommand(wCmd, forKey: wCmd, in: &mixedPrefixMap)
        SessionActivity.recordBackgroundCommand(sCmd, forKey: sCmd, in: &mixedPrefixMap)
        XCTAssertNil(SessionActivity.lookupCommand("pet-progress …", in: mixedPrefixMap))
    }

    func testTruncatedDescriptionPrefixFallbackDoesNotMisclassifyPythonAsWatch() {
        // 1. 直接查 lookupCommand：長描述重啟兩次 watch 形成 .watchOnlyAmbiguous，再以共用前 8 字以上的描述跑 python
        var map: [String: SessionActivity.BackgroundCommandEntry] = [:]
        let watchDesc = "Muse 讀文批次工作 — 監看"
        let pythonDesc = "Muse 讀文批次工作 — 跑主程式"
        SessionActivity.recordBackgroundCommand("pet-progress watch muse --pid 1001 --total 100 &", forKey: watchDesc, in: &map)
        SessionActivity.recordBackgroundCommand("pet-progress watch muse --pid 1002 --total 100 &", forKey: watchDesc, in: &map)
        SessionActivity.recordBackgroundCommand("python3 muse_pipeline.py", forKey: pythonDesc, in: &map)
        XCTAssertEqual(map[watchDesc], .watchOnlyAmbiguous)
        XCTAssertEqual(map[pythonDesc], .unique("python3 muse_pipeline.py"))

        // 截斷描述導致精確比對落空進前綴迴圈：.unique 也須比對描述鍵，因命中非 watch 候選必須回 nil
        XCTAssertNil(
            SessionActivity.lookupCommand("Muse 讀文批次工作…", in: map),
            "共用描述前綴同時涵蓋 .watchOnlyAmbiguous 與 .unique(python) 時必須回 nil，不可誤判為 watch"
        )
        // 換行／連續空白被背景清單攤平導致 m[desc] 沒中時同理
        var flatMap: [String: SessionActivity.BackgroundCommandEntry] = [:]
        SessionActivity.recordBackgroundCommand("pet-progress watch muse --pid 1001 --total 100 &", forKey: "Muse 讀文批次工作\n—  監看", in: &flatMap)
        SessionActivity.recordBackgroundCommand("pet-progress watch muse --pid 1002 --total 100 &", forKey: "Muse 讀文批次工作\n—  監看", in: &flatMap)
        SessionActivity.recordBackgroundCommand("python3 muse_pipeline.py", forKey: "Muse 讀文批次工作\n—  跑主程式", in: &flatMap)
        XCTAssertNil(SessionActivity.lookupCommand("Muse 讀文批次工作 —", in: flatMap))

        // 2. 端到端 observe：背景清單把兩個任務的描述截斷成共用前綴時，兩列都不隱藏
        let activity = SessionActivity()
        let convID = UUID()
        let launches: [(id: String, desc: String, cmd: String)] = [
            ("tu-w1", watchDesc, "pet-progress watch muse --pid 2001 --total 100 &"),
            ("tu-w2", watchDesc, "pet-progress watch muse --pid 2002 --total 100 &"),
            ("tu-py", pythonDesc, "python3 muse_pipeline.py"),
        ]
        for l in launches {
            activity.observe([
                "type": "assistant",
                "message": [
                    "content": [[
                        "type": "tool_use",
                        "id": l.id,
                        "name": "Bash",
                        "input": [
                            "command": l.cmd,
                            "description": l.desc,
                            "run_in_background": true
                        ]
                    ]]
                ]
            ], conversation: convID, directory: nil)
        }
        activity.observe([
            "type": "system",
            "subtype": "background_tasks_changed",
            "tasks": [
                ["task_id": "t-watch", "task_type": "local_bash", "description": "Muse 讀文批次工作…"],
                ["task_id": "t-py", "task_type": "local_bash", "description": "Muse 讀文批次工作…"],
            ]
        ], conversation: convID, directory: nil)

        let items = activity.running(convID)
        XCTAssertEqual(items.count, 2)
        for item in items {
            XCTAssertNil(item.command, "截斷描述命中 watch 與 python 混合候選時不可回傳指令：\(item.id)")
            XCTAssertFalse(PetProgressStateMachine.isHiddenWatchItem(item), "不可誤藏一般 python 工作：\(item.id)")
        }
        XCTAssertEqual(PetProgressStateMachine.visibleRunningItems(items).map(\.id), ["t-watch", "t-py"])
    }

    func testWatchOnlyAmbiguousWithTruncatedDescriptionRemainsVisible() {
        var map: [String: SessionActivity.BackgroundCommandEntry] = [:]
        let watchDesc = "Muse 讀文批次工作 — 監看"
        SessionActivity.recordBackgroundCommand("pet-progress watch muse --pid 3001 --total 100 &", forKey: watchDesc, in: &map)
        SessionActivity.recordBackgroundCommand("pet-progress watch muse --pid 3002 --total 100 &", forKey: watchDesc, in: &map)
        XCTAssertEqual(map[watchDesc], .watchOnlyAmbiguous)

        // 截斷描述也可能來自未登記的前景工作。
        XCTAssertNil(SessionActivity.lookupCommand("Muse 讀文批次工作…", in: map))

        // 背景清單只有截斷描述時，即使表內全是 watch 也保留該列。
        let activity = SessionActivity()
        let convID = UUID()
        for (idx, pid) in [3001, 3002].enumerated() {
            activity.observe([
                "type": "assistant",
                "message": [
                    "content": [[
                        "type": "tool_use",
                        "id": "tu-pure-w-\(idx)",
                        "name": "Bash",
                        "input": [
                            "command": "pet-progress watch muse --pid \(pid) --total 100 &",
                            "description": watchDesc,
                            "run_in_background": true
                        ]
                    ]]
                ]
            ], conversation: convID, directory: nil)
        }
        activity.observe([
            "type": "system",
            "subtype": "background_tasks_changed",
            "tasks": [[
                "task_id": "t-pure-watch",
                "task_type": "local_bash",
                "description": "Muse 讀文批次工作…"
            ]]
        ], conversation: convID, directory: nil)

        let items = activity.running(convID)
        XCTAssertEqual(items.count, 1)
        XCTAssertNil(items[0].command)
        XCTAssertFalse(PetProgressStateMachine.isHiddenWatchItem(items[0]))
        XCTAssertEqual(PetProgressStateMachine.visibleRunningItems(items).map(\.id), ["t-pure-watch"])
    }

    func testCtrlBCommandSharingRestartedWatchDescriptionPrefixRemainsVisible() {
        let command = "python3 batch.py"
        let watchDesc = command + " — 監看長時間執行的批次工作"
        var map: [String: SessionActivity.BackgroundCommandEntry] = [:]
        for pid in [3001, 3002, 3003] {
            SessionActivity.recordBackgroundCommand("pet-progress watch batch --pid \(pid)", forKey: watchDesc, in: &map)
        }
        XCTAssertEqual(map[watchDesc], .watchOnlyAmbiguous)
        XCTAssertEqual(SessionActivity.lookupCommand(watchDesc, in: map), "pet-progress watch")
        XCTAssertNil(SessionActivity.lookupCommand("python3 batch…", in: map))

        // Ctrl+B 轉背景時，清單有指令文字，但對照表沒有這筆工作。
        XCTAssertNil(map[command])
        let result = SessionActivity.lookupCommand(command, in: map)
        XCTAssertNil(result)
        let item = RunningItem(id: "ctrl-b", text: command, since: Date(), background: true, kind: "bash", command: result)
        XCTAssertFalse(PetProgressStateMachine.isHiddenWatchItem(item))
        XCTAssertEqual(PetProgressStateMachine.visibleRunningItems([item]), [item])
    }

    /// 第 3 輪審查補強：單次 .unique(watch) 只靠描述鍵前綴命中時不能當隱藏依據（Ctrl+B 前景轉背景的工作不會記進對照表）
    func testUniqueWatchMatchedOnlyByDescriptionKeyIsNotUsedToHide() {
        var map: [String: SessionActivity.BackgroundCommandEntry] = [:]
        let watchDesc = "Muse 讀文批次工作 — 監看"
        SessionActivity.recordBackgroundCommand("pet-progress watch muse --pid 3001 --total 100 &", forKey: watchDesc, in: &map)
        XCTAssertEqual(map[watchDesc], .unique("pet-progress watch muse --pid 3001 --total 100 &"))

        // 另一個沒記進對照表的背景工作（例如前景轉背景），描述與上面共用前綴且被截斷：不得回 watch 指令
        XCTAssertNil(SessionActivity.lookupCommand("Muse 讀文批次工作 — 跑主程式…", in: map))
        XCTAssertNil(SessionActivity.lookupCommand("Muse 讀文批次工作…", in: map))

        // 正向：描述其實是 watch 指令本身的前綴（指令命中）時，仍照原樣回傳
        XCTAssertEqual(
            SessionActivity.lookupCommand("pet-progress watch muse --pid 3001…", in: map),
            "pet-progress watch muse --pid 3001 --total 100 &"
        )

        // 同時有非 watch 的 .unique 命中描述鍵前綴時，結果不得是 watch
        SessionActivity.recordBackgroundCommand("python3 muse_pipeline.py", forKey: "Muse 讀文批次工作 — 跑主程式", in: &map)
        let result = SessionActivity.lookupCommand("Muse 讀文批次工作 — 跑主…", in: map)
        XCTAssertFalse(PetProgressStateMachine.isPetProgressWatchCommand(result ?? ""))
    }
}
