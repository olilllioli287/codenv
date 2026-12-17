import Foundation

let slug = ClaudeEnvironment.projectSlug
let sample = "/private/tmp/codenv-test/長路徑測試-" + String(repeating: "abcdefghij", count: 22)
precondition(slug(sample) == "-private-tmp-codenv-test-------abcdefghijabcdefghijabcdefghijabcdefghijabcdefghijabcdefghijabcdefghijabcdefghijabcdefghijabcdefghijabcdefghijabcdefghijabcdefghijabcdefghijabcdefghijabcdefghijabcdefghij-3iulh9")
precondition(slug("/private/tmp/codenv-test/多帳號測試-e2e") == "-private-tmp-codenv-test-------e2e")
// 12/16 真 CLI 實測：emoji 是兩個 UTF-16 單元，CLI 換成兩個 "-"
precondition(slug("/private/tmp/codenv-test/emoji-🍊-e2e") == "-private-tmp-codenv-test-emoji----e2e")
let boundary = String(repeating: "a", count: 200)
precondition(slug(String(boundary.dropLast())) == String(boundary.dropLast()))
precondition(slug(boundary) == boundary)
precondition(slug(boundary + "a") == boundary + "-rkvsv5")

// 獨立編譯實作檔，避免啟動 App、鑰匙圈、網路與 GUI。
func expectBlock(_ body: () throws -> Void, disable: Bool = false) {
    do { try body(); fatalError("應阻擋") }
    catch let reason as ClaudeBlock { precondition(reason.disable == disable) }
    catch { fatalError("非預期錯誤") }
}
if CommandLine.arguments.contains("--claude-account-dry-run") { exit(ClaudeEnvironment.dryRun()) }
do { try ClaudeTestRoots.preflight() } catch { exit(2) }
if CommandLine.arguments.contains("--reject") { exit(0) }
if CommandLine.arguments.contains("--background") || CommandLine.arguments.contains("--check-parent") {
    let state = ClaudeTestRoots.state!.path
    precondition(ClaudeEnvironment.parent == state + "/claude-accounts")
    if CommandLine.arguments.contains("--background") {
        precondition(ClaudeTestRoots.home == state + "/.claude")
        precondition(String(cString: getenv("CODENV_COMPACT_DIR")) == state + "/compact-state")
    }
    exit(0)
}
let fm = FileManager.default
let t = ClaudeTestRoots.state!.deletingLastPathComponent()
let cwd = t.path + "/project"
let home = ClaudeSessions.home.path
let cli = ClaudeEnvironment.flag("--chat-claude")!
let original = ClaudeEnvironment(root: home, cwd: cwd, fingerprint: Data(), executable: cli)
// 同一個 session 僅能移交一次，失敗時保留來源及原有目的檔。
do {
    let session = UUID()
    let source = original.transcript(session)
    let target = ClaudeEnvironment.transcript(session, root: t.path + "/accounts", cwd: cwd)
    for url in [source, target] {
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    }
    let data = Data("{\"type\":\"user\"}\n".utf8)
    try data.write(to: source)
    expectBlock { try ClaudeEnvironment.copyForFallback(from: source, to: target) { false } }
    precondition(!fm.fileExists(atPath: target.path))
    try ClaudeEnvironment.copyForFallback(from: source, to: target) { true }
    expectBlock { try ClaudeEnvironment.copyForFallback(from: source, to: target) { fatalError() } }
    for url in [source, target] {
        let actual = try Data(contentsOf: url)
        precondition(data == actual)
    }
    let link = t.appendingPathComponent("link")
    try fm.createSymbolicLink(at: link, withDestinationURL: source)
    expectBlock { try ClaudeEnvironment.copyForFallback(from: link, to: t.appendingPathComponent("unexpected")) { true } }
    let old = Data("older snapshot".utf8)
    try old.write(to: target)
    let names = try fm.contentsOfDirectory(atPath: target.deletingLastPathComponent().path).sorted()
    expectBlock {
        try ClaudeEnvironment.copyForFallback(from: source, to: target, backupExisting: true, copyBytes: { _, fd in
            precondition(write(fd, "part", 4) == 4)
            return -1
        }) { fatalError("不得提交不完整的歷史") }
    }
    let restored = try Data(contentsOf: target)
    let unchanged = try Data(contentsOf: source)
    let files = try fm.contentsOfDirectory(atPath: target.deletingLastPathComponent().path).sorted()
    precondition(restored == old && unchanged == data && files == names)
    let backup = target.appendingPathExtension("bak-123")
    try data.write(to: backup)
    for manual in [true, false] {
        do {
            try ClaudeEnvironment.copyForFallback(from: source, to: target, backupExisting: manual) { fatalError() }
            fatalError()
        } catch let block as ClaudeBlock {
            precondition(block.localizedDescription.contains("半截檔"))
        }
        let partial = try Data(contentsOf: target)
        let preserved = try Data(contentsOf: backup)
        precondition(partial == old && preserved == data)
    }
    try data.write(to: target)
    try ClaudeEnvironment.checkTransferTarget(target)
    try fm.moveItem(at: backup, to: backup.appendingPathExtension("pending"))
    expectBlock { try ClaudeEnvironment.checkTransferTarget(target) }
    let registrations = t.appendingPathComponent("registrations/sessions")
    try fm.createDirectory(at: registrations, withIntermediateDirectories: true)
    let roots = [registrations.deletingLastPathComponent().path]
    func register(_ name: String, _ pid: Int32) throws {
        try JSONSerialization.data(withJSONObject: ["sessionId":session.uuidString, "pid":pid])
            .write(to: registrations.appendingPathComponent(name + ".json"))
    }
    try register("own", getpid())
    try ClaudeEnvironment.checkSessionOwners(session, roots: roots, excluding: getpid())
    try register("external", getppid())
    expectBlock { try ClaudeEnvironment.checkSessionOwners(session, roots: roots, excluding: getpid()) }
    try register("external", 0)
    expectBlock { try ClaudeEnvironment.checkSessionOwners(session, roots: roots, excluding: getpid()) }
    print("PASS partial copy rollback, multiple PIDs, unknown PID")
    print("PASS fallback copy, rollback, conflict, symlink")
}
do {
    let name = UUID()
    let source = original.transcript(name)
    let dest = ClaudeEnvironment.transcript(name, root: t.path + "/accounts", cwd: cwd)
    let data = Data((String(repeating: "a", count: 70000) + "\n").utf8)
    let longer = data + Data("tail\n".utf8)
    try data.write(to: dest)
    try longer.write(to: source)
    func backups() throws -> [URL] {
        try fm.contentsOfDirectory(at: dest.deletingLastPathComponent(), includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(dest.lastPathComponent + ".bak-") }
    }
    expectBlock { try ClaudeEnvironment.copyForFallback(from: source, to: dest, backupExisting: true, prunePrefix: true) { false } }
    let rollback = try Data(contentsOf: dest)
    precondition(rollback == data)
    try ClaudeEnvironment.copyForFallback(from: source, to: dest, backupExisting: true, prunePrefix: true) { true }
    let exact = try Data(contentsOf: dest)
    let empty = try backups()
    precondition(exact == longer && empty.isEmpty)
    let divergent = data + Data("different\n".utf8)
    try divergent.write(to: dest)
    try ClaudeEnvironment.copyForFallback(from: source, to: dest, backupExisting: true, prunePrefix: true) { true }
    let files = try backups()
    precondition(files.count == 1)
    let old = try Data(contentsOf: files[0]), new = try Data(contentsOf: dest)
    precondition(old == divergent && new == longer)
    print("PASS atomic prefix replacement, rollback and divergent backup")
}
func assertStatus(_ env: ClaudeEnvironment, _ expected: Bool) throws {
    let ready = try env.status()
    precondition(ready == expected)
}
try assertStatus(original, true)
let userFile = URL(fileURLWithPath: home + "/settings.json")
var fixture = try JSONSerialization.jsonObject(with: Data(contentsOf: userFile)) as! [String: Any]
fixture["env"] = ["CLAUDE_CODE_DISABLE_AGENT_PROGRESS_SUMMARIES": "1", "ANTHROPIC_MODEL": "fixture"]
fixture["extraKnownMarketplaces"] = ["tokeneconomizer": ["source": ["path": "./fixture"]]]
fixture["autoMode"] = ["environment": "fixture"]
fixture["statusLine"] = ["apiKeyHelper": "fixture"]
let external = t.path + "/outside.py"
try Data("#!/usr/bin/env python3\n".utf8).write(to: URL(fileURLWithPath: external))
try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: external)
let commands = ["python3 -I " + external, external, "echo $HOME | cat >/dev/null && true; true"]
fixture["hooks"] = ["PreToolUse": [["hooks": commands.map { ["type": "command", "command": $0] }]]]
try JSONSerialization.data(withJSONObject: fixture).write(to: userFile)
var account = try ClaudeEnvironment.create(name: "B")
let root = account.configDirectory
func check() throws -> ClaudeEnvironment { try ClaudeEnvironment.validate(&account, cwd: cwd) }
let env = try check()
do {
    let pkg = root + "/plugins/marketplaces/sample"
    for dir in ["/skills/demo", "/.agents/skills", "/.qwenpaw-plugin"] {
        try fm.createDirectory(atPath: pkg + dir, withIntermediateDirectories: true)
    }
    let alias = pkg + "/.agents/skills/demo"
    try fm.createSymbolicLink(atPath: pkg + "/.qwenpaw-plugin/skills", withDestinationPath: "../skills")
    try fm.createSymbolicLink(atPath: alias, withDestinationPath: "../../skills/demo")
    _ = try check()
    for target in ["../../../skills/demo", home, "../../skills/other"] {
        try fm.removeItem(atPath: alias)
        try fm.createSymbolicLink(atPath: alias, withDestinationPath: target)
        expectBlock({ _ = try check() }, disable: true)
    }
    try fm.removeItem(atPath: alias)
    try fm.createSymbolicLink(atPath: alias, withDestinationPath: "../../skills/demo")
    try fm.removeItem(atPath: pkg + "/skills/demo")
    expectBlock({ _ = try check() }, disable: true)
    try fm.createSymbolicLink(atPath: pkg + "/skills/demo", withDestinationPath: home)
    expectBlock({ _ = try check() }, disable: true)
    try fm.removeItem(atPath: pkg)
    print("PASS marketplace skill aliases, escape, missing and linked targets")
}
try Data("{}".utf8).write(to: userFile)
var warnings: [String] = []
_ = try ClaudeEnvironment.validate(&account, cwd: cwd, warn: { warnings.append($0) })
precondition(warnings.count == 2)
try JSONSerialization.data(withJSONObject: fixture).write(to: userFile)
print("PASS external hooks and missing protection warnings")
print("PASS account creation: progress summaries, marketplace source.path, autoMode.environment")
for json in [#"{"apiKeyHelper":"fixture"}"#, #"{"forceLoginMethod":"console"}"#,
             #"{"permissions":{"defaultMode":"bypassPermissions"}}"#, #"{"disableAllHooks":true}"#] {
    expectBlock { _ = try env.protectedSettings(json) }
}
for key in ["ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_BASE_URL", "CLAUDE_CODE_USE_BEDROCK",
            "CLAUDE_CODE_USE_VERTEX", "CLAUDE_CODE_USE_FOUNDRY", "AWS_ACCESS_KEY_ID", "https_proxy"] {
    expectBlock { _ = try env.protectedSettings("{\"env\":{\"\(key)\":\"fixture\"}}") }
}
print("PASS blocked apiKeyHelper, forceLoginMethod, bypassPermissions, disableAllHooks, Anthropic credentials/base URL, Bedrock/Vertex/Foundry, AWS, proxy")
var foreign = stat()
precondition(lstat(home + "/hooks", &foreign) == 0)
foreign.st_uid = getuid() &+ 1
expectBlock({ try ClaudeEnvironment.validateSharedItem(foreign, name: "skills") }, disable: true)
print("PASS foreign owner rejected (synthetic uid)")
try assertStatus(env, false)
try assertStatus(original, true)
func touch(_ path: String) throws { try Data().write(to: URL(fileURLWithPath: path)) }
func move(_ path: String) throws { try fm.moveItem(atPath: path, toPath: path + ".saved") }
try touch(root + "/ready")
try assertStatus(env, true)
for key in ["old", "missing", "wrong", "alternate", "slow"] {
    let marker = root + "/" + key
    try touch(marker)
    expectBlock({ _ = try env.status() }, disable: key == "wrong")
    try move(marker)
}
let file = t.appendingPathComponent("state/state.json")
try JSONEncoder().encode(["claudeAccounts": [account]]).write(to: file)
try ClaudeTestRoots.preflight()
let decoded = try JSONDecoder().decode([String: [ClaudeAccount]].self, from: Data(contentsOf: file))
precondition(decoded["claudeAccounts"] == [account])
for name in ["agents", "commands"] {
    var st = stat()
    precondition(lstat(root + "/" + name, &st) == -1 && errno == ENOENT)
}
try touch(home + "/CLAUDE.md")
_ = try check()
precondition(account.rootIdentity?.links.count == 3)
for name in ["agents", "skills", "commands"] {
    try fm.createDirectory(atPath: home + "/" + name, withIntermediateDirectories: false)
}
_ = try check()
precondition(account.rootIdentity?.links.count == 6)
for name in ClaudeEnvironment.shared {
    let link = try fm.destinationOfSymbolicLink(atPath: root + "/" + name)
    precondition(link == home + "/" + name)
}
var incomplete = account
incomplete.rootIdentity = nil
expectBlock({ _ = try ClaudeEnvironment.validate(&incomplete, cwd: cwd) }, disable: true)
let before = try Data(contentsOf: URL(fileURLWithPath: root + "/calls"))
for path in [root + "/settings.local.json", home + "/settings.local.json", cwd + "/.claude/settings.json", t.path + "/managed-settings.json"] {
    try Data(#"{"env":{"ANTHROPIC_BASE_URL":"invalid"}}"#.utf8).write(to: URL(fileURLWithPath: path))
    expectBlock { _ = try check() }
    try move(path)
}
let after = try Data(contentsOf: URL(fileURLWithPath: root + "/calls"))
precondition(before == after)
let rules = try env.protectedSettings(#"{"permissions":{"ask":["Read"]}}"#)
let rulesObj = try JSONSerialization.jsonObject(with: Data(rules.utf8)) as? [String: Any]
let perms = rulesObj?["permissions"] as? [String: Any]
let deny = perms?["deny"] as? [String] ?? []
precondition((perms?["ask"] as? [String]) == ["Read"]
    && !deny.contains("Bash")
    && deny.contains("Read(/\(root)/.credentials.json)")
    && deny.contains("Read(/\(root)/.claude.json)")
    && deny.contains("Read(/\(ClaudeEnvironment.parent)/*/.credentials.json)")
    && deny.contains("Read(/\(ClaudeEnvironment.parent)/*/.claude.json)")
    && deny.contains("Read(/\(home)/.credentials.json)")
    && deny.contains("Read(/\(home)/.claude.json)"))
let sessions = (0..<4).map { _ in UUID() }
var children: [Process] = []
for (i, session) in sessions.enumerated() {
    let e = i.isMultiple(of: 2) ? original : env
    let p = Process()
    p.executableURL = URL(fileURLWithPath: cli)
    p.arguments = ["--session-id", session.uuidString.lowercased(), e.transcript(session).deletingLastPathComponent().lastPathComponent]
    p.currentDirectoryURL = URL(fileURLWithPath: cwd)
    p.environment = e.variables
    try p.run()
    children.append(p)
}
precondition(children.allSatisfy(\.isRunning) && Set(children.map(\.processIdentifier)).count == 4)
for p in children { p.waitUntilExit(); precondition(p.terminationStatus == 0) }
for (i, session) in sessions.enumerated() {
    let a = try original.hasHistory(session), b = try env.hasHistory(session)
    precondition(a == i.isMultiple(of: 2) && a != b)
}
let shell = ClaudeEnvironment(root: root, cwd: cwd, fingerprint: Data(), executable: "/bin/sh")
let start = ProcessInfo.processInfo.systemUptime
let grouped = try Handoff.runGrouped(script: "", directory: cwd, timeout: 0.3, grace: 0.25, account: shell,
                                     arguments: ["-c", "trap '' TERM; /bin/sleep 5 & wait"])
precondition(grouped.timedOut && ProcessInfo.processInfo.systemUptime - start < 2)
try move(root + "/hooks")
try fm.createSymbolicLink(atPath: root + "/hooks", withDestinationPath: home + "/hooks")
expectBlock({ _ = try check() }, disable: true)
var other = try ClaudeEnvironment.create(name: "C")
try move(other.configDirectory + "/projects")
try fm.createSymbolicLink(atPath: other.configDirectory + "/projects", withDestinationPath: root + "/projects")
expectBlock({ _ = try ClaudeEnvironment.validate(&other, cwd: cwd) }, disable: true)

let store = Store(), workspace = Workspace()
let manager = store.claudeAccountManager
manager.workspace = workspace
let cid = store.conversations[0].id
let sid = store.conversations[0].claudeSession
let defaultURL = try store.accountTranscript(store.conversations[0])
precondition(defaultURL == Store.claudeTranscript(sid, path: cwd))
func waitFor(_ status: String) {
    let limit = Date().addingTimeInterval(4)
    while manager.rows.first?.status != status && Date() < limit {
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
    }
    precondition(manager.rows.first?.status == status)
}
let roots = try fm.contentsOfDirectory(atPath: ClaudeEnvironment.parent).sorted()
store.writable = false
precondition(manager.add(name: "D") != nil && store.claudeAccounts.isEmpty)
let rolledBack = try fm.contentsOfDirectory(atPath: ClaudeEnvironment.parent).sorted()
precondition(roots == rolledBack)
store.writable = true
try move(home + "/skills")
try fm.createSymbolicLink(atPath: home + "/skills", withDestinationPath: home + "/skills.saved")
precondition(manager.add(name: "D") != nil && store.claudeAccounts.isEmpty)
try fm.moveItem(atPath: home + "/skills", toPath: t.path + "/rejected-link")
precondition(manager.add(name: "D") == nil)
waitFor("未登入")
let id = manager.rows[0].id
let folder = store.claudeAccounts[0].configDirectory
try fm.createDirectory(atPath: folder + "/skills/synced", withIntermediateDirectories: true)
store.claudeAccounts[0].disabled = true
store.writable = false
precondition(manager.recheck(id: id) != nil && store.claudeAccounts[0].disabled)
store.writable = true
precondition(manager.recheck(id: id) == nil)
waitFor("未登入")
precondition(!store.claudeAccounts[0].disabled && manager.rows[0].warning?.contains("skills") == true)
precondition(fm.fileExists(atPath: folder + "/skills/synced") && store.claudeAccounts[0].rootIdentity?.links["skills"] == nil)
try fm.moveItem(atPath: folder + "/skills", toPath: t.path + "/local-skills")
print("PASS skills/synced preserved, recheck recovers disabled account, save failure rolls back")
precondition(manager.rename(id: id, name: "E") == nil && manager.rows.first?.name == "E")
precondition(manager.select(conversationID: cid, accountID: id) != nil)
precondition(manager.login(id: id) == nil && manager.loginAccountID == id)
manager.loginPane?.onExit?(0)
waitFor("未登入")
precondition(manager.loginPane == nil && manager.rows.first?.status == "未登入")
try touch(folder + "/ready")
try fm.moveItem(atPath: home + "/skills.saved", toPath: home + "/skills")
let badProject = cwd + "/.claude/settings.local.json"
try Data("invalid".utf8).write(to: URL(fileURLWithPath: badProject))
expectBlock { _ = try manager.checked(id, cwd: cwd, probe: false) }
precondition(!store.claudeAccounts[0].disabled && !fm.fileExists(atPath: folder + "/skills"))
try move(badProject)
try touch(badProject)
let projectSettings = cwd + "/.claude"
try fm.setAttributes([.posixPermissions: 0o770], ofItemAtPath: projectSettings)
expectBlock { _ = try manager.checked(id, cwd: cwd, probe: false) }
precondition(!store.claudeAccounts[0].disabled && !fm.fileExists(atPath: folder + "/skills"))
try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: projectSettings)
try fm.moveItem(atPath: badProject, toPath: badProject + ".permissions")
store.writable = false
expectBlock { _ = try manager.checked(id, cwd: cwd, probe: false) }
precondition(!store.claudeAccounts[0].disabled && !fm.fileExists(atPath: folder + "/skills"))
store.writable = true
let checked = try manager.checked(id, cwd: cwd, probe: false)
precondition(store.claudeAccounts[0].rootIdentity?.links["skills"] != nil)
try move(home + "/skills")
_ = try manager.checked(id, cwd: cwd, probe: false)
precondition(!store.claudeAccounts[0].disabled)
try fm.moveItem(atPath: t.path + "/rejected-link", toPath: home + "/skills")
expectBlock({ _ = try manager.checked(id, cwd: cwd, probe: false) }, disable: true)
precondition(store.claudeAccounts[0].disabled)
try fm.moveItem(atPath: home + "/skills", toPath: t.path + "/rejected-link")
try fm.moveItem(atPath: home + "/skills.saved", toPath: home + "/skills")
precondition(manager.recheck(id: id) == nil)
waitFor("已登入")
_ = try manager.checked(id, cwd: cwd, probe: false)
precondition(store.claudeAccounts[0].rootIdentity?.links["skills"] != nil)
let badKeys = ["ANTHROPIC_API_KEY", "ANTHROPIC_BASE_URL", "CLAUDE_CODE_OAUTH_TOKEN", "CLAUDE_CODE_USE_VERTEX",
               "GOOGLE_APPLICATION_CREDENTIALS", "AWS_PROFILE", "AZURE_CLIENT_SECRET", "HTTPS_PROXY", "http_proxy"]
let filtered = checked.variables(adding: Dictionary(uniqueKeysWithValues: (badKeys + ["CODENV_CONVERSATION"]).map { ($0, "fixture") }))
precondition(badKeys.allSatisfy { filtered[$0] == nil } && filtered["CODENV_CONVERSATION"] == "fixture")
let calls = URL(fileURLWithPath: folder + "/calls")
let startCount = try String(contentsOf: calls, encoding: .utf8).split(separator: "\n").count
precondition(manager.recheck(id: id) == nil && manager.rows.first?.status == "待確認")
precondition(manager.recheck(id: id) == nil)
waitFor("已登入")
// 第二次 recheck 作廢第一次的探測並重跑；被作廢的那次仍會呼叫完 CLI，等它寫完再數。
func callCount() throws -> Int { try String(contentsOf: calls, encoding: .utf8).split(separator: "\n").count }
let callLimit = Date().addingTimeInterval(4)
while try callCount() < startCount + 4 && Date() < callLimit { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
// 專案指紋和帳號根不同時會再探測一次；驗過之後的 checked 不得再呼叫 CLI。
while (try? manager.checked(id, cwd: cwd, probe: true, requireLogin: true)) == nil && Date() < callLimit {
    RunLoop.main.run(until: Date().addingTimeInterval(0.02))
}
let endCount = try callCount()
for _ in 0..<3 { _ = try manager.checked(id, cwd: cwd, probe: true, requireLogin: true) }
let cachedCount = try callCount()
precondition(cachedCount == endCount && endCount >= startCount + 4)
store.conversations[0].sandbox = true
let countBefore = try Data(contentsOf: URL(fileURLWithPath: folder + "/calls"))
precondition(manager.select(conversationID: cid, accountID: id) != nil)
let countAfter = try Data(contentsOf: URL(fileURLWithPath: folder + "/calls"))
precondition(countBefore == countAfter && store.conversations[0].sandbox == true)
store.conversations[0].sandbox = nil
manager.scheduled = { _ in true }
precondition(manager.select(conversationID: cid, accountID: id) != nil)
manager.scheduled = { _ in false }
store.writable = false
precondition(manager.select(conversationID: cid, accountID: id) != nil && store.conversations[0].claudeAccountID == nil)
store.writable = true
precondition(manager.select(conversationID: cid, accountID: id) == nil)
precondition(store.conversations[0].claudeAccountID == id && store.conversations[0].claudeSession == sid)
precondition(manager.remove(id: id) != nil)
precondition(!store.markClaudeHistory(cid, account: id, session: sid))
precondition(store.conversations[0].claudeHistoryExpected == nil && manager.selectionBlockReason(conversationID: cid) == nil)
try Data("invalid".utf8).write(to: URL(fileURLWithPath: badProject))
let history = try store.accountTranscript(store.conversations[0])
precondition(!store.claudeAccounts[0].disabled && manager.rows.first?.status == "已登入")
try fm.moveItem(atPath: badProject, toPath: badProject + ".second")
try fm.createDirectory(at: history.deletingLastPathComponent(), withIntermediateDirectories: true)
try Data("{}\n".utf8).write(to: history)
precondition(store.markClaudeHistory(cid, account: id, session: sid))
try move(history.path)
precondition(manager.select(conversationID: cid, accountID: nil) != nil)
store.conversations[0].claudeHistoryExpected = nil
precondition(manager.select(conversationID: cid, accountID: nil) == nil)
precondition(manager.select(conversationID: cid, accountID: UUID()) != nil)
for name in ["skills", "CLAUDE.md", "agents", "commands"] {
    let path = folder + "/" + name
    let original = store.claudeAccounts[0].rootIdentity?.links[name]
    let saved = t.path + "/original-" + name
    try fm.moveItem(atPath: path, toPath: saved)
    try fm.createSymbolicLink(atPath: path, withDestinationPath: home + "/" + name)
    expectBlock({ _ = try manager.checked(id, cwd: cwd, probe: true, requireLogin: true) }, disable: true)
    precondition(store.claudeAccounts[0].disabled && manager.recheck(id: id) != nil)
    precondition(original != nil && store.claudeAccounts[0].rootIdentity?.links[name] == original)
    try fm.moveItem(atPath: path, toPath: t.path + "/replacement-" + name)
    try fm.moveItem(atPath: saved, toPath: path)
    precondition(manager.recheck(id: id) == nil)
    waitFor("已登入")
    let source = home + "/" + name
    let mode = name == "CLAUDE.md" ? 0o600 : 0o700
    for bit in [0o020, 0o002] {
        try fm.setAttributes([.posixPermissions: mode | bit], ofItemAtPath: source)
        expectBlock({ _ = try manager.checked(id, cwd: cwd, probe: false) }, disable: true)
        precondition(store.claudeAccounts[0].disabled)
        try fm.setAttributes([.posixPermissions: mode], ofItemAtPath: source)
        precondition(manager.recheck(id: id) == nil)
        waitFor("已登入")
    }
}
_ = try manager.checked(id, cwd: cwd, probe: true, requireLogin: true)
precondition(manager.rows[0].warning == nil)
print("PASS skills CLAUDE.md agents commands disable on same-target link replacement or group/other write, recover after repair")
for name in ["settings.json", "hooks"] {
    let path = folder + "/" + name
    let saved = t.path + "/original-" + name
    try fm.moveItem(atPath: path, toPath: saved)
    expectBlock({ _ = try manager.checked(id, cwd: cwd, probe: true) }, disable: true)
    precondition(manager.recheck(id: id) != nil && store.claudeAccounts[0].disabled)
    try fm.moveItem(atPath: saved, toPath: path)
    precondition(manager.recheck(id: id) == nil)
    waitFor("已登入")

    // 缺少連結的案例已恢復，從正常帳號單獨驗證同目標替換。
    _ = try manager.checked(id, cwd: cwd, probe: true, requireLogin: true)
    precondition(!store.claudeAccounts[0].disabled)
    let target = try fm.destinationOfSymbolicLink(atPath: path)
    var before = stat(), after = stat()
    precondition(lstat(path, &before) == 0)
    try fm.moveItem(atPath: path, toPath: saved)
    try fm.createSymbolicLink(atPath: path, withDestinationPath: target)
    let replacementTarget = try fm.destinationOfSymbolicLink(atPath: path)
    precondition(replacementTarget.utf8.elementsEqual(target.utf8))
    precondition(lstat(path, &after) == 0 && before.st_dev == after.st_dev && before.st_ino != after.st_ino)
    do {
        _ = try manager.checked(id, cwd: cwd, probe: false)
        fatalError("\(name) 同目標連結替換未被阻擋")
    } catch let reason as ClaudeBlock {
        precondition(reason.disable && reason.errorDescription == "連結 \(name) 已替換")
    }
    precondition(store.claudeAccounts[0].disabled)
    precondition(manager.recheck(id: id) != nil && store.claudeAccounts[0].disabled)
    try fm.moveItem(atPath: path, toPath: t.path + "/replacement-" + name)
    try fm.moveItem(atPath: saved, toPath: path)
    precondition(manager.recheck(id: id) == nil)
    waitFor("已登入")
    precondition(!store.claudeAccounts[0].disabled)
    _ = try manager.checked(id, cwd: cwd, probe: true, requireLogin: true)
}
print("PASS settings.json hooks block missing and same-target replacement, recover after repair")
try touch(folder + "/wrong")
precondition(manager.recheck(id: id) == nil)
waitFor("已停用")
precondition(store.claudeAccounts[0].disabled)
let persisted = try JSONDecoder().decode([String: [ClaudeAccount]].self, from: Data(contentsOf: file))
precondition(persisted["claudeAccounts"]?.first?.disabled == true)
precondition(manager.remove(id: id) == nil && fm.fileExists(atPath: folder))
