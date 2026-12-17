import Foundation

/// 單聊天室實驗模式的省 token 配件（第一段：Claude 引擎）。
/// 生效條件：總指揮本人、該隊 solo 開著、未用本機端點。
/// 不改任何全域設定（~/.claude、~/.gemini），不新增任何 rtk 的 permissions.allow。
enum SoloExperiment {
    static let rtkBinaryName = "rtk"
    static let rtkHookScriptName = "solo-rtk-hook.py"
    static let cbmBinaryName = "codebase-memory-mcp"
    static let cbmPromptNote = "查程式結構先用 cbm 工具。"

    static let rtkDenyRules: [String] = [
        "Bash(rtk bypass:*)",
        "Bash(rtk run:*)",
        "Bash(rtk proxy:*)",
        "Bash(rtk git push:*)",
        "Bash(rtk git add:*)",
    ]

    static let cbmAllowRules: [String] = [
        "mcp__cbm__index_repository",
        "mcp__cbm__index_status",
        "mcp__cbm__search_graph",
        "mcp__cbm__search_code",
        "mcp__cbm__trace_path",
        "mcp__cbm__get_code_snippet",
        "mcp__cbm__get_architecture",
    ]

    static let cbmDenyRules: [String] = [
        "mcp__cbm__delete_project",
        "mcp__cbm__manage_adr",
        "mcp__cbm__ingest_traces",
    ]

    /// 單元測試注入工具目錄（不碰真實 ~/.local/share/codenv-solo-tools/bin）。
    static var toolsBinDirForTest: String?

    /// 預設工具執行檔目錄：~/.local/share/codenv-solo-tools/bin（測試帶 --state-dir 可用 CODENV_SOLO_TOOLS_BIN 覆寫）。
    static var defaultToolsBinDir: String {
        if let override = toolsBinDirForTest, !override.isEmpty { return override }
        if CommandLine.arguments.contains("--state-dir"),
           let envDir = ProcessInfo.processInfo.environment["CODENV_SOLO_TOOLS_BIN"],
           !envDir.isEmpty {
            return envDir
        }
        return Edition.home.appendingPathComponent(".local/share/codenv-solo-tools/bin").path
    }

    static var defaultSupportDir: URL {
        Transcripts.dir.deletingLastPathComponent()
    }

    /// extra（測試用 --chat-args）自帶 --settings 或 --mcp-config／--strict-mcp-config 時，rtk 與 cbm 整套略過。
    static func extraBlocksTools(_ extra: [String]) -> Bool {
        extra.contains { arg in
            arg == "--settings" || arg.hasPrefix("--settings=")
                || arg == "--mcp-config" || arg.hasPrefix("--mcp-config=")
                || arg == "--strict-mcp-config" || arg.hasPrefix("--strict-mcp-config=")
        }
    }

    private static func isRegularExecutable(_ path: String) -> Bool {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue else {
            return false
        }
        return FileManager.default.isExecutableFile(atPath: path)
    }

    private static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func sanitizedConversationID(_ conversationID: String) -> String {
        let safe = String(conversationID.map { $0.isLetter || $0.isNumber || $0 == "-" ? $0 : "_" }.prefix(80))
        return safe.isEmpty ? UUID().uuidString : safe
    }

    struct ClaudePlan {
        let isActive: Bool
        let modelArgs: [String]
        let settingsOverlay: [String: Any]?
        let mcpConfigArgs: [String]
        let extraEnv: [String: String]
        let prependPath: String?
        let cbmEnabled: Bool
        let rtkEnabled: Bool

        var withoutTools: ClaudePlan {
            ClaudePlan(
                isActive: isActive,
                modelArgs: modelArgs,
                settingsOverlay: nil,
                mcpConfigArgs: [],
                extraEnv: [:],
                prependPath: nil,
                cbmEnabled: false,
                rtkEnabled: false
            )
        }

        static let inactive = ClaudePlan(
            isActive: false,
            modelArgs: [],
            settingsOverlay: nil,
            mcpConfigArgs: [],
            extraEnv: [:],
            prependPath: nil,
            cbmEnabled: false,
            rtkEnabled: false
        )
    }

    /// 依生效條件、extra 參數與工具存在性組出 Claude 引擎的單聊天室省 token 配件計畫。
    static func buildClaudePlan(
        isCommander: Bool,
        isSoloMode: Bool,
        hasLocalEndpoint: Bool,
        extraArgs: [String],
        conversationID: String,
        workingDirectory: String,
        toolsBinDir: String? = nil,
        supportDir: URL? = nil,
        toolPath: (String) -> String? = { CLITools.path($0) }
    ) -> ClaudePlan {
        guard isCommander && isSoloMode && !hasLocalEndpoint else { return .inactive }

        let modelArgs = ["--model", "sonnet", "--advisor", "opus"]
        if extraBlocksTools(extraArgs) {
            return ClaudePlan(
                isActive: true,
                modelArgs: modelArgs,
                settingsOverlay: nil,
                mcpConfigArgs: [],
                extraEnv: [:],
                prependPath: nil,
                cbmEnabled: false,
                rtkEnabled: false
            )
        }

        let binDir = toolsBinDir ?? defaultToolsBinDir
        let stateDir = supportDir ?? defaultSupportDir
        let fm = FileManager.default

        var preToolUseHooks: [[String: Any]] = []
        var allowRules: [String] = []
        var denyRules: [String] = []
        var extraEnv: [String: String] = [:]
        var prependPath: String? = nil
        var mcpConfigArgs: [String] = []
        var rtkEnabled = false
        var cbmEnabled = false

        // 2. rtk
        let rtkBinPath = (binDir as NSString).appendingPathComponent(rtkBinaryName)
        if isRegularExecutable(rtkBinPath), let hookScript = toolPath(rtkHookScriptName) {
            let rtkDir = stateDir.appendingPathComponent("solo/rtk", isDirectory: true)
            try? fm.createDirectory(at: rtkDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            preToolUseHooks.append([
                "matcher": "Bash",
                "hooks": [[
                    "type": "command",
                    "command": "/usr/bin/python3 \(shellQuote(hookScript)) --engine claude",
                    "timeout": 10
                ] as [String: Any]]
            ])
            denyRules += rtkDenyRules
            extraEnv["RTK_TELEMETRY_DISABLED"] = "1"
            extraEnv["RTK_SUPPRESS_HOOK_WARNING"] = "1"
            extraEnv["RTK_CONFIG_DIR"] = rtkDir.path
            extraEnv["RTK_DB_PATH"] = rtkDir.appendingPathComponent("history.db").path
            prependPath = binDir
            rtkEnabled = true
        }

        // 3. codebase-memory-mcp (cbm)
        let cbmBinPath = (binDir as NSString).appendingPathComponent(cbmBinaryName)
        if isRegularExecutable(cbmBinPath) {
            let cacheDir = stateDir.appendingPathComponent("solo/cbm-cache", isDirectory: true)
            let mcpDir = stateDir.appendingPathComponent("solo/mcp", isDirectory: true)
            try? fm.createDirectory(at: cacheDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let payload: [String: Any] = [
                "mcpServers": [
                    "cbm": [
                        "command": cbmBinPath,
                        "args": [String](),
                        "env": [
                            "CBM_CACHE_DIR": cacheDir.path,
                            "CBM_ALLOWED_ROOT": workingDirectory
                        ]
                    ] as [String: Any]
                ]
            ]
            if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) {
                do {
                    try fm.createDirectory(at: mcpDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                    let configFile = mcpDir.appendingPathComponent("cbm-\(sanitizedConversationID(conversationID)).json")
                    try data.write(to: configFile, options: .atomic)
                    try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configFile.path)
                    mcpConfigArgs = ["--mcp-config", configFile.path]
                    allowRules += cbmAllowRules
                    denyRules += cbmDenyRules
                    cbmEnabled = true
                } catch {
                    // 寫不出設定檔時略過 cbm，聊天室照常啟動
                }
            }
        }

        var overlay: [String: Any] = [:]
        if !preToolUseHooks.isEmpty {
            overlay["hooks"] = ["PreToolUse": preToolUseHooks]
        }
        var permissions: [String: Any] = [:]
        if !allowRules.isEmpty { permissions["allow"] = allowRules }
        if !denyRules.isEmpty { permissions["deny"] = denyRules }
        if !permissions.isEmpty { overlay["permissions"] = permissions }

        return ClaudePlan(
            isActive: true,
            modelArgs: modelArgs,
            settingsOverlay: overlay.isEmpty ? nil : overlay,
            mcpConfigArgs: mcpConfigArgs,
            extraEnv: extraEnv,
            prependPath: prependPath,
            cbmEnabled: cbmEnabled,
            rtkEnabled: rtkEnabled
        )
    }
}
