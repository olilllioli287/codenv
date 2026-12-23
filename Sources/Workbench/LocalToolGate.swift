import AppKit
import Darwin
import Foundation

// 本機／外部模型（LocalBridge）工具安全閘門（00.09.52 v2）：
// 1. 先比對 permissions.deny（合併使用者層 ~/.claude/settings.json 與專案層 <cwd>/.claude/settings*.json）；命中即擋，不跑 hook。
// 2. 再依序執行使用者層 ~/.claude/settings.json 裡 matcher 符合工具名稱的 PreToolUse command hooks（不執行專案層 hooks，避免不可信 repo 或模型寫檔提權）。
// 3. fail-closed 設計：設定檔非 ENOENT 錯誤、JSON／schema／regex／規則解析異常、未支援 hook type、非 0 exit（含 1、126、127 等非 2 結束碼，刻意比 Claude Code 更嚴）、
//    exit 0 但 `{` 開頭非合法 JSON、逾時、啟動失敗一律擋下。
// 4. Bash 指令的判定分三級（有 Bash deny 規則時才分）：
//    擋＝還原後（剝 shell 保留字、nohup／env 這類前綴、完整路徑、引號、sh -c 的固定字串）確定命中 deny。
//    放行＝整串都看得懂（inspectBash），而且字面上湊不出任何 deny 規則（mentionsRule）。
//    其餘一律強制詢問（.ask）並寫明原因；不求把 shell 解析完整，看不懂就問。
// 5. 仍擋不到的：另外寫成腳本再執行、python -c／awk／osascript 之類其他語言自己組出來的指令、硬碟上早就存在的 git 別名與 repo 設定、
//    透過 Bash 重導向修改受保護檔案；須仰賴 PreToolUse hooks。

enum LocalToolGate {

    // MARK: - 公開常數與測試掛鉤

    static let defaultHookTimeoutSeconds: TimeInterval = 30
    static let maxHookTimeoutSeconds: TimeInterval = 60
    static let defaultKillGraceSeconds: TimeInterval = 0.5
    static let defaultDrainGraceSeconds: TimeInterval = 0.25
    static let maxStdoutBytes = 1024 * 1024
    static let maxStderrBytes = 256 * 1024
    static let maxSettingsFileBytes = 16 * 1024 * 1024

    static var defaultUserSettingsPath: String {
        ClaudeSessions.home.appendingPathComponent("settings.json").path
    }

    /// 測試掛鉤（僅帶 --state-dir 的實例與單元測試）：指定假使用者層 settings.json 路徑；設定後絕不讀真實 ~/.claude/settings.json。
    static var testUserSettingsPath: String? = {
        let a = CommandLine.arguments
        guard a.contains("--state-dir") else { return nil }
        if let i = a.firstIndex(of: "--claude-settings-file"), i + 1 < a.count, !a[i + 1].isEmpty {
            return a[i + 1]
        }
        if let i = a.firstIndex(of: "--claude-home"), i + 1 < a.count, !a[i + 1].isEmpty {
            return (a[i + 1] as NSString).appendingPathComponent("settings.json")
        }
        return nil
    }()

    static func isXCTestProcess(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        isTestProcess: Bool = NSClassFromString("XCTestCase") != nil
    ) -> Bool {
        environment["XCTestConfigurationFilePath"] != nil || isTestProcess
    }

    /// 決定要讀哪一份使用者層 settings.json；回 nil 表示不讀（xctest 預設與未給假路徑的 --state-dir 實例）。
    static func resolveUserSettingsPath(
        overridePath: String? = nil,
        defaultPath: String = defaultUserSettingsPath,
        arguments: [String] = CommandLine.arguments,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        isTestProcess: Bool = NSClassFromString("XCTestCase") != nil,
        testPathOverride: String? = testUserSettingsPath
    ) -> String? {
        if let overridePath { return overridePath }
        if let testPathOverride { return testPathOverride }
        if arguments.contains("--state-dir") { return nil }
        if isXCTestProcess(environment: environment, isTestProcess: isTestProcess) { return nil }
        return defaultPath
    }

    /// 檢查 `<cwd>/.claude` 是否明確不存在（ENOENT）；僅供 xctest 在沒有任何設定檔時的同步相容路徑判斷，
    /// 任何非 ENOENT 狀態（存在、壞 symlink、無權限、檔案而非目錄）一律回 false，改走完整背景閘門（fail-closed）。
    static func isDotClaudeDefinitelyAbsent(in directory: String) -> Bool {
        let dotClaude = (directory as NSString).appendingPathComponent(".claude")
        var st = stat()
        if Darwin.lstat(dotClaude, &st) == 0 {
            return false
        }
        return errno == ENOENT
    }

    /// 判斷目前是否處於測試／假設定隔離模式（不得從任何路徑讀到真實 `~/.claude`）。
    static func shouldIsolateFromUserClaude(
        userSettingsPath: String?,
        homeDirectory: String = NSHomeDirectory(),
        arguments: [String] = CommandLine.arguments,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        isTestProcess: Bool = NSClassFromString("XCTestCase") != nil,
        testPathOverride: String? = testUserSettingsPath
    ) -> Bool {
        if isXCTestProcess(environment: environment, isTestProcess: isTestProcess) { return true }
        if arguments.contains("--state-dir") { return true }
        if testPathOverride != nil { return true }
        guard let userSettingsPath else { return true }
        let defaultUser = LocalBridge.kernelResolvedPath(
            (homeDirectory as NSString).appendingPathComponent(".claude/settings.json")
        )
        let givenUser = LocalBridge.kernelResolvedPath(userSettingsPath)
        return !givenUser.utf8.elementsEqual(defaultUser.utf8)
    }

    /// 檢查候選路徑（字面或解析過 symlink 後）是否落在受保護的 `<home>/.claude` 目錄本身或底下。
    private static func isPathInsideDirectory(_ candidate: String, directory: String) -> Bool {
        func contains(_ target: String, in base: String) -> Bool {
            let normBase = base.hasSuffix("/") && base != "/" ? String(base.dropLast()) : base
            if target.utf8.elementsEqual(normBase.utf8) { return true }
            let prefix = normBase == "/" ? "/" : normBase + "/"
            return target.utf8.starts(with: prefix.utf8)
        }
        let lexCandidate = lexicalStandardizedPath(candidate)
        let lexBase = lexicalStandardizedPath(directory)
        if contains(lexCandidate, in: lexBase) { return true }
        let resolvedCandidate = LocalBridge.kernelResolvedPath(candidate)
        let resolvedBase = LocalBridge.kernelResolvedPath(directory)
        return contains(resolvedCandidate, in: resolvedBase)
    }

    private static func isInsideProtectedUserClaude(
        _ candidate: String,
        homeDirectory: String,
        realHomeDirectory: String = NSHomeDirectory()
    ) -> Bool {
        let configuredClaude = (homeDirectory as NSString).appendingPathComponent(".claude")
        if isPathInsideDirectory(candidate, directory: configuredClaude) {
            return true
        }
        if !realHomeDirectory.utf8.elementsEqual(homeDirectory.utf8) {
            let realClaude = (realHomeDirectory as NSString).appendingPathComponent(".claude")
            if isPathInsideDirectory(candidate, directory: realClaude) {
                return true
            }
        }
        return false
    }

    // MARK: - 決策型別

    enum Decision: Equatable {
        case allow
        /// PreToolUse hook 回傳 permissionDecision == "ask"：強制跳確認框（即使 bypass／永遠允許／auto）。
        case ask(reason: String?)
        /// 擋下工具；stopTurn == true（hook 回 continue: false）時中止本輪、不跑同批剩餘工具、不再送下一輪。
        case block(reason: String, stopTurn: Bool, logDetail: String)
        /// 使用者中斷或聊天室關閉時取消等待。
        case cancelled
    }

    enum GateError: Error, Equatable {
        case message(String)

        var text: String {
            switch self {
            case .message(let s): return s
            }
        }
    }

    // MARK: - 路徑標準化與 .claude/ 檢查

    /// 只折疊 `.`、`..` 與多餘斜線，不解開 symlink（保留原始路徑給規則雙軌比對）。
    static func lexicalStandardizedPath(_ raw: String) -> String {
        guard !raw.isEmpty else { return "/" }
        var stack: [String] = []
        for comp in (raw as NSString).pathComponents {
            if comp == "/" || comp == "." || comp.isEmpty { continue }
            if comp == ".." {
                if !stack.isEmpty { stack.removeLast() }
                continue
            }
            stack.append(comp)
        }
        return stack.isEmpty ? "/" : "/" + stack.joined(separator: "/")
    }

    /// 路徑的任一段是否為 `.claude`（大小寫不敏感，對應 macOS APFS 預設大小寫不敏感）。
    static func pathContainsDotClaude(_ path: String) -> Bool {
        for comp in (path as NSString).pathComponents {
            if comp.lowercased() == ".claude" {
                return true
            }
        }
        return false
    }

    /// 「接受修改」不能自動放行的寫入目標：`.claude`（權限與 hook 設定）與 `.git`
    /// （config 的 core.fsmonitor／sshCommand、hooks/ 會讓之後任何一次 git 執行裡面寫的指令；worktree 的 `.git` 檔可改指到別的 gitdir）。
    /// 各橋接共用，新增保護項目只改這裡。
    static func isProtectedFromAutoWrite(_ path: String) -> Bool {
        pathContainsDotClaude(path) || (path as NSString).pathComponents.contains { $0.lowercased() == ".git" }
    }

    /// 依 v2 #2 準備送給 hook 的 tool_input：Read／Write／Edit 的 file_path 一律先經 LocalBridge.path 展開成絕對路徑，
    /// 再經 LocalBridge.kernelResolvedPath 解析（避免 ~、../../ 或 symlink 繞過 hook 的字串前綴檢查）。
    static func prepareHookToolInput(toolName: String, toolInput: [String: Any], cwd: String) -> [String: Any] {
        guard toolName == "Read" || toolName == "Write" || toolName == "Edit",
              let raw = toolInput["file_path"] as? String, !raw.isEmpty else {
            return toolInput
        }
        var updated = toolInput
        let expanded = LocalBridge.path(toolInput, cwd)
        updated["file_path"] = LocalBridge.kernelResolvedPath(expanded)
        return updated
    }

    static func buildHookStdinPayload(
        sessionID: String,
        transcriptPath: String,
        cwd: String,
        toolName: String,
        toolInput: [String: Any],
        permissionMode: String?
    ) -> [String: Any] {
        let modeString: String
        if let m = permissionMode, !m.isEmpty {
            modeString = m
        } else {
            modeString = "default"
        }
        return [
            "session_id": sessionID,
            "transcript_path": transcriptPath,
            "cwd": cwd,
            "hook_event_name": "PreToolUse",
            "tool_name": toolName,
            "tool_input": prepareHookToolInput(toolName: toolName, toolInput: toolInput, cwd: cwd),
            "permission_mode": modeString,
        ]
    }

    static func hookEnvironment(
        cwd: String,
        baseEntries: [String] = Workspace.environment()
    ) -> [String: String] {
        var env: [String: String] = [:]
        for kv in baseEntries {
            if let i = kv.firstIndex(of: "=") {
                env[String(kv[..<i])] = String(kv[kv.index(after: i)...])
            }
        }
        if env["HOME"] == nil || env["HOME"]?.isEmpty == true {
            env["HOME"] = NSHomeDirectory()
        }
        env["CLAUDE_PROJECT_DIR"] = cwd
        return env
    }

    // MARK: - 規則解析與比對（permissions.deny）

    enum FileTool: String, Equatable {
        case read = "Read"
        case write = "Write"
        case edit = "Edit"

        func applies(to toolName: String) -> Bool {
            switch self {
            case .read: return toolName == "Read"
            case .write: return toolName == "Write"
            // Claude Code：Edit 規則同時涵蓋寫檔工具（Edit 與 Write）
            case .edit: return toolName == "Edit" || toolName == "Write"
            }
        }
    }

    struct ParsedDenyRule {
        enum Kind {
            case bashAll
            case bashRegex(NSRegularExpression)
            case fileAll(FileTool)
            case fileRegexes(FileTool, [NSRegularExpression])
        }
        let raw: String
        let sourceLabel: String
        let kind: Kind
        /// Bash 規則去掉結尾的 `:*`／` *` 之後的本體（`git add -A:*` → `git add -A`）
        var bashBody = ""
        /// 規則的關鍵字（`git`、`add`、`-A`），各自可在字串任何地方找到就算。folded：拿 foldedCase 過的字串比
        var bashKeywords: [(regex: NSRegularExpression, folded: Bool)] = []
    }

    private static let managedTools: Set<String> = ["Read", "Write", "Edit", "Bash"]

    /// 解析單條 permissions.deny 規則。
    /// - 屬於 Read／Write／Edit／Bash 但格式無法解析 → 回 `.failure`（fail-closed，v2 #5）。
    /// - 其他工具（例如 mcp__*、WebFetch、Task 等）→ 回 `.success(nil)` 略過。
    static func parseDenyRule(
        _ rawRule: String,
        sourceLabel: String,
        settingsDirectory: String,
        projectDirectory: String?,
        cwd: String,
        homeDirectory: String = NSHomeDirectory()
    ) -> Result<ParsedDenyRule?, GateError> {
        let trimmed = rawRule.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            EventLog.log("本機模型", "略過空白的 permissions.deny 規則（來源：\(sourceLabel)）")
            return .success(nil)
        }
        if rawRule.contains("\0") {
            return .failure(.message("deny 規則含非法空字元（來源：\(sourceLabel)）"))
        }

        // 取出開頭識別字（英數底線減號）以判斷是否針對 Read／Write／Edit／Bash
        let leadingToken = String(trimmed.prefix(while: { ch in
            ch.isASCII && (ch.isLetter || ch.isNumber || ch == "_" || ch == "-")
        }))

        if !managedTools.contains(leadingToken) {
            // 非 Read/Write/Edit/Bash 工具規則（如 mcp__*、WebFetch(...)）：若連識別字都沒有則記 log，一律略過
            if leadingToken.isEmpty {
                EventLog.log("本機模型", "略過無法辨識工具名的 deny 規則「\(trimmed.prefix(60))」（來源：\(sourceLabel)）")
            }
            return .success(nil)
        }

        // 整個工具擋（無括號）：例如 "Bash"、"Read"、"Write"、"Edit"
        if trimmed == leadingToken {
            switch leadingToken {
            case "Bash":
                return .success(ParsedDenyRule(raw: rawRule, sourceLabel: sourceLabel, kind: .bashAll))
            case "Read":
                return .success(ParsedDenyRule(raw: rawRule, sourceLabel: sourceLabel, kind: .fileAll(.read)))
            case "Write":
                return .success(ParsedDenyRule(raw: rawRule, sourceLabel: sourceLabel, kind: .fileAll(.write)))
            case "Edit":
                return .success(ParsedDenyRule(raw: rawRule, sourceLabel: sourceLabel, kind: .fileAll(.edit)))
            default:
                return .success(nil)
            }
        }

        // 帶條件規則必須嚴格是 ToolName(pattern) 形式
        let afterTool = trimmed.dropFirst(leadingToken.count)
        guard afterTool.first == "(", afterTool.last == ")", afterTool.count >= 2 else {
            return .failure(.message("無法解析 \(leadingToken) deny 規則「\(rawRule)」（來源：\(sourceLabel)）"))
        }
        let inner = String(afterTool.dropFirst().dropLast())
        if inner.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .failure(.message("\(leadingToken) deny 規則條件為空「\(rawRule)」（來源：\(sourceLabel)）"))
        }

        if leadingToken == "Bash" {
            switch compileBashDenyPattern(inner, rawRule: rawRule, sourceLabel: sourceLabel) {
            case .success(let regex):
                let hints = bashRuleHints(inner)
                return .success(ParsedDenyRule(raw: rawRule, sourceLabel: sourceLabel, kind: .bashRegex(regex), bashBody: hints.body, bashKeywords: hints.keywords))
            case .failure(let err):
                return .failure(err)
            }
        }

        guard let fileTool = FileTool(rawValue: leadingToken) else {
            return .failure(.message("無法辨識檔案工具 deny 規則「\(rawRule)」（來源：\(sourceLabel)）"))
        }
        switch compileFileDenyPatterns(
            inner,
            rawRule: rawRule,
            sourceLabel: sourceLabel,
            settingsDirectory: settingsDirectory,
            projectDirectory: projectDirectory,
            cwd: cwd,
            homeDirectory: homeDirectory
        ) {
        case .success(let regexes):
            return .success(ParsedDenyRule(raw: rawRule, sourceLabel: sourceLabel, kind: .fileRegexes(fileTool, regexes)))
        case .failure(let err):
            return .failure(err)
        }
    }

    // MARK: - Bash 規則編譯與指令預處理／切段（v2 #3）

    private static func collapseHorizontalWhitespace(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count)
        var inSpace = false
        for ch in s {
            if ch == " " || ch == "\t" {
                if !inSpace {
                    out.append(" ")
                    inSpace = true
                }
            } else {
                inSpace = false
                out.append(ch)
            }
        }
        return out
    }

    private static func wildcardToRegexBody(_ pattern: String) -> String {
        var out = ""
        for ch in pattern {
            if ch == "*" {
                out += ".*"
            } else {
                out += NSRegularExpression.escapedPattern(for: String(ch))
            }
        }
        return out
    }

    /// macOS 的磁碟預設不分大小寫：`/bin/ECHO`、`KILLALL` 跑的是同一個執行檔（連 `K` 這種看起來一樣的字母也是）
    static func foldedCase(_ s: String) -> String { s.folding(options: .caseInsensitive, locale: nil) }

    /// 規則或指令的第幾個字要不分大小寫：指令名稱（第一個）與像路徑的字。選項與子指令照舊區分（`pkill -F` 跟 `-f` 不同）
    private static func ignoresCase(_ word: some StringProtocol, at index: Int) -> Bool {
        index == 0 || (!word.hasPrefix("-") && word.contains { $0 == "/" || $0 == "." })
    }

    private static func bashRuleRegexBody(_ rule: String) -> String {
        rule.split(separator: " ", omittingEmptySubsequences: false).enumerated().map { i, word in
            ignoresCase(word, at: i) ? "(?i:" + wildcardToRegexBody(String(word)) + ")" : wildcardToRegexBody(String(word))
        }.joined(separator: " ")
    }

    /// 編譯 Bash(...) 規則（v2 #3）：
    /// - `prefix:*`：詞邊界＝結尾或空白
    /// - `prefix *`：詞邊界＝結尾或空白
    /// - 中段與前後 `*`、完整指令：regex 開 dotMatchesLineSeparators
    static func compileBashDenyPattern(
        _ inner: String,
        rawRule: String,
        sourceLabel: String
    ) -> Result<NSRegularExpression, GateError> {
        let normalizedLine = inner
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\\\n", with: "")
        let pattern: String

        if normalizedLine.hasSuffix(":*") {
            let prefixRaw = String(normalizedLine.dropLast(2))
            let prefix = collapseHorizontalWhitespace(prefixRaw).trimmingCharacters(in: .whitespaces)
            guard !prefix.isEmpty else {
                return .failure(.message("Bash deny 規則前綴為空「\(rawRule)」（來源：\(sourceLabel)）"))
            }
            pattern = "^" + bashRuleRegexBody(prefix) + "(?:\\s.*)?$"
        } else if normalizedLine.hasSuffix(" *") || normalizedLine.hasSuffix("\t*") {
            let prefixRaw = String(normalizedLine.dropLast(2))
            let prefix = collapseHorizontalWhitespace(prefixRaw).trimmingCharacters(in: .whitespaces)
            if prefix.isEmpty {
                // 例如 `Bash( *)`
                pattern = "^" + bashRuleRegexBody(collapseHorizontalWhitespace(normalizedLine)) + "$"
            } else {
                pattern = "^" + bashRuleRegexBody(prefix) + "(?:\\s.*)?$"
            }
        } else {
            let collapsed = collapseHorizontalWhitespace(normalizedLine).trimmingCharacters(in: .whitespaces)
            guard !collapsed.isEmpty else {
                return .failure(.message("Bash deny 規則為空「\(rawRule)」（來源：\(sourceLabel)）"))
            }
            pattern = "^" + bashRuleRegexBody(collapsed) + "$"
        }

        do {
            let regex = try NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators])
            return .success(regex)
        } catch {
            return .failure(.message("Bash deny 規則編譯失敗「\(rawRule)」（來源：\(sourceLabel)）：\(error.localizedDescription)"))
        }
    }

    private static func bashRuleHints(_ inner: String) -> (body: String, keywords: [(regex: NSRegularExpression, folded: Bool)]) {
        var body = collapseHorizontalWhitespace(joinBashLineContinuations(inner)).trimmingCharacters(in: .whitespaces)
        if body.hasSuffix(":*") || body.hasSuffix(" *") { body = String(body.dropLast(2)) }
        let keywords: [(regex: NSRegularExpression, folded: Bool)] = withoutQuoting(body).split(separator: " ").enumerated().compactMap { i, word in
            let folded = ignoresCase(word, at: i)
            let core = (folded ? foldedCase(String(word)) : String(word)).trimmingCharacters(in: CharacterSet(charactersIn: "*"))
            guard !core.isEmpty else { return nil }
            // 頭尾要斷在字的邊界（fix-killall-2 不算提到 killall）；規則自己寫了 * 的那一側不用
            let regex = try? NSRegularExpression(pattern: (word.hasPrefix("*") ? "" : "(?<![A-Za-z0-9_.-])") + wildcardToRegexBody(core) +
                                                (word.hasSuffix("*") ? "" : #"(?![A-Za-z0-9_-]|\.[A-Za-z0-9])"#), options: [.dotMatchesLineSeparators])
            return regex.map { ($0, folded) }
        }
        return (body, keywords)
    }

    private static func withoutQuoting(_ s: String, backslash: String = "") -> String {
        s.replacingOccurrences(of: "'", with: "").replacingOccurrences(of: "\"", with: "").replacingOccurrences(of: "\\", with: backslash)
    }

    /// 統一換行並合併反斜線續行（僅在前面是奇數個反斜線時才合併，避免 `\\`＋換行被誤併）。
    private static func joinBashLineContinuations(_ command: String) -> String {
        let unified = command
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let chars = Array(unified)
        var out = ""
        out.reserveCapacity(chars.count)
        var i = 0
        while i < chars.count {
            if chars[i] == "\\", i + 1 < chars.count, chars[i + 1] == "\n" {
                // 算前面連續反斜線數（加上目前這個是奇數＝未跳脫的續行反斜線）
                var bsCount = 1
                var k = i - 1
                while k >= 0 && chars[k] == "\\" {
                    bsCount += 1
                    k -= 1
                }
                if bsCount % 2 == 1 {
                    i += 2
                    continue
                }
            }
            out.append(chars[i])
            i += 1
        }
        return out
    }

    /// 預處理 Bash 指令（v2 #3）：統一換行、合併反斜線續行（\\\n）、折疊水平空白。
    static func preprocessBashCommand(_ command: String) -> String {
        collapseHorizontalWhitespace(joinBashLineContinuations(command))
    }

    /// 產出所有要比對的 Bash 候選字串（整串＋各切段＋剝除包裝後＋抽出 `$(...)` 與反引號內容）。
    /// 若巢狀深度超過上限則回 `.failure`（fail-closed）。
    static func extractBashCandidates(_ command: String) -> Result<[String], GateError> {
        analyzeBash(command).map(\.candidates)
    }

    /// 同上，另外帶出「看不準、要問使用者」的部分（見 BashAnalysis）。
    static func analyzeBash(_ command: String) -> Result<BashAnalysis, GateError> {
        var result: [String] = []
        var analysis = BashAnalysis()
        var seen: Set<String> = []
        func add(_ raw: String) {
            let s = collapseHorizontalWhitespace(raw).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !s.isEmpty, seen.insert(s).inserted else { return }
            result.append(s)
        }

        // 先保留原始水平空白做引號／跳脫感知解析（避免 `X=a\  cmd` 的雙空白被提前折疊成單空白），
        // 加入候選清單時才由 add() 折疊水平空白。
        guard !command.utf8.contains(0), !command.contains(where: {
            !$0.isASCII && $0.unicodeScalars.contains { $0.isASCII }
        }) else { return .failure(.message("Bash 指令含無法安全解析的字元")) }
        let lineJoined = joinBashLineContinuations(command)
        switch collectBashCandidates(from: lineJoined, depth: 0, add: add) {
        case .success:
            analysis.candidates = result
            analysis.plain = [withoutQuoting(lineJoined), withoutQuoting(lineJoined, backslash: " ")]
            inspectBash(lineJoined, depth: 0, into: &analysis)
            return .success(analysis)
        case .failure(let err):
            return .failure(err)
        }
    }

    private static let maxBashExtractDepth = 8
    /// 自己產生的詢問理由（不是 hook 給的文字）：確認卡上可以直接顯示
    static let bashDoubtPrefix = "〔codenv〕"

    private static func collectBashCandidates(
        from text: String,
        depth: Int,
        add: (String) -> Void
    ) -> Result<Void, GateError> {
        guard depth <= maxBashExtractDepth else {
            return .failure(.message("Bash 指令巢狀深度超過上限（\(maxBashExtractDepth) 層），拒絕執行（fail-closed）"))
        }
        let trimmedWhole = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedWhole.isEmpty else { return .success(()) }
        add(trimmedWhole)
        // 1. 抽出 $(...) 與反引號 `...` 內容遞迴拆解
        for sub in extractCommandSubstitutions(trimmedWhole) {
            if case .failure(let err) = collectBashCandidates(from: sub, depth: depth + 1, add: add) {
                return .failure(err)
            }
        }

        // 2. 同時取「引號與跳脫感知切段」（讓 `X='a;b' git add -A`、`X=a\;b git add -A` 保持完整以正確剝除環境變數）
        //    與「原始切段」（維持多擋不少擋原則），兩組聯集去重後每段各自 trim 與剝除包裝。
        var allSegments: [String] = []
        var seenSegs: Set<String> = []
        guard let verified = checkedSegments(text) else {
            return .failure(.message("無法安全判讀 Bash 賦值或展開"))
        }
        // 動態產生命令名稱、重導向前綴或無法剝除的賦值，不能當成普通命令放行。
        for segment in verified {
            let body = stripLeadingBashWrappers(segment)
            let head = body.prefix { $0 != " " && $0 != "\t" }
            if head.contains(where: { "$`\\\"'<>*?[".contains($0) }) ||
                (head.contains("=") && body.count > head.count) {
                return .failure(.message("無法安全判讀 Bash 命令前綴"))
            }
        }
        // 還原每段真正會跑的指令；sh -c／eval 的固定字串再拆一次。拆不開的由 inspectBash 判斷要不要問，這裡不擋。
        for segment in verified {
            var nested: [String] = []
            for command in bashSegmentCommands(segment) { resolveBashCommand(command, add: add, nested: &nested) }
            for script in nested {
                _ = collectBashCandidates(from: joinBashLineContinuations(script), depth: depth + 1, add: add)
            }
        }
        for seg in verified + splitBashSegments(trimmedWhole) {
            let trimmedSeg = seg.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedSeg.isEmpty, seenSegs.insert(trimmedSeg).inserted else { continue }
            allSegments.append(trimmedSeg)
        }

        for trimmedSeg in allSegments {
            add(trimmedSeg)
            let stripped = stripLeadingBashWrappers(trimmedSeg)
            if stripped != trimmedSeg, !stripped.isEmpty {
                add(stripped)
                // 剝掉外層 (...) / {...} / VAR=... 後裡面可能還有分隔符，遞迴再拆（超過深度上限一律 fail-closed）
                let innerSegs = splitBashSegmentsQuoteAware(stripped)
                if innerSegs.count > 1 {
                    for inner in innerSegs {
                        if case .failure(let err) = collectBashCandidates(from: inner, depth: depth + 1, add: add) {
                            return .failure(err)
                        }
                    }
                }
            }
        }
        return .success(())
    }

    /// 依 `;`、`&&`、`||`、`|&`、`|`、`&`、`\n` 切段（保留 `>&`、`<&` 等重導向不誤切；原始切段，多擋不少擋）。
    static func splitBashSegments(_ command: String) -> [String] {
        let chars = Array(command)
        var segments: [String] = []
        var current = ""
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            let next: Character? = (i + 1 < chars.count) ? chars[i + 1] : nil
            let prev: Character? = (i > 0) ? chars[i - 1] : nil

            if ch == ";" || ch == "\n" {
                segments.append(current)
                current = ""
                i += 1
            } else if ch == "&" && next == "&" {
                segments.append(current)
                current = ""
                i += 2
            } else if ch == "|" && (next == "|" || next == "&") {
                segments.append(current)
                current = ""
                i += 2
            } else if ch == "|" {
                segments.append(current)
                current = ""
                i += 1
            } else if ch == "&" {
                // 保留 2>&1 / <&0 等 fd 重導向（前面是 > 或 <）以及 &> 重導向（後面是 >）
                if prev == ">" || prev == "<" || next == ">" {
                    current.append(ch)
                    i += 1
                } else {
                    segments.append(current)
                    current = ""
                    i += 1
                }
            } else {
                current.append(ch)
                i += 1
            }
        }
        segments.append(current)
        return segments
    }

    /// 引號與跳脫感知切段：尊重 `\` 跳脫、單引號 `'...'`、ANSI-C `$'...'` 與雙引號 `"..."` 內的分隔符，
    /// 避免 `X='a;b' git add -A` 或 `X=a\;b git add -A` 在變數值裡被提前切斷而逃過環境變數前綴剝除。
    static func splitBashSegmentsQuoteAware(_ command: String) -> [String] {
        checkedSegments(command) ?? [command]
    }

    /// allowVariables：`$X` 之類照樣切段（給 sh -c 的內容用），預設遇到就回 nil
    private static func checkedSegments(_ command: String, allowVariables: Bool = false) -> [String]? {
        let chars = Array(command)
        var segments: [String] = []
        var current = ""
        var i = 0
        var inSingle = false
        var inAnsiSingle = false
        var inDouble = false

        while i < chars.count {
            let ch = chars[i]
            let next: Character? = (i + 1 < chars.count) ? chars[i + 1] : nil
            let prev: Character? = (i > 0) ? chars[i - 1] : nil

            if inSingle {
                current.append(ch)
                if ch == "'" { inSingle = false }
                i += 1
                continue
            }
            if inAnsiSingle {
                if ch == "\\", let n = next {
                    current.append(ch)
                    current.append(n)
                    i += 2
                    continue
                }
                current.append(ch)
                if ch == "'" { inAnsiSingle = false }
                i += 1
                continue
            }
            if allowVariables, let end = scanVariableEnd(chars, from: i) {
                current.append(contentsOf: chars[i..<end])
                i = end
                continue
            }
            // 只接受掃描器可完整消耗的替換。單引號內的字面值已在上方處理。
            if ch == "$" {
                if next == "(" {
                    guard i + 2 < chars.count, chars[i + 2] != "(",
                          scanCommandSubstitutionEnd(chars, from: i) != nil else { return nil }
                } else if inDouble || next != "'" {
                    return nil
                }
            }
            if ch == "`", scanBacktickEnd(chars, from: i) == nil { return nil }
            if ch == "\\", next == nil { return nil }
            if inDouble {
                if ch == "\\", let n = next {
                    current.append(ch)
                    current.append(n)
                    i += 2
                    continue
                }
                if ch == "$" && next == "(", let afterSubst = scanCommandSubstitutionEnd(chars, from: i) {
                    current.append(contentsOf: chars[i..<afterSubst])
                    i = afterSubst
                    continue
                }
                if ch == "`", let afterBt = scanBacktickEnd(chars, from: i) {
                    current.append(contentsOf: chars[i..<afterBt])
                    i = afterBt
                    continue
                }
                current.append(ch)
                if ch == "\"" { inDouble = false }
                i += 1
                continue
            }

            // 陣列、程序替換與大括號展開可能跨越空白，不以第一個空白猜測賦值終點。
            if next == "(", ch == "=" || ch == "<" || ch == ">" { return nil }
            if ch == "{" || ch == ">" || ch == "<", current.contains("=") { return nil }
            // 未在引號內
            if ch == "\\", let n = next {
                current.append(ch)
                current.append(n)
                i += 2
                continue
            }
            if ch == "$" && next == "'" {
                current.append(ch)
                current.append("'")
                inAnsiSingle = true
                i += 2
                continue
            }
            if ch == "'" {
                current.append(ch)
                inSingle = true
                i += 1
                continue
            }
            if ch == "\"" {
                current.append(ch)
                inDouble = true
                i += 1
                continue
            }
            if ch == "$" && next == "(", let afterSubst = scanCommandSubstitutionEnd(chars, from: i) {
                current.append(contentsOf: chars[i..<afterSubst])
                i = afterSubst
                continue
            }
            if ch == "`", let afterBt = scanBacktickEnd(chars, from: i) {
                current.append(contentsOf: chars[i..<afterBt])
                i = afterBt
                continue
            }

            if ch == ";" || ch == "\n" {
                segments.append(current)
                current = ""
                i += 1
            } else if ch == "&" && next == "&" {
                segments.append(current)
                current = ""
                i += 2
            } else if ch == "|" && (next == "|" || next == "&") {
                segments.append(current)
                current = ""
                i += 2
            } else if ch == "|" {
                segments.append(current)
                current = ""
                i += 1
            } else if ch == "&" {
                if prev == ">" || prev == "<" || next == ">" {
                    current.append(ch)
                    i += 1
                } else {
                    segments.append(current)
                    current = ""
                    i += 1
                }
            } else {
                current.append(ch)
                i += 1
            }
        }
        guard !inSingle, !inAnsiSingle, !inDouble else { return nil }
        segments.append(current)
        return segments
    }

    private static func isBashIdentStart(_ ch: Character) -> Bool {
        ch.isASCII && (ch.isLetter || ch == "_")
    }

    private static func isBashIdentContinue(_ ch: Character) -> Bool {
        ch.isASCII && (ch.isLetter || ch.isNumber || ch == "_")
    }

    /// 掃描段首一個 `VAR=值 ` 或 `VAR+=值 ` 環境變數賦值（支援 `\x` 跳脫空白、`'...'`、`$'...'`、`"..."`、`$(...)`、反引號與混接片段）。
    private static func stripOneLeadingEnvAssignment(from s: String) -> String? {
        let chars = Array(s)
        var i = 0
        guard i < chars.count, isBashIdentStart(chars[i]) else { return nil }
        i += 1
        while i < chars.count && isBashIdentContinue(chars[i]) { i += 1 }
        if i < chars.count && chars[i] == "+" {
            i += 1
        }
        guard i < chars.count && chars[i] == "=" else { return nil }
        i += 1

        while i < chars.count {
            let ch = chars[i]
            if ch == " " || ch == "\t" {
                break
            }
            if ch == "\\" {
                if i + 1 < chars.count {
                    i += 2
                } else {
                    i += 1
                }
            } else if ch == "'" {
                i += 1
                while i < chars.count && chars[i] != "'" { i += 1 }
                guard i < chars.count else { return nil }
                i += 1
            } else if ch == "$" && i + 1 < chars.count && chars[i + 1] == "'" {
                i += 2
                while i < chars.count {
                    if chars[i] == "\\" && i + 1 < chars.count {
                        i += 2
                        continue
                    }
                    if chars[i] == "'" { break }
                    i += 1
                }
                guard i < chars.count else { return nil }
                i += 1
            } else if ch == "\"" {
                i += 1
                while i < chars.count {
                    if chars[i] == "\\" && i + 1 < chars.count {
                        i += 2
                        continue
                    }
                    if chars[i] == "$" && i + 1 < chars.count && chars[i + 1] == "(" {
                        guard let afterSubst = scanCommandSubstitutionEnd(chars, from: i) else { return nil }
                        i = afterSubst
                        continue
                    }
                    if chars[i] == "`" {
                        guard let afterBt = scanBacktickEnd(chars, from: i) else { return nil }
                        i = afterBt
                        continue
                    }
                    if chars[i] == "\"" { break }
                    i += 1
                }
                guard i < chars.count else { return nil }
                i += 1
            } else if ch == "$" && i + 1 < chars.count && chars[i + 1] == "(" {
                guard let afterSubst = scanCommandSubstitutionEnd(chars, from: i) else { return nil }
                i = afterSubst
            } else if ch == "`" {
                guard let afterBt = scanBacktickEnd(chars, from: i) else { return nil }
                i = afterBt
            } else {
                i += 1
            }
        }

        let wsStart = i
        while i < chars.count && (chars[i] == " " || chars[i] == "\t") {
            i += 1
        }
        guard i > wsStart, i < chars.count else { return nil }
        return String(chars[i...])
    }

    /// 剝除段首的 `(`、`{`、對應或孤立尾端 `)`/`}`，以及 `VAR=值 ` 環境變數前綴（支援多組連續剝除）。
    static func stripLeadingBashWrappers(_ segment: String) -> String {
        var s = segment.trimmingCharacters(in: .whitespacesAndNewlines)
        var changed = true
        while changed && !s.isEmpty {
            changed = false
            s = s.trimmingCharacters(in: .whitespacesAndNewlines)

            // 剝段首 ( 或 {
            if s.hasPrefix("(") {
                s.removeFirst()
                s = s.trimmingCharacters(in: .whitespacesAndNewlines)
                if s.hasSuffix(")"), unbalancedClosingCount(in: s, open: "(", close: ")") > 0 {
                    s.removeLast()
                    s = s.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                changed = true
                continue
            }
            if s.hasPrefix("{") {
                s.removeFirst()
                s = s.trimmingCharacters(in: .whitespacesAndNewlines)
                if s.hasSuffix("}"), unbalancedClosingCount(in: s, open: "{", close: "}") > 0 {
                    s.removeLast()
                    s = s.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                changed = true
                continue
            }

            // 剝孤立尾端 ) 或 }（例如 `(echo a && pkill -f y)` 切段後第二段尾端多一個 `)`）
            if s.hasSuffix(")"), unbalancedClosingCount(in: s, open: "(", close: ")") > 0 {
                s.removeLast()
                s = s.trimmingCharacters(in: .whitespacesAndNewlines)
                changed = true
                continue
            }
            if s.hasSuffix("}"), unbalancedClosingCount(in: s, open: "{", close: "}") > 0 {
                s.removeLast()
                s = s.trimmingCharacters(in: .whitespacesAndNewlines)
                changed = true
                continue
            }

            // 剝段首 VAR=值 前綴（含跳脫空白與引號內含分隔符的情境）
            if let remainder = stripOneLeadingEnvAssignment(from: s) {
                s = remainder.trimmingCharacters(in: .whitespacesAndNewlines)
                changed = true
                continue
            }
        }
        return s
    }

    private static func unbalancedClosingCount(in s: String, open: Character, close: Character) -> Int {
        let chars = Array(s)
        var balance = 0
        var i = 0
        var inSingle = false
        var inAnsiSingle = false
        var inDouble = false
        while i < chars.count {
            let ch = chars[i]
            let next: Character? = (i + 1 < chars.count) ? chars[i + 1] : nil
            if inSingle {
                if ch == "'" { inSingle = false }
                i += 1
                continue
            }
            if inAnsiSingle {
                if ch == "\\" && next != nil { i += 2; continue }
                if ch == "'" { inAnsiSingle = false }
                i += 1
                continue
            }
            if inDouble {
                if ch == "\\" && next != nil { i += 2; continue }
                if ch == "\"" { inDouble = false }
                i += 1
                continue
            }
            if ch == "\\" && next != nil { i += 2; continue }
            if ch == "$" && next == "'" { inAnsiSingle = true; i += 2; continue }
            if ch == "'" { inSingle = true; i += 1; continue }
            if ch == "\"" { inDouble = true; i += 1; continue }
            if ch == open { balance += 1 }
            else if ch == close { balance -= 1 }
            i += 1
        }
        return balance < 0 ? -balance : 0
    }

    /// 從 `chars[start]`（確認為 `$(`）掃到配對的 `)`，回傳閉括號後一個索引；尊重內部引號、跳脫與巢狀括號。
    private static func scanCommandSubstitutionEnd(_ chars: [Character], from start: Int) -> Int? {
        guard start + 1 < chars.count, chars[start] == "$", chars[start + 1] == "(" else { return nil }
        enum Frame { case subst, paren, doubleQuote, singleQuote, ansiSingleQuote }
        var stack: [Frame] = [.subst]
        var j = start + 2
        while j < chars.count && !stack.isEmpty {
            let ch = chars[j]
            let next: Character? = (j + 1 < chars.count) ? chars[j + 1] : nil
            switch stack.last! {
            case .singleQuote:
                if ch == "'" { stack.removeLast() }
                j += 1
            case .ansiSingleQuote:
                if ch == "\\" && next != nil { j += 2; continue }
                if ch == "'" { stack.removeLast() }
                j += 1
            case .doubleQuote:
                if ch == "\\" && next != nil { j += 2; continue }
                if ch == "\"" {
                    stack.removeLast()
                    j += 1
                } else if ch == "$" && next == "(" {
                    stack.append(.subst)
                    j += 2
                } else if ch == "`", let afterBt = scanBacktickEnd(chars, from: j) {
                    j = afterBt
                } else {
                    j += 1
                }
            case .subst, .paren:
                if ch == "\\" && next != nil { j += 2; continue }
                if ch == "$" && next == "'" {
                    stack.append(.ansiSingleQuote)
                    j += 2
                } else if ch == "'" {
                    stack.append(.singleQuote)
                    j += 1
                } else if ch == "\"" {
                    stack.append(.doubleQuote)
                    j += 1
                } else if ch == "$" && next == "(" {
                    stack.append(.subst)
                    j += 2
                } else if ch == "(" {
                    stack.append(.paren)
                    j += 1
                } else if ch == ")" {
                    stack.removeLast()
                    j += 1
                } else if ch == "`", let afterBt = scanBacktickEnd(chars, from: j) {
                    j = afterBt
                } else {
                    j += 1
                }
            }
        }
        return stack.isEmpty ? j : nil
    }

    private static func scanBacktickEnd(_ chars: [Character], from start: Int) -> Int? {
        guard start < chars.count, chars[start] == "`" else { return nil }
        var j = start + 1
        while j < chars.count {
            if chars[j] == "\\" && j + 1 < chars.count {
                j += 2
                continue
            }
            if chars[j] == "`" {
                return j + 1
            }
            j += 1
        }
        return nil
    }

    /// 依 POSIX 反引號規則單趟反跳脫 `\\`、`\$` 與 `` \` ``，讓多層巢狀反引號可逐層拆解並受深度上限保護。
    private static func unescapeBacktickInner(_ raw: String) -> String {
        let chars = Array(raw)
        var out = ""
        out.reserveCapacity(chars.count)
        var i = 0
        while i < chars.count {
            if chars[i] == "\\", i + 1 < chars.count {
                let next = chars[i + 1]
                if next == "\\" || next == "`" || next == "$" {
                    out.append(next)
                    i += 2
                    continue
                }
            }
            out.append(chars[i])
            i += 1
        }
        return out
    }

    /// 抽出指令中的 `$(...)`（支援巢狀括號與內部引號）與反引號 `` `...` `` 內容。
    static func extractCommandSubstitutions(_ text: String) -> [String] {
        let chars = Array(text)
        var extracted: [String] = []
        var i = 0
        var inSingle = false
        var inAnsiSingle = false
        var inDouble = false
        while i < chars.count {
            let ch = chars[i]
            let next: Character? = (i + 1 < chars.count) ? chars[i + 1] : nil
            if inSingle {
                if ch == "'" { inSingle = false }
                i += 1
                continue
            }
            if inAnsiSingle {
                if ch == "\\" && next != nil { i += 2; continue }
                if ch == "'" { inAnsiSingle = false }
                i += 1
                continue
            }
            if ch == "\\" && next != nil {
                i += 2
                continue
            }
            if !inDouble {
                if ch == "$" && next == "'" { inAnsiSingle = true; i += 2; continue }
                if ch == "'" { inSingle = true; i += 1; continue }
            }
            if ch == "\"" {
                inDouble.toggle()
                i += 1
                continue
            }
            if ch == "$", next == "(", let afterSubst = scanCommandSubstitutionEnd(chars, from: i) {
                let inner = String(chars[(i + 2)..<(afterSubst - 1)])
                if !inner.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    extracted.append(inner)
                }
                i = afterSubst
                continue
            }
            if ch == "`", let afterBt = scanBacktickEnd(chars, from: i) {
                let inner = unescapeBacktickInner(String(chars[(i + 1)..<(afterBt - 1)]))
                if !inner.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    extracted.append(inner)
                }
                i = afterBt
                continue
            }
            i += 1
        }
        return extracted
    }

    // MARK: - 還原指令本體、判斷能不能放行

    // 為什麼有這一段：規則是「從頭比對」（`^killall…`），但切出來的段常常前面還有東西——
    // `then killall X`、`nohup killall X`、`/usr/bin/killall X`、`pkill "-f" x`——就比不到。
    //   1. collectBashCandidates → resolveBashCommand：還原得出來的，命中 deny 直接擋。
    //   2. inspectBash：反過來檢查「整串是不是都看得懂」。shell 不可能解析到完整，所以不找壞寫法，只認得簡單的寫法；
    //      認不得的（看不透的前綴、git 臨時設定、從標準輸入讀指令的 shell…）就記原因，改成要問。
    //   3. mentionsRule：不靠解析的底線。整串去掉引號與反斜線後，規則的關鍵字都出現就要問。
    // 新寫法漏列只會多問一次，不會變成放行。

    /// 字的樣子（shape）裡，代表「執行時才知道」的部分
    private static let anyText: Character = "\0"          // $(…)、變數：可以是任何字串、任何幾個字
    private static let anyInWord: Character = "\u{1}"     // 萬用字元、大括號展開：不含空白

    struct BashWord: Equatable {
        var text = ""
        /// 跟 text 一樣，但執行時才知道的部分換成 anyText／anyInWord
        var shape = ""
        var quoted = false
        var dynamic: Bool { shape.contains(LocalToolGate.anyText) || shape.contains(LocalToolGate.anyInWord) }
    }

    struct BashAnalysis {
        /// 確定會當成指令執行的字串：命中 deny 就擋
        var candidates: [String] = []
        /// 整串去掉引號與反斜線（反斜線一份直接拿掉、一份換成空白）
        var plain: [String] = []
        /// 看得懂的各個指令（每個字的 shape，第 0 個是指令名）：動態的部分若可能湊出 deny，要問。
        /// anywhere：不認得的程式，指令可能從中間任何一個字開始
        var shapes: [(words: [String], anywhere: Bool)] = []
        /// 第一個看不懂的地方
        var doubt: String?
    }

    /// shell 文法的保留字（固定集合，後面接著的是另一個指令）
    private static let bashLeadingKeywords: Set<String> = [
        "if", "then", "elif", "else", "while", "until", "do", "!", "time", "coproc",
    ]
    /// 「把後面整串當指令跑」的前綴 → 看得懂的選項（value＝後面還要吃一個字）；帶了別的選項就看不透，要問
    private static let bashTransparentPrefixes: [String: (flags: Set<String>, value: Set<String>)] = [
        "command": ([], []), "builtin": ([], []), "exec": ([], []), "env": (["-i"], []), "nohup": ([], []), "nice": ([], []),
        "noglob": ([], []), "nocorrect": ([], []), "time": (["-p", "-l"], []), "sudo": (["-n", "-E", "-H"], []),
        "xargs": (["-0", "-r", "-t"], ["-n", "-P", "-L", "-I"]), "caffeinate": (["-d", "-i", "-m", "-s", "-u"], []),
    ]
    /// 也會執行後面的指令，但參數格式不解析：一律問
    private static let bashOpaqueLaunchers: Set<String> = [
        "timeout", "gtimeout", "stdbuf", "gstdbuf", "setsid", "script", "doas", "su", "chroot", "arch", "watch", "parallel", "flock",
        "unbuffer", "alias", "enable", "hash",
    ]
    /// 後面的字是文字、檔名或自己的子指令，不會拿去當指令跑。漏列只會多問一次。
    private static let bashTextCommands: Set<String> = [
        "echo", "printf", "grep", "egrep", "fgrep", "rg", "ag", "which", "whence", "type", "man", "whatis", "whereis", "apropos",
        "ls", "cat", "head", "tail", "wc", "file", "stat", "open", "touch", "mkdir", "test", "[", "[[", "docker", "podman", "brew",
    ]
    private static let bashShells: Set<String> = ["sh", "bash", "zsh", "dash", "ksh"]

    /// 把一段指令拆成字：去引號與跳脫、拿掉重導向與註解；`(`、`)` 各自成一個字。
    static func bashWords(_ segment: String) -> [BashWord] {
        let chars = Array(segment)
        var words: [BashWord] = []
        var cur = BashWord()
        var has = false
        var dropNext = false      // 重導向的目標（檔名、heredoc 記號）不算指令的字
        var i = 0
        func flush() {
            if has {
                if ["[", "[[", "{"].contains(cur.text) { cur.shape = cur.text }
                if dropNext { dropNext = false } else { words.append(cur) }
            }
            cur = BashWord(); has = false
        }
        func literal(_ ch: Character) { cur.text.append(ch); cur.shape.append(ch); has = true }
        /// `$(…)`、反引號、變數：整段留在 text，shape 只記「不知道是什麼」
        func takeDynamic() -> Bool {
            var end: Int?
            if chars[i] == "`" { end = scanBacktickEnd(chars, from: i) }
            if chars[i] == "$" { end = scanCommandSubstitutionEnd(chars, from: i) ?? scanVariableEnd(chars, from: i) }
            guard let end else { return false }
            cur.text += String(chars[i..<end]); cur.shape.append(anyText); has = true; i = end
            return true
        }
        while i < chars.count {
            let ch = chars[i]
            let next: Character? = i + 1 < chars.count ? chars[i + 1] : nil
            if ch == " " || ch == "\t" || ch == "\n" { flush(); i += 1; continue }
            if ch == "#", !has { break }
            if ch == "\\", let n = next { literal(n); cur.quoted = true; i += 2; continue }
            if ch == "$", next == "'" {
                has = true; cur.quoted = true; i += 2
                while i < chars.count, chars[i] != "'" {
                    if chars[i] == "\\", i + 1 < chars.count {      // \x2d 之類要解碼才知道是什麼字
                        cur.text += String(chars[i...(i + 1)]); cur.shape.append(anyText); i += 2; continue
                    }
                    literal(chars[i]); i += 1
                }
                i += 1; continue
            }
            if takeDynamic() { continue }
            if ch == "'" {
                has = true; cur.quoted = true; i += 1
                while i < chars.count, chars[i] != "'" { literal(chars[i]); i += 1 }
                i += 1; continue
            }
            if ch == "\"" {
                has = true; cur.quoted = true; i += 1
                while i < chars.count, chars[i] != "\"" {
                    if chars[i] == "\\", i + 1 < chars.count {
                        // 雙引號裡只有 $ ` " \ 會被跳脫，其他反斜線照留
                        if !"$`\"\\".contains(chars[i + 1]) { literal("\\") }
                        literal(chars[i + 1]); i += 2; continue
                    }
                    if takeDynamic() { continue }
                    literal(chars[i]); i += 1
                }
                i += 1; continue
            }
            if ch == "<" || ch == ">" || (ch == "&" && next == ">") {
                if has, !cur.quoted, cur.text.allSatisfy({ $0.isASCII && $0.isNumber }) { cur = BashWord(); has = false }
                flush()
                while i < chars.count, "<>&|!".contains(chars[i]) { i += 1 }
                dropNext = true
                continue
            }
            if ch == "(" || ch == ")" { flush(); words.append(BashWord(text: String(ch), shape: String(ch))); i += 1; continue }
            if ch == "[" || ch == "{" {
                // 收尾在同一個字裡的 [ab]、{a,b}：整組換掉；沒有收尾就是普通字元
                let close: Character = ch == "[" ? "]" : "}"
                var j = i + 1, depth = 1
                while j < chars.count, chars[j] != " ", chars[j] != "\t", chars[j] != "\n" {
                    if chars[j] == ch { depth += 1 } else if chars[j] == close { depth -= 1; if depth == 0 { break } }
                    j += 1
                }
                if j < chars.count, chars[j] == close {
                    cur.text += String(chars[i...j]); cur.shape.append(anyInWord); has = true; i = j + 1
                    continue
                }
            }
            if ch == "*" || ch == "?" || (ch == "=" && !has) {
                cur.text.append(ch); cur.shape.append(anyInWord); has = true; i += 1
                continue
            }
            literal(ch); i += 1
        }
        flush()
        return words
    }

    /// `$X`、`${X…}`、`$1`、`$?`：回傳結尾後一個索引（`$(`、單獨的 `$` 不算）
    private static func scanVariableEnd(_ chars: [Character], from start: Int) -> Int? {
        guard start + 1 < chars.count, chars[start] == "$" else { return nil }
        var j = start + 1
        if isBashIdentStart(chars[j]) {
            while j < chars.count, isBashIdentContinue(chars[j]) { j += 1 }
            return j
        }
        if chars[j] == "{" {
            // 裡面又有引號、展開的不猜
            guard let end = chars[j...].firstIndex(of: "}"), !chars[(j + 1)..<end].contains(where: { "'\"`${\\".contains($0) }) else { return nil }
            return end + 1
        }
        return (chars[j].isASCII && chars[j].isNumber) || "?!#@*$-".contains(chars[j]) ? j + 1 : nil
    }

    /// 第一個「多出來的 `)`」：case 的 `樣式) 指令`、子 shell 結尾後面還有重導向，都長這樣。
    private static func splitAtUnbalancedParen(_ s: String) -> (before: String, after: String)? {
        let chars = Array(s)
        var depth = 0
        var i = 0
        var quote: Character?
        while i < chars.count {
            let ch = chars[i]
            if let q = quote {
                if ch == "\\", q != "'" { i += 2; continue }
                if ch == q { quote = nil }
                i += 1; continue
            }
            if ch == "\\" { i += 2; continue }
            if ch == "'" || ch == "\"" { quote = ch; i += 1; continue }
            if ch == "`", let end = scanBacktickEnd(chars, from: i) { i = end; continue }
            if ch == "$", i + 1 < chars.count, chars[i + 1] == "(", let end = scanCommandSubstitutionEnd(chars, from: i) { i = end; continue }
            if ch == "(" { depth += 1 }
            if ch == ")" {
                if depth == 0 { return (String(chars[..<i]), String(chars[(i + 1)...])) }
                depth -= 1
            }
            i += 1
        }
        return nil
    }

    /// `名字() …`、`function 名字 …`：函式定義的開頭，後面才是本體
    private static func stripFunctionHeader(_ s: String) -> String? {
        for pattern in [#"^(?:function\s+)?[^\s(){}'"$;<>=]+\s*\(\s*\)\s*"#, #"^function\s+[^\s(){}'"$;<>=]+\s+(?=\{)"#] {
            if let r = s.range(of: pattern, options: .regularExpression) { return String(s[r.upperBound...]) }
        }
        return nil
    }

    /// 系統與 Homebrew 的指令資料夾裡的完整路徑 → 只留指令名（其他路徑的同名檔不算同一個指令，不直接擋，由 mentionsRule 問）
    private static func systemCommandName(_ raw: String) -> String {
        let word = foldedCase(raw)
        guard word.hasPrefix("/") else { return word }
        let dir = (word as NSString).deletingLastPathComponent
        let system: Set<String> = ["/bin", "/sbin", "/usr/bin", "/usr/sbin", "/usr/local/bin", "/opt/homebrew/bin"]
        return system.contains(dir) ? (word as NSString).lastPathComponent : word
    }

    private static func isBashAssignment(_ w: String) -> Bool {
        w.range(of: #"^[A-Za-z_][A-Za-z0-9_]*\+?="#, options: .regularExpression) != nil
    }

    /// 剝掉括號、變數賦值、函式開頭、保留字，剩下真正的指令（case 的樣式會多出一段）
    private static func bashSegmentCommands(_ segment: String) -> [String] {
        var found: [String] = []
        var s = segment
        while true {
            s = stripLeadingBashWrappers(s)
            if s.isEmpty { return found }
            if let body = stripFunctionHeader(s) { s = body; continue }
            if let (before, after) = splitAtUnbalancedParen(s) {
                found += bashSegmentCommands(before)
                s = after
                continue
            }
            guard let first = bashWords(s).first, !first.quoted, bashLeadingKeywords.contains(first.text), s.hasPrefix(first.text) else { return found + [s] }
            s = String(s.dropFirst(first.text.count))
        }
    }

    /// 還原一個指令：每剝一層前綴就是一個比對對象；`nested` 收到 sh -c 的固定字串／eval 的內容，由呼叫端再拆一次。
    private static func resolveBashCommand(_ command: String, add: (String) -> Void, nested: inout [String]) {
        var words = bashWords(command)
        while let first = words.first, !first.dynamic {
            let name = systemCommandName(first.text)
            for head in Set([first.text, name]) { add(([head] + words.dropFirst().map(\.text)).joined(separator: " ")) }
            var rest = Array(words.dropFirst())
            if bashTransparentPrefixes[name] != nil {
                if name == "command", let opt = rest.first?.text, opt == "-v" || opt == "-V" { return }      // 只是查有沒有這個指令
                while let w = rest.first?.text, w.hasPrefix("-") || isBashAssignment(w) { rest.removeFirst() }
                words = rest
                continue
            }
            if name == "git" {
                while let opt = rest.first?.text, opt.hasPrefix("-") {
                    rest.removeFirst()
                    if ["-C", "-c", "--git-dir", "--work-tree", "--namespace"].contains(opt), !rest.isEmpty { rest.removeFirst() }
                }
                add((["git"] + rest.map(\.text)).joined(separator: " "))
            }
            if name == "eval" { nested.append(rest.map(\.text).joined(separator: " ")) }
            if bashShells.contains(name),
               let c = rest.firstIndex(where: { $0.text.range(of: #"^-[A-Za-z]*c[A-Za-z]*$"#, options: .regularExpression) != nil }), c + 1 < rest.count {
                nested.append(rest[c + 1].text)
            }
            return
        }
    }

    // MARK: 看得懂才放行

    private static func inspectBash(_ script: String, depth: Int, into a: inout BashAnalysis) {
        guard a.doubt == nil else { return }
        guard depth <= maxBashExtractDepth else { a.doubt = L("一層包一層，包太多層"); return }
        for sub in extractCommandSubstitutions(script) { inspectBash(sub, depth: depth + 1, into: &a) }
        guard let segments = checkedSegments(withoutHeredocBodies(script), allowVariables: true) else {
            a.doubt = a.doubt ?? L("引號、括號或展開的寫法太複雜")
            return
        }
        for segment in segments {
            for w in bashWords(segment) where isBashAssignment(w.text) && w.shape.contains(where: { "$`".contains($0) }) {
                a.doubt = a.doubt ?? L("變數裡放了另一段指令")
            }
            for command in bashSegmentCommands(segment) { inspectCommand(bashWords(command), depth: depth, into: &a) }
        }
    }

    /// heredoc 的內文是資料，不當成指令看（擋的那一關與 mentionsRule 仍會看到）。shell 從 heredoc 讀指令時沒有腳本檔，會因此要問。
    private static func withoutHeredocBodies(_ script: String) -> String {
        guard script.contains("<<") else { return script }
        var lines = script.components(separatedBy: "\n")
        var i = 0
        while i < lines.count {
            // 引號或註解裡的 << 不算；這一行自己的引號沒收完也不猜
            let words = heredocDelimiters(lines[i])
            i += 1
            for d in words {
                guard let end = lines[i...].firstIndex(where: { (d.stripTabs ? String($0.drop { $0 == "\t" }) : $0) == d.word }) else { return script }
                lines.removeSubrange(i...end)
            }
        }
        return lines.joined(separator: "\n")
    }

    private static func heredocDelimiters(_ line: String) -> [(word: String, stripTabs: Bool)] {
        let chars = Array(line)
        var found: [(String, Bool)] = []
        var i = 0
        var quote: Character?
        while i < chars.count {
            let ch = chars[i]
            if let q = quote {
                if ch == "\\", q == "\"" { i += 2; continue }
                if ch == q { quote = nil }
                i += 1; continue
            }
            if ch == "\\" { i += 2; continue }
            if ch == "'" || ch == "\"" { quote = ch; i += 1; continue }
            if ch == "#", i == 0 || " \t;|&(".contains(chars[i - 1]) { break }
            if ch == "<", i + 1 < chars.count, chars[i + 1] == "<" {
                if i + 2 < chars.count, chars[i + 2] == "<" { i += 3; continue }      // <<< 是一個字串，不是 heredoc
                i += 2
                let strip = i < chars.count && chars[i] == "-"
                if strip { i += 1 }
                let rest = String(chars[i...])
                guard let r = rest.range(of: #"^[ \t]*(?:'[A-Za-z0-9_]+'|"[A-Za-z0-9_]+"|\\?[A-Za-z0-9_]+)(?=[\s;|&<>)]|$)"#, options: .regularExpression) else { return [] }
                found.append((rest[r].trimmingCharacters(in: CharacterSet(charactersIn: " \t'\"\\")), strip))
                i += rest.distance(from: rest.startIndex, to: r.upperBound)
                continue
            }
            i += 1
        }
        return quote == nil ? found : []
    }

    /// 一個指令（已拆成字）。appended：前面有 xargs，後面還會接上看不到的參數
    private static func inspectCommand(_ words: [BashWord], depth: Int, appended: Bool = false, into a: inout BashAnalysis) {
        guard a.doubt == nil else { return }
        guard depth <= maxBashExtractDepth else { a.doubt = L("一層包一層，包太多層"); return }
        let tail = appended ? [String(anyText)] : []
        guard let head = words.first else {
            if appended { a.doubt = L("要跑的指令從別的地方讀進來") }
            return
        }
        guard !head.dynamic else { a.doubt = L("指令名稱要執行時才知道"); return }
        guard !words.contains(where: { !$0.quoted && ($0.text == "(" || $0.text == ")") }) else { a.doubt = L("引號、括號或展開的寫法太複雜"); return }
        let name = foldedCase((head.text as NSString).lastPathComponent)
        let rest = Array(words.dropFirst())
        a.shapes.append(([name] + rest.map(\.shape) + tail, false))
        if bashTextCommands.contains(name) { return }

        if let known = bashTransparentPrefixes[name] {
            if name == "command", let opt = rest.first?.text, opt == "-v" || opt == "-V" { return }
            var i = 0
            var placeholder: String?
            while i < rest.count {
                let w = rest[i].text
                if name == "env" || name == "sudo", isBashAssignment(w) { i += 1; continue }
                guard w.hasPrefix("-") || rest[i].shape.first == anyText else { break }
                if known.flags.contains(w) { i += 1; continue }
                if known.value.contains(String(w.prefix(2))), w.count > 2 {      // -n1、-I{} 寫在一起
                    if w.hasPrefix("-I") { placeholder = String(w.dropFirst(2)) }
                    i += 1
                    continue
                }
                guard known.value.contains(w), i + 1 < rest.count, !rest[i + 1].dynamic || w == "-I" else {
                    a.doubt = L("看不出「\(name) \(w.prefix(60))」後面真正要跑的指令")
                    return
                }
                if w == "-I" { placeholder = rest[i + 1].text }
                i += 2
            }
            var inner = Array(rest[i...])
            if let p = placeholder, !p.isEmpty {
                for k in inner.indices where inner[k].text.contains(p) { inner[k].shape = inner[k].text.replacingOccurrences(of: p, with: String(anyText)) }
            }
            // 單獨的 env、xargs 沒有要跑別的指令
            if inner.isEmpty, name == "xargs" || !appended { return }
            return inspectCommand(inner, depth: depth + 1, appended: appended || name == "xargs", into: &a)
        }
        if bashOpaqueLaunchers.contains(name) { a.doubt = L("看不出「\(name)」後面真正要跑的指令"); return }
        if bashShells.contains(name) { return inspectShell(name, rest, appended: appended, depth: depth, into: &a) }

        switch name {
        case "eval":
            if rest.count == 1, ["$(brew shellenv)", "$(/opt/homebrew/bin/brew shellenv)", "$(/usr/local/bin/brew shellenv)"].contains(rest[0].text),
               !a.plain.contains(where: { $0.range(of: #"\bbrew\s*\(|\bfunction\b|\balias\b"#, options: .regularExpression) != nil }) { return }
            guard !appended, !rest.contains(where: \.dynamic) else { a.doubt = L("「\(name)」的內容要執行時才知道"); return }
            inspectBash(rest.map(\.text).joined(separator: " "), depth: depth + 1, into: &a)
        case "trap":
            guard !appended, let body = rest.first, !body.dynamic, !body.text.hasPrefix("-") else { a.doubt = L("「\(name)」的內容要執行時才知道"); return }
            inspectBash(body.text, depth: depth + 1, into: &a)
        case "source", ".":
            guard !appended, let file = rest.first, !file.dynamic, !file.text.hasPrefix("/dev/") else { a.doubt = L("「\(name)」的內容要執行時才知道"); return }
        case "export", "declare", "typeset", "readonly", "local":
            for w in rest where !(w.shape.prefix { $0 != "=" }).allSatisfy({ $0 != anyText && $0 != anyInWord }) { a.doubt = L("變數名稱要執行時才知道"); break }
        case "git":
            inspectGit(rest, tail: tail, into: &a)
        case "find":
            var i = 0
            while i < rest.count {
                defer { i += 1 }
                guard ["-exec", "-execdir", "-ok", "-okdir"].contains(rest[i].text) else { continue }
                let inner = Array(rest[(i + 1)...].prefix { $0.text != ";" && $0.text != "+" })
                inspectCommand(inner, depth: depth + 1, appended: rest[(i + 1)...].dropFirst(inner.count).first?.text == "+", into: &a)
                i += inner.count
            }
        default:
            // 不認得的程式：參數可能是另一個指令（heavy-lock --label x -- git …），從每個字開始各看一次
            a.shapes.append((rest.map(\.shape) + tail, true))
            for (i, w) in rest.enumerated() {
                let base = foldedCase((w.text as NSString).lastPathComponent)
                if base == "git" || base == "eval" || bashShells.contains(base) || (i > 0 && rest[i - 1].text == "--") {
                    return inspectCommand(Array(rest[i...]), depth: depth + 1, appended: appended, into: &a)
                }
            }
        }
    }

    /// 只認 `sh -c '固定內容'`（選項併在同一個字，如 -lc）與 `sh [單純選項] 腳本檔`
    private static func inspectShell(_ name: String, _ rest: [BashWord], appended: Bool, depth: Int, into a: inout BashAnalysis) {
        if rest.count == 1, rest[0].text == "--version" || rest[0].text == "--help" { return }
        if let first = rest.first, first.text.range(of: #"^-[lieuxvnf]*c$"#, options: .regularExpression) != nil {
            guard !appended, rest.count > 1, !rest[1].dynamic, !rest[1].text.hasPrefix("-"), !rest[1].text.hasPrefix("+") else {
                a.doubt = L("看不出「\(name) \(first.text)」要跑哪一段內容")
                return
            }
            return inspectBash(joinBashLineContinuations(rest[1].text), depth: depth + 1, into: &a)
        }
        let file = rest.first { $0.text.range(of: #"^-[lieuxvnf]+$"#, options: .regularExpression) == nil }
        guard let file, !file.dynamic, !file.text.hasPrefix("-"), !file.text.hasPrefix("+"), !file.text.hasPrefix("/dev/") else {
            a.doubt = L("看不出「\(name)」要跑哪一段內容")
            return
        }
    }

    /// 只影響顯示、身分、合併方式的 git 設定；其他鍵可能讓 git 去執行別的程式（別名、core.pager、diff.external…），一律問
    private static func isSafeGitConfigKey(_ key: String) -> Bool {
        let k = key.lowercased()
        return ["color.", "advice."].contains { k.hasPrefix($0) } || [
            "user.name", "user.email", "user.signingkey", "commit.gpgsign", "tag.gpgsign", "init.defaultbranch", "pull.rebase", "pull.ff", "push.default",
            "push.autosetupremote", "fetch.prune", "merge.ff", "merge.conflictstyle", "rebase.autostash", "rebase.autosquash", "rerere.enabled",
            "diff.algorithm", "diff.renames", "diff.noprefix", "log.date", "log.decorate", "core.quotepath", "core.autocrlf", "core.eol", "core.ignorecase",
            "core.filemode", "core.longpaths", "core.precomposeunicode", "core.abbrev", "protocol.version",
        ].contains(k)
    }

    private static func inspectGit(_ arguments: [BashWord], tail: [String], into a: inout BashAnalysis) {
        var rest = arguments[...]
        func unsafe(_ setting: String) { a.doubt = a.doubt ?? L("git 設定「\(setting.prefix { $0 != "=" }.prefix(60))」可能讓 git 執行別的指令") }
        func key(_ w: BashWord) -> String { String(w.shape.prefix { $0 != "=" }) }

        while let opt = rest.first, opt.shape.first == "-" {
            rest.removeFirst()
            if ["--no-pager", "-P", "-p", "--paginate", "--bare", "--no-optional-locks", "--literal-pathspecs", "--version", "--help", "--exec-path"].contains(opt.text) { continue }
            if opt.shape.hasPrefix("--git-dir=") || opt.shape.hasPrefix("--work-tree="), opt.quoted || !opt.dynamic { continue }
            guard ["-C", "-c", "--git-dir", "--work-tree"].contains(opt.text), let value = rest.popFirst(), value.quoted || !value.shape.contains(anyText) else {
                a.doubt = L("看不出「git \(opt.text.prefix(60))」後面真正要跑的指令")
                return
            }
            if opt.text == "-c", !isSafeGitConfigKey(key(value)) { return unsafe(value.text) }
        }
        guard let sub = rest.popFirst() else {
            if !tail.isEmpty { a.doubt = L("要跑的指令從別的地方讀進來") }
            return
        }
        guard !sub.dynamic else { a.doubt = L("指令名稱要執行時才知道"); return }
        a.shapes.append((["git", sub.shape] + rest.map(\.shape) + tail, false))

        // 這些子指令或選項會把參數拿去當指令跑
        if ["bisect", "filter-branch", "difftool", "mergetool", "for-each-repo"].contains(sub.text) || (sub.text == "submodule" && rest.contains { $0.text == "foreach" }) ||
            rest.contains(where: { w in ["--exec", "--upload-pack", "--receive-pack", "--extcmd", "--open-files-in-pager"].contains { w.text.hasPrefix($0) } }) ||
            (sub.text == "rebase" && rest.contains { $0.shape.hasPrefix("-x") }) || (sub.text == "grep" && rest.contains { $0.shape.hasPrefix("-O") }) ||
            (sub.text == "clone" && rest.contains { $0.shape.hasPrefix("-u") }) {
            a.doubt = L("看不出「git \(sub.text)」後面真正要跑的指令")
            return
        }
        if sub.text == "clone" {
            for (i, w) in rest.enumerated() where w.shape.hasPrefix("-c") || w.shape.hasPrefix("--config") {
                let words = Array(rest)
                guard w.text == "-c" || w.text == "--config", i + 1 < words.count, isSafeGitConfigKey(key(words[i + 1])) else { return unsafe(w.text) }
            }
        }
        guard sub.text == "config" else { return }
        // 只有「看」與「改白名單裡的鍵」不用問
        var reading = false
        var positional: [BashWord] = []
        for w in rest {
            if !positional.isEmpty || w.shape.first != "-" { positional.append(w); continue }
            if ["--list", "-l", "--get", "--get-all", "--get-regexp"].contains(w.text) { reading = true; continue }
            guard ["--global", "--local", "--system", "--worktree", "--show-origin", "--show-scope", "--name-only", "--add", "--replace-all", "--unset", "--unset-all",
                   "--bool", "--int", "--path", "-z", "--null"].contains(w.text) || (w.text.hasPrefix("--type=") && !w.dynamic) else { return unsafe(w.text) }
            if ["--add", "--replace-all", "--unset", "--unset-all"].contains(w.text) { positional = [] }
        }
        if ["get", "list"].contains(positional.first?.shape ?? "") { reading = true }
        if ["set", "unset"].contains(positional.first?.shape ?? "") {
            positional.removeFirst()
            guard positional.first?.shape.first != "-" else { return unsafe(positional[0].text) }
        }
        if reading || positional.isEmpty || (positional.count == 1 && tail.isEmpty) { return }
        if !isSafeGitConfigKey(key(positional[0])) { unsafe(positional[0].text) }
    }

    /// 不能自動放行的原因（nil＝可以）。只看有沒有 Bash 規則，沒有規則就沒有要保護的東西。
    static func bashDoubtReason(_ a: BashAnalysis, rules: [ParsedDenyRule]) -> String? {
        let rules = rules.filter { if case .bashRegex = $0.kind { return true } else { return false } }
        guard !rules.isEmpty else { return nil }
        if let rule = rules.first(where: { mentionsRule($0, a.plain) }) {
            return L("指令裡出現了禁止規則「\(rule.raw)」的內容，codenv 不能確定它會不會執行，請你決定。")
        }
        if a.plain.contains(where: { $0.contains("GIT_CONFIG") }) {
            return L("codenv 看不懂這個指令實際會做什麼（\(L("臨時改 git 設定可能讓 git 執行別的指令"))），請你決定。")
        }
        if let doubt = a.doubt { return L("codenv 看不懂這個指令實際會做什麼（\(doubt)），請你決定。") }
        if let rule = rules.first(where: { mayMatch($0, a.shapes) }) {
            return L("這個指令有一部分要執行時才知道，可能變成禁止規則「\(rule.raw)」擋的內容，請你決定。")
        }
        return nil
    }

    /// 底線：不管順序、不管在哪裡，規則的關鍵字全都出現就算提到
    private static func mentionsRule(_ rule: ParsedDenyRule, _ plain: [String]) -> Bool {
        !rule.bashKeywords.isEmpty && plain.contains { text in
            let lower = foldedCase(text)
            return rule.bashKeywords.allSatisfy { regex, folded in
                let t = folded ? lower : text
                return regex.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)) != nil
            }
        }
    }

    /// 動態的部分代入某個值之後，會不會變成規則擋的指令。規則以 * 開頭的（任何地方出現都算）只靠 mentionsRule。
    private static func mayMatch(_ rule: ParsedDenyRule, _ shapes: [(words: [String], anywhere: Bool)]) -> Bool {
        func fold(_ words: [String]) -> [Character] {
            Array(words.enumerated().map { i, w in
                // 有一部分還不知道的字也當成可能是路徑
                ignoresCase(w, at: i) || (!w.hasPrefix("-") && w.contains { $0 == anyText || $0 == anyInWord }) ? foldedCase(w) : w
            }.joined(separator: " "))
        }
        let body = fold(rule.bashBody.replacingOccurrences(of: "*", with: String(anyText)).components(separatedBy: " "))
        guard let first = body.first, first != anyText else { return false }
        let ruleHead = Array(body.prefix { $0 != " " })
        for (words, anywhere) in shapes {
            for i in words.indices where i == 0 || anywhere {
                let base = (words[i] as NSString).lastPathComponent
                let head = Array(foldedCase(base))
                // 整個字都不知道是什麼（kill $(pgrep x) 的參數）不當成指令名
                guard head.contains(where: { $0 != anyText && $0 != anyInWord }), canBeEqual(ruleHead, head) else { continue }
                let command = fold([base] + words[(i + 1)...])
                if canBeEqual(body, command) || canBeEqual(body + [" ", anyText], command) { return true }
            }
        }
        return false
    }

    /// 兩個帶萬用部分的字串，有沒有可能是同一個字串
    private static func canBeEqual(_ a: [Character], _ b: [Character]) -> Bool {
        func absorbs(_ wild: Character, _ ch: Character) -> Bool { wild == anyText || (wild == anyInWord && ch != " ") }
        var below = [Bool](repeating: false, count: b.count + 1)
        for i in stride(from: a.count, through: 0, by: -1) {
            var row = [Bool](repeating: false, count: b.count + 1)
            for j in stride(from: b.count, through: 0, by: -1) {
                if i == a.count, j == b.count { row[j] = true; continue }
                if i < a.count, j < b.count, a[i] == b[j], below[j + 1] { row[j] = true; continue }
                if i < a.count, a[i] == anyText || a[i] == anyInWord, below[j] || (j < b.count && absorbs(a[i], b[j]) && row[j + 1]) { row[j] = true; continue }
                if j < b.count, b[j] == anyText || b[j] == anyInWord, row[j + 1] || (i < a.count && absorbs(b[j], a[i]) && below[j]) { row[j] = true }
            }
            below = row
        }
        return below[0]
    }

    // MARK: - 路徑規則編譯與比對（v2 #2）

    /// 編譯 Read／Write／Edit 的路徑 glob 規則（v2 #2）：
    /// - `~` 或 `~/...`：展開家目錄
    /// - `//...`：檔案系統絕對路徑
    /// - `/...`（單斜線）：相對設定檔目錄（若為專案層 `.claude/settings*.json`，同步相容相對專案根目錄）
    /// - 無斜線檔名（如 `.env`、`*.pem`）：配對任意目錄（`**/<name>`）
    /// - 相對路徑含斜線（如 `./.env`、`src/*.key`）：相對工作資料夾
    /// - `**/` 支援零層目錄；規則字面前綴同步做 `kernelResolvedPath`；比對大小寫不敏感。
    static func compileFileDenyPatterns(
        _ inner: String,
        rawRule: String,
        sourceLabel: String,
        settingsDirectory: String,
        projectDirectory: String?,
        cwd: String,
        homeDirectory: String = NSHomeDirectory()
    ) -> Result<[NSRegularExpression], GateError> {
        let trimmed = inner.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .failure(.message("路徑 deny 規則為空「\(rawRule)」（來源：\(sourceLabel)）"))
        }

        var rawGlobPatterns: [String] = []
        if trimmed == "~" {
            rawGlobPatterns.append(homeDirectory)
        } else if trimmed.hasPrefix("~/") {
            let rest = String(trimmed.dropFirst(2))
            let base = homeDirectory.hasSuffix("/") ? String(homeDirectory.dropLast()) : homeDirectory
            rawGlobPatterns.append(base + "/" + rest)
        } else if trimmed.hasPrefix("//") {
            // Claude Code：`//path` 是檔案系統絕對路徑
            let abs = "/" + trimmed.dropFirst(2)
            rawGlobPatterns.append(abs)
        } else if trimmed.hasPrefix("/") {
            // Claude Code：單斜線 `/path` 相對設定檔目錄
            let rel = String(trimmed.dropFirst())
            rawGlobPatterns.append(joinPattern(base: settingsDirectory, relative: rel))
            if let projectDirectory, projectDirectory != settingsDirectory {
                rawGlobPatterns.append(joinPattern(base: projectDirectory, relative: rel))
            }
        } else if !trimmed.contains("/") {
            // 無斜線檔名（gitignore 語義）：配對任意目錄
            rawGlobPatterns.append("**/" + trimmed)
        } else if trimmed.hasPrefix("**/") {
            rawGlobPatterns.append(trimmed)
        } else {
            // 相對路徑（如 `./.env` 或 `sub/secret.txt`）：相對工作資料夾
            var rel = trimmed
            while rel.hasPrefix("./") { rel = String(rel.dropFirst(2)) }
            rawGlobPatterns.append(joinPattern(base: cwd, relative: rel))
        }

        // 對每個絕對樣式展開「原始字面前綴」與「kernelResolvedPath 字面前綴」雙軌
        var expandedPatterns: [String] = []
        var seen: Set<String> = []
        func addPattern(_ p: String) {
            if seen.insert(p).inserted { expandedPatterns.append(p) }
        }

        for pat in rawGlobPatterns {
            let cleaned = normalizeGlobPattern(pat)
            if pat.hasPrefix("/") {
                // 先在未消除 `..` 的原始樣式上做 kernelResolvedPath，確保 `link/../secret` 依實際 symlink 目標往上一層，
                // 不會先被詞法消除成錯誤目錄（例如 `/tmp/work/secret`）。
                if let resolved = resolveRuleLiteralPrefix(pat) {
                    let normalizedResolved = normalizeGlobPattern(resolved.pattern)
                    addPattern(normalizedResolved)
                    // 僅當 `..` 沒有因穿越 symlink 而指向與詞法不同的目錄時，才額外保留詞法雙軌樣式
                    if !resolved.dotDotCrossedSymlink {
                        addPattern(cleaned)
                    }
                } else {
                    addPattern(cleaned)
                }
            } else {
                addPattern(cleaned)
            }
        }

        var regexes: [NSRegularExpression] = []
        for pat in expandedPatterns {
            let regexStr = globToRegexString(pat)
            do {
                let re = try NSRegularExpression(pattern: regexStr, options: [.caseInsensitive, .dotMatchesLineSeparators])
                regexes.append(re)
            } catch {
                return .failure(.message("路徑 deny 規則編譯失敗「\(rawRule)」（來源：\(sourceLabel)）：\(error.localizedDescription)"))
            }
        }
        return .success(regexes)
    }

    private static func joinPattern(base: String, relative: String) -> String {
        let cleanBase = base.hasSuffix("/") && base != "/" ? String(base.dropLast()) : base
        if relative.isEmpty { return cleanBase }
        return cleanBase == "/" ? "/" + relative : cleanBase + "/" + relative
    }

    private static func normalizeGlobPattern(_ raw: String) -> String {
        let isAbsolute = raw.hasPrefix("/")
        let trailingSlash = raw.count > 1 && raw.hasSuffix("/")
        var parts: [String] = []
        for comp in raw.split(separator: "/", omittingEmptySubsequences: true) {
            let s = String(comp)
            if s == "." { continue }
            if s == "..", let last = parts.last, last != "..", !last.contains("*"), !last.contains("?") {
                parts.removeLast()
                continue
            }
            // 合併連續的 **
            if s == "**", parts.last == "**" { continue }
            parts.append(s)
        }
        var out = (isAbsolute ? "/" : "") + parts.joined(separator: "/")
        if out.isEmpty && isAbsolute { out = "/" }
        if trailingSlash && !out.hasSuffix("/**") && out != "/" {
            out += "/**"
        }
        return out
    }

    /// 抽出規則裡第一個萬用字元（* 或 ?）前的字面路徑前綴，在尚未詞法消除 `..` 前先套用 kernelResolvedPath，再拼回剩餘萬用字元段。
    /// 同時回報 `dotDotCrossedSymlink`，指出詞法消除 `..` 是否會導致指向與真實目標不同的目錄。
    static func resolveRuleLiteralPrefix(_ rawAbsolutePattern: String) -> (pattern: String, dotDotCrossedSymlink: Bool)? {
        guard rawAbsolutePattern.hasPrefix("/") else { return nil }
        let trailingSlash = rawAbsolutePattern.count > 1 && rawAbsolutePattern.hasSuffix("/")
        let comps = rawAbsolutePattern.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        var literalParts: [String] = []
        var wildcardIndex: Int?
        for (idx, comp) in comps.enumerated() {
            if comp.contains("*") || comp.contains("?") {
                wildcardIndex = idx
                break
            }
            literalParts.append(comp)
        }
        guard !literalParts.isEmpty else { return nil }
        let literalPrefix = "/" + literalParts.joined(separator: "/")
        let resolvedPrefix = LocalBridge.kernelResolvedPath(literalPrefix)
        let hasDotDot = literalParts.contains("..")
        let dotDotCrossedSymlink: Bool
        if hasDotDot {
            let lexicalResolved = LocalBridge.kernelResolvedPath(lexicalStandardizedPath(literalPrefix))
            dotDotCrossedSymlink = !lexicalResolved.utf8.elementsEqual(resolvedPrefix.utf8)
        } else {
            dotDotCrossedSymlink = false
        }
        let tailSuffix = trailingSlash ? "/" : ""
        let combined: String
        if let wi = wildcardIndex {
            let tail = comps[wi...].joined(separator: "/") + tailSuffix
            combined = resolvedPrefix == "/" ? "/" + tail : resolvedPrefix + "/" + tail
        } else {
            combined = resolvedPrefix + tailSuffix
        }
        return (combined, dotDotCrossedSymlink)
    }

    /// 將 glob 轉成正則字串（支援 `/**/` 含零層、尾端 `/**`、`*` 單層、`?` 單字元）。
    static func globToRegexString(_ pattern: String) -> String {
        let chars = Array(pattern)
        var out = "^"
        var i = 0
        while i < chars.count {
            // "/**/" → 零或多層目錄
            if i + 3 < chars.count,
               chars[i] == "/", chars[i + 1] == "*", chars[i + 2] == "*", chars[i + 3] == "/" {
                out += "(?:/(?:.+/)?)"
                i += 4
                continue
            }
            // 尾端 "/**" → 目錄自身或任意深度子路徑
            if i + 3 == chars.count,
               chars[i] == "/", chars[i + 1] == "*", chars[i + 2] == "*" {
                out += "(?:/.*)?"
                i += 3
                continue
            }
            // 開頭或斜線後的 "**/" → 零或多層前綴（如 `**/.env`）
            if i + 2 < chars.count,
               chars[i] == "*", chars[i + 1] == "*", chars[i + 2] == "/" {
                out += "(?:.*/)?"
                i += 3
                continue
            }
            // 獨立 "**" → 任意字元含斜線
            if i + 1 < chars.count, chars[i] == "*", chars[i + 1] == "*" {
                out += ".*"
                i += 2
                continue
            }
            if chars[i] == "*" {
                out += "[^/]*"
                i += 1
                continue
            }
            if chars[i] == "?" {
                out += "[^/]"
                i += 1
                continue
            }
            out += NSRegularExpression.escapedPattern(for: String(chars[i]))
            i += 1
        }
        out += "$"
        return out
    }

    /// 檢查單筆規則是否命中目標工具呼叫。
    static func denyRuleMatches(
        _ rule: ParsedDenyRule,
        toolName: String,
        bashCandidates: [String],
        filePathCandidates: [String]
    ) -> Bool {
        switch rule.kind {
        case .bashAll:
            return toolName == "Bash"
        case .bashRegex(let regex):
            guard toolName == "Bash" else { return false }
            for candidate in bashCandidates {
                let range = NSRange(candidate.startIndex..<candidate.endIndex, in: candidate)
                if regex.firstMatch(in: candidate, range: range) != nil {
                    return true
                }
            }
            return false
        case .fileAll(let fileTool):
            return fileTool.applies(to: toolName)
        case .fileRegexes(let fileTool, let regexes):
            guard fileTool.applies(to: toolName), !filePathCandidates.isEmpty else { return false }
            for candidate in filePathCandidates {
                let range = NSRange(candidate.startIndex..<candidate.endIndex, in: candidate)
                for regex in regexes {
                    if regex.firstMatch(in: candidate, range: range) != nil {
                        return true
                    }
                }
            }
            return false
        }
    }

    // MARK: - Hook 設定與 Matcher 編譯

    struct CompiledMatcher {
        enum Kind {
            case all
            case regex(NSRegularExpression)
        }
        let raw: String
        let kind: Kind

        func matches(_ toolName: String) -> Bool {
            switch kind {
            case .all:
                return true
            case .regex(let re):
                let range = NSRange(toolName.startIndex..<toolName.endIndex, in: toolName)
                return re.firstMatch(in: toolName, range: range) != nil
            }
        }
    }

    static func compileMatcher(_ raw: String?) -> Result<CompiledMatcher, GateError> {
        guard let raw else {
            return .success(CompiledMatcher(raw: "*", kind: .all))
        }
        if raw.isEmpty || raw == "*" {
            return .success(CompiledMatcher(raw: raw, kind: .all))
        }
        do {
            let re = try NSRegularExpression(pattern: raw, options: [])
            return .success(CompiledMatcher(raw: raw, kind: .regex(re)))
        } catch {
            return .failure(.message("PreToolUse matcher 正規式無效「\(raw)」：\(error.localizedDescription)"))
        }
    }

    enum HookSpec: Equatable {
        case command(command: String, timeout: TimeInterval)
        case unsupportedType(String)
        case invalid(String)
    }

    struct PreToolUseEntry {
        let matcher: CompiledMatcher
        let hooks: [HookSpec]
    }

    /// 解析 hook timeout（秒）：沒寫、≤0、布林或非數字一律用 30；上限 60（v2 #5）。
    static func parseHookTimeout(_ raw: Any?) -> TimeInterval {
        guard let num = raw as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() else {
            return defaultHookTimeoutSeconds
        }
        let val = num.doubleValue
        guard val.isFinite, val > 0 else {
            return defaultHookTimeoutSeconds
        }
        return min(val, maxHookTimeoutSeconds)
    }

    // MARK: - 設定檔嚴格載入（只有 ENOENT 視為無設定，其餘一律 fail-closed）

    struct LoadedSettings {
        let denyRules: [ParsedDenyRule]
        let preToolUseEntries: [PreToolUseEntry]
    }

    private enum FileReadOutcome {
        case missing
        case loaded(Data, LocalBridge.FileIdentity)
        case failed(String)
    }

    /// 嚴格讀取設定檔：只有真正的 `ENOENT`（檔案與其直接父目錄皆非壞 symlink／無權限／非目錄）才回 `.missing`；
    /// 壞 symlink、EACCES、路徑是目錄、I/O 錯誤一律回 `.failed`（fail-closed）。
    private static func readSettingsFileStrict(
        at path: String, displayLabel: String, protectedHomes: [String],
        beforeOpen: ((String) -> Void)?
    ) -> FileReadOutcome {
        var entryStat = stat()
        if Darwin.lstat(path, &entryStat) != 0 {
            let err = errno
            if err == ENOENT {
                // 再檢查直接父目錄（例如 .claude）是否其實是壞 symlink 或非目錄
                let parent = (path as NSString).deletingLastPathComponent
                if !parent.isEmpty && parent != "/" {
                    var parentLStat = stat()
                    if Darwin.lstat(parent, &parentLStat) == 0 {
                        let parentMode = parentLStat.st_mode & S_IFMT
                        if parentMode == S_IFLNK {
                            var parentTarget = stat()
                            if Darwin.fstatat(AT_FDCWD, parent, &parentTarget, 0) != 0 {
                                let pErr = errno
                                return .failed("\(displayLabel) 所在目錄是無效的符號連結（\(String(cString: strerror(pErr)))）")
                            }
                            if (parentTarget.st_mode & S_IFMT) != S_IFDIR {
                                return .failed("\(displayLabel) 所在目錄符號連結目標不是資料夾")
                            }
                        } else if parentMode != S_IFDIR {
                            return .failed("\(displayLabel) 所在路徑不是資料夾")
                        }
                    } else if errno != ENOENT {
                        let pErr = errno
                        return .failed("無法存取 \(displayLabel) 所在目錄（\(String(cString: strerror(pErr)))）")
                    }
                }
                return .missing
            }
            return .failed("無法讀取 \(displayLabel)（\(String(cString: strerror(err)))）")
        }

        // 路徑存在：若是 symlink 則驗證目標有效
        let entryType = entryStat.st_mode & S_IFMT
        var effectiveStat = entryStat
        if entryType == S_IFLNK {
            if Darwin.fstatat(AT_FDCWD, path, &effectiveStat, 0) != 0 {
                let err = errno
                return .failed("\(displayLabel) 是無效的符號連結（\(String(cString: strerror(err)))）")
            }
        }
        guard (effectiveStat.st_mode & S_IFMT) == S_IFREG else {
            return .failed("\(displayLabel) 不是一般檔案")
        }

        let resolved = LocalBridge.kernelResolvedPath(path)
        func protected(_ candidate: String) -> Bool {
            protectedHomes.contains { isInsideProtectedUserClaude(candidate, homeDirectory: $0) }
        }
        guard !protected(resolved) else { return .failed("隔離設定路徑已變更") }
        beforeOpen?(path)
        guard case .success(let parent) = LocalBridge.openParentDirectoryNoFollow(
            for: resolved, createMissing: false
        ) else { return .failed("無法安全開啟 \(displayLabel) 所在目錄") }
        defer { _ = Darwin.close(parent.dirFd) }
        let fd = Darwin.openat(parent.dirFd, parent.fileName, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW)
        guard fd >= 0 else {
            let err = errno
            return .failed("無法開啟 \(displayLabel)（\(String(cString: strerror(err)))）")
        }
        defer { _ = Darwin.close(fd) }

        var opened = stat()
        let identity = LocalBridge.FileIdentity(effectiveStat)
        guard Darwin.fstat(fd, &opened) == 0, LocalBridge.FileIdentity(opened) == identity else {
            return .failed("\(displayLabel) 開啟時身分已變更")
        }
        if !protectedHomes.isEmpty {
            var bytes = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            guard opened.st_nlink == 1,
                  bytes.withUnsafeMutableBufferPointer({ Darwin.fcntl(fd, F_GETPATH, $0.baseAddress!) }) == 0,
                  let actual = String(validatingUTF8: bytes), !protected(actual),
                  actual.utf8.elementsEqual(resolved.utf8) else {
                return .failed("無法確認 \(displayLabel) 符合測試隔離")
            }
        }
        var data = Data()
        var buf = [UInt8](repeating: 0, count: 16384)
        while true {
            let n = Darwin.read(fd, &buf, buf.count)
            if n > 0 {
                if data.count + n > maxSettingsFileBytes {
                    return .failed("\(displayLabel) 超過 \(maxSettingsFileBytes / (1024 * 1024)) MB 上限")
                }
                data.append(contentsOf: buf[0..<n])
            } else if n == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                let err = errno
                return .failed("讀取 \(displayLabel) 失敗（\(String(cString: strerror(err)))）")
            }
        }
        return .loaded(data, identity)
    }

    static func loadSettings(
        userSettingsPath: String?,
        cwd: String,
        includeProjectSettings: Bool = true,
        homeDirectory: String = NSHomeDirectory(),
        isolateFromUserClaude: Bool? = nil,
        beforeSettingsOpen: ((String) -> Void)? = nil
    ) -> Result<LoadedSettings, GateError> {
        var denyRules: [ParsedDenyRule] = []
        var preToolUseEntries: [PreToolUseEntry] = []
        var loadedUserIdentity: LocalBridge.FileIdentity?

        let requestedIsolation = isolateFromUserClaude ?? shouldIsolateFromUserClaude(
            userSettingsPath: userSettingsPath,
            homeDirectory: homeDirectory
        )
        let isProcessIsolated = isXCTestProcess() || CommandLine.arguments.contains("--state-dir")
        let isolate = requestedIsolation || isProcessIsolated
        let realHostClaudeDir = (NSHomeDirectory() as NSString).appendingPathComponent(".claude")

        // 1. 使用者層 settings.json（合併 deny + 讀取 PreToolUse hooks）
        if let userPath = userSettingsPath {
            // 測試行程或 --state-dir 絕不得讀到宿主真正 ~/.claude 底下任何檔案
            if isProcessIsolated && isPathInsideDirectory(userPath, directory: realHostClaudeDir) {
                EventLog.log("本機模型", "測試隔離已略過指向真實 ~/.claude 的使用者層設定路徑")
            } else {
                let label = displayLabel(for: userPath, homeDirectory: homeDirectory)
                switch readSettingsFileStrict(at: userPath, displayLabel: label, protectedHomes: isolate ? [NSHomeDirectory()] : [], beforeOpen: beforeSettingsOpen) {
                case .missing:
                    break
                case .failed(let msg):
                    return .failure(.message(msg))
                case .loaded(let data, let identity):
                    loadedUserIdentity = identity
                    let settingsDir = (userPath as NSString).deletingLastPathComponent
                    switch parseSettingsJSON(
                        data: data,
                        sourceLabel: label,
                        settingsDirectory: settingsDir,
                        projectDirectory: nil,
                        cwd: cwd,
                        homeDirectory: homeDirectory,
                        loadHooks: true
                    ) {
                    case .success(let parsed):
                        denyRules.append(contentsOf: parsed.denyRules)
                        preToolUseEntries.append(contentsOf: parsed.preToolUseEntries)
                    case .failure(let err):
                        return .failure(err)
                    }
                }
            }
        }

        // 2. 專案層 <cwd>/.claude/settings.json 與 .claude/settings.local.json（v2 #1：只合併 permissions.deny，不執行其中 hooks）
        if includeProjectSettings {
            let projectClaudeDir = (cwd as NSString).appendingPathComponent(".claude")
            // 測試或指定假 settings 時，若 cwd 是家目錄或專案 .claude 指向 ~/.claude，整包略過，絕不讀真實 ~/.claude
            if isolate && isInsideProtectedUserClaude(projectClaudeDir, homeDirectory: homeDirectory) {
                return .success(LoadedSettings(denyRules: denyRules, preToolUseEntries: preToolUseEntries))
            }
            let projectFiles = [
                (projectClaudeDir as NSString).appendingPathComponent("settings.json"),
                (projectClaudeDir as NSString).appendingPathComponent("settings.local.json"),
            ]
            for projPath in projectFiles {
                if isolate && isInsideProtectedUserClaude(projPath, homeDirectory: homeDirectory) {
                    continue
                }
                let label = ".claude/" + (projPath as NSString).lastPathComponent
                switch readSettingsFileStrict(at: projPath, displayLabel: label, protectedHomes: isolate ? [homeDirectory] : [], beforeOpen: beforeSettingsOpen) {
                case .missing:
                    continue
                case .failed(let msg):
                    return .failure(.message(msg))
                case .loaded(let data, let identity):
                    if identity == loadedUserIdentity { continue }
                    switch parseSettingsJSON(
                        data: data,
                        sourceLabel: label,
                        settingsDirectory: projectClaudeDir,
                        projectDirectory: cwd,
                        cwd: cwd,
                        homeDirectory: homeDirectory,
                        loadHooks: false
                    ) {
                    case .success(let parsed):
                        denyRules.append(contentsOf: parsed.denyRules)
                    case .failure(let err):
                        return .failure(err)
                    }
                }
            }
        }

        return .success(LoadedSettings(denyRules: denyRules, preToolUseEntries: preToolUseEntries))
    }

    private static func displayLabel(for path: String, homeDirectory: String) -> String {
        if !homeDirectory.isEmpty, path.hasPrefix(homeDirectory) {
            return "~" + path.dropFirst(homeDirectory.count)
        }
        return (path as NSString).lastPathComponent
    }

    static func parseSettingsJSON(
        data: Data,
        sourceLabel: String,
        settingsDirectory: String,
        projectDirectory: String?,
        cwd: String,
        homeDirectory: String,
        loadHooks: Bool
    ) -> Result<LoadedSettings, GateError> {
        let jsonObj: Any
        do {
            jsonObj = try JSONSerialization.jsonObject(with: data, options: [])
        } catch {
            return .failure(.message("\(sourceLabel) JSON 解析失敗：\(error.localizedDescription)"))
        }
        guard let root = jsonObj as? [String: Any] else {
            return .failure(.message("\(sourceLabel) 頂層必須是 JSON 物件"))
        }

        var denyRules: [ParsedDenyRule] = []
        if let rawPermissions = root["permissions"] {
            guard let permissions = rawPermissions as? [String: Any] else {
                return .failure(.message("\(sourceLabel) 的 permissions 必須是物件"))
            }
            if let rawDeny = permissions["deny"] {
                guard let denyArray = rawDeny as? [Any] else {
                    return .failure(.message("\(sourceLabel) 的 permissions.deny 必須是陣列"))
                }
                for item in denyArray {
                    guard let ruleStr = item as? String else {
                        return .failure(.message("\(sourceLabel) 的 permissions.deny 含非字串項目"))
                    }
                    switch parseDenyRule(
                        ruleStr,
                        sourceLabel: sourceLabel,
                        settingsDirectory: settingsDirectory,
                        projectDirectory: projectDirectory,
                        cwd: cwd,
                        homeDirectory: homeDirectory
                    ) {
                    case .success(let parsed):
                        if let parsed { denyRules.append(parsed) }
                    case .failure(let err):
                        return .failure(err)
                    }
                }
            }
        }

        var preToolUseEntries: [PreToolUseEntry] = []
        if loadHooks, let rawHooks = root["hooks"] {
            guard let hooksDict = rawHooks as? [String: Any] else {
                return .failure(.message("\(sourceLabel) 的 hooks 必須是物件"))
            }
            if let rawPre = hooksDict["PreToolUse"] {
                guard let preArray = rawPre as? [Any] else {
                    return .failure(.message("\(sourceLabel) 的 hooks.PreToolUse 必須是陣列"))
                }
                for entryAny in preArray {
                    guard let entry = entryAny as? [String: Any] else {
                        return .failure(.message("\(sourceLabel) 的 hooks.PreToolUse 含非物件項目"))
                    }
                    let rawMatcher: String?
                    if let m = entry["matcher"] {
                        guard let ms = m as? String else {
                            return .failure(.message("\(sourceLabel) 的 PreToolUse matcher 必須是字串"))
                        }
                        rawMatcher = ms
                    } else {
                        // v2 #5：matcher 省略＝"*"
                        rawMatcher = nil
                    }
                    let compiledMatcher: CompiledMatcher
                    switch compileMatcher(rawMatcher) {
                    case .success(let cm): compiledMatcher = cm
                    case .failure(let err): return .failure(.message("\(sourceLabel)：\(err.text)"))
                    }

                    guard let hookList = entry["hooks"] as? [Any] else {
                        return .failure(.message("\(sourceLabel) 的 PreToolUse 項目缺少有效的 hooks 陣列"))
                    }
                    var specs: [HookSpec] = []
                    for hookAny in hookList {
                        guard let hookObj = hookAny as? [String: Any] else {
                            return .failure(.message("\(sourceLabel) 的 PreToolUse hooks 含非物件項目"))
                        }
                        guard let typeStr = hookObj["type"] as? String, !typeStr.isEmpty else {
                            return .failure(.message("\(sourceLabel) 的 PreToolUse hook 缺少有效的 type 字串"))
                        }
                        if typeStr != "command" {
                            // v2 #5：未支援的 hook type 屬於設定錯誤，無論 matcher 是否命中目前工具，一律 fail-closed 擋下
                            return .failure(.message("\(sourceLabel) 的 PreToolUse hook 使用不支援的類型「\(typeStr)」（fail-closed）"))
                        }
                        guard let cmd = hookObj["command"] as? String,
                              !cmd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                            return .failure(.message("\(sourceLabel) 的 command hook 缺少有效的 command 字串（fail-closed）"))
                        }
                        if cmd.contains("\0") {
                            return .failure(.message("\(sourceLabel) 的 command hook 指令含非法空字元（fail-closed）"))
                        }
                        let timeout = parseHookTimeout(hookObj["timeout"])
                        specs.append(.command(command: cmd, timeout: timeout))
                    }
                    preToolUseEntries.append(PreToolUseEntry(matcher: compiledMatcher, hooks: specs))
                }
            }
        }

        return .success(LoadedSettings(denyRules: denyRules, preToolUseEntries: preToolUseEntries))
    }

    // MARK: - Hook 輸出與結束碼判讀（v2 #4, #5）

    struct HookExecResult: Equatable {
        let launched: Bool
        let spawnError: String?
        let exitCode: Int32
        let stdout: String
        let stderr: String
        let timedOut: Bool
        let cancelled: Bool
        let stdoutTruncated: Bool
        let stdoutDrainTimedOut: Bool
        let stdoutReadError: String?
        let stderrReadError: String?
        let cleanupIncomplete: Bool

        init(
            launched: Bool,
            spawnError: String?,
            exitCode: Int32,
            stdout: String,
            stderr: String,
            timedOut: Bool,
            cancelled: Bool,
            stdoutTruncated: Bool = false,
            stdoutDrainTimedOut: Bool = false,
            stdoutReadError: String? = nil,
            stderrReadError: String? = nil,
            cleanupIncomplete: Bool = false
        ) {
            self.launched = launched
            self.spawnError = spawnError
            self.exitCode = exitCode
            self.stdout = stdout
            self.stderr = stderr
            self.timedOut = timedOut
            self.cancelled = cancelled
            self.stdoutTruncated = stdoutTruncated
            self.stdoutDrainTimedOut = stdoutDrainTimedOut
            self.stdoutReadError = stdoutReadError
            self.stderrReadError = stderrReadError
            self.cleanupIncomplete = cleanupIncomplete
        }
    }

    enum HookOutcome: Equatable {
        case allow
        case ask(reason: String?)
        case block(reason: String, stopTurn: Bool, logDetail: String)
        case cancelled
    }

    // 任意位置參數、截斷的 stderr 與 JSON 理由都可能含私密內容。
    static func hookCommandSummary(_ command: String) -> String { "[已遮蔽]" }

    static func stderrSnippet(_ stderr: String) -> String {
        stderr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : "[已遮蔽]"
    }

    private static func isJSONBoolFalse(_ value: Any?) -> Bool {
        guard let num = value as? NSNumber, CFGetTypeID(num) == CFBooleanGetTypeID() else {
            return false
        }
        return !num.boolValue
    }

    static func interpretHookResult(_ exec: HookExecResult, command: String, timeout: TimeInterval) -> HookOutcome {
        if exec.cancelled { return .cancelled }

        let summary = hookCommandSummary(command)
        let errText = stderrSnippet(exec.stderr)

        func formatBlock(
            primary: String,
            exitLabel: String,
            stopTurn: Bool,
            includeStderr: Bool = true
        ) -> HookOutcome {
            var metaParts = ["hook：\(summary)", exitLabel]
            if includeStderr, !errText.isEmpty, errText != primary {
                metaParts.append("stderr：\(errText)")
            }
            let reason = "\(primary)（\(metaParts.joined(separator: "；"))）"
            let logDetail = "[hook=\(summary), \(exitLabel)] \(primary)" + (includeStderr && !errText.isEmpty && errText != primary ? " | stderr: \(errText)" : "")
            return .block(reason: reason, stopTurn: stopTurn, logDetail: logDetail)
        }

        if exec.cleanupIncomplete {
            return formatBlock(primary: "hook 程序群組無法確認清空（可能逾時）", exitLabel: "exit \(exec.exitCode)", stopTurn: false)
        }

        // 啟動失敗 → fail-closed
        if !exec.launched {
            let msg = "hook 啟動失敗"
            return formatBlock(primary: msg, exitLabel: "exit -1", stopTurn: false)
        }

        // 逾時 → fail-closed
        if exec.timedOut {
            return formatBlock(primary: "hook 執行逾時", exitLabel: "exit \(exec.exitCode)", stopTurn: false)
        }

        // exit 2 → 明確擋下，隱藏 stderr；空 stderr 給預設訊息（v2 #4）
        if exec.exitCode == 2 {
            let msg = errText.isEmpty ? "hook 拒絕執行（未提供 stderr 理由）" : "hook 拒絕執行"
            return formatBlock(primary: msg, exitLabel: "exit 2", stopTurn: false, includeStderr: false)
        }

        // 其他非 0 exit（1、126、127、訊號終止…）→ 刻意採 fail-closed 擋下。
        // 註：與 Claude Code 對非 2 exit 放行的行為不同；對本機／外部模型刻意更嚴，避免 hook 壞掉或找不到腳本時靜默繞過防護。
        if exec.exitCode != 0 {
            let msg = errText.isEmpty ? "hook 異常結束（fail-closed）" : "hook 執行失敗：\(errText)"
            return formatBlock(primary: msg, exitLabel: "exit \(exec.exitCode)", stopTurn: false, includeStderr: false)
        }

        // exit 0：若 stdout 截斷、排空逾時或讀取錯誤，輸出不完整，一律 fail-closed 擋下（避免截斷把拒絕變允許）
        if exec.stdoutReadError != nil {
            return formatBlock(
                primary: "讀取 hook stdout 失敗，輸出不完整（fail-closed）",
                exitLabel: "exit 0",
                stopTurn: false
            )
        }
        if exec.stdoutTruncated {
            return formatBlock(
                primary: "hook stdout 超過 \(maxStdoutBytes / 1024) KiB 上限，輸出不完整（fail-closed）",
                exitLabel: "exit 0",
                stopTurn: false
            )
        }
        if exec.stdoutDrainTimedOut {
            return formatBlock(
                primary: "hook stdout 排空逾時，輸出不完整（fail-closed）",
                exitLabel: "exit 0",
                stopTurn: false
            )
        }
        if exec.stderrReadError != nil {
            return formatBlock(
                primary: "讀取 hook stderr 失敗（fail-closed）",
                exitLabel: "exit 0",
                stopTurn: false
            )
        }

        // exit 0：檢查完整 stdout
        let trimmedOut = exec.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedOut.isEmpty else {
            return .allow
        }

        let parsedJSON: Any
        do {
            parsedJSON = try JSONSerialization.jsonObject(with: Data(trimmedOut.utf8), options: [])
        } catch {
            // v2 #5：exit 0 但輸出以 `{` 開頭卻不是合法 JSON → fail-closed 擋下
            if trimmedOut.hasPrefix("{") {
                return formatBlock(
                    primary: "hook 輸出以 { 開頭但不是合法 JSON（fail-closed）",
                    exitLabel: "exit 0",
                    stopTurn: false
                )
            }
            // 一般非 JSON 文字輸出（例如除錯訊息）在 exit 0 下放行
            return .allow
        }

        guard let obj = parsedJSON as? [String: Any] else {
            if trimmedOut.hasPrefix("{") {
                return formatBlock(primary: "hook JSON 輸出非物件（fail-closed）", exitLabel: "exit 0", stopTurn: false)
            }
            return .allow
        }

        let hookSpecific = obj["hookSpecificOutput"] as? [String: Any]

        // 1. "continue": false → 擋下並中止本輪（v2 #5）
        if isJSONBoolFalse(obj["continue"]) {
            let msg = "hook 回傳 continue: false 中止執行"
            return formatBlock(primary: msg, exitLabel: "exit 0", stopTurn: true)
        }

        // 2. hookSpecificOutput.permissionDecision
        var requestedAsk = false
        var askReason: String?
        if let decision = (hookSpecific?["permissionDecision"] as? String)?.lowercased() {
            switch decision {
            case "deny":
                let msg = "hook 拒絕執行（permissionDecision: deny）"
                return formatBlock(primary: msg, exitLabel: "exit 0", stopTurn: false)
            case "ask":
                requestedAsk = true
                askReason = "hook 要求確認（exit 0）"
            case "allow":
                // allow 不改變 codenv 自己的權限判斷
                break
            default:
                break
            }
        }

        // 3. 舊格式 decision: "block"
        if (obj["decision"] as? String)?.lowercased() == "block" {
            let msg = "hook 拒絕執行（decision: block）"
            return formatBlock(primary: msg, exitLabel: "exit 0", stopTurn: false)
        }

        if requestedAsk {
            return .ask(reason: askReason)
        }
        return .allow
    }

    // MARK: - 取消控制柄與 App 結束保護

    final class CancellationHandle {
        private let lock = NSLock()
        private var cancelled = false
        private weak var currentProcess: HookProcessHandle?

        var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }

        /// 註冊目前正在跑的 hook 程序；若此時已經被取消則立刻回傳 false 並讓呼叫端終止該程序。
        func attach(_ process: HookProcessHandle) -> Bool {
            lock.lock()
            if cancelled {
                lock.unlock()
                process.cancel()
                return false
            }
            currentProcess = process
            lock.unlock()
            return true
        }

        func detach(_ process: HookProcessHandle) {
            lock.lock()
            if currentProcess === process {
                currentProcess = nil
            }
            lock.unlock()
        }

        func cancel() {
            lock.lock()
            cancelled = true
            let proc = currentProcess
            currentProcess = nil
            lock.unlock()
            proc?.cancel()
        }
    }

    private enum ActiveProcessRegistry {
        private static let lock = NSLock()
        private static var active: [ObjectIdentifier: HookProcessHandle] = [:]
        private static var observerInstalled = false

        static func register(_ proc: HookProcessHandle) {
            lock.lock()
            if !observerInstalled {
                observerInstalled = true
                NotificationCenter.default.addObserver(
                    forName: NSApplication.willTerminateNotification,
                    object: nil,
                    queue: nil
                ) { _ in
                    terminateAllForAppExit()
                }
            }
            active[ObjectIdentifier(proc)] = proc
            lock.unlock()
        }

        static func unregister(_ proc: HookProcessHandle) {
            lock.lock()
            active.removeValue(forKey: ObjectIdentifier(proc))
            lock.unlock()
        }

        /// 結束通知回傳後程序可能立刻退出，不能依賴延遲工作或阻塞通知執行緒。
        static func terminateAllForAppExit() {
            lock.lock()
            let procs = Array(active.values)
            lock.unlock()
            for proc in procs { proc.sendTermForAppExit() }
            for proc in procs { proc.sendKillForAppExit() }
        }
    }

    static func terminateAllActiveHooksForAppExit() {
        ActiveProcessRegistry.terminateAllForAppExit()
    }

    struct SpawnOps {
        var waitForExit: (pid_t, UnsafeMutablePointer<siginfo_t>) -> Int32 = {
            Darwin.waitid(P_PID, id_t($0), $1, WEXITED | WNOWAIT)
        }
        var fcntlSetFD: (Int32, Int32) -> Int32 = { fd, val in Darwin.fcntl(fd, F_SETFD, val) }
        var fcntlSetNoSigPipe: (Int32, Int32) -> Int32 = { fd, val in Darwin.fcntl(fd, F_SETNOSIGPIPE, val) }
        var fcntlGetFL: (Int32) -> Int32 = { fd in Darwin.fcntl(fd, F_GETFL) }
        var fcntlSetFL: (Int32, Int32) -> Int32 = { fd, val in Darwin.fcntl(fd, F_SETFL, val) }
        var fileActionsInit: (UnsafeMutablePointer<posix_spawn_file_actions_t?>) -> Int32 = { posix_spawn_file_actions_init($0) }
        var fileActionsAddDup2: (UnsafeMutablePointer<posix_spawn_file_actions_t?>, Int32, Int32) -> Int32 = { posix_spawn_file_actions_adddup2($0, $1, $2) }
        var fileActionsAddChdir: (UnsafeMutablePointer<posix_spawn_file_actions_t?>, String) -> Int32 = { fa, dir in
            dir.withCString { posix_spawn_file_actions_addchdir_np(fa, $0) }
        }
        var attrInit: (UnsafeMutablePointer<posix_spawnattr_t?>) -> Int32 = { posix_spawnattr_init($0) }
        var attrSetFlags: (UnsafeMutablePointer<posix_spawnattr_t?>, Int16) -> Int32 = { posix_spawnattr_setflags($0, $1) }
        var attrSetPGroup: (UnsafeMutablePointer<posix_spawnattr_t?>, pid_t) -> Int32 = { posix_spawnattr_setpgroup($0, $1) }
        var attrSetSigDefault: (UnsafeMutablePointer<posix_spawnattr_t?>, UnsafeMutablePointer<sigset_t>) -> Int32 = { posix_spawnattr_setsigdefault($0, $1) }
        var attrSetSigMask: (UnsafeMutablePointer<posix_spawnattr_t?>, UnsafeMutablePointer<sigset_t>) -> Int32 = { posix_spawnattr_setsigmask($0, $1) }
        var spawn: (
            UnsafeMutablePointer<pid_t>,
            String,
            UnsafePointer<posix_spawn_file_actions_t?>,
            UnsafePointer<posix_spawnattr_t?>,
            UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>,
            UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>
        ) -> Int32 = { pidPtr, path, fa, attr, argv, envp in
            path.withCString { posix_spawn(pidPtr, $0, fa, attr, argv, envp) }
        }

        static let live = SpawnOps()
    }

    final class HookProcessHandle {
        private let waitForExit: (pid_t, UnsafeMutablePointer<siginfo_t>) -> Int32
        private let pid: pid_t
        private let ownPid: pid_t
        private let ownPgrp: pid_t
        private let timeout: TimeInterval
        private let killGrace: TimeInterval
        private let drainGrace: TimeInterval

        private let lock = NSLock()
        private var exited = false
        private var reaped = false
        private var finalized = false
        private var groupConfirmedDead = false
        private var rawExitCode: Int32 = -1
        private var termSent = false
        private var timedOut = false
        private var cancelled = false
        private var stopStdinFlag = false
        private var stopReadFlag = false
        private var outData = Data()
        private var errData = Data()
        private var stdoutTruncated = false
        private var outReachedEOF = false
        private var errReachedEOF = false
        private var outReadError: String?
        private var errReadError: String?
        private var timeoutWork: DispatchWorkItem?
        private var killWork: DispatchWorkItem?

        private let outEOFSem = DispatchSemaphore(value: 0)
        private let errEOFSem = DispatchSemaphore(value: 0)
        private let finishedSem = DispatchSemaphore(value: 0)
        private var cachedResult: HookExecResult?

        var processIdentifier: pid_t { pid }

        private init(
            pid: pid_t,
            ownPid: pid_t,
            ownPgrp: pid_t,
            stdinWriteFd: Int32,
            stdinData: Data,
            outReadFd: Int32,
            errReadFd: Int32,
            timeout: TimeInterval,
            killGrace: TimeInterval,
            drainGrace: TimeInterval,
            waitForExit: @escaping (pid_t, UnsafeMutablePointer<siginfo_t>) -> Int32
        ) {
            self.waitForExit = waitForExit
            self.pid = pid
            self.ownPid = ownPid
            self.ownPgrp = ownPgrp
            self.timeout = timeout
            self.killGrace = killGrace
            self.drainGrace = drainGrace

            ActiveProcessRegistry.register(self)

            startStdinWriter(fd: stdinWriteFd, data: stdinData)
            startReader(
                fd: outReadFd,
                eof: outEOFSem,
                onChunk: { [weak self] chunk in
                    guard let self else { return }
                    self.lock.lock()
                    let room = LocalToolGate.maxStdoutBytes - self.outData.count
                    if room > 0 {
                        self.outData.append(chunk.prefix(room))
                    }
                    if chunk.count > max(0, room) {
                        self.stdoutTruncated = true
                    }
                    self.lock.unlock()
                },
                onEOF: { [weak self] in
                    guard let self else { return }
                    self.lock.lock()
                    self.outReachedEOF = true
                    self.lock.unlock()
                },
                onError: { [weak self] errMsg in
                    guard let self else { return }
                    self.lock.lock()
                    if self.outReadError == nil {
                        self.outReadError = errMsg
                    }
                    self.lock.unlock()
                }
            )
            startReader(
                fd: errReadFd,
                eof: errEOFSem,
                onChunk: { [weak self] chunk in
                    guard let self else { return }
                    self.lock.lock()
                    let room = LocalToolGate.maxStderrBytes - self.errData.count
                    if room > 0 {
                        self.errData.append(chunk.prefix(room))
                    }
                    self.lock.unlock()
                },
                onEOF: { [weak self] in
                    guard let self else { return }
                    self.lock.lock()
                    self.errReachedEOF = true
                    self.lock.unlock()
                },
                onError: { [weak self] errMsg in
                    guard let self else { return }
                    self.lock.lock()
                    if self.errReadError == nil {
                        self.errReadError = errMsg
                    }
                    self.lock.unlock()
                }
            )

            let timeoutItem = DispatchWorkItem { [weak self] in
                self?.requestTerminate(fromTimeout: true, fromCancel: false)
            }
            lock.lock()
            self.timeoutWork = timeoutItem
            lock.unlock()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: timeoutItem)

            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.waitAndFinalize()
            }
        }

        static func run(
            command: String,
            cwd: String,
            environment: [String: String],
            stdinData: Data,
            timeout: TimeInterval,
            killGrace: TimeInterval = defaultKillGraceSeconds,
            drainGrace: TimeInterval = defaultDrainGraceSeconds,
            cancellation: CancellationHandle? = nil,
            spawnOps: SpawnOps = .live
        ) -> HookExecResult {
            if cancellation?.isCancelled == true {
                return HookExecResult(launched: false, spawnError: nil, exitCode: -1, stdout: "", stderr: "", timedOut: false, cancelled: true)
            }

            switch spawn(
                command: command,
                cwd: cwd,
                environment: environment,
                stdinData: stdinData,
                timeout: timeout,
                killGrace: killGrace,
                drainGrace: drainGrace,
                ops: spawnOps
            ) {
            case .failure(let err):
                return HookExecResult(launched: false, spawnError: err.text, exitCode: -1, stdout: "", stderr: "", timedOut: false, cancelled: false)
            case .success(let handle):
                if let cancellation {
                    guard cancellation.attach(handle) else {
                        let res = handle.wait()
                        return HookExecResult(
                            launched: true,
                            spawnError: nil,
                            exitCode: res.exitCode,
                            stdout: res.stdout,
                            stderr: res.stderr,
                            timedOut: false,
                            cancelled: true,
                            stdoutTruncated: res.stdoutTruncated,
                            stdoutDrainTimedOut: res.stdoutDrainTimedOut,
                            stdoutReadError: res.stdoutReadError,
                            stderrReadError: res.stderrReadError,
                            cleanupIncomplete: res.cleanupIncomplete
                        )
                    }
                    defer { cancellation.detach(handle) }
                    return handle.wait()
                }
                return handle.wait()
            }
        }

        private static func spawn(
            command: String,
            cwd: String,
            environment: [String: String],
            stdinData: Data,
            timeout: TimeInterval,
            killGrace: TimeInterval,
            drainGrace: TimeInterval,
            ops: SpawnOps = .live
        ) -> Result<HookProcessHandle, GateError> {
            var inFds: [Int32] = [-1, -1]
            var outFds: [Int32] = [-1, -1]
            var errFds: [Int32] = [-1, -1]

            guard Darwin.pipe(&inFds) == 0 else {
                return .failure(.message("建立 stdin 管線失敗（\(String(cString: strerror(errno)))）"))
            }
            guard Darwin.pipe(&outFds) == 0 else {
                _ = Darwin.close(inFds[0]); _ = Darwin.close(inFds[1])
                return .failure(.message("建立 stdout 管線失敗（\(String(cString: strerror(errno)))）"))
            }
            guard Darwin.pipe(&errFds) == 0 else {
                _ = Darwin.close(inFds[0]); _ = Darwin.close(inFds[1])
                _ = Darwin.close(outFds[0]); _ = Darwin.close(outFds[1])
                return .failure(.message("建立 stderr 管線失敗（\(String(cString: strerror(errno)))）"))
            }

            let allFds = [inFds[0], inFds[1], outFds[0], outFds[1], errFds[0], errFds[1]]
            func closeAllFds() {
                for fd in allFds { _ = Darwin.close(fd) }
            }

            for fd in allFds {
                guard ops.fcntlSetFD(fd, FD_CLOEXEC) != -1 else {
                    let err = errno
                    closeAllFds()
                    return .failure(.message("設定管線 FD_CLOEXEC 失敗（\(String(cString: strerror(err)))）"))
                }
            }
            // stdin 寫端設 F_SETNOSIGPIPE 與 O_NONBLOCK（v2 #6）；stdout／stderr 讀端設 O_NONBLOCK 避免邊界阻塞
            guard ops.fcntlSetNoSigPipe(inFds[1], 1) != -1 else {
                let err = errno
                closeAllFds()
                return .failure(.message("設定 stdin F_SETNOSIGPIPE 失敗（\(String(cString: strerror(err)))）"))
            }
            for nbFd in [inFds[1], outFds[0], errFds[0]] {
                let fl = ops.fcntlGetFL(nbFd)
                guard fl >= 0 else {
                    let err = errno
                    closeAllFds()
                    return .failure(.message("讀取管線旗標 F_GETFL 失敗（\(String(cString: strerror(err)))）"))
                }
                guard ops.fcntlSetFL(nbFd, fl | O_NONBLOCK) != -1 else {
                    let err = errno
                    closeAllFds()
                    return .failure(.message("設定管線 O_NONBLOCK 失敗（\(String(cString: strerror(err)))）"))
                }
            }

            var fileActions: posix_spawn_file_actions_t?
            let faInitRC = ops.fileActionsInit(&fileActions)
            guard faInitRC == 0 else {
                closeAllFds()
                return .failure(.message("初始化 posix_spawn_file_actions 失敗（\(String(cString: strerror(faInitRC)))）"))
            }
            defer { posix_spawn_file_actions_destroy(&fileActions) }

            let dupInRC = ops.fileActionsAddDup2(&fileActions, inFds[0], STDIN_FILENO)
            guard dupInRC == 0 else {
                closeAllFds()
                return .failure(.message("設定子程序 stdin 重導向失敗（\(String(cString: strerror(dupInRC)))）"))
            }
            let dupOutRC = ops.fileActionsAddDup2(&fileActions, outFds[1], STDOUT_FILENO)
            guard dupOutRC == 0 else {
                closeAllFds()
                return .failure(.message("設定子程序 stdout 重導向失敗（\(String(cString: strerror(dupOutRC)))）"))
            }
            let dupErrRC = ops.fileActionsAddDup2(&fileActions, errFds[1], STDERR_FILENO)
            guard dupErrRC == 0 else {
                closeAllFds()
                return .failure(.message("設定子程序 stderr 重導向失敗（\(String(cString: strerror(dupErrRC)))）"))
            }
            guard !cwd.isEmpty, !cwd.contains("\0") else {
                closeAllFds()
                return .failure(.message("設定子程序工作目錄失敗（路徑無效）"))
            }
            let chdirRC = ops.fileActionsAddChdir(&fileActions, cwd)
            guard chdirRC == 0 else {
                closeAllFds()
                return .failure(.message("設定子程序工作目錄失敗（\(String(cString: strerror(chdirRC)))）"))
            }

            var attr: posix_spawnattr_t?
            let attrInitRC = ops.attrInit(&attr)
            guard attrInitRC == 0 else {
                closeAllFds()
                return .failure(.message("初始化 posix_spawnattr 失敗（\(String(cString: strerror(attrInitRC)))）"))
            }
            defer { posix_spawnattr_destroy(&attr) }

            // POSIX_SPAWN_SETPGROUP (pgroup = 0)：子程序自成獨立程序群組（pgid == childPid），絕不同於 codenv 群組。
            // POSIX_SPAWN_CLOEXEC_DEFAULT：除 dup2 到 0/1/2 外，父程序其餘 fd 一律於 exec 關閉。
            // POSIX_SPAWN_SETSIGDEF + POSIX_SPAWN_SETSIGMASK：還原預設訊號處理並清空訊號遮罩。
            let flags = Int16(
                POSIX_SPAWN_SETPGROUP
                | POSIX_SPAWN_CLOEXEC_DEFAULT
                | POSIX_SPAWN_SETSIGDEF
                | POSIX_SPAWN_SETSIGMASK
            )
            let setFlagsRC = ops.attrSetFlags(&attr, flags)
            guard setFlagsRC == 0 else {
                closeAllFds()
                return .failure(.message("設定 posix_spawnattr flags 失敗（\(String(cString: strerror(setFlagsRC)))）"))
            }
            let setPgrpRC = ops.attrSetPGroup(&attr, 0)
            guard setPgrpRC == 0 else {
                closeAllFds()
                return .failure(.message("設定子程序獨立程序群組失敗（\(String(cString: strerror(setPgrpRC)))）"))
            }

            var sigDefault = sigset_t()
            guard sigemptyset(&sigDefault) == 0,
                  sigaddset(&sigDefault, SIGPIPE) == 0,
                  sigaddset(&sigDefault, SIGTERM) == 0,
                  sigaddset(&sigDefault, SIGINT) == 0,
                  sigaddset(&sigDefault, SIGHUP) == 0,
                  sigaddset(&sigDefault, SIGQUIT) == 0 else {
                closeAllFds()
                return .failure(.message("初始化子程序訊號集失敗"))
            }
            let setSigDefRC = ops.attrSetSigDefault(&attr, &sigDefault)
            guard setSigDefRC == 0 else {
                closeAllFds()
                return .failure(.message("設定子程序預設訊號處理失敗（\(String(cString: strerror(setSigDefRC)))）"))
            }

            var sigMask = sigset_t()
            guard sigemptyset(&sigMask) == 0 else {
                closeAllFds()
                return .failure(.message("初始化子程序訊號遮罩失敗"))
            }
            let setSigMaskRC = ops.attrSetSigMask(&attr, &sigMask)
            guard setSigMaskRC == 0 else {
                closeAllFds()
                return .failure(.message("設定子程序訊號遮罩失敗（\(String(cString: strerror(setSigMaskRC)))）"))
            }

            let argvStrings = ["/bin/sh", "-c", command]
            var cArgs: [UnsafeMutablePointer<CChar>?] = []
            cArgs.reserveCapacity(argvStrings.count + 1)
            defer { for ptr in cArgs { if let ptr { free(ptr) } } }
            for s in argvStrings {
                guard let dup = strdup(s) else {
                    closeAllFds()
                    return .failure(.message("配置子程序參數記憶體失敗"))
                }
                cArgs.append(dup)
            }
            cArgs.append(nil)

            let envPairs = environment.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
            var cEnv: [UnsafeMutablePointer<CChar>?] = []
            cEnv.reserveCapacity(envPairs.count + 1)
            defer { for ptr in cEnv { if let ptr { free(ptr) } } }
            for s in envPairs {
                guard let dup = strdup(s) else {
                    closeAllFds()
                    return .failure(.message("配置子程序環境變數記憶體失敗"))
                }
                cEnv.append(dup)
            }
            cEnv.append(nil)

            var childPid: pid_t = -1
            let rc = ops.spawn(&childPid, "/bin/sh", &fileActions, &attr, &cArgs, &cEnv)

            // 父程序立刻關掉子程序那端
            _ = Darwin.close(inFds[0])
            _ = Darwin.close(outFds[1])
            _ = Darwin.close(errFds[1])

            guard rc == 0, childPid > 0 else {
                _ = Darwin.close(inFds[1])
                _ = Darwin.close(outFds[0])
                _ = Darwin.close(errFds[0])
                return .failure(.message("posix_spawn /bin/sh 失敗（\(String(cString: strerror(rc)))）"))
            }

            return .success(HookProcessHandle(
                pid: childPid,
                ownPid: Darwin.getpid(),
                ownPgrp: Darwin.getpgrp(),
                stdinWriteFd: inFds[1],
                stdinData: stdinData,
                outReadFd: outFds[0],
                errReadFd: errFds[0],
                timeout: timeout,
                killGrace: killGrace,
                drainGrace: drainGrace,
                waitForExit: ops.waitForExit
            ))
        }

        func cancel() {
            requestTerminate(fromTimeout: false, fromCancel: true)
        }

        func sendTermForAppExit() {
            lock.lock()
            guard !finalized, !groupConfirmedDead, isSafeTargetGroupLocked() else {
                lock.unlock()
                return
            }
            cancelled = true
            termSent = true
            stopStdinFlag = true
            stopReadFlag = true
            timeoutWork?.cancel(); timeoutWork = nil
            killWork?.cancel(); killWork = nil
            _ = Darwin.kill(-pid, SIGTERM)
            lock.unlock()
        }

        func sendKillForAppExit() {
            lock.lock()
            if !finalized && isGroupAliveLocked() {
                _ = Darwin.kill(-pid, SIGKILL)
            }
            lock.unlock()
        }

        func wait() -> HookExecResult {
            finishedSem.wait()
            finishedSem.signal()
            lock.lock()
            defer { lock.unlock() }
            return cachedResult ?? HookExecResult(
                launched: true, spawnError: nil, exitCode: rawExitCode,
                stdout: "", stderr: "", timedOut: timedOut, cancelled: cancelled
            )
        }

        /// 防呆守衛：絕不可對 pid ≤ 1、codenv 自身 pid 或 codenv 自身程序群組送訊號。
        private func isSafeTargetGroupLocked() -> Bool {
            pid > 1 && pid != ownPid && pid != ownPgrp
        }

        private func isGroupAliveLocked() -> Bool {
            guard !groupConfirmedDead, isSafeTargetGroupLocked() else { return false }
            return Darwin.killpg(pid, 0) == 0 || errno != ESRCH
        }

        private func requestTerminate(fromTimeout: Bool, fromCancel: Bool) {
            lock.lock()
            if finalized || groupConfirmedDead {
                lock.unlock()
                return
            }
            if fromCancel { cancelled = true }
            if termSent {
                if fromCancel {
                    stopStdinFlag = true
                    stopReadFlag = true
                }
                lock.unlock()
                return
            }
            if fromTimeout && !exited {
                // 非阻塞確認子程序是否剛好已退出待收屍
                var info = siginfo_t()
                var rc: Int32 = -1
                repeat {
                    info = siginfo_t()
                    errno = 0
                    rc = Darwin.waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT)
                } while rc == -1 && errno == EINTR
                if (rc == 0 && info.si_pid == pid) || (rc == -1 && errno == ECHILD) {
                    timeoutWork?.cancel(); timeoutWork = nil
                    lock.unlock()
                    return
                }
            }
            if exited {
                timeoutWork?.cancel(); timeoutWork = nil
                stopStdinFlag = true
                stopReadFlag = true
                if !isGroupAliveLocked() {
                    groupConfirmedDead = true
                    killWork?.cancel(); killWork = nil
                    lock.unlock()
                    return
                }
                termSent = true
                if isSafeTargetGroupLocked() {
                    _ = Darwin.kill(-pid, SIGTERM)
                }
                // 強引用 self，確保即使在邊界時點呼叫，寬限期滿後仍必定補送 SIGKILL
                let item = DispatchWorkItem { [self] in self.forceKillGroupIfNeeded() }
                killWork = item
                let grace = killGrace
                lock.unlock()
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + grace, execute: item)
                return
            }

            termSent = true
            if fromTimeout { timedOut = true }
            stopStdinFlag = true
            timeoutWork?.cancel(); timeoutWork = nil

            if isSafeTargetGroupLocked() {
                _ = Darwin.kill(-pid, SIGTERM)
            }
            let item = DispatchWorkItem { [self] in self.forceKillGroupIfNeeded() }
            killWork = item
            let grace = killGrace
            lock.unlock()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + grace, execute: item)
        }

        private func forceKillGroupIfNeeded() {
            lock.lock()
            forceKillGroupIfNeededLocked()
            killWork = nil
            lock.unlock()
        }

        private func forceKillGroupIfNeededLocked() {
            guard !finalized, !groupConfirmedDead, isSafeTargetGroupLocked() else { return }
            if isGroupAliveLocked() {
                _ = Darwin.kill(-pid, SIGKILL)
            } else if exited {
                groupConfirmedDead = true
            }
        }

        /// 以單調時鐘等待程序群組退出；逾寬限期則送 SIGKILL 並限時確認，逾期由呼叫端回報。
        private func ensureProcessGroupTerminated() {
            let termGraceNs = UInt64(max(0, killGrace + 0.15) * 1_000_000_000)
            let termDeadlineNs = DispatchTime.now().uptimeNanoseconds &+ termGraceNs
            while DispatchTime.now().uptimeNanoseconds < termDeadlineNs {
                lock.lock()
                let alive = isGroupAliveLocked()
                if !alive { groupConfirmedDead = true }
                lock.unlock()
                if !alive { return }
                Thread.sleep(forTimeInterval: 0.025)
            }
            lock.lock()
            if !groupConfirmedDead && isGroupAliveLocked() {
                forceKillGroupIfNeededLocked()
            }
            lock.unlock()
            let killDeadlineNs = DispatchTime.now().uptimeNanoseconds &+ 500_000_000
            while DispatchTime.now().uptimeNanoseconds < killDeadlineNs {
                lock.lock()
                let alive = isGroupAliveLocked()
                if !alive { groupConfirmedDead = true }
                lock.unlock()
                if !alive { return }
                Thread.sleep(forTimeInterval: 0.02)
            }
        }

        private func waitAndFinalize() {
            // 第一階段：waitid(WEXITED | WNOWAIT) 等子程序結束但暫不收屍，確保 pid 不會先被重用。
            var info = siginfo_t()
            var waitidRC: Int32 = -1
            repeat {
                info = siginfo_t()
                errno = 0
                waitidRC = waitForExit(pid, &info)
            } while waitidRC == -1 && errno == EINTR

            var status: Int32 = 0
            var waited: pid_t = -1

            // waitid 異常時也只做非阻塞回收，等待期間保留 timeout 與取消能力。
            while true {
                lock.lock()
                waited = Darwin.waitpid(pid, &status, WNOHANG)
                if waited == pid || (waited == -1 && errno != EINTR) { break }
                lock.unlock()
                Thread.sleep(forTimeInterval: 0.01)
            }
            exited = true
            timeoutWork?.cancel(); timeoutWork = nil
            reaped = waited == pid
            if !reaped { groupConfirmedDead = true } // 失去子程序所有權，禁止再用舊 PID 送訊號
            rawExitCode = reaped && waitidRC == 0 ? Self.waitStatusToExitCode(status) : -1
            let wasTerminated = termSent || timedOut || cancelled
            let groupAliveAfterExit = isGroupAliveLocked()
            if !groupAliveAfterExit {
                groupConfirmedDead = true
                killWork?.cancel(); killWork = nil
            } else if !wasTerminated {
                // 正常結束但留有背景孫程序：此時不主動殺孫程序，也不讓它卡住管線；
                // 若排空期間使用者取消，下方收尾迴圈會重檢並確保 SIGKILL 整組。
                killWork?.cancel(); killWork = nil
            }
            lock.unlock()

            // 排空 stdout／stderr；若有背景孫程序握住管子，最多只等 drainGrace 後停止讀取，絕不卡死
            lock.lock()
            stopStdinFlag = true
            lock.unlock()
            let grace = wasTerminated ? min(0.1, drainGrace) : drainGrace
            let drainDeadline = DispatchTime.now() + grace
            let outDone = outEOFSem.wait(timeout: drainDeadline) == .success
            let errDone = errEOFSem.wait(timeout: drainDeadline) == .success
            if !outDone || !errDone {
                lock.lock()
                stopReadFlag = true
                lock.unlock()
                _ = outEOFSem.wait(timeout: .now() + 0.2)
                _ = errEOFSem.wait(timeout: .now() + 0.2)
            } else {
                lock.lock()
                stopReadFlag = true
                lock.unlock()
            }

            // 排空期間可能收到取消。限時補殺後仍無法確認清空時明確回報。
            var attemptedForceKill = false
            while true {
                lock.lock()
                let terminatedNow = termSent || timedOut || cancelled
                let groupStillAlive = isGroupAliveLocked()
                if terminatedNow && groupStillAlive && !attemptedForceKill {
                    attemptedForceKill = true
                    lock.unlock()
                    ensureProcessGroupTerminated()
                    continue
                }
                killWork?.cancel(); killWork = nil
                if !groupStillAlive { groupConfirmedDead = true }
                finalized = true
                let stdoutDrainTimedOut = !outReachedEOF && outReadError == nil
                let result = HookExecResult(
                    launched: true,
                    spawnError: nil,
                    exitCode: rawExitCode,
                    stdout: String(decoding: outData, as: UTF8.self),
                    stderr: String(decoding: errData, as: UTF8.self),
                    timedOut: timedOut,
                    cancelled: cancelled,
                    stdoutTruncated: stdoutTruncated,
                    stdoutDrainTimedOut: stdoutDrainTimedOut,
                    stdoutReadError: outReadError,
                    stderrReadError: errReadError,
                    cleanupIncomplete: terminatedNow && groupStillAlive
                )
                cachedResult = result
                lock.unlock()
                if result.cleanupIncomplete {
                    EventLog.log("本機模型", "hook 程序群組補殺逾期，無法確認清空")
                }
                break
            }

            // 補殺逾期時先通知等待者，保留註冊並在背景觀察，避免無限阻塞工具。
            if cachedResult?.cleanupIncomplete == true {
                observeRemainingGroup()
            } else {
                ActiveProcessRegistry.unregister(self)
            }
            finishedSem.signal()
        }

        private func observeRemainingGroup() {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1) { [self] in
                lock.lock()
                let alive = isGroupAliveLocked()
                if !alive { groupConfirmedDead = true }
                lock.unlock()
                if alive {
                    observeRemainingGroup()
                } else {
                    ActiveProcessRegistry.unregister(self)
                }
            }
        }

        private func startStdinWriter(fd: Int32, data: Data) {
            DispatchQueue.global(qos: .utility).async { [weak self] in
                defer { _ = Darwin.close(fd) }
                guard !data.isEmpty else { return }
                data.withUnsafeBytes { rawBuf in
                    guard let base = rawBuf.baseAddress else { return }
                    var offset = 0
                    let total = rawBuf.count
                    while offset < total {
                        if let self {
                            self.lock.lock()
                            let shouldStop = self.stopStdinFlag
                            self.lock.unlock()
                            if shouldStop { break }
                        } else {
                            break
                        }

                        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                        let ready = Darwin.poll(&pfd, 1, 50)
                        if ready == 0 { continue }
                        if ready < 0 {
                            if errno == EINTR { continue }
                            break
                        }
                        if (pfd.revents & Int16(POLLERR | POLLHUP | POLLNVAL)) != 0 {
                            break
                        }
                        if (pfd.revents & Int16(POLLOUT)) != 0 {
                            let written = Darwin.write(fd, base.advanced(by: offset), total - offset)
                            if written > 0 {
                                offset += written
                            } else if written < 0 {
                                if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK { continue }
                                // EPIPE 等：對方提前關閉 stdin，靜默結束
                                break
                            } else {
                                break
                            }
                        }
                    }
                }
            }
        }

        private func startReader(
            fd: Int32,
            eof: DispatchSemaphore,
            onChunk: @escaping (Data) -> Void,
            onEOF: @escaping () -> Void,
            onError: @escaping (String) -> Void
        ) {
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                defer {
                    _ = Darwin.close(fd)
                    eof.signal()
                }
                var buf = [UInt8](repeating: 0, count: 16384)
                while true {
                    if let self {
                        self.lock.lock()
                        let shouldStop = self.stopReadFlag
                        self.lock.unlock()
                        if shouldStop { break }
                    } else {
                        break
                    }

                    var pfd = pollfd(fd: fd, events: Int16(POLLIN | POLLHUP | POLLERR), revents: 0)
                    let ready = Darwin.poll(&pfd, 1, 50)
                    if ready == 0 { continue }
                    if ready < 0 {
                        if errno == EINTR { continue }
                        onError("poll 失敗（\(String(cString: strerror(errno)))）")
                        break
                    }
                    if (pfd.revents & Int16(POLLIN)) != 0 {
                        let n = Darwin.read(fd, &buf, buf.count)
                        if n > 0 {
                            onChunk(Data(buf[0..<n]))
                        } else if n == 0 {
                            onEOF()
                            break
                        } else if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK {
                            continue
                        } else {
                            onError("read 失敗（\(String(cString: strerror(errno)))）")
                            break
                        }
                    } else if (pfd.revents & Int16(POLLERR | POLLNVAL)) != 0 {
                        onError("管線狀態異常（revents=\(pfd.revents)）")
                        break
                    } else if (pfd.revents & Int16(POLLHUP)) != 0 {
                        // 寫端已關，再 read 一次排清任何殘留資料並確認真正 EOF
                        let n = Darwin.read(fd, &buf, buf.count)
                        if n > 0 {
                            onChunk(Data(buf[0..<n]))
                            continue
                        } else if n == 0 {
                            onEOF()
                            break
                        } else if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK {
                            continue
                        } else {
                            onError("read 失敗（\(String(cString: strerror(errno)))）")
                            break
                        }
                    }
                }
            }
        }

        private static func waitStatusToExitCode(_ rawStatus: Int32) -> Int32 {
            let sig = rawStatus & 0x7f
            if sig == 0 { return (rawStatus >> 8) & 0xff }
            if sig != 0x7f { return 128 + sig }
            return -1
        }
    }

    // MARK: - 總入口：先 deny、再依序跑 PreToolUse hooks

    static func evaluate(
        toolName: String,
        toolInput: [String: Any],
        cwd: String,
        sessionID: String,
        transcriptPath: String,
        permissionMode: String?,
        userSettingsPath: String?,
        includeProjectSettings: Bool = true,
        homeDirectory: String = NSHomeDirectory(),
        isolateFromUserClaude: Bool? = nil,
        additionalFilePathCandidates: [String] = [],
        environmentProvider: (() -> [String: String])? = nil,
        killGrace: TimeInterval? = nil,
        drainGrace: TimeInterval? = nil,
        cancellation: CancellationHandle? = nil,
        spawnOps: SpawnOps = .live,
        captureHooks: (([HookSpec]) -> Void)? = nil,
        approvedHooks: [HookSpec]? = nil
    ) -> Decision {
        if cancellation?.isCancelled == true { return .cancelled }

        // 0. 讀取並驗證設定檔（任何非 ENOENT 錯誤一律 fail-closed）
        let settings: LoadedSettings
        switch loadSettings(
            userSettingsPath: userSettingsPath,
            cwd: cwd,
            includeProjectSettings: includeProjectSettings,
            homeDirectory: homeDirectory,
            isolateFromUserClaude: isolateFromUserClaude
        ) {
        case .success(let loaded):
            settings = loaded
        case .failure(let err):
            let reason = "設定檔異常（fail-closed）：\(err.text)"
            return .block(reason: reason, stopTurn: false, logDetail: reason)
        }

        if cancellation?.isCancelled == true { return .cancelled }

        // 1. 第一關：permissions.deny（命中即擋，不執行 hook）
        var bash = BashAnalysis()
        if toolName == "Bash" {
            guard let cmd = toolInput["command"] as? String else {
                let reason = "缺少有效的 Bash 指令"
                return .block(reason: reason, stopTurn: false, logDetail: reason)
            }
            switch analyzeBash(cmd) {
            case .success(let parsed):
                bash = parsed
            case .failure(let err):
                let reason = "Bash 指令解析失敗（fail-closed）：\(err.text)"
                return .block(reason: reason, stopTurn: false, logDetail: reason)
            }
        }

        var filePathCandidates: [String] = []
        var seenFilePaths: Set<String> = []
        func addFilePathCandidate(_ p: String) {
            guard !p.isEmpty, seenFilePaths.insert(p).inserted else { return }
            filePathCandidates.append(p)
        }
        if toolName == "Read" || toolName == "Write" || toolName == "Edit",
           let rawPath = toolInput["file_path"] as? String, !rawPath.isEmpty {
            let expanded = LocalBridge.path(toolInput, cwd)
            addFilePathCandidate(lexicalStandardizedPath(expanded))
            addFilePathCandidate(LocalBridge.kernelResolvedPath(expanded))
            for extra in additionalFilePathCandidates {
                addFilePathCandidate(extra)
            }
        }

        for rule in settings.denyRules {
            if denyRuleMatches(rule, toolName: toolName, bashCandidates: bash.candidates, filePathCandidates: filePathCandidates) {
                let reason = "命中 permissions.deny 規則「\(rule.raw)」（來源：\(rule.sourceLabel)）"
                return .block(reason: reason, stopTurn: false, logDetail: reason)
            }
        }

        // 不能證明碰不到 deny：hook 照跑（可能直接擋），都沒擋就強制問使用者
        let bashDoubt: Decision? = toolName == "Bash" ? bashDoubtReason(bash, rules: settings.denyRules).map { .ask(reason: bashDoubtPrefix + $0) } : nil

        // 2. 第二關：使用者層 PreToolUse hooks（依序執行，任一擋下即停）
        let matchingEntries = settings.preToolUseEntries.filter { $0.matcher.matches(toolName) }
        let matched = matchingEntries.flatMap(\.hooks)
        captureHooks?(matched)
        if let approvedHooks {
            // 重查 deny 後只接受完全相同的 hook 清單，避免重做有副作用的操作。
            guard matched.elementsEqual(approvedHooks, by: { lhs, rhs in
                guard case let .command(a, t) = lhs, case let .command(b, u) = rhs else { return false }
                return t == u && a.utf8.elementsEqual(b.utf8)
            }) else {
                let reason = "等待核准期間 hook 設定已變更"
                return .block(reason: reason, stopTurn: false, logDetail: reason)
            }
            return .allow
        }
        guard !matchingEntries.isEmpty else {
            return bashDoubt ?? .allow
        }

        let payload = buildHookStdinPayload(
            sessionID: sessionID,
            transcriptPath: transcriptPath,
            cwd: cwd,
            toolName: toolName,
            toolInput: toolInput,
            permissionMode: permissionMode
        )
        let stdinData: Data
        do {
            stdinData = try JSONSerialization.data(withJSONObject: payload, options: [])
        } catch {
            let reason = "無法序列化 PreToolUse hook 輸入 JSON（fail-closed）：\(error.localizedDescription)"
            return .block(reason: reason, stopTurn: false, logDetail: reason)
        }

        var env = environmentProvider?() ?? hookEnvironment(cwd: cwd)
        if env["CLAUDE_PROJECT_DIR"] == nil {
            env["CLAUDE_PROJECT_DIR"] = cwd
        }
        let effectiveKillGrace = killGrace ?? defaultKillGraceSeconds
        let effectiveDrainGrace = drainGrace ?? defaultDrainGraceSeconds

        var forceAsk = false
        var firstAskReason: String?

        var hookNumber = 0
        for entry in matchingEntries {
            for spec in entry.hooks {
                hookNumber += 1
                if cancellation?.isCancelled == true { return .cancelled }

                switch spec {
                case .unsupportedType(let typeStr):
                    let reason = "PreToolUse hook 使用不支援的類型「\(typeStr)」（fail-closed）"
                    return .block(reason: reason, stopTurn: false, logDetail: reason)
                case .invalid(let msg):
                    let reason = "PreToolUse hook 設定無效（fail-closed）：\(msg)"
                    return .block(reason: reason, stopTurn: false, logDetail: reason)
                case .command(let cmd, let timeout):
                    let exec = HookProcessHandle.run(
                        command: cmd,
                        cwd: cwd,
                        environment: env,
                        stdinData: stdinData,
                        timeout: timeout,
                        killGrace: effectiveKillGrace,
                        drainGrace: effectiveDrainGrace,
                        cancellation: cancellation,
                        spawnOps: spawnOps
                    )
                    switch interpretHookResult(exec, command: cmd, timeout: timeout) {
                    case .cancelled:
                        return .cancelled
                    case .block(let reason, let stopTurn, let logDetail):
                        return .block(reason: "hook #\(hookNumber) \(reason)", stopTurn: stopTurn, logDetail: "hook #\(hookNumber) \(logDetail)")
                    case .ask(let reason):
                        forceAsk = true
                        if firstAskReason == nil { firstAskReason = reason }
                    case .allow:
                        break
                    }
                }
            }
        }

        if forceAsk, bashDoubt == nil {
            return .ask(reason: firstAskReason)
        }
        return bashDoubt ?? .allow
    }
}
