import XCTest
@testable import Workbench

final class GdockDetectTests: XCTestCase {
    private let home = "/Users/test"
    private let claudePID: Int32 = 500
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    func testExternalModelRecognizesGdockInvocations() {
        XCTAssertEqual(SessionActivity.externalModel(in: #"gdock "問題""#), "Gemini 桌面版")
        XCTAssertEqual(
            SessionActivity.externalModel(in: #"python3 ~/.local/share/geminidock/gdock --timeout 300 "…""#),
            "Gemini 桌面版"
        )
        XCTAssertEqual(
            SessionActivity.externalModel(in: #"python3 /Users/test/.local/share/geminidock/gdock --timeout 300 "問題""#),
            "Gemini 桌面版"
        )
        XCTAssertEqual(
            SessionActivity.externalModel(in: #"/opt/homebrew/bin/python3.12 -u /Users/test/.local/share/geminidock/gdock "問題""#),
            "Gemini 桌面版"
        )
        XCTAssertEqual(
            SessionActivity.externalModel(in: #"/Users/test/.local/share/geminidock/gdock "問題""#),
            "Gemini 桌面版"
        )
        XCTAssertEqual(SessionActivity.externalModel(in: #"nohup gdock "問題" &"#), "Gemini 桌面版")
        XCTAssertEqual(SessionActivity.externalModel(in: #"cd x && gdock "問題""#), "Gemini 桌面版")
        XCTAssertEqual(SessionActivity.externalModel(in: #"cat prompt.txt | gdock "摘要""#), "Gemini 桌面版")

        let badge = ModelBadge.info("Gemini 桌面版")
        XCTAssertEqual(badge.tab, .gemini)
        XCTAssertEqual(badge.text, "桌面版")
    }

    func testExternalModelIgnoresMentionedGdock() {
        XCTAssertNil(SessionActivity.externalModel(in: "grep gdock file"))
        XCTAssertNil(SessionActivity.externalModel(in: "which gdock"))
        XCTAssertNil(SessionActivity.externalModel(in: "echo gdock"))
        XCTAssertNil(SessionActivity.externalModel(in: "python3 /Users/test/other.py gdock"))
        XCTAssertNil(SessionActivity.externalModel(in: "python3 -c gdock"))
        XCTAssertNil(SessionActivity.externalModel(in: "python3 -m gdock"))
        XCTAssertNil(SessionActivity.externalModel(in: "python3.12 -c gdock"))
        XCTAssertNil(SessionActivity.externalModel(in: "python3.12 -m gdock"))
        XCTAssertNil(SessionActivity.externalModel(in: "python-config gdock"))
    }

    func testProcessScanMatchesGdockViaPythonAndDirectExec() {
        XCTAssertTrue(ProcessScan.names.contains("gdock"))

        // python3 執行腳本（argv[1] 是完整路徑）
        XCTAssertEqual(
            ProcessScan.matchedCommand(
                comm: "python3",
                argv: ["/usr/bin/python3", "/Users/test/.local/share/geminidock/gdock", "--timeout", "300", "問題"]
            ),
            "gdock --timeout 300 問題"
        )

        // macOS CommandLineTools / Homebrew Python：comm 常為 Python 或 python3.12
        XCTAssertEqual(
            ProcessScan.matchedCommand(
                comm: "Python",
                argv: [
                    "/Library/Developer/CommandLineTools/Library/Frameworks/Python3.framework/Versions/3.9/Resources/Python.app/Contents/MacOS/Python",
                    "/Users/test/.local/share/geminidock/gdock",
                    "問題"
                ]
            ),
            "gdock 問題"
        )
        XCTAssertEqual(
            ProcessScan.matchedCommand(
                comm: "python3.12",
                argv: ["/opt/homebrew/bin/python3.12", "-u", "/Users/test/.local/share/geminidock/gdock", "--timeout", "120"]
            ),
            "gdock --timeout 120"
        )

        // 直接執行 gdock（shebang 或執行檔 comm 為 gdock）
        XCTAssertEqual(
            ProcessScan.matchedCommand(
                comm: "gdock",
                argv: ["/Users/test/.local/share/geminidock/gdock", "問題"]
            ),
            "gdock 問題"
        )
        XCTAssertEqual(
            ProcessScan.matchedCommand(
                comm: "gdock",
                argv: ["gdock", "--timeout", "300", "問題"]
            ),
            "gdock --timeout 300 問題"
        )
    }

    func testProcessScanDoesNotMisclassifyOtherPythonScriptsOrCommands() {
        XCTAssertNil(
            ProcessScan.matchedCommand(
                comm: "python3",
                argv: ["python3", "/Users/test/other.py", "gdock"]
            )
        )
        XCTAssertNil(
            ProcessScan.matchedCommand(
                comm: "Python",
                argv: ["/opt/homebrew/bin/python3.12", "/Users/test/scripts/build.py", "--tool", "gdock"]
            )
        )
        XCTAssertNil(
            ProcessScan.matchedCommand(
                comm: "python3",
                argv: ["python3", "-c", "gdock"]
            )
        )
        XCTAssertNil(
            ProcessScan.matchedCommand(
                comm: "python3",
                argv: ["python3", "-m", "gdock"]
            )
        )
        // -c／-m 排除只套用 gdock：其他既有名字維持 main(2add31db) 的行為（python3 -m agy 仍命中，不因這次新增辨識而改變）
        XCTAssertEqual(
            ProcessScan.matchedCommand(
                comm: "python3.12",
                argv: ["/opt/homebrew/bin/python3.12", "-m", "agy"]
            ),
            "agy"
        )
        XCTAssertEqual(
            ProcessScan.matchedCommand(
                comm: "python3.12",
                argv: ["/opt/homebrew/bin/python3.12", "-c", "agy"]
            ),
            "agy"
        )
        XCTAssertEqual(
            ProcessScan.matchedCommand(
                comm: "Python",
                argv: ["/Library/Developer/CommandLineTools/Library/Frameworks/Python3.framework/Versions/3.9/Resources/Python.app/Contents/MacOS/Python", "-u", "-m", "agy"]
            ),
            "agy"
        )
        XCTAssertEqual(ProcessScan.matchedCommand(comm: "python3", argv: ["python3", "-m", "agy", "-p", "hi"]), "agy -p hi")
        XCTAssertEqual(ProcessScan.matchedCommand(comm: "Python", argv: ["python3", "-m", "dsfree", "問題"]), "dsfree 問題")
        XCTAssertNil(
            ProcessScan.matchedCommand(
                comm: "python-config",
                argv: ["python-config", "gdock"]
            )
        )
        XCTAssertNil(
            ProcessScan.matchedCommand(
                comm: "python-config",
                argv: ["python-config", "agy"]
            )
        )
        XCTAssertNil(
            ProcessScan.matchedCommand(
                comm: "python3.12-config",
                argv: ["python3.12-config", "gdock"]
            )
        )
        XCTAssertNil(
            ProcessScan.matchedCommand(
                comm: "grep",
                argv: ["grep", "gdock", "notes.txt"]
            )
        )
    }

    func testProcessScanOwnershipAttachesDirectAndOrphanGdock() {
        let claude = ProcessScan.Entry(pid: claudePID, ppid: 1, comm: "claude", started: t0)
        let bash = ProcessScan.Entry(pid: 501, ppid: claudePID, comm: "bash", started: t0.addingTimeInterval(1))
        let directGdock = ProcessScan.Entry(pid: 502, ppid: 501, comm: "Python", started: t0.addingTimeInterval(2))
        let orphanGdock = ProcessScan.Entry(pid: 602, ppid: 1, comm: "Python", started: t0.addingTimeInterval(5))

        let cmd1 = ProcessScan.matchedCommand(
            comm: directGdock.comm,
            argv: ["/usr/bin/python3", "/Users/test/.local/share/geminidock/gdock", "q1"]
        )
        let cmd2 = ProcessScan.matchedCommand(
            comm: orphanGdock.comm,
            argv: ["/opt/homebrew/bin/python3.12", "/Users/test/.local/share/geminidock/gdock", "q2"]
        )
        XCTAssertEqual(cmd1, "gdock q1")
        XCTAssertEqual(cmd2, "gdock q2")

        let hits = [
            ProcessScan.Hit(entry: directGdock, command: cmd1!, env: []),
            ProcessScan.Hit(entry: orphanGdock, command: cmd2!, env: ["CLAUDE_PID=\(claudePID)"])
        ]
        let paths: [Int32: String] = [
            602: "/opt/homebrew/Cellar/python@3.12/3.12.7/Frameworks/Python.framework/Versions/3.12/Resources/Python.app/Contents/MacOS/Python"
        ]

        let owned = ProcessScan.resolveOwnership(
            processes: [claude, bash, directGdock, orphanGdock],
            hits: hits,
            claudePIDs: [claudePID],
            homeDirectory: home,
            executablePath: { paths[$0] }
        )

        XCTAssertEqual(owned[claudePID], [
            ScannedProcess(pid: 502, command: "gdock q1", started: directGdock.started),
            ScannedProcess(pid: 602, command: "gdock q2", started: orphanGdock.started)
        ])
    }

    func testEventAndScanDeduplicateGdockInRunningListAndSwitchJobs() throws {
        let activity = SessionActivity()
        let chatID = UUID()
        activity.register(chatID, pid: { self.claudePID })
        defer { activity.unregister(chatID) }
        let owners = activity.collectScanOwners()

        // 1. 背景 Bash 事件（python3 啟動 gdock）與程序掃描同時存在時，running() 不重複顯示
        activity.observe([
            "type": "assistant",
            "message": [
                "content": [[
                    "type": "tool_use",
                    "id": "tool-gdock-1",
                    "name": "Bash",
                    "input": [
                        "command": "python3 /Users/test/.local/share/geminidock/gdock --timeout 300 \"問題\"",
                        "description": "呼叫 Gemini 桌面版",
                        "run_in_background": true
                    ]
                ]]
            ]
        ], conversation: chatID, directory: nil)

        activity.observe([
            "type": "system",
            "subtype": "background_tasks_changed",
            "tasks": [[
                "task_id": "bg-gdock-1",
                "task_type": "local_bash",
                "description": "呼叫 Gemini 桌面版"
            ]]
        ], conversation: chatID, directory: nil)

        activity.observe(["type": "user", "message": ["content": [["type": "tool_result", "tool_use_id": "tool-gdock-1"]]], "tool_use_result": ["backgroundTaskId": "bg-gdock-1"]], conversation: chatID, directory: nil)
        let shell = ScannedProcess.Shell(pid: 700, started: Date(), key: try XCTUnwrap(ProcessScan.key("python3 /Users/test/.local/share/geminidock/gdock --timeout 300 \"問題\"")))
        let scanned1 = ScannedProcess(pid: 701, command: "gdock --timeout 300 問題", started: t0, shell: shell)
        activity.applyScanResults([claudePID: [scanned1]], owners: owners)

        XCTAssertEqual(activity.scanned[chatID]?.count, 1)
        XCTAssertEqual(activity.scanned[chatID]?.first?.tag, "Gemini 桌面版")

        let runningOnce = activity.running(chatID)
        XCTAssertEqual(runningOnce.count, 1, "事件列與程序掃描同時存在同一個 gdock 時不可重複顯示")
        XCTAssertEqual(runningOnce.first?.tag, "Gemini 桌面版")

        // 2. 掃描多抓到第二個背景 gdock（例如用 & 丟背景）時，保留事件列 1 筆 + 較晚啟動的掃描項 1 筆
        let scanned2 = ScannedProcess(pid: 702, command: "gdock --timeout 300 第二題", started: t0.addingTimeInterval(10))
        activity.applyScanResults([claudePID: [scanned1, scanned2]], owners: owners)

        let runningTwo = activity.running(chatID)
        XCTAssertEqual(runningTwo.count, 2)
        XCTAssertEqual(runningTwo.compactMap(\.tag), ["Gemini 桌面版", "Gemini 桌面版"])
        XCTAssertEqual(runningTwo.last?.pid, 702)

        // 3. switchJobs 走同一套去重：事件列已有 1 筆時抵掉 1 筆掃描項，只多出第 2 筆
        let bgEvents = activity.background[chatID] ?? []
        XCTAssertEqual(SessionActivity.switchJobs(events: bgEvents, fresh: [scanned1]).count, 1)
        XCTAssertEqual(SessionActivity.switchJobs(events: bgEvents, fresh: [scanned1, scanned2]).count, 2)
        XCTAssertEqual(SessionActivity.switchJobs(events: [], fresh: [scanned1]), ["gdock --timeout 300 問題"])
    }

    func testForegroundGdockEventDeduplicatesWithScannedProcess() throws {
        let activity = SessionActivity()
        let chatID = UUID()
        activity.register(chatID, pid: { self.claudePID })
        defer { activity.unregister(chatID) }
        let owners = activity.collectScanOwners()

        activity.observe([
            "type": "assistant",
            "message": [
                "content": [[
                    "type": "tool_use",
                    "id": "tool-gdock-fg",
                    "name": "Bash",
                    "input": [
                        "command": #"gdock "前景問題""#
                    ]
                ]]
            ]
        ], conversation: chatID, directory: nil)

        let scanned = ScannedProcess(pid: 801, command: "gdock 前景問題", started: t0, shell: .init(pid: 800, started: Date(), key: try XCTUnwrap(ProcessScan.key(#"gdock "前景問題""#))))
        activity.applyScanResults([claudePID: [scanned]], owners: owners)

        let running = activity.running(chatID)
        XCTAssertEqual(running.count, 1)
        XCTAssertEqual(running.first?.tag, "Gemini 桌面版")
    }

    func testExistingCliDetectionDoesNotRegress() {
        XCTAssertEqual(
            ProcessScan.matchedCommand(comm: "agy", argv: ["/Users/test/.local/bin/agy", "--model", "gemini-4-neon-high", "-p", "hi"]),
            "agy --model gemini-4-neon-high -p hi"
        )
        XCTAssertEqual(
            ProcessScan.matchedCommand(comm: "node", argv: ["/opt/homebrew/bin/node", "/opt/homebrew/bin/codex", "exec", "hi"]),
            "codex exec hi"
        )
        XCTAssertEqual(
            ProcessScan.matchedCommand(comm: "copilot", argv: ["/opt/homebrew/bin/copilot", "-p", "hi"]),
            "copilot -p hi"
        )

        XCTAssertEqual(SessionActivity.externalModel(in: "agy --model gemini-4-neon-high -p hi"), "agy Gemini 4 Neon・high")
        XCTAssertEqual(SessionActivity.externalModel(in: "codex -m gpt-6.3-astra exec hi"), "Codex gpt-6.3-astra")
        XCTAssertEqual(SessionActivity.externalModel(in: "copilot -p hi"), "Copilot")
        XCTAssertEqual(SessionActivity.externalModel(in: "python3 /Users/test/tools/muse2api.py --port 18610"), "Muse")
        // main(2add31db) 的舊規則：python 後第一個非 - 開頭的參數是 muse2api 就算 Muse，連 -m muse2api 也算；不因 gdock 的 -c／-m 排除而改變
        XCTAssertEqual(SessionActivity.externalModel(in: "python -m muse2api"), "Muse")
        XCTAssertEqual(SessionActivity.externalModel(in: "python3 -m muse2api --port 18610"), "Muse")
        XCTAssertNil(SessionActivity.externalModel(in: "python3 -m gdock"))
    }
}
