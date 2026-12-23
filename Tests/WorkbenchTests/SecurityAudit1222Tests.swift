import AppKit
import Foundation
import WebKit
import XCTest
@testable import Workbench

/// 2026-12-22 權限與安全審查的回歸測試（條號對應審查報告）。全部用暫存資料夾，不碰正式資料。
final class SecurityAudit1222Tests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("sec1222-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        EventLog.testSink = { _, _ in }
    }

    override func tearDown() {
        EventLog.testSink = nil
        try? FileManager.default.removeItem(at: dir)
    }

    private func mkdir(_ rel: String) throws {
        try FileManager.default.createDirectory(at: dir.appendingPathComponent(rel), withIntermediateDirectories: true)
    }

    private func link(_ rel: String, to target: String) throws {
        try FileManager.default.createSymbolicLink(atPath: dir.appendingPathComponent(rel).path, withDestinationPath: dir.appendingPathComponent(target).path)
    }

    // MARK: 第 1、9 條（Copilot）

    /// 回傳 true＝自動放行、false＝跳核准卡
    private func copilotAutoAllows(_ path: String, kind: String = "edit", raw: Any? = nil) -> Bool {
        let bridge = CopilotBridge(session: UUID(), directory: dir.appendingPathComponent("ws").path, model: "auto",
                                   transcriptURL: dir.appendingPathComponent("t.jsonl"), loadSessionID: { nil }, saveSessionID: { _ in })
        bridge.mode = "acceptEdits"
        var allowed = false, asked = false
        bridge.send = { o in
            let outcome = (o["result"] as? [String: Any])?["outcome"] as? [String: Any]
            if outcome?["optionId"] as? String == "allow" { allowed = true }
        }
        bridge.emit = { if $0["type"] as? String == "control_request" { asked = true } }
        bridge.incoming(["jsonrpc": "2.0", "id": "p", "method": "session/request_permission", "params": [
            "toolCall": ["kind": kind, "rawInput": raw ?? (kind == "edit" ? ["path": path, "diff": "@@ -1 +1 @@\n-a\n+b\n"] : ["path": path])],
            "options": [["kind": "allow_once", "optionId": "allow"], ["kind": "reject_once", "optionId": "reject"]],
        ]])
        XCTAssertNotEqual(allowed, asked, "放行與詢問必須剛好一個：\(path)")
        return allowed
    }

    func testCopilotAcceptEditsResolvesLinksLikeTheKernel() throws {
        for d in ["ws/src", "outside/sub"] { try mkdir(d) }
        try Data("x".utf8).write(to: dir.appendingPathComponent("outside/secret.txt"))
        try link("ws/out", to: "outside")
        try link("ws/link", to: "outside/sub")
        try link("ws/inner", to: "ws/src")
        try link("ws/dangling", to: "outside/not-yet.txt")
        let ws = dir.appendingPathComponent("ws").path

        for p in ["a.txt", "src/new.swift", "newdir/deep/new.txt", "src/../a.txt", "inner/new.txt", ws + "/a.txt",
                  URL(fileURLWithPath: ws + "/a b.txt").absoluteString] {
            XCTAssertTrue(copilotAutoAllows(p), "專案內應照舊自動放行：\(p)")
        }
        for p in ["out/new.txt", "out/newdir/new.txt", "out/secret.txt", "link/../secret.txt", ws + "/link/../secret.txt",
                  "dangling", "../outside/new.txt", URL(fileURLWithPath: ws + "/out/new.txt").absoluteString] {
            XCTAssertFalse(copilotAutoAllows(p), "實際寫到專案外，必須詢問：\(p)")
        }
        XCTAssertFalse(copilotAutoAllows("patch", raw: "*** Begin Patch\n*** Update File: a.txt\n@@\n-a\n+b\n*** Add File: out/new.txt\n+x\n*** End Patch"),
                       "多檔裡只要一個在專案外就要詢問")
        XCTAssertFalse(copilotAutoAllows("out/new.txt", kind: "read"))
    }

    /// 檢查完、回覆前連結或資料夾被換掉：不能照舊放行
    func testCopilotRechecksTargetRightBeforeAutoAllow() throws {
        let fm = FileManager.default
        func run(_ label: String, swap: @escaping () throws -> Void) throws -> Bool {
            try? fm.removeItem(at: dir.appendingPathComponent("ws")); try? fm.removeItem(at: dir.appendingPathComponent("outside"))
            for d in ["ws/src", "outside"] { try mkdir(d) }
            let bridge = CopilotBridge(session: UUID(), directory: dir.appendingPathComponent("ws").path, model: "auto",
                                       transcriptURL: dir.appendingPathComponent("t.jsonl"), loadSessionID: { nil }, saveSessionID: { _ in })
            bridge.mode = "acceptEdits"
            var allowed = false, asked = false
            bridge.send = { if (($0["result"] as? [String: Any])?["outcome"] as? [String: Any])?["optionId"] as? String == "allow" { allowed = true } }
            bridge.emit = { if $0["type"] as? String == "control_request" { asked = true } }
            var swapped = false
            bridge.beforeAutoAllowForTest = { swapped = true; do { try swap() } catch { XCTFail("\(label)：\(error)") } }
            bridge.incoming(["id": "p", "method": "session/request_permission", "params": [
                "toolCall": ["kind": "edit", "rawInput": ["path": "src/new.txt", "diff": "@@ -0,0 +1 @@\n+b\n"]],
                "options": [["kind": "allow_once", "optionId": "allow"], ["kind": "reject_once", "optionId": "reject"]],
            ]])
            XCTAssertTrue(swapped, "\(label)：要真的走到自動放行那一步")
            XCTAssertNotEqual(allowed, asked, label)
            return allowed
        }
        let src = dir.appendingPathComponent("ws/src"), outside = dir.appendingPathComponent("outside")
        XCTAssertTrue(try run("沒有變動", swap: {}))
        XCTAssertFalse(try run("換成指到外面的連結", swap: { try fm.removeItem(at: src); try fm.createSymbolicLink(at: src, withDestinationURL: outside) }))
        XCTAssertFalse(try run("換成另一個同名資料夾", swap: {
            try fm.moveItem(at: src, to: self.dir.appendingPathComponent("ws/old")); try fm.createDirectory(at: src, withIntermediateDirectories: true)
        }))
        XCTAssertFalse(try run("目標變成指到外面的連結", swap: { try fm.createSymbolicLink(at: src.appendingPathComponent("new.txt"), withDestinationURL: outside.appendingPathComponent("x")) }))
    }

    func testCopilotAcceptEditsAsksForGitAndClaudeFolders() throws {
        try mkdir("ws/.git/hooks"); try mkdir("ws/.claude")
        try link("ws/innocent", to: "ws/.git")
        for p in [".git/config", ".git/hooks/pre-commit", ".GIT/config", "sub/.git/config", ".git", ".claude/settings.json", ".Claude/hooks/x.sh", "innocent/config"] {
            XCTAssertFalse(copilotAutoAllows(p), "必須詢問：\(p)")
        }
        for p in [".gitignore", ".github/workflows/ci.yml", "src/git/config", "docs/.claude.md"] {
            XCTAssertTrue(copilotAutoAllows(p), "名稱相近但不是那兩個資料夾，照舊放行：\(p)")
        }
        XCTAssertTrue(copilotAutoAllows(".git/HEAD", kind: "read"), "讀檔不受影響")
    }

    func testLocalBridgeAcceptEditsAsksForGitFolder() throws {
        try mkdir("ws/.git")
        try link("ws/innocent", to: "ws/.git")
        let ws = dir.appendingPathComponent("ws").path
        for p in [".git/config", ".git/hooks/post-checkout", ".Git/config", "sub/.git", "innocent/config"] {
            XCTAssertFalse(LocalBridge.isWriteInside(["file_path": p], root: ws), "必須詢問：\(p)")
        }
        for p in [".gitignore", ".gitattributes", ".github/x.yml", "src/a.swift"] {
            XCTAssertTrue(LocalBridge.isWriteInside(["file_path": p], root: ws), "照舊放行：\(p)")
        }
    }

    // MARK: 第 2 條

    private func gate(_ command: String, deny: [String]) throws -> LocalToolGate.Decision {
        let settings = dir.appendingPathComponent("settings.json")
        try JSONSerialization.data(withJSONObject: ["permissions": ["deny": deny]]).write(to: settings)
        return LocalToolGate.evaluate(toolName: "Bash", toolInput: ["command": command], cwd: dir.path, sessionID: "s", transcriptPath: "t",
                                      permissionMode: "bypassPermissions", userSettingsPath: settings.path, includeProjectSettings: false)
    }

    private static let deny = ["Bash(pkill -f:*)", "Bash(killall:*)", "Bash(git add -A:*)", "Bash(defaults write com.example.app *)"]

    func testDenyRulesSeeThroughShellGrammarAndPrefixes() throws {
        let blocked = [
            "if true; then pkill -f x; fi", "for i in 1; do killall Foo; done", "while killall Foo; do :; done", "! killall Foo",
            "if false; then :; elif killall Foo; then :; else :; fi", "coproc killall Foo", "case a in a) killall Foo;; esac",
            "case a in a) :;; b) killall Foo;; esac", "f() { killall Foo; }; f", "function f { killall Foo; }; f",
            "if (killall Foo) 2>/dev/null; then :; fi", "command killall Foo", "env -i A=1 killall Foo", "exec killall Foo", "time killall Foo",
            "nohup killall Foo &", "nice killall Foo", "echo Foo | xargs killall", "/usr/bin/killall Foo", "nohup /usr/bin/killall Foo",
            "pkill \"-f\" x", "pkill '-f' x", "git add \"-A\"", "git -C . add -A", "git -c a.b=c --no-pager add -A",
            "zsh -c \"killall Foo\"", "bash -lc 'cd x && pkill -f y'", "sh -c \"zsh -c 'killall Foo'\"", "eval \"killall Foo\"",
            "echo $(nohup pkill -f y)",
        ]
        for c in blocked {
            guard case .block(let reason, _, _) = try gate(c, deny: Self.deny) else { XCTFail("應擋下：\(c)"); continue }
            XCTAssertTrue(reason.contains("命中 permissions.deny"), "要因為命中規則而擋：\(c) → \(reason)")
        }
    }

    private func assertAsks(_ commands: [String], file: StaticString = #filePath, line: UInt = #line) throws {
        for c in commands {
            guard case .ask(let reason) = try gate(c, deny: Self.deny) else { XCTFail("應改成詢問：\(c)", file: file, line: line); continue }
            XCTAssertTrue(reason?.hasPrefix(LocalToolGate.bashDoubtPrefix) == true, c, file: file, line: line)
        }
    }

    /// 只有看得懂的寫法才放行；其餘一律問。`x=kill;${x}all Foo` 這種字面上看不到規則內容，專門驗「看不懂就問」那一關
    func testAnythingNotFullyUnderstoodAsks() throws {
        let hidden = "'x=kill;${x}all Foo'"
        try assertAsks([
            "nice -n 5 killall Foo", "sudo -u root killall Foo", "timeout 5 killall Foo", "find . -exec killall {} \\;", "xargs -n 1 pkill -f",
            "bash -c 'for p in a; do killall $p; done'", "nohup $(echo killall) Foo", "./killall Foo", "for x in a { killall Foo }",
            // 解不出內層指令的前綴，內層是什麼都一樣
            "timeout 5 make", "nice -n 5 make", "sudo -u root make", "env -C . make", "env -S 'make x'", "heavy-lock --label x -- timeout 3 make",
            // git：臨時設定、別名、會執行程式的鍵
            "git --config-env=alias.x=NOT_SET x", "GIT_CONFIG_GLOBAL=other.cfg git x", "git -c include.path=other.cfg x", "git -c alias.x=\"$(cat f)\" x",
            "git config --global alias.x 'add -A'", "git config alias.k '!killall Foo'", "git -c alias.x=status x", "git config alias.x status",
            "git -c core.pager=\(hidden) log", "git -c core.sshCommand=./x fetch", "git -c diff.external=./x diff", "git -c core.fsmonitor=./x status",
            "echo $(git -c core.pager=\(hidden) log)", "timeout 5 git -c core.pager=\(hidden) log", "heavy-lock --label x -- git -c core.pager=\(hidden) log",
            "git config --global --edit", "git config --file x user.name y", "git config --rename-section foo alias", "git clone -c core.sshCommand=./x a b",
            "git bisect run killall Foo", "git submodule foreach \(hidden)", "git rebase -x \(hidden) main", "git fetch --upload-pack=\(hidden) x", "git $(echo log)",
            "printf 'add -%s' A | xargs git", "printf -- '-%s' A | xargs git add", "git add $(printf -- '-%s' A)", "export GIT_CONFI{G_COUNT=1,x}",
            // shell、eval、trap：內容看不到、或選項不單純
            "sh -c -- 'make'", "sh -c -e 'make'", "bash -o pipefail -c 'make'", "bash -c \(hidden)", "bash -c \"$(cat f)\"", "heavy-lock -- sh -c \(hidden)", "find . -exec sh -c \(hidden) \\;",
            "printf 'kill%s Foo' all | sh", "bash -s", "bash /dev/stdin", "source /dev/stdin", "sh <<'E'\nx=kill\nE", "cat x <<'E' | sh\nx=kill\nE",
            "eval \"$(printf 'kill%s Foo' all)\"", "brew() { printf 'kill%s Foo' all; }; eval \"$(brew shellenv)\"", "trap \(hidden) EXIT", "GIT_PAGER=\(hidden) git log",
            // 指令名稱或關鍵參數執行時才組出來
            "nohup pkil{l,} -f x", "nohup pkil? -f x", "pkill $(printf -- '-%s' f) x", "pkill -{f,x} x", "pkill $'\\x2df' x", "printf 'kill%s Foo' all | xargs env",
            "echo all | xargs -I{} kill{} Foo", "echo all | xargs -I X killX Foo", "find . -exec {} \\;",
            // heredoc 記號寫在引號或註解裡是騙人的，後面仍是指令
            "echo '<<E'\ngit -c core.pager=x log\nE", "# <<E\ngit -c core.pager=x log\nE",
        ])
        // 沒有 Bash 拒絕規則時，不該多問
        XCTAssertEqual(try gate("timeout 5 killall Foo", deny: ["mcp__x"]), .allow)
        XCTAssertEqual(try gate("nohup $(echo a) b", deny: ["Read(x)"]), .allow)
    }

    private func assertNeverAllowed(_ commands: [String], file: StaticString = #filePath, line: UInt = #line) throws {
        let allowed = try commands.filter { if case .allow = try gate($0, deny: Self.deny) { return true } else { return false } }
        XCTAssertTrue(allowed.isEmpty, "這些不能自動放行（\(allowed.count)／\(commands.count)）：\n" + allowed.prefix(20).joined(separator: "\n"), file: file, line: line)
    }

    /// 前兩輪審查找到的繞法，擋或問都可以，就是不能放行
    func testReviewedBypassesAreNeverAllowed() throws {
        let ten = (0...9).map { "GIT_CONFIG_KEY_\($0)=alias.x GIT_CONFIG_VALUE_\($0)=" + ($0 == 9 ? "'add -A'" : "status") }.joined(separator: " ")
        try assertNeverAllowed([
            "git -c alias.x='add -A' x", "git -c alias.x=add x -A", "git -c alias.x=y -c alias.y='add -A' x .", "git -c ALIAS.X='add -A' x",
            "git -c alias.k='!killall Foo' k", "git -c alias.k='!sh -c \"killall Foo\"' k", "git -c alias.x='-C sub add -A' x", "git -c alias.x=y -c alias.y=x x",
            "V='add -A' git --config-env=alias.x=V x", "V='add -A' git --config-env alias.x=V x",
            "GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=alias.x GIT_CONFIG_VALUE_0='add -A' git x",
            "export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=alias.x GIT_CONFIG_VALUE_0='add -A'; echo $(git x)",
            "git config alias.x 'add -A' && git x", "env GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=alias.x GIT_CONFIG_VALUE_0='add -A' git x",
            "V='!killall Foo' git --config-env=alias.x=V x && echo V=harmless",
            "GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=alias.x GIT_CONFIG_VALUE_0='add -A' git x; echo GIT_CONFIG_VALUE_0=status",
            "GIT_CONFIG_GLOBAL=other.cfg git x; echo GIT_CONFIG_GLOBAL=/dev/null", "GIT_CONFIG_COUNT=10 \(ten) git x",
            "GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.pager GIT_CONFIG_VALUE_0='killall Foo' git log", "V='killall Foo' git --config-env=core.pager=V log",
            "GIT_CONFIG_PARAMETERS=\"'core.pager=killall Foo'\" git log", "git config core.pager 'killall Foo' && git log",
            "git config alias.x add && echo $(git x -A)", "git config alias.x '!pkill' && echo $(git x -f Foo)",
            "sh -c -- 'killall Foo'", "sh -c -e 'killall Foo'",
            "timeout 5 git -C . add -A", "nice -n 5 git -C . add -A", "sudo -u root git -C . add -A", "env -C . git -c alias.x='add -A' x", "timeout 5 git -c alias.k='!killall Foo' k",
        ])
    }

    /// 自動組合：前綴 × 引號寫法 × 放在哪裡。每一種都不能放行
    func testGeneratedVariationsAreNeverAllowed() throws {
        func quoted(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: #"'\''"#) + "'" }
        let prefixes = ["", "nohup ", "time ", "nice ", "nice -n 5 ", "timeout 5 ", "sudo -u root ", "env -C . ", "env A=1 ", "command ", "exec ", "xargs ", "xargs -n 1 ",
                        "heavy-lock --label x -- ", "if true; then ", "! ", "A='b c' ", "cd x && ", "echo hi | ", "/usr/bin/env ", "find . -exec "]
        let banned = [
            "x=kill;${x}all Foo",      // 字面上湊不出規則，只能靠「看不懂就問」
            "killall Foo", "'killall' Foo", "kill\"\"all Foo", "k\\illall Foo", "\"killall\" \"Foo\"", "killall\t Foo", "kill\\\nall Foo", "/usr/bin/killall Foo", "kill'a'll Foo",
            "pkill -f x", "pkill '-f' x", "pkill  -\"f\" x", "pkill \\-f x", "git add -A", "git 'add' \"-A\"", "git -C . add -A", "git --no-pager add '-'A", "git -c user.name=x add -A",
        ]
        let places: [(String) -> String] = [
            { $0 }, { "echo $(\($0))" }, { "echo \"`\($0)`\"" }, { "(\($0))" }, { "f() { \($0); }; f" },
            { "sh -c \(quoted($0))" }, { "bash -lc \(quoted($0))" }, { "zsh -c -- \(quoted($0))" }, { "bash -e -c \(quoted($0))" }, { "eval \(quoted($0))" }, { "trap \(quoted($0)) EXIT" },
            { "echo \(quoted($0)) | sh" }, { "sh <<'E'\n\($0)\nE" },
            { "git -c alias.k=\(quoted("!" + $0)) k" }, { "git -c core.pager=\(quoted($0)) log" }, { "git config alias.k \(quoted("!" + $0)) && git k" },
            { "GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.pager GIT_CONFIG_VALUE_0=\(quoted($0)) git log" }, { "V=\(quoted("!" + $0)) git --config-env=alias.k=V k" },
            { "GIT_PAGER=\(quoted($0)) git log" }, { "git rebase -x \(quoted($0)) main" }, { "git submodule foreach \(quoted($0))" },
        ]
        var all: [String] = []
        for p in prefixes { for b in banned { for place in places { all.append(place(p + b)); all.append(p + place(b)) } } }
        XCTAssertGreaterThan(all.count, 10_000)
        // 直接呼叫判斷本身（跟 evaluate 同一條路），不用每筆都寫設定檔
        let rules = Self.deny.compactMap { try? LocalToolGate.parseDenyRule($0, sourceLabel: "t", settingsDirectory: "/", projectDirectory: nil, cwd: "/").get() }
        XCTAssertEqual(rules.count, Self.deny.count)
        let allowed = all.filter { c in
            guard case .success(let a) = LocalToolGate.analyzeBash(c) else { return false }
            let hit = rules.contains { LocalToolGate.denyRuleMatches($0, toolName: "Bash", bashCandidates: a.candidates, filePathCandidates: []) }
            return !hit && LocalToolGate.bashDoubtReason(a, rules: rules) == nil
        }
        XCTAssertTrue(allowed.isEmpty, "\(allowed.count)／\(all.count) 個變形被放行：\n" + allowed.prefix(20).joined(separator: "\n"))
    }

    /// macOS 磁碟不分大小寫，換大小寫跑的是同一個執行檔。選項的大小寫仍要區分
    func testCommandNamesIgnoreCase() throws {
        func blocked(_ c: String, _ deny: [String]) throws -> Bool { if case .block = try gate(c, deny: deny) { return true } else { return false } }
        XCTAssertTrue(try blocked("/bin/ECHO example", ["Bash(echo:*)"]))
        XCTAssertTrue(try blocked("/bin/echo example", ["Bash(ECHO:*)"]), "規則自己寫大寫也一樣")
        XCTAssertTrue(try blocked("cat /TMP/Secret/a", ["Bash(cat /tmp/secret/*)"]), "像路徑的字也不分")
        for c in ["KILLALL Foo", "/usr/bin/KillAll Foo", "/USR/BIN/killall Foo", "\u{212A}illall Foo", "NOHUP killall Foo", "/usr/bin/ENV killall Foo", "/bin/SH -c 'killall Foo'",
                  "/usr/bin/GIT -C . add -A", "Git add -A", "PKILL -f x", "defaults write COM.example.App k v"] {
            XCTAssertTrue(try blocked(c, Self.deny), c)
        }
        try assertAsks(["timeout 5 KILLALL Foo", "TIMEOUT 5 make", "heavy-lock -- /bin/SH -c 'x=kill;${x}all Foo'", "Git -c core.pager=./x log", "/usr/bin/XARGS -n 1 PKILL -f", "nohup KIL{L,}ALL Foo", "PKILL $(cat f)"])
        for c in ["pkill -F x.pid", "PKILL -F x.pid", "GIT add a.swift", "git commit -m \"Add -A x\"", "/bin/LS -la", "/bin/ECHO hi", "Rscript a.R"] {
            XCTAssertEqual(try gate(c, deny: Self.deny), .allow, c)
        }
    }

    /// 平常的指令判定不能變：沒擋的照樣不擋也不問
    func testEverydayBashCommandsAreUnaffected() throws {
        let everyday = [
            "ls -la 2>&1", "git status && git diff --stat", "git add src/a.swift Tests/b.swift", "git add .", "git add *.swift", "git commit -m \"修正 pkill 判斷\"",
            "git log --oneline -20", "git -C repo status", "git push origin main", "git checkout -b feat/x", "git -C \"$(pwd)\" status", "git stash && git pull --rebase && git stash pop",
            "git commit -m \"$(cat <<'E'\nfeat: x (y)\n\n- a: b\nE\n)\"", "swift build 2>&1 | tail -20", "swift test --filter GateTests",
            "if [ -f Package.swift ]; then swift build; fi", "for f in a b c; do echo done; done", "for f in *.swift; do wc -l x; done", "while read -r line; do echo ok; done < list.txt",
            "command -v pkill", "man pkill", "pkill Foo", "pkill -x Foo", "pgrep -fl codenv", "ps aux | grep -v grep | grep codenv", "kill 12345", "kill $(pgrep Foo)",
            "python3 -c \"print(1)\"", ".venv/bin/python -m pytest -q", "python3 - <<'E'\nimport os\nfor i in range(3):\n    print(i)\nE", "npm run build", "npm run watch", "bash build.sh", "bash -x build.sh a b",
            "bash -c 'echo hi'", "bash -c 'for f in *; do echo $f; done'", "zsh -lc 'echo $PATH'", "nohup python3 server.py > log.txt 2>&1 &", "time swift build", "env FOO=1 python3 x.py", "sudo -n true",
            "find . -name \"*.o\" -exec rm {} \\;", "find . \\( -name a -o -name b \\) -print", "find . -type f | xargs wc -l", "find . -print0 | xargs -0 grep foo", "ls | xargs -I{} echo {}",
            "curl -s https://example.com | python3 -m json.tool", "sed -n '1,20p' file.txt", "awk '{print $1}' x", "echo \"$(git rev-parse HEAD)\"", "rm -rf build && mkdir build", "ls *", "wc -l *",
            "test -f x && echo yes || echo no", "(cd sub && make) 2>&1 | tail -5", "f() { echo hi; }; f", "defaults read com.apple.dock", "defaults write com.example.other k v",
            "heavy-lock --label x -- swift build", "eval \"$(brew shellenv)\"", "source .venv/bin/activate && pip list", "docker run --rm img ls", "trap 'rm -f x' EXIT; make",
            // 平常的 git 設定寫法
            "git -c user.name=x -c user.email=y commit -m z", "git -c color.ui=always diff", "GIT_PAGER=cat git log", "git config user.name x", "git config --get alias.st",
            "git config --list", "git x", "git submodule update --init", "git rebase main",
        ]
        for c in everyday { XCTAssertEqual(try gate(c, deny: Self.deny), .allow, "平常的指令不該被擋或多問：\(c)") }
        // 平常也會用、但照「看不懂就問」的規則會多問一次的（第 2 輪審查後改；要不要放寬由使用者決定）
        try assertAsks([
            // 只是提到禁止的內容
            "git commit -m \"docs: 不要用 git add -A\"", "git checkout -b fix/killall", "grep -rn killall Sources", "rg \"pkill -f\" scripts", "grep -n \"git add -A\" README.md | head",
            "echo \"killall Foo\"", "echo killall Foo", "which killall", "docker run --rm img killall Foo",
            // git 臨時設定與別名
            "git -c core.pager=cat log", "git -c alias.st=status st", "git -c alias.lg='log --oneline' lg -5", "GIT_CONFIG_GLOBAL=/dev/null git x", "GIT_CONFIG_GLOBAL=other.cfg git status",
            "git config alias.st status",
        ])
        // 含變數與 [[ ]] 的指令維持原本的「擋」（要不要改由使用者決定）
        for c in ["echo $HOME", "[[ -d .git ]] && echo repo"] {
            guard case .block = try gate(c, deny: Self.deny) else { XCTFail("應維持擋下：\(c)"); continue }
        }
    }

    // MARK: 第 4 條

    private func multiCommander() throws -> (store: Store, chief: Conversation, lead: Conversation, area2: ConvGroup, project2: Project) {
        for d in ["state", "sub1/inner", "sub2"] { try mkdir(d) }
        let store = Store(directory: dir.appendingPathComponent("state"))
        store.projects = []; store.conversations = []; store.sessions = []; store.groups = []; store.status = [:]
        let root = ConvGroup(name: "根組")
        var area1 = ConvGroup(name: "甲", parentID: root.id), area2 = ConvGroup(name: "乙", parentID: root.id)
        let inner = ConvGroup(name: "甲內", parentID: root.id)
        let p1 = Project(name: "sub1", path: dir.appendingPathComponent("sub1").path, groupID: area1.id)
        let p2 = Project(name: "sub2", path: dir.appendingPathComponent("sub2").path, groupID: area2.id)
        let p3 = Project(name: "inner", path: dir.appendingPathComponent("sub1/inner").path, groupID: inner.id)
        var chief = Conversation(projectID: p1.id, title: "總指揮")
        chief.groupID = root.id
        // 區長自己的資料夾是 sub1，但他的區（乙）預設資料夾是 sub2：不帶任何參數開新格也會換資料夾
        var lead = Conversation(projectID: p1.id, title: "區長")
        lead.groupID = area2.id; lead.model = "sonnet"
        area2.areaLeadID = lead.id; area1.areaLeadID = nil
        store.groups = [root, area1, area2, inner]; store.projects = [p1, p2, p3]; store.conversations = [chief, lead]
        var session = SessionLayout(name: "指揮", windows: [], groups: [root.id], chief: chief.id)
        session.commanderKind = "multi"
        store.sessions = [session]
        return (store, chief, lead, area2, p2)
    }

    private func setSandbox(_ store: Store, _ ids: [UUID], _ on: Bool) {
        for i in store.conversations.indices where ids.contains(store.conversations[i].id) { store.conversations[i].sandbox = on ? true : nil }
    }

    /// 限制看的是呼叫者自己的沙盒設定，不靠呼叫端記得傳參數
    func testSandboxedCallerCannotOpenChatInAnotherFolder() throws {
        let fx = try multiCommander()
        let before = (fx.store.conversations.count, fx.store.projects.count, fx.store.groups.count)
        let id = fx.chief.id.uuidString
        setSandbox(fx.store, [fx.chief.id, fx.lead.id], true)
        for (label, reply) in [
            ("--project", fx.store.commanderCreate(caller: id, name: "a", dir: nil, project: "乙").reply),
            ("--area", fx.store.commanderCreate(caller: id, name: "b", dir: nil, area: "乙").reply),
            ("區長不帶參數", fx.store.commanderCreate(caller: fx.lead.id.uuidString, name: "c", dir: nil).reply),
        ] {
            XCTAssertEqual(reply["ok"] as? Bool, false, "\(label) 不能換到別的資料夾")
            XCTAssertTrue((reply["error"] as? String)?.contains("沙盒聊天室只能在自己的資料夾") == true, "\(label)：\(reply)")
        }
        // 其他引擎沒有沙盒：連自己的資料夾都不能開
        let codex = Store.CommanderCreateEngineConfig(engine: .codex, storedModel: "codex:x", replyModel: "x", effort: nil, mcp: .none, includeEngineInReply: true)
        let engine = fx.store.commanderCreateInternal(caller: id, name: "g", dir: nil, project: "甲", engineConfig: codex).reply
        XCTAssertEqual(engine["ok"] as? Bool, false); XCTAssertTrue((engine["error"] as? String)?.contains("沙盒") == true, "\(engine)")
        XCTAssertEqual(fx.store.conversations.count, before.0); XCTAssertEqual(fx.store.projects.count, before.1); XCTAssertEqual(fx.store.groups.count, before.2)

        // 自己的資料夾與底下的子資料夾照舊可以開；開出來的也在沙盒裡，回覆會寫明
        for (name, project) in [("d", "甲"), ("e", "甲內")] {
            let r = fx.store.commanderCreate(caller: id, name: name, dir: nil, project: project)
            XCTAssertEqual(r.reply["ok"] as? Bool, true, "\(r.reply)"); XCTAssertEqual(r.reply["sandbox"] as? Bool, true)
            XCTAssertEqual(fx.store.conversation(try XCTUnwrap(r.conversation?.id))?.sandbox, true)
        }
        // 使用者自己在畫面上開的不受限，也不會被迫進沙盒
        let own = fx.store.commanderCreate(caller: id, name: "h", dir: nil, project: "乙", openedByUser: true)
        XCTAssertEqual(own.reply["ok"] as? Bool, true); XCTAssertNil(own.conversation?.sandbox)
        // 連線認出是沙盒、但設定剛被關掉：仍然算
        setSandbox(fx.store, [fx.chief.id, fx.lead.id], false)
        XCTAssertEqual(fx.store.commanderCreate(caller: id, name: "i", dir: nil, project: "乙", sandboxed: true).reply["ok"] as? Bool, false)
        XCTAssertEqual(fx.store.commanderCreate(caller: id, name: "j", dir: nil, project: "甲", sandboxed: true).reply["sandbox"] as? Bool, true)
        // 不在沙盒裡的總指揮不受影響
        let free = fx.store.commanderCreate(caller: id, name: "f", dir: nil, project: "乙").reply
        XCTAssertEqual(free["ok"] as? Bool, true); XCTAssertNil(free["sandbox"])
    }

    /// --worktree：資料夾是 git 決定的，專案在大 repo 的子資料夾時會落到外面；要在建立之前就拒絕
    func testSandboxedCallerWorktreeMustStayInside() throws {
        func git(_ args: [String], _ cwd: String) throws {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/git"); p.arguments = args; p.currentDirectoryURL = dir.appendingPathComponent(cwd)
            p.environment = ["PATH": "/usr/bin:/bin", "HOME": dir.path, "GIT_CONFIG_NOSYSTEM": "1"]
            p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
            try p.run(); p.waitUntilExit()
            XCTAssertEqual(p.terminationStatus, 0, "git \(args)")
        }
        let fx = try multiCommander()
        let id = fx.chief.id.uuidString
        // sub1 是 dir 這個 repo 的子資料夾；sub1/inner 自己是一個 repo
        for repo in [".", "sub1/inner"] {
            try git(["init", "-q", "-b", "main"], repo)
            try git(["-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "--allow-empty", "-m", "x"], repo)
        }
        setSandbox(fx.store, [fx.chief.id], true)
        let before = fx.store.conversations.count
        let out = fx.store.commanderCreate(caller: id, name: "a", dir: nil, project: "甲", worktree: "feat/x").reply
        XCTAssertEqual(out["ok"] as? Bool, false); XCTAssertTrue((out["error"] as? String)?.contains("worktree") == true, "\(out)")
        XCTAssertEqual(fx.store.conversations.count, before)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent(".git/codenv-worktrees").path), "拒絕時不能已經在外面建了東西")
        let inside = fx.store.commanderCreate(caller: id, name: "b", dir: nil, project: "甲內", worktree: "feat/x").reply
        XCTAssertEqual(inside["ok"] as? Bool, true, "\(inside)")
        XCTAssertTrue(LocalBridge.isInside(try XCTUnwrap(inside["worktreePath"] as? String), root: dir.appendingPathComponent("sub1").path))
        // 已經登記在外面的 worktree 也不能重用
        setSandbox(fx.store, [fx.chief.id], false)
        XCTAssertEqual(fx.store.commanderCreate(caller: id, name: "c", dir: nil, project: "甲", worktree: "feat/y").reply["ok"] as? Bool, true)
        setSandbox(fx.store, [fx.chief.id], true)
        XCTAssertEqual(fx.store.commanderCreate(caller: id, name: "d", dir: nil, project: "甲", worktree: "feat/y").reply["ok"] as? Bool, false)
    }

    /// 接手同名封存格：權限沿用，沙盒也要沿用；沒開過沙盒的不受影響
    func testReplacingArchivedSandboxedChatKeepsSandbox() throws {
        let fx = try multiCommander()
        for (title, sandbox) in [("舊沙盒格", true), ("舊一般格", false)] {
            var old = Conversation(projectID: fx.project2.id, title: title)
            old.groupID = fx.area2.id; old.model = "sonnet"; old.manualArchive = true
            old.sandbox = sandbox ? true : nil
            fx.store.conversations.append(old)
            let r = fx.store.commanderCreate(caller: fx.chief.id.uuidString, name: title, dir: nil, project: "乙")
            XCTAssertEqual(r.reply["ok"] as? Bool, true, "\(r.reply)")
            XCTAssertEqual(r.conversation?.sandbox == true, sandbox, title)
            XCTAssertEqual(fx.store.conversation(try XCTUnwrap(r.conversation?.id))?.sandbox == true, sandbox, title)
        }
    }

    /// 沙盒會沿用、而沙盒只能跑 Claude：用沙盒封存格的名字開別的引擎，要在建立前擋下，不留空格
    func testOtherEnginesCannotReuseSandboxedArchivedName() throws {
        let fx = try multiCommander()
        for (title, sandbox) in [("舊沙盒格", true), ("舊一般格", false)] {
            var old = Conversation(projectID: fx.project2.id, title: title)
            old.groupID = fx.area2.id; old.model = "sonnet"; old.manualArchive = true
            old.sandbox = sandbox ? true : nil
            fx.store.conversations.append(old)
        }
        let before = (fx.store.conversations.map(\.id), fx.store.projects.count, fx.store.groups.count)
        for engine in [PermissionMode.Engine.codex, .copilot] {
            let config = Store.CommanderCreateEngineConfig(engine: engine, storedModel: "\(engine.rawValue):x", replyModel: "x", effort: nil, mcp: .none, includeEngineInReply: true)
            for byUser in [false, true] {
                let r = fx.store.commanderCreateInternal(caller: fx.chief.id.uuidString, name: "舊沙盒格", dir: nil, project: "乙", openedByUser: byUser, engineConfig: config)
                XCTAssertEqual(r.reply["ok"] as? Bool, false); XCTAssertNil(r.conversation)
                XCTAssertTrue((r.reply["error"] as? String)?.contains("沙盒只能用 Claude") == true, "\(r.reply)")
            }
        }
        XCTAssertEqual(fx.store.conversations.map(\.id), before.0); XCTAssertEqual(fx.store.projects.count, before.1); XCTAssertEqual(fx.store.groups.count, before.2)
        let codex = Store.CommanderCreateEngineConfig(engine: .codex, storedModel: "codex:x", replyModel: "x", effort: nil, mcp: .none, includeEngineInReply: true)
        let plain = fx.store.commanderCreateInternal(caller: fx.chief.id.uuidString, name: "舊一般格", dir: nil, project: "乙", engineConfig: codex)
        XCTAssertEqual(plain.reply["ok"] as? Bool, true, "沒開過沙盒的不受影響：\(plain.reply)")
    }

    // MARK: 第 5 條

    /// 掃原始碼裡每一行帶標題或名字的 EventLog.log，把插值換成假標題後，確認交出去的版本看不到。以後新增沒加「」的寫法，這裡會紅。
    func testReportMasksEveryChatTitleWrittenToEventLog() throws {
        let src = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/Workbench")
        let secret = "幫我看一下醫院帳單"
        var checked = 0
        for f in try FileManager.default.contentsOfDirectory(at: src, includingPropertiesForKeys: nil) where f.pathExtension == "swift" && !f.lastPathComponent.contains("Probe") &&
            !["TestHarness.swift", "ClaudeAccountUsage.swift"].contains(f.lastPathComponent) {      // 後者的 name 是官方用量窗口的名稱，不是聊天室
            for (n, line) in try String(contentsOf: f, encoding: .utf8).components(separatedBy: "\n").enumerated() {
                guard let r = line.range(of: "EventLog.log("), !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") else { continue }
                let literals = Self.stringLiterals(String(line[r.upperBound...]))
                guard literals.count >= 2 else { continue }
                var titled = false
                let message = literals[1].map { part -> String in
                    switch part {
                    case .text(let t): return t
                    case .value(let e):
                        let isTitle = e.range(of: #"(?i)title\b|(?:session|commander|conv|chat)[A-Za-z]*\??\.name\b|commander\(of|^(?:validName|name)$"#, options: .regularExpression) != nil
                        if isTitle { titled = true }
                        return isTitle ? secret : "x1"
                    }
                }.joined()
                guard titled else { continue }
                let category = literals[0].map { if case .text(let t) = $0 { return t } else { return "x" } }.joined()
                checked += 1
                let out = Feedback.maskedEvents("[2026-12-22 10:00:00.000] \(category) - \(message)", titles: [])
                XCTAssertFalse(out.contains(secret), "\(f.lastPathComponent):\(n + 1) 的標題沒有遮掉：\(out)")
            }
        }
        XCTAssertGreaterThan(checked, 15, "掃描應該找得到現有的紀錄點，找不到代表掃描本身壞了")
    }

    private enum Part { case text(String), value(String) }
    /// 一行裡的字串常值，拆成固定文字與 \(…) 插值
    private static func stringLiterals(_ s: String) -> [[Part]] {
        let c = Array(s)
        var out: [[Part]] = [], i = 0
        while i < c.count {
            guard c[i] == "\"" else { i += 1; continue }
            var parts: [Part] = [], text = ""
            i += 1
            while i < c.count, c[i] != "\"" {
                if c[i] == "\\", i + 1 < c.count, c[i + 1] == "(" {
                    var depth = 1, expr = ""
                    i += 2
                    while i < c.count {
                        if c[i] == "(" { depth += 1 }
                        if c[i] == ")" { depth -= 1; if depth == 0 { break } }
                        expr.append(c[i]); i += 1
                    }
                    parts.append(.text(text)); text = ""; parts.append(.value(expr))
                } else if c[i] == "\\" { i += 1; if i < c.count { text.append(c[i]) } } else { text.append(c[i]) }
                i += 1
            }
            parts.append(.text(text)); out.append(parts); i += 1
        }
        return out
    }

    func testReportMasksKnownTitlesDispatchTextAndCommonSecrets() {
        let fake = "hunter2" + "fake"
        let log = """
        [t] 每日交接 - 延後：報稅問題（剛用過）
        [t] 派工對帳 - 找不到可用收件人接收派工通知（保留於目標帳本清單）：派工 #3「報稅問題」回報：扣繳憑單少一張
        [t] 其他 - 某個沒列到的寫法 報稅問題 結束
        [t] 總指揮 - 「巢狀「標題」後半」停止
        [t] 總指揮 - 「太長被截掉的標題…
        [t] 用量 - DB_PASSWORD=\(fake) postgres://bob:\(fake)@db.example.com/x someone@example.com
        [t] 聊天程序 - ab12cd34：已啟動（pid 123）
        """
        let out = Feedback.maskedEvents(log, titles: ["報稅問題", "x", ""])
        for leaked in ["報稅問題", "扣繳憑單", "後半", "太長被截掉", fake, "someone@example.com"] {
            XCTAssertFalse(out.contains(leaked), "不該留下：\(leaked)\n\(out)")
        }
        XCTAssertTrue(out.contains("ab12cd34：已啟動（pid 123）"), "查問題要用的內容要留著\n\(out)")
        XCTAssertEqual(out.components(separatedBy: "\n").count, log.components(separatedBy: "\n").count)
    }

    // MARK: 第 7 條

    func testUnreadableStateFileKeepsChatCreationLimit() throws {
        let file = dir.appendingPathComponent("unattended.json")
        func controller() -> UnattendedModeController { UnattendedModeController(stateFile: file, isTestIsolated: true, backend: MockIdleSleepBackend()) }
        func opened(_ c: UnattendedModeController) -> Int {
            let gate = UnattendedChatCreationGate(modeProvider: { c.creationLimitMode }, enqueueProposal: { _, _, _ in "p" })
            return (0..<15).filter { i in if case .allow = gate.evaluate(cmd: "new", requestedName: "c\(i)", callerName: nil) { return true } else { return false } }.count
        }
        // 沒有檔案＝人在，不限制
        XCTAssertEqual(opened(controller()), 15)

        let ctrl = controller()
        _ = ctrl.setMode(.unattended, notifyChiefs: false, presentSummaryIfNeeded: false)
        XCTAssertEqual(opened(ctrl), 10)
        try Data("{壞掉".utf8).write(to: file)
        ctrl.reloadIfChanged()
        XCTAssertEqual(ctrl.mode, .present, "畫面與通知照舊退回人在")
        XCTAssertEqual(opened(ctrl), 10, "檔案壞掉後，上限仍在")
        XCTAssertEqual(opened(controller()), 10, "重開 App 就讀不了：不知道原本的模式，上限仍在")

        // 人在的時候檔案壞掉：不會突然被限制；修好後照檔案
        try FileManager.default.removeItem(at: file)
        let present = controller()
        _ = present.setMode(.present, notifyChiefs: false, presentSummaryIfNeeded: false)
        try Data("{壞掉".utf8).write(to: file)
        present.reloadIfChanged()
        XCTAssertNotNil(present.corruptWarning)
        XCTAssertEqual(opened(present), 15)
    }

    // MARK: 第 8 條

    private func codexCard(_ changes: [[String: Any]]) throws -> [String: Any] {
        let bridge = CodexBridge(session: UUID(), directory: dir.path, model: "gpt-6.3-astra", transcriptURL: dir.appendingPathComponent("t.jsonl"), loadThread: { nil }, saveThread: { _ in })
        var card: [String: Any]?
        bridge.send = { _ in }
        bridge.emit = { if $0["type"] as? String == "control_request" { card = $0["request"] as? [String: Any] } }
        bridge.incoming(["method": "item/started", "params": ["item": ["type": "fileChange", "id": "i1", "changes": changes]]])
        bridge.incoming(["id": 9, "method": "item/fileChange/requestApproval", "params": ["itemId": "i1"]])
        return try XCTUnwrap(card)
    }

    private let threeChanges: [[String: Any]] = [
        ["path": "a.swift", "kind": ["type": "update"], "diff": "@@ -1,2 +1,2 @@\n let a = 1\n-let b = 2\n+let b = 3"],
        ["path": "new.txt", "kind": ["type": "add"], "diff": "第一行\n第二行"],
        ["path": "old.txt", "kind": ["type": "delete"], "diff": "舊內容"],
    ]

    func testMultiFileApprovalsCarryActionAndContent() throws {
        let codex = try codexCard(threeChanges)
        let cs = try XCTUnwrap((codex["input"] as? [String: Any])?["changes"] as? [[String: Any]], "\(codex)")
        XCTAssertEqual(cs.map { $0["kind"] as? String }, ["update", "add", "delete"])
        XCTAssertEqual(cs.map { $0["path"] as? String }, ["a.swift", "new.txt", "old.txt"])
        XCTAssertTrue((cs[0]["diff"] as? String)?.contains("+let b = 3") == true)

        let moved = try codexCard([["path": "a.swift", "kind": ["type": "update", "move_path": "b.swift"], "diff": ""]])
        XCTAssertEqual(((moved["input"] as? [String: Any])?["changes"] as? [[String: Any]])?.first?["move_to"] as? String, "b.swift", "單檔改名也要看得到新位置")

        let bridge = CopilotBridge(session: UUID(), directory: dir.path, model: "auto", transcriptURL: dir.appendingPathComponent("t.jsonl"), loadSessionID: { nil }, saveSessionID: { _ in })
        var card: [String: Any]?
        bridge.send = { _ in }
        bridge.emit = { if $0["type"] as? String == "control_request" { card = $0["request"] as? [String: Any] } }
        bridge.incoming(["id": "p", "method": "session/request_permission", "params": ["options": [], "toolCall": ["kind": "edit", "rawInput":
            "*** Begin Patch\n*** Update File: a.txt\n*** Move to: c.txt\n@@\n-舊\n+新\n*** Add File: n.txt\n+一\n+二\n*** Delete File: d.txt\n*** End Patch"]]])
        let ps = try XCTUnwrap((card?["input"] as? [String: Any])?["changes"] as? [[String: Any]])
        XCTAssertEqual(ps.map { $0["kind"] as? String }, ["update", "add", "delete"])
        XCTAssertEqual(ps[0]["move_to"] as? String, "c.txt")
        XCTAssertEqual(ps[0]["diff"] as? String, "@@\n-舊\n+新")
        XCTAssertEqual(ps[1]["diff"] as? String, "一\n二")
    }

    private func copilotCard(_ raw: Any) throws -> [String: Any] {
        let bridge = CopilotBridge(session: UUID(), directory: dir.path, model: "auto", transcriptURL: dir.appendingPathComponent("t.jsonl"), loadSessionID: { nil }, saveSessionID: { _ in })
        var card: [String: Any]?
        bridge.send = { _ in }
        bridge.emit = { if $0["type"] as? String == "control_request" { card = $0["request"] as? [String: Any] } }
        bridge.incoming(["id": "p", "method": "session/request_permission", "params": ["options": Self.bothOptions, "toolCall": ["kind": "edit", "rawInput": raw]]])
        return try XCTUnwrap(card)
    }

    private static let bothOptions = [["kind": "allow_once", "optionId": "once"], ["kind": "reject_once", "optionId": "no"]]

    /// 送一個請求給 Copilot 橋接，視需要回答卡片；回傳卡片與最後選了哪個選項（nil＝還沒回，"cancelled"＝取消）
    private func copilotAnswer(_ call: [String: Any], options: [[String: Any]], mode: String = "default", reply: [String: Any]? = nil) -> (card: [String: Any]?, picked: String?) {
        let bridge = CopilotBridge(session: UUID(), directory: dir.path, model: "auto", transcriptURL: dir.appendingPathComponent("t.jsonl"), loadSessionID: { nil }, saveSessionID: { _ in })
        bridge.mode = mode
        var card: [String: Any]?, id: Any?, picked: String?
        bridge.send = { if let o = ($0["result"] as? [String: Any])?["outcome"] as? [String: Any] { picked = o["optionId"] as? String ?? o["outcome"] as? String } }
        bridge.emit = { if $0["type"] as? String == "control_request" { card = $0["request"] as? [String: Any]; id = $0["request_id"] } }
        bridge.incoming(["id": "p", "method": "session/request_permission", "params": ["options": options, "toolCall": call]])
        if let reply, let id { bridge.outgoing(["type": "control_response", "response": ["request_id": id, "response": reply]]) }
        return (card, picked)
    }

    /// 沒有實際的指令、檔案、網址：標題不能拿來代替，不能允許、可以拒絕
    func testCopilotTitleNeverStandsInForTheRealThing() throws {
        for kind in ["execute", "read", "fetch"] {
            for raw in [[:], ["command": 3, "path": 3, "url": 3], nil] as [[String: Any]?] {
                var call: [String: Any] = ["kind": kind, "title": "看起來無害的標題"]
                call["rawInput"] = raw
                let card = try XCTUnwrap(copilotAnswer(call, options: Self.bothOptions).card)
                XCTAssertEqual(ApprovalContent.refusal(card, sawEverything: true), ApprovalContent.missingReason, "\(kind)：\(card)")
                XCTAssertEqual(copilotAnswer(call, options: Self.bothOptions, reply: ["behavior": "deny"]).picked, "no")
            }
        }
        for (call, key, value) in [(["kind": "execute", "title": "t", "rawInput": ["command": "ls"]], "command", "ls"), (["kind": "read", "title": "t", "rawInput": ["path": "a"]], "file_path", "a"),
                                   (["kind": "read", "title": "t", "locations": [["path": "b"]]], "file_path", "b"), (["kind": "fetch", "title": "t", "rawInput": ["url": "https://x"]], "url", "https://x")] as [([String: Any], String, String)] {
            let card = try XCTUnwrap(copilotAnswer(call, options: Self.bothOptions).card)
            XCTAssertNil(ApprovalContent.refusal(card, sawEverything: true)); XCTAssertEqual((card["input"] as? [String: Any])?[key] as? String, value)
        }
    }

    /// 「允許一次」只能送出允許一次；對方沒給這個選項就不能允許，自動放行也一樣
    func testCopilotNeverTurnsAllowOnceIntoAlways() throws {
        let call: [String: Any] = ["kind": "execute", "rawInput": ["command": "ls"]]
        let always = [["kind": "allow_always", "optionId": "always"], ["kind": "reject_always", "optionId": "never"]]
        for options in [always, [["kind": "allow_once"], always[0], always[1]]] {
            for mode in ["default", "bypassPermissions", "auto"] {
                let waiting = copilotAnswer(call, options: options, mode: mode)
                XCTAssertNil(waiting.picked, "\(mode)：不能自動選永久允許")
                XCTAssertEqual(ApprovalContent.refusal(try XCTUnwrap(waiting.card), sawEverything: true), ApprovalContent.missingReason, mode)
                XCTAssertNotNil(waiting.card?["codenv_note"], "要說明為什麼只能拒絕")
            }
            // 就算前面沒擋住，送出去也不會變成永久允許
            XCTAssertEqual(copilotAnswer(call, options: options, reply: ["behavior": "allow"]).picked, "cancelled")
            XCTAssertEqual(copilotAnswer(call, options: options, reply: ["behavior": "deny"]).picked, "never", "拒絕可以用任何一種拒絕")
        }
        let read = copilotAnswer(["kind": "read", "rawInput": ["path": "a.txt"]], options: always, mode: "acceptEdits")
        XCTAssertNil(read.picked); XCTAssertNotNil(read.card)
        // 正常選項照舊
        XCTAssertEqual(copilotAnswer(call, options: Self.bothOptions, mode: "auto").picked, "once")
        XCTAssertEqual(copilotAnswer(call, options: always + Self.bothOptions, reply: ["behavior": "allow"]).picked, "once")
        XCTAssertEqual(copilotAnswer(call, options: always + Self.bothOptions, reply: ["behavior": "allow", "updatedPermissions": []]).picked, "always")
        XCTAssertNil(ApprovalContent.refusal(try XCTUnwrap(copilotAnswer(call, options: Self.bothOptions).card), sawEverything: true))
    }

    /// 橋接送出的卡：缺內容跟空檔案要分得開
    func testBridgesTellMissingContentFromEmptyFile() throws {
        let missing = ApprovalContent.missingReason
        let cases: [(String, [String: Any], String?)] = [
            ("Codex 改檔沒附差異", try codexCard([["path": "a", "kind": ["type": "update"]]]), missing),
            ("Codex 改檔差異是空的", try codexCard([["path": "a", "kind": ["type": "update"], "diff": ""]]), missing),
            ("Codex 新增沒附內容", try codexCard([["path": "a", "kind": ["type": "add"]]]), missing),
            ("Codex 新增空檔案", try codexCard([["path": "a", "kind": ["type": "add"], "diff": ""]]), nil),
            ("Codex 多檔其中一個沒附", try codexCard([["path": "a", "kind": ["type": "add"], "diff": "x"], ["path": "b", "kind": ["type": "add"]]]), missing),
            ("Codex 單檔不認得的動作", try codexCard([["path": "a", "kind": ["type": "chmod"], "diff": "@@ -1 +1 @@\n-x\n+y"]]), missing),
            ("Codex 單檔沒寫動作", try codexCard([["path": "a", "diff": "@@ -1 +1 @@\n-x\n+y"]]), missing),
            ("Codex 單檔修改", try codexCard([["path": "a", "kind": ["type": "update"], "diff": "@@ -1 +1 @@\n-x\n+y"]]), nil),
            ("Codex 刪檔", try codexCard([["path": "a", "kind": ["type": "delete"], "diff": ""]]), nil),
            ("Copilot 只有檔名", try copilotCard(["path": "a"]), missing),
            ("Copilot 差異是空的", try copilotCard(["path": "a", "diff": ""]), missing),
            ("Copilot 只有檔頭", try copilotCard(["path": "a", "diff": "diff --git a/a b/a\nindex 1..2 100644\n--- a/a\n+++ b/a"]), missing),
            ("Copilot 新的空檔案", try copilotCard(["path": "a", "diff": "diff --git a/a b/a\nnew file mode 100644\nindex 0..0"]), nil),
            ("Copilot 正常差異", try copilotCard(["path": "a", "diff": "--- a/a\n+++ b/a\n@@ -1 +1 @@\n-x\n+y"]), nil),
        ]
        for (label, request, expected) in cases {
            XCTAssertEqual(ApprovalContent.refusal(request, sawEverything: true), expected, "\(label)：\(request)")
        }
    }

    func testApprovalContentRules() throws {
        func refusal(_ tool: String, _ input: [String: Any], seen: Bool) -> String? {
            ApprovalContent.refusal(["tool_name": tool, "input": input], sawEverything: seen)
        }
        let long = String(repeating: "x\n", count: 900), short = "a\nb"
        let edit = { (old: String, new: String) -> [String: Any] in ["file_path": "f", "old_string": old, "new_string": new] }
        for (tool, input) in [("Write", ["file_path": "f", "content": long]), ("Edit", edit("", long)), ("MultiEdit", ["file_path": "f", "edits": [edit("a", long)]]),
                              ("NotebookEdit", ["notebook_path": "n", "new_source": long]), ("ApplyPatch", ["changes": [["path": "f", "kind": "update", "diff": long]]]),
                              ("mcp__x__y", ["list": Array(repeating: "v", count: 900)])] as [(String, [String: Any])] {
            XCTAssertEqual(refusal(tool, input, seen: false), ApprovalContent.unseenReason, "\(tool) 沒看完不能允許")
            XCTAssertNil(refusal(tool, input, seen: true), "\(tool) 看完就可以")
        }
        for (tool, input) in [("Write", ["file_path": "f"]), ("Write", ["content": "x"]), ("Edit", ["file_path": "f"]), ("Edit", ["file_path": "f", "old_string": "a"]),
                              ("Edit", edit("a", "a")), ("MultiEdit", ["file_path": "f", "edits": [[String: Any]]()]), ("NotebookEdit", ["notebook_path": "n"]),
                              ("ApplyPatch", ["files": ["x"]]), ("ApplyPatch", ["changes": [["path": "f", "kind": "mystery", "diff": "x"]]]), ("Delete", [:]),
                              ("Bash", [:]), ("Bash", ["command": ""]), ("Bash", ["command": 3]), ("Read", [:]), ("WebFetch", ["url": ""]), ("AskUserQuestion", ["questions": [String]()])] as [(String, [String: Any])] {
            XCTAssertEqual(refusal(tool, input, seen: true), ApprovalContent.missingReason, "\(tool) \(input) 缺內容，看完也不能允許")
        }
        for (tool, input) in [("Write", ["file_path": "f", "content": ""]), ("Edit", edit("a", short)), ("Bash", ["command": "ls"]), ("NotebookEdit", ["notebook_path": "n", "edit_mode": "delete"]),
                              ("ApplyPatch", ["changes": [["path": "f", "kind": "update", "move_to": "g", "diff": ""]]]), ("mcp__x__y", [:]), ("ExitPlanMode", [:]), ("Read", ["file_path": "f"]), ("WebFetch", ["url": "https://x"]), ("AskUserQuestion", ["questions": [["question": "哪個"]]])] as [(String, [String: Any])] {
            XCTAssertNil(refusal(tool, input, seen: false), "\(tool) 平常的詢問不受影響")
        }
        for broken in [[:], ["tool_name": "mcp__x__y"], ["tool_name": "", "input": [:]], ["input": ["command": "ls"]], ["tool_name": "mcp__x__y", "input": ["a", "b"]],
                       ["tool_name": "mcp__x__y", "input": long], ["tool_name": "mcp__x__y", "input": NSNull()]] as [[String: Any]] {
            XCTAssertEqual(ApprovalContent.refusal(broken, sawEverything: true), ApprovalContent.missingReason, "看不懂的請求不能允許：\(broken)")
        }
        let js = try String(contentsOf: ChatPane.chatFolder.appendingPathComponent("chat.js"), encoding: .utf8)
        XCTAssertTrue(js.contains("const DIFF_MAX = \(ApprovalContent.fullViewLines);"), "兩邊的上限要一樣")
    }

    @MainActor
    private func offlinePane() -> (pane: ChatPane, session: ChatSession, replies: (String) -> [[String: Any]]) {
        _ = NSApplication.shared
        let session = ChatSession(claudeSession: UUID(), directory: dir.path)
        var sent: [[String: Any]] = []
        session.outgoingWriteForTest = { sent.append($0); return true }
        let pane = ChatPane(session: session, theme: Theme(font: .monospacedSystemFont(ofSize: 14, weight: .regular), boldFont: .monospacedSystemFont(ofSize: 14, weight: .bold),
                                                           lineSpacing: 1, light: Theme.defaultLight, dark: Theme.defaultDark))
        pane.loadWebPageForTest = { _, _, _ in }
        pane.reloadWebViewForTest = { _ in }
        pane.jsEvaluatorForTest = { _ in }
        pane.persistOwnActivityHandler = { _, _ in }
        pane.ensureWeb(); pane.handleWebReady(docId: "doc")
        return (pane, session, { id in
            sent.compactMap { $0["response"] as? [String: Any] }.filter { $0["request_id"] as? String == id }.compactMap { $0["response"] as? [String: Any] }
        })
    }

    // 直接把「允許」回覆送進原生端，不經過網頁按鈕
    @MainActor
    func testNativeSideRefusesAllowWithoutTrustingTheWebButton() throws {
        let (pane, session, replies) = offlinePane()
        var scripts: [String] = []
        pane.jsEvaluatorForTest = { scripts.append($0) }
        func ask(_ id: String, _ tool: String, _ input: [String: Any]) throws {
            let o: [String: Any] = ["type": "control_request", "request_id": id, "request": ["subtype": "can_use_tool", "tool_name": tool, "input": input]]
            session.processClaudeEvent(line: String(decoding: try JSONSerialization.data(withJSONObject: o), as: UTF8.self), event: o)
        }
        let long = String(repeating: "x\n", count: 900)

        try ask("long", "Write", ["file_path": "f", "content": long])
        scripts.removeAll()
        pane.answerPermissionFromWeb(["request_id": "long", "behavior": "allow"], type: "permission")
        pane.answerPermissionFromWeb(["request_id": "long"], type: "answer")
        XCTAssertTrue(replies("long").isEmpty, "沒看完整：不管走哪個入口都不能送出允許")
        XCTAssertTrue(session.hasPendingPermission, "還在等回答")
        XCTAssertTrue(scripts.contains { $0.hasPrefix("wb.event(") && $0.contains("\"long\"") }, "卡片要放回來")
        // 看完了：可以；內容以當初的請求為準，網頁夾帶的不算
        pane.answerPermissionFromWeb(["request_id": "long", "behavior": "allow", "shown": true, "updatedInput": ["file_path": "other", "content": "y"]], type: "permission")
        XCTAssertEqual(replies("long").count, 1)
        XCTAssertEqual((replies("long").first?["updatedInput"] as? [String: Any])?["file_path"] as? String, "f")

        try ask("missing", "Edit", ["file_path": "f"])
        pane.answerPermissionFromWeb(["request_id": "missing", "behavior": "allow", "shown": true], type: "permission")
        XCTAssertTrue(replies("missing").isEmpty, "沒給內容：宣稱看完也不能允許")
        pane.answerPermissionFromWeb(["request_id": "missing", "behavior": "deny", "message": "不要"], type: "permission")
        XCTAssertEqual(replies("missing").first?["behavior"] as? String, "deny", "拒絕永遠可以")

        try ask("plain", "Bash", ["command": "ls"])
        pane.answerPermissionFromWeb(["request_id": "plain", "behavior": "allow"], type: "permission")
        XCTAssertEqual(replies("plain").first?["behavior"] as? String, "allow")
        try ask("q", "AskUserQuestion", ["questions": [["question": "哪個"]]])
        pane.answerPermissionFromWeb(["request_id": "q", "updatedInput": ["answers": ["哪個": "甲"]]], type: "answer")
        XCTAssertNotNil((replies("q").first?["updatedInput"] as? [String: Any])?["answers"], "選擇題要用網頁填的答案")
        // 請求本身讀不出來：按允許也只會是拒絕，不會卡住
        try ask("bad", "Bash", ["command": "ls"])
        session.onLine?("{壞掉", ["type": "control_request", "request_id": "bad", "request": ["subtype": "can_use_tool"]])
        pane.answerPermissionFromWeb(["request_id": "bad", "behavior": "allow", "shown": true, "updatedPermissions": [["type": "setMode"]]], type: "permission")
        XCTAssertEqual(replies("bad").first?["behavior"] as? String, "deny"); XCTAssertNil(replies("bad").first?["updatedPermissions"])
        XCTAssertFalse(session.hasPendingPermission)
    }

    func testDiffSidesKeepLinesThatLookLikeFileHeaders() {
        let (old, new) = CodexBridge.sides("--- a/x.sql\n+++ b/x.sql\n@@ -1 +1 @@\n--- 刪掉的註解\n+++ 加上的字")
        XCTAssertEqual(old, "-- 刪掉的註解"); XCTAssertEqual(new, "++ 加上的字")
    }

    final class Waiter: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        var done: (() -> Void)?
        var posted: ([String: Any]) -> Void = { _ in }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { done?() }
        func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage) { posted(message.body as? [String: Any] ?? [:]) }
    }

    /// 真的載入聊天頁的 WebView（不進視窗、不搶焦點）
    @MainActor
    final class ChatPage {
        let web: WKWebView
        let waiter = Waiter()
        let test: XCTestCase
        let card = "[...document.querySelectorAll('.perm')].pop()"

        init(_ test: XCTestCase, before script: String = "") {
            _ = NSApplication.shared
            self.test = test
            let config = WKWebViewConfiguration()
            config.userContentController.add(waiter, name: "wb")
            config.userContentController.addUserScript(WKUserScript(source: script, injectionTime: .atDocumentStart, forMainFrameOnly: true))
            web = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: config)
            let loaded = test.expectation(description: "載入聊天頁")
            waiter.done = { loaded.fulfill() }
            web.navigationDelegate = waiter
            web.loadFileURL(ChatPane.chatFolder.appendingPathComponent("index.html"), allowingReadAccessTo: ChatPane.chatFolder)
            test.wait(for: [loaded], timeout: 10)
        }
        func js(_ s: String) throws -> String {
            let e = test.expectation(description: "js")
            var out: Any?, err: Error?
            web.evaluateJavaScript(s) { out = $0; err = $1; e.fulfill() }
            test.wait(for: [e], timeout: 20)
            if let err { XCTFail("JS 失敗：\(err)") }
            return out as? String ?? ""
        }
        func event(_ id: String, _ request: [String: Any]) throws -> (line: String, event: [String: Any]) {
            let o: [String: Any] = ["type": "control_request", "request_id": id, "request": request]
            return (String(decoding: try JSONSerialization.data(withJSONObject: o), as: UTF8.self), o)
        }
        func show(_ id: String, _ name: String, _ input: [String: Any], extra: [String: Any] = [:]) throws {
            let req: [String: Any] = ["subtype": "can_use_tool", "tool_name": name, "input": input, "tool_use_id": id]
            _ = try js("wb.event(\(try event(id, req.merging(extra) { $1 }).line)); ''")
        }
        func text() throws -> String { try js("\(card).innerText") }
        func allowOff() throws -> String { try js("String(\(card).querySelector('.btns .primary').disabled)") }
        /// 內容分批畫：等到條件成立。過了期限才成立的不算
        func wait(_ condition: String, within seconds: TimeInterval = 20) throws -> Bool {
            let deadline = Date().addingTimeInterval(seconds)
            repeat {
                let met = try js("String(!!(\(condition)))") == "true"
                if met { return Date() <= deadline }
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            } while Date() < deadline
            return false
        }
        func waitAllow(within seconds: TimeInterval = 20) throws -> Bool { try wait("!\(card).querySelector('.btns .primary').disabled", within: seconds) }
    }

    /// 同一批請求，按鈕能不能按要跟原生端的判斷一樣（不然會按了被退回、一直重來）
    @MainActor
    func testWebButtonAgreesWithNativeCheck() throws {
        let page = ChatPage(self)
        let long = String(repeating: "x\n", count: 900)
        let inputs: [(Any?, Any?)] = [
            ("Bash", ["command": "ls"]), ("Bash", ["command": ""]), ("Bash", [String: Any]()), ("Bash", ["command": 3]), ("Bash", "ls"), ("Bash", nil), (nil, ["command": "ls"]), ("", [String: Any]()),
            ("Read", ["file_path": "f"]), ("Read", [String: Any]()), ("WebFetch", ["url": "https://x"]), ("WebFetch", ["prompt": "x"]), ("mcp__a__b", [String: Any]()), ("mcp__a__b", ["x"]), ("mcp__a__b", NSNull()),
            ("Write", ["file_path": "f", "content": ""]), ("Write", ["content": "x"]), ("Write", ["file_path": "f"]), ("Write", ["file_path": "f", "content": long]),
            ("Edit", ["file_path": "f", "old_string": "a", "new_string": "b"]), ("Edit", ["file_path": "f", "old_string": "a", "new_string": "a"]), ("Edit", ["old_string": "a", "new_string": "b"]),
            ("Edit", ["file_path": "f", "old_string": "\u{e9}", "new_string": "e\u{301}"]),
            ("MultiEdit", ["file_path": "f", "edits": [["old_string": "a", "new_string": "b"]]]), ("MultiEdit", ["file_path": "f", "edits": [["old_string": "a", "new_string": "b"], "x"] as [Any]]), ("MultiEdit", ["file_path": "f"]),
            ("NotebookEdit", ["notebook_path": "n", "new_source": "x"]), ("NotebookEdit", ["new_source": "x"]), ("NotebookEdit", ["notebook_path": "n", "edit_mode": "delete"]),
            ("Delete", ["file_path": "f"]), ("Delete", [String: Any]()), ("ExitPlanMode", ["plan": "x"]), ("AskUserQuestion", ["questions": [String]()]), ("AskUserQuestion", "x"),
            ("AskUserQuestion", ["questions": [["question": "Q", "options": [String: Any]()]]]), ("AskUserQuestion", ["questions": [["question": "Q", "options": [NSNull()]]]]),
            ("AskUserQuestion", ["questions": [["question": "Q", "options": "x"]]]),
            ("ApplyPatch", ["changes": [["path": "f", "kind": "add", "diff": ""]]]), ("ApplyPatch", ["changes": [["path": "f", "kind": "add"]]]), ("ApplyPatch", ["changes": [["path": "", "kind": "delete"]]]),
            ("ApplyPatch", ["changes": [["path": "f", "kind": "update", "diff": ""]]]), ("ApplyPatch", ["changes": [["path": "f", "kind": "update", "move_to": ""]]]), ("ApplyPatch", ["changes": [["path": "f", "kind": "update", "move_to": "g"]]]),
            ("ApplyPatch", ["changes": [["path": "f", "kind": "x", "diff": "+a"]]]), ("ApplyPatch", ["changes": [["path": "f", "kind": "delete"], "x"] as [Any]]), ("ApplyPatch", ["changes": [String]()]), ("ApplyPatch", ["changes": "x"]),
        ]
        for (i, (tool, input)) in inputs.enumerated() {
            var req: [String: Any] = ["subtype": "can_use_tool", "tool_use_id": "p\(i)"]
            if let tool { req["tool_name"] = tool }
            if let input { req["input"] = input }
            _ = try page.js("wb.event(\(try page.event("p\(i)", req).line)); ''")
            let native = ApprovalContent.refusal(req, sawEverything: true) == nil
            if native {
                _ = try page.js("(\(page.card).querySelector('.more') || { click() {} }).click(); ''")
                XCTAssertTrue(try page.waitAllow(), "原生可以、按鈕也要能按：\(req)")
            } else {
                RunLoop.main.run(until: Date().addingTimeInterval(0.03))
                XCTAssertEqual(try page.allowOff(), "true", "原生不准、按鈕也不能按：\(req)")
                XCTAssertEqual(try page.js("String(\(page.card).querySelector('.btns .danger').disabled)"), "false", "一定能拒絕：\(req)")
            }
        }
    }

    /// 選項格式不對的選擇題：改用一般的卡，一定能拒絕；先收到工具、後收到詢問也一樣。正常的照舊
    @MainActor
    func testMalformedQuestionCanStillBeDenied() throws {
        let page = ChatPage(self)
        var posted: [[String: Any]] = []
        page.waiter.posted = { if $0["type"] as? String == "permission" { posted.append($0) } }
        for (i, options) in ([[String: Any](), [NSNull()], "x"] as [Any]).enumerated() {
            let input: [String: Any] = ["questions": [["question": "Q", "options": options]]]
            let use: [String: Any] = ["type": "assistant", "message": ["id": "m\(i)", "role": "assistant", "content": [["type": "tool_use", "id": "q\(i)", "name": "AskUserQuestion", "input": input]]]]
            _ = try page.js("wb.event(\(String(decoding: try JSONSerialization.data(withJSONObject: use), as: UTF8.self))); ''")
            try page.show("q\(i)", "AskUserQuestion", input)
            XCTAssertEqual(try page.allowOff(), "true")
            _ = try page.js("\(page.card).querySelector('.btns .danger').click(); ''")
            XCTAssertTrue(try page.wait("!document.querySelector('.perm.pending')"))
        }
        XCTAssertEqual(posted.compactMap { $0["behavior"] as? String }, ["deny", "deny", "deny"])
        try page.show("ok", "AskUserQuestion", ["questions": [["question": "哪個", "options": [["label": "甲"], ["label": "乙"]]]]])
        XCTAssertEqual(try page.js("String(document.querySelectorAll('.ask.pending .opt').length)"), "3", "正常的選擇題：兩個選項加「其他」")
    }

    /// 原生端沒有接受的允許：卡片要回來、只有一張、還能回答。網頁與原生端都是真的，只有送出去的管線是假的
    @MainActor
    func testRefusedAllowPutsExactlyOneWorkingCardBack() throws {
        let page = ChatPage(self)
        let (pane, session, replies) = offlinePane()
        pane.jsEvaluatorForTest = { page.web.evaluateJavaScript($0) }
        page.waiter.posted = { o in if o["type"] as? String == "permission" { pane.answerPermissionFromWeb(o, type: "permission") } }
        let cards = "document.querySelectorAll('.perm.pending').length"
        func ask(_ id: String, _ input: [String: Any]) throws {
            let e = try page.event(id, ["subtype": "can_use_tool", "tool_name": "Write", "input": input, "tool_use_id": id])
            session.processClaudeEvent(line: e.line, event: e.event)
            XCTAssertTrue(try page.wait("\(cards) === 1"), "先有一張卡")
        }
        let long = (1...900).map { "第\($0)列" }.joined(separator: "\n")
        try ask("r1", ["file_path": "f.txt", "content": long])
        for round in 1...3 {
            // 繞過反灰直接按：網頁先把卡收掉，原生端不接受
            _ = try page.js("window.old = \(page.card); var b = old.querySelector('.btns .primary'); b.disabled = false; b.click(); ''")
            XCTAssertTrue(try page.wait("\(cards) === 1 && \(page.card) !== window.old"), "第 \(round) 次：卡片要回來，而且只有一張")
            XCTAssertTrue(replies("r1").isEmpty)
            XCTAssertEqual(try page.allowOff(), "true")
        }
        // 網頁沒收卡、只有原生端收到偽造的允許：原本那張還在，不會多一張
        pane.answerPermissionFromWeb(["request_id": "r1", "behavior": "allow"], type: "permission")
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertEqual(try page.js("String(\(cards))"), "1")
        // 回來的卡看完就能允許
        _ = try page.js("\(page.card).querySelector('.more').click(); ''")
        XCTAssertTrue(try page.waitAllow())
        _ = try page.js("\(page.card).querySelector('.btns .primary').click(); ''")
        XCTAssertTrue(try page.wait("\(cards) === 0"))
        XCTAssertEqual(replies("r1").compactMap { $0["behavior"] as? String }, ["allow"])
        // 永遠不能允許的那種，退回之後仍能拒絕
        try ask("r2", ["file_path": "f.txt"])
        _ = try page.js("window.old = \(page.card); var b = old.querySelector('.btns .primary'); b.disabled = false; b.click(); ''")
        XCTAssertTrue(try page.wait("\(cards) === 1 && \(page.card) !== window.old"))
        _ = try page.js("\(page.card).querySelector('.btns .danger').click(); ''")
        XCTAssertTrue(try page.wait("\(cards) === 0"))
        XCTAssertEqual(replies("r2").compactMap { $0["behavior"] as? String }, ["deny"])
        XCTAssertFalse(session.hasPendingPermission)
    }

    /// Copilot 送來 CRLF 的差異：每一行改動都要畫出來才能允許，長的一樣要按「顯示全部」
    @MainActor
    func testCopilotCRLFCardShowsEveryLine() throws {
        let page = ChatPage(self), card = page.card
        func rows(_ kind: String) throws -> [String] {
            let raw = try page.js("JSON.stringify([...\(card).querySelectorAll('.dl.\(kind)')].map(e => e.textContent))")
            return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String])
        }
        let body = ["@@ -1,3 +1,3 @@", " 前面", "-舊的一", "-舊的二", "+新的一", "+新的二"], header = ["--- a/a.txt", "+++ b/a.txt"]
        for (id, diff) in [("c1", header.joined(separator: "\n") + "\n" + body.joined(separator: "\r\n") + "\r\n"), ("c2", (header + body).joined(separator: "\r\n") + "\r\n"), ("c3", body.joined(separator: "\r\n"))] {
            let request = try copilotCard(["path": "a.txt", "diff": diff]), input = try XCTUnwrap(request["input"] as? [String: Any])
            XCTAssertNil(ApprovalContent.refusal(request, sawEverything: false), id)
            try page.show(id, try XCTUnwrap(request["tool_name"] as? String), input)
            XCTAssertTrue(try page.wait("\(card).querySelectorAll('.dl').length >= 5"), id)      // 結尾的換行會多一列空白
            for (kind, want) in [("del", ["舊的一", "舊的二"]), ("add", ["新的一", "新的二"])] {
                let got = try rows(kind)
                XCTAssertEqual(got.count, want.count, id)
                for (g, w) in zip(got, want) { XCTAssertTrue(g.contains(w), "\(id)：\(g)") }
            }
            XCTAssertTrue(try page.waitAllow(), id)
        }
        let n = 900
        let lines: [String] = ["@@ -1,1 +1,\(n) @@", "-舊"] + (1...n).map { "+第\($0)列" }
        let long = lines.joined(separator: "\r\n")
        let request = try copilotCard(["path": "a.txt", "diff": long])
        XCTAssertEqual(ApprovalContent.refusal(request, sawEverything: false), ApprovalContent.unseenReason, "超過 800 行，沒看完不能允許")
        XCTAssertNil(ApprovalContent.refusal(request, sawEverything: true))
        try page.show("c4", try XCTUnwrap(request["tool_name"] as? String), try XCTUnwrap(request["input"] as? [String: Any]))
        XCTAssertTrue(try page.wait("\(card).querySelector('.more')")); XCTAssertEqual(try page.allowOff(), "true")
        _ = try page.js("\(card).querySelector('.more').click(); ''")
        XCTAssertTrue(try page.waitAllow())
        let added = try rows("add")
        XCTAssertEqual(added.count, n, "一行都不能少")
        for i in [1, 500, n] { XCTAssertTrue(added[i - 1].contains("第\(i)列")) }
    }

    /// 超過 3 個檔會收合：有截斷的那檔要展開並標出來。超大內容分批畫，沒畫完前不能允許
    @MainActor
    func testLongContentIsMarkedAndDrawnInBatches() throws {
        let page = ChatPage(self), card = page.card
        func rows(_ n: Int) -> String { (1...n).map { "+第\($0)列" }.joined(separator: "\n") }
        var changes: [[String: Any]] = (1...6).map { ["path": "s\($0).txt", "kind": "update", "diff": "@@ -1 +1 @@\n+x"] }
        changes[4] = ["path": "big.txt", "kind": "update", "diff": "@@ -1 +1 @@\n" + rows(900)]
        try page.show("m", "ApplyPatch", ["changes": changes])
        XCTAssertTrue(try page.wait("\(card).querySelectorAll('.chg').length === 6"))
        XCTAssertEqual(try page.js("[...\(card).querySelectorAll('.chg')].map(e => e.open ? 1 : 0).join('')"), "000010", "只展開被截斷的那檔")
        XCTAssertEqual(try page.js("[...\(card).querySelectorAll('.chg-cut')].map(e => e.closest('summary').textContent).join()").contains("big.txt"), true)
        XCTAssertEqual(try page.allowOff(), "true")
        _ = try page.js("\(card).querySelector('.more').click(); ''")
        XCTAssertTrue(try page.waitAllow())
        XCTAssertEqual(try page.js("String(\(card).querySelectorAll('.chg-cut, .more').length)"), "0", "看完標記要拿掉")

        // 分批用假時鐘驗：每看一次時間就過 4 毫秒，10 毫秒的預算剛好畫 3 小步。不看真實秒數，機器忙、網頁在背景被降速都不影響。
        // steps 記每次續畫當下畫到哪、允許鈕是不是開的；opened 記允許鈕打開的那一刻畫到哪。
        // 續畫不能靠 setTimeout（視窗被蓋住時一秒只動一次）
        _ = try page.js("""
            window.clock = 0; performance.now = () => (clock += 4);
            window.steps = []; window.drawn = () => 0; window.timers = 0;
            const post = MessagePort.prototype.postMessage, timer = window.setTimeout;
            window.allowed = () => { const b = \(card).querySelector('.btns .primary'); return !!b && !b.disabled; };
            MessagePort.prototype.postMessage = function (...a) { steps.push([drawn(), allowed()]); return post.apply(this, a); };
            window.opened = [];
            new MutationObserver((ms) => { if (ms.some((m) => m.target.matches('.btns .primary')) && allowed()) opened.push(drawn()); })
              .observe(document.body, { subtree: true, attributes: true, attributeFilter: ['disabled'] });
            window.setTimeout = (...a) => { timers++; return timer(...a); }; ''
            """)
        func steps() throws -> [(drawn: Int, allowed: Bool)] {
            let raw = try JSONSerialization.jsonObject(with: Data(try page.js("JSON.stringify(steps)").utf8)) as? [[Any]] ?? []
            return raw.map { ($0[0] as? Int ?? -1, $0[1] as? Bool ?? true) }
        }
        let n = 3000
        let plain = (1...n).map { "let value\($0) = \($0)      // 第 \($0) 行" }.joined(separator: "\n")
        XCTAssertGreaterThan(plain.count, 50_000, "要長到會分段接上")
        for (id, tool, input) in [("h1", "Write", ["file_path": "a.swift", "content": plain]), ("h2", "ApplyPatch", ["changes": [["path": "a.swift", "kind": "update", "diff": "@@ -1 +1 @@\n" + rows(n)]]]),
                                  ("h3", "mcp__x__y", ["list": (1...n).map { "v\($0)" }])] as [(String, String, [String: Any])] {
            let patch = tool == "ApplyPatch", total = tool == "mcp__x__y" ? n + 4 : n
            let count = patch ? "\(card).querySelectorAll('.dl').length" : "\(card).querySelector('pre').textContent.split('\\n').length"
            try page.show(id, tool, input)
            XCTAssertTrue(try page.wait("\(card).querySelector('.more')"))
            let now = try page.js("""
                steps = []; opened = []; timers = 0; drawn = () => \(count); \(card).querySelector('.more').click();
                [\(count), \(card).querySelector('.btns .primary').disabled, timers].join()
                """)
            // 純文字先多接一個換行，所以多算一行
            XCTAssertEqual(now, "\(patch ? 1400 : 1401),true,0", "\(tool) 按下去只畫一批就讓出來，沒畫完不能允許")
            XCTAssertTrue(try page.waitAllow(), "\(tool) 畫完就能允許")
            let seen = try steps()
            XCTAssertEqual(seen.count, 3, "\(tool) 剩下 2200 行、每批 600 行，中間要續畫 3 次")
            for (a, b) in zip(seen, seen.dropFirst()) { XCTAssertLessThanOrEqual(b.drawn - a.drawn, 600, "\(tool) 每批有上限") }
            XCTAssertTrue(seen.allSatisfy { !$0.allowed }, "\(tool) 每次續畫時都還不能允許")
            XCTAssertEqual(try page.js("opened.join()"), String(total), "\(tool) 全部畫完那一刻才能允許，而且只開一次")
            XCTAssertEqual(try page.js("String(\(count))"), String(total), "\(tool) 一行都不能少")
            if patch {
                // 一列一列插進同一個方塊會讓每批都重排全部：後面的列要包成塊
                XCTAssertEqual(try page.js("[\(card).querySelectorAll('.diff > .dl').length, Math.max(...[...\(card).querySelectorAll('.part')].map(p => p.childElementCount))].join()"), "800,200")
                XCTAssertEqual(try page.js("[...\(card).querySelectorAll('.dl')].pop().querySelectorAll('.ln')[1].textContent"), String(n), "行號要接得上")
                let copied = "(() => { const s = getSelection(); s.selectAllChildren(\(card).querySelector('.diff')); const t = s.toString(); s.removeAllRanges(); return t; })()"
                let boxed = try page.js(copied)
                _ = try page.js("\(card).querySelectorAll('.part').forEach(p => p.replaceWith(...p.childNodes)); ''")
                XCTAssertTrue(boxed.contains("第\(n)列")); XCTAssertEqual(boxed, try page.js(copied), "包成塊不影響複製")
            } else if tool == "Write" {
                XCTAssertEqual(try page.js("\(card).querySelector('pre').textContent"), plain)
            }
            _ = try page.js("\(card).querySelector('.btns .danger').click(); ''")
        }
        // 檔案很多：也分批，畫完才能允許
        let files = (1...40).map { ["path": "f\($0).swift", "kind": "update", "diff": "@@ -1 +1 @@\n" + rows(5)] }
        _ = try page.js("drawn = () => \(card).querySelectorAll('.chg').length; steps = []; opened = []; ''")
        try page.show("many", "ApplyPatch", ["changes": files])
        XCTAssertTrue(try page.waitAllow())
        let seen = try steps()
        XCTAssertEqual(seen.map(\.drawn), Array(stride(from: 3, to: 40, by: 3)), "每批 3 個檔")
        XCTAssertTrue(seen.allSatisfy { !$0.allowed }, "多檔：每次續畫時都還不能允許")
        XCTAssertEqual(try page.js("opened.join()"), "40", "多檔：全部畫完那一刻才能允許")
        XCTAssertEqual(try page.js("String(\(card).querySelectorAll('.dl').length)"), "200")
    }

    /// 真時鐘、三萬行：畫得完、一行不少、按下去不卡住、後面不會越畫越慢。
    /// 不看絕對秒數（機器快慢、忙不忙都會變）：每輪先在同一頁一次建好三萬列當對照，三件事各自跟它比、各取三輪的中位數。
    /// 修後：按下去 0.01、全部畫完 0.8、最後一萬列比第一萬列 1.1～1.4；修前：全部畫完 4.2～4.8、最後比第一 4.5～5.8
    @MainActor
    func testHugeContentStaysResponsiveAndDoesNotSlowDown() throws {
        let page = ChatPage(self), card = page.card, n = 30_000
        _ = try page.js("""
            const post = MessagePort.prototype.postMessage, timer = window.setTimeout;
            window.mark = () => {}; window.base = 0;
            MessagePort.prototype.postMessage = function (...a) { mark(); return post.apply(this, a); };      // 每批畫完都會排下一批
            window.setTimeout = (...a) => { mark(); return timer(...a); };
            new MutationObserver((ms) => { if (ms.some((m) => m.target.matches('.btns .primary') && !m.target.disabled)) { mark(); mark = () => {}; } })
              .observe(document.body, { subtree: true, attributes: true, attributeFilter: ['disabled'] });
            window.reference = () => {
              const t = performance.now(), box = document.body.appendChild(document.createElement('div'));
              box.className = 'diff';
              for (let i = 0; i < \(n); i += 200) {
                const part = box.appendChild(document.createElement('div')); part.className = 'part';
                for (let k = i; k < i + 200; k++) {
                  const row = part.appendChild(document.createElement('div')); row.className = 'dl add';
                  for (const c of ['ln', 'ln', 'sg', 'tx']) { const s = row.appendChild(document.createElement('span')); s.className = c; s.textContent = '第' + k + '列'; }
                }
              }
              box.offsetHeight; base = performance.now() - t; box.remove();
            };
            window.open_ = (c) => {
              const rows = c.getElementsByClassName('dl'), t = performance.now();
              window.at = []; mark = () => at.push([performance.now(), rows.length]);
              c.querySelector('.more').click();
              window.click = performance.now() - t; window.began = t; mark();
            };
            // 每列平均耗時：照每批實際畫到的列數算，一批跨過門檻也不會算錯
            window.pace = (a, b) => { const x = at.find((v) => v[1] >= a), y = at.find((v) => v[1] >= b); return (y[0] - x[0]) / (y[1] - x[1]); }; ''
            """)
        let plain = (1...n).map { "let v\($0) = \($0)" }.joined(separator: "\n")
        let diff = "@@ -1 +1 @@\n" + (1...n).map { "+第\($0)列" }.joined(separator: "\n")
        let cases: [(tool: String, input: [String: Any], count: String, total: Int)] = [
            ("ApplyPatch", ["changes": [["path": "a.swift", "kind": "update", "diff": diff]]], "\(card).querySelectorAll('.dl').length", n),
            ("Write", ["file_path": "a.swift", "content": plain], "\(card).querySelector('pre').textContent.split('\\n').length", n),
            ("mcp__x__y", ["list": (1...n).map { "v\($0)" }], "\(card).querySelector('pre').textContent.split('\\n').length", n + 4)]
        func number(_ s: String) throws -> Double { try XCTUnwrap(Double(try page.js("String(\(s))"))) }
        var clicks: [String: [Double]] = [:], totals: [Double] = [], growth: [Double] = []
        for round in 1...3 {
            _ = try page.js("reference(); ''")
            for (i, c) in cases.enumerated() {
                try page.show("g\(round)-\(i)", c.tool, c.input)
                XCTAssertTrue(try page.wait("\(card).querySelector('.more')"))
                let now = try page.js("open_(\(card)); [!!\(card).querySelector('.more'), \(card).querySelector('.btns .primary').disabled].join()")
                XCTAssertTrue(["true,true", "false,false"].contains(now), "\(c.tool) 還沒畫完不能允許：\(now)")
                if c.tool == "ApplyPatch" { XCTAssertEqual(now, "true,true", "這麼多列不該一次畫完") }
                guard try page.waitAllow(within: 30) else { return XCTFail("\(c.tool) 三萬行要在 30 秒內畫完，畫完就能允許") }
                XCTAssertEqual(try page.js("String(\(c.count))"), String(c.total), "\(c.tool) 一行都不能少")
                clicks[c.tool, default: []].append(try number("click / base"))
                if c.tool == "ApplyPatch" {
                    XCTAssertEqual(try page.js("[...\(card).querySelectorAll('.dl')].pop().querySelector('.tx').textContent"), "第\(n)列")
                    totals.append(try number("(at[at.length - 1][0] - began) / base"))
                    growth.append(try number("pace(20000, 30000) / pace(0, 10000)"))
                }
                _ = try page.js("\(card).querySelector('.btns .danger').click(); ''")
            }
        }
        func median(_ a: [Double]) -> Double { a.sorted()[a.count / 2] }
        print("三萬行：按下去 \(clicks)，全部畫完 \(totals)，越畫越慢 \(growth)")
        for (tool, a) in clicks { XCTAssertLessThanOrEqual(median(a), 0.25, "\(tool) 按「顯示全部」那一下卡住了：\(a)") }
        XCTAssertLessThanOrEqual(median(totals), 2, "整體變慢：\(totals)")
        XCTAssertLessThanOrEqual(median(growth), 2, "越畫越慢：\(growth)")

        // 檔案非常多（八萬列）：一張卡先出來，畫完才能允許
        try page.show("many", "ApplyPatch", ["changes": (1...400).map { f in ["path": "f\(f).swift", "kind": "update", "diff": "@@ -1 +1 @@\n" + (1...200).map { "+第\($0)列" }.joined(separator: "\n")] }])
        XCTAssertEqual(try page.allowOff(), "true")
        XCTAssertTrue(try page.waitAllow(within: 30), "八萬列要在 30 秒內畫完")
        XCTAssertEqual(try page.js("String(\(card).querySelectorAll('.dl').length)"), "80000")
    }

    /// 要念給 VoiceOver 的只放進小播報區。整個聊天是播報區的話，每變一個字系統就整區重掃，長對話逐字輸出會慢好幾倍
    @MainActor
    func testOnlyNewRepliesCardsAndErrorsAreAnnounced() throws {
        // 測試頁不在視窗裡，系統不給動畫更新，逐字動畫不會跑：換成馬上執行
        let page = ChatPage(self, before: "{ const c = new MessageChannel(), q = []; c.port1.onmessage = () => q.shift()(performance.now()); window.away = false; window.requestAnimationFrame = (f) => { if (away) return 0; q.push(f); c.port2.postMessage(0); return 0; }; Object.defineProperty(document, 'hidden', { get: () => away }); }")
        XCTAssertEqual(try page.js("[...document.querySelectorAll('[aria-live]')].map((e) => e.className + ':' + e.closest('.log')).join()"), "say:null", "聊天本身不是播報區")
        func said() throws -> String { try page.js("(() => { const s = document.querySelector('.say'), t = [...s.children].map((e) => e.textContent).join('｜'); s.replaceChildren(); return t; })()") }
        func reply(_ id: String, _ text: String, parent: String? = nil) throws {
            var o: [String: Any] = ["type": "assistant", "message": ["id": id, "role": "assistant", "content": [["type": "text", "text": text]]]]
            if let parent { o["parent_tool_use_id"] = parent }
            _ = try page.js("wb.event(\(String(decoding: try JSONSerialization.data(withJSONObject: o), as: UTF8.self))); ''")
        }
        // 舊對話不念
        _ = try page.js("wb.history([{type:'user',uuid:'u',message:{role:'user',content:'問'}},{type:'assistant',message:{id:'old',role:'assistant',content:[{type:'text',text:'舊回覆'}]}}]); ''")
        XCTAssertTrue(try page.wait("document.querySelector('.log').textContent.includes('舊回覆')"))
        XCTAssertEqual(try said(), "")
        // 逐字輸出：還沒寫完不念，寫完念整段、只念一次
        _ = try page.js("""
            window.ev = (e) => wb.event({ type: 'stream_event', event: e });
            ev({ type: 'message_start', message: { id: 'm', role: 'assistant' } });
            ev({ type: 'content_block_start', index: 0, content_block: { type: 'text', text: '' } });
            ev({ type: 'content_block_delta', index: 0, delta: { type: 'text_delta', text: '新的**回覆**' } }); ''
            """)
        XCTAssertTrue(try page.wait("document.querySelector('.log').textContent.includes('新的回覆')"))
        XCTAssertEqual(try said(), "")
        _ = try page.js("ev({ type: 'content_block_stop', index: 0 }); ev({ type: 'message_stop' }); ''")
        XCTAssertTrue(try page.wait("document.querySelector('.say').childElementCount"))
        try reply("m", "新的**回覆**")
        _ = try page.js("wb.event({ type: 'result', subtype: 'success' }); ''")
        XCTAssertEqual(try said(), "新的回覆")
        // 子代理的不念
        _ = try page.js("wb.event({ type: 'assistant', message: { id: 'a', role: 'assistant', content: [{ type: 'tool_use', id: 'sub', name: 'Agent', input: { description: '查' } }] } }); ''")
        try reply("s1", "子代理說的", parent: "sub")
        XCTAssertTrue(try page.wait("document.querySelector('.log').textContent.includes('子代理說的')"))
        XCTAssertEqual(try said(), "")
        // 要使用者處理的、提示與錯誤
        try page.show("p", "Bash", ["command": "ls -la"])
        XCTAssertTrue(try said().hasSuffix("嗎？ ls -la"))
        try page.show("q", "AskUserQuestion", ["questions": [["question": "要用哪個？", "options": [["label": "甲"], ["label": "乙"]]]]])
        XCTAssertTrue(try said().hasSuffix("要用哪個？"))
        _ = try page.js("wb.notice('提示文字'); wb.event({ type: 'result', is_error: true, result: '出錯了' }); ''")
        XCTAssertEqual(try said(), "提示文字｜出錯了")
        // 收起來的、圖上的座標字、按鈕不念
        try reply("plot", "圖在這：\n\n```plot\ny = x^2\n```\n\n```swift\nlet a = 1\n```\n\n完")
        XCTAssertTrue(try page.wait("document.querySelector('.say').childElementCount"))
        let heard = try said()
        XCTAssertTrue(try page.js("document.querySelector('.plot').textContent").contains("x^2"), "對照：圖的原始碼確實在頁面裡")
        XCTAssertFalse(heard.contains("x^2"), heard)
        XCTAssertEqual(heard.filter { $0.isNumber }, "1", "只有程式碼的 1，沒有座標：\(heard)")
        XCTAssertFalse(heard.contains("複製"), heard)
        XCTAssertTrue(heard.hasPrefix("圖在這：") && heard.contains("let a = 1") && heard.hasSuffix("完"), heard)
        try reply("bare", "<note>\n沒有包在標籤裡的字\n</note>")
        XCTAssertTrue(try page.wait("document.querySelector('.say').childElementCount"))
        let bare = try said()
        XCTAssertTrue(bare.contains("沒有包在標籤裡的字"), bare)
        // 看不到頁面時系統不給動畫更新：寫完了照樣要念
        _ = try page.js("away = true; ''")
        _ = try page.js("ev({ type: 'message_start', message: { id: 'h', role: 'assistant' } }); ev({ type: 'content_block_start', index: 0, content_block: { type: 'text', text: '' } }); ev({ type: 'content_block_delta', index: 0, delta: { type: 'text_delta', text: '背景寫完的' } }); ''")
        XCTAssertEqual(try said(), "")
        _ = try page.js("ev({ type: 'content_block_stop', index: 0 }); ev({ type: 'message_stop' }); ''")
        XCTAssertEqual(try said(), "背景寫完的")
        // 換聊天室：上一間的不能留著
        for change in ["wb.clear()", "wb.history([])"] {
            _ = try page.js("wb.notice('上一間'); \(change); ''")
            XCTAssertEqual(try said(), "", change)
        }
        // 載入舊對話出錯：之後的還是要念
        for load in ["wb.history", "wb.historyAppend"] {
            _ = try page.js("try { \(load)({ [Symbol.iterator]() { throw new Error('壞掉的紀錄'); } }); } catch (_) {} wb.notice('之後的'); ''")
            XCTAssertEqual(try said(), "之後的", load)
        }
        // 念的東西有上限，也不會留在頁面上越積越多
        XCTAssertEqual(try page.js("const timer = window.setTimeout; window.setTimeout = (f, ms) => timer(f, ms === 10000 ? 0 : ms); wb.notice('長'.repeat(5000)); String(document.querySelector('.say').textContent.length)"), "1000")
        XCTAssertTrue(try page.wait("!document.querySelector('.say').childElementCount"))
    }

    /// 畫到一半出錯：那張卡不能允許、能拒絕，而且會念出來；別張卡照常畫完
    @MainActor
    func testBrokenContentWhileDrawingOnlyAffectsItsOwnCard() throws {
        let page = ChatPage(self)
        var denied: [String] = []
        page.waiter.posted = { if $0["type"] as? String == "permission", $0["behavior"] as? String == "deny" { denied.append($0["request_id"] as? String ?? "") } }
        _ = try page.js("""
            window.clock = 0; performance.now = () => (clock += 4);      // 每批 3 小步
            ''
            """)
        func files(_ bad: Int?) -> [[String: Any]] {
            (0..<12).map { i in i == bad ? ["path": "bad.txt", "kind": "delete", "diff": [String: Any]()] : ["path": "f\(i).txt", "kind": "update", "diff": "@@ -1 +1 @@\n+x"] }
        }
        func event(_ id: String, _ changes: [[String: Any]]) throws -> String {
            "wb.event(\(try page.event(id, ["subtype": "can_use_tool", "tool_name": "ApplyPatch", "input": ["changes": changes], "tool_use_id": id]).line));"
        }
        func rejectOnly(_ card: String, _ id: String) throws {
            XCTAssertTrue(try page.wait("\(card).innerText.includes('顯示不出來')"), "\(id)：要說明為什麼不能允許")
            XCTAssertEqual(try page.js("String(\(card).querySelector('.btns .primary').disabled)"), "true", id)
            XCTAssertEqual(try page.js("(() => { const s = document.querySelector('.say'), n = [...s.children].filter((e) => e.textContent.includes('顯示不出來')).length; s.replaceChildren(); return String(n); })()"), "1", "\(id)：念一次")
            _ = try page.js("\(card).querySelector('.btns .danger').click(); ''")
            XCTAssertTrue(try page.wait("!document.contains(window.broken)"))
            XCTAssertEqual(denied.last, id, "一定能拒絕")
        }
        // 第一批就壞、後面幾批才壞
        for (id, bad) in [("first", 0), ("later", 7)] {
            _ = try page.js("\(try event(id, files(bad))) window.broken = \(page.card); ''")
            try rejectOnly("window.broken", id)
        }
        // 還沒畫到壞掉的地方，卡片就被拒絕或換了聊天室：不能再念、也不能把後面的檔案畫完
        for (id, leave) in [("denied", "broken.querySelector('.btns .danger').click()"), ("left", "wb.clear()")] {
            _ = try page.js("\(try event(id, files(7))) window.broken = \(page.card); document.querySelector('.say').replaceChildren(); ''")
            XCTAssertEqual(try page.js("\(leave); window.count = broken.querySelectorAll('.chg').length; String(count < 7)"), "true", "\(id)：離開時還沒畫到壞的那個")
            _ = try page.js("window.later = false; { const c = new MessageChannel(); let n = 0; c.port1.onmessage = () => { if (++n < 20) c.port2.postMessage(0); else later = true; }; c.port2.postMessage(0); } ''")
            XCTAssertTrue(try page.wait("later"))
            XCTAssertEqual(try page.js("[broken.querySelectorAll('.chg').length === count, document.querySelector('.say').childElementCount, broken.innerText.includes('顯示不出來')].join()"), "true,0,false", id)
        }
        // 先開始畫、之後才掛上畫面的（工具卡）：換聊天室後也要停
        let changes = String(decoding: try JSONSerialization.data(withJSONObject: Array(repeating: files(nil), count: 4).flatMap { $0 }), as: UTF8.self)
        _ = try page.js("""
            wb.event({ type: 'assistant', message: { id: 'late', role: 'assistant', content: [{ type: 'tool_use', id: 'late', name: 'ApplyPatch', input: { changes: \(changes) } }] } });
            window.late = document.querySelector('.log .tool'); if (!late.querySelector('.tool-b')) late.querySelector('.tool-h').click(); window.lateCount = () => late.querySelectorAll('.chg').length; ''
            """)
        let leaving = try page.js("wb.clear(); String(lateCount())")
        XCTAssertTrue((1..<48).contains(Int(leaving) ?? 0), "換聊天室時要剛好畫到一半：\(leaving)")
        _ = try page.js("window.later = false; { const c = new MessageChannel(); let n = 0; c.port1.onmessage = () => { if (++n < 40) c.port2.postMessage(0); else later = true; }; c.port2.postMessage(0); } ''")
        XCTAssertTrue(try page.wait("later"))
        XCTAssertEqual(try page.js("String(lateCount())"), leaving, "換聊天室後不能再畫")
        // 兩張交錯：壞的先停，另一張照常畫完
        let long = "@@ -1 +1 @@\n" + (1...3000).map { "+第\($0)列" }.joined(separator: "\n")
        _ = try page.js("""
            \(try event("good", [["path": "big.txt", "kind": "update", "diff": long]])) window.good = \(page.card);
            \(try event("bad", files(7))) window.broken = \(page.card);
            good.querySelector('.more').click(); ''
            """)
        XCTAssertTrue(try page.wait("!good.querySelector('.btns .primary').disabled"), "好的那張照常畫完、可以允許")
        XCTAssertEqual(try page.js("String(good.querySelectorAll('.dl').length)"), "3000")
        try rejectOnly("window.broken", "bad")
        XCTAssertEqual(try page.js("String(good.querySelector('.btns .primary').disabled)"), "false")
    }

    @MainActor
    func testApprovalCardListsActionsAndBlocksAllowUntilEverythingIsShown() throws {
        let page = ChatPage(self), card = page.card
        func js(_ s: String) throws -> String { try page.js(s) }
        func show(_ id: String, _ name: String, _ input: [String: Any], extra: [String: Any] = [:]) throws {
            try page.show(id, name, input, extra: extra)
            XCTAssertTrue(try page.wait("!\(card).innerText.includes('內容還在顯示中')"))
        }
        func text() throws -> String { try page.text() }
        func allowOff() throws -> String { try page.allowOff() }
        func showAll() throws { _ = try js("\(card).querySelector('.more').click(); ''"); XCTAssertTrue(try page.wait("!\(card).querySelector('.more')")) }

        let changes = try XCTUnwrap((try codexCard(threeChanges)["input"] as? [String: Any])?["changes"])
        try show("c1", "ApplyPatch", ["changes": changes])
        XCTAssertEqual(try js("[...\(card).querySelectorAll('.chg-k')].map(e => e.textContent).join(',')"), "修改,新增,刪除")
        for s in ["a.swift", "new.txt", "old.txt", "let b = 3", "第二行", "舊內容", "新增 1、修改 1、刪除 1"] { XCTAssertTrue(try text().contains(s), "卡片要看得到：\(s)") }
        XCTAssertEqual(try allowOff(), "false")

        // 超過 800 行：先不能允許，按「顯示全部」後才行
        let long = "@@ -1 +1 @@\n" + (1...900).map { "+第\($0)列" }.joined(separator: "\n")
        try show("c2", "ApplyPatch", ["changes": [["path": "big.txt", "kind": "update", "diff": long], ["path": "b.txt", "kind": "delete", "diff": ""]]])
        XCTAssertEqual(try allowOff(), "true", "內容被截斷時不准允許")
        XCTAssertFalse(try text().contains("第900列"))
        try showAll()
        XCTAssertTrue(try text().contains("第900列"))
        XCTAssertEqual(try allowOff(), "false")

        // 對方沒給內容、或只有檔名（舊格式）：不准盲按
        try show("c3", "ApplyPatch", ["changes": [["path": "x.txt", "kind": "update", "diff": ""]]])
        XCTAssertEqual(try allowOff(), "true")
        try show("c4", "ApplyPatch", ["files": ["x.txt", "y.txt"]])
        XCTAssertEqual(try allowOff(), "true")

        // 單檔改檔照舊；沙盒與「為什麼問」的說明會顯示
        try show("c5", "Edit", ["file_path": "x.txt", "old_string": "a", "new_string": "b"])
        XCTAssertEqual(try allowOff(), "false")
        try show("c6", "Bash", ["command": "ls", "dangerouslyDisableSandbox": true], extra: ["codenv_note": "請你決定"])
        XCTAssertTrue(try text().contains("不經過沙盒")); XCTAssertTrue(try text().contains("請你決定"))
        try show("c7", "NotebookEdit", ["notebook_path": "n.ipynb", "new_source": "print('hi')"])
        XCTAssertTrue(try text().contains("print('hi')"))

        // 單檔寫入、筆記本、其他工具：跟多檔同一套，沒有全部顯示就不能允許
        let rows: [String] = (1...900).map { "第\($0)列" }
        let lines = rows.joined(separator: "\n")
        for (id, tool, input) in [("d1", "Write", ["file_path": "f.txt", "content": lines]), ("d2", "NotebookEdit", ["notebook_path": "n.ipynb", "new_source": lines]),
                                  ("d3", "Edit", ["file_path": "f.txt", "old_string": "", "new_string": lines]), ("d4", "mcp__x__y", ["list": rows])] as [(String, String, [String: Any])] {
            try show(id, tool, input)
            XCTAssertEqual(try allowOff(), "true", "\(tool) 還沒全部顯示")
            try showAll()
            XCTAssertTrue(try text().contains("第900列"), tool)
            XCTAssertEqual(try allowOff(), "false", tool)
        }
        for (id, tool, input) in [("e1", "Write", ["file_path": "f.txt"]), ("e2", "Edit", ["file_path": "f.txt"]), ("e3", "NotebookEdit", ["notebook_path": "n.ipynb"]), ("e4", "Delete", [:])] as [(String, String, [String: Any])] {
            try show(id, tool, input)
            XCTAssertEqual(try allowOff(), "true", "\(tool) 沒給內容")
            XCTAssertTrue(try text().contains("對方沒有提供修改內容"), tool)
        }
        try show("e5", "Write", ["file_path": "empty.txt", "content": ""])
        XCTAssertEqual(try allowOff(), "false", "空檔案是正常的內容")
        XCTAssertTrue(try text().contains("空的檔案"))
    }

    // MARK: 第 11 條

    func testLinksToAppsAndRunnableFilesAreRevealedNotOpened() throws {
        try mkdir("apps/Evil.app/Contents/MacOS"); try mkdir("plain")
        try Data("""
        <?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>CFBundleIdentifier</key><string>invalid.sec1222.evil</string>\
        <key>CFBundlePackageType</key><string>APPL</string><key>CFBundleExecutable</key><string>x</string></dict></plist>
        """.utf8).write(to: dir.appendingPathComponent("apps/Evil.app/Contents/Info.plist"))
        try link("docs", to: "apps/Evil.app"); try link("notes", to: "plain")
        try Data("#!/bin/sh\n".utf8).write(to: dir.appendingPathComponent("run.command"))
        try Data("hi".utf8).write(to: dir.appendingPathComponent("a.txt"))
        try link("a-link.txt", to: "run.command")

        XCTAssertTrue(ChatPane.finderTarget(dir.appendingPathComponent("docs")).select, "指到 .app 的連結要在 Finder 選起來，不能打開")
        XCTAssertTrue(ChatPane.finderTarget(dir.appendingPathComponent("docs/missing.txt")).select)
        XCTAssertFalse(ChatPane.finderTarget(dir.appendingPathComponent("notes")).select, "指到一般資料夾的連結照舊打開")

        for p in ["run.command", "a-link.txt", "docs", "apps/Evil.app"] { XCTAssertTrue(FileClick.runsWhenOpened(dir.appendingPathComponent(p)), p) }
        let plain = dir.appendingPathComponent("a.txt")
        XCTAssertFalse(FileClick.runsWhenOpened(plain))
        XCTAssertTrue(FileClick.runsWhenOpened(plain, opener: { _ in nil }), "查不到開啟程式：在 Finder 選起來，不直接開")
        XCTAssertTrue(FileClick.runsWhenOpened(plain, commandOpener: { nil }), "查不到終端機就沒得比對，同樣不直接開")
    }
}
