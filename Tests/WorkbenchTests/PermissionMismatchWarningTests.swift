import Foundation
import XCTest
@testable import Workbench

final class PermissionMismatchWarningTests: XCTestCase {
    // MARK: - Helpers

    private func makeStoreFixture() throws -> (
        store: Store,
        dir: URL,
        session: SessionLayout,
        chief: Conversation,
        area: ConvGroup,
        lead: Conversation,
        project: Project
    ) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("codenv-perm-warn-\(UUID().uuidString)", isDirectory: true)
        let projectDir = dir.appendingPathComponent("proj", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }

        let store = Store(directory: dir)
        store.projects = []
        store.conversations = []
        store.sessions = []
        store.groups = []
        store.status = [:]

        let root = ConvGroup(name: "總指揮組")
        let area = ConvGroup(name: "測試區", parentID: root.id)
        store.groups = [root, area]

        let project = Project(name: "proj", path: projectDir.path, groupID: root.id)
        store.projects = [project]

        var chief = Conversation(projectID: project.id, title: "codenv總指揮")
        chief.groupID = root.id
        chief.model = "opus"

        var lead = Conversation(projectID: project.id, title: "測試區長")
        lead.groupID = area.id
        lead.model = "sonnet"
        if let idx = store.groups.firstIndex(where: { $0.id == area.id }) {
            store.groups[idx].areaLeadID = lead.id
        }

        store.conversations = [chief, lead]
        var session = SessionLayout(name: "總指揮Session", windows: [], groups: [root.id], chief: chief.id)
        session.commanderKind = "single"
        store.sessions = [session]

        return (store, dir, session, chief, area, lead, project)
    }

    // MARK: - 1. Pure Function Tests

    func testSameCategoryDoesNotWarn() {
        // 兩邊皆 bypassPermissions → 不警告
        XCTAssertFalse(
            SendMessagePermissionWarning.hasBypassMismatch(
                newEngine: "claude",
                newMode: "bypassPermissions",
                peerEngine: "claude",
                peerMode: "bypassPermissions"
            )
        )
        XCTAssertNil(
            SendMessagePermissionWarning.warningMessage(
                newEngine: "claude",
                newMode: "bypassPermissions",
                peerEngine: "claude",
                peerMode: "bypassPermissions",
                peerLabel: "codenv總指揮"
            )
        )

        // 兩邊皆非 bypass（default / acceptEdits / auto / dontAsk / plan）→ 皆為同類，不警告
        let nonBypassModes = ["default", "acceptEdits", "auto", "dontAsk", "plan"]
        for newMode in nonBypassModes {
            for peerMode in nonBypassModes {
                XCTAssertFalse(
                    SendMessagePermissionWarning.hasBypassMismatch(
                        newEngine: "claude",
                        newMode: newMode,
                        peerEngine: "claude",
                        peerMode: peerMode
                    ),
                    "非 bypass 同類不應警告：new=\(newMode) peer=\(peerMode)"
                )
                XCTAssertNil(
                    SendMessagePermissionWarning.warningMessage(
                        newEngine: "claude",
                        newMode: newMode,
                        peerEngine: "claude",
                        peerMode: peerMode,
                        peerLabel: "codenv總指揮"
                    )
                )
            }
        }
    }

    func testNewBypassPeerNonBypassWarns() {
        let nonBypassModes = ["default", "acceptEdits", "auto", "dontAsk", "plan"]
        for peerMode in nonBypassModes {
            XCTAssertTrue(
                SendMessagePermissionWarning.hasBypassMismatch(
                    newEngine: "claude",
                    newMode: "bypassPermissions",
                    peerEngine: "claude",
                    peerMode: peerMode
                ),
                "新格 bypass 對對方 \(peerMode) 應判定為不一致"
            )
            let withName = SendMessagePermissionWarning.warningMessage(
                newEngine: "claude",
                newMode: "bypassPermissions",
                peerEngine: "claude",
                peerMode: peerMode,
                peerLabel: "codenv總指揮"
            )
            XCTAssertEqual(
                withName,
                "注意：新聊天室的權限模式是 bypassPermissions，codenv總指揮 是 \(peerMode)；兩邊用 SendMessage 傳的訊息會被保留、要使用者核准才送到。"
            )
        }

        // 無呼叫者名字或空白名字時退回「你」
        XCTAssertEqual(
            SendMessagePermissionWarning.warningMessage(
                newEngine: "claude",
                newMode: "bypassPermissions",
                peerEngine: "claude",
                peerMode: "dontAsk",
                peerLabel: nil
            ),
            "注意：新聊天室的權限模式是 bypassPermissions，你 是 dontAsk；兩邊用 SendMessage 傳的訊息會被保留、要使用者核准才送到。"
        )
        XCTAssertEqual(
            SendMessagePermissionWarning.warningMessage(
                newEngine: "claude",
                newMode: "bypassPermissions",
                peerEngine: "claude",
                peerMode: "auto",
                peerLabel: "  \n "
            ),
            "注意：新聊天室的權限模式是 bypassPermissions，你 是 auto；兩邊用 SendMessage 傳的訊息會被保留、要使用者核准才送到。"
        )
    }

    func testNewNonBypassPeerBypassWarns() {
        let nonBypassModes = ["default", "acceptEdits", "auto", "dontAsk", "plan"]
        for newMode in nonBypassModes {
            XCTAssertTrue(
                SendMessagePermissionWarning.hasBypassMismatch(
                    newEngine: "claude",
                    newMode: newMode,
                    peerEngine: "claude",
                    peerMode: "bypassPermissions"
                ),
                "新格 \(newMode) 對對方 bypassPermissions 應判定為不一致"
            )
            let msg = SendMessagePermissionWarning.warningMessage(
                newEngine: "claude",
                newMode: newMode,
                peerEngine: "claude",
                peerMode: "bypassPermissions",
                peerLabel: "codenv總指揮"
            )
            XCTAssertEqual(
                msg,
                "注意：新聊天室的權限模式是 \(newMode)，codenv總指揮 是 bypassPermissions；兩邊用 SendMessage 傳的訊息會被保留、要使用者核准才送到。"
            )
        }
    }

    func testNonClaudeDoesNotWarn() {
        let nonClaudeEngines = ["codex", "copilot", "agy", "local", "apple", "browser"]
        for engine in nonClaudeEngines {
            XCTAssertFalse(
                SendMessagePermissionWarning.hasBypassMismatch(
                    newEngine: engine,
                    newMode: "bypassPermissions",
                    peerEngine: "claude",
                    peerMode: "default"
                )
            )
            XCTAssertNil(
                SendMessagePermissionWarning.warningMessage(
                    newEngine: engine,
                    newMode: "bypassPermissions",
                    peerEngine: "claude",
                    peerMode: "default",
                    peerLabel: "codenv總指揮"
                )
            )
            XCTAssertFalse(
                SendMessagePermissionWarning.hasBypassMismatch(
                    newEngine: "claude",
                    newMode: "bypassPermissions",
                    peerEngine: engine,
                    peerMode: "default"
                )
            )
            XCTAssertNil(
                SendMessagePermissionWarning.warningMessage(
                    newEngine: "claude",
                    newMode: "bypassPermissions",
                    peerEngine: engine,
                    peerMode: "default",
                    peerLabel: "非Claude呼叫者"
                )
            )
        }
    }

    func testUnknownOrMissingModeDoesNotWarn() {
        let missingOrUnknown: [String?] = [nil, "", "   ", "bogus", "yolo"]
        for bad in missingOrUnknown {
            XCTAssertFalse(
                SendMessagePermissionWarning.hasBypassMismatch(
                    newEngine: "claude",
                    newMode: "bypassPermissions",
                    peerEngine: "claude",
                    peerMode: bad
                )
            )
            XCTAssertNil(
                SendMessagePermissionWarning.warningMessage(
                    newEngine: "claude",
                    newMode: "bypassPermissions",
                    peerEngine: "claude",
                    peerMode: bad,
                    peerLabel: "codenv總指揮"
                )
            )
            XCTAssertFalse(
                SendMessagePermissionWarning.hasBypassMismatch(
                    newEngine: "claude",
                    newMode: bad,
                    peerEngine: "claude",
                    peerMode: "bypassPermissions"
                )
            )
            XCTAssertNil(
                SendMessagePermissionWarning.warningMessage(
                    newEngine: "claude",
                    newMode: bad,
                    peerEngine: "claude",
                    peerMode: "bypassPermissions",
                    peerLabel: "codenv總指揮"
                )
            )
        }

        XCTAssertEqual(SendMessagePermissionWarning.effectiveKnownClaudeMode(stored: nil, generalDefault: nil), "default")
        XCTAssertEqual(SendMessagePermissionWarning.effectiveKnownClaudeMode(stored: nil, generalDefault: ""), "default")
        XCTAssertEqual(SendMessagePermissionWarning.effectiveKnownClaudeMode(stored: nil, generalDefault: "   "), "default")
        XCTAssertNil(SendMessagePermissionWarning.effectiveKnownClaudeMode(stored: nil, generalDefault: "bogus"))
        XCTAssertNil(SendMessagePermissionWarning.effectiveKnownClaudeMode(stored: "bogus", generalDefault: "auto"))
        XCTAssertNil(SendMessagePermissionWarning.effectiveKnownClaudeMode(stored: "", generalDefault: "auto"))
        XCTAssertEqual(SendMessagePermissionWarning.effectiveKnownClaudeMode(stored: nil, generalDefault: "auto"), "auto")
        XCTAssertEqual(SendMessagePermissionWarning.effectiveKnownClaudeMode(stored: "dontAsk", generalDefault: nil), "dontAsk")
    }

    // MARK: - 2. Store Integration Tests

    func testCommanderCreateEmitsWarningOnlyOnClaudeBypassMismatchAndDoesNotAlterPermissions() throws {
        // 總指揮回退 auto，新格被限制為 auto 後沒有跨越邊界
        do {
            let fx = try makeStoreFixture()
            let res = fx.store.commanderCreate(
                caller: fx.chief.id.uuidString,
                name: "施工格A",
                dir: nil,
                permissionOverrides: .init(engineDefaults: [.claude: "bypassPermissions"], generalDefault: "auto")
            )
            XCTAssertEqual(res.reply["ok"] as? Bool, true)
            XCTAssertEqual(res.conversation?.permissionMode, "auto")
            XCTAssertEqual(res.reply["permissionMode"] as? String, "auto")
            XCTAssertNil(res.reply["permissionMismatchWarning"])
        }

        // 反向（新格 default、總指揮 bypassPermissions）→ 警告，且權限不變
        do {
            let fx = try makeStoreFixture()
            fx.store.conversations[0].permissionMode = "bypassPermissions"
            let res = fx.store.commanderCreate(
                caller: fx.chief.id.uuidString,
                name: "施工格B",
                dir: nil,
                permissionOverrides: .init(engineDefaults: [.claude: "default"], generalDefault: "auto")
            )
            XCTAssertEqual(res.reply["ok"] as? Bool, true)
            XCTAssertEqual(res.conversation?.permissionMode, "default")
            XCTAssertEqual(
                res.reply["permissionMismatchWarning"] as? String,
                "注意：新聊天室的權限模式是 default，codenv總指揮 是 bypassPermissions；兩邊用 SendMessage 傳的訊息會被保留、要使用者核准才送到。"
            )
        }

        // 同類（皆 bypass 或皆非 bypass）→ 不警告
        do {
            let fx = try makeStoreFixture()
            fx.store.conversations[0].permissionMode = "bypassPermissions"
            let sameBypass = fx.store.commanderCreate(
                caller: fx.chief.id.uuidString,
                name: "同類Bypass",
                dir: nil,
                permissionOverrides: .init(engineDefaults: [.claude: "bypassPermissions"], generalDefault: "auto")
            )
            XCTAssertNil(sameBypass.reply["permissionMismatchWarning"])

            fx.store.conversations[0].permissionMode = "auto"
            let sameNonBypass = fx.store.commanderCreate(
                caller: fx.chief.id.uuidString,
                name: "同類AutoVsDefault",
                dir: nil,
                permissionOverrides: .init(engineDefaults: [.claude: "default"], generalDefault: "auto")
            )
            XCTAssertNil(sameNonBypass.reply["permissionMismatchWarning"])
        }

        // 一般權限是「預設（每次問）」（nil 或空字串）視為 "default" → 新格同樣受限為 default；終端機或未知模式 → 不警告
        do {
            let fx = try makeStoreFixture()
            let defaultAskChief = fx.store.commanderCreate(
                caller: fx.chief.id.uuidString,
                name: "每次問對Bypass",
                dir: nil,
                permissionOverrides: .init(engineDefaults: [.claude: "bypassPermissions"], generalDefault: nil)
            )
            XCTAssertEqual(defaultAskChief.conversation?.permissionMode, "default")
            XCTAssertNil(defaultAskChief.reply["permissionMismatchWarning"])

            fx.store.conversations[0].permissionMode = "bogus"
            let unknownMode = fx.store.commanderCreate(
                caller: fx.chief.id.uuidString,
                name: "查不到總指揮模式",
                dir: nil,
                permissionOverrides: .init(engineDefaults: [.claude: "bypassPermissions"], generalDefault: "auto")
            )
            XCTAssertNil(unknownMode.reply["permissionMismatchWarning"])

            fx.store.conversations[0].permissionMode = "auto"
            fx.store.conversations[0].terminal = true
            let terminalChief = fx.store.commanderCreate(
                caller: fx.chief.id.uuidString,
                name: "終端機總指揮",
                dir: nil,
                permissionOverrides: .init(engineDefaults: [.claude: "bypassPermissions"], generalDefault: "auto")
            )
            XCTAssertNil(terminalChief.reply["permissionMismatchWarning"])
        }
    }

    func testCallerComparisonAreaLeadAndFallbackToCommanderChiefAndNonClaude() throws {
        let fx = try makeStoreFixture()
        // 總指揮是 default、區長是 bypassPermissions → 區長開 default 新格時應比對呼叫者（區長）
        fx.store.conversations[0].permissionMode = "default"
        fx.store.conversations[1].permissionMode = "bypassPermissions"
        let areaRes = fx.store.commanderCreate(
            caller: fx.lead.id.uuidString,
            name: "區內施工格",
            dir: nil,
            permissionOverrides: .init(engineDefaults: [.claude: "default"], generalDefault: "auto")
        )
        XCTAssertEqual(areaRes.reply["ok"] as? Bool, true)
        XCTAssertEqual(
            areaRes.reply["permissionMismatchWarning"] as? String,
            "注意：新聊天室的權限模式是 default，測試區長 是 bypassPermissions；兩邊用 SendMessage 傳的訊息會被保留、要使用者核准才送到。"
        )

        // 無呼叫者時退回所屬總指揮
        fx.store.conversations[0].permissionMode = "auto"
        let fallbackWarning = fx.store.sendMessagePermissionWarning(
            newEngine: .claude,
            newPermissionMode: "bypassPermissions",
            caller: nil,
            in: fx.session,
            generalDefault: "auto"
        )
        XCTAssertEqual(
            fallbackWarning,
            "注意：新聊天室的權限模式是 bypassPermissions，codenv總指揮 是 auto；兩邊用 SendMessage 傳的訊息會被保留、要使用者核准才送到。"
        )

        // 非 Claude 聊天室（Codex）→ 即使跨 bypass 邊界也不警告
        let codexConfig = Store.CommanderCreateEngineConfig(
            engine: .codex,
            storedModel: "codex:gpt-6-luna",
            replyModel: "gpt-6-luna",
            effort: nil,
            mcp: .none,
            includeEngineInReply: true
        )
        let codexRes = fx.store.commanderCreateInternal(
            caller: fx.chief.id.uuidString,
            name: "Codex格",
            dir: nil,
            engineConfig: codexConfig,
            permissionOverrides: .init(engineDefaults: [.codex: "bypassPermissions"], generalDefault: "auto")
        )
        XCTAssertEqual(codexRes.reply["ok"] as? Bool, true)
        XCTAssertNil(codexRes.reply["permissionMismatchWarning"])
    }

    func testHandoffCreateIncludesPermissionMismatchWarningWhenApplicable() throws {
        let fx = try makeStoreFixture()
        fx.store.conversations[0].permissionMode = "bypassPermissions"

        var oldNonBypass = Conversation(projectID: fx.project.id, title: "交接對象A")
        oldNonBypass.groupID = fx.area.id
        oldNonBypass.model = "sonnet"
        oldNonBypass.permissionMode = "acceptEdits"
        fx.store.conversations.append(oldNonBypass)

        let mismatched = fx.store.commanderHandoffCreate(
            caller: fx.chief.id.uuidString,
            target: oldNonBypass.title,
            name: "交接對象A（交接中-111111）",
            model: "sonnet",
            permissionOverrides: .init(engineDefaults: [.claude: "bypassPermissions"], generalDefault: "auto")
        )
        XCTAssertEqual(mismatched.reply["ok"] as? Bool, true)
        XCTAssertEqual(mismatched.conversation?.permissionMode, "acceptEdits")
        XCTAssertEqual(
            mismatched.reply["permissionMismatchWarning"] as? String,
            "注意：新聊天室的權限模式是 acceptEdits，codenv總指揮 是 bypassPermissions；兩邊用 SendMessage 傳的訊息會被保留、要使用者核准才送到。"
        )

        var oldBypass = Conversation(projectID: fx.project.id, title: "交接對象B")
        oldBypass.groupID = fx.area.id
        oldBypass.model = "sonnet"
        oldBypass.permissionMode = "bypassPermissions"
        fx.store.conversations.append(oldBypass)

        let matched = fx.store.commanderHandoffCreate(
            caller: fx.chief.id.uuidString,
            target: oldBypass.title,
            name: "交接對象B（交接中-222222）",
            model: "sonnet",
            permissionOverrides: .init(engineDefaults: [.claude: "default"], generalDefault: "auto")
        )
        XCTAssertEqual(matched.reply["ok"] as? Bool, true)
        XCTAssertEqual(matched.conversation?.permissionMode, "bypassPermissions")
        XCTAssertNil(matched.reply["permissionMismatchWarning"])
    }

    func testGeneralDefaultAskEveryTimeWarnsOnBypassAndMissingPeerDoesNotWarn() throws {
        // 總指揮權限為 nil（跟一般權限），且一般權限為 nil 或 ""（「預設（每次問）」）：
        // 建 bypassPermissions 新格應視為對方為 "default" 而發出警告
        for askEveryTimeGeneralDefault in [nil as String?, "", "   "] {
            let fx = try makeStoreFixture()
            fx.store.conversations[0].permissionMode = nil

            let warning = fx.store.sendMessagePermissionWarning(
                newEngine: .claude,
                newPermissionMode: "bypassPermissions",
                caller: fx.store.conversation(fx.chief.id),
                in: fx.session,
                generalDefault: askEveryTimeGeneralDefault
            )
            XCTAssertEqual(
                warning,
                "注意：新聊天室的權限模式是 bypassPermissions，codenv總指揮 是 default；兩邊用 SendMessage 傳的訊息會被保留、要使用者核准才送到。"
            )
        }

        // 同樣同為預設（newPermissionMode == "default" 且 peer 無設權限＋generalDefault == nil）→ 不警告
        do {
            let fx = try makeStoreFixture()
            fx.store.conversations[0].permissionMode = nil
            XCTAssertNil(
                fx.store.sendMessagePermissionWarning(
                    newEngine: .claude,
                    newPermissionMode: "default",
                    caller: fx.store.conversation(fx.chief.id),
                    in: fx.session,
                    generalDefault: nil
                )
            )
        }

        // 查不到對方聊天室（未知 caller 且該 session 沒有 chief）→ 即使 bypass 也不得誤報警告
        do {
            let fx = try makeStoreFixture()
            let orphanSession = SessionLayout(name: "無總指揮分頁", windows: [], groups: fx.session.groups, chief: nil)
            XCTAssertNil(
                fx.store.sendMessagePermissionWarning(
                    newEngine: .claude,
                    newPermissionMode: "bypassPermissions",
                    caller: nil,
                    in: orphanSession,
                    generalDefault: nil
                )
            )
            XCTAssertNil(
                fx.store.sendMessagePermissionWarning(
                    newEngine: .claude,
                    newPermissionMode: "bypassPermissions",
                    caller: nil,
                    in: orphanSession,
                    generalDefault: ""
                )
            )
        }
    }
}
