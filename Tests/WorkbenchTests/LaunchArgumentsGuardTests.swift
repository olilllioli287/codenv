import Foundation
import XCTest
@testable import Workbench

/// TestHarnessStateDirGuard 啟動參數守門單元測試（13 項案例）。
/// 全程使用暫存目錄與 fakeFormal，絕不碰正式支援資料夾。
final class LaunchArgumentsGuardTests: XCTestCase {
    private var tempDirs: [URL] = []

    override func tearDown() {
        for d in tempDirs { try? FileManager.default.removeItem(at: d) }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeFixture() throws -> (root: URL, fakeFormal: URL, isolated: URL, symToFormal: URL, symToIso: URL) {
        let base = URL(fileURLWithPath: "/private/tmp/claude-\(getuid())", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let root = base.appendingPathComponent("launch-guard-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let fakeFormal = root.appendingPathComponent("formal/AI 工作台", isDirectory: true)
        let isolated = root.appendingPathComponent("state", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeFormal, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: isolated, withIntermediateDirectories: true)

        let symToFormal = root.appendingPathComponent("sym-formal")
        try FileManager.default.createSymbolicLink(at: symToFormal, withDestinationURL: fakeFormal)
        let symToIso = root.appendingPathComponent("sym-iso")
        try FileManager.default.createSymbolicLink(at: symToIso, withDestinationURL: isolated)

        tempDirs.append(root)
        return (root, fakeFormal, isolated, symToFormal, symToIso)
    }

    // 1. 無參數放行
    func test01NoArgumentsAllowed() throws {
        let fx = try makeFixture()
        let res = TestHarnessStateDirGuard.validateLaunchArguments(["codenv"], formalSupportDir: fx.fakeFormal)
        XCTAssertEqual(res, .allowed(nil))
    }

    // 2. 只有單破折號參數放行
    func test02SingleDashArgumentsAllowed() throws {
        let fx = try makeFixture()
        let args = [
            "codenv",
            "-NSAppSleepDisabled", "YES",
            "-psn_0_123456",
            "-AppleLanguages", "(zh-Hant)",
            "-ApplePersistenceIgnoreState", "YES",
        ]
        let res = TestHarnessStateDirGuard.validateLaunchArguments(args, formalSupportDir: fx.fakeFormal)
        XCTAssertEqual(res, .allowed(nil))
    }

    // 3. 無 state-dir＋測試旗標拒絕
    func test03TestFlagsWithoutStateDirRejected() throws {
        let fx = try makeFixture()
        let cases: [[String]] = [
            ["codenv", "--usage-fake"],
            ["codenv", "--store-op", "0.1:select-session:Demo"],
            ["codenv", "--chat-send", "1:hello"],
            ["codenv", "--no-pet-tap"],
        ]
        for args in cases {
            if case .rejected = TestHarnessStateDirGuard.validateLaunchArguments(args, formalSupportDir: fx.fakeFormal) {
            } else {
                XCTFail("無 --state-dir 使用測試旗標應拒絕：\(args)")
            }
        }
    }

    // 4. 無 state-dir＋--background 拒絕
    func test04BackgroundWithoutStateDirRejected() throws {
        let fx = try makeFixture()
        let res = TestHarnessStateDirGuard.validateLaunchArguments(
            ["codenv", "--background"],
            formalSupportDir: fx.fakeFormal
        )
        if case .rejected(let why) = res {
            XCTAssertTrue(why.contains("--background"), "拒絕訊息應含 --background：\(why)")
        } else {
            XCTFail("無 --state-dir 帶 --background 必須拒絕")
        }
    }

    // 5. --claude-home／--sprint-check-model-off／--no-pet-tap 拒絕
    func test05NonWhitelistedFlagsRejected() throws {
        let fx = try makeFixture()
        let cases: [([String], String)] = [
            (["codenv", "--claude-home", fx.isolated.path], "--claude-home"),
            (["codenv", "--sprint-check-model-off"], "--sprint-check-model-off"),
            (["codenv", "--no-pet-tap"], "--no-pet-tap"),
        ]
        for (args, expectedFlag) in cases {
            let res = TestHarnessStateDirGuard.validateLaunchArguments(args, formalSupportDir: fx.fakeFormal)
            if case .rejected(let why) = res {
                XCTAssertTrue(why.contains(expectedFlag), "拒絕訊息應含 \(expectedFlag)：\(why)")
            } else {
                XCTFail("無 --state-dir 帶 \(expectedFlag) 必須拒絕")
            }
        }
    }

    // 6. 未知 --typo 拒絕
    func test06UnknownTypoFlagRejected() throws {
        let fx = try makeFixture()
        let res = TestHarnessStateDirGuard.validateLaunchArguments(
            ["codenv", "--typo"],
            formalSupportDir: fx.fakeFormal
        )
        if case .rejected(let why) = res {
            XCTAssertTrue(why.contains("--typo"), "拒絕訊息應含 --typo：\(why)")
        } else {
            XCTFail("無 --state-dir 帶未知 --typo 必須拒絕")
        }
    }

    // 7. --flag=value 形式拒絕
    func test07EqualsSyntaxFlagRejected() throws {
        let fx = try makeFixture()
        let cases = [
            ["codenv", "--flag=value"],
            ["codenv", "--background=1"],
            ["codenv", "--retry-policy-selftest=/tmp/out.txt"],
        ]
        for args in cases {
            if case .rejected = TestHarnessStateDirGuard.validateLaunchArguments(args, formalSupportDir: fx.fakeFormal) {
            } else {
                XCTFail("--flag=value 形式無 --state-dir 必須拒絕：\(args)")
            }
        }
    }

    // 8. 有效 state-dir＋任意旗標放行
    func test08ValidStateDirWithAnyFlagsAllowed() throws {
        let fx = try makeFixture()
        let args = [
            "codenv",
            "-NSAppSleepDisabled", "YES",
            "--state-dir", fx.isolated.path,
            "--background",
            "--claude-home", fx.isolated.appendingPathComponent(".claude").path,
            "--sprint-check-model-off",
            "--no-pet-tap",
            "--typo",
            "--flag=value",
        ]
        let res = TestHarnessStateDirGuard.validateLaunchArguments(args, formalSupportDir: fx.fakeFormal)
        if case .allowed(let dir) = res {
            XCTAssertEqual(dir?.standardizedFileURL.path, fx.isolated.standardizedFileURL.path)
        } else {
            XCTFail("有效 --state-dir 搭配任意旗標應放行：\(res)")
        }
    }

    // 9. 無效 state-dir 仍拒絕
    func test09InvalidStateDirStillRejected() throws {
        let fx = try makeFixture()
        let invalidLists: [[String]] = [
            ["codenv", "--state-dir"],
            ["codenv", "--state-dir", ""],
            ["codenv", "--state-dir", "   "],
            ["codenv", "--state-dir", "-bad"],
            ["codenv", "--state-dir", "--background"],
            ["codenv", "--state-dir=\(fx.isolated.path)", "--background"],
            ["codenv", "--state-dir", fx.fakeFormal.path, "--background"],
            ["codenv", "--state-dir", fx.fakeFormal.appendingPathComponent("sub").path, "--background"],
            ["codenv", "--state-dir", fx.root.appendingPathComponent("state/../formal/AI 工作台").path, "--background"],
            ["codenv", "--state-dir", fx.symToFormal.path, "--background"],
            ["codenv", "--state-dir", fx.symToIso.path, "--background"],
            ["codenv", "--state-dir", fx.isolated.path, "--state-dir", fx.fakeFormal.path, "--background"],
        ]
        for args in invalidLists {
            if case .rejected = TestHarnessStateDirGuard.validateLaunchArguments(args, formalSupportDir: fx.fakeFormal) {
            } else {
                XCTFail("無效 --state-dir 必須拒絕：\(args)")
            }
        }
    }

    // 10. 自測例外放行、自測＋別的旗標拒絕
    func test10SelfTestExemptAloneAllowedButCombinedRejected() throws {
        let fx = try makeFixture()
        let out = fx.root.appendingPathComponent("selftest.txt").path

        // 單獨使用放行
        XCTAssertEqual(
            TestHarnessStateDirGuard.validateLaunchArguments(["codenv", "--retry-policy-selftest", out], formalSupportDir: fx.fakeFormal),
            .allowed(nil)
        )
        XCTAssertEqual(
            TestHarnessStateDirGuard.validateLaunchArguments(["codenv", "--agy-retry-selftest", out], formalSupportDir: fx.fakeFormal),
            .allowed(nil)
        )
        // 搭配單破折號參數仍放行
        XCTAssertEqual(
            TestHarnessStateDirGuard.validateLaunchArguments(["codenv", "-NSAppSleepDisabled", "YES", "--retry-policy-selftest", out], formalSupportDir: fx.fakeFormal),
            .allowed(nil)
        )

        // 搭配任何其他 -- 旗標（含彼此並用）無 state-dir 仍拒絕
        let combinedInvalid: [[String]] = [
            ["codenv", "--retry-policy-selftest", out, "--background"],
            ["codenv", "--background", "--retry-policy-selftest", out],
            ["codenv", "--agy-retry-selftest", out, "--typo"],
            // 自測旗標會吃下一個 token 當值：緊接的 --store-op 不能被吞掉而讓例外成立
            ["codenv", "--retry-policy-selftest", "--store-op", out],
            ["codenv", "--agy-retry-selftest", "--store-op=x"],
            ["codenv", "--retry-policy-selftest", out, "--agy-retry-selftest", out],
        ]
        for args in combinedInvalid {
            if case .rejected = TestHarnessStateDirGuard.validateLaunchArguments(args, formalSupportDir: fx.fakeFormal) {
            } else {
                XCTFail("自測旗標與其他 -- 旗標並用（無 --state-dir）必須拒絕：\(args)")
            }
        }

        // 搭配有效 --state-dir 時允許並用
        let combinedWithState = TestHarnessStateDirGuard.validateLaunchArguments(
            ["codenv", "--state-dir", fx.isolated.path, "--retry-policy-selftest", out, "--background"],
            formalSupportDir: fx.fakeFormal
        )
        if case .allowed(let dir) = combinedWithState {
            XCTAssertEqual(dir?.standardizedFileURL.path, fx.isolated.standardizedFileURL.path)
        } else {
            XCTFail("帶有效 --state-dir 時自測與其他旗標並用應放行：\(combinedWithState)")
        }
    }

    // 11. 旗標值以 -- 開頭不算旗標並放行
    func test11FlagValueStartingWithDoubleDashNotTreatedAsFlag() throws {
        let fx = try makeFixture()

        // 帶值旗標的值以 -- 開頭：extractDoubleDashFlags 不得把值當旗標
        XCTAssertEqual(
            TestHarnessStateDirGuard.extractDoubleDashFlags(["codenv", "--chat-send", "--foo"]),
            ["--chat-send"]
        )
        // 搭配有效 --state-dir 放行
        let withState = TestHarnessStateDirGuard.validateLaunchArguments(
            ["codenv", "--state-dir", fx.isolated.path, "--chat-send", "--foo"],
            formalSupportDir: fx.fakeFormal
        )
        if case .allowed(let dir) = withState {
            XCTAssertEqual(dir?.standardizedFileURL.path, fx.isolated.standardizedFileURL.path)
        } else {
            XCTFail("帶有效 --state-dir 與 -- 開頭旗標值應放行：\(withState)")
        }

        // 自測例外旗標只在「命令列上只有它一個 -- token」時放行；值若以 -- 開頭，無法和第二個旗標區分，一律拒絕（保守）
        let selfTestWithDashedValue = TestHarnessStateDirGuard.validateLaunchArguments(
            ["codenv", "--retry-policy-selftest", "--output-name.txt"],
            formalSupportDir: fx.fakeFormal
        )
        if case .rejected = selfTestWithDashedValue {} else { XCTFail("應拒絕：\(selfTestWithDashedValue)") }

        // 無 --state-dir 時只點名旗標本身（--chat-send），不把值（--foo）列成被擋旗標
        let withoutState = TestHarnessStateDirGuard.validateLaunchArguments(
            ["codenv", "--chat-send", "--foo"],
            formalSupportDir: fx.fakeFormal
        )
        if case .rejected(let why) = withoutState {
            XCTAssertTrue(why.contains("--chat-send"), "應列出被擋旗標 --chat-send：\(why)")
            XCTAssertFalse(why.contains("--foo"), "旗標值 --foo 不應被誤判成被擋旗標：\(why)")
        } else {
            XCTFail("無 --state-dir 帶 --chat-send 應拒絕")
        }
    }

    // 12. 拒絕訊息含被擋旗標名稱
    func test12RejectionMessageContainsBlockedFlagNames() throws {
        let fx = try makeFixture()
        let res = TestHarnessStateDirGuard.validateLaunchArguments(
            ["codenv", "--background", "--typo"],
            formalSupportDir: fx.fakeFormal
        )
        if case .rejected(let why) = res {
            XCTAssertEqual(why, "沒有 --state-dir 不能用測試旗標：--background、--typo")
        } else {
            XCTFail("應拒絕並回報被擋旗標名稱")
        }
    }

    // 13. AppDelegate.isolatedTestRun 與閘門判定一致
    func test13IsolatedTestRunConsistentWithGuard() throws {
        let fx = try makeFixture()
        let out = fx.root.appendingPathComponent("selftest.txt").path

        // 一般正常啟動與單獨自測：閘門放行但非 --state-dir 隔離測試實例 → isolatedTestRun 為 false
        XCTAssertFalse(AppDelegate.isolatedTestRun(["codenv"], "測試", formalSupportDir: fx.fakeFormal))
        XCTAssertFalse(AppDelegate.isolatedTestRun(["codenv", "-NSAppSleepDisabled", "YES"], "測試", formalSupportDir: fx.fakeFormal))
        XCTAssertFalse(AppDelegate.isolatedTestRun(["codenv", "--retry-policy-selftest", out], "測試", formalSupportDir: fx.fakeFormal))

        // 閘門拒絕的所有無效／缺 state-dir 組合 → isolatedTestRun 同步為 false
        let rejectedCases: [[String]] = [
            ["codenv", "--background"],
            ["codenv", "--claude-home", fx.isolated.path],
            ["codenv", "--sprint-check-model-off"],
            ["codenv", "--no-pet-tap"],
            ["codenv", "--typo"],
            ["codenv", "--flag=value"],
            ["codenv", "--state-dir", fx.fakeFormal.path, "--background"],
            ["codenv", "--state-dir", fx.symToIso.path, "--background"],
        ]
        for args in rejectedCases {
            if case .rejected = TestHarnessStateDirGuard.validateLaunchArguments(args, formalSupportDir: fx.fakeFormal) {
            } else {
                XCTFail("前提：閘門應拒絕 \(args)")
            }
            XCTAssertFalse(
                AppDelegate.isolatedTestRun(args, "測試", formalSupportDir: fx.fakeFormal),
                "isolatedTestRun 必須與閘門一致拒絕：\(args)"
            )
        }

        // 有效 --state-dir＋任意旗標 → 閘門放行且 isolatedTestRun 為 true
        let validArgs = ["codenv", "--state-dir", fx.isolated.path, "--background", "--typo"]
        if case .allowed(let dir) = TestHarnessStateDirGuard.validateLaunchArguments(validArgs, formalSupportDir: fx.fakeFormal) {
            XCTAssertNotNil(dir)
        } else {
            XCTFail("有效 --state-dir 應放行")
        }
        XCTAssertTrue(AppDelegate.isolatedTestRun(validArgs, "測試", formalSupportDir: fx.fakeFormal))
    }
}
