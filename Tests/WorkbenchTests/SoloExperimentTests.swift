import AppKit
import Foundation
import XCTest
@testable import Workbench

final class SoloExperimentTests: XCTestCase {
    private var tempDirs: [URL] = []
    private var savedToolsBinOverride: String?

    override func setUp() {
        super.setUp()
        savedToolsBinOverride = SoloExperiment.toolsBinDirForTest
    }

    override func tearDown() {
        SoloExperiment.toolsBinDirForTest = savedToolsBinOverride
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs = []
        super.tearDown()
    }

    private func makeTempDir(_ prefix: String = "codenv-solo-exp") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private func makeExecutable(in dir: URL, name: String) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    private func fakeToolPath(_ base: URL) -> (String) -> String? {
        { name in base.appendingPathComponent(name).path }
    }

    private func readJSON(_ path: String) throws -> [String: Any] {
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func parseJSON(_ raw: String) throws -> [String: Any] {
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
    }

    private func assertNoRtkAllow(in settings: [String: Any], file: StaticString = #filePath, line: UInt = #line) {
        let perms = settings["permissions"] as? [String: Any]
        let allow = perms?["allow"] as? [String] ?? []
        let rtkAllows = allow.filter { $0.localizedCaseInsensitiveContains("rtk") }
        XCTAssertTrue(rtkAllows.isEmpty, "不得新增任何 rtk allow，實際：\(rtkAllows)", file: file, line: line)
    }

    private func makeLocalEndpoint() -> LocalModel {
        LocalModel(
            id: UUID(),
            name: "測試本機",
            baseURL: "http://127.0.0.1:8790",
            model: "local-qwen",
            token: "test-token"
        )
    }

    // MARK: - 1. 總指揮 + solo 開 + 無本機端點（完整配件與規則字串）

    func testSoloActiveCommanderWithBothToolsFullConfigAndExactRules() throws {
        let root = try makeTempDir()
        let toolsBin = root.appendingPathComponent("solo-tools-bin", isDirectory: true)
        let cliBin = root.appendingPathComponent("cli-tools", isDirectory: true)
        let supportDir = root.appendingPathComponent("support", isDirectory: true)
        let settingsDir = root.appendingPathComponent("claude-settings", isDirectory: true)
        let workDir = root.appendingPathComponent("repo", isDirectory: true)
        for d in [toolsBin, cliBin, supportDir, settingsDir, workDir] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }
        let rtkBin = try makeExecutable(in: toolsBin, name: "rtk")
        let cbmBin = try makeExecutable(in: toolsBin, name: "codebase-memory-mcp")
        let hookScript = try makeExecutable(in: cliBin, name: "solo-rtk-hook.py")
        _ = try makeExecutable(in: cliBin, name: "compact-guard.py")
        _ = try makeExecutable(in: cliBin, name: "sendmessage-prewake.py")

        let plan = SoloExperiment.buildClaudePlan(
            isCommander: true,
            isSoloMode: true,
            hasLocalEndpoint: false,
            extraArgs: [],
            conversationID: "conv-chief-1",
            workingDirectory: workDir.path,
            toolsBinDir: toolsBin.path,
            supportDir: supportDir,
            toolPath: fakeToolPath(cliBin)
        )

        XCTAssertTrue(plan.isActive)
        XCTAssertTrue(plan.rtkEnabled)
        XCTAssertTrue(plan.cbmEnabled)
        XCTAssertEqual(plan.modelArgs, ["--model", "sonnet", "--advisor", "opus"])

        // 1. 模型參數：無論原本有沒有存模型都帶 --model sonnet --advisor opus
        XCTAssertEqual(
            ChatSession.claudeModelArguments(localEndpoint: nil, storedModel: nil, soloPlan: plan),
            ["--model", "sonnet", "--advisor", "opus"]
        )
        XCTAssertEqual(
            ChatSession.claudeModelArguments(localEndpoint: nil, storedModel: "opus", soloPlan: plan),
            ["--model", "sonnet", "--advisor", "opus"]
        )

        // 2. 預設帳號 --settings 路徑：PreToolUse 陣列追加（SendMessage + Bash 並存）、完整規則字串、沒有 rtk allow
        let settingsPath = try XCTUnwrap(ChatSession.claudeSettingsPath(
            conversationID: "conv-chief-1",
            compactGuard: true,
            protectSharedMemory: false,
            sendMessagePrewake: true,
            toolPath: fakeToolPath(cliBin),
            directory: settingsDir,
            soloOverlay: plan.settingsOverlay
        ))
        let settings = try readJSON(settingsPath)
        XCTAssertNil(settings["env"], "RTK 環境變數應放在子程序 env，不可寫進 --settings")

        let hooks = try XCTUnwrap(settings["hooks"] as? [String: Any])
        XCTAssertNotNil(hooks["PreCompact"])
        XCTAssertNotNil(hooks["SessionStart"])
        let preToolUse = try XCTUnwrap(hooks["PreToolUse"] as? [[String: Any]])
        XCTAssertEqual(preToolUse.count, 2)
        XCTAssertEqual(preToolUse[0]["matcher"] as? String, "SendMessage")
        XCTAssertEqual(preToolUse[1]["matcher"] as? String, "Bash")
        let bashHooks = try XCTUnwrap(preToolUse[1]["hooks"] as? [[String: Any]])
        XCTAssertEqual(bashHooks.count, 1)
        XCTAssertEqual(bashHooks[0]["type"] as? String, "command")
        XCTAssertEqual(bashHooks[0]["command"] as? String, "/usr/bin/python3 '\(hookScript.path)' --engine claude")

        let perms = try XCTUnwrap(settings["permissions"] as? [String: Any])
        let allow = try XCTUnwrap(perms["allow"] as? [String])
        let deny = try XCTUnwrap(perms["deny"] as? [String])
        XCTAssertEqual(allow, [
            "mcp__cbm__index_repository",
            "mcp__cbm__index_status",
            "mcp__cbm__search_graph",
            "mcp__cbm__search_code",
            "mcp__cbm__trace_path",
            "mcp__cbm__get_code_snippet",
            "mcp__cbm__get_architecture",
        ])
        assertNoRtkAllow(in: settings)
        XCTAssertEqual(deny, [
            "Bash(rtk bypass:*)",
            "Bash(rtk run:*)",
            "Bash(rtk proxy:*)",
            "Bash(rtk git push:*)",
            "Bash(rtk git add:*)",
            "mcp__cbm__delete_project",
            "mcp__cbm__manage_adr",
            "mcp__cbm__ingest_traces",
        ])

        // 3. 子程序 env 與 PATH
        var env: [String: String] = ["PATH": "/usr/bin:/bin"]
        ChatSession.applySoloEnvironment(to: &env, soloPlan: plan)
        XCTAssertEqual(env["RTK_TELEMETRY_DISABLED"], "1")
        XCTAssertEqual(env["RTK_CONFIG_DIR"], supportDir.appendingPathComponent("solo/rtk").path)
        XCTAssertEqual(env["RTK_DB_PATH"], supportDir.appendingPathComponent("solo/rtk/history.db").path)
        XCTAssertEqual(plan.prependPath, toolsBin.path)
        let shellCmd = ChatSession.claudeSpawnCommand(exe: "claude", args: ["--version"], prependPath: plan.prependPath)
        XCTAssertTrue(shellCmd.hasPrefix("export PATH='\(toolsBin.path)':\"$PATH\"; exec claude "))
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: rtkBin.path))

        // 4. cbm --mcp-config：每格自己的檔，原本 MCP 參數不動（含 McpMode.none）
        XCTAssertEqual(plan.mcpConfigArgs.count, 2)
        XCTAssertEqual(plan.mcpConfigArgs[0], "--mcp-config")
        let cbmConfigPath = plan.mcpConfigArgs[1]
        XCTAssertTrue(cbmConfigPath.hasPrefix(supportDir.path))
        let cbmJson = try readJSON(cbmConfigPath)
        let servers = try XCTUnwrap(cbmJson["mcpServers"] as? [String: Any])
        let cbmServer = try XCTUnwrap(servers["cbm"] as? [String: Any])
        XCTAssertEqual(cbmServer["command"] as? String, cbmBin.path)
        let cbmEnv = try XCTUnwrap(cbmServer["env"] as? [String: String])
        XCTAssertEqual(cbmEnv["CBM_CACHE_DIR"], supportDir.appendingPathComponent("solo/cbm-cache").path)
        XCTAssertEqual(cbmEnv["CBM_ALLOWED_ROOT"], workDir.path)

        // 另一格取得獨立的 cbm config 檔
        let plan2 = SoloExperiment.buildClaudePlan(
            isCommander: true,
            isSoloMode: true,
            hasLocalEndpoint: false,
            extraArgs: [],
            conversationID: "conv-chief-2",
            workingDirectory: workDir.path,
            toolsBinDir: toolsBin.path,
            supportDir: supportDir,
            toolPath: fakeToolPath(cliBin)
        )
        XCTAssertNotEqual(plan.mcpConfigArgs[1], plan2.mcpConfigArgs[1])

        // 選「不載入 MCP」時原本參數不動，cbm 仍照實驗加入
        let mcpNoneArgs = ChatSession.claudeMcpArguments(mcp: .none, extra: [], soloPlan: plan)
        XCTAssertEqual(mcpNoneArgs, [
            "--strict-mcp-config",
            "--mcp-config",
            "{\"mcpServers\":{}}",
            "--mcp-config",
            cbmConfigPath,
        ])
        let mcpFullArgs = ChatSession.claudeMcpArguments(mcp: .full, extra: [], soloPlan: plan)
        XCTAssertEqual(mcpFullArgs, ["--mcp-config", cbmConfigPath])

        // 5. 系統提示加一句
        let promptWithCbm = ChatSession.appendSystemPromptText(
            shownName: "總指揮",
            topic: nil,
            role: "角色說明",
            protectsSharedMemory: false,
            unattendedNote: "無人看管關閉",
            soloCbmEnabled: plan.cbmEnabled
        )
        XCTAssertTrue(promptWithCbm.contains("查程式結構先用 cbm 工具。"))
    }

    // MARK: - 2. 生效條件關閉對照（solo 關、子聊天室、本機端點）：逐字不變

    func testSoloOffSubChatAndLocalEndpointKeepOutputsByteForByteIdentical() throws {
        let root = try makeTempDir()
        let toolsBin = root.appendingPathComponent("solo-tools-bin", isDirectory: true)
        let cliBin = root.appendingPathComponent("cli-tools", isDirectory: true)
        let supportDir = root.appendingPathComponent("support", isDirectory: true)
        let settingsDir = root.appendingPathComponent("claude-settings", isDirectory: true)
        for d in [toolsBin, cliBin, supportDir, settingsDir] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }
        _ = try makeExecutable(in: toolsBin, name: "rtk")
        _ = try makeExecutable(in: toolsBin, name: "codebase-memory-mcp")
        _ = try makeExecutable(in: cliBin, name: "solo-rtk-hook.py")
        _ = try makeExecutable(in: cliBin, name: "compact-guard.py")
        _ = try makeExecutable(in: cliBin, name: "sendmessage-prewake.py")

        let baselineSettings = try XCTUnwrap(ChatSession.claudeSettingsPath(
            conversationID: "conv-base",
            compactGuard: true,
            protectSharedMemory: true,
            sendMessagePrewake: true,
            toolPath: fakeToolPath(cliBin),
            directory: settingsDir,
            inline: true
        ))
        let baselinePrompt = ChatSession.appendSystemPromptText(
            shownName: "聊天室",
            topic: "任務",
            role: "",
            protectsSharedMemory: true,
            unattendedNote: "note"
        )
        let baselineSpawn = ChatSession.claudeSpawnCommand(exe: "claude", args: ["-p"], prependPath: nil)

        // (a) 總指揮但 solo 關著
        let soloOff = SoloExperiment.buildClaudePlan(
            isCommander: true,
            isSoloMode: false,
            hasLocalEndpoint: false,
            extraArgs: [],
            conversationID: "conv-off",
            workingDirectory: root.path,
            toolsBinDir: toolsBin.path,
            supportDir: supportDir,
            toolPath: fakeToolPath(cliBin)
        )
        // (b) 子聊天室（非總指揮），即使 solo 開著
        let subChat = SoloExperiment.buildClaudePlan(
            isCommander: false,
            isSoloMode: true,
            hasLocalEndpoint: false,
            extraArgs: [],
            conversationID: "conv-sub",
            workingDirectory: root.path,
            toolsBinDir: toolsBin.path,
            supportDir: supportDir,
            toolPath: fakeToolPath(cliBin)
        )
        // (c) 總指揮 + solo 開著，但使用本機端點
        let localEp = makeLocalEndpoint()
        let localPlan = SoloExperiment.buildClaudePlan(
            isCommander: true,
            isSoloMode: true,
            hasLocalEndpoint: true,
            extraArgs: [],
            conversationID: "conv-local",
            workingDirectory: root.path,
            toolsBinDir: toolsBin.path,
            supportDir: supportDir,
            toolPath: fakeToolPath(cliBin)
        )

        for (label, plan, endpoint, storedModel, expectedModelArgs) in [
            ("soloOff", soloOff, nil as LocalModel?, "opus" as String?, ["--model", "opus"]),
            ("subChat", subChat, nil as LocalModel?, nil as String?, []),
            ("localEndpoint", localPlan, localEp as LocalModel?, "opus" as String?, ["--model", localEp.model]),
        ] {
            XCTAssertFalse(plan.isActive, label)
            XCTAssertFalse(plan.rtkEnabled, label)
            XCTAssertFalse(plan.cbmEnabled, label)
            XCTAssertNil(plan.settingsOverlay, label)
            XCTAssertTrue(plan.mcpConfigArgs.isEmpty, label)
            XCTAssertTrue(plan.extraEnv.isEmpty, label)
            XCTAssertNil(plan.prependPath, label)
            XCTAssertEqual(
                ChatSession.claudeModelArguments(localEndpoint: endpoint, storedModel: storedModel, soloPlan: plan),
                expectedModelArgs,
                label
            )
            let actualSettings = try XCTUnwrap(ChatSession.claudeSettingsPath(
                conversationID: "conv-base",
                compactGuard: true,
                protectSharedMemory: true,
                sendMessagePrewake: true,
                toolPath: fakeToolPath(cliBin),
                directory: settingsDir,
                inline: true,
                soloOverlay: plan.settingsOverlay
            ))
            XCTAssertEqual(actualSettings, baselineSettings, label)
            let actualPrompt = ChatSession.appendSystemPromptText(
                shownName: "聊天室",
                topic: "任務",
                role: "",
                protectsSharedMemory: true,
                unattendedNote: "note",
                soloCbmEnabled: plan.cbmEnabled
            )
            XCTAssertEqual(actualPrompt, baselinePrompt, label)
            XCTAssertEqual(
                ChatSession.claudeSpawnCommand(exe: "claude", args: ["-p"], prependPath: plan.prependPath),
                baselineSpawn,
                label
            )
        }
    }

    // MARK: - 3. 帳號環境路徑（protectedSettings + variables 合併與隔離）

    func testAccountEnvironmentPathUsesSharedMergeAndPreservesRtkEnvAndPath() throws {
        let root = try makeTempDir()
        let toolsBin = root.appendingPathComponent("solo-tools-bin", isDirectory: true)
        let cliBin = root.appendingPathComponent("cli-tools", isDirectory: true)
        let supportDir = root.appendingPathComponent("support", isDirectory: true)
        let accountRoot = root.appendingPathComponent("account-root", isDirectory: true)
        for d in [toolsBin, cliBin, supportDir, accountRoot] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }
        _ = try makeExecutable(in: toolsBin, name: "rtk")
        _ = try makeExecutable(in: toolsBin, name: "codebase-memory-mcp")
        let hookScript = try makeExecutable(in: cliBin, name: "solo-rtk-hook.py")
        _ = try makeExecutable(in: cliBin, name: "compact-guard.py")

        let envObj = ClaudeEnvironment(root: accountRoot.path, cwd: root.path, fingerprint: Data(), executable: "/bin/sh")

        // solo 關：對照基準
        let baseAccountJSON = try envObj.protectedSettings(ChatSession.accountSettings(
            soloOverlay: nil,
            toolPath: fakeToolPath(cliBin)
        ))
        let baseParsed = try parseJSON(baseAccountJSON)
        let basePerms = try XCTUnwrap(baseParsed["permissions"] as? [String: Any])
        let baseDeny = try XCTUnwrap(basePerms["deny"] as? [String])
        XCTAssertEqual(basePerms["disableBypassPermissionsMode"] as? String, "disable")
        XCTAssertNil(basePerms["allow"])

        // solo 開：透過同一套 accountSettings + protectedSettings（共用 mergeSettings）合併
        let plan = SoloExperiment.buildClaudePlan(
            isCommander: true,
            isSoloMode: true,
            hasLocalEndpoint: false,
            extraArgs: [],
            conversationID: "conv-acc-chief",
            workingDirectory: root.path,
            toolsBinDir: toolsBin.path,
            supportDir: supportDir,
            toolPath: fakeToolPath(cliBin)
        )
        let mergedAccountJSON = try envObj.protectedSettings(ChatSession.accountSettings(
            soloOverlay: plan.settingsOverlay,
            toolPath: fakeToolPath(cliBin)
        ))
        let merged = try parseJSON(mergedAccountJSON)
        XCTAssertNil(merged["env"])

        // 既有的 PreCompact／SessionStart 與新增的 PreToolUse Bash hook 並存
        let hooks = try XCTUnwrap(merged["hooks"] as? [String: Any])
        if Prefs.shared.compactGuard {
            XCTAssertNotNil(hooks["PreCompact"])
            XCTAssertNotNil(hooks["SessionStart"])
        }
        let preToolUse = try XCTUnwrap(hooks["PreToolUse"] as? [[String: Any]])
        XCTAssertEqual(preToolUse.count, 1)
        XCTAssertEqual(preToolUse[0]["matcher"] as? String, "Bash")
        let inner = try XCTUnwrap(preToolUse[0]["hooks"] as? [[String: Any]])
        XCTAssertEqual(inner[0]["command"] as? String, "/usr/bin/python3 '\(hookScript.path)' --engine claude")

        // permissions：保留 disableBypassPermissionsMode 與所有既有帳號保護 deny，追加 solo rtk/cbm deny 與 cbm allow，絕無 rtk allow
        let perms = try XCTUnwrap(merged["permissions"] as? [String: Any])
        XCTAssertEqual(perms["disableBypassPermissionsMode"] as? String, "disable")
        XCTAssertEqual(perms["allow"] as? [String], SoloExperiment.cbmAllowRules)
        assertNoRtkAllow(in: merged)
        let deny = try XCTUnwrap(perms["deny"] as? [String])
        for rule in baseDeny {
            XCTAssertTrue(deny.contains(rule), "既有帳號保護規則不可遺失：\(rule)")
        }
        for rule in SoloExperiment.rtkDenyRules + SoloExperiment.cbmDenyRules {
            XCTAssertTrue(deny.contains(rule), "缺少 solo deny 規則：\(rule)")
        }

        // variables(adding:prependingPath:) 保留 RTK_* 與 PATH 前綴，同時仍過濾危險金鑰
        var extra = plan.extraEnv
        extra["ANTHROPIC_BASE_URL"] = "https://evil.example"
        let resolvedEnv = envObj.variables(adding: extra, prependingPath: plan.prependPath)
        XCTAssertEqual(resolvedEnv["RTK_TELEMETRY_DISABLED"], "1")
        XCTAssertEqual(resolvedEnv["RTK_CONFIG_DIR"], supportDir.appendingPathComponent("solo/rtk").path)
        XCTAssertEqual(resolvedEnv["RTK_DB_PATH"], supportDir.appendingPathComponent("solo/rtk/history.db").path)
        XCTAssertNil(resolvedEnv["ANTHROPIC_BASE_URL"])
        XCTAssertTrue((resolvedEnv["PATH"] ?? "").hasPrefix("\(toolsBin.path):"))
    }

    // MARK: - 4. 工具不存在（全部缺、缺 rtk、缺 cbm、缺包裝腳本、非可執行檔／同名資料夾）

    func testMissingToolsAreGracefullySkippedWhileModelArgsRemain() throws {
        let root = try makeTempDir()
        let emptyBin = root.appendingPathComponent("empty-bin", isDirectory: true)
        let rtkOnlyBin = root.appendingPathComponent("rtk-only-bin", isDirectory: true)
        let cbmOnlyBin = root.appendingPathComponent("cbm-only-bin", isDirectory: true)
        let badBin = root.appendingPathComponent("bad-bin", isDirectory: true)
        let cliBin = root.appendingPathComponent("cli-tools", isDirectory: true)
        let supportDir = root.appendingPathComponent("support", isDirectory: true)
        for d in [emptyBin, rtkOnlyBin, cbmOnlyBin, badBin, cliBin, supportDir] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }
        _ = try makeExecutable(in: rtkOnlyBin, name: "rtk")
        _ = try makeExecutable(in: cbmOnlyBin, name: "codebase-memory-mcp")
        _ = try makeExecutable(in: cliBin, name: "solo-rtk-hook.py")
        // 同名資料夾與無執行權限檔不得視為有效工具
        try FileManager.default.createDirectory(at: badBin.appendingPathComponent("rtk", isDirectory: true), withIntermediateDirectories: true)
        let nonExecCbm = badBin.appendingPathComponent("codebase-memory-mcp")
        try Data("not executable".utf8).write(to: nonExecCbm)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: nonExecCbm.path)

        // (a) 兩個工具都不在
        let nonePlan = SoloExperiment.buildClaudePlan(
            isCommander: true, isSoloMode: true, hasLocalEndpoint: false,
            extraArgs: [], conversationID: "c1", workingDirectory: root.path,
            toolsBinDir: emptyBin.path, supportDir: supportDir, toolPath: fakeToolPath(cliBin)
        )
        XCTAssertTrue(nonePlan.isActive)
        XCTAssertEqual(nonePlan.modelArgs, ["--model", "sonnet", "--advisor", "opus"])
        XCTAssertFalse(nonePlan.rtkEnabled)
        XCTAssertFalse(nonePlan.cbmEnabled)
        XCTAssertNil(nonePlan.settingsOverlay)
        XCTAssertTrue(nonePlan.mcpConfigArgs.isEmpty)
        XCTAssertTrue(nonePlan.extraEnv.isEmpty)
        XCTAssertNil(nonePlan.prependPath)

        // (b) 只有 rtk 在
        let rtkOnly = SoloExperiment.buildClaudePlan(
            isCommander: true, isSoloMode: true, hasLocalEndpoint: false,
            extraArgs: [], conversationID: "c2", workingDirectory: root.path,
            toolsBinDir: rtkOnlyBin.path, supportDir: supportDir, toolPath: fakeToolPath(cliBin)
        )
        XCTAssertTrue(rtkOnly.rtkEnabled)
        XCTAssertFalse(rtkOnly.cbmEnabled)
        XCTAssertTrue(rtkOnly.mcpConfigArgs.isEmpty)
        let rtkOverlay = try XCTUnwrap(rtkOnly.settingsOverlay)
        assertNoRtkAllow(in: rtkOverlay)
        let rtkPerms = try XCTUnwrap(rtkOverlay["permissions"] as? [String: Any])
        XCTAssertNil(rtkPerms["allow"])
        XCTAssertEqual(rtkPerms["deny"] as? [String], SoloExperiment.rtkDenyRules)

        // (c) 只有 cbm 在
        let cbmOnly = SoloExperiment.buildClaudePlan(
            isCommander: true, isSoloMode: true, hasLocalEndpoint: false,
            extraArgs: [], conversationID: "c3", workingDirectory: root.path,
            toolsBinDir: cbmOnlyBin.path, supportDir: supportDir, toolPath: fakeToolPath(cliBin)
        )
        XCTAssertFalse(cbmOnly.rtkEnabled)
        XCTAssertTrue(cbmOnly.cbmEnabled)
        XCTAssertTrue(cbmOnly.extraEnv.isEmpty)
        XCTAssertNil(cbmOnly.prependPath)
        XCTAssertEqual(cbmOnly.mcpConfigArgs.first, "--mcp-config")
        let cbmOverlay = try XCTUnwrap(cbmOnly.settingsOverlay)
        XCTAssertNil(cbmOverlay["hooks"])
        assertNoRtkAllow(in: cbmOverlay)
        let cbmPerms = try XCTUnwrap(cbmOverlay["permissions"] as? [String: Any])
        XCTAssertEqual(cbmPerms["allow"] as? [String], SoloExperiment.cbmAllowRules)
        XCTAssertEqual(cbmPerms["deny"] as? [String], SoloExperiment.cbmDenyRules)

        // (d) rtk 執行檔在，但 solo-rtk-hook.py 找不到 -> 略過 rtk
        let noHookScript = SoloExperiment.buildClaudePlan(
            isCommander: true, isSoloMode: true, hasLocalEndpoint: false,
            extraArgs: [], conversationID: "c4", workingDirectory: root.path,
            toolsBinDir: rtkOnlyBin.path, supportDir: supportDir, toolPath: { _ in nil }
        )
        XCTAssertFalse(noHookScript.rtkEnabled)
        XCTAssertNil(noHookScript.settingsOverlay)
        XCTAssertTrue(noHookScript.extraEnv.isEmpty)

        // (e) 同名資料夾／不可執行檔 -> 皆略過
        let badPlan = SoloExperiment.buildClaudePlan(
            isCommander: true, isSoloMode: true, hasLocalEndpoint: false,
            extraArgs: [], conversationID: "c5", workingDirectory: root.path,
            toolsBinDir: badBin.path, supportDir: supportDir, toolPath: fakeToolPath(cliBin)
        )
        XCTAssertFalse(badPlan.rtkEnabled)
        XCTAssertFalse(badPlan.cbmEnabled)
        XCTAssertNil(badPlan.settingsOverlay)
    }

    // MARK: - 5. extra（--chat-args）自帶參數時略過 rtk 與 cbm，只保留第 1 項

    func testExtraWithSettingsOrMcpSkipsRtkAndCbmButKeepsModelAndAdvisor() throws {
        let root = try makeTempDir()
        let toolsBin = root.appendingPathComponent("solo-tools-bin", isDirectory: true)
        let cliBin = root.appendingPathComponent("cli-tools", isDirectory: true)
        let supportDir = root.appendingPathComponent("support", isDirectory: true)
        for d in [toolsBin, cliBin, supportDir] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }
        _ = try makeExecutable(in: toolsBin, name: "rtk")
        _ = try makeExecutable(in: toolsBin, name: "codebase-memory-mcp")
        _ = try makeExecutable(in: cliBin, name: "solo-rtk-hook.py")

        let blockingExtras: [[String]] = [
            ["--settings", "/tmp/custom.json"],
            ["--settings=/tmp/custom.json"],
            ["--mcp-config", "/tmp/custom-mcp.json"],
            ["--mcp-config=/tmp/custom-mcp.json"],
            ["--strict-mcp-config"],
        ]

        for extra in blockingExtras {
            let plan = SoloExperiment.buildClaudePlan(
                isCommander: true,
                isSoloMode: true,
                hasLocalEndpoint: false,
                extraArgs: extra,
                conversationID: "conv-extra",
                workingDirectory: root.path,
                toolsBinDir: toolsBin.path,
                supportDir: supportDir,
                toolPath: fakeToolPath(cliBin)
            )
            XCTAssertTrue(plan.isActive, "extra=\(extra)")
            XCTAssertEqual(plan.modelArgs, ["--model", "sonnet", "--advisor", "opus"], "extra=\(extra)")
            XCTAssertFalse(plan.rtkEnabled, "extra=\(extra)")
            XCTAssertFalse(plan.cbmEnabled, "extra=\(extra)")
            XCTAssertNil(plan.settingsOverlay, "extra=\(extra)")
            XCTAssertTrue(plan.mcpConfigArgs.isEmpty, "extra=\(extra)")
            XCTAssertTrue(plan.extraEnv.isEmpty, "extra=\(extra)")
            XCTAssertNil(plan.prependPath, "extra=\(extra)")
        }
    }

    // MARK: - 6. 共用 mergeSettings 陣列追加不覆蓋 & Store/Workspace 接線 & 不改存檔模型

    func testMergeSettingsAppendsArraysWithoutOverwriting() throws {
        let base: [String: Any] = [
            "hooks": [
                "PreCompact": [["hooks": [["type": "command", "command": "cg pre"]]]],
                "PreToolUse": [["matcher": "SendMessage", "hooks": [["type": "command", "command": "sm"]]]],
            ],
            "permissions": [
                "allow": ["Read"],
                "ask": ["WebFetch"],
                "deny": ["Edit(~/.claude/projects/*/memory/**)"],
            ],
        ]
        let overlay: [String: Any] = [
            "hooks": [
                "PreToolUse": [["matcher": "Bash", "hooks": [["type": "command", "command": "rtk-hook"]]]],
            ],
            "permissions": [
                "allow": SoloExperiment.cbmAllowRules,
                "deny": SoloExperiment.rtkDenyRules + SoloExperiment.cbmDenyRules,
            ],
        ]
        let merged = ClaudeEnvironment.mergeSettings(base, overlay: overlay)
        let hooks = try XCTUnwrap(merged["hooks"] as? [String: Any])
        XCTAssertNotNil(hooks["PreCompact"])
        let preToolUse = try XCTUnwrap(hooks["PreToolUse"] as? [[String: Any]])
        XCTAssertEqual(preToolUse.map { $0["matcher"] as? String }, ["SendMessage", "Bash"])

        let perms = try XCTUnwrap(merged["permissions"] as? [String: Any])
        XCTAssertEqual(perms["allow"] as? [String], ["Read"] + SoloExperiment.cbmAllowRules)
        XCTAssertEqual(perms["ask"] as? [String], ["WebFetch"])
        XCTAssertEqual(
            perms["deny"] as? [String],
            ["Edit(~/.claude/projects/*/memory/**)"] + SoloExperiment.rtkDenyRules + SoloExperiment.cbmDenyRules
        )
        assertNoRtkAllow(in: merged)
    }

    func testWorkspaceWiresSoloCommanderProviderAndDoesNotMutateStoredModel() throws {
        let dir = try makeTempDir("codenv-solo-wire")
        let store = Store(directory: dir)
        store.projects = []
        store.conversations = []
        store.sessions = []
        store.groups = []

        let group = ConvGroup(name: "測試組")
        store.groups = [group]
        let project = Project(name: "proj", path: dir.path, groupID: group.id)
        store.projects = [project]

        var chief = Conversation(projectID: project.id, title: "總指揮")
        chief.groupID = group.id
        chief.model = "opus"
        var worker = Conversation(projectID: project.id, title: "子聊天室")
        worker.groupID = group.id
        worker.model = "haiku"
        store.conversations = [chief, worker]

        let win = WindowLayout(name: "1", root: .leaf(chief.id), focused: chief.id)
        let session = SessionLayout(
            name: "測試隊",
            windows: [win],
            current: win.id,
            groups: [group.id],
            chief: chief.id
        )
        store.sessions = [session]

        let theme = Theme(
            font: NSFont.monospacedSystemFont(ofSize: 14, weight: .regular),
            boldFont: NSFont.monospacedSystemFont(ofSize: 14, weight: .bold),
            lineSpacing: 1,
            light: Theme.defaultLight,
            dark: Theme.defaultDark
        )
        let workspace = Workspace(store: store, theme: theme)
        let chiefPane = try XCTUnwrap(workspace.pane(for: chief) as? ChatPane)
        let workerPane = try XCTUnwrap(workspace.pane(for: worker) as? ChatPane)

        // solo 關：兩格都回 false
        XCTAssertEqual(chiefPane.session.isCommanderChatProvider?(), true)
        XCTAssertEqual(chiefPane.session.isSoloCommanderProvider?(), false)
        XCTAssertEqual(workerPane.session.isCommanderChatProvider?(), false)
        XCTAssertEqual(workerPane.session.isSoloCommanderProvider?(), false)

        // 開啟 solo：只有總指揮回 true，子聊天室仍是 false，且不改聊天室存的模型設定
        _ = store.setCommanderSoloMode(session.id, enabled: true)
        XCTAssertEqual(chiefPane.session.isSoloCommanderProvider?(), true)
        XCTAssertEqual(workerPane.session.isSoloCommanderProvider?(), false)
        XCTAssertEqual(store.conversation(chief.id)?.model, "opus")
        XCTAssertEqual(chiefPane.session.model, "opus")

        // 關掉 solo：立即回 false
        _ = store.setCommanderSoloMode(session.id, enabled: false)
        XCTAssertEqual(chiefPane.session.isSoloCommanderProvider?(), false)
        XCTAssertEqual(store.conversation(chief.id)?.model, "opus")
    }

    func testCLIToolsIncludesSoloRtkHookScript() {
        XCTAssertTrue(CLITools.names.contains("solo-rtk-hook.py"))
    }

    // MARK: - 7. 審查修正回歸測試（第 3、4、5 點）

    func testSoloSettingsFailureSkipsRtkAndCbmButKeepsModelAndAdvisor() throws {
        let root = try makeTempDir("codenv-solo-settings-fail")
        let toolsBin = root.appendingPathComponent("solo-tools-bin", isDirectory: true)
        let cliBin = root.appendingPathComponent("cli-tools", isDirectory: true)
        let supportDir = root.appendingPathComponent("support", isDirectory: true)
        let accountRoot = root.appendingPathComponent("account-root", isDirectory: true)
        for d in [toolsBin, cliBin, supportDir, accountRoot] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }
        _ = try makeExecutable(in: toolsBin, name: "rtk")
        _ = try makeExecutable(in: toolsBin, name: "codebase-memory-mcp")
        _ = try makeExecutable(in: cliBin, name: "solo-rtk-hook.py")

        let rawPlan = SoloExperiment.buildClaudePlan(
            isCommander: true,
            isSoloMode: true,
            hasLocalEndpoint: false,
            extraArgs: [],
            conversationID: "conv-fail-settings",
            workingDirectory: root.path,
            toolsBinDir: toolsBin.path,
            supportDir: supportDir,
            toolPath: fakeToolPath(cliBin)
        )
        XCTAssertTrue(rawPlan.rtkEnabled)
        XCTAssertTrue(rawPlan.cbmEnabled)
        XCTAssertNotNil(rawPlan.settingsOverlay)

        // (a) 預設帳號路徑：claudeSettingsPath 寫不出（用一般檔擋住設定目錄使其回 nil）-> 整套略過 rtk 與 cbm，只保留 --model sonnet --advisor opus，聊天室照常啟動
        let blockingFile = root.appendingPathComponent("not-a-directory")
        try Data("block".utf8).write(to: blockingFile)
        let defaultLaunch = try XCTUnwrap(ChatSession.prepareClaudeSoloLaunch(
            accountEnvironment: nil,
            mcp: .full,
            localEndpoint: nil,
            storedModel: "opus",
            extra: [],
            soloPlan: rawPlan,
            makeAccountSettings: { _ in nil },
            makeDefaultSettingsPath: { overlay in
                ChatSession.claudeSettingsPath(
                    conversationID: "conv-fail-settings",
                    compactGuard: false,
                    protectSharedMemory: false,
                    sendMessagePrewake: false,
                    toolPath: fakeToolPath(cliBin),
                    directory: blockingFile,
                    soloOverlay: overlay
                )
            }
        ))
        XCTAssertNil(defaultLaunch.settingsArg)
        XCTAssertEqual(defaultLaunch.modelArgs, ["--model", "sonnet", "--advisor", "opus"])
        XCTAssertTrue(defaultLaunch.soloPlan.isActive)
        XCTAssertFalse(defaultLaunch.soloPlan.rtkEnabled)
        XCTAssertFalse(defaultLaunch.soloPlan.cbmEnabled)
        XCTAssertTrue(defaultLaunch.mcpArgs.isEmpty)
        XCTAssertTrue(defaultLaunch.soloPlan.extraEnv.isEmpty)
        XCTAssertNil(defaultLaunch.soloPlan.prependPath)
        XCTAssertFalse(defaultLaunch.cbmPromptEnabled)

        // (b) 帳號環境路徑：含 overlay 的 accountSettings 回 nil -> 不可在沒有 deny 的情況下掛 rtk/cbm，應降級並退回原本帳號保護設定
        let envObj = ClaudeEnvironment(root: accountRoot.path, cwd: root.path, fingerprint: Data(), executable: "/bin/sh")
        let accountNilLaunch = try XCTUnwrap(ChatSession.prepareClaudeSoloLaunch(
            accountEnvironment: envObj,
            mcp: .full,
            localEndpoint: nil,
            storedModel: "opus",
            extra: [],
            soloPlan: rawPlan,
            makeAccountSettings: { _ in nil },
            makeDefaultSettingsPath: { _ in nil }
        ))
        XCTAssertNotNil(accountNilLaunch.settingsArg)
        XCTAssertEqual(accountNilLaunch.modelArgs, ["--model", "sonnet", "--advisor", "opus"])
        XCTAssertFalse(accountNilLaunch.soloPlan.rtkEnabled)
        XCTAssertFalse(accountNilLaunch.soloPlan.cbmEnabled)
        XCTAssertTrue(accountNilLaunch.mcpArgs.isEmpty)
        XCTAssertTrue(accountNilLaunch.soloPlan.extraEnv.isEmpty)
        XCTAssertNil(accountNilLaunch.soloPlan.prependPath)
        XCTAssertFalse(accountNilLaunch.cbmPromptEnabled)

        // (c) 帳號環境路徑：含 overlay 的 JSON 導致 protectedSettings 失敗 -> 降級略過 rtk/cbm，退回一般帳號設定並照常啟動（不回 nil）
        let accountThrowLaunch = try XCTUnwrap(ChatSession.prepareClaudeSoloLaunch(
            accountEnvironment: envObj,
            mcp: .full,
            localEndpoint: nil,
            storedModel: "opus",
            extra: [],
            soloPlan: rawPlan,
            makeAccountSettings: { overlay in overlay != nil ? "{not-valid-json" : nil },
            makeDefaultSettingsPath: { _ in nil }
        ))
        XCTAssertNotNil(accountThrowLaunch.settingsArg)
        XCTAssertEqual(accountThrowLaunch.modelArgs, ["--model", "sonnet", "--advisor", "opus"])
        XCTAssertFalse(accountThrowLaunch.soloPlan.rtkEnabled)
        XCTAssertFalse(accountThrowLaunch.soloPlan.cbmEnabled)
        XCTAssertTrue(accountThrowLaunch.mcpArgs.isEmpty)
        XCTAssertTrue(accountThrowLaunch.soloPlan.extraEnv.isEmpty)
        XCTAssertNil(accountThrowLaunch.soloPlan.prependPath)
        XCTAssertFalse(accountThrowLaunch.cbmPromptEnabled)
    }

    func testExtraAppendSystemPromptMergesCbmNoteIntoSingleFlagWhenCbmEnabled() throws {
        let root = try makeTempDir("codenv-solo-extra-prompt")
        let toolsBin = root.appendingPathComponent("solo-tools-bin", isDirectory: true)
        let cliBin = root.appendingPathComponent("cli-tools", isDirectory: true)
        let supportDir = root.appendingPathComponent("support", isDirectory: true)
        let settingsDir = root.appendingPathComponent("claude-settings", isDirectory: true)
        for d in [toolsBin, cliBin, supportDir, settingsDir] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }
        _ = try makeExecutable(in: toolsBin, name: "codebase-memory-mcp")

        let plan = SoloExperiment.buildClaudePlan(
            isCommander: true,
            isSoloMode: true,
            hasLocalEndpoint: false,
            extraArgs: ["--append-system-prompt", "既有系統提示"],
            conversationID: "conv-prompt-1",
            workingDirectory: root.path,
            toolsBinDir: toolsBin.path,
            supportDir: supportDir,
            toolPath: fakeToolPath(cliBin)
        )
        XCTAssertTrue(plan.cbmEnabled)

        let makeSettings: ([String: Any]?) -> String? = { overlay in
            ChatSession.claudeSettingsPath(
                conversationID: "conv-prompt-1",
                compactGuard: false,
                protectSharedMemory: false,
                sendMessagePrewake: false,
                toolPath: self.fakeToolPath(cliBin),
                directory: settingsDir,
                soloOverlay: overlay
            )
        }

        // (a) 兩段式：--append-system-prompt <value>
        let launchTwoArg = try XCTUnwrap(ChatSession.prepareClaudeSoloLaunch(
            accountEnvironment: nil,
            mcp: .full,
            localEndpoint: nil,
            storedModel: nil,
            extra: ["--append-system-prompt", "既有系統提示"],
            soloPlan: plan,
            makeAccountSettings: { _ in nil },
            makeDefaultSettingsPath: makeSettings
        ))
        XCTAssertFalse(launchTwoArg.shouldAddDefaultAppendSystemPrompt, "不應再新增第二個 --append-system-prompt 旗標")
        let twoArgFlags = launchTwoArg.extraArgs.filter { $0 == "--append-system-prompt" || $0.hasPrefix("--append-system-prompt=") }
        XCTAssertEqual(twoArgFlags.count, 1)
        XCTAssertEqual(launchTwoArg.extraArgs.count, 2)
        XCTAssertEqual(launchTwoArg.extraArgs[0], "--append-system-prompt")
        XCTAssertTrue(launchTwoArg.extraArgs[1].contains("既有系統提示"))
        XCTAssertTrue(launchTwoArg.extraArgs[1].contains("查程式結構先用 cbm 工具。"))

        // (b) 等號式：--append-system-prompt=<value>
        let launchEqArg = try XCTUnwrap(ChatSession.prepareClaudeSoloLaunch(
            accountEnvironment: nil,
            mcp: .full,
            localEndpoint: nil,
            storedModel: nil,
            extra: ["--append-system-prompt=等號提示"],
            soloPlan: plan,
            makeAccountSettings: { _ in nil },
            makeDefaultSettingsPath: makeSettings
        ))
        XCTAssertFalse(launchEqArg.shouldAddDefaultAppendSystemPrompt, "等號形式也不應再新增第二個 --append-system-prompt 旗標")
        XCTAssertEqual(launchEqArg.extraArgs.count, 1)
        XCTAssertTrue(launchEqArg.extraArgs[0].hasPrefix("--append-system-prompt="))
        XCTAssertTrue(launchEqArg.extraArgs[0].contains("等號提示"))
        XCTAssertTrue(launchEqArg.extraArgs[0].contains("查程式結構先用 cbm 工具。"))

        // (c) cbm 未載入時，extra 原樣不動
        let launchNoCbm = try XCTUnwrap(ChatSession.prepareClaudeSoloLaunch(
            accountEnvironment: nil,
            mcp: .full,
            localEndpoint: nil,
            storedModel: nil,
            extra: ["--append-system-prompt", "既有系統提示"],
            soloPlan: .inactive,
            makeAccountSettings: { _ in nil },
            makeDefaultSettingsPath: makeSettings
        ))
        XCTAssertFalse(launchNoCbm.shouldAddDefaultAppendSystemPrompt)
        XCTAssertEqual(launchNoCbm.extraArgs, ["--append-system-prompt", "既有系統提示"])
    }

    func testRtkEnvironmentIncludesSuppressHookWarningInPlanAndAccountAllowlist() throws {
        let root = try makeTempDir("codenv-solo-rtk-env")
        let toolsBin = root.appendingPathComponent("solo-tools-bin", isDirectory: true)
        let cliBin = root.appendingPathComponent("cli-tools", isDirectory: true)
        let supportDir = root.appendingPathComponent("support", isDirectory: true)
        let accountRoot = root.appendingPathComponent("account-root", isDirectory: true)
        for d in [toolsBin, cliBin, supportDir, accountRoot] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }
        _ = try makeExecutable(in: toolsBin, name: "rtk")
        _ = try makeExecutable(in: cliBin, name: "solo-rtk-hook.py")

        let plan = SoloExperiment.buildClaudePlan(
            isCommander: true,
            isSoloMode: true,
            hasLocalEndpoint: false,
            extraArgs: [],
            conversationID: "conv-rtk-warn",
            workingDirectory: root.path,
            toolsBinDir: toolsBin.path,
            supportDir: supportDir,
            toolPath: fakeToolPath(cliBin)
        )
        XCTAssertTrue(plan.rtkEnabled)
        XCTAssertEqual(plan.extraEnv["RTK_SUPPRESS_HOOK_WARNING"], "1")

        var env: [String: String] = [:]
        ChatSession.applySoloEnvironment(to: &env, soloPlan: plan)
        XCTAssertEqual(env["RTK_SUPPRESS_HOOK_WARNING"], "1")

        let envObj = ClaudeEnvironment(root: accountRoot.path, cwd: root.path, fingerprint: Data(), executable: "/bin/sh")
        let resolved = envObj.variables(adding: plan.extraEnv, prependingPath: plan.prependPath)
        XCTAssertEqual(resolved["RTK_SUPPRESS_HOOK_WARNING"], "1")
    }

    func testSoloInactiveMatchesMainForEqualsFormSettingsAndAppendSystemPrompt() throws {
        let root = try makeTempDir("codenv-solo-inactive-equals")
        let toolsBin = root.appendingPathComponent("solo-tools-bin", isDirectory: true)
        let cliBin = root.appendingPathComponent("cli-tools", isDirectory: true)
        let supportDir = root.appendingPathComponent("support", isDirectory: true)
        let settingsDir = root.appendingPathComponent("claude-settings", isDirectory: true)
        for d in [toolsBin, cliBin, supportDir, settingsDir] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }
        _ = try makeExecutable(in: toolsBin, name: "rtk")
        _ = try makeExecutable(in: toolsBin, name: "codebase-memory-mcp")
        _ = try makeExecutable(in: cliBin, name: "solo-rtk-hook.py")
        _ = try makeExecutable(in: cliBin, name: "compact-guard.py")
        _ = try makeExecutable(in: cliBin, name: "sendmessage-prewake.py")

        let makeDefaultSettings: ([String: Any]?) -> String? = { overlay in
            ChatSession.claudeSettingsPath(
                conversationID: "conv-inactive-eq",
                compactGuard: true,
                protectSharedMemory: false,
                sendMessagePrewake: true,
                toolPath: self.fakeToolPath(cliBin),
                directory: settingsDir,
                soloOverlay: overlay
            )
        }
        let expectedDefaultSettings = try XCTUnwrap(makeDefaultSettings(nil))

        // (a) solo 不生效時，等號寫法的 --settings=... 與 --append-system-prompt=... 不可略過預設注入（與 main 舊行為逐字一致）
        let inactiveEqSettings = try XCTUnwrap(ChatSession.prepareClaudeSoloLaunch(
            accountEnvironment: nil,
            mcp: .full,
            localEndpoint: nil,
            storedModel: "opus",
            extra: ["--settings=/tmp/custom.json"],
            soloPlan: .inactive,
            makeAccountSettings: { _ in nil },
            makeDefaultSettingsPath: makeDefaultSettings
        ))
        XCTAssertEqual(inactiveEqSettings.settingsArg, expectedDefaultSettings, "solo 不生效時 --settings=... 不應略過預設 --settings 注入")
        XCTAssertTrue(inactiveEqSettings.shouldAddDefaultAppendSystemPrompt)
        XCTAssertEqual(inactiveEqSettings.extraArgs, ["--settings=/tmp/custom.json"])

        let inactiveEqPrompt = try XCTUnwrap(ChatSession.prepareClaudeSoloLaunch(
            accountEnvironment: nil,
            mcp: .full,
            localEndpoint: nil,
            storedModel: "opus",
            extra: ["--append-system-prompt=等號提示"],
            soloPlan: .inactive,
            makeAccountSettings: { _ in nil },
            makeDefaultSettingsPath: makeDefaultSettings
        ))
        XCTAssertEqual(inactiveEqPrompt.settingsArg, expectedDefaultSettings)
        XCTAssertTrue(inactiveEqPrompt.shouldAddDefaultAppendSystemPrompt, "solo 不生效時 --append-system-prompt=... 不應略過預設系統提示注入")
        XCTAssertEqual(inactiveEqPrompt.extraArgs, ["--append-system-prompt=等號提示"])

        let inactiveBothEq = try XCTUnwrap(ChatSession.prepareClaudeSoloLaunch(
            accountEnvironment: nil,
            mcp: .full,
            localEndpoint: nil,
            storedModel: "opus",
            extra: ["--settings=/tmp/custom.json", "--append-system-prompt=等號提示"],
            soloPlan: .inactive,
            makeAccountSettings: { _ in nil },
            makeDefaultSettingsPath: makeDefaultSettings
        ))
        XCTAssertEqual(inactiveBothEq.settingsArg, expectedDefaultSettings)
        XCTAssertTrue(inactiveBothEq.shouldAddDefaultAppendSystemPrompt)
        XCTAssertEqual(inactiveBothEq.extraArgs, ["--settings=/tmp/custom.json", "--append-system-prompt=等號提示"])

        // (b) solo 不生效時，分開傳值的旗標仍照 main 舊行為略過
        let inactiveSplitBoth = try XCTUnwrap(ChatSession.prepareClaudeSoloLaunch(
            accountEnvironment: nil,
            mcp: .full,
            localEndpoint: nil,
            storedModel: "opus",
            extra: ["--settings", "/tmp/custom.json", "--append-system-prompt", "分開提示"],
            soloPlan: .inactive,
            makeAccountSettings: { _ in nil },
            makeDefaultSettingsPath: makeDefaultSettings
        ))
        XCTAssertNil(inactiveSplitBoth.settingsArg)
        XCTAssertFalse(inactiveSplitBoth.shouldAddDefaultAppendSystemPrompt)

        // (c) solo 生效時，等號寫法才會被辨識
        let activePlanWithEqSettings = SoloExperiment.buildClaudePlan(
            isCommander: true,
            isSoloMode: true,
            hasLocalEndpoint: false,
            extraArgs: ["--settings=/tmp/custom.json"],
            conversationID: "conv-active-eq-settings",
            workingDirectory: root.path,
            toolsBinDir: toolsBin.path,
            supportDir: supportDir,
            toolPath: fakeToolPath(cliBin)
        )
        let activeEqSettingsLaunch = try XCTUnwrap(ChatSession.prepareClaudeSoloLaunch(
            accountEnvironment: nil,
            mcp: .full,
            localEndpoint: nil,
            storedModel: "opus",
            extra: ["--settings=/tmp/custom.json"],
            soloPlan: activePlanWithEqSettings,
            makeAccountSettings: { _ in nil },
            makeDefaultSettingsPath: makeDefaultSettings
        ))
        XCTAssertNil(activeEqSettingsLaunch.settingsArg, "solo 生效時應辨識 --settings=... 並略過預設 --settings")
        XCTAssertTrue(activeEqSettingsLaunch.soloPlan.isActive)
        XCTAssertFalse(activeEqSettingsLaunch.soloPlan.rtkEnabled)
        XCTAssertFalse(activeEqSettingsLaunch.soloPlan.cbmEnabled)

        let activePlanWithEqPrompt = SoloExperiment.buildClaudePlan(
            isCommander: true,
            isSoloMode: true,
            hasLocalEndpoint: false,
            extraArgs: ["--append-system-prompt=等號提示"],
            conversationID: "conv-active-eq-prompt",
            workingDirectory: root.path,
            toolsBinDir: toolsBin.path,
            supportDir: supportDir,
            toolPath: fakeToolPath(cliBin)
        )
        let activeEqPromptLaunch = try XCTUnwrap(ChatSession.prepareClaudeSoloLaunch(
            accountEnvironment: nil,
            mcp: .full,
            localEndpoint: nil,
            storedModel: "opus",
            extra: ["--append-system-prompt=等號提示"],
            soloPlan: activePlanWithEqPrompt,
            makeAccountSettings: { _ in nil },
            makeDefaultSettingsPath: makeDefaultSettings
        ))
        XCTAssertFalse(activeEqPromptLaunch.shouldAddDefaultAppendSystemPrompt, "solo 生效時應辨識 --append-system-prompt=...")
        XCTAssertEqual(activeEqPromptLaunch.extraArgs.count, 1)
        XCTAssertTrue(activeEqPromptLaunch.extraArgs[0].contains("等號提示"))
        XCTAssertTrue(activeEqPromptLaunch.extraArgs[0].contains(SoloExperiment.cbmPromptNote))
    }
}
