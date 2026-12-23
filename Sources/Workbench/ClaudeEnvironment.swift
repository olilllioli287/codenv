import Foundation
import Darwin
import CryptoKit

/// 不以 state.json 的路徑開檔。所有帳號目錄操作從受信任父目錄逐層開啟。
private final class ClaudeDirectory {
    let fd: Int32
    let node: ClaudeAccount.Node

    init(_ parent: Int32, _ name: String, strict: Bool = false) throws {
        let f = openat(parent, name, O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC | O_RDONLY)
        var st = stat()
        guard f >= 0, fstat(f, &st) == 0,
              st.st_uid == getuid() || (!strict && st.st_uid == 0),
              strict ? (st.st_mode & 0o7777 == 0o700) :
                (st.st_mode & 0o022 == 0 || (st.st_uid == 0 && st.st_mode & 0o1000 != 0)) else {
            if f >= 0 { close(f) }
            throw ClaudeBlock("目錄類型、權限或擁有者異常（\(name)）", disable: true)
        }
        fd = f
        node = .init(device: UInt64(st.st_dev), inode: st.st_ino)
    }
    deinit { close(fd) }

    static func openPath(_ path: String) throws -> ClaudeDirectory {
        guard path.hasPrefix("/") else { throw ClaudeBlock("需要絕對路徑") }
        var d = try ClaudeDirectory(AT_FDCWD, "/")
        for part in path.split(separator: "/") {
            guard part != "..", part != "." else { throw ClaudeBlock("目錄越界", disable: true) }
            d = try ClaudeDirectory(d.fd, String(part))
        }
        return d
    }

    func info(_ name: String) throws -> stat? {
        var st = stat()
        if fstatat(fd, name, &st, AT_SYMLINK_NOFOLLOW) == 0 { return st }
        if errno == ENOENT { return nil }
        throw ClaudeBlock("無法核對目錄項目", disable: true)
    }

    // 只接受市集套件內兩種 skills 別名。從已開啟的套件根重新核對實體目錄，不跟隨連結。
    private func checkSkillAlias(_ name: String, path: [String], package: ClaudeDirectory?) throws {
        let invalid = ClaudeBlock("外掛技能連結異常", disable: true)
        guard let package else { throw invalid }
        let target: String
        switch Array(path.dropFirst(3)) {
        case [".qwenpaw-plugin"] where name == "skills":
            target = "../skills"
        case [".agents", "skills"] where !name.contains("/") && !name.contains("�"):
            target = "../../skills/" + name
        default: throw invalid
        }
        var bytes = [CChar](repeating: 0, count: target.utf8.count + 1)
        guard readlinkat(fd, name, &bytes, bytes.count) == target.utf8.count,
              bytes.dropLast().map({ UInt8(bitPattern: $0) }).elementsEqual(target.utf8) else { throw invalid }
        let skills = try ClaudeDirectory(package.fd, "skills")
        if path.count == 5 { _ = try ClaudeDirectory(skills.fd, name) }
    }

    func checkContents(except links: Set<String> = [], path: [String] = [], package: ClaudeDirectory? = nil) throws {
        guard let stream = fdopendir(dup(fd)) else { throw ClaudeBlock("無法檢查獨立目錄") }
        defer { closedir(stream) }
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                if errno != 0 { throw ClaudeBlock("目錄檢查未完成") }
                break
            }
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                String(cString: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self))
            }
            if name == "." || name == ".." || links.contains(name) { continue }
            guard let st = try info(name), st.st_uid == getuid() else { throw ClaudeBlock("獨立項目已變動", disable: true) }
            switch st.st_mode & S_IFMT {
            case S_IFDIR:
                let child = try ClaudeDirectory(fd, name)
                try child.checkContents(path: path + [name],
                    package: path == ["plugins", "marketplaces"] ? child : package)
            case S_IFLNK where st.st_nlink == 1:
                try checkSkillAlias(name, path: path, package: package)
            case S_IFREG where st.st_nlink == 1, S_IFSOCK: break
            default: throw ClaudeBlock("獨立項目有連結或類型異常", disable: true)
            }
        }
    }
}

struct ClaudeEnvironment: Equatable {
    let root: String
    let cwd: String
    let fingerprint: Data
    let executable: String
    static let shared = ["settings.json", "hooks", "skills", "CLAUDE.md", "agents", "commands"]
    // Foundation 在 macOS 會將 /private/tmp 折成 /tmp（符號連結），實體邊界用 realpath。
    static func physical(_ path: String) -> String? {
        guard let p = realpath(path, nil) else { return nil }
        defer { free(p) }
        return String(cString: p)
    }
    static var testing: Bool { ClaudeTestRoots.unitRoot != nil || CommandLine.arguments.contains("--state-dir") }
    static func flag(_ key: String) -> String? {
        let a = CommandLine.arguments
        guard let i = a.firstIndex(of: key), i + 1 < a.count, a[i+1].hasPrefix("/") else { return nil }
        let path = a[i+1]
        if path.hasPrefix("/tmp/") || path.hasPrefix("/var/") { return "/private" + path }
        return path
    }
    static var cli: String? {
        if ClaudeTestRoots.unitRoot != nil { return nil }
        if testing {
            if CommandLine.arguments.contains("--chat-claude") { return flag("--chat-claude") }
            return [NSHomeDirectory() + "/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude"]
                .first { FileManager.default.isExecutableFile(atPath: $0) }
        }
        return UsageMonitor.claudePath
    }

    static var parent: String {
        guard testing else { return NSHomeDirectory() + "/.claude-codenv" }
        if let root = ClaudeTestRoots.unitRoot { return root.appendingPathComponent("claude-accounts").path }
        return flag("--claude-accounts-dir") ?? ClaudeTestRoots.state?.appendingPathComponent("claude-accounts").path ?? ""
    }

    static func create(name: String, register: (ClaudeAccount) throws -> Void = { _ in }) throws -> ClaudeAccount {
        let id = UUID()
        var a = ClaudeAccount(id: id, name: name, configDirectory: parent + "/" + id.uuidString)
        _ = try validate(&a, cwd: a.configDirectory, create: true, register: register)
        return a
    }

    static func validate(_ a: inout ClaudeAccount, cwd: String, create: Bool = false, readOnly: Bool = false,
                         warn: (String) -> Void = { _ in },
                         register: (ClaudeAccount) throws -> Void = { _ in }) throws -> Self {
        let path = parent + "/" + a.id.uuidString
        guard !parent.isEmpty, !a.disabled, path == a.configDirectory, create || a.rootIdentity != nil else {
            throw ClaudeBlock("帳號路徑或登記異常", disable: true)
        }
        let base = URL(fileURLWithPath: parent)
        let outer = try ClaudeDirectory.openPath(base.deletingLastPathComponent().path)
        let madeParent = create && mkdirat(outer.fd, base.lastPathComponent, 0o700) == 0
        if create && !madeParent && errno != EEXIST {
            throw ClaudeBlock("無法建立帳號父目錄")
        }
        let p = try ClaudeDirectory(outer.fd, base.lastPathComponent, strict: true)
        // 只回滾本次排他建立、身分仍相同的項目。保留被外部換掉的現場。
        var committed = false
        var created: [(String, ClaudeAccount.Node)] = []
        func undo(_ dir: ClaudeDirectory, _ name: String, _ node: ClaudeAccount.Node, flags: Int32 = 0) {
            guard let st = try? dir.info(name), st.st_ino == node.inode, UInt64(st.st_dev) == node.device else { return }
            _ = unlinkat(dir.fd, name, flags)
        }
        defer {
            if madeParent && !committed { undo(outer, base.lastPathComponent, p.node, flags: AT_REMOVEDIR) }
        }
        if create && mkdirat(p.fd, a.id.uuidString, 0o700) != 0 { throw ClaudeBlock("帳號根已存在或無法建立") }
        let r = try ClaudeDirectory(p.fd, a.id.uuidString, strict: true)
        defer {
            if !committed {
                for (name, node) in created.reversed() { undo(r, name, node) }
                if create { undo(p, a.id.uuidString, r.node, flags: AT_REMOVEDIR) }
            }
        }
        if create && mkdirat(r.fd, "projects", 0o700) != 0 { throw ClaudeBlock("無法建立獨立 projects") }
        let projects = try ClaudeDirectory(r.fd, "projects", strict: true)
        defer {
            if create && !committed { undo(r, "projects", projects.node, flags: AT_REMOVEDIR) }
        }
        var identity = ClaudeAccount.RootIdentity(parent: p.node, root: r.node, projects: projects.node, links: [:])
        if let old = a.rootIdentity {
            guard old.parent == p.node, old.root == r.node, old.projects == projects.node,
                  old.links.keys.allSatisfy(shared.contains), old.links["settings.json"] != nil, old.links["hooks"] != nil else {
                throw ClaudeBlock("帳號根、projects 或連結登記已變動", disable: true)
            }
        }
        let home = ClaudeSessions.home.path
        let source = try ClaudeDirectory.openPath(home)
        func checkLink(_ name: String, required: Bool) throws {
            let target = home + "/" + name
            let registered = a.rootIdentity?.links[name]
            let current = try r.info(name)
            if let src = try source.info(name) {
                try validateSharedItem(src, name: name)
            } else if registered == nil {
                guard let current else {
                    if required { throw ClaudeBlock("預設根缺少 \(name)") }
                    return
                }
                guard !required else { throw ClaudeBlock("拒絕接管 \(name)", disable: true) }
                try validateSharedItem(current, name: name)
                warn("預設根沒有 \(name)，使用帳號專屬項目")
                return
            }
            // 來源暫時消失時仍核對已登記的連結，避免接管被替換的項目。
            if registered == nil {
                guard current == nil else { throw ClaudeBlock("拒絕接管 \(name)", disable: true) }
                guard !readOnly else { throw ClaudeBlock("共用來源已變動，請重新檢查帳號") }
                guard symlinkat(target, r.fd, name) == 0 else { throw ClaudeBlock("無法建立共用連結 \(name)") }
                guard let made = try r.info(name), made.st_mode & S_IFMT == S_IFLNK else {
                    throw ClaudeBlock("新連結異常", disable: true)
                }
                created.append((name, .init(device: UInt64(made.st_dev), inode: made.st_ino)))
            }
            var buf = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
            guard let st = try r.info(name), st.st_mode & S_IFMT == S_IFLNK, st.st_uid == getuid(), st.st_nlink == 1,
                  readlinkat(r.fd, name, &buf, Int(PATH_MAX)) == target.utf8.count, String(cString: buf) == target else {
                throw ClaudeBlock("連結 \(name) 異常", disable: true)
            }
            let link = ClaudeAccount.Link(device: UInt64(st.st_dev), inode: st.st_ino, target: target)
            guard registered == nil || registered == link else { throw ClaudeBlock("連結 \(name) 已替換", disable: true) }
            identity.links[name] = link
        }
        for name in shared {
            let required = name == "settings.json" || name == "hooks"
            try checkLink(name, required: required)
        }
        try r.checkContents(except: Set(shared))
        let digest = try settings(root: path, cwd: cwd, warn: warn) { throw $0 }
        if a.rootIdentity != identity {
            var updated = a
            updated.rootIdentity = identity
            try register(updated)
            a = updated
        }
        committed = true
        return Self(root: path, cwd: cwd, fingerprint: digest,
                    executable: cli ?? "")
    }

    // 唯讀查詢只開啟歷史所在路徑，不補鏈、不探測、不變更帳號狀態。
    /// allowDisabled 只給「把對話帶離停用帳號」用；目錄身分、擁有者與連結的檢查照舊，對不上仍拒絕。
    static func historyURL(_ account: ClaudeAccount, cwd: String, session: UUID, allowDisabled: Bool = false) throws -> URL {
        let invalid = ClaudeBlock("歷史目錄或檔案異常")
        let path = parent + "/" + account.id.uuidString
        guard !parent.isEmpty, allowDisabled || !account.disabled, account.configDirectory == path,
              let identity = account.rootIdentity else { throw invalid }
        let base = URL(fileURLWithPath: parent)
        let outer = try ClaudeDirectory.openPath(base.deletingLastPathComponent().path)
        let p = try ClaudeDirectory(outer.fd, base.lastPathComponent, strict: true)
        let root = try ClaudeDirectory(p.fd, account.id.uuidString, strict: true)
        let projects = try ClaudeDirectory(root.fd, "projects", strict: true)
        guard identity.parent == p.node, identity.root == root.node, identity.projects == projects.node else { throw invalid }
        let url = Self.transcript(session, root: path, cwd: cwd)
        let slug = url.deletingLastPathComponent().lastPathComponent
        guard !slug.isEmpty, cwd.hasPrefix("/") else { throw invalid }
        if try projects.info(slug) != nil {
            let dir = try ClaudeDirectory(projects.fd, slug)
            if let file = try dir.info(url.lastPathComponent) {
                guard file.st_mode & S_IFMT == S_IFREG, file.st_uid == getuid(), file.st_nlink == 1 else { throw invalid }
            }
        }
        return url
    }

    static func validateSharedItem(_ item: stat, name: String) throws {
        let file = name == "settings.json" || name == "CLAUDE.md"
        guard item.st_uid == getuid(), item.st_mode & 0o022 == 0,
              item.st_mode & S_IFMT == (file ? S_IFREG : S_IFDIR), !file || item.st_nlink == 1 else {
            throw ClaudeBlock("共用項目 \(name) 擁有者、權限或類型異常", disable: true)
        }
    }

    private static func inspect(_ settings: [String: Any], source: String, block: (ClaudeBlock) throws -> Void) rethrows {
        for key in ["apiKeyHelper", "forceLoginMethod", "forceLoginOrgUUID", "awsAuthRefresh",
                    "awsCredentialExport", "gcpAuthRefresh", "proxy"] where settings[key] != nil {
            try block(ClaudeBlock("\(source).\(key) 含不支援的設定鍵"))
        }
        if settings["disableAllHooks"] as? Bool == true {
            try block(ClaudeBlock("\(source).disableAllHooks 含不支援的設定鍵"))
        }
        if let permissions = settings["permissions"] as? [String: Any],
           permissions["defaultMode"] as? String == "bypassPermissions" {
            try block(ClaudeBlock("\(source).permissions.defaultMode 含不支援的設定鍵"))
        }
        guard let env = settings["env"] as? [String: Any] else { return }
        let overrides: Set<String> = [
            "CLAUDE_CONFIG_DIR", "CLAUDE_CODE_OAUTH_TOKEN", "CLAUDE_CODE_OAUTH_TOKEN_FILE_DESCRIPTOR",
            "CLAUDE_CODE_API_KEY_FILE_DESCRIPTOR", "CLAUDE_CODE_USE_BEDROCK", "CLAUDE_CODE_USE_VERTEX",
            "CLAUDE_CODE_USE_FOUNDRY", "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY",
            "AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY", "AWS_SESSION_TOKEN", "AWS_PROFILE",
            "AWS_DEFAULT_PROFILE", "AWS_SHARED_CREDENTIALS_FILE", "AWS_CONFIG_FILE", "AWS_ROLE_ARN",
            "AWS_WEB_IDENTITY_TOKEN_FILE", "AWS_BEARER_TOKEN_BEDROCK", "AWS_ENDPOINT_URL",
            "GOOGLE_APPLICATION_CREDENTIALS", "AZURE_CLIENT_SECRET", "AZURE_CLIENT_ID", "AZURE_TENANT_ID"
        ]
        for key in env.keys.sorted() {
            let k = key.uppercased()
            let anthropic = k.hasPrefix("ANTHROPIC_") && ["_API_KEY", "_AUTH_TOKEN", "_BASE_URL",
                "_CUSTOM_HEADERS", "_FOUNDRY_RESOURCE", "_VERTEX_PROJECT_ID"].contains(where: k.hasSuffix)
            if anthropic || overrides.contains(k) || k.hasPrefix("AWS_CONTAINER_CREDENTIALS_")
                || k.hasPrefix("AWS_ENDPOINT_URL_") {
                let field = key.utf8.allSatisfy { (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 95 } ? key : "*"
                try block(ClaudeBlock("\(source).env.\(field) 含不支援的設定鍵"))
            }
        }
    }

    // 不呼叫會建立目錄的啟動流程，也不載入帳號、登入狀態或 CLI。
    static func dryRun() -> Int32 {
        var status: Int32 = 0
        func block(_ reason: String) {
            status = 1
            print("阻擋　" + reason)
        }
        do { try ClaudeTestRoots.preflight(readOnly: true) }
        catch {
            block("測試根　路徑缺漏或越界")
            return 1
        }
        var base = URL(fileURLWithPath: parent)
        // 一般測試啟動會先建立 state。唯讀模式只確認能否在上一層建立它。
        if testing, let state = ClaudeTestRoots.state, base.deletingLastPathComponent().path == state.path,
           !FileManager.default.fileExists(atPath: state.path) {
            base = state
        }
        do {
            let outer = try ClaudeDirectory.openPath(base.deletingLastPathComponent().path)
            let dir = try outer.info(base.lastPathComponent) == nil
                ? outer : ClaudeDirectory(outer.fd, base.lastPathComponent, strict: true)
            if faccessat(dir.fd, ".", W_OK | X_OK, 0) != 0 { block("帳號父目錄　無法寫入") }
        } catch { block("帳號父目錄　路徑、權限或擁有者異常") }

        if let source = try? ClaudeDirectory.openPath(ClaudeSessions.home.path) {
            for name in shared {
                do {
                    if let item = try source.info(name) {
                        try validateSharedItem(item, name: name)
                    } else if name == "hooks" { block("hooks　缺少共用目錄") }
                } catch { block("\(name)　擁有者、權限或類型異常") }
            }
        } else { block("預設根　路徑、權限或擁有者異常") }

        // 尚未建立的新根沒有本機或專案設定，從帳號父目錄開始往上查。
        do {
            _ = try settings(root: nil, cwd: parent, warn: { print("警告　" + $0) }) {
                block($0.localizedDescription)
            }
        } catch { block("設定　無法完成檢查") }
        return status
    }

    private static func settings(root: String?, cwd: String, warn: (String) -> Void,
                                 block: (ClaudeBlock) throws -> Void) throws -> Data {
        let home = ClaudeSessions.home.path
        let boundary = testing ? (parent as NSString).deletingLastPathComponent : "/"
        if root != nil {
            guard cwd.hasPrefix("/"), !testing || cwd.hasPrefix(boundary + "/"),
                  physical(cwd) == cwd else { throw ClaudeBlock("工作目錄越界或含連結") }
        }
        let managed = testing ? boundary + "/managed-settings.json" : "/Library/Application Support/ClaudeCode/managed-settings.json"
        var paths = [(home + "/settings.json", "settings.json"),
                     (home + "/settings.local.json", "settings.local.json")]
        if let root { paths.append((root + "/settings.local.json", "帳號/settings.local.json")) }
        paths.append((managed, "managed-settings.json"))
        var dir = URL(fileURLWithPath: cwd)
        var depth = 0
        while true {
            for name in ["settings.json", "settings.local.json"] {
                paths.append((dir.appendingPathComponent(".claude/" + name).path, "專案[\(depth)]/.claude/" + name))
            }
            if dir.path == boundary || dir.path == "/" { break }
            dir.deleteLastPathComponent()
            depth += 1
        }
        var hash = SHA256()
        var seen = Set<String>()
        for (index, entry) in paths.enumerated() {
            let (path, label) = entry
            if root == nil && !seen.insert(path).inserted { continue }
            var st = stat()
            if lstat(path, &st) != 0 && errno == ENOENT && index != 0 { continue }
            let data: Data
            do { data = try safeData(path, label: label) }
            catch {
                // 專案權限異常只擋當次使用，不代表帳號根遭到替換。
                let disable = !label.hasPrefix("專案") && (error as? ClaudeBlock)?.disable == true
                try block(ClaudeBlock("\(label) 缺少、無法讀取或權限異常", disable: disable))
                continue
            }
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                try block(ClaudeBlock("\(label) 無法解析"))
                continue
            }
            try inspect(json, source: label, block: block)
            let rules = json["permissions"] as? [String: Any]
            if json["permissions"] != nil && rules == nil {
                try block(ClaudeBlock("\(label).permissions 權限格式錯誤"))
            }
            for key in ["allow", "ask", "deny"] where rules?[key] != nil {
                guard let list = rules?[key] as? [String],
                      list.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
                    try block(ClaudeBlock("\(label).permissions.\(key) 權限規則格式錯誤"))
                    continue
                }
            }
            hash.update(data: Data(path.utf8))
            hash.update(data: data)
            if index == 0 {
                if (rules?["deny"] as? [String])?.isEmpty != false {
                    warn("\(label).permissions.deny 未設定拒絕規則")
                }
                let hooks = json["hooks"] as? [String: Any]
                let groups = hooks?["PreToolUse"] as? [[String: Any]]
                if groups?.contains(where: { ($0["hooks"] as? [[String: Any]])?.isEmpty == false }) != true {
                    warn("\(label).hooks.PreToolUse 未設定工具執行前檢查")
                }
            }
        }
        return Data(hash.finalize())
    }

    private static func safeData(_ path: String, label: String) throws -> Data {
        let url = URL(fileURLWithPath: path)
        let dir = try ClaudeDirectory.openPath(url.deletingLastPathComponent().path)
        guard let s = try dir.info(url.lastPathComponent), s.st_mode & S_IFMT == S_IFREG,
              s.st_nlink == 1, s.st_mode & 0o022 == 0, s.st_uid == getuid() || s.st_uid == 0 else {
            throw ClaudeBlock("\(label) 缺少或權限異常")
        }
        let fd = openat(dir.fd, url.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw ClaudeBlock("\(label) 無法讀取") }
        defer { close(fd) }
        var actual = stat()
        guard fstat(fd, &actual) == 0, actual.st_ino == s.st_ino, actual.st_dev == s.st_dev,
              let data = try FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: 16_777_217),
              data.count <= 16_777_216 else { throw ClaudeBlock("\(label) 讀取異常") }
        return data
    }

    var variables: [String: String] { variables(adding: [:]) }

    func variables(adding extra: [String: String], prependingPath: String? = nil) -> [String: String] {
        // Workspace 已限制繼承來源。額外值也採允許清單，避免引進認證或代理。
        let allowed = Set(["CODENV_CONVERSATION", "CODENV_UNATTENDED_FILE", "AI_WORKBENCH_TEST_CWD",
                           "CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION", "CLAUDE_CODE_ARTIFACT", "CLAUDE_CODE_AUTO_COMPACT_WINDOW",
                           "RTK_TELEMETRY_DISABLED", "RTK_SUPPRESS_HOOK_WARNING", "RTK_CONFIG_DIR", "RTK_DB_PATH"])

        var env: [String: String] = [:]
        for item in Workspace.environment() {
            guard let i = item.firstIndex(of: "=") else { continue }
            env[String(item[..<i])] = String(item[item.index(after: i)...])
        }
        env = env.filter { key, _ in
            let k = key.uppercased()
            return ["HOME", "USER", "LOGNAME", "SHELL", "TMPDIR", "SSH_AUTH_SOCK", "__CF_USER_TEXT_ENCODING",
                    "PATH", "LANG", "TERM", "COLORTERM", "AI_WORKBENCH"].contains(k) || k.hasPrefix("CODENV_")
        }
        env.merge(extra.filter { allowed.contains($0.key) }) { _, new in new }
        if let prependingPath, !prependingPath.isEmpty {
            let current = env["PATH"] ?? ""
            env["PATH"] = current.isEmpty ? prependingPath : "\(prependingPath):\(current)"
        }
        env["CLAUDE_CONFIG_DIR"] = root
        env["CODENV_CLAUDE_HOME"] = root
        return env
    }

    private func output(_ args: [String]) throws -> Data {
        guard executable.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: executable) else {
            throw ClaudeBlock("找不到 Claude CLI")
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = args
        var env = variables
        // 預設帳號不可顯式設定 CLAUDE_CONFIG_DIR，否則 CLI 會選到另一個登入項目。
        if !Self.testing && root == ClaudeSessions.home.path { env.removeValue(forKey: "CLAUDE_CONFIG_DIR") }
        p.environment = env
        p.currentDirectoryURL = URL(fileURLWithPath: cwd)
        guard let result = BoundedProcess.run(p, input: nil, timeout: 5, drainGrace: 0.25, killGrace: 0.25,
                                              maxCapturedBytesPerStreamForTesting: 65536),
              !result.timedOut, !result.stdoutTruncated else { throw ClaudeBlock("Claude 查詢失敗或逾時") }
        // 未登入時 auth status 正常回傳 JSON，但結束碼為 1。
        return result.stdout
    }

    struct Status: Decodable {
        let loggedIn: Bool
        let authMethod: String?
        let configDirectory: String
    }

    func status() throws -> Bool {
        let version = String(decoding: try output(["--version"]), as: UTF8.self)
        let parts = version.split(whereSeparator: \.isWhitespace).first?.split(separator: ".", omittingEmptySubsequences: false) ?? []
        let numbers = parts.compactMap { part in part.utf8.allSatisfy({ (48...57).contains($0) }) ? Int(part) : nil }
        guard parts.count == 3, numbers.count == 3, numbers.allSatisfy({ $0 >= 0 }),
              !numbers.lexicographicallyPrecedes([2, 1, 346]) else { throw ClaudeBlock("需要 Claude 2.1.346 以上") }
        let data = try output(["auth", "status"])
        guard let result = try? JSONDecoder().decode(Status.self, from: data) else { throw ClaudeBlock("不支援此登入狀態格式") }
        guard result.configDirectory.hasPrefix("/"), (result.configDirectory as NSString).standardizingPath == (root as NSString).standardizingPath else {
            throw ClaudeBlock("Claude 回報的帳號目錄不符", disable: true)
        }
        guard !result.loggedIn || result.authMethod == "claude.ai" else { throw ClaudeBlock("僅支援 Claude.ai 訂閱") }
        return result.loggedIn
    }

    /// 將附加設定（`hooks`、`permissions` 等）以「陣列追加、不覆蓋既有項目」的方式合併進基礎設定。
    /// 預設帳號（`ChatSession.claudeSettingsPath`）與帳號環境（`ClaudeEnvironment.protectedSettings`）共用此函式。
    static func mergeSettings(_ base: [String: Any], overlay: [String: Any]) -> [String: Any] {
        var result = base
        for (key, value) in overlay {
            if key == "hooks", let overlayHooks = value as? [String: Any] {
                var mergedHooks = result["hooks"] as? [String: Any] ?? [:]
                for (event, entries) in overlayHooks {
                    if let overlayList = entries as? [Any], let existingList = mergedHooks[event] as? [Any] {
                        mergedHooks[event] = existingList + overlayList
                    } else {
                        mergedHooks[event] = entries
                    }
                }
                result["hooks"] = mergedHooks
            } else if key == "permissions", let overlayPerms = value as? [String: Any] {
                var mergedPerms = result["permissions"] as? [String: Any] ?? [:]
                for (permKey, permVal) in overlayPerms {
                    if let overlayList = permVal as? [String], let existingList = mergedPerms[permKey] as? [String] {
                        mergedPerms[permKey] = existingList + overlayList
                    } else {
                        mergedPerms[permKey] = permVal
                    }
                }
                result["permissions"] = mergedPerms
            } else {
                result[key] = value
            }
        }
        return result
    }

    func protectedSettings(_ base: String?) throws -> String {
        var json: [String: Any] = [:]
        if let base {
            guard let obj = try JSONSerialization.jsonObject(with: Data(base.utf8)) as? [String: Any] else {
                throw ClaudeBlock("附加設定格式錯誤")
            }
            try Self.inspect(obj, source: "附加設定") { throw $0 }
            json = obj
        }
        if var permissions = json["permissions"] as? [String: Any],
           let existingDeny = permissions["deny"] as? [String] {
            permissions["deny"] = existingDeny.map { $0.replacingOccurrences(of: "~/.claude", with: "/" + root) }
            json["permissions"] = permissions
        }
        var protectionRules: [String] = []
        for path in [Self.parent, root, ClaudeSessions.home.path] {
            for tool in ["Edit", "Write", "NotebookEdit"] {
                protectionRules += ["\(tool)(/\(path))", "\(tool)(/\(path)/**)"]
            }
            protectionRules += ["Read(/\(path)/**/.credentials.json)", "Read(/\(path)/.credentials.json)", "Read(/\(path)/.claude.json)"]
        }
        // 也禁止工具透過父目錄讀取兄弟帳號的登入檔。
        protectionRules += ["Read(/\(Self.parent)/*/.credentials.json)", "Read(/\(Self.parent)/*/.claude.json)"]
        let protectionOverlay: [String: Any] = [
            "permissions": [
                "disableBypassPermissionsMode": "disable",
                "deny": protectionRules
            ] as [String: Any]
        ]
        json = Self.mergeSettings(json, overlay: protectionOverlay)
        return String(decoding: try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys]), as: UTF8.self)
    }
}

/// 早於 Store、偏好與背景服務執行。測試帳號與預設 Claude 目錄預設放在 state 下。
enum ClaudeTestRoots {
    /// 只看行程本身載入了什麼：App 不連結 XCTest，且 `.app` 一律不算。不看環境變數或行程名稱（外部可以設定）。
    static func isUnitTestHost(hasXCTest: Bool, bundleExtension: String) -> Bool {
        hasXCTest && bundleExtension != "app"
    }

    // swift test 沒有 App 的 --state-dir。每個測試行程共用一個獨立根，建立失敗不可退回正式路徑。
    static let unitRoot: URL? = {
        guard isUnitTestHost(hasXCTest: NSClassFromString("XCTestCase") != nil,
                             bundleExtension: Bundle.main.bundleURL.pathExtension) else { return nil }
        let fm = FileManager.default
        // preflight 比對 realpath（/private/var/…）；Foundation 的 resolvingSymlinksInPath 會拿掉 /private，不能用。
        guard let tmp = ClaudeEnvironment.physical(fm.temporaryDirectory.path) else { fatalError("無法解析系統暫存目錄") }
        let root = URL(fileURLWithPath: tmp, isDirectory: true)
            .appendingPathComponent("workbench-tests-" + UUID().uuidString, isDirectory: true)
        do {
            // 衍生子目錄先以 0700 建好，避免先跑的測試用預設權限建立後，preflight 依執行順序失敗。
            for url in [root, root.appendingPathComponent(".claude"), root.appendingPathComponent("claude-accounts")] {
                try fm.createDirectory(at: url, withIntermediateDirectories: false,
                                       attributes: [.posixPermissions: 0o700])
            }
        } catch { fatalError("無法建立單元測試暫存目錄") }
        return root
    }()

    // 路徑解析器仍可注入測試資料，但不繼承啟動測試的聊天室所指定的正式路徑。
    static var pathEnvironment: [String: String] {
        unitRoot == nil ? ProcessInfo.processInfo.environment : [:]
    }

    static var state: URL? {
        unitRoot ?? ClaudeEnvironment.flag("--state-dir").map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    static var home: String? {
        unitRoot?.appendingPathComponent(".claude").path ?? ClaudeEnvironment.flag("--claude-home") ?? state?.appendingPathComponent(".claude").path
    }

    /// 隔離實例自己行程的環境變數：直接繼承行程環境的子程序（例如看板的背景執行器）靠這些找到測試資料。
    static func isolationVariables(state: String, home: String) -> [String: String] {
        ["CODENV_STATE_DIR": state,
         "CODENV_COLLAB_FILE": state + "/collab.json",
         "CODENV_BROWSER_DIR": state + "/browser",
         "CODENV_COMPACT_DIR": state + "/compact-state",
         "CODENV_CLAUDE_HOME": home]
    }

    static func preflight(readOnly: Bool = false) throws {
        let args = CommandLine.arguments
        guard ClaudeEnvironment.testing || args.contains("--claude-accounts-dir") else { return }
        let invalid = ClaudeBlock("需要獨立的暫存 state、Claude 預設根、帳號父目錄及測試程式")
        let keys = ["--state-dir", "--claude-home", "--claude-accounts-dir", "--agy-bin", "--chat-claude"]
        for key in keys where args.contains(key) {
            guard args.filter({ $0 == key }).count == 1, ClaudeEnvironment.flag(key) != nil else { throw invalid }
        }
        guard let state = state?.path, let home else { throw invalid }
        let accounts = ClaudeEnvironment.parent
        let fm = FileManager.default
        let tmp = ClaudeEnvironment.physical(NSTemporaryDirectory()) ?? "/invalid"
        func inTemp(_ path: String) -> Bool {
            path.hasPrefix("/private/tmp/") || path.hasPrefix(tmp + "/")
        }
        func hasDotDot(_ path: String) -> Bool {
            path.split(separator: "/").contains("..")
        }
        func trimSlash(_ path: String) -> String {
            var p = path
            while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
            return p
        }

        // state 只要求在 /private/tmp 或系統暫存目錄下、屬於本人、非符號連結、不含 '..'（不要求 0700）。
        let rawState = ClaudeEnvironment.flag("--state-dir") ?? ""
        guard inTemp(state), !hasDotDot(state), !hasDotDot(rawState) else { throw invalid }
        var meta = stat()
        let outer = (state as NSString).deletingLastPathComponent
        let missingState = lstat(state, &meta) != 0
        if missingState {
            guard errno == ENOENT,
                  outer == "/private/tmp" || outer == tmp || inTemp(outer),
                  ClaudeEnvironment.physical(outer) == outer,
                  readOnly || mkdir(state, 0o700) == 0 else { throw invalid }
        }
        if !readOnly || !missingState {
            guard lstat(state, &meta) == 0,
                  meta.st_mode & S_IFMT == S_IFDIR,
                  meta.st_uid == getuid(),
                  ClaudeEnvironment.physical(state) == state else { throw invalid }
        }
        let explicitHome = ClaudeEnvironment.flag("--claude-home")
        let explicitAccounts = ClaudeEnvironment.flag("--claude-accounts-dir")
        let explicitRoots = [explicitHome, explicitAccounts].compactMap { $0 }.map(trimSlash)

        // 僅在明確傳入 --claude-accounts-dir 或 --claude-home 時，對其做完整越界與重疊檢查。
        if !explicitRoots.isEmpty {
            let roots = [state, trimSlash(home), trimSlash(accounts)]
            let bins = keys.suffix(2).compactMap(ClaudeEnvironment.flag).map(trimSlash)
            let uniquePaths = roots + bins
            guard Set(uniquePaths.map { $0.lowercased() }).count == uniquePaths.count,
                  !explicitRoots.contains(where: hasDotDot) else { throw invalid }
            let nested = explicitRoots.allSatisfy { $0.hasPrefix(state + "/") }
            let t = nested ? state : outer
            guard inTemp(t), ClaudeEnvironment.physical(t) == t else { throw invalid }
            if t != state {
                guard lstat(t, &meta) == 0,
                      meta.st_mode & S_IFMT == S_IFDIR,
                      meta.st_uid == getuid() else { throw invalid }
            }
            func inside(_ path: String) -> Bool {
                if path == state { return true }
                guard path.hasPrefix(t + "/"), !path.contains("/../"), !path.hasSuffix("/..") else { return false }
                var current = path
                while current != t {
                    if let physical = ClaudeEnvironment.physical(current) { return physical.hasPrefix(t + "/") }
                    guard errno == ENOENT else { return false }
                    let next = (current as NSString).deletingLastPathComponent
                    guard next != current else { return false }
                    current = next
                }
                return true
            }
            for path in explicitRoots {
                let container = (path as NSString).deletingLastPathComponent
                guard (container == t || container == state), inside(path) else { throw invalid }
                if lstat(path, &meta) == 0 {
                    guard meta.st_mode & S_IFMT == S_IFDIR,
                          meta.st_uid == getuid(),
                          ClaudeEnvironment.physical(path) == path else { throw invalid }
                    if readOnly { continue }
                    guard let items = fm.enumerator(atPath: path) else { throw invalid }
                    while let name = items.nextObject() as? String {
                        let item = path + "/" + name
                        guard lstat(item, &meta) == 0 else { throw invalid }
                        if meta.st_mode & S_IFMT == S_IFLNK {
                            let dest = try fm.destinationOfSymbolicLink(atPath: item)
                            guard inside(dest), inside(item) else { throw invalid }
                        } else if meta.st_mode & S_IFMT == S_IFREG && meta.st_nlink != 1 { throw invalid }
                    }
                } else {
                    guard errno == ENOENT else { throw invalid }
                }
            }
            if readOnly { return }
            func check(_ value: Any) throws {
                if let string = value as? String, string.hasPrefix("/") || string.hasPrefix("~/") {
                    guard inside(string) else { throw invalid }
                } else if let children = value as? [Any] {
                    for child in children { try check(child) }
                } else if let dict = value as? [String: Any] {
                    for child in dict.values { try check(child) }
                }
            }
            for name in ["state.json", "state.json.bak"] {
                let file = state + "/" + name
                if fm.fileExists(atPath: file) {
                    let obj = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: file)))
                    if explicitAccounts != nil {
                        try check(obj)
                    } else if let dict = obj as? [String: Any], let acc = dict["claudeAccounts"] {
                        try check(acc)
                    }
                }
            }
        }

        if readOnly { return }
        // 由程式自動衍生在 <state> 底下的子資料夾一律以 0700 建立並檢查。
        let stateFD = open(state, O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC | O_RDONLY)
        guard stateFD >= 0 else { throw invalid }
        defer { close(stateFD) }
        var stateStat = stat()
        guard lstat(state, &meta) == 0,
              fstat(stateFD, &stateStat) == 0,
              stateStat.st_dev == meta.st_dev,
              stateStat.st_ino == meta.st_ino,
              stateStat.st_uid == getuid() else { throw invalid }
        func ensureDerived(_ name: String) throws {
            if mkdirat(stateFD, name, 0o700) != 0 && errno != EEXIST { throw invalid }
            let fd = openat(stateFD, name, O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC | O_RDONLY)
            guard fd >= 0 else { throw invalid }
            defer { close(fd) }
            var sub = stat()
            guard fstat(fd, &sub) == 0,
                  sub.st_mode & S_IFMT == S_IFDIR,
                  sub.st_uid == getuid(),
                  sub.st_mode & 0o7777 == 0o700 else { throw invalid }
        }
        if explicitAccounts == nil { try ensureDerived("claude-accounts") }
        if explicitHome == nil { try ensureDerived(".claude") }

        // XCTest 共用行程，避免改動其他測試的環境變數。
        if unitRoot != nil { return }
        for key in ProcessInfo.processInfo.environment.keys where ClaudeEnvironment.shouldScrubInheritedEnvironmentKey(key) { unsetenv(key) }
        for (key, value) in Self.isolationVariables(state: state, home: home) { setenv(key, value, 1) }
        if let agy = ClaudeEnvironment.flag("--agy-bin") { setenv("CODENV_TEST_AGY_BIN", agy, 1) }
        if let cli = ClaudeEnvironment.flag("--chat-claude") { setenv("CODENV_CLAUDE_PATH", cli, 1) }
    }
}

extension ClaudeEnvironment {
    /// 隔離實例啟動時清掉繼承來的 `CODENV_*`（避免正式 codenv 的 socket、token、檔案路徑漏進測試）。
    /// 只放行明確列名的「純假資料」測試掛鉤：值是假的額度資料檔位置、旗標或數字，不是正式資料路徑也不含憑證。
    /// 12/16 起全清造成考卷 C499 的假金鑰檔讀不到（DeepSeek 卡不出現），此處補回最小白名單；
    /// 不放行任何前綴，也不放行會指向檔案位置的 `CODENV_POOL_USAGE_FILE`（隔離實例預設就讀 <state-dir>/pool-usage.json）。
    static let preservedTestHookKeys: Set<String> = [
        "CODENV_EXTRA_KEY_FAKE",
        "CODENV_USAGE_FAKE", "CODENV_USAGE_FAKE_DELAY", "CODENV_USAGE_FAKE_SET_RESETS", "CODENV_USAGE_FAKE_READ_FAIL",
        "CODENV_USAGE_FAKE_LOGIN_EXPIRES", "CODENV_USAGE_FAKE_COPILOT_STUDENT", "CODENV_USAGE_FAKE_CODEX_HIGH",
    ]

    static func shouldScrubInheritedEnvironmentKey(_ key: String) -> Bool {
        key.hasPrefix("CODENV_") && !preservedTestHookKeys.contains(key)
    }
}

extension ClaudeEnvironment {
    // 新版用 pending 區分完整備份與寫入中斷，舊版則檢查 JSONL 結尾。
    static func checkTransferTarget(_ url: URL) throws {
        let folder = url.deletingLastPathComponent()
        let name = url.lastPathComponent
        let prefix = name + ".bak"
        let backups: [String]
        do {
            backups = try FileManager.default.contentsOfDirectory(atPath: folder.path)
                .filter { $0 == prefix || $0.hasPrefix(prefix + "-") }
        } catch CocoaError.fileReadNoSuchFile { return }
        guard !backups.isEmpty else { return }
        let interrupted = ClaudeBlock("目標歷史可能複製中斷。請停止兩端 Claude，保留並比對 " + name +
            " 與同名 .bak 備份，將半截檔移出 projects，再把確認完整的備份改回原檔名後重試。")
        guard !backups.contains(where: { $0.hasSuffix(".pending") }) else { throw interrupted }
        let dir = try ClaudeDirectory.openPath(folder.path)
        guard let file = try dir.info(name), file.st_mode & S_IFMT == S_IFREG,
              file.st_size > 0 else { throw interrupted }
        let fd = openat(dir.fd, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw interrupted }
        defer { close(fd) }
        var end: UInt8 = 0
        guard pread(fd, &end, 1, file.st_size - 1) == 1, end == 10 else { throw interrupted }
    }

    /// 保留來源，目的端只允許建立新檔。以目錄描述元避免跟隨替換過的連結。
    static func copyForFallback(from source: URL, to target: URL, backupExisting: Bool = false, prunePrefix: Bool = false,
                                copyBytes: (Int32, Int32) -> Int32 = {
                                    fcopyfile($0, $1, nil, copyfile_flags_t(COPYFILE_DATA))
                                }, commit: () -> Bool) throws {
        let failure = ClaudeBlock("對話無法安全複製或儲存，已暫停")
        let src = try ClaudeDirectory.openPath(source.deletingLastPathComponent().path)
        let input = openat(src.fd, source.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard input >= 0 else { throw failure }
        defer { close(input) }
        var st = stat()
        guard fstat(input, &st) == 0, st.st_uid == getuid(), st.st_nlink == 1,
              st.st_mode & S_IFMT == S_IFREG, st.st_size > 0, st.st_mode & 0o022 == 0 else { throw failure }
        let folder = target.deletingLastPathComponent()
        // 預設根可能從沒開過 Claude，還沒有 projects/。
        let projectsURL = folder.deletingLastPathComponent()
        let home = try ClaudeDirectory.openPath(projectsURL.deletingLastPathComponent().path)
        guard mkdirat(home.fd, projectsURL.lastPathComponent, 0o700) == 0 || errno == EEXIST else { throw failure }
        let projects = try ClaudeDirectory(home.fd, projectsURL.lastPathComponent)
        let slug = folder.lastPathComponent
        let created = mkdirat(projects.fd, slug, 0o700) == 0
        guard created || errno == EEXIST else { throw failure }
        var saved = false
        defer { if created && !saved { _ = unlinkat(projects.fd, slug, AT_REMOVEDIR) } }
        let dst = try ClaudeDirectory(projects.fd, slug)
        let name = target.lastPathComponent
        try checkTransferTarget(target)
        let complete = name + ".bak-" + String(UInt64(Date().timeIntervalSince1970 * 1_000_000))
        var backup = complete + ".pending"
        // 自動切換先完成新檔，再原子交換。舊檔保留到狀態存妥才決定是否清理。
        if prunePrefix, backupExisting, let old = try dst.info(name) {
            guard old.st_mode & S_IFMT == S_IFREG, old.st_nlink == 1, old.st_uid == getuid(),
                  old.st_mode & 0o022 == 0, old.st_dev != st.st_dev || old.st_ino != st.st_ino else { throw failure }
            let prior = openat(dst.fd, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            guard prior >= 0 else { throw failure }
            defer { close(prior) }
            let next = openat(dst.fd, backup, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard next >= 0 else { throw failure }
            var discard = true
            defer {
                close(next)
                if discard { _ = unlinkat(dst.fd, backup, 0) }
            }
            func unchanged(_ fd: Int32, _ before: stat) -> Bool {
                var value = stat()
                return fstat(fd, &value) == 0 && value.st_ino == before.st_ino && value.st_size == before.st_size
                    && value.st_nlink == 1 && value.st_ctimespec.tv_sec == before.st_ctimespec.tv_sec
                    && value.st_ctimespec.tv_nsec == before.st_ctimespec.tv_nsec
            }
            guard unchanged(prior, old), copyBytes(input, next) == 0, fsync(next) == 0,
                  try dst.info(backup)?.st_size == st.st_size, unchanged(input, st),
                  try src.info(source.lastPathComponent)?.st_ino == st.st_ino, unchanged(prior, old),
                  try dst.info(name)?.st_ino == old.st_ino,
                  renameatx_np(dst.fd, backup, dst.fd, name, UInt32(RENAME_SWAP)) == 0 else { throw failure }
            discard = false
            func isPrefix() -> Bool {
                guard old.st_size <= st.st_size else { return false }
                var offset: off_t = 0
                var a = [UInt8](repeating: 0, count: 65536), b = a
                while offset < old.st_size {
                    let count = min(a.count, Int(old.st_size - offset))
                    guard pread(prior, &a, count, offset) == count, pread(next, &b, count, offset) == count,
                          a.prefix(count).elementsEqual(b.prefix(count)) else { return false }
                    offset += off_t(count)
                }
                return true
            }
            // pending 會阻擋 hasHistory；交換完成先升格為完整備份。
            if renameatx_np(dst.fd, backup, dst.fd, complete, UInt32(RENAME_EXCL)) == 0 {
                backup = complete
                if unchanged(input, st), commit() {
                    saved = true
                    if let check = try? dst.info(backup), check.st_ino == old.st_ino, check.st_size == old.st_size,
                       isPrefix(), unchanged(prior, check), (try? dst.info(backup))?.st_ino == old.st_ino {
                        discard = true
                    }
                    return
                }
            }
            guard renameatx_np(dst.fd, backup, dst.fd, name, UInt32(RENAME_SWAP)) == 0 else {
                throw ClaudeBlock("還原失敗，請保留並比對 " + backup)
            }
            discard = true
            throw failure
        }
        var moved = false
        if let old = try dst.info(name) {
            guard backupExisting, old.st_mode & S_IFMT == S_IFREG, old.st_nlink == 1,
                  old.st_uid == getuid(), old.st_mode & 0o022 == 0,
                  old.st_dev != st.st_dev || old.st_ino != st.st_ino,
                  renameatx_np(dst.fd, name, dst.fd, backup, UInt32(RENAME_EXCL)) == 0 else { throw failure }
            moved = true
        }
        func finishBackup() -> Bool {
            guard moved else { return true }
            guard renameatx_np(dst.fd, backup, dst.fd, complete, UInt32(RENAME_EXCL)) == 0 else { return false }
            backup = complete
            return true
        }
        do {
            let output = openat(dst.fd, name, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard output >= 0 else { throw failure }
            defer { close(output) }
            var after = stat(), written = stat()
            guard fstat(output, &written) == 0,
                  copyBytes(input, output) == 0,
                  fsync(output) == 0, fstat(input, &after) == 0, after.st_size == st.st_size,
                  after.st_mtimespec.tv_sec == st.st_mtimespec.tv_sec,
                  after.st_mtimespec.tv_nsec == st.st_mtimespec.tv_nsec,
                  after.st_ctimespec.tv_sec == st.st_ctimespec.tv_sec,
                  after.st_ctimespec.tv_nsec == st.st_ctimespec.tv_nsec,
                  after.st_nlink == 1, (try? dst.info(name))?.st_size == st.st_size,
                  (try? src.info(source.lastPathComponent))?.st_ino == st.st_ino,
                  (try? dst.info(name))?.st_ino == written.st_ino, finishBackup(), commit() else {
                if (try? dst.info(name))?.st_ino == written.st_ino { _ = unlinkat(dst.fd, name, 0) }
                throw failure
            }
            saved = true
        } catch {
            if moved && renameatx_np(dst.fd, backup, dst.fd, name, UInt32(RENAME_EXCL)) != 0 {
                throw ClaudeBlock("還原失敗，請保留備份 " + backup + " 並檢查目標目錄")
            }
            throw error
        }
    }

    /// 逐一檢查登記檔，同一個 UUID 可能同時有多個 PID。
    static func checkSessionOwners(_ session: UUID, roots: [String], excluding own: Int32?) throws {
        struct Registration: Decodable { let sessionId: String?; let pid: Int32? }
        let unknown = ClaudeBlock("無法確認外部 Claude 程序，請先關閉其他視窗並檢查登記檔")
        for root in Set(roots) {
            let base = try ClaudeDirectory.openPath(root)
            guard try base.info("sessions") != nil else { continue }
            let dir = try ClaudeDirectory(base.fd, "sessions")
            let duplicate = dup(dir.fd)
            guard duplicate >= 0 else { throw unknown }
            guard let entries = fdopendir(duplicate) else { close(duplicate); throw unknown }
            defer { closedir(entries) }
            while true {
                errno = 0
                guard let entry = readdir(entries) else {
                    if errno != 0 { throw unknown }
                    break
                }
                let file = withUnsafePointer(to: &entry.pointee.d_name) {
                    String(cString: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self))
                }
                guard file.hasSuffix(".json") else { continue }
                let fd = openat(dir.fd, file, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                guard fd >= 0 else { throw unknown }
                let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                defer { try? handle.close() }
                var info = stat()
                guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
                      info.st_nlink == 1, info.st_size <= 1_048_576,
                      let data = try handle.read(upToCount: 1_048_577),
                      let item = try? JSONDecoder().decode(Registration.self, from: data) else { throw unknown }
                guard item.sessionId.flatMap(UUID.init) == session else { continue }
                guard let pid = item.pid, pid > 0 else { throw unknown }
                if pid != own && (kill(pid, 0) == 0 || errno != ESRCH) {
                    throw ClaudeBlock("其他 Claude 程序仍在使用這段對話（PID \(pid)），請先關閉")
                }
            }
        }
    }
}
