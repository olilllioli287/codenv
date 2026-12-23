import XCTest
@testable import Workbench

final class RemotePolicyTests: XCTestCase {
    func testCommandStartsAreRefused() {
        for s in ["!ls", "/help", "！x", "／x", "  /x", "\u{FEFF}/x", "\u{200B}!x", "\u{200D}\u{FEFF} /x", "\u{0301}/x", "\u{00A0}/x", "\u{2028}!x", "\u{0000}/x", "\u{200E}／x"] {
            XCTAssertTrue(RemoteText.startsWithCommandChar(s), s.debugDescription)
            XCTAssertNotNil(RemoteText.refusal(s, hasImages: false), s.debugDescription)
        }
        for s in ["hello", "a/b", "你好！", "x!", "。/x", "\u{200B}你好"] {
            XCTAssertFalse(RemoteText.startsWithCommandChar(s), s.debugDescription)
            XCTAssertNil(RemoteText.refusal(s, hasImages: false), s.debugDescription)
        }
        XCTAssertNotNil(RemoteText.refusal("", hasImages: false))
        XCTAssertNil(RemoteText.refusal("", hasImages: true))
    }

    func testKeysAreRefusedLikeDesktop() {
        let key = "sk-ant-" + "api03-" + String(repeating: "aB3dE5gH7", count: 10)
        XCTAssertFalse(KeyScan.scan(key).isEmpty, "樣本要真的會被桌面的 KeyScan 攔下")
        let why = RemoteText.refusal("幫我看這個 \(key)", hasImages: false)
        XCTAssertNotNil(why)
        XCTAssertFalse(why?.contains(key) ?? true, "原因裡不能帶整把金鑰")
    }

    func testBypassIsViewOnlyUnlessAllowed() {
        func blocked(_ category: String, _ modes: [String], allow: Bool = false, terminal: Bool = false) -> Bool {
            RemotePolicy.replyBlocker(category: category, terminal: terminal, modes: modes, allowBypass: allow) != nil
        }
        for engine in ["claude", "codex", "copilot", "agy", "local", "apple"] {
            XCTAssertTrue(blocked(engine, ["bypassPermissions"]), engine)
            XCTAssertTrue(blocked(engine, ["default", "bypassPermissions"]), engine)
            XCTAssertTrue(blocked(engine, ["something-new"]), engine)
            XCTAssertFalse(blocked(engine, ["bypassPermissions"], allow: true), engine)
            for mode in ["default", "plan", "acceptEdits"] { XCTAssertEqual(blocked(engine, [mode]), engine == "agy" && mode != "plan", "\(engine) \(mode)") }
            XCTAssertTrue(blocked(engine, ["default"], allow: true, terminal: true), engine)
        }
        XCTAssertFalse(blocked("claude", ["auto"]))
        XCTAssertFalse(blocked("codex", ["auto"]))
        XCTAssertTrue(blocked("agy", ["auto"]), "agy 的 auto 等於全部放行")
        XCTAssertTrue(blocked("copilot", ["auto"]), "Copilot 的 auto 等於全部放行")
        XCTAssertTrue(blocked("agy", ["plan", "default"]), "還在規劃、但排著要換成會直接執行的")
        for mode in PermissionMode.knownModes { XCTAssertFalse(blocked("agy", [mode], allow: true), mode) }
        for engine in ["claude", "codex", "copilot", "agy"] {
            XCTAssertEqual(RemotePolicy.creationBlocker(engine: engine, allowBypass: false) != nil, engine == "agy", engine)
            XCTAssertNil(RemotePolicy.creationBlocker(engine: engine, allowBypass: true), engine)
        }
    }

    func testPermissionCardShowsEveryArgument() {
        let bash = RemotePermission.card(["tool_name": "Bash", "input": ["command": "rm a", "description": "清理", "dangerouslyDisableSandbox": true]])
        for part in ["$ rm a", "清理", "dangerouslyDisableSandbox"] { XCTAssertTrue(bash.text.contains(part), part) }
        XCTAssertFalse(bash.truncated)
        XCTAssertNil(bash.unanswerable)
        let multi = RemotePermission.card(["tool_name": "MultiEdit", "input": ["file_path": "/tmp/a", "edits": [["old_string": "舊", "new_string": "新"]]]])
        for part in ["/tmp/a", "舊", "新"] { XCTAssertTrue(multi.text.contains(part), part) }
        let edit = RemotePermission.card(["tool_name": "Edit", "input": ["file_path": "/a", "old_string": "x", "new_string": "y", "replace_all": true], "blocked_path": "/etc"])
        for part in ["- x", "+ y", "replace_all", "/etc"] { XCTAssertTrue(edit.text.contains(part), part) }
        XCTAssertTrue(RemotePermission.card(["tool_name": "X", "input": [:]]).text.contains("{"))
    }

    func testPermissionCardTruncationAndHiddenCharacters() {
        let edge = RemotePermission.card(["tool_name": "Bash", "input": ["command": String(repeating: "a", count: RemotePermission.limit - 2)]])
        XCTAssertFalse(edge.truncated)
        let long = RemotePermission.card(["tool_name": "Bash", "input": ["command": String(repeating: "a", count: RemotePermission.limit) + "; rm -rf x"]])
        XCTAssertTrue(long.truncated)
        XCTAssertEqual(long.text.count, RemotePermission.limit)
        XCTAssertEqual(RemotePermission.visible("a\u{202E}b\u{200B}c\rd\ne\tf"), "a⟨U+202E⟩b⟨U+200B⟩c⟨U+000D⟩d\ne\tf")
        for tool in ["AskUserQuestion", "ExitPlanMode"] { XCTAssertNotNil(RemotePermission.card(["tool_name": tool, "input": [:]]).unanswerable) }
    }

    func testAllowNeedsEverythingVisibleOnThePhone() {
        func why(_ tool: String, _ input: [String: Any], _ extra: [String: Any] = [:]) -> String? {
            let r = (["tool_name": tool, "input": input] as [String: Any]).merging(extra) { a, _ in a }
            return RemotePermission.allowBlocker(r, RemotePermission.card(r))
        }
        let long = String(repeating: "a", count: RemotePermission.limit)
        XCTAssertNil(why("Bash", ["command": "ls"]))
        XCTAssertNil(why("Write", ["file_path": "/a", "content": ""]), "空檔案是有給內容")
        XCTAssertNil(why("Write", ["file_path": "/a", "content": String(repeating: "x\n", count: ApprovalContent.fullViewLines + 50)]), "行數多但手機整份都顯示了")
        XCTAssertEqual(why("Bash", ["command": long + "; rm -rf x"]), RemotePermission.truncatedReason, "只有一行也一樣：看不到全部")
        XCTAssertEqual(why("Write", ["file_path": "/a", "content": String(repeating: "x\n", count: RemotePermission.limit)]), RemotePermission.truncatedReason, "手機沒有「顯示全部」，不能叫人去按")
        XCTAssertEqual(why("Write", ["file_path": "/a"]), ApprovalContent.missingReason)
        XCTAssertEqual(why("Write", ["file_path": "/a", "其他": long]), ApprovalContent.missingReason, "沒給內容又太長：回電腦上也不能允許")
        XCTAssertEqual(why("Bash", ["command": "ls"], ["codenv_no_allow": true]), ApprovalContent.missingReason)
        XCTAssertEqual(why("ExitPlanMode", ["plan": "x"]), RemotePermission.card(["tool_name": "ExitPlanMode"]).unanswerable)
    }
}
